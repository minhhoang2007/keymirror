// Core: the saved mappings, coordinate math, the finger allocator and the helper process. No UI here.
import AppKit
import IOKit.hid

/// One key bound to one screen spot, or a joystick (`stick`) bound to 4 keys. x and y are 0...1 in the phone's
/// native portrait orientation, which is the space the HID report uses.
struct Binding: Codable, Equatable {
    var key: UInt16    // macOS virtual key code: the physical key, the same on every keyboard layout. Unused by a stick.
    var label: String  // the key's name at bind time, shown on the marker. A stick: one character per direction.
    var x: Double
    var y: Double
    var stick: Stick? = nil
    var aim: Aim? = nil
    var tap: Bool? = nil  // true: a quick tap on key down (lifts after 50 ms) instead of holding while the key is held
    var layer: String? = nil  // "foot" or "vehicle" (Caps Lock on); nil: both

    var cast: Double? = nil  // a skill aimed with the mouse: its range, 1 = the range the camera was measured with

    /// A plain tap/hold spot: not a joystick, not an aim area.
    var isSpot: Bool { stick == nil && aim == nil }
}

/// Mouse look. While aiming, mouse moves drag a finger from this spot. When the finger gets `radius` away it
/// lifts and lands again at the spot, like a thumb swiping the camera area again and again.
struct Aim: Codable, Equatable {
    var radius: Double  // 0...1 of the phone's native width
    var speed: Double   // phone points the finger moves per Mac mouse point
}

/// Aiming a skill with the mouse. The game camera looks down at an angle, so a circle on the ground is a squashed
/// ellipse on screen. These numbers were read off a skill's range circle: `f`, `g`, `k` map the ground to the screen
/// (x = f X / (1 + k Z), up = g Z / (1 + k Z)), in picture heights, with that range as 1.
enum Camera {
    static let hero = (0.500, 0.572)    // where the hero stands in the picture
    static let f = 0.4136, g = 0.2863, k = 0.204
    static let push = 0.15              // how far the skill finger goes for full range, in picture heights
    static let cancel = (0.875, 0.268)  // the X that drops a skill
}

/// How far to push a skill toward the cursor: x right, y down, length 0...1. `u`, `v` is the cursor in the picture as
/// shown, `aspect` the picture's width / height, `range` the skill's range.
func castPush(_ u: Double, _ v: Double, aspect: Double, range: Double) -> (Double, Double) {
    let sx = (u - Camera.hero.0) * aspect, up = min(Camera.hero.1 - v, 1)
    let z = up / (Camera.g - Camera.k * up)
    let x = sx * (1 + Camera.k * z) / Camera.f
    let len = (x * x + z * z).squareRoot()
    guard len > 0.02 else { return (0, 0) }
    let s = min(len / max(range, 0.1), 1) / len
    return (x * s, -z * s)
}

/// Mouse buttons bind like keys, with codes above the keyboard's: left 1000, right 1001, middle 1002, then 1003...
let leftMouse: UInt16 = 1000

func mouseLabel(_ code: UInt16) -> String {
    let names = ["LMB", "RMB", "MMB"]
    let i = Int(code) - Int(leftMouse)
    return names.indices.contains(i) ? names[i] : "M\(i + 1)"
}

/// A random offset in phone points: normal, standard deviation `sd`, cut at 2.5 sd (Box-Muller). Human taps on the
/// same spot scatter like this. 0 gives no offset.
func gaussianOffset(_ sd: Double) -> (Double, Double) {
    guard sd > 0 else { return (0, 0) }
    let r = sd * min((-2 * log(Double.random(in: Double.ulpOfOne..<1))).squareRoot(), 2.5)
    let a = Double.random(in: 0..<(2 * Double.pi))
    return (r * cos(a), r * sin(a))
}

/// Moves an aim finger at `p` by a mouse delta (Mac points, as the picture shows it, y down). Returns nil when the
/// finger would leave the aim circle around `c`. `phonePoints` is the phone's native size in points.
func aimStep(from p: (Double, Double), center c: (Double, Double), delta: (Double, Double), aim: Aim, rotation: Int,
             phonePoints: (Double, Double)) -> (Double, Double)? {
    let (dx, dy) = toNativeDirection(delta.0 * aim.speed, delta.1 * aim.speed, rotation)
    let n = (p.0 + dx / phonePoints.0, p.1 + dy / phonePoints.1)
    let ox = (n.0 - c.0) * phonePoints.0, oy = (n.1 - c.1) * phonePoints.1
    return (ox * ox + oy * oy).squareRoot() > aim.radius * phonePoints.0 ? nil : n
}

/// A joystick driven by 4 keys. Its finger goes down at the binding's spot and moves `radius` toward the held keys.
struct Stick: Codable, Equatable {
    var keys: [UInt16]  // up, left, down, right, as the picture shows them
    var radius: Double  // 0...1 of the phone's native width (its short side)
}

/// A direction as the picture shows it (y down) to the phone's native direction.
func toNativeDirection(_ u: Double, _ v: Double, _ rot: Int) -> (Double, Double) {
    switch rot {
    case 90: return (-v, u)
    case 180: return (-u, -v)
    case 270: return (v, -u)
    default: return (u, v)
    }
}

/// Where a stick's finger goes while these keys are held: its spot plus `radius` toward them (diagonals too).
/// `aspect` is the phone's native width / height: it keeps the circle round.
func stickPoint(_ b: Binding, _ held: Set<UInt16>, rotation: Int, aspect: Double) -> (Double, Double) {
    guard let s = b.stick else { return (b.x, b.y) }
    let dirs: [(Double, Double)] = [(0, -1), (-1, 0), (0, 1), (1, 0)]
    var u = 0.0, v = 0.0
    for (k, d) in zip(s.keys, dirs) where held.contains(k) {
        u += d.0
        v += d.1
    }
    let len = (u * u + v * v).squareRoot()
    guard len > 0 else { return (b.x, b.y) }
    let (dx, dy) = toNativeDirection(u / len, v / len, rotation)
    return (min(max(b.x + dx * s.radius, 0), 1), min(max(b.y + dy * s.radius * aspect, 0), 1))
}

struct Config: Codable {
    var bindings: [Binding] = []
    var rotation = 0     // picture rotation, degrees counterclockwise: 0, 90, 180 or 270
    var backend = "device"  // "device" (iPhone over USB) or "sim" (iOS Simulator, needs simhelper from Tapper)
    var spread: Double? = nil  // phone points: random spread of each touch-down, like a human finger. nil or 0: exact
    var playVideo: Bool? = nil // iPhone: keep the screen picture while playing. nil/false: the phone sends no video then
    var mouseCast: Bool? = nil // true: skills point at the mouse. nil/false: I J K L aim them
    var skillsAdded: Bool? = nil // the skill settings were added to the Lien Quan profile
    var swipe: Swipe? = nil    // how the trackpad aims
    var twoHands: Bool? = nil  // the Lien Quan keys were moved to one hand each
    var profile: String? = nil // the game profile in use; its layout is also saved in profiles/<name>.json

    /// The current game's controls, as a profile saves them.
    var layout: Layout { Layout(bindings: bindings, rotation: rotation, spread: spread) }

    mutating func use(_ l: Layout) {
        bindings = l.bindings
        rotation = l.rotation
        spread = l.spread
    }

    /// ~/Library/Application Support/Tapper/config.json, or $TAPPER_CONFIG.
    static let url: URL = {
        if let path = ProcessInfo.processInfo.environment["TAPPER_CONFIG"] { return URL(fileURLWithPath: path) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tapper")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }()

    /// Returns the saved config and a warning. A file that does not parse is moved to config.bad.json,
    /// so the next save cannot destroy it.
    static func load() -> (Config, String?) {
        guard let data = try? Data(contentsOf: url) else { return (Config(), nil) }
        do {
            return (try JSONDecoder().decode(Config.self, from: data), nil)
        } catch {
            let bad = url.deletingPathExtension().appendingPathExtension("bad.json")
            try? FileManager.default.removeItem(at: bad)
            try? FileManager.default.moveItem(at: url, to: bad)
            return (Config(), "config did not parse, moved to \(bad.path)")
        }
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Config.url, options: .atomic)
    }
}

/// One game's controls: what a profile saves, and the file that Export and Import share.
struct Layout: Codable {
    var bindings: [Binding] = []
    var rotation = 0
    var spread: Double? = nil

    init(bindings: [Binding] = [], rotation: Int = 0, spread: Double? = nil) {
        self.bindings = bindings
        self.rotation = rotation
        self.spread = spread
    }

    /// Values from a shared file, kept inside their ranges. Joysticks without 4 keys are dropped.
    func sanitized() -> Layout {
        func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ fallback: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : fallback }
        var l = self
        l.rotation = [0, 90, 180, 270].contains(rotation) ? rotation : 0
        l.spread = spread.map { clamp($0, 0, 20, 0) }
        l.bindings = bindings.filter { $0.stick == nil || $0.stick?.keys.count == 4 }.map { b in
            var b = b
            b.x = clamp(b.x, 0, 1, 0.5)
            b.y = clamp(b.y, 0, 1, 0.5)
            if let r = b.stick?.radius { b.stick?.radius = clamp(r, 0.03, 0.5, 0.12) }
            if let r = b.aim?.radius { b.aim?.radius = clamp(r, 0.03, 0.5, 0.25) }
            if let r = b.cast { b.cast = clamp(r, 0.2, 4, 1) }
            if let s = b.aim?.speed { b.aim?.speed = clamp(s, 0.1, 5, 1) }
            return b
        }
        return l
    }

    /// Missing fields take their defaults, so a hand-written or older shared file still imports.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bindings = try c.decodeIfPresent([Binding].self, forKey: .bindings) ?? []
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        spread = try c.decodeIfPresent(Double.self, forKey: .spread)
    }
}

/// Game profiles: one layout file per game in profiles/, next to config.json.
enum Profiles {
    static var dir: URL { Config.url.deletingLastPathComponent().appendingPathComponent("profiles") }

    static func url(_ name: String) -> URL {
        dir.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + ".json")
    }

    static func names() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func load(_ name: String) throws -> Layout { try decodeLayout(Data(contentsOf: url(name))) }

    static func save(_ layout: Layout, as name: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encodeLayout(layout).write(to: url(name), options: .atomic)
    }
}

func encodeLayout(_ layout: Layout) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(layout)
}

func decodeLayout(_ data: Data) throws -> Layout { try JSONDecoder().decode(Layout.self, from: data) }

/// A name not in `taken`: "BGMI", then "BGMI 2", "BGMI 3", ...
func uniqueName(_ base: String, taken: [String]) -> String {
    let base = base.isEmpty ? "Game" : base
    guard taken.contains(base) else { return base }
    var n = 2
    while taken.contains("\(base) \(n)") { n += 1 }
    return "\(base) \(n)"
}

/// A point of the picture as shown (0...1, y down) to the phone's native portrait point.
/// `rot` is the picture rotation in degrees counterclockwise.
func toNative(_ u: Double, _ v: Double, _ rot: Int) -> (Double, Double) {
    switch rot {
    case 90: return (1 - v, u)
    case 180: return (1 - u, 1 - v)
    case 270: return (v, 1 - u)
    default: return (u, v)
    }
}

/// The inverse of toNative.
func toShown(_ x: Double, _ y: Double, _ rot: Int) -> (Double, Double) {
    switch rot {
    case 90: return (y, 1 - x)
    case 180: return (1 - x, 1 - y)
    case 270: return (1 - y, x)
    default: return (x, y)
    }
}

/// The phone takes up to 5 fingers. Each source (a key code, or the mouse) holds at most one.
struct Fingers {
    private(set) var held: [Int: Int] = [:]  // source -> finger id
    private var next = 0

    /// Takes a free finger id for `source`. Returns nil when the source already holds one or all 5 are down.
    /// Round robin: a just-lifted id is reused last, so the helper never merges its lift with a new touch.
    mutating func take(_ source: Int) -> Int? {
        guard held[source] == nil else { return nil }
        for i in 0..<5 {
            let id = (next + i) % 5
            if !held.values.contains(id) {
                held[source] = id
                next = (id + 1) % 5
                return id
            }
        }
        return nil
    }

    mutating func drop(_ source: Int) -> Int? { held.removeValue(forKey: source) }
    mutating func dropAll() { held.removeAll() }
}

/// Names for keys whose characters do not show well on a marker.
let keyNames: [UInt16: String] = [
    36: "↩", 48: "⇥", 49: "Space", 123: "←", 124: "→", 125: "↓", 126: "↑",
    56: "⇧", 60: "R⇧", 59: "⌃", 62: "R⌃", 58: "⌥", 61: "R⌥",
    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
    98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
]

/// Shift, Control and Option can be bound. They arrive as flagsChanged events. These device masks
/// (IOLLEvent.h NX_DEVICE*KEYMASK) tell left from right, and down from up.
let modifierMasks: [UInt16: UInt] = [56: 0x02, 60: 0x04, 59: 0x01, 62: 0x2000, 58: 0x20, 61: 0x40]

func keyLabel(_ e: NSEvent) -> String {
    if let name = keyNames[e.keyCode] { return name }
    if e.type == .keyDown, let c = e.charactersIgnoringModifiers, !c.isEmpty { return c.uppercased() }
    return "#\(e.keyCode)"
}

/// Runs one backend helper with --app: simhelper (simulator) or tapper-helper (iPhone over USB).
/// Commands go to its stdin, one line each. Its stdout carries [tag u8][len u32 LE][payload] messages.
/// Use it from the main thread only, except for the reader thread it starts.
final class Helper {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let fd: Int32
    private var stopped = false

    /// `onMessage` runs on the reader thread. `onExit` runs on the main thread.
    init(_ executable: URL, arguments: [String] = ["--app"], onMessage: @escaping (UInt8, [UInt8]) -> Void,
         onExit: @escaping (Int32) -> Void) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.terminationHandler = { p in DispatchQueue.main.async { onExit(p.terminationStatus) } }
        fd = input.fileHandleForWriting.fileDescriptor
        try process.run()
        let out = output.fileHandleForReading.fileDescriptor
        let reader = Thread {
            while let head = readExactly(out, 5) {
                let len = Int(head[1]) | Int(head[2]) << 8 | Int(head[3]) << 16 | Int(head[4]) << 24
                guard len < 1 << 26, let body = readExactly(out, len) else { break }
                onMessage(head[0], body)
            }
        }
        reader.qualityOfService = .userInteractive
        reader.start()
    }

    /// Sends one command with write(2): no buffering, so the helper can read it at once.
    func send(_ command: String) {
        guard !stopped else { return }
        let bytes = Array((command + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Closes the helper's stdin: it lifts all fingers and exits. It is killed if it still runs after 3 s.
    func stop() {
        stopped = true
        try? input.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }
}

/// Reads exactly n bytes. Returns nil at end of file.
func readExactly(_ fd: Int32, _ n: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: n)
    var got = 0
    while got < n {
        let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
        if r < 0 && errno == EINTR { continue }
        if r <= 0 { return nil }
        got += r
    }
    return buf
}

/// --selftest: checks the logic that has no UI. Prints "ok" or the failures.
func selfTest() -> Bool {
    var failures: [String] = []
    func check(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    for rot in [0, 90, 180, 270] {
        let (x, y) = toNative(0.2, 0.7, rot)
        let (u, v) = toShown(x, y, rot)
        check(abs(u - 0.2) < 1e-9 && abs(v - 0.7) < 1e-9, "rotation \(rot) round trip")
    }
    check(toNative(0, 1, 90) == (0, 0), "at 90 degrees the picture's bottom-left is the native top-left")
    var f = Fingers()
    check((0..<5).map { f.take($0) } == [0, 1, 2, 3, 4], "five fingers")
    check(f.take(9) == nil, "no sixth finger")
    check(f.take(0) == nil, "one finger per source")
    check(f.drop(1) == 1 && f.drop(1) == nil, "drop returns the finger once")
    var g = Fingers()
    _ = g.take(10)
    _ = g.drop(10)
    check(g.take(11) == 1, "a just-lifted id is not reused first")
    func near(_ a: (Double, Double), _ b: (Double, Double)) -> Bool { abs(a.0 - b.0) < 1e-9 && abs(a.1 - b.1) < 1e-9 }
    let s = Binding(key: .max, label: "WASD", x: 0.5, y: 0.5, stick: Stick(keys: [13, 0, 1, 2], radius: 0.1))
    check(near(stickPoint(s, [2], rotation: 0, aspect: 0.5), (0.6, 0.5)), "stick: D moves right")
    check(near(stickPoint(s, [13], rotation: 0, aspect: 0.5), (0.5, 0.45)), "stick: W moves up, scaled to stay round")
    check(near(stickPoint(s, [13, 2], rotation: 0, aspect: 1), (0.5 + 0.1 / 2.0.squareRoot(), 0.5 - 0.1 / 2.0.squareRoot())),
          "stick: W+D is a diagonal of the same length")
    check(near(stickPoint(s, [13, 1], rotation: 0, aspect: 1), (0.5, 0.5)), "stick: opposite keys cancel")
    check(near(stickPoint(s, [13], rotation: 90, aspect: 1), (0.6, 0.5)), "stick: at 90 degrees, screen up is native +x")
    let aim = Aim(radius: 0.25, speed: 1)
    let pts = (400.0, 800.0)
    let a1 = aimStep(from: (0.5, 0.5), center: (0.5, 0.5), delta: (10, 0), aim: aim, rotation: 0, phonePoints: pts)
    check(a1.map { near($0, (0.525, 0.5)) } == true, "aim: 10 mouse points right move the finger 10 phone points right")
    let a2 = aimStep(from: (0.5, 0.5), center: (0.5, 0.5), delta: (10, 0), aim: aim, rotation: 90, phonePoints: pts)
    check(a2.map { near($0, (0.5, 0.5125)) } == true, "aim: at 90 degrees, mouse right is native +y")
    check(aimStep(from: (0.7, 0.5), center: (0.5, 0.5), delta: (30, 0), aim: aim, rotation: 0, phonePoints: pts) == nil,
          "aim: leaving the circle returns nil (lift and land again)")
    check(mouseLabel(1001) == "RMB" && mouseLabel(1003) == "M4", "mouse button labels")
    check(uniqueName("BGMI", taken: ["BGMI", "BGMI 2"]) == "BGMI 3" && uniqueName("X", taken: []) == "X", "unique profile names")
    let layout = Layout(bindings: [s, Binding(key: 38, label: "J", x: 0.1, y: 0.2, tap: true)], rotation: 90, spread: 4)
    let back = try? decodeLayout(encodeLayout(layout))
    check(back?.bindings == layout.bindings && back?.rotation == 90 && back?.spread == 4, "profile layout round trip")
    check((try? decodeLayout(Data(#"{"bindings": [{"key": 1, "label": "S", "x": 0.5, "y": 0.5}]}"#.utf8)))?.rotation == 0,
          "a shared layout file without rotation or spread still imports")
    check(gaussianOffset(0) == (0, 0), "spread 0 is exact")
    check((0..<1000).allSatisfy { _ in let o = gaussianOffset(3); return (o.0 * o.0 + o.1 * o.1).squareRoot() <= 7.5 + 1e-9 },
          "spread stays within 2.5 standard deviations")
    let units = annexBUnits([0, 0, 0, 1, 0x40, 1, 0, 0, 1, 0x42, 1, 0, 0, 0, 0, 1, 0x26, 1, 0xAA])
    check(units == [[0x40, 1], [0x42, 1], [0x26, 1, 0xAA]], "Annex-B split")
    // Two arrows measured in the game: pushed (-40, -20) and straight up, both to full range.
    let left = castPush(537.0 / 1565, 328.0 / 723, aspect: 1565.0 / 723, range: 1)
    check(abs(left.0 + 0.894) < 0.03 && abs(left.1 + 0.447) < 0.03, "cast: diagonal arrow \(left)")
    let top = castPush(0.5, 240.0 / 723, aspect: 1565.0 / 723, range: 1)
    check(abs(top.0) < 0.01 && abs(top.1 + 1) < 0.03, "cast: up arrow \(top)")
    // A hand that swipes 15 degrees to the left of straight: calibration takes the tilt out.
    let lean = 15 * Double.pi / 180
    let tilted = [(0.0, -1.0), (1.0, 0.0), (0.0, 1.0), (-1.0, 0.0)].map { ($0.0 * cos(lean) + $0.1 * sin(lean), $0.1 * cos(lean) - $0.0 * sin(lean)) }
    var swipe = Swipe()
    swipe.matchPicture = false
    swipe.matrix = Swipe.fit(tilted)
    let straight = swipe.ground(tilted[0].0, tilted[0].1)
    check(abs(straight.0) < 0.001 && abs(straight.1 + 1) < 0.001, "swipe: calibration takes out a tilt \(straight)")
    check(Swipe.fit([(0, 1), (1, 0), (0, 1), (-1, 0)]) == nil, "swipe: a swipe the wrong way is refused")
    check(Keyboard.codes[4] == 0 && Keyboard.codes[0x14] == 12 && Keyboard.codes[0x1E] == 18, "keyboard: A, Q and 1")
    print(failures.isEmpty ? "ok" : failures.map { "FAIL: " + $0 }.joined(separator: "\n"))
    return failures.isEmpty
}

/// Raw finger positions from the trackpad, read through the system's MultitouchSupport library. Normal trackpad events
/// will not do: macOS holds them back while keys are being pressed, which is all the time in a game.
enum Trackpad {
    /// Called on the main thread with the aiming finger, 0...1 from the bottom left, or nil when it lifts.
    @MainActor static var onFinger: ((Double, Double)?) -> Void = { _ in }
    private(set) nonisolated(unsafe) static var running = false
    private nonisolated(unsafe) static var tracked: Int32 = -1  // the finger that aims
    private nonisolated(unsafe) static var owner: UnsafeMutableRawPointer?  // the trackpad that finger is on
    private static let lock = NSLock()  // each trackpad calls back on its own thread

    private typealias Frame = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, Frame) -> Void
    private typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32

    static func start() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard !running, let lib = dlopen(path, RTLD_LAZY), let create = dlsym(lib, "MTDeviceCreateList"),
              let register = dlsym(lib, "MTRegisterContactFrameCallback"), let begin = dlsym(lib, "MTDeviceStart"),
              let list = unsafeBitCast(create, to: CreateList.self)()?.takeRetainedValue() else { return }
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            _ = Unmanaged<AnyObject>.fromOpaque(raw).retain()  // keep the device while its callback runs
            unsafeBitCast(register, to: Register.self)(device) { device, fingers, count, _, _ in
                Trackpad.frame(device, fingers, Int(count))
                return 0
            }
            _ = unsafeBitCast(begin, to: Start.self)(device, 0)
            running = true
        }
    }

    /// One frame of contacts, 96 bytes each: id at 16, state at 20 (3 and 4: on the pad), position at 32 and 36.
    private static func frame(_ device: UnsafeMutableRawPointer?, _ fingers: UnsafeMutableRawPointer?, _ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        if tracked != -1 && device != owner { return }  // one finger aims at a time
        var best: (id: Int32, x: Double, y: Double)?
        if let fingers {
            for i in 0..<max(0, min(count, 16)) {
                let p = fingers + i * 96
                let id = p.load(fromByteOffset: 16, as: Int32.self), state = p.load(fromByteOffset: 20, as: Int32.self)
                let x = Double(p.load(fromByteOffset: 32, as: Float.self)), y = Double(p.load(fromByteOffset: 36, as: Float.self))
                guard state == 3 || state == 4, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { continue }
                if id == tracked {
                    best = (id, x, y)
                    break
                }
                // A new finger must land right of the left hand's palm and thumb.
                if x > 0.35, best == nil || x > best!.x { best = (id, x, y) }
            }
        }
        let changed = best?.id != tracked && tracked != -1
        if best == nil && tracked == -1 { return }
        tracked = best?.id ?? -1
        owner = device
        let point = best.map { ($0.x, $0.y) }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if changed { onFinger(nil) }
                if let point { onFinger(point) }
            }
        }
    }
}

/// Trackpad aiming settings. Lengths are in trackpad heights.
struct Swipe: Codable, Equatable {
    var length = 0.12        // a swipe this long is full range
    var steady = 0.35        // 0...1: how much finger jitter is smoothed out
    var keep = 0.35          // seconds the aim stays after the finger lifts
    var matchPicture = true  // aim the way it looks on screen, not the way the ground lies under the tilted camera
    var matrix: [Double]? = nil  // from calibration: turns this hand's up, right, down and left into straight ones

    /// The same settings with every number inside its range. A damaged file must not break aiming.
    var checked: Swipe {
        var s = self
        s.length = length.isFinite ? min(max(length, 0.05), 0.25) : 0.12
        s.steady = steady.isFinite ? min(max(steady, 0), 1) : 0.35
        s.keep = keep.isFinite ? min(max(keep, 0), 1) : 0.35
        if let a = matrix, a.count != 4 || !a.allSatisfy({ $0.isFinite && abs($0) < 10 }) { s.matrix = nil }
        return s
    }

    /// A finger movement (x right, y down, length 0...1) to a direction on the ground, in the same terms.
    func ground(_ dx: Double, _ dy: Double) -> (Double, Double) {
        let len = (dx * dx + dy * dy).squareRoot()
        guard len > 1e-6 else { return (0, 0) }
        var x = dx, y = dy
        if let a = matrix, a.count == 4 { (x, y) = (a[0] * dx + a[1] * dy, a[2] * dx + a[3] * dy) }
        if matchPicture { (x, y) = pictureToGround(x, y) }
        let n = (x * x + y * y).squareRoot()
        return n > 1e-6 ? (x / n * len, y / n * len) : (0, 0)
    }

    /// The matrix that best turns the four measured swipes (up, right, down, left) into straight ones. nil: they make no sense.
    static func fit(_ swipes: [(Double, Double)]) -> [Double]? {
        let ideal = [(0.0, -1.0), (1.0, 0.0), (0.0, 1.0), (-1.0, 0.0)]
        guard swipes.count == 4 else { return nil }
        var (uxx, uxy, uyy, ixx, ixy, iyx, iyy) = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        for (s, t) in zip(swipes, ideal) {
            let n = (s.0 * s.0 + s.1 * s.1).squareRoot()
            guard n > 1e-6 else { return nil }
            let (x, y) = (s.0 / n, s.1 / n)
            guard x * t.0 + y * t.1 > 0.5 else { return nil }  // more than 60 degrees off: the wrong way
            uxx += x * x
            uxy += x * y
            uyy += y * y
            ixx += t.0 * x
            ixy += t.0 * y
            iyx += t.1 * x
            iyy += t.1 * y
        }
        let det = uxx * uyy - uxy * uxy
        guard det > 0.5 else { return nil }
        return [(ixx * uyy - ixy * uxy) / det, (ixy * uxx - ixx * uxy) / det, (iyx * uyy - iyy * uxy) / det, (iyy * uxx - iyx * uxy) / det]
    }
}

/// A direction as it looks in the picture to the same direction on the ground. The camera is tilted, so the ground's
/// depth looks shorter than its width.
func pictureToGround(_ x: Double, _ y: Double) -> (Double, Double) { (x / Camera.f, y / Camera.g) }

/// The keyboard read straight from the driver, on its own thread. Window events come later: they first pass every app
/// that watches the keyboard, then wait for this app's own turn. Needs the Input Monitoring permission.
enum Keyboard {
    /// Key code, down, and the driver's time in seconds of uptime. Called on the main thread.
    @MainActor static var onKey: (UInt16, Bool, Double) -> Void = { _, _, _ in }
    /// True once keys really arrive this way. Until then the window events are used.
    @MainActor static var live = false
    private nonisolated(unsafe) static var manager: IOHIDManager?
    private static let tick: Double = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return Double(t.numer) / Double(t.denom) / 1e9
    }()

    static var allowed: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }

    static func start() {
        if !allowed { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
        IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                          kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(m, { _, _, _, value in
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == UInt32(kHIDPage_KeyboardOrKeypad),
                  let code = Keyboard.codes[IOHIDElementGetUsage(element)] else { return }
            let down = IOHIDValueGetIntegerValue(value) != 0
            let time = Double(IOHIDValueGetTimeStamp(value)) * Keyboard.tick
            DispatchQueue.main.async { MainActor.assumeIsolated { Keyboard.onKey(code, down, time) } }
        }, nil)
        let thread = Thread {
            guard let m = manager else { return }
            IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            _ = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// USB key usages to Mac key codes.
    static let codes: [UInt32: UInt16] = {
        var t: [UInt32: UInt16] = [:]
        let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        for (i, k) in letters.enumerated() { t[UInt32(4 + i)] = k }
        for (i, k) in [UInt16(18), 19, 20, 21, 23, 22, 26, 28, 25, 29].enumerated() { t[UInt32(0x1E + i)] = k }
        let rest: [(UInt32, UInt16)] = [
            (0x28, 36), (0x29, 53), (0x2A, 51), (0x2B, 48), (0x2C, 49), (0x2D, 27), (0x2E, 24), (0x2F, 33), (0x30, 30),
            (0x31, 42), (0x33, 41), (0x34, 39), (0x35, 50), (0x36, 43), (0x37, 47), (0x38, 44), (0x4F, 124), (0x50, 123),
            (0x51, 125), (0x52, 126), (0xE0, 59), (0xE1, 56), (0xE2, 58), (0xE3, 55), (0xE4, 62), (0xE5, 60), (0xE6, 61), (0xE7, 54),
        ]
        for (u, k) in rest { t[u] = k }
        return t
    }()
}
