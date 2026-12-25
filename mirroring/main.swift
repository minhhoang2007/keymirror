// KeyMirror: map keyboard keys to touches on the iPhone Mirroring window.
// Menu bar app. Ctrl+Opt+K toggles mapping, Ctrl+Opt+E opens the layout editor.

import Cocoa
import ApplicationServices
import CoreMedia
import ScreenCaptureKit

// MARK: - Debug log (only when ~/Applications/KeyMirror/debug.on exists)

let debugDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/KeyMirror")
let debugOn = FileManager.default.fileExists(atPath: debugDir.appendingPathComponent("debug.on").path)
func dlog(_ s: String) {
    guard debugOn else { return }
    let url = debugDir.appendingPathComponent("debug.log")
    let line = "\(Date()) \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Model

enum Kind: String, Codable { case tap, swipe, joystick }

struct Binding: Codable {
    var id: UUID = UUID()
    var kind: Kind
    var keyCode: Int
    var label: String
    var x: Double
    var y: Double
    var x2: Double = 0      // swipe end
    var y2: Double = 0
    var r: Double = 0.12    // joystick radius, fraction of window width
    var role: String?       // MOBA profiles: "attack" repeats while held, "skill" can be aimed
}

struct Profile: Codable {
    var name: String
    var bindings: [Binding] = []
    var moba: Bool?         // use MobaDriver
    var tapMs: Int?         // MOBA tap length
    var phoneSpace: Bool?   // positions are fractions of the phone screen, not of the window

    static let windowSpaceStart: [Int: (Double, Double)] = [
        -1: (0.168, 0.823), 49: (0.840, 0.866), 38: (0.698, 0.890), 40: (0.749, 0.733), 37: (0.835, 0.642),
        18: (0.656, 0.804), 19: (0.713, 0.638), 20: (0.796, 0.547), 3: (0.612, 0.890), 4: (0.543, 0.890), 11: (0.473, 0.890),
    ]

    // The first version stored window fractions, which drift when the window is resized
    // because its toolbar strip keeps the same height.
    mutating func moveToPhoneSpace() {
        let fresh = Profile.lienQuan().bindings
        for i in bindings.indices {
            let b = bindings[i]
            if let o = Profile.windowSpaceStart[b.keyCode], abs(o.0 - b.x) < 0.002, abs(o.1 - b.y) < 0.002,
               let f = fresh.first(where: { $0.keyCode == b.keyCode }) {
                bindings[i].x = f.x; bindings[i].y = f.y; bindings[i].r = f.r
                continue
            }
            bindings[i].x = (b.x * 482 - 8) / 466
            bindings[i].y = (b.y * 261 - 38) / 215
            bindings[i].x2 = (b.x2 * 482 - 8) / 466
            bindings[i].y2 = (b.y2 * 261 - 38) / 215
        }
        phoneSpace = true
    }

    // Positions read off a 19.5:9 phone in landscape, as fractions of the phone screen.
    static func lienQuan() -> Profile {
        func key(_ code: Int, _ label: String, _ x: Double, _ y: Double, _ role: String? = nil) -> Binding {
            var b = Binding(kind: .tap, keyCode: code, label: label, x: x, y: y)
            b.role = role
            return b
        }
        var stick = Binding(kind: .joystick, keyCode: -1, label: "WASD", x: 0.173, y: 0.777)
        stick.r = 0.078
        var p = Profile(name: "Liên Quân")
        p.moba = true
        p.phoneSpace = true
        p.bindings = [
            stick,
            key(49, "Space", 0.842, 0.853, "attack"),
            key(38, "J", 0.699, 0.874, "skill"),
            key(40, "K", 0.750, 0.686, "skill"),
            key(37, "L", 0.836, 0.584, "skill"),
            key(18, "1", 0.657, 0.777),   // level up J
            key(19, "2", 0.713, 0.581),   // level up K
            key(20, "3", 0.796, 0.479),   // level up L
            key(3, "F", 0.615, 0.877, "skill"),
            key(4, "H", 0.543, 0.877),
            key(11, "B", 0.474, 0.877),
        ]
        return p
    }
}

struct Config: Codable {
    var profiles: [Profile] = [Profile(name: "Default")]
    var current: Int = 0
    var showLabels: Bool = true
    var fullScreen: Bool?   // on unless turned off
    var mobaAdded: Bool?    // the MOBA layout is added once, on first launch
}

final class ConfigStore {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/KeyMirror")
    static let file = dir.appendingPathComponent("config.json")
    var cfg = Config()

    init() { load() }

    func load() {
        if let d = try? Data(contentsOf: Self.file),
           let c = try? JSONDecoder().decode(Config.self, from: d),
           !c.profiles.isEmpty {
            cfg = c
            if cfg.current < 0 || cfg.current >= cfg.profiles.count { cfg.current = 0 }
        }
        if cfg.mobaAdded != true { addMoba() }
        var moved = false
        for i in cfg.profiles.indices where cfg.profiles[i].moba == true && cfg.profiles[i].phoneSpace != true {
            cfg.profiles[i].moveToPhoneSpace()
            moved = true
        }
        if moved { save() }
    }

    func addMoba() {
        cfg.profiles.append(Profile.lienQuan())
        cfg.current = cfg.profiles.count - 1
        cfg.mobaAdded = true
        save()
    }

    var profile: Profile { cfg.profiles[cfg.current] }

    func save() {
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(cfg) { try? d.write(to: Self.file) }
    }

    var bindings: [Binding] {
        get { cfg.profiles[cfg.current].bindings }
        set { cfg.profiles[cfg.current].bindings = newValue; save() }
    }

    // change without writing to disk (used while dragging)
    func mutate(_ i: Int, _ f: (inout Binding) -> Void) {
        guard i >= 0 && i < cfg.profiles[cfg.current].bindings.count else { return }
        f(&cfg.profiles[cfg.current].bindings[i])
    }
}

// MARK: - iPhone Mirroring window

enum Mirror {
    static let bundleIDs: Set<String> = ["com.apple.ScreenContinuity"]

    static func app() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { a in
            if let b = a.bundleIdentifier, bundleIDs.contains(b) { return true }
            return a.localizedName == "iPhone Mirroring"
        }
    }

    static func isFront() -> Bool {
        guard let f = NSWorkspace.shared.frontmostApplication, let a = app() else { return false }
        return f.processIdentifier == a.processIdentifier
    }

    // window bounds in global CG coordinates (origin top-left of main screen)
    static func rect() -> CGRect? { info()?.rect }

    // refreshed by the app's timer, so a key press does not wait for a window list
    static var cachedPhone: CGRect?

    // the phone picture inside the window: toolbar strip on top, thin border on the other sides
    static func phone(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX + 8, y: r.minY + 38, width: r.width - 16, height: r.height - 46)
    }

    static func info() -> (rect: CGRect, id: CGWindowID)? {
        guard let pid = app()?.processIdentifier else { return nil }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: (rect: CGRect, id: CGWindowID)?
        for w in list {
            guard let p = w[kCGWindowOwnerPID as String] as? pid_t, p == pid,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if r.width < 120 || r.height < 120 { continue }
            let id = CGWindowID((w[kCGWindowNumber as String] as? Int) ?? 0)
            if best == nil || r.width * r.height > best!.rect.width * best!.rect.height { best = (r, id) }
        }
        return best
    }
}

// MARK: - Full screen

let ownEvent: Int64 = 0x4B4D   // marks mouse events KeyMirror posts itself

// iPhone Mirroring stops zooming at about half the screen. This shows a live, enlarged copy
// of it on top of everything. The real window stays underneath and still gets the touches,
// so the copy lets all mouse events through.
final class FullScreen: NSObject, SCStreamOutput, SCStreamDelegate {
    private(set) var on = false
    private(set) var shown = false
    private(set) var picture = NSRect.zero      // Cocoa coordinates
    private let window: NSWindow
    private let layer = CALayer()
    private let q = DispatchQueue(label: "keymirror.capture")
    private var cap: SCStream?
    private var streamSize = CGSize.zero
    private var frame: CVPixelBuffer?
    private var starting = false

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                          styleMask: .borderless, backing: .buffered, defer: false)
        super.init()
        // Not opaque on purpose: an opaque window would count as covering iPhone Mirroring,
        // which may then stop drawing.
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.995)
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: 25)   // above the menu bar and Dock
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = NSView(frame: window.contentView!.bounds)
        v.wantsLayer = true
        window.contentView = v
        layer.contentsGravity = .resize
        layer.masksToBounds = true
        v.layer?.addSublayer(layer)
    }

    func toggle() {
        if on { on = false; hide() } else { turnOn() }
    }

    func turnOn() {
        if !CGPreflightScreenCaptureAccess() {
            dlog("full: no screen recording access")
            _ = CGRequestScreenCaptureAccess()
            return
        }
        on = true
    }

    // called from the app's timer
    func update(_ win: (rect: CGRect, id: CGWindowID)?, visible: Bool) {
        guard on, visible, let win = win, let screen = NSScreen.screens.first else { hide(); return }
        let phone = Mirror.phone(win.rect)
        let f = screen.frame
        let k = min(f.width / phone.width, f.height / phone.height)
        let w = phone.width * k, h = phone.height * k
        let pic = NSRect(x: f.minX + (f.width - w) / 2, y: f.minY + (f.height - h) / 2, width: w, height: h)
        if picture != pic || !shown {
            picture = pic
            window.setFrame(f, display: true)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = CGRect(x: pic.minX - f.minX, y: pic.minY - f.minY, width: w, height: h)
            layer.contentsRect = CGRect(x: 8 / win.rect.width, y: 8 / win.rect.height,
                                        width: phone.width / win.rect.width, height: phone.height / win.rect.height)
            CATransaction.commit()
        }
        if cap != nil, abs(streamSize.width - win.rect.width) > 1 || abs(streamSize.height - win.rect.height) > 1 { stop() }
        if cap == nil, !starting { start(win.id, win.rect.size) }
        if !shown, frame != nil { window.orderFrontRegardless(); shown = true }
    }

    // a click on the big picture, moved to the same spot in the real window (CG coordinates)
    func toReal(_ p: CGPoint) -> CGPoint? {
        guard shown, let ph = Mirror.cachedPhone, let sh = NSScreen.screens.first?.frame.height else { return nil }
        let top = sh - picture.maxY
        let x = Double((p.x - picture.minX) / picture.width), y = Double((p.y - top) / picture.height)
        return CGPoint(x: Double(ph.minX) + min(max(x, 0), 1) * Double(ph.width),
                       y: Double(ph.minY) + min(max(y, 0), 1) * Double(ph.height))
    }

    private func hide() {
        if shown { window.orderOut(nil); shown = false }
        stop()
    }

    private func stop() {
        cap?.stopCapture(completionHandler: { _ in })
        cap = nil
        frame = nil
        layer.contents = nil
    }

    private func start(_ id: CGWindowID, _ size: CGSize) {
        starting = true
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            DispatchQueue.main.async {
                self.starting = false
                guard self.on, let w = content?.windows.first(where: { $0.windowID == id }) else {
                    dlog("full: window not found \(String(describing: error))")
                    return
                }
                let cfg = SCStreamConfiguration()
                cfg.width = Int(size.width * 2)
                cfg.height = Int(size.height * 2)
                cfg.minimumFrameInterval = CMTimeMake(value: 1, timescale: 60)
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.ignoreShadowsSingleWindow = true
                cfg.queueDepth = 4
                let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg, delegate: self)
                do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q) } catch {
                    dlog("full: output \(error)")
                    return
                }
                self.cap = s
                self.streamSize = size
                s.startCapture(completionHandler: { e in dlog("full: started error=\(String(describing: e))") })
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async {
            guard self.cap === stream else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.contents = surface
            CATransaction.commit()
            self.frame = pb   // keeps the surface from being reused while it is on screen
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        dlog("full: stopped \(error)")
        DispatchQueue.main.async { if self.cap === stream { self.stop() } }
    }
}

// MARK: - Synthetic touches (one finger = the mouse pointer)

final class Touch {
    static let shared = Touch()
    private let q = DispatchQueue(label: "keymirror.touch")
    private let src = CGEventSource(stateID: .hidSystemState)
    private var down: CGPoint?      // current finger position when pressed
    private var saved: CGPoint?     // real cursor position to restore

    private func post(_ t: CGEventType, _ p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: src, mouseType: t,
                              mouseCursorPosition: p, mouseButton: .left) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.setIntegerValueField(.eventSourceUserData, value: ownEvent)
        e.post(tap: .cghidEventTap)
        dlog("post mouse type=\(t.rawValue) at=\(p)")
    }

    private func _press(_ p: CGPoint) {
        if down != nil { _release(restore: false) }
        if saved == nil { saved = CGEvent(source: nil)?.location }
        post(.mouseMoved, p)
        usleep(60000)
        post(.leftMouseDown, p)
        usleep(16000)
        post(.leftMouseDragged, p)   // a tiny "still touching" event, like a real finger
        down = p
        downTime = Date()
    }

    private var downTime = Date()

    private func _release(restore: Bool = true) {
        guard let p = down else { return }
        // iPhone Mirroring ignores taps that are too short
        let held = Date().timeIntervalSince(downTime)
        if held < 0.09 { usleep(useconds_t((0.09 - held) * 1_000_000)) }
        post(.leftMouseUp, p)
        down = nil
        if restore, !debugOn, let s = saved {
            usleep(150000)
            CGWarpMouseCursorPosition(s)
            saved = nil
        }
    }

    func press(_ p: CGPoint) { q.async { self._press(p) } }
    func release() { q.async { self._release() } }

    func glide(to p: CGPoint, steps: Int = 4) {
        q.async {
            guard let s = self.down else { return }
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                self.post(.leftMouseDragged, CGPoint(x: s.x + (p.x - s.x) * t, y: s.y + (p.y - s.y) * t))
                usleep(6000)
            }
            self.down = p
        }
    }

    func swipe(_ a: CGPoint, _ b: CGPoint, ms: Int = 160) {
        q.async {
            self._press(a)
            let steps = max(8, ms / 10)
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                usleep(useconds_t(ms * 1000 / steps))
                self.post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
            self.down = b
            usleep(20000)
            self._release()
        }
    }
}

// MARK: - MOBA driver

// The mirrored phone only gets one finger, so the stick and the buttons have to share it.
// A worker always acts on the newest state (no backlog of old moves): it lifts the stick,
// taps, and goes straight back to whatever direction is held at that moment.
final class MobaDriver {
    static let shared = MobaDriver()

    // Plain seconds instead of Date comparisons: Date's >= operator is missing from
    // Foundation on some macOS 27 betas and the app then dies at launch.
    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private static func same(_ a: CGPoint, _ b: CGPoint) -> Bool {
        Double(a.x) == Double(b.x) && Double(a.y) == Double(b.y)
    }

    private struct Stick { var c: CGPoint; var t: CGPoint }
    private struct Aim { var key: Int; var p: CGPoint; var r: Double }
    private enum Step { case aim(Aim), tap(CGPoint), swipe(CGPoint, CGPoint), stick(Stick), lift }

    private let c = NSCondition()
    private let src = CGEventSource(stateID: .hidSystemState)

    // wanted state, guarded by c
    private var want: Stick?
    private var dir = CGVector(dx: 0, dy: 0)
    private var queue: [Step] = []
    private var attack: CGPoint?
    private var nextAttack = 0.0
    private var aim: Aim?
    private var aimStarted = false
    private var tapTime = 0.06
    private let gap = 0.004   // pause between lifting the finger and the next touch

    // finger state, worker only
    private var finger: CGPoint?
    private var stickAt: Stick?
    private var saved: CGPoint?

    private init() {
        let t = Thread { [unowned self] in self.run() }
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func change(_ f: () -> Void) { c.lock(); f(); c.signal(); c.unlock() }

    func setTapMs(_ ms: Int) { change { tapTime = Double(ms) / 1000 } }

    func setStick(center: CGPoint, radius: Double, dx: Double, dy: Double) {
        change {
            let len = hypot(dx, dy)
            if len == 0 {
                dir = CGVector(dx: 0, dy: 0)
                want = nil
            } else {
                dir = CGVector(dx: dx / len, dy: dy / len)
                want = Stick(c: center, t: CGPoint(x: Double(center.x) + dx / len * radius,
                                                   y: Double(center.y) + dy / len * radius))
            }
        }
    }

    func tap(_ p: CGPoint) { change { if queue.count < 5 { queue.append(.tap(p)) } } }
    func swipe(_ a: CGPoint, _ b: CGPoint) { change { if queue.count < 5 { queue.append(.swipe(a, b)) } } }

    func attackDown(_ p: CGPoint) { change { attack = p; queue.append(.tap(p)); nextAttack = Self.now() + 0.4 } }
    func attackUp() { change { attack = nil } }

    func aimDown(_ key: Int, _ p: CGPoint, _ r: Double) { change { aim = Aim(key: key, p: p, r: r); aimStarted = false } }
    func aimUp(_ key: Int) {
        change {
            guard let a = aim, a.key == key else { return }
            if !aimStarted { queue.append(.tap(a.p)) }   // released before the finger got there
            aim = nil
        }
    }

    func reset() {
        change { want = nil; dir = CGVector(dx: 0, dy: 0); queue = []; attack = nil; aim = nil }
    }

    // MARK: worker

    private func next() -> Step? {   // call with c locked
        if let a = aim, !aimStarted { aimStarted = true; return .aim(a) }
        if !queue.isEmpty { return queue.removeFirst() }
        if let a = attack, Self.now() - nextAttack > -0.001 {
            nextAttack = Self.now() + (want == nil ? 0.25 : 0.5)
            return .tap(a)
        }
        if let w = want {
            if let s = stickAt, Self.same(s.c, w.c), Self.same(s.t, w.t) { return nil }
            return .stick(w)
        }
        return stickAt == nil ? nil : .lift
    }

    private func run() {
        while true {
            c.lock()
            var step = next()
            while step == nil {
                if attack != nil {
                    _ = c.wait(until: Date().addingTimeInterval(max(0.001, nextAttack - Self.now())))
                } else if let s = saved, finger == nil {
                    if !c.wait(until: Date().addingTimeInterval(0.4)) {
                        CGWarpMouseCursorPosition(s)   // idle: give the pointer back
                        saved = nil
                    }
                } else {
                    c.wait()
                }
                step = next()
            }
            let hold = tapTime
            c.unlock()

            switch step! {
            case .aim(let a): doAim(a, hold)
            case .tap(let p):
                let t0 = Self.now()
                lift()
                down(p)
                Thread.sleep(forTimeInterval: hold)
                lift()
                dlog("tap hold=\(Int(hold * 1000)) took=\(Int((Self.now() - t0) * 1000)) ms")
            case .swipe(let a, let b):
                lift()
                down(a)
                slide(to: b, steps: 16)
                Thread.sleep(forTimeInterval: 0.02)
                lift()
            case .stick(let s):
                if stickAt == nil || !Self.same(stickAt!.c, s.c) {
                    lift()
                    down(s.c)
                    Thread.sleep(forTimeInterval: 0.008)
                }
                slide(to: s.t, steps: 1)
                stickAt = s
            case .lift: lift()
            }
        }
    }

    // finger stays on the skill, WASD drags the aim, letting go casts
    private func doAim(_ a: Aim, _ hold: Double) {
        lift()
        down(a.p)
        let t0 = Self.now()
        while true {
            c.lock()
            let alive = aim != nil && aim!.key == a.key
            let d = dir
            c.unlock()
            if !alive { break }
            let t = CGPoint(x: Double(a.p.x) + Double(d.dx) * a.r, y: Double(a.p.y) + Double(d.dy) * a.r)
            if let f = finger, !Self.same(f, t) { slide(to: t, steps: 2) }
            Thread.sleep(forTimeInterval: 0.008)
        }
        let left = hold - (Self.now() - t0)
        if left > 0 { Thread.sleep(forTimeInterval: left) }
        lift()
    }

    private func post(_ t: CGEventType, _ p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: src, mouseType: t,
                              mouseCursorPosition: p, mouseButton: .left) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.setIntegerValueField(.eventSourceUserData, value: ownEvent)
        e.post(tap: .cghidEventTap)
    }

    private func down(_ p: CGPoint) {
        if saved == nil { saved = CGEvent(source: nil)?.location }
        post(.mouseMoved, p)
        Thread.sleep(forTimeInterval: gap)
        post(.leftMouseDown, p)
        finger = p
    }

    private func slide(to p: CGPoint, steps: Int) {
        guard let s = finger else { return }
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            post(.leftMouseDragged, CGPoint(x: Double(s.x) + Double(p.x - s.x) * t,
                                            y: Double(s.y) + Double(p.y - s.y) * t))
            if i < steps { Thread.sleep(forTimeInterval: 0.006) }
        }
        finger = p
    }

    private func lift() {
        if let p = finger {
            post(.leftMouseUp, p)
            Thread.sleep(forTimeInterval: gap)
        }
        finger = nil
        stickAt = nil
    }
}

// MARK: - Keyboard engine

final class Engine {
    static let stickDirs: [Int: (Double, Double)] = [13: (0, -1), 0: (-1, 0), 1: (0, 1), 2: (1, 0)] // W A S D

    let store: ConfigStore
    var enabled = true
    var editing = false
    var tap: CFMachPort?
    var onHotkey: ((String) -> Void)?
    var full: FullScreen?

    private var handled = Set<Int>()   // keys whose keyDown we swallowed
    private var holder: Int?           // key holding the finger (tap)
    private var stick = Set<Int>()
    private var stickDown = false

    init(store: ConfigStore) { self.store = store }

    func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .leftMouseDragged]
        var mask: UInt64 = 0
        for t in types { mask |= UInt64(1) << UInt64(t.rawValue) }
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<Engine>.fromOpaque(refcon!).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: CGEventMask(mask),
                                        callback: cb,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        let rl = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), rl, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    func reset() {
        holder = nil
        stick.removeAll()
        stickDown = false
        Touch.shared.release()
        MobaDriver.shared.reset()
    }

    // nothing should stay pressed once iPhone Mirroring is no longer in front
    func focusCheck() {
        if store.profile.moba == true, !handled.isEmpty, !Mirror.isFront() {
            stick.removeAll()
            MobaDriver.shared.reset()
        }
    }

    private func mobaStick(_ j: Binding, _ r: CGRect) {
        var dx = 0.0, dy = 0.0
        for k in stick { if let v = Engine.stickDirs[k] { dx += v.0; dy += v.1 } }
        MobaDriver.shared.setStick(center: gp(j.x, j.y, r), radius: j.r * Double(r.width), dx: dx, dy: dy)
    }

    private func mobaDown(_ code: Int, _ shift: Bool) -> Bool {
        guard let r = Mirror.cachedPhone else { return false }
        let bs = store.bindings
        let d = MobaDriver.shared
        d.setTapMs(store.profile.tapMs ?? 60)
        if let j = bs.first(where: { $0.kind == .joystick }), Engine.stickDirs[code] != nil {
            stick.insert(code)
            mobaStick(j, r)
            return true
        }
        guard let b = bs.first(where: { $0.kind != .joystick && $0.keyCode == code }) else { return false }
        let p = gp(b.x, b.y, r)
        if b.kind == .swipe { d.swipe(p, gp(b.x2, b.y2, r)) }
        else if b.role == "attack" { d.attackDown(p) }
        else if b.role == "skill" && shift { d.aimDown(code, p, 0.078 * Double(r.width)) }
        else { d.tap(p) }
        return true
    }

    private func mobaUp(_ code: Int) {
        if stick.remove(code) != nil {
            if let j = store.bindings.first(where: { $0.kind == .joystick }), let r = Mirror.cachedPhone {
                mobaStick(j, r)
            } else {
                stick.removeAll()
                MobaDriver.shared.reset()
            }
            return
        }
        if store.bindings.contains(where: { $0.keyCode == code && $0.role == "attack" }) { MobaDriver.shared.attackUp() }
        MobaDriver.shared.aimUp(code)
    }

    private func gp(_ x: Double, _ y: Double, _ r: CGRect) -> CGPoint {
        CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        if type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged {
            // real clicks on the full-screen picture go to the matching spot in the small window
            if !editing, event.getIntegerValueField(.eventSourceUserData) != ownEvent,
               let p = full?.toReal(event.location) { event.location = p }
            return pass
        }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isDown = type == .keyDown
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // global hotkeys: Ctrl+Opt+K / Ctrl+Opt+E
        if isDown && flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
            if [40, 14, 3, 33, 30].contains(code) {
                if !isRepeat {
                    let k = [40: "toggle", 14: "edit", 3: "full", 33: "faster", 30: "slower"][code] ?? ""
                    DispatchQueue.main.async { self.onHotkey?(k) }
                }
                return nil
            }
        }

        if type == .keyUp {
            if handled.remove(code) != nil {
                if store.profile.moba == true { mobaUp(code) } else { keyUp(code) }
                return nil
            }
            return pass
        }
        guard isDown else { return pass }
        if isRepeat { return handled.contains(code) ? nil : pass }
        guard enabled, !editing, Mirror.isFront() else { return pass }
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { return pass }
        let used = store.profile.moba == true ? mobaDown(code, flags.contains(.maskShift)) : keyDown(code)
        if used { handled.insert(code); return nil }
        return pass
    }

    private func keyDown(_ code: Int) -> Bool {
        guard let r = Mirror.rect() else { return false }
        let bs = store.bindings
        if let j = bs.first(where: { $0.kind == .joystick }), Engine.stickDirs[code] != nil {
            stick.insert(code)
            updateStick(j, r)
            return true
        }
        guard let b = bs.first(where: { $0.kind != .joystick && $0.keyCode == code }) else { return false }
        switch b.kind {
        case .tap:
            stickDown = false
            holder = code
            Touch.shared.press(gp(b.x, b.y, r))
        case .swipe:
            stickDown = false
            holder = nil
            Touch.shared.swipe(gp(b.x, b.y, r), gp(b.x2, b.y2, r))
            resumeStick()
        case .joystick:
            break
        }
        return true
    }

    private func keyUp(_ code: Int) {
        if Engine.stickDirs[code] != nil, stick.contains(code) {
            stick.remove(code)
            if let j = store.bindings.first(where: { $0.kind == .joystick }), let r = Mirror.rect() {
                updateStick(j, r)
            } else {
                stick.removeAll()
                if stickDown { Touch.shared.release(); stickDown = false }
            }
            return
        }
        if holder == code {
            holder = nil
            Touch.shared.release()
            resumeStick()
        }
    }

    // one finger only: after a tap/swipe, put the finger back on the stick if WASD is still held
    private func resumeStick() {
        guard !stick.isEmpty, let j = store.bindings.first(where: { $0.kind == .joystick }),
              let r = Mirror.rect() else { return }
        stickDown = false
        updateStick(j, r)
    }

    private func updateStick(_ j: Binding, _ r: CGRect) {
        let c = gp(j.x, j.y, r)
        if stick.isEmpty {
            if stickDown {
                Touch.shared.glide(to: c, steps: 3)
                Touch.shared.release()
                stickDown = false
            }
            return
        }
        var dx = 0.0, dy = 0.0
        for k in stick { if let v = Engine.stickDirs[k] { dx += v.0; dy += v.1 } }
        let len = hypot(dx, dy)
        let rad = j.r * Double(r.width)
        let target = len == 0 ? c : CGPoint(x: c.x + dx / len * rad, y: c.y + dy / len * rad)
        if !stickDown {
            holder = nil
            Touch.shared.press(c)
            stickDown = true
        }
        Touch.shared.glide(to: target)
    }
}

// MARK: - Overlay

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

func keyName(_ e: NSEvent) -> String {
    let special: [UInt16: String] = [
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 76: "⌤", 115: "Home", 119: "End",
        116: "PgUp", 121: "PgDn",
    ]
    if let s = special[e.keyCode] { return s }
    if let c = e.charactersIgnoringModifiers, !c.isEmpty,
       c.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
        return c.uppercased()
    }
    return "#\(e.keyCode)"
}

final class OverlayView: NSView {
    var store: ConfigStore!
    weak var app: AppController?
    var editing = false
    var pending: Binding?
    var message: String?
    private var dragIndex: Int?
    private var dragEnd = false
    private var newStart: CGPoint?
    private var newCur: CGPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func P(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x * Double(bounds.width), y: y * Double(bounds.height))
    }
    private func norm(_ p: CGPoint) -> (Double, Double) {
        (min(max(Double(p.x / bounds.width), 0), 1), min(max(Double(p.y / bounds.height), 0), 1))
    }
    private func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    // MARK: drawing

    private func dot(_ c: CGPoint, _ r: CGFloat, _ fill: NSColor, _ stroke: NSColor? = .white) {
        let p = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        fill.setFill(); p.fill()
        if let s = stroke { s.setStroke(); p.lineWidth = 1.5; p.stroke() }
    }

    private func text(_ s: String, _ c: CGPoint, _ size: CGFloat, _ color: NSColor = .white) {
        let a: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: color,
        ]
        let str = NSAttributedString(string: s, attributes: a)
        let sz = str.size()
        str.draw(at: CGPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2))
    }

    private func arrow(_ a: CGPoint, _ b: CGPoint, _ color: NSColor) {
        let p = NSBezierPath()
        p.move(to: a); p.line(to: b)
        let ang = atan2(b.y - a.y, b.x - a.x)
        for d in [CGFloat.pi * 0.82, -CGFloat.pi * 0.82] {
            p.move(to: b)
            p.line(to: CGPoint(x: b.x + 12 * cos(ang + d), y: b.y + 12 * sin(ang + d)))
        }
        color.setStroke(); p.lineWidth = 3; p.lineCapStyle = .round; p.stroke()
    }

    private func drawBinding(_ b: Binding, _ alpha: CGFloat, pendingMark: Bool = false) {
        let s = P(b.x, b.y)
        let fs: CGFloat = b.label.count > 2 ? 10 : 14
        switch b.kind {
        case .tap:
            let col = pendingMark ? NSColor.systemYellow : NSColor.systemBlue
            dot(s, editing ? 18 : 15, col.withAlphaComponent(alpha))
            text(pendingMark ? "?" : b.label, s, fs, pendingMark ? .black : .white)
        case .swipe:
            let e = P(b.x2, b.y2)
            let col = pendingMark ? NSColor.systemYellow : NSColor.systemOrange
            arrow(s, e, col.withAlphaComponent(alpha))
            dot(e, 6, col.withAlphaComponent(alpha))
            dot(s, editing ? 18 : 15, col.withAlphaComponent(alpha))
            text(pendingMark ? "?" : b.label, s, fs, .black)
        case .joystick:
            let rad = CGFloat(b.r) * bounds.width
            dot(s, rad, NSColor.systemGreen.withAlphaComponent(alpha * 0.18), NSColor.systemGreen.withAlphaComponent(alpha))
            dot(s, 7, NSColor.systemGreen.withAlphaComponent(alpha))
            let k = rad * 0.72
            text("W", CGPoint(x: s.x, y: s.y - k), 13)
            text("S", CGPoint(x: s.x, y: s.y + k), 13)
            text("A", CGPoint(x: s.x - k, y: s.y), 13)
            text("D", CGPoint(x: s.x + k, y: s.y), 13)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill()
        if editing {
            NSColor.black.withAlphaComponent(0.28).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 30, yRadius: 30).fill()
        }
        let alpha: CGFloat = editing ? 0.92 : 0.42
        for b in store.bindings { drawBinding(b, alpha) }
        if let p = pending { drawBinding(p, 0.95, pendingMark: true) }
        if let a = newStart, let c = newCur { arrow(a, c, NSColor.systemYellow) }

        guard editing else { return }
        let msg: String
        if pending != nil {
            msg = "Press a key for this spot\n(Esc to cancel)"
        } else if let m = message {
            msg = m
        } else {
            msg = "Click: tap   ⌥-drag: swipe\n⇧-click: WASD stick   scroll: stick size\nDrag: move   right-click: delete\nEsc or ⌃⌥E: done"
        }
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white,
            .paragraphStyle: para,
        ]
        let str = NSAttributedString(string: msg, attributes: attrs)
        let w = bounds.width - 28
        let h = str.boundingRect(with: NSSize(width: w - 16, height: 400),
                                 options: [.usesLineFragmentOrigin]).height + 14
        let box = NSRect(x: 14, y: 54, width: w, height: h)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
        str.draw(with: box.insetBy(dx: 8, dy: 7), options: [.usesLineFragmentOrigin])
    }

    // MARK: editing input

    private func hit(_ p: CGPoint) -> (Int, Bool)? {
        let bs = store.bindings
        for (i, b) in bs.enumerated().reversed() {
            if b.kind == .swipe && dist(p, P(b.x2, b.y2)) < 16 { return (i, true) }
            if dist(p, P(b.x, b.y)) < 20 { return (i, false) }
        }
        return nil
    }

    override func mouseDown(with e: NSEvent) {
        guard editing else { return }
        let p = convert(e.locationInWindow, from: nil)
        message = nil
        if pending != nil { pending = nil }
        if let (i, end) = hit(p) {
            dragIndex = i; dragEnd = end
        } else if e.modifierFlags.contains(.option) {
            newStart = p; newCur = p
        } else if e.modifierFlags.contains(.shift) {
            let (x, y) = norm(p)
            var bs = store.bindings.filter { $0.kind != .joystick }
            // keys W A S D now belong to the stick
            bs.removeAll { Engine.stickDirs[$0.keyCode] != nil }
            bs.append(Binding(kind: .joystick, keyCode: -1, label: "WASD", x: x, y: y))
            store.bindings = bs
        } else {
            let (x, y) = norm(p)
            pending = Binding(kind: .tap, keyCode: -1, label: "?", x: x, y: y)
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        guard editing else { return }
        let p = convert(e.locationInWindow, from: nil)
        if let i = dragIndex {
            let (x, y) = norm(p)
            let end = dragEnd
            store.mutate(i) { b in
                if end { b.x2 = x; b.y2 = y }
                else {
                    if b.kind == .swipe { b.x2 += x - b.x; b.y2 += y - b.y }
                    b.x = x; b.y = y
                }
            }
        } else if newStart != nil {
            newCur = p
        }
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard editing else { return }
        if dragIndex != nil { store.save(); dragIndex = nil }
        if let a = newStart, let c = newCur {
            let (x, y) = norm(a)
            if dist(a, c) > 20 {
                let (x2, y2) = norm(c)
                pending = Binding(kind: .swipe, keyCode: -1, label: "?", x: x, y: y, x2: x2, y2: y2)
            } else {
                pending = Binding(kind: .tap, keyCode: -1, label: "?", x: x, y: y)
            }
        }
        newStart = nil; newCur = nil
        needsDisplay = true
    }

    override func rightMouseDown(with e: NSEvent) {
        guard editing else { return }
        let p = convert(e.locationInWindow, from: nil)
        if let (i, _) = hit(p) {
            var bs = store.bindings
            bs.remove(at: i)
            store.bindings = bs
            needsDisplay = true
        }
    }

    override func scrollWheel(with e: NSEvent) {
        guard editing else { return }
        let p = convert(e.locationInWindow, from: nil)
        guard let i = store.bindings.firstIndex(where: {
            $0.kind == .joystick && dist(p, P($0.x, $0.y)) < CGFloat($0.r) * bounds.width
        }) else { return }
        store.mutate(i) { b in b.r = min(max(b.r - Double(e.scrollingDeltaY) * 0.002, 0.05), 0.4) }
        store.save()
        needsDisplay = true
    }

    override func keyDown(with e: NSEvent) {
        guard editing else { return }
        if e.keyCode == 53 { // Esc
            if pending != nil { pending = nil; needsDisplay = true } else { app?.setEditing(false) }
            return
        }
        guard var b = pending else { return }
        let code = Int(e.keyCode)
        if store.bindings.contains(where: { $0.kind == .joystick }) && Engine.stickDirs[code] != nil {
            message = "W A S D are used by the stick.\nPick another key."
            pending = nil
            needsDisplay = true
            return
        }
        b.keyCode = code
        b.label = keyName(e)
        var bs = store.bindings.filter { $0.kind == .joystick || $0.keyCode != code }
        bs.append(b)
        store.bindings = bs
        pending = nil
        needsDisplay = true
    }
}

// MARK: - App

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = ConfigStore()
    lazy var engine = Engine(store: store)
    var statusItem: NSStatusItem!
    var overlay: OverlayWindow!
    var view: OverlayView!
    var timer: Timer?
    var tapOK = false
    var ticks = 0
    let full = FullScreen()

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        overlay = OverlayWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                                styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.level = .floating
        overlay.ignoresMouseEvents = true
        overlay.isReleasedWhenClosed = false
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        view = OverlayView(frame: overlay.contentView!.bounds)
        view.store = store
        view.app = self
        view.autoresizingMask = [.width, .height]
        overlay.contentView = view

        engine.full = full
        engine.onHotkey = { [weak self] k in
            if k == "toggle" { self?.toggleEnabled() }
            else if k == "edit" { self?.toggleEdit() }
            else if k == "full" { self?.toggleFull() }
            else { self?.changeTap(k == "faster" ? -10 : 10) }
        }

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        tapOK = engine.start()
        dlog("launch tapOK=\(tapOK) trusted=\(AXIsProcessTrusted()) profiles=\(store.cfg.profiles.count) bindings=\(store.bindings.count)")

        if store.cfg.fullScreen != false { full.turnOn() }

        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func tick() {
        ticks += 1
        if !tapOK && ticks % 5 == 0 {
            tapOK = engine.start()
            if tapOK { updateIcon(); dlog("tap created later") }
        }
        engine.focusCheck()
        let info = Mirror.info()
        Mirror.cachedPhone = info.map { Mirror.phone($0.rect) }
        let moba = store.profile.moba == true
        full.update(info, visible: moba && (engine.editing || Mirror.isFront()))
        let r = moba ? info.map { Mirror.phone($0.rect) } : info?.rect
        if engine.editing && r == nil { setEditing(false) }
        let show = r != nil && (engine.editing || (store.cfg.showLabels && engine.enabled && Mirror.isFront()))
        if let r = r, show {
            let h = NSScreen.screens.first?.frame.height ?? 0
            let f = full.shown ? full.picture : NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
            let level = full.shown ? NSWindow.Level(rawValue: 26) : NSWindow.Level.floating
            if overlay.level != level { overlay.level = level }
            if overlay.frame != f { overlay.setFrame(f, display: true) }
            if !overlay.isVisible { overlay.orderFrontRegardless() }
        } else if overlay.isVisible {
            overlay.orderOut(nil)
        }
    }

    func updateIcon() {
        let name: String
        if !tapOK { name = "exclamationmark.triangle" }
        else if engine.editing { name = "hand.point.up.left" }
        else { name = engine.enabled ? "keyboard.fill" : "keyboard" }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "KeyMirror")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc func toggleEnabled() {
        engine.enabled.toggle()
        engine.reset()
        updateIcon()
        tick()
    }

    @objc func toggleFull() {
        store.cfg.fullScreen = !full.on
        full.toggle()
        store.save()
        tick()
    }

    @objc func toggleEdit() { setEditing(!engine.editing) }

    func setEditing(_ on: Bool) {
        if on && Mirror.rect() == nil {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Open iPhone Mirroring first"
            a.informativeText = "KeyMirror places keys on top of the iPhone Mirroring window."
            a.runModal()
            return
        }
        engine.reset()
        engine.editing = on
        view.editing = on
        view.pending = nil
        view.message = nil
        overlay.ignoresMouseEvents = !on
        tick()
        if on {
            NSApp.activate(ignoringOtherApps: true)
            overlay.makeKeyAndOrderFront(nil)
            overlay.makeFirstResponder(view)
        } else {
            Mirror.app()?.activate(options: [])
        }
        view.needsDisplay = true
        updateIcon()
    }

    @objc func toggleLabels() {
        store.cfg.showLabels.toggle()
        store.save()
        tick()
    }

    @objc func pickProfile(_ sender: NSMenuItem) {
        engine.reset()
        store.cfg.current = sender.tag
        store.save()
        view.needsDisplay = true
    }

    func prompt(_ title: String, _ def: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        tf.stringValue = def
        a.accessoryView = tf
        a.window.initialFirstResponder = tf
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let s = tf.stringValue.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    @objc func newProfile() {
        guard let n = prompt("New profile name", "Game \(store.cfg.profiles.count + 1)") else { return }
        store.cfg.profiles.append(Profile(name: n))
        store.cfg.current = store.cfg.profiles.count - 1
        store.save()
        view.needsDisplay = true
    }

    @objc func addMoba() {
        engine.reset()
        store.addMoba()
        view.needsDisplay = true
    }

    func changeTap(_ by: Int) {
        let ms = min(max((store.profile.tapMs ?? 60) + by, 20), 150)
        store.cfg.profiles[store.cfg.current].tapMs = ms
        store.save()
        dlog("tap length \(ms)")
    }

    @objc func pickTap(_ sender: NSMenuItem) {
        store.cfg.profiles[store.cfg.current].tapMs = sender.tag
        store.save()
    }

    @objc func renameProfile() {
        guard let n = prompt("Rename profile", store.cfg.profiles[store.cfg.current].name) else { return }
        store.cfg.profiles[store.cfg.current].name = n
        store.save()
    }

    @objc func deleteProfile() {
        guard store.cfg.profiles.count > 1 else { return }
        store.cfg.profiles.remove(at: store.cfg.current)
        store.cfg.current = 0
        store.save()
        view.needsDisplay = true
    }

    @objc func clearLayout() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Clear all keys in \"\(store.cfg.profiles[store.cfg.current].name)\"?"
        a.addButton(withTitle: "Clear")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            store.bindings = []
            view.needsDisplay = true
        }
    }

    @objc func openAccessibility() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc func openConfig() {
        store.save()
        NSWorkspace.shared.activateFileViewerSelecting([ConfigStore.file])
    }

    private func item(_ title: String, _ sel: Selector?, _ key: String = "",
                      _ mods: NSEvent.ModifierFlags = [], on: Bool = false) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        it.keyEquivalentModifierMask = mods
        it.target = self
        it.state = on ? .on : .off
        return it
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let found = Mirror.rect() != nil
        let status = NSMenuItem(title: found ? "iPhone Mirroring: found" : "iPhone Mirroring: not open",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if !tapOK {
            menu.addItem(item("Allow Accessibility access…", #selector(openAccessibility)))
        }
        menu.addItem(.separator())
        menu.addItem(item("Mapping on", #selector(toggleEnabled), "k", [.control, .option], on: engine.enabled))
        menu.addItem(item(engine.editing ? "Finish editing" : "Edit layout…", #selector(toggleEdit), "e", [.control, .option]))
        if store.profile.moba == true {
            menu.addItem(item("Full screen", #selector(toggleFull), "f", [.control, .option], on: full.on))
        }
        menu.addItem(item("Show key labels", #selector(toggleLabels), on: store.cfg.showLabels))
        menu.addItem(.separator())

        let profMenu = NSMenu()
        for (i, p) in store.cfg.profiles.enumerated() {
            let it = item(p.name, #selector(pickProfile(_:)), on: i == store.cfg.current)
            it.tag = i
            profMenu.addItem(it)
        }
        profMenu.addItem(.separator())
        profMenu.addItem(item("New profile…", #selector(newProfile)))
        profMenu.addItem(item("Add Liên Quân layout", #selector(addMoba)))
        profMenu.addItem(item("Rename…", #selector(renameProfile)))
        let del = item("Delete this profile", store.cfg.profiles.count > 1 ? #selector(deleteProfile) : nil)
        profMenu.addItem(del)
        let pm = NSMenuItem(title: "Profile: \(store.cfg.profiles[store.cfg.current].name)", action: nil, keyEquivalent: "")
        pm.submenu = profMenu
        menu.addItem(pm)
        if store.profile.moba == true {
            let tapMenu = NSMenu()
            for (name, ms) in [("Fastest (40 ms)", 40), ("Fast (60 ms)", 60), ("Normal (90 ms)", 90), ("Safe (130 ms)", 130)] {
                let it = item(name, #selector(pickTap(_:)), on: (store.profile.tapMs ?? 60) == ms)
                it.tag = ms
                tapMenu.addItem(it)
            }
            let tm = NSMenuItem(title: "Tap length", action: nil, keyEquivalent: "")
            tm.submenu = tapMenu
            menu.addItem(tm)
        }
        menu.addItem(item("Clear layout…", #selector(clearLayout)))
        menu.addItem(item("Show config file", #selector(openConfig)))
        menu.addItem(.separator())
        let q = NSMenuItem(title: "Quit KeyMirror", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(q)
    }
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
