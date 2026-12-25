// The app's brain. PLAY turns keys, trackpad and mouse into touches. EDIT places the controls.
import AppKit
import UniformTypeIdentifiers

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    enum Phase { case down, drag, up }
    static let mouseSource = -1  // the mouse's finger source. Keys use their key code.

    var config: Config
    var fingers = Fingers()
    var editing = false
    var pending: (Double, Double)?  // EDIT: a clicked empty spot that waits for a key
    var selected: Int?              // EDIT: the clicked marker
    private(set) var screen: ScreenView!
    private var window: NSWindow!
    private var helper: Helper?
    private var video: Video?
    private var session = 0  // tells the current helper's messages from those of a stopped one
    private var status = "starting"
    static let stickSource = 10_000  // a joystick's finger source: this + its binding index
    static let spotSource = 20_000   // a spot's finger source: this + its binding index
    var editLayer: String? = nil     // EDIT: the layer new controls get (panel)
    private var stickKeys: [Int: Set<UInt16>] = [:]  // PLAY: held keys per joystick (binding index)
    private var stickSettling: Set<Int> = []  // PLAY: joysticks whose finger just landed, first move pending
    private var resizing = false   // EDIT: dragging a joystick's ring
    private var grab = (0.0, 0.0)  // EDIT: marker spot minus mouse spot at mouse down
    static let aimSource = -2         // the aim finger's source
    static let aimKey: UInt16 = 50    // ` (left of 1) toggles aiming
    private(set) var aiming = false
    private var aimAt = (0.0, 0.0)    // PLAY: the aim finger's spot, native 0...1
    private var offsets: [Int: (Double, Double)] = [:]  // PLAY: a finger's random spread offset, native 0...1
    /// PLAY: a skill whose finger is down and follows the mouse.
    private struct Cast {
        let index: Int, finger: Int
        let aimed: Bool        // true: points at the mouse
        var dir: (Double, Double)? = nil  // aim keys: x right, y down, length 0...1. nil: the game picks the target
        var flick = (0.0, 0.0) // trackpad movement since the key went down
        var moving = false     // the first move went out
        var ready: Double      // the phone has seen the aim from this time on, so the finger may lift
        var released = false, cancelled = false, again = false
    }
    private var casts: [Int: Cast] = [:]  // by finger source
    static let aimKeys: [UInt16] = [34, 38, 40, 37]  // I J K L: up, left, down, right. The right hand aims skills
    private var castKeys: Set<UInt16> = []  // aim keys that are down
    private var padOrigin: (Double, Double)?   // trackpad: where the aiming finger's stick is centered, in pad heights
    private var padAim: (Double, Double)?      // trackpad: the direction it points, length 0...1
    private var padLifted = 0.0
    private var padPoint = (0.0, 0.0)          // the finger, smoothed
    private var padTime = 0.0
    private var padTrail: [(Double, (Double, Double))] = []  // the last aims, to undo the roll of a lifting finger
    private var calibration: [(Double, Double)]?  // swipes measured so far
    private var calibrationStart: (Double, Double)?
    private var swipePanel: SwipePanel?
    var swipe = Swipe()
    private var rawDown: Set<UInt16> = []      // keys down at the driver
    private var played: [UInt16: Double] = [:]  // when each key's last press happened, on the keyboard's clock
    private var lagsChanged = false
    private var activity: NSObjectProtocol?
    private var lastKey = 0.0                  // when a game key last went down or up
    private var keyLags: [Double] = []  // ms: key event (keyboard driver time) -> handled and sent, newest 500
    private var oneWay = 0.0            // ms: half the helper's measured round trip to the phone's touch daemon

    override init() {
        let (saved, warning) = Config.load()
        config = saved
        swipe = (saved.swipe ?? Swipe()).checked
        super.init()
        if let warning { status = warning }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSEvent.isMouseCoalescingEnabled = false  // each mouse move goes out at once, not once per display frame
        editing = config.bindings.isEmpty  // first run: start in EDIT, with the screen picture on
        if config.profile == nil || !FileManager.default.fileExists(atPath: Profiles.url(config.profile!).path) {
            config.profile = config.profile ?? "Default"  // first run with profiles: the current controls become one
            save()
        }
        buildMenu()
        screen = ScreenView(self)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 395, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.contentView = screen
        fitWindow()
        window.center()
        updateTitle()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [unowned self] e in
            nonisolated(unsafe) let event = e
            return MainActor.assumeIsolated { self.key(event) } ? nil : e
        }
        // While aiming, every mouse event is a camera swipe or a button press, wherever the hidden cursor is.
        window.acceptsMouseMovedEvents = true
        let mouse: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel]
        NSEvent.addLocalMonitorForEvents(matching: mouse) { [unowned self] e in
            nonisolated(unsafe) let event = e
            return MainActor.assumeIsolated { self.castMouse(event) || self.aimMouse(event) } ? nil : e
        }
        // Key-ups do not arrive while another app is active, so never leave a finger down then.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [unowned self] _ in
            MainActor.assumeIsolated {
                self.setAiming(false)
                self.liftAll()
                self.stayAwake(false)
            }
        }
        Trackpad.onFinger = { [unowned self] p in self.pad(p) }
        Trackpad.start()
        Keyboard.onKey = { [unowned self] code, down, time in self.driverKey(code, down, time) }
        Keyboard.start()
        stayAwake(true)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [unowned self] _ in
            MainActor.assumeIsolated { self.stayAwake(true) }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.showLag() } }
        startHelper()
        if editing { showPanel(true) }
    }

    func applicationWillTerminate(_ note: Notification) {
        setAiming(false)  // gives the cursor back
        liftAll()
        helper?.stop()
        if !keyLags.isEmpty {
            let s = keyLags.sorted()
            NSLog("keymirror: key -> sent p50 %.2f p95 %.2f max %.2f ms (n=%d); USB one-way ~%.2f ms",
                  s[s.count / 2], s[Int(Double(s.count - 1) * 0.95)], s[s.count - 1], s.count, oneWay)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // MARK: helper

    /// The phone sends its screen in EDIT. In PLAY it sends none (audio-only session, which still unlocks touch,
    /// measured: 40/40 taps), unless "Show Screen While Playing" is on.
    private var wantVideo: Bool { editing || config.playVideo == true }
    private(set) var helperVideo = true

    private func startHelper() {
        helper?.stop()
        helper = nil
        fingers.dropAll()
        casts.removeAll()
        session += 1
        let id = session
        let name = "keymirror-helper"
        helperVideo = wantVideo
        let v = Video()
        if helperVideo || video == nil {  // without video the last picture stays, dimmed, under the controls
            video = v
            screen.setVideo(v.layer)
        }
        screen.redraw()
        guard let url = Bundle.main.url(forAuxiliaryExecutable: name) else {
            return setStatus("\(name) is not in the app: run build.sh")
        }
        v.onSize = { [weak self] size in
            MainActor.assumeIsolated {
                self?.screen.native = size
                self?.fitWindow()
            }
        }
        do {
            let h = try Helper(url, arguments: ["--app", "--rtt", "50"] + (helperVideo ? [] : ["--no-video"]),
                               onMessage: { [weak self] tag, body in
                switch tag {
                case UInt8(ascii: "K"), UInt8(ascii: "F"):
                    v.feed(body, key: tag == UInt8(ascii: "K"))
                case UInt8(ascii: "S"):
                    let text = String(decoding: body, as: UTF8.self)
                    DispatchQueue.main.async { MainActor.assumeIsolated { if self?.session == id { self?.setStatus(text) } } }
                default:
                    break
                }
            }, onExit: { [weak self] code in
                MainActor.assumeIsolated {
                    guard let self, self.session == id else { return }
                    self.helper = nil
                    self.liftAll()
                    // The cable may come back: keep trying while the app is open.
                    self.after(4) { if self.helper == nil && self.session == id { self.startHelper() } }
                    if !self.status.hasPrefix("error") { self.setStatus("stopped (exit \(code)). ⌘2 restarts it") }
                }
            })
            v.onNeedKeyFrame = { [weak h] in DispatchQueue.main.async { h?.send("k") } }
            helper = h
            setStatus("starting \(name)")
        } catch {
            setStatus("error: cannot start \(name): \(error.localizedDescription)")
        }
    }

    private func setStatus(_ text: String) {
        // "rtt n=50 min .. p50 1.87 p95 .." from the device helper: a touch report takes about half the p50.
        if text.hasPrefix("rtt"), let r = text.range(of: "p50 "),
           let v = Double(text[r.upperBound...].prefix { $0 == "." || $0.isNumber }) {
            oneWay = v / 2
        }
        status = text
        updateTitle()
    }

    private func updateTitle() {
        var title = "KeyMirror · \(config.profile ?? "Default") · " + (editing ? "EDIT" : aiming ? "AIMING (` or Esc stops)" : config.gameAim == true ? "PLAY, GAME AIM (Tab: trackpad)" : "PLAY")
        if !keyLags.isEmpty {
            let p50 = keyLags.sorted()[keyLags.count / 2]
            title += String(format: " · key → phone %.1f ms", p50 + oneWay)
        }
        window.title = title
        window.subtitle = "iPhone: " + status
    }

    /// The Mac part of a key press: keyboard driver timestamp -> touch sent to the helper.
    private func recordLag(_ time: Double) {
        keyLags.append((now - time) * 1000)
        if keyLags.count > 200 { keyLags.removeFirst() }
        lagsChanged = true
    }

    /// Once a second, not per key: setting a window title is slow.
    private func showLag() {
        guard lagsChanged else { return }
        lagsChanged = false
        updateTitle()
        let s = keyLags.sorted(), way = Keyboard.live ? "driver" : "window events"
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/KeyMirror")
        let text = String(format: "keys via %@, n=%d: key -> sent p50 %.1f p95 %.1f max %.1f ms, cable one way %.1f ms\n", way, s.count,
                          s[s.count / 2], s[Int(Double(s.count - 1) * 0.95)], s[s.count - 1], oneWay)
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? text.write(to: folder.appendingPathComponent("lag.log"), atomically: false, encoding: .utf8)
        }
    }

    /// Saves config.json and the current profile's file.
    private func save() {
        do {
            try config.save()
            try Profiles.save(config.layout, as: config.profile ?? "Default")
        } catch {
            setStatus("error: cannot save: \(error.localizedDescription)")
        }
    }

    // MARK: input

    /// Local monitor for keyDown, keyUp and flagsChanged. Returns true when the event is used up here.
    private func key(_ e: NSEvent) -> Bool {
        guard NSApp.modalWindow == nil, NSApp.keyWindow == nil || NSApp.keyWindow === window else { return false }  // dialogs
        if e.type == .flagsChanged && e.keyCode == 57 {  // Caps Lock: switch between the on-foot and the vehicle keys
            liftAll()
            updateTitle()
            screen.redraw()
            return false
        }
        let down: Bool
        if e.type == .flagsChanged {
            guard let mask = modifierMasks[e.keyCode] else { return false }  // Command stays with the system
            down = e.modifierFlags.rawValue & mask != 0
        } else {
            down = e.type == .keyDown
        }
        let command = e.modifierFlags.contains(.command)
        if editing {
            if !down { _ = liftSpots(key: e.keyCode) }
            if command { return false }
            if down && !(e.type == .keyDown && e.isARepeat) { bindKey(e) }
            return true
        }
        if command && down { return false }  // menu shortcuts
        if e.type == .keyDown && e.isARepeat { return true }
        // Usually played already, straight from the driver. Keys from software (on-screen keyboard, remote control) only come here.
        if down && alreadyPlayed(e.keyCode, e.timestamp) { return true }
        play(e.keyCode, down: down, shift: e.modifierFlags.contains(.shift))
        if down { recordLag(e.timestamp) }
        return true
    }

    /// A key straight from the keyboard driver, before any window sees it.
    private func driverKey(_ code: UInt16, _ down: Bool, _ time: Double) {
        Keyboard.live = true
        if down { rawDown.insert(code) } else { rawDown.remove(code) }
        if editing { return }
        guard down else { return play(code, down: false, shift: false) }  // a lift counts even while a dialog is open
        guard NSApp.isActive, NSApp.modalWindow == nil, NSApp.keyWindow == nil || NSApp.keyWindow === window else { return }
        if rawDown.contains(55) || rawDown.contains(54) { return }  // Command: a menu shortcut
        if alreadyPlayed(code, time) { return }
        play(code, down: true, shift: rawDown.contains(56) || rawDown.contains(60))
        recordLag(time)
    }

    /// The same press can arrive twice, from the driver and as a window event. True for the second one.
    private func alreadyPlayed(_ code: UInt16, _ time: Double) -> Bool {
        if let t = played[code], abs(t - time) < 0.05 { return true }
        played[code] = time
        return false
    }

    /// PLAY: one key goes down or up. Everything here only sends touches. Drawing waits until they are out.
    private func play(_ code: UInt16, down: Bool, shift: Bool) {
        lastKey = now
        // A lift always goes out, whatever the layer or modifiers.
        guard down else {
            _ = liftSpots(key: code)
            _ = stickKey(code, down: false)
            _ = aimKey(code, down: false)
            return
        }
        if code == Controller.aimKey && config.bindings.contains(where: { $0.aim != nil && active($0) }) { return setAiming(!aiming) }
        if code == 48 && !config.bindings.contains(where: { $0.key == 48 && $0.isSpot }) { return toggleGameAim() }  // Tab
        if !casts.isEmpty && (code == 53 || code == 8) { return cancelCasts() }  // Esc or C drops the skill
        if aiming && code == 53 { return setAiming(false) }  // Esc always gives the cursor back
        if !stickKey(code, down: true) && !aimKey(code, down: true) { pressSpots(key: code, plain: shift) }
    }

    /// Caps Lock on: the vehicle keys are live. A control with no layer works in both.
    var vehicleLayer: Bool { NSEvent.modifierFlags.contains(.capsLock) }

    func active(_ b: Binding) -> Bool { b.layer == nil || b.layer == (vehicleLayer ? "vehicle" : "foot") }

    /// Presses every spot of this key or mouse button in the live layer: one key can tap several buttons at once
    /// (F: Open, Get In and Exit Vehicle; only the one the game shows reacts).
    private func pressSpots(key code: UInt16, plain: Bool = false) {
        for i in config.bindings.indices where config.bindings[i].isSpot && config.bindings[i].key == code && active(config.bindings[i]) {
            if config.bindings[i].cast != nil {
                startCast(i, aimed: !plain && config.mouseCast == true, plain: plain)
            } else {
                press(config.bindings[i], source: Controller.spotSource + i)
            }
        }
    }

    /// Lifts every spot finger of this key or mouse button, in any layer. True when one was down.
    private func liftSpots(key code: UInt16) -> Bool {
        var any = false
        for i in config.bindings.indices where config.bindings[i].isSpot && config.bindings[i].key == code {
            if casts[Controller.spotSource + i] != nil {
                releaseCast(Controller.spotSource + i)
                any = true
            } else if let f = fingers.drop(Controller.spotSource + i) {
                helper?.send("u \(f)")
                any = true
            }
        }
        if any { screen.highlight() }
        return any
    }

    /// A spot goes down, with human variance. A quick-tap spot lifts by itself after about 50 ms.
    private func press(_ b: Binding, source: Int) {
        guard let f = fingers.take(source) else { return }
        let (x, y) = vary(b.x, b.y, source: source)
        touch(f, x, y)
        if b.tap == true {
            after(tapLength()) {
                guard self.fingers.held[source] == f else { return }
                _ = self.fingers.drop(source)
                self.helper?.send("u \(f)")
                self.screen.highlight()
            }
        }
        screen.highlight()
    }

    /// The phone's native size in points (3 pixels per point on current iPhones).
    private var phonePoints: (Double, Double) {
        let s = screen.native.width >= 1000 ? 3.0 : 2.0
        return (Double(screen.native.width) / s, Double(screen.native.height) / s)
    }

    /// Where one finger tends to land on one control, as a person's habit.
    private struct Habit {
        var x = 0.0, y = 0.0  // phone points from the spot
        let angle = Double.random(in: 0..<Double.pi)  // this control's slant of scatter
        let ratio = Double.random(in: 0.55...0.9)     // narrower across the slant than along it
    }
    private var habits: [Int: Habit] = [:]

    /// A spot plus human-like variance (editor slider "Human variance", phone points), native 0...1. Each control
    /// keeps a habit that drifts a little with each press and is pulled back toward the spot, so presses cluster
    /// and wander like a real thumb. Each press scatters around the habit along a slant of its own, and now and then
    /// one is sloppier. 0: every touch lands exactly on the spot.
    private func vary(_ x: Double, _ y: Double, source: Int) -> (Double, Double) {
        let v = config.spread ?? 0
        guard v > 0 else { return (x, y) }
        var h = habits[source] ?? Habit()
        let (sx, sy) = gaussianOffset(v * 0.25)
        h.x = h.x * 0.85 + sx
        h.y = h.y * 0.85 + sy
        habits[source] = h
        var (gx, gy) = gaussianOffset(v)
        if Double.random(in: 0..<1) < 0.06 {
            gx *= 1.8
            gy *= 1.8
        }
        gx *= h.ratio
        let dx = h.x + gx * cos(h.angle) - gy * sin(h.angle), dy = h.y + gx * sin(h.angle) + gy * cos(h.angle)
        let p = phonePoints
        return (min(max(x + dx / p.0, 0), 1), min(max(y + dy / p.1, 0), 1))
    }

    /// How long a quick tap stays down: 50 ms exact, or with variance 35-110 ms, most near 55 ms.
    private func tapLength() -> Double {
        guard (config.spread ?? 0) > 0 else { return 0.05 }
        return min(max(0.055 * exp(gaussianOffset(0.3).0), 0.035), 0.11)
    }

    // MARK: skills

    private var now: Double { ProcessInfo.processInfo.systemUptime }
    /// Two display frames: iOS merges touch positions sent closer together, so a lift must wait this long after a move.
    private static let settle = 0.034

    /// A skill key goes down: the finger lands on the skill at once, and one frame later it is pushed toward the mouse.
    /// It follows the mouse while the key is held. Letting go casts. The joystick is another finger and never stops.
    private func startCast(_ i: Int, aimed: Bool, plain: Bool = false) {
        let source = Controller.spotSource + i
        if casts[source] != nil {  // pressed again before the last cast was out
            casts[source]?.again = true
            return
        }
        guard let f = fingers.take(source) else { return }
        let b = config.bindings[i]
        touch(f, b.x, b.y)
        casts[source] = Cast(index: i, finger: f, aimed: aimed, ready: now + (aimed ? 0.018 + Controller.settle : Controller.settle))
        if !aimed, !plain, let d = aimNow {
            casts[source]?.dir = d
            casts[source]?.flick = d
            casts[source]?.ready = now + 0.018 + Controller.settle
        }
        after(0.018) {
            guard let c = self.casts[source], c.finger == f, !c.cancelled else { return }
            self.casts[source]?.moving = true
            self.pushCast(source)
            if c.aimed { self.casts[source]?.ready = self.now + Controller.settle }
        }
        showAim()
        screen.highlight()
    }

    /// The direction of the aim keys that are down: x right, y down. nil: none, or they cancel out.
    private var keyAim: (Double, Double)? {
        var x = 0.0, y = 0.0
        for (k, d) in zip(Controller.aimKeys, [(0.0, -1.0), (-1.0, 0.0), (0.0, 1.0), (1.0, 0.0)]) where castKeys.contains(k) {
            x += d.0
            y += d.1
        }
        let len = (x * x + y * y).squareRoot()
        guard len > 0 else { return nil }
        if swipe.matchPicture { (x, y) = pictureToGround(x, y) }
        let n = (x * x + y * y).squareRoot()
        return (x / n, y / n)
    }

    /// Where the right hand points now: the trackpad if a finger is on it (or just left it), else I J K L.
    private var aimNow: (Double, Double)? {
        if let p = padAim, config.gameAim != true, padOrigin != nil || now - padLifted < swipe.keep { return p }
        return keyAim
    }

    /// The trackpad as a thumb stick. The stick's center is where the finger lands. When the finger goes further than the
    /// rim, the center follows it, so turning around is always one short move. Lifting it gives targeting back to the game.
    private func pad(_ p: (Double, Double)?) {
        let t = now
        if calibration != nil { return calibrate(p) }
        guard !editing, config.mouseCast != true, config.gameAim != true, NSApp.isActive, let p else {
            if padOrigin != nil {
                // A finger rolls as it leaves. Take the aim from just before that.
                if let steady = padTrail.last(where: { t - $0.0 > 0.035 }) { padAim = steady.1 }
                padOrigin = nil
                padLifted = t
                padTrail.removeAll()
                after(swipe.keep + 0.02) { self.showAim() }
            }
            return
        }
        let s = swipe, raw = (p.0 * 1.6, 1 - p.1)
        guard let o = padOrigin else {
            if t - padLifted > s.keep { padAim = nil }
            padOrigin = raw
            padPoint = raw
            padTime = t
            padTrail.removeAll()
            return
        }
        // Slow movement is mostly jitter and gets smoothed. Fast movement goes through at once.
        let dt = min(max(t - padTime, 0.001), 0.05)
        padTime = t
        let jump = ((raw.0 - padPoint.0) * (raw.0 - padPoint.0) + (raw.1 - padPoint.1) * (raw.1 - padPoint.1)).squareRoot()
        let lag = 0.03 * s.steady / (1 + jump * 120)
        let mix = lag > 0.0005 ? 1 - exp(-dt / lag) : 1
        padPoint = (padPoint.0 + (raw.0 - padPoint.0) * mix, padPoint.1 + (raw.1 - padPoint.1) * mix)
        let rim = max(s.length, 0.03)
        var dx = padPoint.0 - o.0, dy = padPoint.1 - o.1
        let len = (dx * dx + dy * dy).squareRoot()
        guard len > rim * 0.28 else { return }
        if len > rim {
            (dx, dy) = (dx * rim / len, dy * rim / len)
            padOrigin = (padPoint.0 - dx, padPoint.1 - dy)
        }
        let d = s.ground(dx / rim, dy / rim)
        padAim = d
        padTrail.append((t, d))
        if padTrail.count > 24 { padTrail.removeFirst() }
        turnCasts(d)
        showAim()
    }

    /// While the app is in front, macOS must not slow its timers down.
    private func stayAwake(_ on: Bool) {
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Playing")
        } else if !on, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    // MARK: swipe settings

    static let calibrationSteps = ["UP", "RIGHT", "DOWN", "LEFT"]

    @objc func showSwipePanel() {
        if swipePanel == nil { swipePanel = SwipePanel(self) }
        swipePanel?.show(beside: window)
    }

    func setSwipe(_ s: Swipe) {
        swipe = s.checked
        config.swipe = swipe
        save()
    }

    func startCalibration() {
        liftAll()
        calibration = []
        calibrationStart = nil
        swipePanel?.say("1 of 4: swipe UP, the way you would in a game, then lift.")
    }

    /// Closing the settings ends a calibration. Otherwise the trackpad would keep measuring and never aim again.
    func stopCalibration() {
        calibration = nil
        calibrationStart = nil
    }

    /// Four swipes, one per direction, measured from where the finger lands to the furthest point it reaches.
    private func calibrate(_ p: (Double, Double)?) {
        guard var done = calibration else { return }
        if let p {
            let raw = (p.0 * 1.6, 1 - p.1)
            if calibrationStart == nil {
                calibrationStart = raw
                padPoint = raw
            } else if let s = calibrationStart {
                let far = hypot(padPoint.0 - s.0, padPoint.1 - s.1)
                if hypot(raw.0 - s.0, raw.1 - s.1) > far { padPoint = raw }
            }
            return
        }
        guard let s = calibrationStart else { return }
        calibrationStart = nil
        let d = (padPoint.0 - s.0, padPoint.1 - s.1), step = Controller.calibrationSteps[done.count]
        guard hypot(d.0, d.1) > 0.05 else {
            swipePanel?.say("Too short. \(done.count + 1) of 4: swipe \(step), then lift.")
            return
        }
        done.append(d)
        calibration = done
        if done.count < 4 {
            swipePanel?.say("\(done.count + 1) of 4: swipe \(Controller.calibrationSteps[done.count]), then lift.")
            return
        }
        calibration = nil
        guard let a = Swipe.fit(done) else {
            swipePanel?.say("Those swipes did not match the directions. Press Calibrate to try again.")
            return
        }
        var new = swipe
        new.matrix = a
        // Full range at the length these swipes really had, a little under so it is easy to reach.
        let lengths = done.map { hypot($0.0, $0.1) }.sorted()
        new.length = min(max((lengths[1] + lengths[2]) / 2 * 0.6, 0.06), 0.25)
        setSwipe(new)
        swipePanel?.refresh()
        let tilt = atan2(done[0].0, -done[0].1) * 180 / .pi
        swipePanel?.say(String(format: "Done. Your UP leans %.0f° to the %@, now corrected.", abs(tilt), tilt >= 0 ? "right" : "left"))
    }

    private func turnCasts(_ d: (Double, Double)) {
        for (s, c) in casts where !c.aimed && !c.cancelled && !c.released {
            casts[s]?.dir = d
            casts[s]?.flick = d
            pushCast(s)
        }
    }

    /// The game draws its own aim while a skill is held, so ours steps aside then.
    private func showAim() {
        let casting = casts.values.contains { $0.dir != nil && !$0.cancelled }
        screen.showAim(editing || casting ? nil : aimNow)
    }

    /// I J K L. Held before a skill is pressed, they aim it from the start. Pressed while it is held, they turn it.
    /// Letting them go keeps the last direction. Moving is a different finger, so the hero runs one way and casts another.
    private func aimKey(_ code: UInt16, down: Bool) -> Bool {
        guard config.mouseCast != true, Controller.aimKeys.contains(code),
              config.bindings.contains(where: { $0.cast != nil }) else { return false }
        if down { castKeys.insert(code) } else { castKeys.remove(code) }
        if let d = keyAim, down || castKeys.count > 1 { turnCasts(d) }
        showAim()
        return true
    }

    private func pushTo(_ c: Cast, _ dx: Double, _ dy: Double) {
        let b = config.bindings[c.index], r = screen.picture
        let aspect = Double(r.width / r.height)
        let (u, v) = toShown(b.x, b.y, config.rotation)
        let (x, y) = toNative(min(max(u + dx * Camera.push / aspect, 0), 1), min(max(v + dy * Camera.push, 0), 1), config.rotation)
        touch(c.finger, x, y)
    }

    /// Sends a skill finger to where the mouse or the aim keys point.
    private func pushCast(_ source: Int) {
        guard let c = casts[source], c.moving, !c.cancelled, config.bindings.indices.contains(c.index) else { return }
        if !c.aimed {
            guard let d = c.dir else { return }
            pushTo(c, d.0, d.1)
            casts[source]?.ready = now + Controller.settle
            return
        }
        let b = config.bindings[c.index], r = screen.picture
        let p = screen.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let aspect = Double(r.width / r.height)
        let (dx, dy) = castPush(Double((p.x - r.minX) / r.width), Double((r.maxY - p.y) / r.height), aspect: aspect, range: b.cast ?? 1)
        pushTo(c, dx, dy)
    }

    private func releaseCast(_ source: Int) {
        guard let c = casts[source], !c.released, !c.cancelled else { return }
        casts[source]?.released = true
        let wait = c.ready - now
        if wait <= 0 { endCast(source, c.finger) } else { after(wait) { self.finishLater(source, c.finger) } }
    }

    /// The first move may have gone out a little late, so check the time again.
    private func finishLater(_ source: Int, _ finger: Int) {
        guard let c = casts[source], c.finger == finger, !c.cancelled else { return }
        let wait = c.ready - now
        if wait <= 0.001 { endCast(source, finger) } else { after(wait) { self.endCast(source, finger) } }
    }

    private func endCast(_ source: Int, _ finger: Int) {
        guard let c = casts[source], c.finger == finger else { return }
        casts[source] = nil
        if fingers.held[source] == finger, let f = fingers.drop(source) { helper?.send("u \(f)") }
        if c.again && !c.cancelled {
            startCast(c.index, aimed: c.aimed)
            releaseCast(source)
        }
        showAim()
        screen.highlight()
    }

    /// Drags every held skill onto the game's X, then lifts.
    private func cancelCasts() {
        for (source, c) in casts where !c.cancelled {
            casts[source]?.cancelled = true
            let (x, y) = toNative(Camera.cancel.0, Camera.cancel.1, config.rotation)
            touch(c.finger, x, y)
            after(0.05) { self.endCast(source, c.finger) }
        }
    }

    /// Mouse events while a skill is held: moves aim it, a right click drops it, the wheel sets its range.
    private func castMouse(_ e: NSEvent) -> Bool {
        guard !editing, casts.values.contains(where: { !$0.cancelled }) else { return false }
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            for (s, c) in casts where !c.cancelled {
                if c.aimed {
                    pushCast(s)
                } else if !c.released && !Trackpad.running {  // a flick on the trackpad steers the skill, finer than eight directions
                    var x = c.flick.0 + Double(e.deltaX) * 0.025, y = c.flick.1 + Double(e.deltaY) * 0.025
                    let len = (x * x + y * y).squareRoot()
                    if len > 1 { (x, y) = (x / len, y / len) }
                    casts[s]?.flick = (x, y)
                    if c.dir != nil || len > 0.2 {
                        casts[s]?.dir = (x, y)
                        pushCast(s)
                    }
                }
            }
            return false
        case .rightMouseDown:
            cancelCasts()
            return true
        case .scrollWheel:
            let step = Double(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.01 : 0.08)
            for (s, c) in casts where c.aimed {
                config.bindings[c.index].cast = min(max((config.bindings[c.index].cast ?? 1) * exp(step), 0.2), 4)
                pushCast(s)
            }
            save()
            return true
        default:
            return false
        }
    }

    /// Tab: who picks the target. Off, the trackpad aims. On, the trackpad is ignored and a skill press goes out plain,
    /// so the game's own targeting decides. I J K L aim by hand in both.
    @objc func toggleGameAim() {
        config.gameAim = config.gameAim == true ? nil : true
        padOrigin = nil
        padAim = nil
        padTrail.removeAll()
        showAim()
        save()
        updateTitle()
        screen.announce(config.gameAim == true ? "Game aim" : "Trackpad aim")
    }

    @objc func toggleMouseCast() {
        liftAll()
        config.mouseCast = config.mouseCast == true ? nil : true
        save()
    }

    // MARK: aiming

    /// Aiming: the cursor hides and stays put, mouse moves swipe the aim area, mouse buttons press their spots.
    func setAiming(_ on: Bool) {
        guard on != aiming else { return }
        aiming = on
        if on {
            let r = window.convertToScreen(screen.convert(screen.bounds, to: nil))
            let top = NSScreen.screens.first?.frame.maxY ?? r.maxY
            CGWarpMouseCursorPosition(CGPoint(x: r.midX, y: top - r.midY))  // over the picture, so clicks come here
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
        } else {
            if let f = fingers.drop(Controller.aimSource) { helper?.send("u \(f)") }
            for k in 0..<5 { _ = liftSpots(key: leftMouse + UInt16(k)) }
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        updateTitle()
        screen.redraw()
    }

    /// Mouse monitor. Returns true when aiming used the event.
    private func aimMouse(_ e: NSEvent) -> Bool {
        guard aiming, !editing, NSApp.modalWindow == nil else { return false }
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            aimMove(Double(e.deltaX), Double(e.deltaY))
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            mouseButton(leftMouse + UInt16(e.buttonNumber), down: true)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            mouseButton(leftMouse + UInt16(e.buttonNumber), down: false)
        default:
            return false
        }
        return true
    }

    /// One mouse move while aiming (Mac points, picture orientation, y down).
    func aimMove(_ dx: Double, _ dy: Double) {
        guard aiming, let b = config.bindings.first(where: { $0.aim != nil && active($0) }), let aim = b.aim else { return }
        guard let f = fingers.held[Controller.aimSource] else {
            if let f = fingers.take(Controller.aimSource) {  // the first move lands the finger
                aimAt = aimLanding(b, toward: (dx, dy))
                touch(f, aimAt.0, aimAt.1)
            }
            return
        }
        if let next = aimStep(from: aimAt, center: (b.x, b.y), delta: (dx, dy), aim: aim, rotation: config.rotation,
                              phonePoints: phonePoints) {
            aimAt = next
            touch(f, next.0, next.1)
        } else {  // out of the aim circle: lift and land again at the center, like a thumb starting a new swipe
            _ = fingers.drop(Controller.aimSource)
            helper?.send("u \(f)")
            if let g = fingers.take(Controller.aimSource) {
                aimAt = aimLanding(b, toward: (dx, dy))
                touch(g, aimAt.0, aimAt.1)
            }
        }
    }

    /// Where a new aim swipe lands: on the side of the area away from the mouse's direction, half way to the ring,
    /// so the swipe has room to run (a thumb re-plants behind its direction of travel). Plus human variance.
    private func aimLanding(_ b: Binding, toward d: (Double, Double)) -> (Double, Double) {
        var x = b.x, y = b.y
        let (nx, ny) = toNativeDirection(d.0, d.1, config.rotation)
        let len = (nx * nx + ny * ny).squareRoot()
        if let aim = b.aim, len > 0 {
            let p = phonePoints, back = aim.radius * p.0 * 0.5
            x -= nx / len * back / p.0
            y -= ny / len * back / p.1
        }
        return vary(min(max(x, 0), 1), min(max(y, 0), 1), source: Controller.aimSource)
    }

    /// A mouse button while aiming presses the spots bound to it (LMB fire, RMB scope, ...).
    func mouseButton(_ code: UInt16, down: Bool) {
        if down {
            if aiming { pressSpots(key: code) }
        } else {
            _ = liftSpots(key: code)
        }
    }

    /// PLAY: a key of a joystick moves that joystick's finger. Returns false when no joystick uses the key.
    /// A press goes to the joystick of the live layer; a release goes to whichever joystick holds the key.
    private func stickKey(_ code: UInt16, down: Bool) -> Bool {
        let found = down ? config.bindings.firstIndex(where: { $0.stick?.keys.contains(code) == true && active($0) })
            : stickKeys.first(where: { $0.value.contains(code) })?.key
        guard let i = found else { return false }
        var held = stickKeys[i, default: []]
        if down { held.insert(code) } else { held.remove(code) }
        stickKeys[i] = held
        let source = Controller.stickSource + i
        if held.isEmpty {
            if let f = fingers.drop(source) { helper?.send("u \(f)") }
            offsets[source] = nil
        } else if let f = fingers.held[source] {
            if !stickSettling.contains(i) { moveStick(i, f) }  // else the pending first move uses the new keys
        } else if let f = fingers.take(source) {
            // Down at the center, then move one display frame later: a floating joystick takes its origin from
            // where the finger lands, and iOS would merge two positions sent within one frame. Spread shifts the
            // whole stick for this touch, so the push distance stays exact.
            let b = config.bindings[i]
            let (cx, cy) = vary(b.x, b.y, source: source)
            offsets[source] = (cx - b.x, cy - b.y)
            touch(f, cx, cy)
            stickSettling.insert(i)
            after(0.02) {
                self.stickSettling.remove(i)
                if self.fingers.held[source] == f { self.moveStick(i, f) }
            }
        }
        screen.highlight()
        return true
    }

    private func moveStick(_ i: Int, _ finger: Int) {
        let aspect = Double(screen.native.width / screen.native.height)
        let (x, y) = stickPoint(config.bindings[i], stickKeys[i, default: []], rotation: config.rotation, aspect: aspect)
        let o = offsets[Controller.stickSource + i] ?? (0, 0)
        touch(finger, min(max(x + o.0, 0), 1), min(max(y + o.1, 0), 1))
    }

    /// EDIT: the key pressed after a click binds the clicked spot or tap marker. Esc cancels. Delete removes the
    /// marker or joystick. A joystick keeps its keys, and its keys cannot be bound to taps.
    private func bindKey(_ e: NSEvent) {
        defer {
            pending = nil
            selected = nil
            screen.redraw()
        }
        guard let spot = pending ?? selected.map({ (config.bindings[$0].x, config.bindings[$0].y) }) else { return }
        switch e.keyCode {
        case 53:  // Esc
            return
        case 51, 117:  // Delete, Forward Delete
            if let i = selected { config.bindings.remove(at: i) }
        default:
            if let i = selected, !config.bindings[i].isSpot { return }  // joysticks and aim areas keep their keys
            let layer = selected.map { config.bindings[$0].layer } ?? editLayer
            let overlap = { (a: String?) in a == nil || layer == nil || a == layer }
            if e.keyCode == Controller.aimKey
                || config.bindings.contains(where: { $0.stick?.keys.contains(e.keyCode) == true && overlap($0.layer) }) {
                NSSound.beep()  // taken by a joystick in the same layer, or the aim toggle
                return
            }
            let quick = selected.map { config.bindings[$0].tap } ?? nil
            if let i = selected { config.bindings.remove(at: i) }  // a selected spot changes its key
            // A key may touch several spots (BlueStacks style): a new spot adds to the key, it does not move it.
            config.bindings.append(Binding(key: e.keyCode, label: keyLabel(e), x: spot.0, y: spot.1, tap: quick, layer: layer))
        }
        save()
    }

    func mouse(_ phase: Phase, at p: CGPoint) {
        let (x, y) = screen.nativePoint(p)
        if editing {
            switch phase {
            case .down:
                selected = screen.marker(at: p)
                resizing = selected.map { screen.onRing($0, p) } ?? false
                if let i = selected { grab = (config.bindings[i].x - x, config.bindings[i].y - y) }
                pending = selected == nil && screen.picture.contains(p) ? (x, y) : nil
            case .drag:
                guard let i = selected else { break }
                if resizing {
                    let r = screen.radius(at: p, around: i)
                    config.bindings[i].stick?.radius = r
                    config.bindings[i].aim?.radius = r
                } else {
                    config.bindings[i].x = min(max(x + grab.0, 0), 1)
                    config.bindings[i].y = min(max(y + grab.1, 0), 1)
                }
            case .up:
                if selected != nil { save() }
            }
            screen.redraw()
            return
        }
        switch phase {
        case .down:
            // In a fight the trackpad aims, so a click then is an accident, not a tap on the phone.
            if Trackpad.running, config.mouseCast != true, padAim != nil, now - lastKey < 0.8 || !stickKeys.values.allSatisfy(\.isEmpty) { break }
            if screen.picture.contains(p), let f = fingers.take(Controller.mouseSource) { touch(f, x, y) }
        case .drag:
            if let f = fingers.held[Controller.mouseSource] { touch(f, x, y) }
        case .up:
            if let f = fingers.drop(Controller.mouseSource) { helper?.send("u \(f)") }
        }
    }

    private func touch(_ finger: Int, _ x: Double, _ y: Double) {
        helper?.send("d \(finger) \(Int(x * 65535)) \(Int(y * 65535))")
    }

    private func liftAll() {
        stickKeys.removeAll()
        stickSettling.removeAll()
        offsets.removeAll()
        casts.removeAll()
        castKeys.removeAll()
        padOrigin = nil
        padAim = nil
        screen?.showAim(nil)
        guard !fingers.held.isEmpty else { return }
        fingers.dropAll()
        helper?.send("r")
        screen.redraw()
    }

    // MARK: menu

    private func buildMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit KeyMirror", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let control = NSMenu(title: "Control")
        let items: [(String, Selector, String)] = [
            ("Edit Mappings", #selector(toggleEdit), "e"), ("Rotate Picture", #selector(rotate), "r"),
            ("Reconnect iPhone", #selector(reconnect), "2"),
        ]
        for (title, action, key) in items {
            control.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        control.addItem(.separator())
        control.addItem(withTitle: "Add WASD Joystick", action: #selector(addWASD), keyEquivalent: "j").target = self
        let arrows = control.addItem(withTitle: "Add Arrow-Key Joystick", action: #selector(addArrows), keyEquivalent: "j")
        arrows.keyEquivalentModifierMask = [.command, .option]
        arrows.target = self
        control.addItem(withTitle: "Add Aim Area (Mouse Look)", action: #selector(addAim), keyEquivalent: "l").target = self
        control.addItem(withTitle: "Bind Left Click Here", action: #selector(bindLeftClick), keyEquivalent: "b").target = self
        control.addItem(withTitle: "Quick Tap (Not Hold)", action: #selector(toggleQuickTap), keyEquivalent: "t").target = self
        control.addItem(.separator())
        control.addItem(withTitle: "Show Screen While Playing", action: #selector(togglePlayVideo), keyEquivalent: "").target = self
        control.addItem(withTitle: "Skill Swipe…", action: #selector(showSwipePanel), keyEquivalent: "k").target = self
        control.addItem(withTitle: "Let the Game Aim (Tab)", action: #selector(toggleGameAim), keyEquivalent: "").target = self
        control.addItem(withTitle: "Aim Skills at the Mouse", action: #selector(toggleMouseCast), keyEquivalent: "m").target = self
        control.addItem(withTitle: "Aim Sensitivity Down", action: #selector(aimDown), keyEquivalent: "[").target = self
        control.addItem(withTitle: "Aim Sensitivity Up", action: #selector(aimUp), keyEquivalent: "]").target = self
        let profiles = NSMenu(title: "Profiles")
        profiles.delegate = self  // rebuilt each time it opens: menuNeedsUpdate
        let bar = NSMenu()
        for menu in [appMenu, profiles, control] {
            let item = NSMenuItem()
            item.submenu = menu
            bar.addItem(item)
        }
        NSApp.mainMenu = bar
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleEdit): item.state = editing ? .on : .off
        case #selector(togglePlayVideo): item.state = config.playVideo == true ? .on : .off
        case #selector(toggleGameAim): item.state = config.gameAim == true ? .on : .off
        case #selector(toggleMouseCast): item.state = config.mouseCast == true ? .on : .off
        case #selector(toggleQuickTap):
            item.state = selected.map { config.bindings[$0].tap == true } == true ? .on : .off
            return editing && selected.map { config.bindings[$0].isSpot } == true
        case #selector(bindLeftClick):
            return editing && (pending != nil || selected.map { config.bindings[$0].isSpot } == true)
        default: break
        }
        return true
    }

    // MARK: profiles

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Profiles" else { return }
        menu.removeAllItems()
        for name in Profiles.names() {
            let item = menu.addItem(withTitle: name, action: #selector(switchProfile(_:)), keyEquivalent: "")
            item.representedObject = name
            item.state = name == config.profile ? .on : .off
            item.target = self
        }
        menu.addItem(.separator())
        let actions: [(String, Selector)] = [
            ("New Profile…", #selector(newProfile)), ("Rename Profile…", #selector(renameProfile)),
            ("Delete Profile…", #selector(deleteProfile)), ("Export Profile…", #selector(exportProfile)),
            ("Import Profile…", #selector(importProfile)),
        ]
        for (title, action) in actions { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
    }

    @objc func switchProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, name != config.profile else { return }
        do { open(name, try Profiles.load(name)) } catch { alert("Cannot open profile \(name)", error.localizedDescription) }
    }

    /// Makes `layout` the current controls, under profile `name`. The profile left behind keeps its latest state.
    private func open(_ name: String, _ layout: Layout) {
        setAiming(false)
        liftAll()
        save()
        config.use(layout)
        config.profile = name
        pending = nil
        selected = nil
        save()
        screen.relayout()
        fitWindow()
        updateTitle()
    }

    @objc func newProfile() {
        setAiming(false)
        guard let name = ask("New profile (one per game)", "Game") else { return }
        open(uniqueName(name, taken: Profiles.names()), Layout(rotation: config.rotation, spread: config.spread))
        if !editing { toggleEdit() }
    }

    @objc func renameProfile() {
        setAiming(false)
        let old = config.profile ?? "Default"
        guard let name = ask("Rename profile \"\(old)\"", old), name != old else { return }
        guard !Profiles.names().contains(name) else { return alert("A profile named \(name) exists", "Choose another name.") }
        config.profile = name
        save()  // the new file first, then the old one goes
        if FileManager.default.fileExists(atPath: Profiles.url(name).path) { try? FileManager.default.removeItem(at: Profiles.url(old)) }
        updateTitle()
    }

    @objc func deleteProfile() {
        setAiming(false)
        let name = config.profile ?? "Default"
        let a = NSAlert()
        a.messageText = "Delete profile \"\(name)\"?"
        a.informativeText = "Its controls are removed for good. Export it first to keep a copy."
        a.alertStyle = .warning
        a.addButton(withTitle: "Delete")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        liftAll()
        try? FileManager.default.removeItem(at: Profiles.url(name))
        let next = Profiles.names().first ?? "Default"
        config.use((try? Profiles.load(next)) ?? Layout(rotation: config.rotation))
        config.profile = next
        pending = nil
        selected = nil
        save()
        screen.relayout()
        fitWindow()
        updateTitle()
    }

    /// Writes the current profile to a .keymirror.json file to share.
    @objc func exportProfile() {
        setAiming(false)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(config.profile ?? "Default").keymirror.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try encodeLayout(config.layout).write(to: url, options: .atomic) } catch { alert("Cannot export", error.localizedDescription) }
    }

    /// Reads a shared .keymirror.json file into a new profile and opens it.
    @objc func importProfile() {
        setAiming(false)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let layout = try decodeLayout(Data(contentsOf: url)).sanitized()
            var base = url.lastPathComponent
            for suffix in [".json", ".keymirror"] where base.hasSuffix(suffix) { base = String(base.dropLast(suffix.count)) }
            let name = uniqueName(base, taken: Profiles.names())
            try Profiles.save(layout, as: name)
            open(name, layout)
        } catch {
            alert("Cannot import \(url.lastPathComponent)", "It is not a KeyMirror profile: \(error.localizedDescription)")
        }
    }

    private func ask(_ title: String, _ value: String) -> String? {
        let a = NSAlert()
        a.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = value
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let s = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    @objc func aimDown() { stepAim(-0.1) }
    @objc func aimUp() { stepAim(0.1) }

    /// Aim sensitivity from the keyboard, in any mode: ⌘[ and ⌘]. The panel has the same as a slider.
    private func stepAim(_ d: Double) {
        guard let i = config.bindings.firstIndex(where: { $0.aim != nil }) else { return NSSound.beep() }
        let v = min(max((config.bindings[i].aim!.speed + d) * 20, 4), 80).rounded() / 20
        config.bindings[i].aim?.speed = v
        save()
        setStatus(String(format: "aim sensitivity %.2f×", v))
        updatePanel()
    }

    // MARK: editor panel

    private var panel: NSPanel?
    private var quickBox: NSButton!, layerSeg: NSSegmentedControl!, aimSlider: NSSlider!, varSlider: NSSlider!
    private var aimLabel: NSTextField!, varLabel: NSTextField!, selLabel: NSTextField!

    /// The EDIT side panel: what to do, in words, plus the per-game sliders.
    private func buildPanel() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 640), styleMask: [.titled, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = "Edit controls"
        p.becomesKeyOnlyIfNeeded = true  // its buttons never take the keys away from the picture
        func text(_ s: String, size: CGFloat = 12, bold: Bool = false) -> NSTextField {
            let t = NSTextField(wrappingLabelWithString: s)
            t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
            t.preferredMaxLayoutWidth = 268
            return t
        }
        func button(_ s: String, _ a: Selector) -> NSButton {
            let b = NSButton(title: s, target: self, action: a)
            b.bezelStyle = .rounded
            return b
        }
        quickBox = NSButton(checkboxWithTitle: "Quick tap: lift after ~50 ms even when the key stays down", target: self, action: #selector(toggleQuickTap))
        layerSeg = NSSegmentedControl(labels: ["Both", "On foot", "Vehicle"], trackingMode: .selectOne, target: self, action: #selector(layerChanged(_:)))
        aimSlider = NSSlider(value: 1, minValue: 0.2, maxValue: 4, target: self, action: #selector(aimChanged(_:)))
        varSlider = NSSlider(value: 0, minValue: 0, maxValue: 12, target: self, action: #selector(varianceChanged(_:)))
        aimLabel = text("")
        varLabel = text("")
        selLabel = text("", bold: true)
        let views: [NSView] = [
            text("1 · Buttons", size: 13, bold: true),
            text("Click a spot on the phone picture, then press a key. That key now touches that spot: tap the key for a tap, hold the key to hold. One key can touch several spots. Right-click a spot for the right mouse button."),
            text("2 · Joystick, aim, fire", size: 13, bold: true),
            text("Click the game's control first, then:", size: 11),
            button("WASD joystick  ⌘J", #selector(addWASD)),
            button("Arrow-key joystick  ⌥⌘J", #selector(addArrows)),
            button("Aim area for mouse look  ⌘L", #selector(addAim)),
            button("Left click fires here  ⌘B", #selector(bindLeftClick)),
            text("Drag a control to move it, drag a ring to resize it.", size: 11),
            selLabel, quickBox,
            text("Works in:", size: 11), layerSeg,
            button("Delete selected", #selector(deleteSelected)),
            text("3 · This game", size: 13, bold: true),
            aimLabel, aimSlider, varLabel, varSlider,
            text("Play: ` aims (mouse turns the camera), Esc stops. Caps Lock on: vehicle keys. ⌘R turns the picture. ⌘E: done.", size: 11),
        ]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 14, right: 16)
        for v: NSView in [aimSlider, varSlider, layerSeg] { v.widthAnchor.constraint(equalToConstant: 268).isActive = true }
        p.contentView = stack
        p.setContentSize(stack.fittingSize)
        panel = p
    }

    /// Shows the panel beside the window in EDIT, hides it in PLAY.
    private func showPanel(_ on: Bool) {
        if panel == nil { buildPanel() }
        guard let panel else { return }
        if on {
            let f = window.frame, size = panel.frame.size
            let room = (NSScreen.main?.visibleFrame.maxX ?? f.maxX + size.width + 8) - f.maxX
            panel.setFrameTopLeftPoint(NSPoint(x: room > size.width + 8 ? f.maxX + 8 : f.minX - size.width - 8, y: f.maxY))
            window.addChildWindow(panel, ordered: .above)
            updatePanel()
        } else {
            window.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    func updatePanel() {
        guard let panel, panel.isVisible || editing else { return }
        let sel = selected.flatMap { config.bindings.indices.contains($0) ? config.bindings[$0] : nil }
        selLabel.stringValue = sel.map { b in
            "Selected: " + (b.stick != nil ? "joystick \(b.label)" : b.aim != nil ? "aim area" : "\(b.label) button")
        } ?? "Selected: nothing (click a control)"
        quickBox.isEnabled = sel?.isSpot == true
        quickBox.state = sel?.tap == true ? .on : .off
        let layer = sel != nil ? sel!.layer : editLayer
        layerSeg.selectedSegment = layer == "foot" ? 1 : layer == "vehicle" ? 2 : 0
        let aim = config.bindings.first(where: { $0.aim != nil })?.aim
        aimSlider.isEnabled = aim != nil
        aimSlider.doubleValue = aim?.speed ?? 1
        aimLabel.stringValue = aim.map { String(format: "Aim sensitivity: %.2f× (this app's own; ⌘[ ⌘] in play)", $0.speed) }
            ?? "Aim sensitivity: add an aim area first"
        let v = config.spread ?? 0
        varSlider.doubleValue = v
        varLabel.stringValue = v == 0 ? "Human variance: off (every touch exact)"
            : String(format: "Human variance: ~%.1f pt, each touch lands like a thumb", v)
    }

    @objc func layerChanged(_ s: NSSegmentedControl) {
        let layer: String? = [nil, "foot", "vehicle"][max(s.selectedSegment, 0)]
        if let i = selected, config.bindings.indices.contains(i) {
            config.bindings[i].layer = layer
            save()
        } else {
            editLayer = layer
        }
        screen.redraw()
    }

    @objc func aimChanged(_ s: NSSlider) {
        guard let i = config.bindings.firstIndex(where: { $0.aim != nil }) else { return }
        config.bindings[i].aim?.speed = (s.doubleValue * 20).rounded() / 20
        save()
        updatePanel()
    }

    @objc func varianceChanged(_ s: NSSlider) {
        let v = (s.doubleValue * 2).rounded() / 2
        config.spread = v == 0 ? nil : v
        habits.removeAll()
        save()
        updatePanel()
    }

    @objc func deleteSelected() {
        guard editing, let i = selected, config.bindings.indices.contains(i) else { return NSSound.beep() }
        config.bindings.remove(at: i)
        selected = nil
        pending = nil
        save()
        screen.redraw()
    }

    /// Adds the aim area (one per layout) at the clicked spot, or right of the middle. Drag to move, ring to resize.
    @objc func addAim() {
        if !editing { toggleEdit() }
        let r = screen.picture
        let spot = pending ?? screen.nativePoint(CGPoint(x: r.midX + r.width / 4, y: r.midY))
        let speed = config.bindings.first(where: { $0.aim != nil })?.aim?.speed ?? 1
        config.bindings.removeAll { $0.aim != nil }
        config.bindings.append(Binding(key: .max, label: "AIM", x: spot.0, y: spot.1, aim: Aim(radius: 0.25, speed: speed)))
        pending = nil
        selected = config.bindings.count - 1
        save()
        screen.redraw()
    }

    /// EDIT: binds the left mouse button (fire while aiming) to the clicked spot or the selected marker.
    @objc func bindLeftClick() { bindMouseButton(leftMouse, at: nil) }

    /// EDIT: binds a mouse button to the spot at p (right/middle click), or to the clicked spot or selected marker.
    func bindMouseButton(_ code: UInt16, at p: CGPoint?) {
        guard editing else { return }
        var spot = pending
        var quick: Bool? = nil
        if let i = selected, config.bindings[i].isSpot {
            spot = (config.bindings[i].x, config.bindings[i].y)
            quick = config.bindings[i].tap
            config.bindings.remove(at: i)
        }
        if let p, screen.picture.contains(p) { spot = screen.nativePoint(p) }
        guard let spot else { return NSSound.beep() }
        config.bindings.append(Binding(key: code, label: mouseLabel(code), x: spot.0, y: spot.1, tap: quick, layer: editLayer))
        pending = nil
        selected = nil
        save()
        screen.redraw()
    }

    /// EDIT: the selected marker taps quickly (lifts after 50 ms) instead of holding while its key is held.
    @objc func toggleQuickTap() {
        guard editing, let i = selected, config.bindings[i].isSpot else { return NSSound.beep() }
        config.bindings[i].tap = config.bindings[i].tap == true ? nil : true
        save()
        screen.redraw()
    }

    @objc func toggleEdit() {
        setAiming(false)
        liftAll()
        editing.toggle()
        pending = nil
        selected = nil
        if wantVideo != helperVideo { startHelper() }  // the screen picture on for EDIT, off for PLAY (iPhone)
        showPanel(editing)
        updateTitle()
        screen.redraw()
    }

    @objc func togglePlayVideo() {
        config.playVideo = config.playVideo == true ? nil : true
        save()
        if wantVideo != helperVideo { startHelper() }
    }

    @objc func rotate() {
        liftAll()
        config.rotation = (config.rotation + 90) % 360
        save()
        screen.relayout()
        fitWindow()
    }

    @objc func addWASD() { addStick(keys: [13, 0, 1, 2], label: "WASD") }
    @objc func addArrows() { addStick(keys: [126, 123, 125, 124], label: "↑←↓→") }

    /// Adds a joystick at the clicked spot, or in the middle of the picture. Drag it to move it, drag its ring to resize.
    private func addStick(keys: [UInt16], label: String) {
        if !editing { toggleEdit() }
        let r = screen.picture
        let spot = pending ?? screen.nativePoint(CGPoint(x: r.midX, y: r.midY))
        config.bindings.removeAll { $0.stick?.keys == keys && $0.layer == editLayer }
        config.bindings.append(Binding(key: .max, label: label, x: spot.0, y: spot.1, stick: Stick(keys: keys, radius: 0.12), layer: editLayer))
        pending = nil
        selected = config.bindings.count - 1
        save()
        screen.redraw()
    }

    @objc func reconnect() { startHelper() }

    /// Sizes the window to the picture's aspect ratio and keeps its longer side.
    private func fitWindow() {
        let s = screen.shownSize
        window.contentAspectRatio = s
        let current = window.contentView?.bounds.size ?? s
        let k = max(current.width, current.height) / max(s.width, s.height)
        window.setContentSize(NSSize(width: (s.width * k).rounded(), height: (s.height * k).rounded()))
    }

    private func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(work) }
    }
}
