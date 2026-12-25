import Foundation
import Security

/// What Yawn needs the password for.
enum AdminJob: String, Sendable { case install, remove }

/// AppleScript only works on the main thread, which stands still until the user has answered and the script has
/// ended. So Yawn starts its own program a second time, and only that second Yawn stands still. macOS shows it as
/// Yawn too, because it is the same file.
///
/// Any program on this Mac can start the second Yawn, just as it can start Yawn itself. But it can only pass "install"
/// or "remove". The script that runs as root is made by the second Yawn from its own signed code, just as the first one
/// would make it. The second Yawn only works from Yawn's place in Applications, and only for a Yawn that waits for it.
/// A program could pretend to be that Yawn, but it would get the same window with the same script.
public struct PasswordChild: Sendable {
    private static let mark = "--ask-for-password", asking = "asking"
    /// AppleScript's error number for Cancel. It also counts if the second Yawn ends before it has an
    /// answer, because then nobody said yes either.
    private static let cancelled = -128

    /// Yawn's own program. Nil if it might have been changed or replaced. Tests use a stand-in.
    var program: @Sendable () -> URL? = { ownProgram() }

    // MARK: - In the first Yawn

    /// AppleScript's error number, or 0 if it worked. Nil if macOS was never asked.
    func ask(_ job: AdminJob) async -> Int? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: start(job)) }
        }
    }

    private func start(_ job: AdminJob) -> Int? {
        guard let program = program() else { return nil }
        let child = Process(), alive = Pipe(), said = Pipe()
        child.executableURL = program
        child.arguments = [Self.mark, job.rawValue]
        child.environment = [:]
        child.currentDirectoryURL = URL(filePath: "/")
        child.standardInput = alive       // the second Yawn quits when this closes, so no other process may have it
        child.standardOutput = said
        child.standardError = FileHandle.nullDevice
        guard fcntl(alive.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0, (try? child.run()) != nil else { return nil }
        child.waitUntilExit()
        withExtendedLifetime(alive) {}
        // The second Yawn has ended, so everything it said is already here. Reading must never wait for anything else.
        let end = said.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 100)
        let count = fcntl(end, F_SETFL, O_NONBLOCK) == 0 ? read(end, &bytes, bytes.count) : 0
        let words = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self).split(separator: "\n")
        guard words.first == Self.asking[...] else { return nil }
        return words.count == 2 ? Int(words[1]) ?? Self.cancelled : Self.cancelled
    }

    /// Yawn's program, if the one that runs now is still the one in Applications and nothing in the app
    /// was changed since it was signed. Otherwise another program could ask for the password in Yawn's
    /// name, right when the user expects that.
    private static func ownProgram() -> URL? {
        var running: SecCode?, inFile: SecStaticCode?, place: CFURL?
        guard Bundle.main.bundlePath == HelperWire.appPath, let program = Bundle.main.executableURL,
              SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], nil) == errSecSuccess,      // the running code still matches its signature
              SecCodeCopyStaticCode(running, [], &inFile) == errSecSuccess, let inFile,
              SecStaticCodeCheckValidity(inFile, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess,
              // The file may have been moved, and then another one can be in its place.
              SecCodeCopyPath(inFile, [], &place) == errSecSuccess, (place as URL?)?.path == HelperWire.appPath else { return nil }
        return program
    }

    // MARK: - In the second one

    /// Call this before anything else at launch. It only returns if this isn't the second Yawn.
    @MainActor public static func runIfAsked(_ arguments: [String] = CommandLine.arguments) {
        guard arguments.dropFirst().first == mark else { return }
        guard let job = job(arguments), Bundle.main.bundlePath == HelperWire.appPath, isStartedByYawn,
              let request = try? AdminInstaller().request(job) else { exit(1) }
        endWithYawn()
        say(asking)
        say("\(PasswordWindow.execute(request.source))")
        exit(0)
    }

    static func job(_ arguments: [String]) -> AdminJob? {
        arguments.count == 3 && arguments[1] == mark ? AdminJob(rawValue: arguments[2]) : nil
    }

    private static var isStartedByYawn: Bool {
        func program(_ id: pid_t) -> String? {
            var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let count = Int(proc_pidpath(id, &path, UInt32(path.count)))
            return count > 0 ? String(decoding: path.prefix(count), as: UTF8.self) : nil
        }
        return program(getppid()).map { $0 == program(getpid()) } ?? false
    }

    /// Ends the second Yawn when the first one quits or crashes, so that macOS's window goes too. A script that
    /// already runs as root still runs to its end.
    private static func endWithYawn() {
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while read(STDIN_FILENO, &byte, 1) > 0 {}
            _exit(1)
        }
    }

    private static func say(_ word: String) { FileHandle.standardOutput.write(Data((word + "\n").utf8)) }
}
