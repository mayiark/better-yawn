import Foundation
import YawnCrash

/// Opens Yawn again after a crash. The login item can't: macOS only opens that once.
///
/// A small shell waits for a line that only a crash sends. Quitting, being forced to quit or being ended by macOS for lack of
/// memory just closes the pipe, and the shell ends too.
@MainActor struct OpenAgain {
    /// Yawn gets this when it is opened after a crash.
    static let mark = "--after-crash"
    /// If Yawn crashes again before that, it stays closed. Otherwise it could go on like that forever.
    static let proven = 600.0

    var app = Bundle.main.bundleURL
    var opener = "/usr/bin/open"
    var arguments = CommandLine.arguments
    /// Open as long as Yawn runs.
    private static var pipe: Pipe?
    var sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0), clock: .suspending) }

    func start() async {
        if arguments.contains(Self.mark) { guard (try? await sleep(Self.proven)) != nil else { return } }
        watch()
    }

    /// Returns the shell. It opens nothing if Yawn is still there, or there again. Another user's Yawn doesn't count.
    @discardableResult func watch() -> Process? {
        let shell = Process(), pipe = Pipe(), end = pipe.fileHandleForWriting.fileDescriptor
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", """
            read -r line || exit 0
            tries=0
            while kill -0 "$1"; do tries=$((tries + 1)); [ $tries -lt 150 ] || exit 0; sleep 0.2; done
            ps -xo comm= | grep -qxF "$2" || exec "$3" -g "$0" --args "$4"
            """, app.path, "\(getpid())", Bundle(url: app)?.executablePath ?? app.path, opener, Self.mark]
        shell.standardInput = pipe
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        // The handler must never wait, and a shell that is gone must not change how Yawn ends.
        guard fcntl(end, F_SETFL, O_NONBLOCK) == 0, fcntl(end, F_SETNOSIGPIPE, 1) == 0, fcntl(end, F_SETFD, FD_CLOEXEC) == 0,
              (try? shell.run()) != nil else { return nil }
        Self.pipe = pipe
        say_when_crashing(end)
        return shell
    }

    /// From here on Yawn is meant to end.
    static func stop() { stop_saying() }
}
