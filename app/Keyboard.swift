import AppKit
import IOKit.hid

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
