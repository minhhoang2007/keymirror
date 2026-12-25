import AppKit

/// The aim marker: a strip of light on the ground from the hero to the skill's reach, drawn with the game camera's
/// perspective. Only paths and gradients change, so a frame costs next to nothing.
@MainActor
final class AimArrow {
    let layer = CALayer()
    private let lane = CAGradientLayer(), edge = CAGradientLayer()
    private let laneMask = CAShapeLayer(), edgeMask = CAShapeLayer()
    private let marks = [CAShapeLayer(), CAShapeLayer(), CAShapeLayer()]
    private let rim = CAShapeLayer()
    private var angle = 0.0, reach = 0.0, alpha = 0.0        // what is on screen
    private var wantAngle = 0.0, wantReach = 0.0, wantAlpha = 0.0

    init() {
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
        lane.colors = [color(0.3, 0.8, 1, 0), color(0.3, 0.8, 1, 0.2), color(0.45, 0.9, 1, 0.45)]
        lane.locations = [0, 0.4, 1]
        lane.mask = laneMask
        edge.colors = [color(0.6, 0.95, 1, 0), color(0.6, 0.95, 1, 0.3), color(0.95, 1, 1, 0.95)]
        edge.locations = [0, 0.3, 1]
        edge.mask = edgeMask
        for (mark, a) in zip(marks, [0.96, 0.5, 0.22]) { mark.fillColor = color(1, 1, 1, a) }
        rim.fillColor = color(0.9, 1, 1, 0.85)
        for glowing in [marks[0], rim] {
            glowing.shadowColor = color(0.25, 0.75, 1, 1)
            glowing.shadowOpacity = 0.8
            glowing.shadowOffset = .zero
        }
        let parts: [CALayer] = [lane, edge, marks[0], marks[1], marks[2], rim]
        for part in parts { layer.addSublayer(part) }
        layer.opacity = 0
    }

    func aim(_ d: (Double, Double)?) {
        guard let d, d.0 * d.0 + d.1 * d.1 > 0.01 else {
            wantAlpha = 0
            return
        }
        wantAngle = atan2(-d.1, d.0)
        wantReach = 0.55 + 0.45 * min((d.0 * d.0 + d.1 * d.1).squareRoot(), 1)
        wantAlpha = 1
        if alpha < 0.02 {  // appears already pointing the right way, and grows out of the hero
            angle = wantAngle
            reach = wantReach * 0.8
        }
    }

    /// Moves toward the wanted aim. False once it has arrived.
    func step(_ dt: Double, in r: CGRect) -> Bool {
        let turn = atan2(sin(wantAngle - angle), cos(wantAngle - angle))  // the short way around
        let fast = 1 - exp(-dt / 0.028), soft = 1 - exp(-dt / 0.045)
        angle += turn * fast
        reach += (wantReach - reach) * soft
        alpha += (wantAlpha - alpha) * soft
        let done = abs(turn) < 0.002 && abs(wantReach - reach) < 0.002 && abs(wantAlpha - alpha) < 0.01
        if done { (angle, reach, alpha) = (wantAngle, wantReach, wantAlpha) }
        draw(r)
        return !done
    }

    private func draw(_ r: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.opacity = Float(alpha)
        guard alpha > 0 else { return }
        layer.frame = CGRect(origin: .zero, size: CGSize(width: r.maxX, height: r.maxY))
        let w = Double(r.width), h = Double(r.height), dx = cos(angle), dz = sin(angle), tip = reach
        /// A point `a` along the aim and `b` to its side, on the ground, in the skill's range.
        func ground(_ a: Double, _ b: Double) -> CGPoint {
            let x = dx * a - dz * b, z = dz * a + dx * b, k = 1 + Camera.k * z
            return CGPoint(x: Double(r.minX) + Camera.hero.0 * w + Camera.f * x / k * h,
                           y: Double(r.maxY) - Camera.hero.1 * h + Camera.g * z / k * h)
        }
        func shape(_ points: [(Double, Double)], into path: CGMutablePath) {
            path.addLines(between: points.map { ground($0.0, $0.1) })
            path.closeSubpath()
        }
        func chevron(_ at: Double, _ size: Double, _ thick: Double) -> CGPath {
            let p = CGMutablePath(), back = at - size - thick * 0.55, side = size - thick * 0.35
            shape([(at, 0), (at - size, size), (back, side), (at - thick * 1.25, 0), (back, -side), (at - size, -size)], into: p)
            return p
        }
        let half = 0.05, neck = tip - 0.075
        let body = CGMutablePath()
        shape([(0.12, half * 0.5), (neck, half), (tip, 0), (neck, -half), (0.12, -half * 0.5)], into: body)
        let sides = CGMutablePath()
        for q in [1.0, -1.0] {
            shape([(0.28, q * half * 0.62), (neck, q * half), (tip, 0), (tip - 0.022, 0), (neck - 0.007, q * (half - 0.013)),
                   (0.28, q * (half * 0.62 - 0.002))], into: sides)
        }
        var outer: [(Double, Double)] = [], inner: [(Double, Double)] = []
        for i in 0...24 {
            let t = (Double(i) / 12 - 1) * 0.36, radius = tip + 0.05, thick = 0.011 * max(0, cos(t / 0.36 * .pi / 2))
            outer.append(((radius + thick) * cos(t), (radius + thick) * sin(t)))
            inner.append((radius * cos(t), radius * sin(t)))
        }
        let arc = CGMutablePath()
        shape(outer + inner.reversed(), into: arc)

        let size = layer.bounds.size, from = ground(0.12, 0), to = ground(tip + 0.06, 0)
        for (gradient, mask, path) in [(lane, laneMask, body), (edge, edgeMask, sides)] {
            gradient.frame = layer.bounds
            gradient.startPoint = CGPoint(x: from.x / size.width, y: from.y / size.height)
            gradient.endPoint = CGPoint(x: to.x / size.width, y: to.y / size.height)
            mask.path = path
        }
        for (mark, (at, big, thick)) in zip(marks, [(tip - 0.115, 0.062, 0.030), (tip - 0.205, 0.055, 0.024), (tip - 0.285, 0.048, 0.020)]) {
            mark.path = chevron(at, big, thick)
        }
        rim.path = arc
        for glowing in [marks[0], rim] {
            glowing.shadowPath = glowing.path
            glowing.shadowRadius = CGFloat(h) * 0.009
        }
    }
}
