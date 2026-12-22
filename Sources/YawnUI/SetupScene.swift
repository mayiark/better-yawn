import SwiftUI

/// What the setup window shows. `SetupView` puts the words on top.
enum SetupPicture: Hashable {
    case welcome, password
    /// macOS is asking for the password. Yawn looks away, and stays completely still.
    case asking
    case allowed, wrongPassword, notAllowed
    /// The agents this Mac has. Codex is only plugged in once it's approved.
    case agents(claude: Bool, codex: Bool, approved: Bool)
    case noAgents
    case phone, phoneDone
    /// The iPhone button belongs to another Mac.
    case phoneTaken
    /// The last screen, which brings its own words.
    case ready
}

/// Fills the setup window with everything that isn't words: background, characters and progress stars.
/// Any picture can follow any other at any moment.
struct SetupScene: View {
    let picture: SetupPicture
    /// The current progress star, from 0. Without one there are none.
    var step: Int?
    /// Finished steps. A new one is celebrated, and throws its star down to the others.
    var done: Set<Int> = []
    var steps = 3
    /// What the code on the laptop's screen opens.
    var link: URL?
    /// The pointer is on the welcome button, so one eye opens.
    var peek = false
    /// For pictures: everything is in its place and nothing moves.
    var settled = false
    var onDone: () -> Void = {}

    @Environment(\.moving) private var moving
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var stage = Stage()
    @State private var pointer = Pointer()
    @State private var face = 0

    private struct Moment: Hashable { var picture: SetupPicture, step: Int?, done: Set<Int>, link: URL? }
    private var moment: Moment { .init(picture: picture, step: step, done: done, link: link) }
    private var still: Bool { reduceMotion || settled }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Sky(scheme).back
            if still {
                // A stage of its own for each picture, so the old and the new one can fade into each other.
                let stage = fill(Stage(), at: picture, atOnce: true)
                Canvas { context, _ in stage.draw(in: context) }.id(moment).transition(.opacity)
            } else {
                // Every frame while something is on its way, fewer when it only breathes, none when hidden or frozen.
                TimelineView(.animation(minimumInterval: stage.isLively ? nil : 1 / 30, paused: !moving || stage.isFrozen)) { time in
                    let _ = stage.advance(to: time.date, mouse: pointer.place)
                    // Without the time in here, SwiftUI sees nothing new and doesn't draw again.
                    Canvas { [now = time.date] context, _ in _ = now; stage.draw(in: context) }
                }
                .tracked(by: pointer)
            }
            if picture == .phone, link != nil {
                Color.clear.frame(width: 190, height: 190).offset(x: 417, y: 198).allowsHitTesting(false)
                    .accessibilityElement().accessibilityLabel("QR code for Wake Mac").accessibilityAddTraits(.isImage)
            }
            if picture == .ready { LastScreen(face: face, still: still, onDone: onDone) }
        }
        .frame(width: Stage.size.width, height: Stage.size.height)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : nil, value: moment)
        .onAppear {
            stage.turned = { face = $0 }
            fill(stage, at: picture, atOnce: true)
        }
        .onChange(of: scheme) { stage.dark = scheme == .dark }
        .onChange(of: peek) { stage.peek(peek) }
        .onChange(of: moment) { old, new in
            // The iPhone's star has to reach the Mac before it wakes up.
            if new.picture == .phoneDone, old.picture == .phone { stage.send() } else { move() }
        }
        .task(id: picture) {
            switch picture {
            case .phoneDone:
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { move() }
            case .asking:
                try? await Task.sleep(for: Motion.lookAway - .milliseconds(20))
                if !Task.isCancelled { stage.freeze() }
            default: break
            }
        }
    }

    private func move() {
        let new = done.subtracting(stage.progress.done).max()
        fill(stage, at: picture)
        if let new { stage.cheer(step: new) }
    }

    @discardableResult private func fill(_ stage: Stage, at picture: SetupPicture, atOnce: Bool = false) -> Stage {
        stage.dark = scheme == .dark
        stage.still = still
        if stage.link != link { stage.link = link }
        stage.progress = (done, steps, step)
        stage.show(picture, atOnce: atOnce)
        return stage
    }
}

/// Teaches what the icon in the menu bar means: a big menu bar, and the three faces its icon can have.
private struct LastScreen: View {
    /// Which column is being shown. The icon in the big menu bar changes along.
    let face: Int
    let still: Bool
    let onDone: () -> Void

    @Environment(\.textScale) private var textScale
    @State private var shown = false

    private static let icons: [MenuBarArt.Face] = [.work, .sleep, .needs]
    private static let words = [
        ("Eyes open", "An agent is working, so your Mac stays awake"),
        ("Eyes closed", "Your agents are done, so your Mac goes to sleep"),
        ("One eye open", "An agent or Yawn needs you"),
    ]

    var body: some View {
        let scale = min(textScale, 1.1), here = shown || still
        ZStack(alignment: .topLeading) {
            strip(scale)
                .offset(y: here ? 0 : -104)
                .animation(still ? nil : .spring(response: 0.45, dampingFraction: 0.8).delay(0.05), value: shown)
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<3) { i in
                    column(i, scale).modifier(Rise(shown: here, delay: 0.42 + Double(i) * 0.1, still: still))
                }
            }
            .padding(.top, 342)
            Button("Done", action: onDone)
                .buttonStyle(FatButton(height: 42, side: 30, fill: Brand.pink, text: .black))
                .environment(\.textScale, 1)     // already big, and larger it would touch the words above it
                .keyboardShortcut(.defaultAction)
                .modifier(Rise(shown: here, delay: 0.75, still: still))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 12)
        }
        .onAppear { shown = true }
    }

    private func strip(_ scale: Double) -> some View {
        HStack(spacing: 18) {
            Text("Yawn is in your menu bar").font(.fat(29 * scale)).tracking(NSFont.fatTracking(29 * scale)).lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Group {
                Image(nsImage: MenuBarArt.image(Self.icons[face], height: 32)).renderingMode(.template)
                Canvas { context, _ in
                    var c = context
                    c.scaleBy(x: 1.6, y: 1.6)
                    c.stroke(Path(roundedRect: .init(x: 0.7, y: 0.7, width: 20.6, height: 10.6), cornerRadius: 3.5), with: .color(.black), lineWidth: 1.4)
                    c.fill(Path(roundedRect: .init(x: 2.4, y: 2.4, width: 13, height: 7.2), cornerRadius: 2), with: .color(.black))
                    c.fill(Path(roundedRect: .init(x: 23, y: 4, width: 1.8, height: 4), cornerRadius: 0.9), with: .color(.black))
                }
                .frame(width: 40, height: 20)
                Text(verbatim: "9:41").font(.fat(22, 800)).tracking(NSFont.fatTracking(22))
            }
            .accessibilityHidden(true)
        }
        .padding(EdgeInsets(top: 18, leading: 44, bottom: 0, trailing: 34))
        .frame(height: 80)
        .background(.white)
        .padding(.bottom, 12)
        .background(.black)
        .foregroundStyle(.black)
    }

    private func column(_ i: Int, _ scale: Double) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(nsImage: MenuBarArt.image(Self.icons[i], height: 27))
                    .renderingMode(.template)
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 34)
                    .background(.white, in: .rect(cornerRadius: 6))
                    .padding(4)
                    .background(.black, in: .rect(cornerRadius: 10))
                Text(Self.words[i].0).font(.fat(20 * scale)).tracking(NSFont.fatTracking(20 * scale)).lineLimit(1).minimumScaleFactor(0.8)
            }
            Lines(Self.words[i].1, 15.5, 650, line: 20.15, width: 213, alignment: .center, most: 1.1)
        }
        .padding(.horizontal, 20)
        .frame(width: 760 / 3)
        .foregroundStyle(i == 1 ? .white : .black)
        .accessibilityElement(children: .combine)
    }

    /// Comes up from a little below its place.
    private struct Rise: ViewModifier {
        let shown: Bool, delay: Double, still: Bool
        func body(content: Content) -> some View {
            content
                .offset(y: shown ? 0 : 24)
                .opacity(shown ? 1 : 0)
                .animation(still ? nil : .spring(response: 0.42, dampingFraction: 0.75).delay(delay), value: shown)
        }
    }
}

// MARK: - The stage

/// The picture of the setup window. Everything is always here, and slides in when it's needed. Any scene can follow any
/// other at any moment, because every place is a spring.
@MainActor @Observable final class Stage {
    private enum Part: Int, CaseIterable {
        case x, y, size, tilt, left, right, squash, lookX, lookY, followX, followY, shut, away
        case laptop, lid, code
        case boxX, boxY, boxWidth, check
        case claudeX, claudeY, claudeCord, codexX, codexY, codexCord
        case phoneY, split
    }

    static let size = CGSize(width: 760, height: 500)
    /// The first pillow of the last screen. From there it flies to the menu bar.
    static let lastPlace = CGPoint(x: 131, y: 222), lastSize = 214.0

    /// Nothing on it moves, so nothing has to be drawn. Only looking away for the password does that.
    private(set) var isFrozen = false
    /// Something is on its way, so it needs every frame. Breathing alone is fine with fewer.
    private(set) var isLively = true

    @ObservationIgnored private(set) var scene = SetupPicture.welcome
    /// For Reduce Motion.
    @ObservationIgnored var still = false
    @ObservationIgnored var dark = false
    /// What the code on the laptop opens.
    @ObservationIgnored var link: URL? {
        didSet {
            code = link.flatMap(QRCode.init)
            change(.code) { $0.x = still ? 1 : 0; $0.speed = 0 }     // it grows in, also when it comes late
            isLively = true
        }
    }
    @ObservationIgnored private var code: QRCode?
    /// Where the mouse is, from the window's top left corner. It can be outside.
    @ObservationIgnored var pointer: CGPoint?
    /// Which steps are finished, and the current one. No stars without a current one.
    @ObservationIgnored var progress: (done: Set<Int>, steps: Int, current: Int?) = ([], 3, nil)
    /// Which column of the last screen is being shown. The pillow in it hops.
    @ObservationIgnored private(set) var turn = 0
    @ObservationIgnored var turned: (Int) -> Void = { _ in }

    @ObservationIgnored private var springs: [Spring]
    @ObservationIgnored private let usual: [Spring]
    @ObservationIgnored private var clock = Later()
    @ObservationIgnored private var last: Date?
    /// When things last happened.
    @ObservationIgnored private var burst = -9.0
    @ObservationIgnored private var sent = -9.0
    @ObservationIgnored private var landed = -9.0
    @ObservationIgnored private var readyAt = 0.0
    @ObservationIgnored private var flying: (since: Double, step: Int, x: Double, y: Double, size: Double)?
    private var now: Double { clock.now }

    init() {
        usual = Part.allCases.map { part in
            switch part {
            case .left, .right, .shut: Spring(0, 320, 24)
            case .squash: Spring(0, 260, 13)
            case .lookX, .lookY, .followX, .followY: Spring(0, 120, 18)
            case .lid: Spring(0, 110, 19)
            case .code: Spring(0, 220, 18)
            case .check: Spring(0, 190, 15)
            case .claudeCord, .codexCord: Spring(0, 170, 18)
            case .split: Spring(0, 95, 17)
            default: Spring(0)
            }
        }
        springs = usual
        show(.welcome, atOnce: true)
    }

    private subscript(_ part: Part) -> Double { springs[part.rawValue].x }
    private func target(_ part: Part) -> Double { springs[part.rawValue].target }
    private func change(_ parts: Part..., with change: (inout Spring) -> Void) { parts.forEach { change(&springs[$0.rawValue]) } }

    // MARK: - Scenes

    private static let rest: [Part: Double] = [
        .laptop: 780, .lid: 0.25, .code: 1, .boxX: 554, .boxY: 760, .boxWidth: 288, .claudeX: 452, .claudeY: 700,
        .codexX: 654, .codexY: 700, .phoneY: 720,
    ]

    private static func places(_ scene: SetupPicture) -> [Part: Double] {
        switch scene {
        case .welcome: [.x: 548, .y: 246, .size: 448]
        case .password: [.x: 554, .y: 228, .size: 288, .tilt: -2, .right: 1, .boxY: 394, .lookX: -0.4, .lookY: 1]
        // Clear of the middle of the screen, where macOS puts its window.
        case .asking: [.x: 632, .y: 249.5, .size: 226, .tilt: 4, .boxY: 394, .boxX: 632, .boxWidth: 176, .shut: 1, .away: 1]
        case .allowed: [.x: 554, .y: 228, .size: 288, .tilt: -3, .left: 1, .right: 1, .boxY: 394, .check: 1]
        case .wrongPassword: [.x: 554, .y: 228, .size: 288, .tilt: 3, .right: 1, .boxY: 394, .lookX: -0.4, .lookY: 1]
        case .notAllowed: [.x: 554, .y: 228, .size: 288, .tilt: -2, .boxY: 394]
        case .agents(let claude, let codex, let approved): agents(claude ? true : nil, codex ? approved : nil)
        case .noAgents: agents(nil, nil)
        case .phone: [.x: 512, .y: 113, .size: 236, .tilt: 2, .laptop: 436, .lid: 1, .phoneY: 366]
        case .phoneDone: [.x: 512, .y: 105, .size: 236, .tilt: -3, .left: 1, .right: 1, .laptop: 436, .lid: 1, .phoneY: 366,
                            .lookX: 0.8, .lookY: 0.8]
        case .phoneTaken: [.x: 506, .y: 268, .size: 300, .tilt: 2, .right: 1, .phoneY: 366, .lookX: 1, .lookY: 0.4]
        case .ready: [.x: lastPlace.x, .y: lastPlace.y, .size: lastSize, .left: 1, .right: 1, .split: 1]
        }
    }

    private static func agents(_ claude: Bool?, _ codex: Bool?) -> [Part: Double] {
        let cords: [Part: Double] = [.x: 552, .y: 142, .size: 268, .right: 1, .claudeCord: claude == true ? 1 : 0, .codexCord: codex == true ? 1 : 0]
        let more: [Part: Double] = switch (claude, codex) {
        case (nil, nil): [.y: 158, .tilt: 2, .claudeY: 380, .codexY: 392, .lookX: -0.3, .lookY: 1]
        case (let on?, nil): [.tilt: 2, .left: on ? 1 : 0, .claudeX: 552, .claudeY: 392, .lookY: 0.6]
        case (nil, true?): [.tilt: -2, .left: 1, .codexX: 552, .codexY: 392, .lookY: 0.6]
        case (nil, false?): [.y: 128, .size: 260, .tilt: 2, .codexX: 546, .codexY: 394, .lookX: 0.9, .lookY: 0.9]
        case (true?, true?): [.tilt: -2, .left: 1, .claudeY: 386, .codexY: 396]
        case (_?, let on?): [.tilt: 2, .claudeY: 386, .codexY: 396, .lookX: on ? -1 : 1, .lookY: 0.6]
        }
        return cords.merging(more) { $1 }
    }

    private static func isAgents(_ scene: SetupPicture) -> Bool { if case .agents = scene { true } else { scene == .noAgents } }

    func show(_ new: SetupPicture, atOnce: Bool = false) {
        let old = scene
        guard new != old || atOnce else { return }
        scene = new
        isFrozen = false
        isLively = true
        clock.cancel()
        let places = Self.rest.merging(Self.places(new)) { $1 }
        for part in Part.allCases {
            change(part) {
                $0.target = places[part] ?? 0
                $0.stiffness = usual[part.rawValue].stiffness
                $0.damping = usual[part.rawValue].damping
            }
        }
        if new == .ready { readyAt = now; turn = 0 }
        if atOnce || still { return settle() }
        if new == .asking {
            // This has to be over before macOS asks, so it's quick and never swings past its place.
            change(.x, .y, .size, .tilt, .boxX, .boxWidth, .away, .squash) { ($0.stiffness, $0.damping) = (500, 44) }
            return change(.shut) { ($0.stiffness, $0.damping) = (900, 56) }
        }

        // These come up from below their own place instead of sliding across.
        let agentsArrive = Self.isAgents(new) && !Self.isAgents(old)
        if new == .phone { change(.code) { $0.x = 0; $0.speed = 0 } }     // it grows once the laptop is there, and leaves with it
        if agentsArrive { change(.claudeX, .codexX) { $0.settle() } }

        if old == .welcome { change(.left, .right) { $0.speed += 8 } }
        if new == .ready {
            change(.squash) { $0.speed = 2.6 }
            clock.after(0.3) { [weak self] in self?.change(.squash) { $0.speed += 4 } }
        } else if abs(places[.x]! - self[.x]) + abs(places[.size]! - self[.size]) > 60, old != .asking {
            // It hops there.
            change(.y) { $0.speed = -760 }
            change(.squash) { $0.speed = -3.2 }
            clock.after(0.42) { [weak self] in self?.change(.squash) { $0.speed += 4.5 } }
        } else {
            change(.squash) { $0.speed = 2.6 }
        }
    }

    /// Puts everything in its final place.
    func settle() {
        for i in springs.indices { springs[i].settle() }
    }

    /// How far the eyes have turned towards the mouse.
    var follow: CGPoint { .init(x: self[.followX], y: self[.followY]) }

    /// How far the pillow and the password box still have to go, in points.
    var wayLeft: Double {
        [Part.x, .y, .size, .boxX, .boxY, .boxWidth].map { abs(self[$0] - target($0)) }.max() ?? 0
    }

    /// Settles and stops completely, breathing too. macOS freezes Yawn's windows while it asks for the password.
    func freeze() {
        settle()
        isFrozen = true
    }

    /// Opens one eye while the pointer is over the welcome button.
    func peek(_ on: Bool) {
        guard scene == .welcome else { return }
        change(.right) { $0.target = on ? 1 : 0; if still { $0.settle() } }
        isLively = true
    }

    /// Lines burst out from behind the pillow, and its star flies down to the progress stars.
    func cheer(step: Int?) {
        guard !still else { return }
        burst = now
        isLively = true
        guard let step else { return }
        let scale = self[.size] / Shapes.box
        flying = (now, step, self[.x] + 140 * scale, self[.y] - 100 * scale, 140 * scale)
    }

    /// The iPhone's star flies to the Mac.
    func send() {
        guard !still else { return }
        sent = now
        isLively = true
    }

    // MARK: - Time

    func advance(to date: Date, mouse: CGPoint? = nil) {
        pointer = mouse
        if let last { advance(by: min(0.05, max(0, date.timeIntervalSince(last)))) }
        last = date
    }

    func advance(by time: Double) {
        guard !isFrozen, !still else { return }
        let x = pointer.map { clamp(($0.x - self[.x]) / 500, -1) * 0.7 } ?? 0, y = pointer.map { clamp(($0.y - self[.y]) / 400, -1) * 0.7 } ?? 0
        change(.followX) { $0.target = x }
        change(.followY) { $0.target = y }
        inSteps(time) { step in
            let due = clock.pass(step)
            for i in springs.indices { springs[i].step(step) }
            due.forEach { $0() }
        }
        if let flying, now - flying.since >= 0.6 { landed = now; self.flying = nil }
        if scene == .ready {
            let new = Int(max(0, now - readyAt - 1) / 2.4) % 3
            if new != turn { turn = new; Task { turned(new) } }
        }
        let calm = flying == nil && min(now - burst, now - sent, now - landed) > 0.8 && clock.isEmpty
            && springs.allSatisfy { $0.isDone(within: max(0.004, abs($0.target) * 0.001)) }
        if calm == isLively { Task { if self.isLively == calm { self.isLively = !calm } } }     // not while SwiftUI is drawing
    }

    // MARK: - Drawing

    func draw(in c: GraphicsContext) {
        let spark = dark ? Brand.yellow : Brand.pink, ink = dark ? Color.white : .black
        let t = still ? 0 : now, awake = target(.left) > 0.5 && target(.right) > 0.5
        let breath = isFrozen ? 0 : sin(t * (awake ? 1.7 : 1.25))
        let blinking = (t + 1).truncatingRemainder(dividingBy: 4.3)
        let blink = awake && !still && blinking < 0.2 ? abs(blinking - 0.1) / 0.1 : 1
        let isReady = scene == .ready, column = 760 / 3.0, split = self[.split]

        // The last screen's columns come in from the right.
        if dark { c.fill(Path(CGRect(x: 0, y: 0, width: max(0, column * split), height: 500)), with: .color(Brand.yellow)) }
        c.fill(Path(CGRect(x: mix(762, column, split), y: 0, width: 420, height: 500)), with: .color(.black))
        c.fill(Path(CGRect(x: mix(762, 2 * column, split), y: 0, width: 420, height: 500)), with: .color(Brand.pink))

        let x = self[.x], y = self[.y], size = self[.size]
        let since = (now - burst) / 0.75, bursts = !still && since > 0 && since < 1
        if bursts { drawBurst(in: c, since, x, y, size, spark, ink) }
        drawPasswordBox(in: c, t)
        if !isReady { drawCords(in: c, x, y, t, ink) }

        let hopping = isReady && !still ? (now - readyAt - 1).truncatingRemainder(dividingBy: 2.4) / 0.5 : 9
        func hop(_ i: Int) -> Double { i == turn && hopping < 1 && now - readyAt > 3.3 ? 10 * sin(hopping * .pi) : 0 }
        // It gets longer on the way up, and flat for a moment when it lands.
        func press(_ i: Int) -> Double { hop(i) * -0.006 + (i == turn && hopping >= 1 && hopping < 1.6 && now - readyAt > 3.3 ? 0.07 * sin((hopping - 1) / 0.6 * .pi) : 0) }
        if isReady {
            for i in 1...2 {
                let away = column * Double(i) * split, breath = sin(t * 1.2 + Double(i))
                Pillow(x: x + away, y: Self.lastPlace.y - hop(i), size: Self.lastSize, right: i == 2 ? 1 : 0, squash: press(i) - breath * 0.018 + self[.squash],
                       star: Brand.yellow, starTurn: breath * 4).draw(in: c)
            }
        }
        Pillow(x: x, y: y - hop(0), size: size, tilt: self[.tilt], left: self[.left] * blink, right: self[.right] * blink,
               squash: self[.squash] - breath * 0.012 + press(0), star: isReady ? Brand.pink : spark,
               starScale: bursts ? 1 + 0.22 * sin(since * .pi) : 1, starTurn: breath * 4 + (bursts ? since * 72 : 0),
               look: .init(x: self[.lookX] + self[.followX], y: self[.lookY] + self[.followY]), shut: self[.shut], away: self[.away]).draw(in: c)
        // Yawn looks over it.
        if self[.laptop] < 770 { Laptop(x: 512, y: self[.laptop], open: self[.lid]).draw(in: c, code: code, codeScale: self[.code]) }

        if isReady {
            for i in 0..<3 {
                AgentCard(name: nil, color: i == 0 ? Brand.pink : .white, x: mix(131, 131 + column * Double(i), split) - 73, y: 144 - hop(i),
                          scale: 0.44 * clamp(split * 2 - 1, 0, 1.1), tilt: -6, sign: [.prompt, .check, .question][i],
                          cursor: cursor(t, i == 0)).draw(in: c)
            }
        } else {
            drawCards(in: c, t, ink)
        }

        let touch = (now - sent) / 0.7, pressed = touch > 0 && touch < 0.35 ? 1 - 0.25 * sin(touch / 0.35 * .pi) : 1
        Phone.draw(in: c, y: self[.phoneY], star: 60 * pressed * (scene == .phone && !still ? 1 + 0.05 * sin(t * 3.2) : 1), turn: breath * 3)
        if !isReady { drawProgress(in: c, spark, ink) }
        let wave = (now - sent) / 0.42
        if !still, wave > 0, wave < 1 {
            let star = mix(54, 34, wave), along = eased(wave)
            c.at(mix(695, x + 20, along), mix(self[.phoneY] - 12, y + 20, along) - 70 * sin(wave * .pi))
                .drawStar(size: star, turn: wave * 220, fill: spark, line: star * 1.3 / 6, onTop: true)
        }
    }

    private func cursor(_ t: Double, _ busy: Bool) -> Bool { !busy || still || sin(t * 7) >= -0.2 }

    private func drawBurst(in c: GraphicsContext, _ since: Double, _ x: Double, _ y: Double, _ size: Double, _ spark: Color, _ ink: Color) {
        let near = size * (0.3 + 0.2 * since), far = size * (0.3 + 0.3 * since.squareRoot())
        for i in 0..<12 {
            let a = Double(i * 30 + 15) * .pi / 180
            var ray = Path()
            ray.move(to: .init(x: x + cos(a) * near * 1.15, y: y + 15 + sin(a) * near))
            ray.addLine(to: .init(x: x + cos(a) * far * 1.15, y: y + 15 + sin(a) * far))
            c.line(ray, 13 * (1 - since), i.isMultiple(of: 2) ? spark : ink)
        }
    }

    private static let checkMark = Path(svg: "M-30 2L-8 24L34 -24")

    private func drawPasswordBox(in c: GraphicsContext, _ t: Double) {
        let x = self[.boxX], y = self[.boxY], width = self[.boxWidth], ok = self[.check]
        guard y <= 700 else { return }
        c.box(.init(x: x - width / 2, y: y - 48, width: width, height: 96), radius: 34, fill: ok > 0.5 ? Brand.pink : .white)
        let isAway = target(.shut) > 0 || self[.shut] > 0.1 || ok > 0.1
        if !isAway, still || t.truncatingRemainder(dividingBy: 1.1) <= 0.6 {
            c.fill(Path(roundedRect: .init(x: x - width / 2 + 36, y: y - 24, width: 10, height: 48), cornerRadius: 5), with: .color(.black))
        }
        let check = clamp(ok * 1.4 - 0.4, 0, 1.2)
        if check > 0 { c.at(x, y, scale: check).line(Self.checkMark, 19) }
    }

    private func drawCords(in c: GraphicsContext, _ x: Double, _ y: Double, _ t: Double, _ ink: Color) {
        var alone = false
        if scene == .noAgents { return }
        if case .agents(let claude, let codex, _) = scene { alone = !claude || !codex }
        func cord(_ part: Part, card: CGPoint, loose: CGPoint, plugged: CGPoint, _ bend: (CGVector, CGVector), later: Double) {
            guard card.y < 600 else { return }
            let on = self[part]
            Cord(from: .init(x: card.x, y: card.y - 40), to: .init(x: mix(loose.x, plugged.x, on), y: mix(loose.y, plugged.y, on)), bend: bend)
                .draw(in: c, ink: ink, beads: on > 0.9 && !still ? t + later : nil)
        }
        let a = CGPoint(x: self[.claudeX], y: self[.claudeY]), b = CGPoint(x: self[.codexX], y: self[.codexY]), on = self[.codexCord]
        cord(.claudeCord, card: a, loose: .init(x: a.x - 46, y: a.y - 150), plugged: .init(x: x - (alone ? 0 : 46), y: y + 40),
             alone ? (.init(dx: 70, dy: -60), .init(dx: 40, dy: 70)) : (.init(dx: -14, dy: -90), .init(dx: -4, dy: 70)), later: 0)
        cord(.codexCord, card: b, loose: .init(x: b.x + (alone ? 70 : 46), y: b.y - (alone ? 100 : 116)),
             plugged: .init(x: x + (alone ? 0 : 48), y: y + 40),
             (.init(dx: mix(-34, alone ? 70 : 14, on), dy: mix(-74, alone ? -60 : -74, on)),
              .init(dx: mix(-34, alone ? 40 : 4, on), dy: mix(-34, 70, on))), later: 0.4)
    }

    private func drawCards(in c: GraphicsContext, _ t: Double, _ ink: Color) {
        let missing = scene == .noAgents ? ink : nil
        AgentCard(name: "Claude Code", color: Brand.pink, x: self[.claudeX], y: self[.claudeY], tilt: -5, cursor: cursor(t, true),
                  missing: missing).draw(in: c)
        AgentCard(name: "Codex", color: .white, x: self[.codexX], y: self[.codexY], tilt: 5, cursor: cursor(t + 0.3, self[.codexCord] > 0.9),
                  missing: missing).draw(in: c)
    }

    /// One star per step. A finished step throws its star down here.
    private func drawProgress(in c: GraphicsContext, _ spark: Color, _ ink: Color) {
        if let current = progress.current {
            for i in 0..<progress.steps {
                let isCurrent = i == current, done = progress.done.contains(i) && flying?.step != i
                let size = (isCurrent ? 22.0 : 18) * (done && isCurrent ? 1 + 0.6 * clamp(1 - (now - landed) / 0.3) : 1)
                c.at(56 + Double(i) * 30, 456).drawStar(size: size, fill: done ? spark : isCurrent ? ink : nil,
                                                        line: dark && done ? 0 : size * 0.95 / 6, ink: ink, onTop: true)
            }
        }
        guard let flying else { return }
        let u = clamp((now - flying.since) / 0.6), e = eased(u), size = mix(flying.size, 18, e)
        c.at(mix(flying.x, 56 + Double(flying.step) * 30, e), mix(flying.y, 456, e) - 130 * sin(u * .pi))
            .drawStar(size: size, turn: -300 * e, fill: spark, line: size * 1.3 / 6, onTop: true)
    }
}

// MARK: - What stands on it

struct AgentCard {
    enum Sign { case prompt, check, question }
    var name: String?
    var color: Color
    var x: Double, y: Double, scale = 1.0, tilt = 0.0
    var sign = Sign.prompt
    var cursor = true
    /// A dashed outline, for an agent that isn't installed.
    var missing: Color?

    func draw(in context: GraphicsContext) {
        guard y <= 600, scale >= 0.05 else { return }
        let c = context.at(x, y, turn: tilt, scale: scale)
        if let missing {
            c.line(Path(roundedRect: .init(x: -86, y: -62, width: 172, height: 124), cornerRadius: 36, style: .circular), 8, missing, dash: [17, 17])
        } else {
            c.box(.init(x: -82, y: -58, width: 164, height: 116), radius: 32, fill: color)
            let small = name == nil, s = c.at(0, small ? 14 : 0, scale: small ? (sign == .check ? 1.2 : sign == .prompt ? 1.25 : 1) : 1)
            switch sign {
            case .prompt:
                s.line(Self.arrow, 15)
                if cursor { s.line(Self.bar, 15) }
            case .check: s.line(Self.check, 18)
            case .question:
                c.line(Self.hook, 17)
                c.fill(.circle(1, 37, 10.5), with: .color(.black))
            }
        }
        if let name { c.label(name, 18, y: missing == nil ? 43 : 7, missing ?? .black) }
    }

    private static let arrow = Path(svg: "M-30 -34L-8 -14L-30 6"), bar = Path(svg: "M10 8H34")
    private static let check = Path(svg: "M-28 -10L-6 12L32 -32")
    private static let hook = Path(svg: "M-19 -21C-19 -47 21 -47 21 -21C21 -4 1 -5 1 11")
}

/// Runs from an agent to the pillow. Beads run through it while it's plugged in.
struct Cord {
    var from: CGPoint, to: CGPoint
    /// How far the two handles of the curve are from its ends.
    var bend: (CGVector, CGVector)

    private static let prongs = Path(svg: "M14 -9H38M14 9H38")

    func draw(in context: GraphicsContext, ink: Color, beads: Double?) {
        let a = CGPoint(x: from.x + bend.0.dx, y: from.y + bend.0.dy), b = CGPoint(x: to.x + bend.1.dx, y: to.y + bend.1.dy)
        var path = Path()
        path.move(to: from)
        path.addCurve(to: to, control1: a, control2: b)
        context.line(path, 40)
        let plug = context.at(to.x, to.y, turn: atan2(to.y - b.y, to.x - b.x) * 180 / .pi, scale: 1.18)
        plug.box(.init(x: -14, y: -19, width: 30, height: 38), radius: 10, fill: .white, edge: 12)
        plug.line(Self.prongs, 10, ink)
        context.line(path, 16, .white)
        guard let beads else { return }
        for i in 0..<3 {
            let t = (beads * 0.6 + Double(i) / 3).truncatingRemainder(dividingBy: 1), u = 1 - t
            func at(_ k: KeyPath<CGPoint, CGFloat>) -> Double {
                u * u * u * from[keyPath: k] + 3 * u * u * t * a[keyPath: k] + 3 * u * t * t * b[keyPath: k] + t * t * t * to[keyPath: k]
            }
            context.fill(.circle(at(\.x), at(\.y), 5.5), with: .color(.black))
        }
    }
}

struct Phone {
    static let place = CGPoint(x: 694, y: 366)

    static func draw(in context: GraphicsContext, y: Double, star: Double, turn: Double) {
        guard y <= 680 else { return }
        let c = context.at(place.x, y, turn: 7)
        c.box(.init(x: -46, y: -88, width: 92, height: 176), radius: 24, fill: .white, edge: 13)
        c.fill(Path(roundedRect: .init(x: -15, y: -76, width: 30, height: 9), cornerRadius: 4.5), with: .color(.black))
        c.at(0, -12).drawStar(size: star, turn: turn, fill: Brand.pink, line: star / 4)
        c.label("Wake Mac", 15, y: 52)
    }
}

extension GraphicsContext {
    /// Centred on x 0, standing on `y`.
    func label(_ text: String, _ size: Double, y: Double, _ color: Color = .black) {
        let text = resolve(Text(verbatim: text).font(.fat(size, 850)).tracking(NSFont.fatTracking(size)).foregroundStyle(color))
        let size = text.measure(in: .init(width: 1000, height: 100))
        draw(text, at: .init(x: 0, y: y - text.firstBaseline(in: size)), anchor: .top)
    }
}
