import AppKit

/// The phone picture with the key markers on top. Layer-hosting: the view owns its layer tree.
final class ScreenView: NSView {
    unowned let c: Controller
    /// Picture size in the phone's native portrait orientation. The first video key frame sets it.
    var native = CGSize(width: 1206, height: 2622) { didSet { relayout() } }
    private var videoLayer: CALayer?
    private let overlay = CALayer()
    private let painter = Painter()
    private let arrow = AimArrow()
    private var link: CADisplayLink?
    private var lastFrame = 0.0
    private var rings: [CAShapeLayer] = []
    private let toast = CATextLayer()

    init(_ c: Controller) {
        self.c = c
        super.init(frame: NSRect(x: 0, y: 0, width: 395, height: 860))
        layer = CALayer()
        layer!.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
        painter.view = self
        overlay.delegate = painter
        overlay.actions = ["contents": NSNull()]  // markers change at once, with no fade
        layer!.addSublayer(overlay)
        layer!.addSublayer(arrow.layer)
    }

    /// Shows where the next skill goes. The marker eases toward `d` on the display's own clock. The touch sent to the
    /// phone never waits for it.
    func showAim(_ d: (Double, Double)?) {
        arrow.aim(d)
        if link == nil, window != nil {
            link = displayLink(target: self, selector: #selector(stepAim(_:)))
            link?.add(to: .main, forMode: .common)
        }
        if link?.isPaused == true || lastFrame == 0 { lastFrame = CACurrentMediaTime() }
        link?.isPaused = false
    }

    @objc private func stepAim(_ link: CADisplayLink) {
        let t = CACurrentMediaTime()
        let moving = arrow.step(min(t - lastFrame, 0.05), in: picture)
        lastFrame = t
        if !moving { link.isPaused = true }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var shownSize: CGSize { c.config.rotation % 180 == 0 ? native : CGSize(width: native.height, height: native.width) }

    /// Where the picture is: aspect-fit and centered.
    var picture: CGRect {
        let s = shownSize
        let k = min(bounds.width / s.width, bounds.height / s.height)
        return CGRect(x: (bounds.width - s.width * k) / 2, y: (bounds.height - s.height * k) / 2,
                      width: s.width * k, height: s.height * k)
    }

    func setVideo(_ l: CALayer) {
        videoLayer?.removeFromSuperlayer()
        videoLayer = l
        layer!.insertSublayer(l, below: overlay)
        relayout()
    }

    func relayout() {
        let r = picture, rot = c.config.rotation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.frame = bounds
        overlay.contentsScale = window?.backingScaleFactor ?? 2
        if let v = videoLayer {
            v.setAffineTransform(.identity)
            v.bounds = rot % 180 == 0 ? CGRect(origin: .zero, size: r.size) : CGRect(x: 0, y: 0, width: r.height, height: r.width)
            v.position = CGPoint(x: r.midX, y: r.midY)
            v.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rot) * .pi / 180))
        }
        CATransaction.commit()
        redraw()
    }

    /// A short message in the middle of the picture that fades by itself.
    func announce(_ text: String) {
        guard let host = layer else { return }
        let r = picture, size = CGSize(width: 220, height: 34)
        toast.string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: NSColor.white])
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if toast.superlayer == nil { host.addSublayer(toast) }
        toast.alignmentMode = .center
        toast.contentsScale = window?.backingScaleFactor ?? 2
        toast.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        toast.cornerRadius = 10
        toast.frame = CGRect(x: r.midX - size.width / 2, y: r.minY + r.height * 0.72, width: size.width, height: size.height)
        toast.opacity = 0
        CATransaction.commit()
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.1, 0.7, 1]
        fade.duration = 1.1
        toast.add(fade, forKey: "fade")
    }

    /// PLAY: rings around the held controls. Layers only, because redrawing the whole overlay for a key costs a frame.
    func highlight() {
        guard let host = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let bindings = c.config.bindings
        while rings.count < bindings.count {
            let ring = CAShapeLayer()
            ring.fillColor = NSColor.systemGreen.withAlphaComponent(0.25).cgColor
            ring.strokeColor = NSColor.systemGreen.cgColor
            ring.lineWidth = 2
            ring.isHidden = true
            host.addSublayer(ring)
            rings.append(ring)
        }
        for (i, ring) in rings.enumerated() {
            guard i < bindings.count, !c.editing, bindings[i].aim == nil else {
                ring.isHidden = true
                continue
            }
            let b = bindings[i], held = c.fingers.held[(b.stick != nil ? Controller.stickSource : Controller.spotSource) + i] != nil
            if held {
                let p = viewPoint(b.x, b.y), r = b.stick != nil ? areaRadius(b) : 16
                ring.path = CGPath(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r), transform: nil)
            }
            ring.isHidden = !held
        }
    }

    func redraw() {
        highlight()
        overlay.setNeedsDisplay()
        c.updatePanel()
    }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        relayout()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        relayout()
    }

    /// View point to native portrait 0...1, clamped to the picture.
    func nativePoint(_ p: CGPoint) -> (Double, Double) {
        let r = picture
        let u = min(max((p.x - r.minX) / r.width, 0), 1), v = min(max((r.maxY - p.y) / r.height, 0), 1)
        return toNative(Double(u), Double(v), c.config.rotation)
    }

    func viewPoint(_ x: Double, _ y: Double) -> CGPoint {
        let (u, v) = toShown(x, y, c.config.rotation)
        let r = picture
        return CGPoint(x: r.minX + CGFloat(u) * r.width, y: r.maxY - CGFloat(v) * r.height)
    }

    /// View points per native pixel.
    private var scale: CGFloat { picture.width / shownSize.width }

    /// A joystick's or aim area's radius in view points (0 for a spot).
    func areaRadius(_ b: Binding) -> CGFloat { CGFloat(b.stick?.radius ?? b.aim?.radius ?? 0) * native.width * scale }

    /// The index of the marker under p, if any. Spots win over the areas they sit in.
    func marker(at p: CGPoint) -> Int? {
        let bindings = c.config.bindings
        let distance = { (i: Int) -> CGFloat in
            let q = self.viewPoint(bindings[i].x, bindings[i].y)
            return hypot(q.x - p.x, q.y - p.y)
        }
        return bindings.indices.last { bindings[$0].isSpot && distance($0) <= 18 }
            ?? bindings.indices.last { !bindings[$0].isSpot && distance($0) <= areaRadius(bindings[$0]) + 8 }
    }

    /// True when p is on area i's ring: dragging there resizes it.
    func onRing(_ i: Int, _ p: CGPoint) -> Bool {
        let b = c.config.bindings[i]
        guard !b.isSpot else { return false }
        let q = viewPoint(b.x, b.y)
        return abs(hypot(q.x - p.x, q.y - p.y) - areaRadius(b)) <= 8
    }

    /// The radius (0...1 of the native width) that puts area i's ring through p.
    func radius(at p: CGPoint, around i: Int) -> Double {
        let b = c.config.bindings[i]
        let q = viewPoint(b.x, b.y)
        return min(max(Double(hypot(q.x - p.x, q.y - p.y) / (native.width * scale)), 0.03), 0.5)
    }

    func drawOverlay() {
        let edit = c.editing
        for (i, b) in c.config.bindings.enumerated() {
            let source = b.stick != nil ? Controller.stickSource + i : b.aim != nil ? Controller.aimSource : Controller.spotSource + i
            let on = c.active(b)
            if !on && !edit { continue }  // PLAY shows only the live layer (Caps Lock: vehicle)
            let held = edit && c.fingers.held[source] != nil || (b.aim != nil && c.aiming)
            let base: NSColor = b.layer == "vehicle" ? .systemTeal : .white
            let color: NSColor = held ? .systemGreen : (i == c.selected ? .systemOrange : base)
            let strong = on && (edit || held)
            if b.stick != nil {
                drawStick(b, color, strong: strong)
            } else if b.aim != nil {
                drawAim(b, color, strong: strong)
            } else {
                drawMarker(viewPoint(b.x, b.y), b.label, color, strong: strong, quick: b.tap == true)
            }
        }
        if let p = c.pending { drawMarker(viewPoint(p.0, p.1), "?", .systemOrange, strong: true, quick: false) }
        if !edit && !c.helperVideo {
            NSColor.black.withAlphaComponent(0.45).setFill()  // a still picture, not live: dim it
            NSBezierPath(rect: picture).fill()
            banner("Playing: look at the phone · ⌘E to edit")
        }
        guard edit else { return }
        let areaSelected = c.selected.map { !c.config.bindings[$0].isSpot } ?? false
        let hint = areaSelected ? "Drag to move · drag the ring to resize · Delete removes"
            : c.pending != nil || c.selected != nil ? "Press a key or right-click · ⌘B left click · ⌘T quick tap · ⌘J joystick · ⌘L aim"
            : "Click a spot, then press a key · ⌘J joystick · ⌘L aim area"
        banner(hint)
    }

    /// A one-line hint at the top of the picture.
    private func banner(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        let r = picture
        let box = CGRect(x: r.midX - size.width / 2 - 8, y: r.maxY - size.height - 20, width: size.width + 16, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
    }

    /// A joystick: its ring and one key label per direction, as the picture shows them (view y goes up).
    private func drawStick(_ b: Binding, _ color: NSColor, strong: Bool) {
        let a: CGFloat = strong ? 1 : 0.5
        let c = viewPoint(b.x, b.y), r = areaRadius(b)
        let ring = NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        color.withAlphaComponent(0.12 * a).setFill()
        ring.fill()
        color.withAlphaComponent(0.85 * a).setStroke()
        ring.lineWidth = 2
        ring.stroke()
        NSBezierPath(ovalIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)).fill()
        let inset = min(14, r / 2)
        let spots = [CGPoint(x: c.x, y: c.y + r - inset), CGPoint(x: c.x - r + inset, y: c.y),
                     CGPoint(x: c.x, y: c.y - r + inset), CGPoint(x: c.x + r - inset, y: c.y)]
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 12),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(a)]
        for (s, l) in zip(spots, b.label) {
            let t = String(l) as NSString
            let size = t.size(withAttributes: attrs)
            t.draw(at: CGPoint(x: s.x - size.width / 2, y: s.y - size.height / 2), withAttributes: attrs)
        }
    }

    /// The aim area: a dashed ring with a crosshair. While aiming, mouse moves swipe a finger inside it.
    private func drawAim(_ b: Binding, _ color: NSColor, strong: Bool) {
        let a: CGFloat = strong ? 1 : 0.5
        let c = viewPoint(b.x, b.y), r = areaRadius(b)
        let ring = NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        color.withAlphaComponent(0.08 * a).setFill()
        ring.fill()
        color.withAlphaComponent(0.85 * a).setStroke()
        ring.lineWidth = 2
        ring.setLineDash([6, 4], count: 2, phase: 0)
        ring.stroke()
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: c.x - 10, y: c.y))
        cross.line(to: CGPoint(x: c.x + 10, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: c.y - 10))
        cross.line(to: CGPoint(x: c.x, y: c.y + 10))
        cross.lineWidth = 2
        cross.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(a)]
        let label = "AIM ( ` )" as NSString
        let size = label.size(withAttributes: attrs)
        label.draw(at: CGPoint(x: c.x - size.width / 2, y: c.y - r + 6), withAttributes: attrs)
    }

    /// A tap/hold spot. A dashed ring marks a quick tap.
    private func drawMarker(_ p: CGPoint, _ label: String, _ color: NSColor, strong: Bool, quick: Bool) {
        let a: CGFloat = strong ? 1 : 0.5
        let ring = NSBezierPath(ovalIn: CGRect(x: p.x - 16, y: p.y - 16, width: 32, height: 32))
        color.withAlphaComponent(0.3 * a).setFill()
        ring.fill()
        color.withAlphaComponent(0.9 * a).setStroke()
        ring.lineWidth = 2
        if quick { ring.setLineDash([4, 3], count: 2, phase: 0) }
        ring.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: label.count > 2 ? 9 : 13),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(a)]
        let s = (label as NSString).size(withAttributes: attrs)
        (label as NSString).draw(at: CGPoint(x: p.x - s.width / 2, y: p.y - s.height / 2), withAttributes: attrs)
    }

    override func mouseDown(with e: NSEvent) { c.mouse(.down, at: convert(e.locationInWindow, from: nil)) }
    override func mouseDragged(with e: NSEvent) { c.mouse(.drag, at: convert(e.locationInWindow, from: nil)) }
    override func mouseUp(with e: NSEvent) { c.mouse(.up, at: convert(e.locationInWindow, from: nil)) }
    // EDIT: a right or middle click binds that mouse button to the spot (pressed while aiming).
    override func rightMouseDown(with e: NSEvent) { c.bindMouseButton(leftMouse + 1, at: convert(e.locationInWindow, from: nil)) }
    override func otherMouseDown(with e: NSEvent) {
        c.bindMouseButton(leftMouse + UInt16(e.buttonNumber), at: convert(e.locationInWindow, from: nil))
    }
}

/// Draws the overlay layer. A separate delegate object, because the view's own layer already has one.
private final class Painter: NSObject, CALayerDelegate {
    weak var view: ScreenView?

    func draw(_ layer: CALayer, in ctx: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        MainActor.assumeIsolated { view?.drawOverlay() }
        NSGraphicsContext.restoreGraphicsState()
    }
}
