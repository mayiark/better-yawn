import SwiftUI
import Testing
@testable import YawnUI

@MainActor struct StageTests {
    /// Nobody should see it peek while macOS asks for the password.
    @Test func lookingAwayIsOverBeforeMacOSAsks() {
        for before in [SetupPicture.password, .wrongPassword, .notAllowed] {
            let stage = Stage()
            stage.show(before, atOnce: true)
            stage.show(.asking)
            #expect(stage.wayLeft > 20)
            for _ in 0..<18 { stage.advance(by: 1 / 60) }   // 0.3 s, a little less than Motion.lookAway
            #expect(stage.wayLeft < 1.5)
        }
    }

    /// Afterwards it has to come back to life.
    @Test func itMovesAgainAfterThePassword() {
        let stage = Stage()
        stage.show(.asking, atOnce: true)
        stage.show(.allowed)
        for _ in 0..<180 { stage.advance(by: 1 / 60) }
        #expect(stage.wayLeft < 1)
    }

    /// While macOS asks, it is all there is to see, so a pillow that stands still looks broken.
    @Test func itBreathesWhileLookingAway() throws {
        let stage = Stage()
        stage.show(.asking, atOnce: true)
        func picture() throws -> Data {
            let view = Canvas { context, _ in stage.draw(in: context) }.frame(width: Stage.size.width, height: Stage.size.height)
            let image = try #require(ImageRenderer(content: view).cgImage)
            return try #require(image.dataProvider?.data as Data?)
        }
        let before = try picture()
        #expect(try picture() == before)
        for _ in 0..<60 { stage.advance(by: 1 / 60) }
        #expect(try picture() != before && stage.wayLeft < 1)
    }

    /// Around the moment when it blinks, one picture after another.
    nonisolated static let moments = 190..<216

    /// The eyes shut in one go, and no picture is far from the one before it.
    static func isSmooth(_ eyes: [(left: Double, right: Double)], asleep: Bool) -> Bool {
        [eyes.map(\.left), eyes.map(\.right)].allSatisfy { eye in
            zip(eye, eye.dropFirst()).allSatisfy { abs($1 - $0) < 0.25 && (!asleep || $1 - $0 < 0.05) }
        }
    }

    @Test(arguments: moments) func neverJumpsWhenItFallsAsleepOrWakesUp(moment: Int) {
        for (old, new, asleep) in [(SetupPicture.phoneDone, SetupPicture.addShortcut, true), (.automation, .automated, false),
                                   (.agents(claude: false, codex: false), .agents(claude: true, codex: true), false)] {
            let stage = Stage()
            stage.show(old, atOnce: true)
            for _ in 0..<moment { stage.advance(by: 1 / 60) }
            var eyes = [stage.eyes], breaths = [stage.breath]
            stage.show(new)
            for _ in 0..<30 { stage.advance(by: 1 / 60); eyes.append(stage.eyes); breaths.append(stage.breath) }
            #expect(Self.isSmooth(eyes, asleep: asleep), "\(old) \(eyes)")
            #expect(zip(breaths, breaths.dropFirst()).allSatisfy { abs($1 - $0) < 0.03 }, "\(old)")
        }
    }

    @Test func blinksOnlyWhileItIsAwakeAndMayMove() {
        func lowest(_ scene: SetupPicture, still: Bool = false) -> Double {
            let stage = Stage()
            stage.still = still
            stage.show(scene, atOnce: true)
            return (0..<300).map { _ in stage.advance(by: 1 / 60); return stage.eyes.right }.min()!
        }
        #expect(lowest(.allowed) < 0.2 && lowest(.password) == 1 && lowest(.allowed, still: true) == 1)
    }

    /// Also when it leaves the window or comes back at another place.
    @Test func theEyesNeverJumpAfterTheMouse() {
        let stage = Stage()
        stage.show(.password, atOnce: true)
        for place in [CGPoint(x: 100, y: 400), .init(x: 3000, y: -900), nil] {
            stage.pointer = place
            for _ in 0..<60 {
                let before = stage.follow
                stage.advance(by: 1 / 60)
                #expect(abs(stage.follow.x - before.x) < 0.12 && abs(stage.follow.y - before.y) < 0.12)
            }
        }
        #expect(abs(stage.follow.x) < 0.02)
    }
}
