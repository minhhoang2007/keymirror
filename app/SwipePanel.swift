import AppKit

/// Settings for aiming skills with the trackpad. Each change works at once, with the marker in the game as the preview.
@MainActor
final class SwipePanel: NSObject, NSWindowDelegate {
    private unowned let c: Controller
    private let panel: NSPanel
    private let message = NSTextField(wrappingLabelWithString: "")
    private var length: NSSlider!, steady: NSSlider!, keep: NSSlider!, match: NSButton!

    init(_ c: Controller) {
        self.c = c
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.title = "Skill Swipe"
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        length = slider(0.05, 0.25)
        steady = slider(0, 1)
        keep = slider(0, 1)
        match = NSButton(checkboxWithTitle: "Aim the way it looks on screen", target: self, action: #selector(changed))
        let calibrate = NSButton(title: "Calibrate…", target: self, action: #selector(calibrate))
        let reset = NSButton(title: "Reset", target: self, action: #selector(resetAll))
        message.font = .systemFont(ofSize: 12, weight: .medium)
        message.preferredMaxLayoutWidth = 280
        let buttons = NSStackView(views: [calibrate, reset])
        let stack = NSStackView(views: [
            buttons, message,
            row("Swipe length", "Short: a small flick is full range. Long: finer control.", length),
            row("Steadiness", "Higher ignores more finger shake.", steady),
            row("Keep aim after lifting", "How long the direction stays once the finger is up.", keep),
            match,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 18, right: 20)
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        refresh()
        say("Calibrate learns how your hand swipes: four swipes, about ten seconds.")
    }

    private func slider(_ low: Double, _ high: Double) -> NSSlider {
        let s = NSSlider(value: low, minValue: low, maxValue: high, target: self, action: #selector(changed))
        s.widthAnchor.constraint(equalToConstant: 280).isActive = true
        return s
    }

    private func row(_ title: String, _ hint: String, _ control: NSView) -> NSView {
        let name = NSTextField(labelWithString: title), note = NSTextField(labelWithString: hint)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let s = NSStackView(views: [name, note, control])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 3
        return s
    }

    func say(_ text: String) { message.stringValue = text }

    func windowWillClose(_ note: Notification) {
        c.stopCalibration()
        say("Calibrate learns how your hand swipes: four swipes, about ten seconds.")
    }

    func refresh() {
        let s = c.swipe
        length.doubleValue = s.length
        steady.doubleValue = s.steady
        keep.doubleValue = s.keep
        match.state = s.matchPicture ? .on : .off
    }

    func show(beside window: NSWindow) {
        refresh()
        let f = window.frame, room = (window.screen?.visibleFrame.maxX ?? f.maxX) - f.maxX, w = panel.frame.width
        panel.setFrameTopLeftPoint(NSPoint(x: room > w + 8 ? f.maxX + 8 : f.maxX - w - 16, y: f.maxY - 40))
        panel.level = .floating
        panel.orderFront(nil)
    }

    @objc private func changed() {
        var s = c.swipe
        s.length = length.doubleValue
        s.steady = steady.doubleValue
        s.keep = keep.doubleValue
        s.matchPicture = match.state == .on
        c.setSwipe(s)
    }

    @objc private func calibrate() { c.startCalibration() }

    @objc private func resetAll() {
        c.setSwipe(Swipe())
        refresh()
        say("Back to the defaults.")
    }
}
