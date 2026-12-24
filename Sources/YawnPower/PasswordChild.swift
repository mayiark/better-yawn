import Foundation
import Security

/// What Yawn asks for the password for.
enum AdminJob: String, Sendable { case install, remove }

/// AppleScript only works on the main thread, and that one stands still until the user has answered and the script has ended.
/// So Yawn starts its own program a second time, and only the second one stands still. macOS shows it as Yawn too, because
/// it is the same file.
///
/// Any program on this Mac can start the second one, just as it can start Yawn. All it can say is "install" or "remove".
/// What macOS then runs as root is made by the second one from its own signed code, as it is without it. It only works from
/// Yawn's place in Applications and only for a Yawn that waits for it. A program could pretend to be that one, and would get
/// the same window with the same script.
public struct PasswordChild: Sendable {
    private static let mark = "--ask-for-password", asking = "asking"
    /// AppleScript's number for Cancel. If the second Yawn is ended before it has an answer, nobody said yes either.
    private static let cancelled = -128

    /// Yawn's own program, or nil if it might not be the same any more. Tests have a pretend one.
    var program: @Sendable () -> URL? = { ownProgram() }

    // MARK: - In the first Yawn

    /// AppleScript's number for what went wrong, or 0. Nil if macOS was never asked.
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
        child.standardInput = alive       // open as long as this Yawn runs, so nobody else may have it
        child.standardOutput = said
        child.standardError = FileHandle.nullDevice
        guard fcntl(alive.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0, (try? child.run()) != nil else { return nil }
        child.waitUntilExit()
        withExtendedLifetime(alive) {}
        // It has said everything by now, and this must never wait for anything else.
        let end = said.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 100)
        let count = fcntl(end, F_SETFL, O_NONBLOCK) == 0 ? read(end, &bytes, bytes.count) : 0
        let words = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self).split(separator: "\n")
        guard words.first == Self.asking[...] else { return nil }
        return words.count == 2 ? Int(words[1]) ?? Self.cancelled : Self.cancelled
    }

    /// The program that runs now is still the one in Applications, and nothing in the app was changed since it was signed.
    /// Otherwise somebody else's program would ask in Yawn's name, right when the user expects that.
    private static func ownProgram() -> URL? {
        var running: SecCode?, inFile: SecStaticCode?, place: CFURL?
        guard Bundle.main.bundlePath == HelperWire.appPath, let program = Bundle.main.executableURL,
              SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], nil) == errSecSuccess,      // the same as in the file
              SecCodeCopyStaticCode(running, [], &inFile) == errSecSuccess, let inFile,
              SecStaticCodeCheckValidity(inFile, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess,
              // The file may have been moved, and then another one can be in its place.
              SecCodeCopyPath(inFile, [], &place) == errSecSuccess, (place as URL?)?.path == HelperWire.appPath else { return nil }
        return program
    }

    // MARK: - In the second one

    /// Call this before anything else. It only returns if this is the usual Yawn.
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

    /// If Yawn quits or crashes, macOS's window goes too. A script that already runs as root goes on to its end, as it always did.
    private static func endWithYawn() {
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while read(STDIN_FILENO, &byte, 1) > 0 {}
            _exit(1)
        }
    }

    private static func say(_ word: String) { FileHandle.standardOutput.write(Data((word + "\n").utf8)) }
}
