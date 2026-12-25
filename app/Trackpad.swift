import AppKit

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
