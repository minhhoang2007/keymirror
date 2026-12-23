// KeyMirror: map keyboard keys to touches on the iPhone Mirroring window.
// Menu bar app. Ctrl+Opt+K toggles mapping, Ctrl+Opt+E opens the layout editor.

import Cocoa
import ApplicationServices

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
}

struct Profile: Codable {
    var name: String
    var bindings: [Binding] = []
}

struct Config: Codable {
    var profiles: [Profile] = [Profile(name: "Default")]
    var current: Int = 0
    var showLabels: Bool = true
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
    }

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
    static func rect() -> CGRect? {
        guard let pid = app()?.processIdentifier else { return nil }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: CGRect?
        for w in list {
            guard let p = w[kCGWindowOwnerPID as String] as? pid_t, p == pid,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if r.width < 120 || r.height < 120 { continue }
            if best == nil || r.width * r.height > best!.width * best!.height { best = r }
        }
        return best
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

// MARK: - Keyboard engine

final class Engine {
    static let stickDirs: [Int: (Double, Double)] = [13: (0, -1), 0: (-1, 0), 1: (0, 1), 2: (1, 0)] // W A S D

    let store: ConfigStore
    var enabled = true
    var editing = false
    var tap: CFMachPort?
    var onHotkey: ((String) -> Void)?

    private var handled = Set<Int>()   // keys whose keyDown we swallowed
    private var holder: Int?           // key holding the finger (tap)
    private var stick = Set<Int>()
    private var stickDown = false

    init(store: ConfigStore) { self.store = store }

    func start() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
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
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isDown = type == .keyDown
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // global hotkeys: Ctrl+Opt+K / Ctrl+Opt+E
        if isDown && flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
            if code == 40 || code == 14 {
                if !isRepeat {
                    let k = code == 40 ? "toggle" : "edit"
                    DispatchQueue.main.async { self.onHotkey?(k) }
                }
                return nil
            }
        }

        if type == .keyUp {
            if handled.remove(code) != nil { keyUp(code); return nil }
            return pass
        }
        guard isDown else { return pass }
        if isRepeat { return handled.contains(code) ? nil : pass }
        guard enabled, !editing, Mirror.isFront() else { return pass }
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { return pass }
        dlog("mapped-window key code=\(code) rect=\(String(describing: Mirror.rect()))")
        if keyDown(code) { handled.insert(code); return nil }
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

        engine.onHotkey = { [weak self] k in
            if k == "toggle" { self?.toggleEnabled() } else { self?.toggleEdit() }
        }

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        tapOK = engine.start()
        dlog("launch tapOK=\(tapOK) trusted=\(AXIsProcessTrusted()) profiles=\(store.cfg.profiles.count) bindings=\(store.bindings.count)")

        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func tick() {
        ticks += 1
        if !tapOK && ticks % 5 == 0 {
            tapOK = engine.start()
            if tapOK { updateIcon(); dlog("tap created later") }
        }
        let r = Mirror.rect()
        if engine.editing && r == nil { setEditing(false) }
        let show = r != nil && (engine.editing || (store.cfg.showLabels && engine.enabled && Mirror.isFront()))
        if let r = r, show {
            let h = NSScreen.screens.first?.frame.height ?? 0
            let f = NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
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
        profMenu.addItem(item("Rename…", #selector(renameProfile)))
        let del = item("Delete this profile", store.cfg.profiles.count > 1 ? #selector(deleteProfile) : nil)
        profMenu.addItem(del)
        let pm = NSMenuItem(title: "Profile: \(store.cfg.profiles[store.cfg.current].name)", action: nil, keyEquivalent: "")
        pm.submenu = profMenu
        menu.addItem(pm)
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
