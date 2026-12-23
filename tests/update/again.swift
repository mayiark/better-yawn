import Foundation
import Sparkle

// Yawn's own Updates.swift for a pretend app that is never opened, only looked at. Prints what Sparkle did.
//   again <pretend app's folder>

let bundle = Bundle(path: CommandLine.arguments[1])!
func say(_ words: String) { print(words); fflush(stdout) }

extension SparkleUpdates {
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) { say("stopped \((error as NSError).code)") }
    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) { say("next \(Int(delay))") }
}

let updates = SparkleUpdates(bundle)!
updates.lookAgainAfter = .seconds(2)
updates.start { _ in say("ready"); exit(1) }        // there is never anything to install here
DispatchQueue.main.asyncAfter(deadline: .now() + 9) { exit(0) }
RunLoop.main.run()
