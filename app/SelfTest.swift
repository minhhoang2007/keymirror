import AppKit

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
