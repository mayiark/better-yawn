import Foundation
import os

/// Makes Wake Mac with this Mac's key inside and opens it in Shortcuts, where the user adds it. iCloud brings it to the iPhone.
/// If it doesn't, `file` makes the same one for AirDrop.
/// The steps come from a template that iphone/make-shortcuts.py made. Here only text is replaced.
///
/// The key is never an argument of a program, because every program on this Mac can read those. The files with it are in a
/// folder only this user can open, and don't stay: the unsigned one goes right after signing, the signed one with `clean`.
public final class OwnShortcut: Sendable {
    /// Runs macOS's `shortcuts` with these arguments. Answers what it printed, or nil if it failed or took longer than `seconds`.
    typealias Run = @Sendable (_ arguments: [String], _ seconds: Double) async -> Data?

    enum Problem: Error { case template, address, signing, opening }

    static let name = "Wake Mac"
    static let prefix = "yawn-wake-mac."

    private let link: PhoneLink, template: URL, parent: URL, now: @Sendable () -> Date, run: Run
    private let open: @Sendable (URL) async -> Bool
    /// The Wake Macs that were there before this one was opened. Nil if nobody knows.
    private let before = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)

    /// `open` opens a file in Shortcuts and answers whether that worked.
    public convenience init(_ link: PhoneLink, template: URL, open: @escaping @Sendable (URL) async -> Bool) {
        self.init(link, template: template, parent: FileManager.default.temporaryDirectory, run: Self.program("/usr/bin/shortcuts"), open: open)
    }

    init(_ link: PhoneLink, template: URL, parent: URL, now: @escaping @Sendable () -> Date = { Date() }, run: @escaping Run,
         open: @escaping @Sendable (URL) async -> Bool) {
        (self.link, self.template, self.parent, self.now, self.run, self.open) = (link, template, parent, now, run, open)
    }

    /// Needs the keys, see `PhoneLink.makeKeys`. Answers whether there may be a Wake Mac already. If the new one replaces it,
    /// `wasAdded` may not notice.
    public func add() async throws -> Bool {
        let old = await wakeMacs()
        before.withLock { $0 = old }
        let file = try await file()
        guard await open(file) else {
            delete(file)
            throw Problem.opening
        }
        return old?.isEmpty != true
    }

    /// Always a new one, because Wake Mac only opens the automations after a press for a while after it was made. Whoever asks
    /// for it has to `delete` it.
    public func file() async throws -> URL {
        clean()
        let text = try Self.fill(String(contentsOf: template, encoding: .utf8), with: try await link.inside(), at: now())
        let folder = try newFolder()
        do {
            let file = try await sign(text, in: folder)
            try Task.checkCancellation()        // the user left the page meanwhile
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)     // only this one: the user may have begun again already
            throw error
        }
    }

    /// Only this one. A newer one may be on its way already.
    public func delete(_ file: URL) {
        let folder = file.deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix(Self.prefix) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Looks whether a Wake Mac came that wasn't there before.
    public func wasAdded() async -> Bool {
        guard let before = before.withLock({ $0 }), let now = await wakeMacs() else { return false }
        return !now.isSubset(of: before)
    }

    /// Whether the user has any Wake Mac, also one from before. True if nobody knows.
    public func isThere() async -> Bool { await wakeMacs()?.isEmpty != true }

    /// Deletes every file that was made here, also what is left if Yawn crashed.
    public func clean() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in files where name.hasPrefix(Self.prefix) { try? FileManager.default.removeItem(at: parent.appending(path: name)) }
    }

    /// Only the lines about Wake Mac. What else the user has is nobody's business.
    private func wakeMacs() async -> Set<String>? {
        guard let list = await run(["list", "--show-identifiers"], 10) else { return nil }
        return Set(String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.hasPrefix(Self.name) })
    }

    private func newFolder() throws -> URL {
        var path = Array(parent.appending(path: Self.prefix + "XXXXXXXX").path.utf8CString)
        guard mkdtemp(&path) != nil else { throw Problem.signing }       // 700
        return URL(filePath: String(decoding: path.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self), directoryHint: .isDirectory)
    }

    private func sign(_ text: String, in folder: URL) async throws -> URL {
        // The name of the file is the name of the shortcut.
        let unsigned = folder.appending(path: "unsigned.shortcut"), signed = folder.appending(path: Self.name + ".shortcut")
        let file = Darwin.open(unsigned.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Problem.signing }
        defer { unlink(unsigned.path) }
        try FileHandle(fileDescriptor: file, closeOnDealloc: true).write(contentsOf: Data(text.utf8))
        // Never "anyone": that sends the shortcut, and so the key, to Apple.
        let worked = await run(["sign", "--mode", "people-who-know-me", "--input", unsigned.path, "--output", signed.path], 10) != nil
        var info = stat()
        guard worked, lstat(signed.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, chmod(signed.path, 0o600) == 0 else {
            throw Problem.signing
        }
        return signed
    }

    // MARK: The template

    /// The words in the template, see PLACES in make-shortcuts.py. The shortcut counts positions in the texts with the key, so
    /// that one is as long as the real one. The address may have any length.
    enum Place {
        static let address = "https://yawn-server.invalid"
        static let key = "yawn-key-".padding(toLength: 64, withPad: "x", startingAt: 0)
        static let pass = "yawn-pass-".padding(toLength: 64, withPad: "x", startingAt: 0)
        static let times = ["yawn-time-1", "yawn-time-2"]
    }

    /// `date` is when it was made: for the next 17 to 33 minutes it counts as new. Then a press
    /// opens the iPhone's automations and tells Yawn that it was one, both from iOS 27 on.
    static func fill(_ template: String, with inside: (address: String, key: String, pass: String), at date: Date) throws -> String {
        // Nothing else may get into the shortcut, whoever chose the server.
        guard inside.address.count <= 200, inside.address.wholeMatch(of: /https:\/\/[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*(:[0-9]{1,5})?/) != nil else {
            throw Problem.address
        }
        let secret = /[0-9a-f]{64}/, new = Int(date.timeIntervalSince1970) / 1000
        guard inside.key.wholeMatch(of: secret) != nil, inside.pass.wholeMatch(of: secret) != nil else { throw Problem.template }
        var text = template
        // The address last, because only that one could hold words like these itself.
        for (place, real) in [(Place.key, inside.key), (Place.pass, inside.pass), (Place.times[0], "\(new)"), (Place.times[1], "\(new + 1)"),
                              (Place.address, inside.address)] {
            guard text.contains(place) else { throw Problem.template }
            text = text.replacing(place, with: real)
        }
        return text
    }

    // MARK: The program

    static func program(_ path: String) -> Run {
        { arguments, seconds in
            await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process(), output = Pipe()
                    process.executableURL = URL(filePath: path)
                    process.arguments = arguments
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    do { try process.run() } catch { return done.resume(returning: nil) }
                    let id = process.processIdentifier
                    let tooLong = DispatchWorkItem { kill(id, SIGKILL) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: tooLong)
                    let said = try? output.fileHandleForReading.readToEnd()
                    process.waitUntilExit()
                    tooLong.cancel()
                    let worked = process.terminationReason == .exit && process.terminationStatus == 0
                    done.resume(returning: worked ? said ?? Data() : nil)
                }
            }
        }
    }
}
