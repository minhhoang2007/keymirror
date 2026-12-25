//! keymirror-helper: owns the USB link to the iPhone (iOS 27+).
//!
//! It starts the screen media stream (the phone drops synthetic touches without one)
//! and sends multi-touch HID reports to `dtuhidd` as fast as commands arrive.
//!
//! stdin, one command per line:
//!   d <id> <x> <y>   finger <id> (0..4) touches or moves to x,y (0..65535, portrait-normalized)
//!   u <id>           lift finger <id>
//!   r                lift all fingers
//!   k                ask the phone for a video key frame
//! stdout with `--app`, binary messages `[tag u8][len u32 LE][payload]`:
//!   'S' status text, 'F' video frame, 'K' video key frame (Annex-B HEVC).
//! Without `--app`, status goes to stderr only and video is discarded.
//! `--rtt N`: before "ready", time N request/reply round trips to dtuhidd and send the result as status.
//! Also on stdin: `b <page> <usage> <1|0>` presses (1) or releases (0) a hardware button, HID consumer page 12:
//! Home 64, Lock 48, Volume up 233, Volume down 234. "r" releases held buttons too.
//!
//! Built on idevice (MIT, Jackson Coxson). The media stream setup follows
//! idevice `tools/src/coredevice_stream.rs` and Derrors/iphone-control `media.rs`.

use std::io::Write;
use std::sync::mpsc as smpsc;
use std::time::{Duration, Instant};

use idevice::{
    IdeviceService, RsdService,
    core_device::{
        ButtonState, CallInfoBlob, DisplayServiceClient, HevcDepacketizer, IndigoHidClient, RtpPacket, TouchscreenContact,
        UniversalHidServiceClient, build_frame_ack, build_keyframe_request, build_liveness,
        build_rctl, build_screen_audio_offer, build_screen_video_offer,
        build_start_audio_parameters, build_start_video_parameters, is_rtcp,
    },
    core_device_proxy::CoreDeviceProxy,
    rsd::RsdHandshake,
    tcp::handle::UdpSocketHandle,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::mpsc;

type Res<T> = Result<T, Box<dyn std::error::Error>>;

/// Device Hub sends 140 here. The device's own mask gives an invalid video config.
const CLIENT_SUPPORTED_FEATURES: u64 = 140;
const FINGERS: usize = 5;

/// Messages to the stdout writer thread. A full queue drops video, never blocks touch.
type Out = smpsc::SyncSender<(u8, Vec<u8>)>;

fn status(out: &Option<Out>, msg: &str) {
    eprintln!("[helper] {msg}");
    if let Some(o) = out {
        let _ = o.try_send((b'S', msg.as_bytes().to_vec()));
    }
}

fn spawn_writer() -> Out {
    let (tx, rx) = smpsc::sync_channel::<(u8, Vec<u8>)>(16);
    std::thread::spawn(move || {
        let mut so = std::io::stdout().lock();
        for (tag, data) in rx {
            let mut head = [0u8; 5];
            head[0] = tag;
            head[1..].copy_from_slice(&(data.len() as u32).to_le_bytes());
            if so.write_all(&head).and_then(|_| so.write_all(&data)).and_then(|_| so.flush()).is_err() {
                return;
            }
        }
    });
    tx
}

#[tokio::main]
async fn main() {
    let out = std::env::args().any(|a| a == "--app").then(spawn_writer);
    if let Err(e) = run(&out).await {
        status(&out, &format!("error: {e}"));
        std::thread::sleep(Duration::from_millis(100)); // let the writer flush the error
        std::process::exit(1);
    }
}

async fn run(out: &Option<Out>) -> Res<()> {
    status(out, "connecting to usbmuxd");
    let mut mux = UsbmuxdConnection::default().await?;
    let devs = mux.get_devices().await?;
    let dev = devs
        .iter()
        .find(|d| d.connection_type == Connection::Usb) // USB only, by design: never Wi-Fi
        .ok_or("no iPhone on the USB cable: plug it in and unlock it (Wi-Fi is never used)")?;
    let provider = dev.to_provider(UsbmuxdAddr::from_env_var()?, "keymirror");

    status(out, "opening tunnel over USB");
    let proxy = CoreDeviceProxy::connect(&provider).await?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let mut adapter = proxy.create_software_tunnel()?.to_async_handle();
    let mut handshake = RsdHandshake::new(adapter.connect(rsd_port).await?).await?;

    status(out, "starting screen media stream");
    let mut display = DisplayServiceClient::connect_rsd(&mut adapter, &mut handshake).await?;
    let audio_udp = adapter.bind_udp(0).await?;
    let video_udp = adapter.bind_udp(0).await?;
    let (host_ip, peer_ip) = (adapter.host_ip().to_string(), adapter.peer_ip().to_string());
    // Values copied from a Device Hub offer that the device accepted (idevice notes).
    let info = CallInfoBlob {
        call_id: 0,
        client_version: 1,
        device_type: "Mac17,7".into(),
        framework_version: "2205.3.1".into(),
        os_version: "25F71".into(),
        device_name: None,
        audio_device_uid: None,
    };
    let session = uuid::Uuid::new_v4();
    let call = || uuid::Uuid::new_v4().to_string().to_uppercase();
    let ssrc = uuid::Uuid::new_v4().as_u128() as u32;
    // Audio first: it creates the screen-sharing session. Video joins the same session.
    let audio = build_start_audio_parameters(
        &host_ip, audio_udp.local_port(), &peer_ip, 50000,
        build_screen_audio_offer(&call(), &info)?, CLIENT_SUPPORTED_FEATURES, session,
    );
    let video = build_start_video_parameters(
        &host_ip, video_udp.local_port(), &peer_ip, 50001,
        build_screen_video_offer(&call(), &info, ssrc)?, CLIENT_SUPPORTED_FEATURES, 1, session,
    );
    // --no-video: only the audio half of the screen session. Enough to unlock touch? (the phone encodes no video)
    let no_video = std::env::args().any(|a| a == "--no-video");
    let started = async {
        display.start_media_stream(audio).await?;
        if no_video {
            return Ok(());
        }
        display.start_media_stream(video).await.map(|_| ())
    }
    .await;
    if let Err(e) = started {
        let _ = display.stop_media_stream().await; // audio may be up: stop it or the phone keeps the session
        return Err(e.into());
    }
    let (kf_tx, kf_rx) = mpsc::unbounded_channel();
    let receiver = spawn_receiver(audio_udp, video_udp, ssrc, out.clone(), kf_rx);

    // backboardd needs a moment to match the HID surfaces to the new stream.
    tokio::time::sleep(Duration::from_millis(300)).await;
    let result = async {
        let mut hid = UniversalHidServiceClient::connect_rsd(&mut adapter, &mut handshake).await?;
        // Hardware buttons (Home, Lock, Volume) go through the separate Indigo HID service, as in Device Hub.
        let mut buttons = match IndigoHidClient::connect_rsd(&mut adapter, &mut handshake).await {
            Ok(c) => Some(c),
            Err(e) => {
                status(out, &format!("buttons unavailable: {e}"));
                None
            }
        };
        if let Some(n) = rtt_rounds() {
            status(out, &rtt(&mut hid, n).await?);
        }
        status(out, "ready");
        touch_loop(&mut hid, &mut buttons, &kf_tx).await
    }
    .await;

    receiver.abort();
    let _ = tokio::time::timeout(Duration::from_secs(5), display.stop_media_stream()).await;
    status(out, "stopped");
    result
}

/// `--rtt N`: the number of timed request/reply round trips to run before "ready".
fn rtt_rounds() -> Option<usize> {
    let args: Vec<String> = std::env::args().collect();
    let i = args.iter().position(|a| a == "--rtt")?;
    args.get(i + 1)?.parse().ok().filter(|&n| n > 0)
}

/// Times n request/reply round trips to dtuhidd: tunnel + USB + RemoteXPC + the daemon, both ways.
/// A touch report is one-way, so it takes about half of this.
async fn rtt(hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>, n: usize) -> Res<String> {
    let mut ms = Vec::with_capacity(n);
    for _ in 0..n {
        let t = Instant::now();
        hid.list_connected_services().await?;
        ms.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    ms.sort_by(f64::total_cmp);
    let q = |p: f64| ms[((n - 1) as f64 * p).round() as usize];
    Ok(format!("rtt n={n} min {:.2} p50 {:.2} p95 {:.2} max {:.2} ms", ms[0], q(0.5), q(0.95), ms[n - 1]))
}

/// Finger state. Every report must hold every active finger. A lifted finger is sent once more with touching=false.
#[derive(Default)]
struct Fingers {
    pos: [(u16, u16); FINGERS],
    down: [bool; FINGERS],
    lift: [bool; FINGERS],
}

impl Fingers {
    /// Applies one stdin command. Returns false for an unknown or malformed command.
    fn apply(&mut self, line: &str, kf: &mpsc::UnboundedSender<()>) -> bool {
        let mut it = line.split_ascii_whitespace();
        let cmd = it.next();
        let mut num = || it.next().and_then(|s| s.parse::<u32>().ok());
        match cmd {
            Some("d") => {
                let (Some(id), Some(x), Some(y)) = (num(), num(), num()) else { return false };
                let id = id as usize;
                if id >= FINGERS {
                    return false;
                }
                self.pos[id] = (x.min(65535) as u16, y.min(65535) as u16);
                self.down[id] = true;
                self.lift[id] = false;
            }
            Some("u") => {
                let Some(id) = num().map(|i| i as usize).filter(|&i| i < FINGERS) else { return false };
                if self.down[id] {
                    self.down[id] = false;
                    self.lift[id] = true;
                }
            }
            Some("r") => {
                for i in 0..FINGERS {
                    self.lift[i] |= self.down[i];
                    self.down[i] = false;
                }
            }
            Some("k") => {
                let _ = kf.send(());
            }
            _ => return false,
        }
        true
    }

    fn active(&self) -> bool {
        self.down.iter().any(|&d| d)
    }

    /// The contacts for the next report, or None when there is nothing to send. Clears the lift flags.
    fn report(&mut self) -> Option<Vec<TouchscreenContact>> {
        let c: Vec<_> = (0..FINGERS)
            .filter(|&i| self.down[i] || self.lift[i])
            .map(|i| TouchscreenContact { identity: i as u8, touching: self.down[i], x: self.pos[i].0, y: self.pos[i].1 })
            .collect();
        self.lift = [false; FINGERS];
        (!c.is_empty()).then_some(c)
    }
}

/// `b <page> <usage> <1|0>`: returns the button and its new state, or None when the line is not a button command.
fn parse_button(line: &str) -> Option<(u64, u64, bool)> {
    let mut it = line.split_ascii_whitespace();
    if it.next()? != "b" {
        return None;
    }
    let mut num = || it.next().and_then(|s| s.parse::<u64>().ok());
    Some((num()?, num()?, num()? == 1))
}

async fn touch_loop(
    hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,
    buttons: &mut Option<IndigoHidClient<Box<dyn idevice::ReadWrite>>>,
    kf: &mpsc::UnboundedSender<()>,
) -> Res<()> {
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut f = Fingers::default();
    let mut held: Vec<(u64, u64)> = Vec::new(); // buttons that are down, released on "r" and at exit
    // A real digitizer reports continuously while touched. Re-send held fingers so long holds stay holds.
    let mut keepalive = tokio::time::interval(Duration::from_millis(50));
    let (mut sent, mut send_total, mut send_max) = (0u64, Duration::ZERO, Duration::ZERO);
    let t0 = Instant::now();
    loop {
        tokio::select! {
            line = lines.next_line() => {
                let Some(line) = line? else { break };
                if let Some((page, usage, down)) = parse_button(&line) {
                    if let Some(b) = buttons {
                        b.send_button(page, usage, if down { ButtonState::Down } else { ButtonState::Up }).await?;
                        held.retain(|&h| h != (page, usage));
                        if down {
                            held.push((page, usage));
                        }
                    }
                    continue;
                }
                if line.trim() == "r" && let Some(b) = buttons {
                    for (page, usage) in held.drain(..) {
                        b.send_button(page, usage, ButtonState::Up).await?;
                    }
                }
                if !f.apply(&line, kf) {
                    eprintln!("[helper] bad command: {line:?}");
                }
                // Send once per burst: when more commands wait in the buffer, apply them first.
                if lines.get_ref().buffer().is_empty() && let Some(c) = f.report() {
                    let t = Instant::now();
                    hid.send_multitouch(&c, None).await?;
                    let d = t.elapsed();
                    (sent, send_total, send_max) = (sent + 1, send_total + d, send_max.max(d));
                }
            }
            _ = keepalive.tick() => {
                if f.active() && let Some(c) = f.report() {
                    hid.send_multitouch(&c, None).await?;
                }
            }
            _ = tokio::signal::ctrl_c() => break,
        }
    }
    // Never leave a finger or a button down on the phone.
    f.apply("r", kf);
    if let Some(c) = f.report() {
        let _ = hid.send_multitouch(&c, None).await;
    }
    if let Some(b) = buttons {
        for (page, usage) in held {
            let _ = b.send_button(page, usage, ButtonState::Up).await;
        }
    }
    let avg = if sent > 0 { send_total.as_secs_f64() * 1e6 / sent as f64 } else { 0.0 };
    eprintln!(
        "[helper] {sent} reports in {:.1}s, send time avg {avg:.0} us, max {} us",
        t0.elapsed().as_secs_f64(),
        send_max.as_micros()
    );
    Ok(())
}

/// Reads RTP from the phone. Audio is dropped. Video becomes Annex-B frames.
/// RTCP feedback follows Device Hub: a frame ack per frame, RCTL every 50 ms, liveness every 1 s.
/// Without RCTL the picture can corrupt during fast motion (idevice notes).
fn spawn_receiver(
    audio: UdpSocketHandle,
    video: UdpSocketHandle,
    ssrc: u32,
    out: Option<Out>,
    mut kf: mpsc::UnboundedReceiver<()>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut depack = HevcDepacketizer::new();
        let mut frame = Vec::<u8>::new();
        let mut params: [Option<Vec<u8>>; 3] = Default::default(); // VPS, SPS, PPS
        let (mut port, mut media_ssrc, mut first_seq, mut last_seq, mut frames, mut fir) = (0u16, 0u32, None::<u16>, 0u16, 0u16, 0u8);
        let mut want_key = false;
        let mut last_ask = Instant::now() - Duration::from_secs(1);
        let start = Instant::now();
        let mut rctl = tokio::time::interval(Duration::from_millis(50));
        let mut live = tokio::time::interval(Duration::from_secs(1));
        loop {
            tokio::select! {
                r = audio.recv() => if r.is_err() { return },
                r = video.recv() => {
                    let Ok(dg) = r else { return };
                    if is_rtcp(&dg.data) { continue }
                    let Some(p) = RtpPacket::parse(&dg.data) else { continue };
                    port = dg.source_port;
                    media_ssrc = p.ssrc;
                    first_seq.get_or_insert(p.sequence_number);
                    last_seq = p.sequence_number;
                    depack.push(p.sequence_number, p.timestamp, p.payload);
                    frame.extend(depack.take_output());
                    if p.marker {
                        frames = frames.wrapping_add(1);
                        let _ = video.send_to(port, build_frame_ack(ssrc, p.timestamp)).await;
                        if let Some((key, data)) = finish_frame(std::mem::take(&mut frame), &mut params)
                            && let Some(o) = &out
                            && o.try_send((if key { b'K' } else { b'F' }, data)).is_err()
                        {
                            want_key = true; // the app fell behind: restart decoding from a key frame
                        }
                    }
                }
                r = kf.recv() => match r { Some(()) => want_key = true, None => return },
                _ = rctl.tick() => if port != 0 {
                    let clock = (start.elapsed().as_millis() & 0xffff) as u16;
                    let rel = last_seq.wrapping_sub(first_seq.unwrap_or(last_seq));
                    let _ = video.send_to(port, build_rctl(ssrc, clock, frames, rel)).await;
                },
                _ = live.tick() => if port != 0 {
                    let _ = video.send_to(port, build_liveness(ssrc, "keymirror", &[])).await;
                },
            }
            if want_key && port != 0 && last_ask.elapsed() >= Duration::from_millis(300) {
                want_key = false;
                last_ask = Instant::now();
                fir = fir.wrapping_add(1);
                let _ = video.send_to(port, build_keyframe_request(ssrc, "keymirror", media_ssrc, &[], fir)).await;
            }
        }
    })
}

/// Splits Annex-B into NAL units (each keeps its start code).
fn nal_units(d: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= d.len() {
        if d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1 {
            starts.push(if i > 0 && d[i - 1] == 0 { i - 1 } else { i });
            i += 3;
        } else {
            i += 1;
        }
    }
    starts.iter().enumerate().map(|(k, &s)| &d[s..starts.get(k + 1).copied().unwrap_or(d.len())]).collect()
}

fn nal_type(n: &[u8]) -> Option<u8> {
    let body = n.strip_prefix(&[0, 0, 0, 1]).or_else(|| n.strip_prefix(&[0, 0, 1]))?;
    body.first().map(|b| (b >> 1) & 0x3f)
}

/// Returns (is_key, data) for a frame with picture data. Key frames the phone sends on request
/// come without VPS/SPS/PPS, so the last seen parameter sets are put in front.
fn finish_frame(data: Vec<u8>, params: &mut [Option<Vec<u8>>; 3]) -> Option<(bool, Vec<u8>)> {
    let nals = nal_units(&data);
    let (mut key, mut vcl, mut has) = (false, false, [false; 3]);
    for n in &nals {
        match nal_type(n) {
            Some(t @ 32..=34) => {
                has[usize::from(t - 32)] = true;
                params[usize::from(t - 32)] = Some(n.to_vec());
            }
            Some(t) if t <= 31 => {
                vcl = true;
                key |= (16..=23).contains(&t);
            }
            _ => {}
        }
    }
    if !vcl {
        return None;
    }
    if key && has != [true; 3] && params.iter().all(Option::is_some) {
        let mut v: Vec<u8> = params.iter().flatten().flatten().copied().collect();
        for n in nals.iter().filter(|n| !matches!(nal_type(n), Some(32..=34))) {
            v.extend_from_slice(n);
        }
        return Some((true, v));
    }
    Some((key, data))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingers_hold_move_lift() {
        let (kf, _rx) = mpsc::unbounded_channel();
        let mut f = Fingers::default();
        assert!(f.apply("d 0 100 200", &kf) && f.apply("d 3 9 9", &kf));
        let c = f.report().unwrap();
        assert_eq!(c.len(), 2);
        assert!(c.iter().all(|c| c.touching));
        assert!(f.apply("u 0", &kf));
        let c = f.report().unwrap();
        assert_eq!((c[0].identity, c[0].touching, c[0].x), (0, false, 100), "lift keeps the last position");
        assert_eq!((c[1].identity, c[1].touching), (3, true), "the other finger stays down");
        assert_eq!(f.report().unwrap().len(), 1, "a lifted finger is sent only once");
        assert!(f.apply("r", &kf));
        assert!(!f.report().unwrap()[0].touching);
        assert!(f.report().is_none());
        assert!(!f.apply("d 5 1 1", &kf) && !f.apply("x", &kf) && !f.apply("d 1 2", &kf));
        assert!(f.apply("d 1 70000 0", &kf));
        assert_eq!(f.report().unwrap()[0].x, 65535, "clamped");
    }

    #[test]
    fn key_frames_get_parameter_sets() {
        let (vps, sps, pps) = ([0u8, 0, 0, 1, 0x40, 1], [0u8, 0, 0, 1, 0x42, 1], [0u8, 0, 0, 1, 0x44, 1]);
        let idr = [0u8, 0, 0, 1, 0x28, 1, 0xAA];
        let mut p = Default::default();
        let first = finish_frame([vps.as_slice(), &sps, &pps, &idr].concat(), &mut p).unwrap();
        assert!(first.0);
        let later = finish_frame(idr.to_vec(), &mut p).unwrap();
        assert_eq!(later.1, [vps.as_slice(), &sps, &pps, &idr].concat());
        assert!(finish_frame(vec![0, 0, 0, 1, 0x46, 1], &mut p).is_none(), "AUD alone is no frame");
    }
}
