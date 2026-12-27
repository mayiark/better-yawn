import Foundation
import os

/// Makes the Wake Mac shortcut with this Mac's secrets inside and opens it in the Shortcuts app, where the user adds
/// it. iCloud then brings it to the iPhone. If iCloud doesn't, `file` makes the same shortcut for AirDrop. The steps of
/// the shortcut come from a template made by iphone/make-shortcuts.py. The code here only replaces text in it.
///
/// The secrets are never an argument of a program, because every program on this Mac can read those. The files with the
/// secrets are in a folder that only this user can open. The unsigned file is deleted right after signing, the signed
/// one by `delete` or `clean`.
///
/// That folder isn't in macOS's temporary folder, because Codex lets the commands of every project write there. One of
/// them could replace the shortcut before the user adds it.
public final class OwnShortcut: Sendable {
    /// Runs macOS's `shortcuts` with these arguments. Answers what it printed, or nil if it failed or took longer than `seconds`.
    typealias Run = @Sendable (_ arguments: [String], _ seconds: Double) async -> Data?

    enum Problem: LocalizedError {
        case template, address, signing, opening

        /// Shown to the user as it is.
        var errorDescription: String? {
            switch self {
            case .signing: "Check that you're signed in to your Apple Account in System Settings, then try again."    // macOS can't sign without one
            case .opening: "Open the Shortcuts app once, then try again."
            case .template, .address: nil
            }
        }
    }

    static let name = "Wake Mac"
    static let prefix = "yawn-wake-mac."
    static let usualParent = URL.applicationSupportDirectory.appending(path: "Yawn")

    private let link: PhoneLink, template: URL, parent: URL, run: Run
    private let open: @Sendable (URL) async -> Bool
    /// The Wake Macs that existed before this one was opened. Nil if Yawn couldn't find out.
    private let before = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)

    /// `open` opens a file in Shortcuts and answers whether that worked.
    public convenience init(_ link: PhoneLink, template: URL, open: @escaping @Sendable (URL) async -> Bool) {
        self.init(link, template: template, parent: Self.usualParent, run: Self.program("/usr/bin/shortcuts"), open: open)
    }

    init(_ link: PhoneLink, template: URL, parent: URL, run: @escaping Run, open: @escaping @Sendable (URL) async -> Bool) {
        (self.link, self.template, self.parent, self.run, self.open) = (link, template, parent, run, open)
    }

    /// Opens a new Wake Mac in Shortcuts. The secrets must exist already, see `PhoneLink.makeKeys`. Returns whether
    /// there may have been a Wake Mac before. If the new one replaces that, `wasAdded` may not notice.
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

    /// Makes a new file with Wake Mac and deletes all earlier ones. The caller has to `delete` it.
    public func file() async throws -> URL {
        clean()
        let text = try Self.fill(String(contentsOf: template, encoding: .utf8), with: try await link.inside())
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

    /// Whether there is a Wake Mac now that wasn't there before `add`. False if Yawn can't find out.
    public func wasAdded() async -> Bool {
        guard let before = before.withLock({ $0 }), let now = await wakeMacs() else { return false }
        return !now.isSubset(of: before)
    }

    /// Whether the user has any Wake Mac, even an old one. True if Yawn can't find out.
    public func isThere() async -> Bool { await wakeMacs()?.isEmpty != true }

    /// Deletes every file that was made here, also what is left if Yawn crashed.
    public func clean() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in files where name.hasPrefix(Self.prefix) { try? FileManager.default.removeItem(at: parent.appending(path: name)) }
    }

    /// Returns only the lines about Wake Mac, because the user's other shortcuts are private.
    private func wakeMacs() async -> Set<String>? {
        guard let list = await run(["list", "--show-identifiers"], 10) else { return nil }
        return Set(String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.hasPrefix(Self.name) })
    }

    private func newFolder() throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var path = Array(parent.appending(path: Self.prefix + "XXXXXXXX").path.utf8CString)
        guard mkdtemp(&path) != nil else { throw Problem.signing }       // only this user can open the new folder
        return URL(filePath: String(decoding: path.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self), directoryHint: .isDirectory)
    }

    private func sign(_ text: String, in folder: URL) async throws -> URL {
        // Shortcuts names the shortcut after the signed file.
        let unsigned = folder.appending(path: "unsigned.shortcut"), signed = folder.appending(path: Self.name + ".shortcut")
        let file = Darwin.open(unsigned.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Problem.signing }
        defer { unlink(unsigned.path) }
        try FileHandle(fileDescriptor: file, closeOnDealloc: true).write(contentsOf: Data(text.utf8))
        // Never use the mode "anyone": it sends the shortcut, and so the secrets, to Apple.
        let worked = await run(["sign", "--mode", "people-who-know-me", "--input", unsigned.path, "--output", signed.path], 10) != nil
        var info = stat()
        guard worked, lstat(signed.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, chmod(signed.path, 0o600) == 0 else {
            throw Problem.signing
        }
        return signed
    }

    // MARK: The template

    /// The placeholders in the template, see PLACES in make-shortcuts.py. In the shortcut, a text with variables
    /// stores their positions. So the placeholders for the key and the pass have the same length as the real ones. The
    /// address may have any length.
    enum Place {
        static let address = "https://yawn-server.invalid"
        static let key = "yawn-key-".padding(toLength: 64, withPad: "x", startingAt: 0)
        static let pass = "yawn-pass-".padding(toLength: 64, withPad: "x", startingAt: 0)
    }

    static func fill(_ template: String, with inside: (address: String, key: String, pass: String)) throws -> String {
        // The user can choose the server. So check the address, or something else could get into the shortcut.
        guard inside.address.count <= 200, inside.address.wholeMatch(of: /https:\/\/[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*(:[0-9]{1,5})?/) != nil else {
            throw Problem.address
        }
        let secret = /[0-9a-f]{64}/
        guard inside.key.wholeMatch(of: secret) != nil, inside.pass.wholeMatch(of: secret) != nil else { throw Problem.template }
        var text = template
        // Replace the address last, because it is the only one that could itself contain a placeholder.
        for (place, real) in [(Place.key, inside.key), (Place.pass, inside.pass), (Place.address, inside.address)] {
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
