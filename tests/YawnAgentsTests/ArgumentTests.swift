import Foundation
import Testing
@testable import YawnAgents

/// macOS gives a program's arguments and its environment in one block. Yawn may only look at the arguments.
@Suite struct ArgumentTests {
    private func block(count: Int32, path: String = "/x/git", _ texts: [String], ended: Bool = true) -> [UInt8] {
        var bytes = withUnsafeBytes(of: count) { Array($0) } + Array(path.utf8) + [0]
        while (bytes.count - 4) % 8 != 0 { bytes.append(0) }
        for text in texts { bytes += Array(text.utf8) + [0] }
        return ended ? bytes : bytes.dropLast()
    }
    private func has(_ text: String, _ bytes: [UInt8]) -> Bool { bytes.withUnsafeBytes { ProcessSnapshot.hasArgument(text, in: $0) } }

    @Test(arguments: ["/", "/x/git", "/xx/git", "/xxx/git", "/usr/local/bin/git"]) func onlyArgumentsAreLookedAt(path: String) {
        let whole = block(count: 3, path: path, ["git", "", "fsmonitor--daemon", "PASSWORD=secret", "LAST=1"])
        #expect(has("git", whole) && has("fsmonitor--daemon", whole))
        #expect(!has("secret", whole) && !has("LAST", whole))
        // An empty first argument looks like the zeros before it.
        let odd = block(count: 2, path: path, ["", "run", "PASSWORD=secret"])
        #expect(has("run", odd) && !has("secret", odd))
    }

    @Test func brokenBlocks() {
        let texts = ["git", "run", "PASSWORD=secret"]
        for count: Int32 in [0, -1, .min, 1, 2] { #expect(!has("secret", block(count: count, texts))) }
        #expect(!has("other", block(count: .max, texts)), "it stops at the end")
        #expect(!has("secret", block(count: 3, texts, ended: false)), "no end")
        let whole = block(count: 2, texts)
        for size in 0...whole.count { #expect(!has("secret", Array(whole.prefix(size)))) }
        #expect(!has("secret", Array(repeating: 0xff, count: 40)) && !has("wanted", []))
        #expect(has("wanted", block(count: 1, [String(repeating: "wante", count: 100_000) + "wanted", "PASSWORD=secret"])), "a long one")
    }

    @Test func theCommand() {
        func isRC(_ bytes: [UInt8]) -> Bool { bytes.withUnsafeBytes { ProcessSnapshot.isCommand(["x", "rc"], in: $0) } }
        for one in [["claude", "rc"], ["claude", "--yes", "rc", "now"], ["claude", "--model", "opus", "--yes", "rc"]] { #expect(isRC(block(count: Int32(one.count), one))) }
        for others in [["claude", "--rc"], ["claude", "rc now"], ["claude", "fix", "rc"], ["claude", "--model", "opus", "fix", "rc"], ["rc"], ["claude", ""]] {
            #expect(!isRC(block(count: Int32(others.count), others)))
        }
        #expect(!isRC(block(count: 1, ["claude", "rc"])) && !isRC(block(count: 2, ["claude", "--yes", "rc"])), "not an argument")
    }

    /// These leave out the user's settings, so that no event comes from them (tried with Claude Code 2.1.355).
    @Test func settingsOfItsOwn() {
        func hasOwn(_ path: String, _ texts: [String]) -> Bool {
            block(count: Int32(texts.count), texts + ["--bare", "--setting-sources="]).withUnsafeBytes { ProcessSnapshot.hasOwnSettings(path, in: $0) }
        }
        for own in [["--bare"], ["--safe-mode"], ["--setting-sources="], ["--setting-sources", ""], ["--setting-sources=project,local", "-p"], ["-p", "--setting-sources", "project"]] {
            #expect(hasOwn("/x/claude", ["claude"] + own), "\(own)")
        }
        for usual in [[], ["-p", "what does --bare do"], ["--setting-sources=user"], ["--setting-sources", "user,project,local"], ["--setting-sources"]] {
            #expect(!hasOwn("/x/claude", ["claude"] + usual), "\(usual)")
        }
        #expect(hasOwn("/x/Developer/Xcode/CodingAssistant/Agents/codex", ["codex"]))
    }

    @Test func onlyThePathIsRead() {
        func path(_ bytes: [UInt8]) -> String { bytes.withUnsafeBytes { ProcessSnapshot.path(in: $0) } }
        #expect(path(block(count: 1, path: "/x/claude", ["claude", "PASSWORD=secret"])) == "/x/claude")
        #expect(path(block(count: -1, path: "", ["claude"])) == "" && path([1, 0, 0, 0]) == "" && path([]) == "")
        #expect(path(Array(repeating: 0xff, count: 40)) == "", "no end")
        #expect(path([1, 0, 0, 0, 0xff, 0x2f, 0]) == "\u{fffd}/", "no text")
    }

    /// The real thing, with two lengths of path.
    @Test(arguments: ["/bin/sh", "/bin/bash"]) func realPrograms(path: String) throws {
        let run = Process(), pipe = Pipe()
        run.executableURL = URL(filePath: path); run.standardOutput = pipe
        run.arguments = ["-c", "echo; read line", "one", "last-one"]
        run.standardInput = Pipe()
        try run.run()
        defer { run.terminate() }
        _ = try pipe.fileHandleForReading.read(upToCount: 1)     // it is up
        #expect(ProcessSnapshot.hasArgument("last-one", run.processIdentifier))
        #expect(!ProcessSnapshot.hasArgument("another", run.processIdentifier))
    }
}
