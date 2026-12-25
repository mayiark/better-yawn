import Foundation
import YawnCrash

/// Opens Yawn again after a crash, or when another Yawn is in its place. The login item can't: macOS only opens that once.
///
/// For a crash, a small shell waits for a line that only a crash sends. Quitting, being forced to quit or being ended by
/// macOS for lack of memory just closes the pipe, and the shell ends too.
@MainActor struct OpenAgain {
    /// Yawn gets this when it is opened after a crash.
    static let mark = "--after-crash"
    /// If Yawn crashes again this soon after it was opened because of a crash, it stays closed. Otherwise it
    /// could crash and open forever.
    static let proven = 600.0

    var app = Bundle.main.bundleURL
    var opener = "/usr/bin/open"
    var arguments = CommandLine.arguments
    /// Kept open as long as Yawn runs.
    private static var pipe: Pipe?
    var sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0), clock: .suspending) }

    func start() async {
        if arguments.contains(Self.mark) { guard (try? await sleep(Self.proven)) != nil else { return } }
        watch()
    }

    /// Starts the shell and returns it. After a crash, the shell opens nothing if this Yawn hasn't ended after 30
    /// seconds, or if this user already runs Yawn again. Another user's Yawn doesn't count.
    @discardableResult func watch() -> Process? {
        let shell = shell(first: "read -r line || exit 0", with: ["--args", Self.mark])
        let pipe = Pipe(), end = pipe.fileHandleForWriting.fileDescriptor
        shell.standardInput = pipe
        // The handler must never wait, and a shell that is gone must not change how Yawn ends.
        guard fcntl(end, F_SETFL, O_NONBLOCK) == 0, fcntl(end, F_SETNOSIGPIPE, 1) == 0, fcntl(end, F_SETFD, FD_CLOEXEC) == 0,
              (try? shell.run()) != nil else { return nil }
        Self.pipe = pipe
        say_when_crashing(end)
        return shell
    }

    /// For when Yawn quits so that the one in its place can take over. If it doesn't quit within half a minute, nothing is opened.
    @discardableResult func afterQuitting() -> Process? {
        let shell = shell()
        shell.standardInput = FileHandle.nullDevice
        return (try? shell.run()) == nil ? nil : shell
    }

    /// The shell runs `first`, waits up to 30 seconds until this Yawn is gone, and then opens the app with `arguments`. It opens
    /// nothing if this Yawn is still there after that, or if this user already runs Yawn again.
    private func shell(first: String = ":", with arguments: [String] = []) -> Process {
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", """
            \(first)
            app=$0 pid=$1 program=$2 opener=$3; shift 3
            tries=0
            while kill -0 "$pid"; do tries=$((tries + 1)); [ $tries -lt 150 ] || exit 0; sleep 0.2; done
            ps -xo comm= | grep -qxF "$program" || exec "$opener" -g "$app" "$@"
            """, app.path, "\(getpid())", Bundle(url: app)?.executablePath ?? app.path, opener] + arguments
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        return shell
    }

    /// From here on Yawn is meant to end.
    static func stop() { stop_saying() }
}
