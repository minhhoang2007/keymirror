// Skill aiming: from a finger or the cursor to a direction on the game's ground.
import Foundation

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
