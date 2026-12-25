import AppKit

/// Raw finger positions from the trackpad, read through the system's MultitouchSupport library. Normal trackpad events
/// will not do: macOS holds them back while keys are being pressed, which is all the time in a game.
enum Trackpad {
    /// Called on the main thread with the aiming finger, 0...1 from the bottom left, or nil when it lifts.
    @MainActor static var onFinger: ((Double, Double)?) -> Void = { _ in }
    private(set) nonisolated(unsafe) static var running = false
    private nonisolated(unsafe) static var tracked: Int32 = -1  // the finger that aims, -1: none
    private nonisolated(unsafe) static var owner: UnsafeMutableRawPointer?  // the trackpad that finger is on
    private nonisolated(unsafe) static var known: Set<Int32> = []  // every contact in the last frame
    private nonisolated(unsafe) static var moved = (x: 0.0, y: 0.0, at: 0.0)  // where and when the aiming finger last moved
    private nonisolated(unsafe) static var lastFrame = 0.0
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
    ///
    /// The finger that aims is the one that moves. A palm or thumb may already rest on the pad, and must not block the
    /// finger that comes after it. So a new contact takes over unless the current one has moved in the last moment.
    private static func frame(_ device: UnsafeMutableRawPointer?, _ fingers: UnsafeMutableRawPointer?, _ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if tracked != -1 && device != owner {
            // One finger aims at a time. A pad that went quiet without reporting a lift no longer counts.
            if now - lastFrame < 0.3 { return }
            tracked = -1
            known.removeAll()
        }
        var contacts: [(id: Int32, x: Double, y: Double)] = []
        if let fingers {
            for i in 0..<max(0, min(count, 16)) {
                let p = fingers + i * 96
                let id = p.load(fromByteOffset: 16, as: Int32.self), state = p.load(fromByteOffset: 20, as: Int32.self)
                let x = Double(p.load(fromByteOffset: 32, as: Float.self)), y = Double(p.load(fromByteOffset: 36, as: Float.self))
                guard state == 3 || state == 4, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { continue }
                contacts.append((id, x, y))
            }
        }
        lastFrame = now
        owner = device
        let current = contacts.first { $0.id == tracked }
        if let c = current, abs(c.x - moved.x) + abs(c.y - moved.y) > 0.012 { moved = (c.x, c.y, now) }
        let busy = current != nil && now - moved.at < 0.15
        // A new contact right of the left hand's palm and thumb.
        let fresh = contacts.first { !known.contains($0.id) && $0.x > 0.3 }
        // After a lift, a finger still on the pad takes over, so none is left out for good.
        var next = current
        if let fresh, !busy { next = fresh } else if current == nil { next = contacts.filter { $0.x > 0.3 }.max { $0.x < $1.x } }
        known = Set(contacts.map { $0.id })
        let id = next?.id ?? -1, changed = id != tracked && tracked != -1
        if id == -1 && tracked == -1 { return }
        if let n = next, n.id != tracked { moved = (n.x, n.y, now) }
        tracked = id
        let point = next.map { ($0.x, $0.y) }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if changed { onFinger(nil) }
                if let point { onFinger(point) }
            }
        }
    }
}
