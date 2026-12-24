import SwiftUI
import YawnCore

/// The pillow in Settings. It shows what was just changed, watches the pointer, and is asleep while agents don't keep the Mac awake.
/// It drops a tear now and then at the question before Yawn is removed, and cries while that happens.
struct SettingsScene: View {
    let stage: SettingsStage
    let mood: SettingsStage.Mood
    let settings: YawnSettings

    @Environment(\.moving) private var moving
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme

    @State private var pointer = Pointer()

    private struct Moment: Hashable { var mood: SettingsStage.Mood, prop: SettingsStage.Prop? }

    var body: some View {
        Group {
            if still {
                Canvas { [mood, prop = stage.prop, dark = scheme == .dark] context, size in
                    let stage = SettingsStage()
                    stage.still = true
                    stage.dark = dark
                    stage.mood = mood
                    if let prop { stage.show(prop) }
                    stage.draw(in: context, size)
                }
                .padding(.leading, -SettingsStage.spill)
                .id(Moment(mood: mood, prop: stage.prop))
                .transition(.opacity)
            } else {
                TimelineView(.animation(minimumInterval: mood != .awake && mood != .off ? 1 / 60 : stage.isLively ? nil : 1 / 30, paused: !moving)) { time in
                    let _ = stage.advance(to: time.date, mouse: pointer.place)
                    // Without the time in here, SwiftUI sees nothing new and doesn't draw again.
                    Canvas { [now = time.date] context, size in _ = now; stage.draw(in: context, size) }.padding(.leading, -SettingsStage.spill)
                }
                .overlay { GeometryReader { space in Color.clear.onChange(of: space.size, initial: true) { stage.room = space.size } } }
                .tracked(by: pointer)
            }
        }
        .animation(still ? .easeOut(duration: 0.2) : nil, value: Moment(mood: mood, prop: stage.prop))
        .accessibilityHidden(true)
        .onAppear {
            stage.still = still
            stage.dark = scheme == .dark
            stage.mood = .off
            stage.settle()
            stage.mood = mood       // it wakes up as the window opens
        }
        .onChange(of: still) { stage.still = still; stage.settle() }
        .onChange(of: scheme) { stage.dark = scheme == .dark }
        .onChange(of: mood) { stage.mood = mood }
        .onChange(of: settings) { old, new in stage.changed(from: old, to: new) }
        .task(id: stage.shows) {
            guard stage.prop != nil else { return }
            try? await Task.sleep(for: .seconds(2.6))
            if !Task.isCancelled { stage.show(nil) }
        }
    }
}

@MainActor @Observable final class SettingsStage {
    /// `asking` is while macOS asks for the password, and goes on like `crying` as soon as that is over.
    enum Mood { case awake, off, sad, crying, asking }
    /// What comes up to show a value.
    enum Prop: Hashable {
        /// From 0 to 1.
        case battery(Double), clock(Double)
        case heat(drops: Int)
        case phone
    }

    private enum Part: Int, CaseIterable {
        case y, tilt, left, right, squash, lookX, lookY, shut, away, cry, sobs, star, starTurn
        case battery, level, clock, pie, drop1, drop2, drop3, phone
    }

    static let size = CGSize(width: 344, height: 400)
    /// Tears jump this far out on the left, where the question leaves room.
    static let spill = 36.0

    private(set) var isLively = true
    private(set) var prop: Prop?
    /// Counts every time something is shown, so it stays until a while after the last change.
    private(set) var shows = 0
    @ObservationIgnored var still = false
    @ObservationIgnored var dark = false
    @ObservationIgnored var mood = Mood.awake { didSet { if mood != oldValue { moodChanged(from: oldValue) } } }
    /// How big the drawing is, and where the mouse is from its top left corner. It can be outside.
    @ObservationIgnored var room = CGSize.zero
    @ObservationIgnored var pointer: CGPoint? { didSet { if pointer != oldValue { aim() } } }

    @ObservationIgnored private var clock = Later()
    @ObservationIgnored private var last: Date?
    @ObservationIgnored private var tears = Tears()
    /// macOS may ask any moment now, or asks.
    @ObservationIgnored private(set) var isWaiting = false
    @ObservationIgnored private var springs = Part.allCases.map { part in
        switch part {
        case .left, .right: Spring(0, 320, 24)
        case .squash: Spring(0, 260, 13)
        case .lookX, .lookY: Spring(0, 120, 18)
        case .drop1, .drop2, .drop3, .pie, .level: Spring(0, 190, 15)
        case .star: Spring(1, 190, 15)
        case .starTurn: Spring(0, 90, 12)
        default: Spring(0)
        }
    }

    private subscript(_ part: Part) -> Double { springs[part.rawValue].x }
    private func go(_ part: Part, _ target: Double, speed: Double = 0) {
        guard springs[part.rawValue].target != target || speed != 0 else { return }
        springs[part.rawValue].target = target
        springs[part.rawValue].speed += speed
        if still { springs[part.rawValue].settle() }
        if !isLively { isLively = true }
    }
    init() { pose(); settle() }

    func settle() { for i in springs.indices { springs[i].settle() } }

    /// How far it has turned away, from 0 to 1.
    var looksAway: Double { min(self[.shut], self[.away]) }
    var isInTheAir: Bool { tears.isInTheAir }
    var isDry: Bool { tears.isDry }
    var isStreaming: Bool { tears.isStreaming }

    // MARK: - What happens

    func changed(from old: YawnSettings, to new: YawnSettings) {
        guard mood == .awake || mood == .off else { return }
        if new.batteryFloor != old.batteryFloor { show(.battery(Double(new.batteryFloor) / 100)) }
        if new.heatLimit != old.heatLimit { show(.heat(drops: new.heatLimit == .critical ? 3 : new.heatLimit == .serious ? 2 : 1)) }
        if new.graceMinutes != old.graceMinutes { show(.clock(new.graceMinutes / 60)) }
        if new.wakesFromPhone != old.wakesFromPhone { if new.wakesFromPhone { show(.phone) } else { show(nil); nudge() } }
        if new.popsUp != old.popsUp { if new.popsUp { wink() } else { nudge() } }
    }

    func show(_ new: Prop?) {
        if new == nil, prop == nil { return }
        prop = new
        shows += 1
        pose()
        if new != nil { go(.squash, 0, speed: 2.4) }
        go(.starTurn, springs[Part.starTurn.rawValue].target + (new == nil ? 0 : 72))
    }

    /// One eye shut, like the icon when an agent needs you.
    private func wink() {
        guard mood == .awake, !still else { return nudge() }
        go(.left, 0)
        go(.tilt, -8)
        go(.star, 1.25)
        clock.after(1.1) { [weak self] in self?.pose() }
    }

    func nudge() { go(.squash, 0, speed: 2.8) }

    private func hop() {
        go(.y, springs[Part.y.rawValue].target, speed: -620)
        go(.squash, 0, speed: -3)
        clock.after(0.4) { [weak self] in self?.go(.squash, 0, speed: 4) }
    }

    private static let quick = [Part.shut, .away, .tilt, .cry, .sobs]

    private func moodChanged(from old: Mood) {
        clock.cancel()
        prop = nil
        isWaiting = mood == .asking
        if still { tears = isCrying ? .still(mood == .sad ? .drip : isWaiting ? .hold : .pour) : Tears() }
        for part in Self.quick {
            // This has to be over before macOS asks for the password and freezes the window.
            (springs[part.rawValue].stiffness, springs[part.rawValue].damping) = mood == .asking ? (700, 50) : (150, 17)
        }
        pose()
        guard !still else { return }
        if isWaiting { clock.after(5) { [weak self] in self?.lookBack() } }     // it never asked
        if [.sad, .crying, .asking].contains(old), !isCrying { relax() } else if old == .off, !isCrying { hop() } else if !isCrying { nudge() }
    }

    private var isCrying: Bool { mood != .awake && mood != .off }

    /// The password is in, and it goes on crying.
    private func lookBack() {
        guard isWaiting else { return }
        isWaiting = false
        clock.cancel()
        for part in Self.quick { (springs[part.rawValue].stiffness, springs[part.rawValue].damping) = (150, 17) }
        pose()
    }

    /// Not removed after all. A deep breath with its eyes shut, and then it's as before.
    private func relax() {
        go(.left, 0); go(.right, 0)
        go(.squash, -0.1)
        clock.after(0.38) { [weak self] in self?.go(.squash, 0.2) }
        clock.after(0.85) { [weak self] in
            guard let self else { return }
            go(.squash, 0)
            pose()
            if mood == .awake { hop() }
        }
    }

    /// Where everything belongs right now.
    private func pose() {
        let open = mood == .awake ? 1.0 : 0
        go(.left, open); go(.right, open)
        go(.tilt, mood == .awake ? -3 : isCrying && !isWaiting ? 0 : 4)
        go(.star, mood == .off ? 0.86 : 1)
        go(.shut, isCrying ? 1 : 0); go(.away, isWaiting ? 1 : 0)
        go(.cry, isCrying ? 1 : 0); go(.sobs, !isCrying ? 0 : mood == .sad || isWaiting ? 0.5 : 1)
        var battery = 0.0, face = 0.0, drops = 0, phone = 0.0
        switch prop {
        case .battery(let level): battery = 1; go(.level, level)
        case .clock(let part): face = 1; go(.pie, part)
        case .heat(let count): drops = count
        case .phone: phone = 1
        case nil: break
        }
        go(.battery, battery); go(.y, -30 * battery - 22 * max(face, phone)); go(.clock, face); go(.phone, phone)
        for (i, part) in [Part.drop1, .drop2, .drop3].enumerated() { go(part, i < drops ? 1 : 0) }
        aim()
    }

    /// At what it shows, or else at the pointer.
    private func aim() {
        let to: CGPoint = switch prop {
        case .battery: .init(x: 0, y: 1)
        case .clock: .init(x: -0.9, y: 0.9)
        case .heat: .init(x: -0.8, y: -0.8)
        case .phone: .init(x: 1, y: 0.8)
        case nil:
            if let pointer, !isCrying {
                .init(x: clamp((pointer.x - room.width / 2) / 180, -1, 1), y: clamp((pointer.y - room.height / 2) / 180, -1, 1))
            } else { .zero }
        }
        go(.lookX, to.x); go(.lookY, to.y)
    }

    // MARK: - Time

    func advance(to date: Date, mouse: CGPoint? = nil) {
        pointer = mouse
        if let last {
            // While macOS asked, this window stood still.
            if isWaiting, date.timeIntervalSince(last) > 0.7 { lookBack() }
            advance(by: min(0.05, max(0, date.timeIntervalSince(last))))
        }
        last = date
    }

    func advance(by time: Double) {
        guard !still else { return }
        inSteps(time) { step in
            let due = clock.pass(step)
            for i in springs.indices { springs[i].step(step) }
            due.forEach { $0() }
            if isCrying || !tears.isDry { tears.step(step, isWaiting ? .hold : mood == .sad ? .drip : isCrying ? .pour : .stop, from: pillow) }
        }
        let calm = clock.isEmpty && !isCrying && tears.isDry && springs.allSatisfy { $0.isDone(within: max(0.004, abs($0.target) * 0.001)) }
        if calm == isLively { Task { if self.isLively == calm { self.isLively = !calm } } }     // not while SwiftUI is drawing
    }

    // MARK: - Drawing

    func draw(in context: GraphicsContext, _ size: CGSize) {
        let width = size.width - Self.spill
        let c = context.at(Self.spill + width / 2, size.height / 2, scale: min(width / Self.size.width, 1.2)), pillow = pillow, breath = breath
        drawBattery(in: c.at(-4, 122 + 300 * (1 - self[.battery])))
        pillow.draw(in: c) { tears.draw(in: c, from: pillow) }

        for (part, x, y, scale) in [(Part.drop1, -112.0, -112.0, 2.0), (.drop2, -66, -146, 1.6), (.drop3, -146, -62, 1.4)] where self[part] > 0.02 {
            Drop.draw(in: c.at(x, y + breath * 2, turn: -14, scale: scale * self[part]))
        }
        drawClock(in: c.at(-100, 128, scale: max(0, self[.clock])))
        if self[.phone] > 0.02 { Phone.draw(in: c.at(112 - Phone.place.x, 126 - 366), y: 366 + 300 * (1 - self[.phone]), star: 34, turn: breath * 10) }
    }

    private var time: Double { still ? 0 : clock.now }
    private var breath: Double { sin(time * (mood == .awake ? 1.7 : 1.1)) }

    /// As it is right now.
    var pillow: Pillow {
        let sobs = self[.sobs], breath = breath * (1 - sobs), blinking = (time + 1).truncatingRemainder(dividingBy: 4.3)
        let blink = mood == .awake && !still && blinking < 0.2 ? abs(blinking - 0.1) / 0.1 : 1
        var pillow = Pillow(x: 2 - 14 * self[.phone], y: self[.y] - breath * 1.5, size: 318)
        pillow.tilt = self[.tilt] + 0.7 * sin(Double.pi * tears.time / 3.4) * sobs
        pillow.left = self[.left] * blink
        pillow.right = self[.right] * blink
        pillow.squash = self[.squash] * 0.5 - breath * 0.012 + (mood == .off ? 0.05 : 0) - 0.022 * Tears.sob(at: tears.time) * sobs
        pillow.star = dark ? Brand.yellow : Brand.pink
        pillow.starScale = self[.star]
        pillow.starTurn = self[.starTurn] + breath * 4 + 3 * Tears.sob(at: tears.time - 0.5) * sobs
        pillow.look = .init(x: self[.lookX], y: self[.lookY])
        pillow.shut = self[.shut]
        pillow.away = self[.away]
        pillow.cry = self[.cry]
        return pillow
    }

    private func drawBattery(in c: GraphicsContext) {
        guard self[.battery] > 0.02 else { return }
        c.fill(Path(roundedRect: .init(x: 134, y: -17, width: 16, height: 34), cornerRadius: 6), with: .color(dark ? .white : .black))
        c.box(.init(x: -122, y: -36, width: 240, height: 72), radius: 22, fill: .white)
        let width = 224 * clamp(self[.level])
        guard width > 1 else { return }
        var inside = c
        inside.clip(to: Path(roundedRect: .init(x: -114, y: -28, width: 224, height: 56), cornerRadius: 15))
        inside.fill(Path(.init(x: -114, y: -28, width: width, height: 56)), with: .color(Brand.pink))
        inside.fill(Path(.init(x: -114 + width, y: -28, width: 8, height: 56)), with: .color(.black))
    }

    private func drawClock(in c: GraphicsContext) {
        guard self[.clock] > 0.02 else { return }
        c.fill(.circle(0, 0, 62), with: .color(.black))
        c.fill(.circle(0, 0, 48), with: .color(.white))
        let end = Angle.degrees(360 * clamp(self[.pie]) - 90), tip = CGPoint(x: 40 * cos(end.radians), y: 40 * sin(end.radians))
        var pie = Path()
        pie.move(to: .zero)
        pie.addArc(center: .zero, radius: 48, startAngle: .degrees(-90), endAngle: end, clockwise: false)
        c.fill(pie, with: .color(Brand.pink))
        for hand in [CGPoint(x: 0, y: -34), CGPoint(x: tip.x * 0.8, y: tip.y * 0.8)] {
            c.line(Path { $0.move(to: .zero); $0.addLine(to: hand) }, 9)
        }
    }
}
