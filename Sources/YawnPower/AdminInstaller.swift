import Darwin.crt_externs
import Foundation
import MachO
import ServiceManagement
import YawnCore

/// Installs and removes the helper. macOS asks for an admin password first, because the
/// helper's folders can only be changed by root.
struct AdminInstaller: HelperInstalling {
    var files = RootFiles()
    var app = Bundle.main.bundlePath
    var script = AdminScript()
    var expectedHash: String? = AdminScript.builtInHash
    var runner: any AdminRunning = PasswordWindow()

    func status() -> BlockerStatus {
        guard app == HelperWire.appPath else { return .unavailable(HelperError.wrongPlace.errorDescription!) }
        return files.areIntact() ? .ready : .notInstalled
    }

    func install() async throws { try await runner.run(request(.install)) }
    func remove() async throws { try await runner.run(request(.remove)) }

    func request(_ job: AdminJob) throws -> AdminRequest {
        switch job {
        case .install:
            guard app == HelperWire.appPath else { throw HelperError.wrongPlace }
            guard let expectedHash, let text = script.install(hash: expectedHash) else { throw HelperError.noHelperInApp }
            return .init(job: job, script: text, explaining: """
                Yawn wants to install a helper that keeps your Mac awake with the lid closed. It runs with administrator \
                rights, and removing it needs your password again.
                """)
        case .remove:
            return .init(job: job, script: script.remove(), explaining: """
                Yawn wants to turn normal sleep back on and remove its helper.
                """)
        }
    }

    func leftovers() -> Bool {
        [files.helper, files.plist, files.marker].contains(where: isPresent)
    }

    /// Apple made this function for helpers that are installed with a plist in LaunchDaemons, like this one.
    func isSwitchedOff() -> Bool { SMAppService.statusForLegacyPlist(at: URL(filePath: files.plist)) == .requiresApproval }
}

struct AdminRequest: Sendable {
    /// `explaining` is shown in macOS's password window. It is only nil in tests, and then
    /// macOS doesn't ask for a password.
    var job: AdminJob, script: String, explaining: String?
    var source: String { PasswordWindow.source(script, explaining: explaining) }
}

protocol AdminRunning: Sendable {
    func run(_ request: AdminRequest) async throws
}

/// macOS's own admin password window. The password goes to macOS and never to Yawn.
struct PasswordWindow: AdminRunning {
    @MainActor private(set) static var isOpen = false
    /// Yawn runs the script itself, without a second Yawn. Until that ends, nothing else runs on the main thread.
    @MainActor private(set) static var standsStill = false
    @MainActor static var around: (() -> () -> Void)?
    var child = PasswordChild()

    @MainActor func run(_ request: AdminRequest) async throws {
        guard !Self.isOpen else { throw HelperError.cancelled }     // never two at once
        let after = Self.around?()
        Self.isOpen = true
        defer { Self.isOpen = false; after?() }
        // Without the second Yawn it works too, but this one stands still meanwhile.
        let number = await child.ask(request.job) ?? Self.executeHere(request.source)
        if number != 0 { throw Self.error(for: number) }
    }

    static func source(_ script: String, explaining: String?) -> String {
        "do shell script \(quoted(script))" + (explaining.map { " with prompt \(quoted($0)) with administrator privileges" } ?? "")
    }

    @MainActor private static func executeHere(_ source: String) -> Int {
        standsStill = true
        defer { standsStill = false }
        return execute(source)
    }

    /// AppleScript's number for what went wrong, or 0.
    @MainActor static func execute(_ source: String) -> Int {
        guard let script = NSAppleScript(source: source) else { return -1 }
        var problem: NSDictionary?
        withoutEnvironment { _ = script.executeAndReturnError(&problem) }
        return problem.map { $0[NSAppleScript.errorNumber] as? Int ?? -1 } ?? 0
    }

    static func error(for code: Int) -> HelperError {
        switch code {
        // The user pressed Cancel, or macOS stopped asking after some wrong passwords.
        case -128, -60005: .cancelled
        case 10: .unsafeFolder
        case 11: .wrongHelper
        case 12: .macOSRefused
        case 13: .sleepStillOff
        case 14: .diskFull
        case 15: .notStopped
        default: .failed(code)
        }
    }

    /// AppleScript runs the script in a shell, which gets this program's environment. Whoever started Yawn chose that
    /// environment, and the shell runs some of it (SHELLOPTS with PS4, exported functions) as commands, before the
    /// script itself can clean up. So the environment is empty while the script runs.
    @MainActor private static func withoutEnvironment(_ body: () -> Void) {
        let environment = _NSGetEnviron()!
        let saved = environment.pointee
        var nothing: [UnsafeMutablePointer<CChar>?] = [nil]
        nothing.withUnsafeMutableBufferPointer {
            environment.pointee = $0.baseAddress
            body()
            environment.pointee = saved
        }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }
}

extension HelperSleepBlocker {
    /// macOS is asking for the password, or the helper is being installed or removed.
    @MainActor public static var isAskingForPassword: Bool { PasswordWindow.isOpen }
    /// The same, but only if Yawn runs the script itself, without a second Yawn. Until that ends,
    /// nothing else runs on the main thread.
    @MainActor public static var standsStill: Bool { PasswordWindow.standsStill }
    /// `work` is called right before macOS asks for the password, whatever the reason. The
    /// closure it returns is called right after.
    @MainActor public static func aroundPassword(_ work: @escaping () -> () -> Void) { PasswordWindow.around = work }
}

/// The scripts that run as root to install or remove the helper. They are fixed text from Yawn's signed code. The one
/// thing taken from outside is the helper file, and that is copied to a root-only folder before its hash is checked.
struct AdminScript {
    /// Tests change these to a temporary folder, their own user and pretend tools.
    var files = RootFiles()
    var group: gid_t = 0
    var helperInApp = HelperWire.appPath + "/Contents/MacOS/YawnHelper"
    var launchctl = "/bin/launchctl", pmset = "/usr/bin/pmset", ioreg = "/usr/sbin/ioreg"

    /// SHA-256 of the signed helper. The build puts it in this program's own signed code, not in a file beside it.
    static let builtInHash: String? = {
        var size: UInt = 0
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let bytes = getsectiondata(header, "__TEXT", "__yawn_helper", &size) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    func install(hash: String) -> String? {
        guard hash.count == 64, hash.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return clean("""
            \(start)
            [ -e "$tools" ] || [ -L "$tools" ] || { mkdir -m 755 "$tools" || exit 14; chown \(owner) "$tools"; }
            only_root "$tools"
            [ -f \(quoted(helperInApp)) ] || exit 11
            \(tidy)
            work=$(mktemp -d "$tools/.yawn.XXXXXXXX") || exit 14
            trap 'rm -rf "$work"' EXIT
            head -c 33554432 \(quoted(helperInApp)) > /dev/null || exit 11
            head -c 33554432 \(quoted(helperInApp)) > "$work/helper" || exit 14
            [ "$(shasum -a 256 < "$work/helper")" = "\(hash)  -" ] || exit 11
            printf '%s\\n' \(quoted(plist)) > "$work/plist" || exit 14
            chown \(owner) "$work/helper" "$work/plist"
            chmod 755 "$work/helper"
            chmod 644 "$work/plist"
            for old in "$helper" "$plist"; do [ -L "$old" ] || [ ! -d "$old" ] || exit 10; done
            stop
            restore_sleep
            mv -fh "$work/helper" "$helper"
            mv -fh "$work/plist" "$plist"
            "$launchctl" bootstrap system "$plist" >/dev/null 2>&1 && exit 0
            stop
            restore_sleep
            rm -f "$helper" "$plist"
            exit 12
            """)
    }

    func remove() -> String {
        clean("""
            \(start)
            if [ -e "$tools" ] || [ -L "$tools" ]; then only_root "$tools"; fi
            stop
            restore_sleep
            rm -f "$helper" "$plist"
            \(tidy)
            rmdir "$tools" 2>/dev/null || :
            """)
    }

    /// What the shell functions do:
    /// - `only_root` refuses links, other owners, folders that others can write to, and access control lists.
    /// - `stop` has launchd stop the helper, which then turns normal sleep back on and deletes its marker file.
    /// - `restore_sleep` does that instead if the marker file is still there.
    /// The installed files are only deleted or replaced after that has worked.
    private var start: String {
        """
        set -eu
        umask 077
        tools=\(quoted(files.toolsFolder)); daemons=\(quoted(files.daemonsFolder))
        helper=\(quoted(files.helper)); plist=\(quoted(files.plist)); marker=\(quoted(files.marker))
        launchctl=\(quoted(launchctl)); pmset=\(quoted(pmset)); ioreg=\(quoted(ioreg))
        only_root() {
          [ -n "$(find "$1" -maxdepth 0 -type d -user \(files.owner) ! -perm +022 ! -acl)" ] || exit 10
        }
        stop() {
          "$launchctl" bootout system/\(HelperWire.installedLabel) >/dev/null 2>&1 || :
          tries=0
          while "$launchctl" print system/\(HelperWire.installedLabel) >/dev/null 2>&1; do
            tries=$((tries + 1)); [ $tries -lt 150 ] || exit 15; sleep 0.1
          done
        }
        restore_sleep() {
          [ -e "$marker" ] || return 0
          "$pmset" -a disablesleep 0 >/dev/null 2>&1 || :
          tries=0
          while ! "$ioreg" -r -d1 -n IOPMrootDomain | grep -q '"SleepDisabled" = No'; do
            tries=$((tries + 1))
            [ $tries -lt 30 ] || { "$launchctl" bootstrap system "$plist" >/dev/null 2>&1 || :; exit 13; }
            sleep 0.1
          done
          rm -f "$marker"
        }
        only_root \(quoted(files.top + "/")); only_root \(quoted(files.top + "/Library")); only_root "$daemons"
        """
    }

    /// Deletes what an interrupted install left in the root-only folder. If one of the
    /// names is a link, only the link is deleted.
    private var tidy: String { #"rm -rf "$tools"/.yawn.???????? || :"# }

    private var owner: String { "\(files.owner):\(group)" }

    /// Nothing from the user's environment reaches a root command.
    private func clean(_ script: String) -> String {
        "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c \(quoted(script))"
    }

    private func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private var plist: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        	<key>Label</key><string>\(HelperWire.installedLabel)</string>
        	<key>ProgramArguments</key><array><string>\(files.helper)</string></array>
        	<key>MachServices</key><dict><key>\(HelperWire.installedLabel)</key><true/></dict>
        	<key>KeepAlive</key><true/>
        	<key>ThrottleInterval</key><integer>5</integer>
        	<key>ExitTimeOut</key><integer>10</integer>
        	<key>AssociatedBundleIdentifiers</key><string>\(HelperWire.appIdentifier)</string>
        </dict>
        </plist>
        """
    }
}
