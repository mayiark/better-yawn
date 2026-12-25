import SwiftUI

/// The pillow's tears, drawn in a 512 box like the pillow's, but this one stands still. First they drop one by one.
/// Then they come faster, until they are two streams into a puddle.
struct Tears {
    enum Mood {
        /// One tear, a pause, and one from the other eye.
        case drip
        case pour
        /// macOS asks for the password. Tears in the air land quickly, and for a moment no new one falls, in case the
        /// window stands still then. After that it goes on calmly.
        case hold
        case stop
    }

    private struct Tear {
        var isLeft: Bool, size: Double
        /// How big it is already, up to 1.
        var grown: Spring
        /// Its middle, once it has let go.
        var place: CGPoint?
        var speed = 0.0
    }
    /// It jumps out of the puddle.
    private struct Drop {
        var x: Double, out: Double, up: Double, size: Double, age = 0.0
        var isDown: Bool { age > 2 * up / Tears.gravity + 0.04 }
    }

    private(set) var time = 0.0
    private var tears: [Tear] = [], drops: [Drop] = []
    /// Until the next tear, and how many there were.
    private var pause = 0.3, count = 0
    /// How long they have come faster, and how long macOS has asked.
    private var poured = 0.0, held = 0.0
    /// How far down the streams are, and how far down they end after the last tear. From 0 at the eyes to 1 in the puddle.
    private var head = 0.0, tail = 0.0, speed = 0.0
    private var puddle = Spring(0, 60, 11)

    private static let floor = 459.0, gravity = 1500.0
    /// The streams begin this long after the tears came faster, and need as long again until they are wide.
    private static let streams = 1.7
    /// The ends of a stream are round, over this part of its length.
    private static let round = 0.18
    /// Not in step, or it would look like a machine.
    private static let pauses = [1.3, 1.7, 1.1, 1.9, 1.4], sizes = [18.0, 16, 19, 17]
    /// The drops that jump out of the puddle: when, how far out, how high and how big. On the right they come a
    /// little later.
    private static let jumps = [(0.2, 120.0, 400.0, 13.0), (1.1, 80, 330, 10), (1.9, 130, 360, 11)], sobLength = 3.4

    var isDry: Bool { head == 0 && tears.isEmpty && drops.isEmpty && puddle.target == 0 && puddle.isDone(within: 0.01) }
    var isInTheAir: Bool { !drops.isEmpty || head > 0 && head < 1 || tail > 0 || tears.contains { $0.place != nil } }
    var isStreaming: Bool { head >= 1 && tail == 0 }

    /// How the body moves with it: slowly up, and slower down. About from -1 to 1.
    static func sob(at time: Double) -> Double {
        let turn = 2 * Double.pi * time / sobLength
        return sin(turn) + 0.25 * sin(2 * turn)
    }

    mutating func step(_ time: Double, _ mood: Mood, from pillow: Pillow) {
        let before = self.time
        self.time += time
        held = mood == .hold ? held + time : 0
        poured = mood == .pour ? poured + time : mood == .hold ? poured : 0
        let hurries = mood == .stop || mood == .hold && held < 0.6, stops = mood == .drip || mood == .stop

        stepTears(time, hurries ? time * 4 : time, mood == .hold && !hurries ? .drip : mood, pillow)
        stepStreams(mood == .hold && hurries ? time * 4 : time, stops: stops)
        if tail == 0 { strength = eased(clamp(poured / Self.streams - 1)) }

        if mood == .stop { puddle.target = 0 } else if isStreaming { puddle.target = 1 }
        (puddle.stiffness, puddle.damping) = mood == .stop ? (24, 10) : isStreaming ? (14, 7) : (60, 11)
        puddle.step(time)

        for i in drops.indices { drops[i].age += hurries ? time * 4 : time }
        drops.removeAll { $0.isDown }
        guard mood == .pour, isStreaming, strength > 0.5 else { return }
        for (at, out, up, size) in Self.jumps {
            for (x, side, late) in [(40.0, -1.0, 0.0), (440, 0.75, 0.35)] where Self.passes(at + late, before, self.time) {
                drops.append(.init(x: x, out: out * side, up: up, size: size))
            }
        }
    }

    private static func passes(_ moment: Double, _ before: Double, _ now: Double) -> Bool {
        ((now - moment) / sobLength).rounded(.down) > ((before - moment) / sobLength).rounded(.down)
    }

    private mutating func stepTears(_ time: Double, _ falling: Double, _ mood: Mood, _ pillow: Pillow) {
        let isQuick = mood == .pour
        pause -= time
        switch mood {
        case .drip, .pour:
            if isQuick { pause = min(pause, 0.3) }
            if pause <= 0, !tears.contains(where: { $0.place == nil }), pillow.shut > 0.9, head == 0, poured < Self.streams {
                swell(isLeft: count.isMultiple(of: 2), isQuick ? (90, 14) : (14, 5.6))
            }
        case .hold:
            // One hangs on each eye meanwhile.
            pause = 0.3
            for isLeft in [true, false] where head == 0 && !tears.contains(where: { $0.isLeft == isLeft && $0.place == nil }) { swell(isLeft: isLeft, (400, 36)) }
            for i in tears.indices { (tears[i].grown.stiffness, tears[i].grown.damping) = (400, 36) }
        case .stop:
            pause = 0.3
            for i in tears.indices where tears[i].place == nil {
                tears[i].grown.target = 0
                (tears[i].grown.stiffness, tears[i].grown.damping) = (260, 32)
            }
            tears.removeAll { $0.place == nil && $0.grown.x < 0.1 }
        }

        for i in tears.indices {
            if let place = tears[i].place {
                tears[i].speed += 1000 * falling
                tears[i].place = .init(x: place.x, y: place.y + tears[i].speed * falling)
                continue
            }
            tears[i].grown.step(time)
            guard mood == .drip || isQuick, tears[i].grown.x > 0.97, pause <= 0 else { continue }
            tears[i].place = Self.hanging(tears[i], pillow)
            pause = isQuick ? 0.3 : Self.pauses[count % Self.pauses.count]
        }
        for tear in tears { if let place = tear.place, place.y >= Self.floor - 6 { land(at: place.x, mood) } }
        tears.removeAll { ($0.place?.y ?? 0) >= Self.floor - 6 }
    }

    private mutating func swell(isLeft: Bool, _ pull: (Double, Double)) {
        var tear = Tear(isLeft: isLeft, size: Self.sizes[count % Self.sizes.count], grown: Spring(0, pull.0, pull.1))
        tear.grown.target = 1
        tears.append(tear)
        count += 1
    }

    private mutating func land(at x: Double, _ mood: Mood) {
        guard mood != .stop else { return }
        // Only a little lies there until the streams come.
        if puddle.target < 1 { puddle.target = max(puddle.target, min(mood == .drip ? 0.2 : 0.4, max(0.12, puddle.target + 0.03))) }
        guard mood != .hold else { return }
        for (out, up, size) in [(-75.0, 230.0, 7.0), (20, 290, 6), (85, 200, 8)] { drops.append(.init(x: x, out: out, up: up, size: size)) }
    }

    private mutating func stepStreams(_ time: Double, stops: Bool) {
        if head == 0, !stops, poured >= Self.streams { (head, speed) = (0.01, 0.7) }
        if head > 0, head < 1 + Self.round {
            speed += 3 * time
            head += speed * time
        }
        if tail == 0, stops, head > 0 { (tail, speed) = (0.01, max(0.5, speed * (head < 1 ? 1 : 0))) }
        if tail > 0 {
            speed += 6 * time
            tail += speed * time
            if tail >= 1 { (head, tail) = (0, 0) }
        }
    }

    /// How wide the streams are, up to 1. They begin narrow, and end as wide as they are then.
    private(set) var strength = 0.0

    /// For Reduce Motion: single tears, or the streams.
    static func still(_ mood: Mood) -> Tears {
        var tears = Tears()
        if mood == .drip {
            tears.tears = [.init(isLeft: true, size: 18, grown: Spring(1)), .init(isLeft: false, size: 17, grown: Spring(1), place: .init(x: 345, y: 408), speed: 300)]
            tears.puddle = Spring(0.2)
        } else {
            tears.poured = streams * 2
            tears.head = 1 + round
            tears.strength = 1
            tears.puddle = Spring(1)
            if mood == .pour { tears.drops = [.init(x: 40, out: -120, up: 400, size: 13, age: 0.2), .init(x: 440, out: 90, up: 400, size: 13, age: 0.28)] }
        }
        return tears
    }

    // MARK: - Drawing

    private static let ground = CGAffineTransform(translationX: 2, y: 0).scaledBy(x: 318 / Shapes.box, y: 318 / Shapes.box)
        .translatedBy(x: -Shapes.box / 2, y: -Shapes.box / 2)

    /// The middle of a tear that hangs on the lower line of its eye. It sinks a little as it gets heavier.
    private static func hanging(_ tear: Tear, _ pillow: Pillow) -> CGPoint {
        let place = pillow.eyePlacement(isLeft: tear.isLeft).concatenating(pillow.placement).concatenating(ground.inverted())
        let eye = Shapes.underEye(0.45, side: tear.isLeft ? 1 : -1).applying(place), grown = max(0, tear.grown.x)
        return .init(x: eye.x, y: eye.y + 8 + 6 * pow(grown, 3) + 2 * 0.85 * tear.size * grown)
    }

    func draw(in context: GraphicsContext, from pillow: Pillow) {
        guard !isDry else { return }
        var c = context
        c.concatenate(Self.ground)
        let blue = GraphicsContext.Shading.color(Brand.blue), toGround = pillow.placement.concatenating(Self.ground.inverted())
        func gush(_ late: Double) -> Double { strength * (0.8 + 0.12 * Self.sob(at: time - late)) }

        let ends: [Double] = [-1.0, 1].map { side in
            CGPoint(x: pillow.eye(isLeft: side < 0).x + side * 16 * (1 - pillow.away), y: 433).applying(toGround).x
        }
        if puddle.x > 0.02 { c.fill(drawnPuddle(ends, gush(0.3)), with: blue) }
        if head > 0 {
            for (side, end) in zip([-1.0, 1], ends) { c.fill(stream(pillow, side, end, toGround, gush), with: blue) }
        }
        for tear in tears {
            let size = tear.size * max(0, tear.grown.x)
            guard size > 1 else { continue }
            c.fill(Self.drop(size, at: tear.place ?? Self.hanging(tear, pillow), .init(dx: 0, dy: max(1, tear.speed))), with: blue)
        }
        for drop in drops {
            let place = CGPoint(x: drop.x + drop.out * drop.age, y: Self.floor - 8 - drop.up * drop.age + Self.gravity / 2 * drop.age * drop.age)
            c.fill(Self.drop(drop.size + 3, at: place, .init(dx: drop.out, dy: -drop.up + Self.gravity * drop.age)), with: blue)
        }
    }

    private func stream(_ pillow: Pillow, _ side: Double, _ end: Double, _ toGround: CGAffineTransform, _ gush: (Double) -> Double) -> Path {
        // As wide as the lower line of the eye, and right on it.
        let place = pillow.eyePlacement(isLeft: side < 0).concatenating(toGround), wide = 0.35 + 0.65 * gush(0)
        let inside = Shapes.underEye(0.52 - 0.4 * wide, side: -side).applying(place), outside = Shapes.underEye(0.52 + 0.36 * wide, side: -side).applying(place)
        let narrow = 1 - 0.3 * pillow.away
        var left: [CGPoint] = [], right: [CGPoint] = []
        for i in 0...16 {
            let u = mix(tail, min(1, head), Double(i) / 16)
            let sway = sin(u * 8 - time * 5 + side) * 4 * u * (1 - u * 0.4)
            let half = ((50 + sin(u * 10 - time * 8 + side * 2) * 3) * (0.35 + 0.65 * gush(0.32 * u.squareRoot())) + 26 * pow(u, 9)) * narrow
            let k = pow(u, 1.35), a = mix(inside.x, end - side * half, k), b = mix(outside.x, end + side * half, k)
            let thick = Self.rounded(head - u) * (tail > 0 ? Self.rounded(u - tail) : 1), middle = (a + b) / 2 + sway
            left.append(.init(x: middle + (a - b) / 2 * thick, y: mix(inside.y, Self.floor, u)))
            right.append(.init(x: middle + (b - a) / 2 * thick, y: mix(outside.y, Self.floor, u)))
        }
        return Path(around: left + right.reversed())
    }

    private static func rounded(_ distance: Double) -> Double {
        let t = 1 - clamp(distance / round)
        return max(0.02, 1 - t * t).squareRoot()
    }

    private func drawnPuddle(_ ends: [Double], _ gush: Double) -> Path {
        let size = max(0, puddle.x), w = (258 + 8 * gush) * pow(size, 0.35), h = (33 + 3 * gush) * pow(size, 0.6), wave = time * 2
        let hill = head < 1 ? 0 : (2 + 6 * gush) * (1 - tail) * min(1, size)
        return Path(around: (0..<56).map { i in
            let a = Double(i) / 56 * 2 * .pi, r = 1 + 0.018 * sin(3 * a + 1) + 0.014 * sin(5 * a + wave) + 0.012 * sin(4 * a - wave)
            let x = 256 + cos(a) * w * r, up = sin(a) < 0
            var y = Self.floor + (up ? -1 : 1) * pow(abs(sin(a)), 0.95) * h * r
            if up { for (end, side) in zip(ends, [-6.0, 6]) { y -= hill * exp(-pow((x - end - side) / 80, 2)) } }
            return .init(x: x, y: y)
        })
    }

    /// Its tail is behind it, and longer when it's fast.
    private static func drop(_ radius: Double, at place: CGPoint, _ speed: CGVector) -> Path {
        let size = radius / 8, long = 0.85 + clamp(hypot(speed.dx, speed.dy) / 1100, 0, 0.5)
        func point(_ x: Double, _ y: Double) -> CGPoint { .init(x: x * size, y: (y - 5) * size * (y > 5 ? 1 : long)) }
        return Path { path in
            path.move(to: point(0, -11))
            path.addCurve(to: point(8, 5), control1: point(5, -4), control2: point(8, 0))
            path.addCurve(to: point(0, 13), control1: point(8, 9.4), control2: point(4.4, 13))
            path.addCurve(to: point(-8, 5), control1: point(-4.4, 13), control2: point(-8, 9.4))
            path.addCurve(to: point(0, -11), control1: point(-8, 0), control2: point(-5, -4))
            path.closeSubpath()
        }
        .applying(.init(translationX: place.x, y: place.y).rotated(by: atan2(speed.dy, speed.dx) - .pi / 2))
    }
}
