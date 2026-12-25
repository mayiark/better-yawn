import Foundation
import Testing
@testable import YawnPower

/// Nothing here asks for a password. The second Yawn is a pretend one, or the real one, which refuses before it gets that far.
@Suite struct PasswordChildTests {
    /// A shell script in place of the second Yawn.
    private struct Pretend {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-child-\(UUID())")
        var seen: URL { folder.appending(path: "seen") }
        let child: PasswordChild

        init(_ does: String) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let program = folder.appending(path: "child")
            try Data("#!/bin/sh\nseen='\(folder.path)/seen'\n\(does)\n".utf8).write(to: program)
            chmod(program.path, 0o755)
            child = PasswordChild { program }
        }
        func clean() { try? FileManager.default.removeItem(at: folder) }
        func words() -> [String] { ((try? String(contentsOf: seen, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    }

    /// Once macOS may have asked, Yawn never asks again by itself, and without an answer nobody said yes. Before that, it has to.
    @Test(arguments: [("echo asking", -128), ("echo asking; kill -9 $$", -128), ("echo asking; echo what", -128), ("echo asking; echo 0; echo 0", -128),
                      ("exit 1", nil), ("kill -9 $$", nil), ("echo 0", nil), ("echo hello; echo 0", nil)] as [(String, Int?)])
    func aBrokenOne(does: String, answer: Int?) async throws {
        let pretend = try Pretend(does)
        defer { pretend.clean() }
        #expect(await pretend.child.ask(.install) == answer)
    }

    @Test func noneAtAll() async {
        #expect(await PasswordChild { nil }.ask(.remove) == nil)
        #expect(await PasswordChild { URL(filePath: "/nobody/is/here") }.ask(.remove) == nil)
        #expect(await PasswordChild().ask(.install) == nil, "this isn't Yawn in Applications, so its own program is never started")
    }

    /// It gets one word, and nothing of what this Yawn was started with.
    @Test(arguments: [AdminJob.install, .remove]) func whatItGets(job: AdminJob) async throws {
        let pretend = try Pretend("{ echo \"$*\"; pwd; /usr/bin/env; } > \"$seen\"; echo asking; echo 0")
        defer { pretend.clean() }
        setenv("YAWN_CHILD_TEST", "x", 1)
        #expect(await pretend.child.ask(job) == 0)
        let words = pretend.words()
        #expect(words.prefix(2) == ["--ask-for-password \(job.rawValue)", "/"])
        #expect(Set(words.dropFirst(2).map { $0.prefix { $0 != "=" } }).isSubset(of: ["PWD", "SHLVL", "_"]))
    }

    /// macOS never asks twice at once, so these wait for each other.
    @Suite(.serialized) struct Whole {
        /// No prompt, so if it ever got as far as AppleScript, there would be no window either.
        private static func request(_ job: AdminJob = .install, _ script: String = "exit 77") -> AdminRequest { .init(job: job, script: script, explaining: nil) }

        @Test(arguments: [(0, nil), (-128, .cancelled), (-60005, .cancelled), (10, .unsafeFolder), (11, .wrongHelper), (12, .macOSRefused),
                          (13, .sleepStillOff), (14, .diskFull), (15, .notStopped), (1, .failed(1))] as [(Int, HelperError?)])
        func everyAnswerHasItsMeaning(number: Int, error: HelperError?) async throws {
            let pretend = try Pretend("echo asking; echo \(number)")
            defer { pretend.clean() }
            var found: HelperError?
            do { try await PasswordWindow(child: pretend.child).run(Self.request()) } catch { found = error as? HelperError }
            #expect(found == error)
        }

        /// The pillow breathes and buttons work while macOS asks. A second question isn't asked.
        @Test @MainActor func yawnStaysAliveMeanwhile() async throws {
            let pretend = try Pretend("echo x >> \"$seen\"; echo asking; n=0; until [ -e \"$seen.answered\" ] || [ $n = 600 ]; do n=$((n+1)); sleep 0.05; done; echo 12")
            defer { pretend.clean() }
            var around: [String] = [], ticks = 0
            PasswordWindow.around = { around.append("before"); return { around.append("after") } }
            defer { PasswordWindow.around = nil }
            let window = PasswordWindow(child: pretend.child), first = Task { try await window.run(Self.request()) }
            while !PasswordWindow.isOpen { await Task.yield() }
            await #expect(throws: HelperError.cancelled) { try await window.run(Self.request(.remove)) }
            while PasswordWindow.isOpen {
                #expect(around == ["before"] && !PasswordWindow.standsStill)
                try await Task.sleep(for: .milliseconds(10))
                ticks += 1
                if ticks == 20 { try Data().write(to: pretend.seen.appendingPathExtension("answered")) }
            }
            #expect(ticks >= 20, "\(ticks)")
            await #expect(throws: HelperError.macOSRefused) { try await first.value }
            #expect(around == ["before", "after"] && pretend.words() == ["x"])
        }
    }

    /// However this Yawn ends, the other one hears of it, and macOS's window goes with it.
    @Test func itEndsWithYawn() async throws {
        // Its number comes last, because this Yawn is gone right after it. A word to nobody would end the script too early.
        let pretend = try Pretend("echo asking; echo $$ > \"$seen\"; read -r line; echo gone >> \"$seen\"")
        defer { pretend.clean() }
        await #expect(processExitsWith: .signal(SIGKILL)) { [folder = pretend.folder as URL] in
            let child = PasswordChild { folder.appending(path: "child") }
            Task { await child.ask(.install) }
            while (try? String(contentsOf: folder.appending(path: "seen"), encoding: .utf8))?.contains("\n") != true { try await Task.sleep(for: .milliseconds(5)) }
            kill(getpid(), SIGKILL)
            while true { sleep(1) }     // it comes a moment later
        }
        let id = try #require(pretend.words().first.flatMap { pid_t($0) })
        // Usually a moment, but a busy Mac may take seconds. Without the end of Yawn it would wait for good.
        for _ in 0..<2000 where pretend.words().count < 2 && kill(id, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pretend.words().last == "gone", kill(id, 0) == 0 ? "it is still there" : "it ended without hearing of it")
        if pretend.words().last != "gone" { kill(id, SIGKILL) }
    }

    // MARK: - The real program

    @Test func onlyTwoWordsMeanAnything() {
        #expect(PasswordChild.job(["Yawn", "--ask-for-password", "install"]) == .install)
        #expect(PasswordChild.job(["Yawn", "--ask-for-password", "remove"]) == .remove)
        for bad in [[], ["Yawn"], ["Yawn", "install"], ["Yawn", "--ask-for-password"], ["Yawn", "--ask-for-password", ""],
                    ["Yawn", "--ask-for-password", "Install"], ["Yawn", "--ask-for-password", "install; id"],
                    ["Yawn", "--ask-for-password", "install", "/tmp/script"], ["Yawn", "x", "--ask-for-password", "install"]] {
            #expect(PasswordChild.job(bad) == nil, "\(bad)")
        }
    }

    private final class Marker {}

    /// Started by any other program, it ends without a word, and long before AppleScript. The pretend version isn't opened either.
    @Test(arguments: [["install"], ["remove"], [], ["remove", "x"]]) func theRealOneRefuses(words: [String]) throws {
        let run = Process(), said = Pipe()
        run.executableURL = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "Yawn")
        run.arguments = ["--ask-for-password"] + words
        run.environment = ["YAWN_DEMO": "1"]
        run.standardInput = Pipe()
        run.standardOutput = said
        run.standardError = said
        try run.run()
        let tooLong = DispatchWorkItem { run.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: tooLong)
        run.waitUntilExit()
        tooLong.cancel()
        #expect(run.terminationReason == .exit && run.terminationStatus == 1)
        #expect(try said.fileHandleForReading.readToEnd() ?? Data() == Data())
    }
}
