import CryptoKit
import Foundation
import Testing
@testable import YawnPower

/// Runs the real install and remove scripts, but in a temporary folder, as the current user, with pretend launchctl,
/// pmset and ioreg. Nothing here is root, shows a window or touches the Mac's own folders.
@Suite struct AdminScriptTests {
    private let top: String
    private let script: AdminScript
    private let hash: String
    private var files: YawnPower.RootFiles { script.files }

    init() throws {
        top = NSTemporaryDirectory() + "yawn-test-" + UUID().uuidString
        for folder in ["/Library/LaunchDaemons", "/private/var/db", "/fake", "/it's an app"] {
            try FileManager.default.createDirectory(atPath: top + folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        }
        var script = AdminScript()
        script.files = YawnPower.RootFiles(top: top, owner: getuid())
        script.group = getgid()
        script.helperInApp = top + "/it's an app/YawnHelper"
        script.launchctl = top + "/fake/launchctl"; script.pmset = top + "/fake/pmset"; script.ioreg = top + "/fake/ioreg"
        self.script = script
        let helper = Data("pretend helper".utf8)
        hash = SHA256.hash(data: helper).map { String(format: "%02x", $0) }.joined()
        try helper.write(to: URL(fileURLWithPath: script.helperInApp))

        let state = top + "/fake", marker = script.files.marker
        try tool("launchctl", """
            echo "$1" >> '\(state)/calls'
            case $1 in
              bootstrap) [ ! -e '\(state)/refuse' ] && [ ! -e '\(state)/loaded' ] && touch '\(state)/loaded' ;;
              bootout) if [ -e '\(state)/slow' ]; then touch '\(state)/ending'; else rm -f '\(state)/loaded'; fi; [ -e '\(state)/killed' ] || rm -f '\(marker)' '\(state)/disabled' ;;
              print)
                if [ -e '\(state)/ending' ]; then
                  echo x >> '\(state)/ending'; [ $(wc -l < '\(state)/ending') -lt 3 ] || rm -f '\(state)/ending' '\(state)/loaded'
                fi
                [ -e '\(state)/loaded' ] ;;
            esac
            """)
        try tool("pmset", "echo \"$*\" >> '\(state)/calls'; [ -e '\(state)/stuck' ] || rm -f '\(state)/disabled'")
        try tool("ioreg", "[ -e '\(state)/disabled' ] && echo '\"SleepDisabled\" = Yes' || echo '\"SleepDisabled\" = No'")
    }

    private func tool(_ name: String, _ body: String) throws {
        try "#!/bin/sh\n\(body)\n".write(toFile: "\(top)/fake/\(name)", atomically: true, encoding: .utf8)
        chmod("\(top)/fake/\(name)", 0o755)
    }
    private func set(_ name: String) { FileManager.default.createFile(atPath: "\(top)/fake/\(name)", contents: nil) }
    private var calls: [String] {
        ((try? String(contentsOfFile: top + "/fake/calls", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    private func run(_ text: String?, environment: [String: String] = [:]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(text)]
        process.environment = environment
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    private func clean() { try? FileManager.default.removeItem(atPath: top) }

    @Test func installsExactlyTwoRootOnlyFiles() throws {
        defer { clean() }
        #expect(!files.areIntact())
        #expect(try run(script.install(hash: hash)) == 0)
        #expect(files.areIntact())
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.toolsFolder) == [HelperWire.installedLabel])
        #expect(try String(contentsOfFile: files.helper, encoding: .utf8) == "pretend helper")
        let plist = try #require(NSDictionary(contentsOfFile: files.plist))
        #expect(plist["Label"] as? String == HelperWire.installedLabel)
        #expect(plist["ProgramArguments"] as? [String] == [files.helper])
        #expect(plist["KeepAlive"] as? Bool == true)
        for (path, mode) in [(files.helper, 0o755), (files.plist, 0o644), (files.toolsFolder, 0o755)] {
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == mode)
        }
        #expect(calls.last == "bootstrap")
    }

    @Test func installingAgainReplacesTheOldOne() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        try "old".write(toFile: files.helper, atomically: false, encoding: .utf8)
        #expect(try run(script.install(hash: hash)) == 0)
        #expect(try String(contentsOfFile: files.helper, encoding: .utf8) == "pretend helper")
        #expect(files.areIntact())
    }

    /// Downloading Yawn again wouldn't help then. No file may get longer here, which is what a full disk looks like to the script.
    @Test func aFullDiskIsNotTheHelpersFault() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        try "old".write(toFile: files.helper, atomically: false, encoding: .utf8)
        #expect(try run("trap '' XFSZ; ulimit -f 0; " + #require(script.install(hash: hash))) == 14)
        #expect(try String(contentsOfFile: files.helper, encoding: .utf8) == "old", "the one that works stays")
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.toolsFolder) == [HelperWire.installedLabel])
        #expect(calls.last == "bootstrap", "it isn't stopped")
    }

    /// launchd may answer before the old one is gone, and doesn't take a second one until then.
    @Test func anUpdateWaitsUntilTheOldHelperIsGone() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        set("slow")
        #expect(try run(script.install(hash: hash)) == 0)
        #expect(files.areIntact() && calls.suffix(5) == ["bootout", "print", "print", "print", "bootstrap"])
    }

    @Test(arguments: ["changed", "link", "missing"])
    func anyOtherHelperIsRefused(how: String) throws {
        defer { clean() }
        if how == "changed" { try "evil".write(toFile: script.helperInApp, atomically: true, encoding: .utf8) }
        if how != "changed" { unlink(script.helperInApp) }
        if how == "link" { symlink("/etc/hosts", script.helperInApp) }
        #expect(try run(script.install(hash: hash)) == 11)
        #expect(!isPresent(files.helper) && !isPresent(files.plist) && calls.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.toolsFolder).isEmpty)
    }

    /// The file in Yawn.app may change between any two lines of the script. What gets installed must be the one that was
    /// checked.
    @Test(arguments: [("right", "evil"), ("evil", "right"), ("right", "link"), ("link", "right")])
    func aHelperExchangedBetweenAnyTwoStepsNeverGetsIn(before: String, after: String) throws {
        defer { clean() }
        try tool("exchange", """
            rm -f "\(script.helperInApp)"
            case $1 in
              right) printf 'pretend helper' > "\(script.helperInApp)" ;;
              evil) printf 'evil' > "\(script.helperInApp)" ;;
              link) ln -s /etc/hosts "\(script.helperInApp)" ;;
            esac
            """)
        let lines = try #require(script.install(hash: hash)).components(separatedBy: "\n")
        let first = try #require(lines.firstIndex { $0.hasPrefix("[ -f ") }), last = try #require(lines.firstIndex { $0.contains("bootstrap system") && $0.contains("exit 0") })
        var results: [Int32] = []
        for step in first...last where !lines[step].hasPrefix("<") && !lines[step].hasPrefix("\t") {      // not inside the launchd file's text
            #expect(try run("'\(top)/fake/exchange' \(before)") == 0)
            var changed = lines
            changed.insert("\(top)/fake/exchange \(after)", at: step)
            let result = try run(changed.joined(separator: "\n"))
            results.append(result)
            if result == 0 {
                #expect(try String(contentsOfFile: files.helper, encoding: .utf8) == "pretend helper", "exchanged before: \(lines[step])")
                #expect(files.areIntact())
                #expect(try run(script.remove()) == 0)
            } else {
                #expect(result == 11 && !isPresent(files.helper) && !isPresent(files.plist), "exchanged before: \(lines[step])")
            }
            #expect(try !isPresent(files.toolsFolder) || FileManager.default.contentsOfDirectory(atPath: files.toolsFolder).isEmpty, "nothing is left over")
        }
        #expect(results.count > 10 && Set(results) == [0, 11], "both have to happen, or this tests nothing: \(results)")
    }

    @Test(arguments: ["link", "writable", "access list", "owner"], ["/Library/PrivilegedHelperTools", "/Library/LaunchDaemons", "/Library"])
    func unsafeFoldersAreRefused(how: String, folder: String) throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        var script = script
        let path = top + folder
        switch how {
        case "link":
            #expect(rename(path, top + "/moved") == 0)
            symlink(top + "/moved", path)
        case "writable": chmod(path, 0o775)
        case "access list": #expect(try run("/bin/chmod +a 'everyone allow write' '\(path)'") == 0)
        default: script.files.owner += 1
        }
        #expect(!script.files.areIntact())
        let before = calls
        #expect(try run(script.install(hash: hash)) == 10)
        #expect(try run(script.remove()) == 10)
        #expect(calls == before)
    }

    /// A link to a folder is the tricky one: moving a file there usually puts it into the folder.
    @Test(arguments: [false, true]) func linksInPlaceOfTheFilesAreReplacedNotFollowed(toAFolder: Bool) throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        let folder = top + "/folder", victim = folder + "/victim"
        mkdir(folder, 0o755)
        try "keep me".write(toFile: victim, atomically: true, encoding: .utf8)
        for path in [files.helper, files.plist] { unlink(path); symlink(toAFolder ? folder : victim, path) }
        #expect(!files.areIntact())
        #expect(try run(script.install(hash: hash)) == 0)
        #expect(files.areIntact())
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "keep me")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["victim"])
    }

    @Test func aFileOthersCanChangeIsNotIntact() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        chmod(files.helper, 0o777)
        #expect(!files.areIntact())
    }

    @Test func refusedByLaunchdLeavesNothingBehind() throws {
        defer { clean() }
        set("refuse")
        #expect(try run(script.install(hash: hash)) == 12)
        #expect(!isPresent(files.helper) && !isPresent(files.plist))
    }

    /// macOS doesn't start a helper that is turned off in System Settings. The old one that doesn't stop is another matter.
    @Test func onlyAHelperThatDoesNotStartLeadsToSystemSettings() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        for job in [script.install(hash: hash), script.remove()] {
            set("slow")
            let number = try run(#require(job).replacing("-lt 150", with: "-lt 1"))
            #expect(PasswordWindow.error(for: Int(number)) == .notStopped && isPresent(files.helper))
        }
        let refused = try #require(HelperError.macOSRefused.errorDescription), stays = try #require(HelperError.notStopped.errorDescription)
        #expect(refused.contains("System Settings, under General > Login Items") && !stays.contains("System Settings"))
    }

    @Test func theUsersEnvironmentNeverReachesRootCommands() throws {
        defer { clean() }
        let trap = ["PERL5OPT": "-Mno_such_module", "PATH": top + "/nowhere", "ENV": "/dev/null/x"]
        #expect(try run(script.install(hash: hash), environment: trap) == 0)
    }

    /// An update finds a block the old helper couldn't undo, and then launchd refuses the new helper.
    @Test func refusedUpdateStillPutsSleepBack() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        ["killed", "disabled", "refuse"].forEach(set)
        FileManager.default.createFile(atPath: files.marker, contents: nil)
        #expect(try run(script.install(hash: hash)) == 12)
        #expect(!isPresent(top + "/fake/disabled") && !isPresent(files.marker))
        #expect(!isPresent(files.helper) && !isPresent(files.plist))
    }

    @Test func updateChangesNothingIfSleepCannotBeConfirmed() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        try "old".write(toFile: files.helper, atomically: false, encoding: .utf8)
        ["killed", "disabled", "stuck"].forEach(set)
        FileManager.default.createFile(atPath: files.marker, contents: nil)
        #expect(try run(script.install(hash: hash)) == 13)
        #expect(try String(contentsOfFile: files.helper, encoding: .utf8) == "old")
        #expect(files.areIntact() && isPresent(files.marker) && calls.last == "bootstrap")
    }

    @Test func removingLeavesNoFiles() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        #expect(try run(script.remove()) == 0)
        #expect(!isPresent(files.helper) && !isPresent(files.plist) && !isPresent(files.toolsFolder))
        #expect(!calls.contains { $0.hasPrefix("-a") })     // the helper put sleep back itself
        #expect(try run(script.remove()) == 0)              // safe to repeat
    }

    @Test(arguments: ["install", "remove"]) func whatACutOffInstallLeftIsDeleted(next: String) throws {
        defer { clean() }
        let install = try #require(script.install(hash: hash)), copied = "chmod 644 \"$work/plist\""
        #expect(try run(install.replacing(copied, with: copied + "; kill -9 $$")) != 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: files.toolsFolder)
        #expect(left.count == 1 && left[0].hasPrefix(".yawn."))

        // Nothing of another program goes, and nothing behind a link.
        let others = [files.toolsFolder + "/.yawn.txt", files.toolsFolder + "/com.example.helper", top + "/precious"]
        others.forEach { mkdir($0, 0o755) }
        FileManager.default.createFile(atPath: top + "/precious/file", contents: nil)
        symlink(top + "/precious", files.toolsFolder + "/.yawn.abcdefgh")
        #expect(try run(next == "install" ? install : script.remove()) == 0)
        #expect(!isPresent(files.toolsFolder + "/" + left[0]) && !isPresent(files.toolsFolder + "/.yawn.abcdefgh"))
        #expect(others.allSatisfy(isPresent) && isPresent(top + "/precious/file"))
        #expect(files.areIntact() == (next == "install"))
    }

    // MARK: The helper's own way out

    /// The helper's side of the same files.
    private var own: RootFiles { RootFiles(top: top, owner: getuid()) }

    @Test(arguments: [false, true]) func theHelperDeletesOnlyItsOwnTwoFiles(afterACrash: Bool) throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        let neighbour = files.toolsFolder + "/another.app.helper", target = top + "/precious"
        FileManager.default.createFile(atPath: neighbour, contents: nil)
        FileManager.default.createFile(atPath: target, contents: nil)
        unlink(files.plist)     // half done before a crash, or replaced by a link
        if !afterACrash { symlink(target, files.plist) }
        #expect(own.deleteHelper())
        #expect(!isPresent(files.helper) && !isPresent(files.plist) && isPresent(neighbour) && isPresent(target))
        #expect(own.deleteHelper())
    }

    @Test func theHelperDeletesNothingInAnUnsafeFolder() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        chmod(files.toolsFolder, 0o777)
        #expect(!own.deleteHelper() && isPresent(files.helper) && isPresent(files.plist))
    }

    @Test func onlyAnEmptyPlaceMeansYawnIsGone() throws {
        defer { clean() }
        let folder = top + "/Applications", app = folder + "/Yawn.app"
        #expect(!Leaving.isMissing(app), "no Applications folder at all says nothing")
        mkdir(folder, 0o755)
        #expect(Leaving.isMissing(app))
        symlink("/nowhere", app)
        #expect(!Leaving.isMissing(app))
        unlink(app); mkdir(app, 0o755)
        #expect(!Leaving.isMissing(app))
        rmdir(app)
        chmod(folder, 0)                        // can't look
        #expect(!Leaving.isMissing(app))
        chmod(folder, 0o755)
        #expect(Leaving.isMissing(app))
    }

    @Test func removingPutsSleepBackIfTheHelperCouldNot() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        ["killed", "disabled"].forEach(set)
        FileManager.default.createFile(atPath: files.marker, contents: nil)
        #expect(try run(script.remove()) == 0)
        #expect(calls.contains("-a disablesleep 0"))
        #expect(!isPresent(files.helper) && !isPresent(files.marker))
    }

    @Test func removingStopsIfSleepCannotBeConfirmed() throws {
        defer { clean() }
        #expect(try run(script.install(hash: hash)) == 0)
        ["killed", "disabled", "stuck"].forEach(set)
        FileManager.default.createFile(atPath: files.marker, contents: nil)
        #expect(try run(script.remove()) == 13)
        #expect(files.areIntact() && isPresent(files.marker))
        #expect(calls.last == "bootstrap")                  // the helper is back and keeps trying
    }

    // The next two run in processes of their own, because AppleScript can stop the main thread's run loop later. That would
    // end all tests in the middle, and it would look as if they had passed. 7 is only reached at the end.

    /// The same AppleScript the password window uses, minus the words that show the window.
    @Test func appleScriptCarriesTheScriptUnchanged() async {
        clean()
        await #expect(processExitsWith: .exitCode(7)) {
            try await MainActor.run {
                let one = try AdminScriptTests()
                defer { one.clean() }
                #expect(PasswordWindow.execute(PasswordWindow.source(try #require(one.script.install(hash: one.hash)), explaining: nil)) == 0)
                #expect(one.files.areIntact())
                #expect(PasswordWindow.execute(PasswordWindow.source("exit 10", explaining: nil)) == 10)
                #expect(PasswordWindow.execute("do shell") != 0, "no script at all")
            }
            exit(7)
        }
    }

    /// The shell AppleScript starts would run these as commands before reading a word of the script.
    @Test func theShellNeverSeesTheAppsEnvironment() async {
        clean()
        await #expect(processExitsWith: .exitCode(7)) {
            try await MainActor.run {
                let one = try AdminScriptTests()
                defer { one.clean() }
                let trap = one.top + "/trap", seen = one.top + "/seen"
                let bad = ["SHELLOPTS": "xtrace", "PS4": "$(/usr/bin/touch '\(trap)')", "BASH_ENV": trap, "ENV": trap, "IFS": "/",
                           "BASH_FUNC_true%%": "() { /usr/bin/touch '\(trap)'; }", "DYLD_YAWN_TEST": "x"]
                for (name, value) in bad { setenv(name, value, 1) }
                #expect(PasswordWindow.execute(PasswordWindow.source("true; /usr/bin/env > '\(seen)'", explaining: nil)) == 0)
                #expect(!isPresent(trap))
                let names = try String(contentsOfFile: seen, encoding: .utf8).split(separator: "\n").map { $0.prefix { $0 != "=" } }
                #expect(Set(names).isSubset(of: ["PWD", "SHLVL", "_", "__CF_USER_TEXT_ENCODING"]))
                #expect(getenv("PS4") != nil)                       // the app gets its own back
            }
            exit(7)
        }
    }

    @Test func wrongPasswordsMeanNotNow() {
        for code in [-128, -60005] { #expect(PasswordWindow.error(for: code) == .cancelled) }
        #expect(PasswordWindow.error(for: 10) == .unsafeFolder && PasswordWindow.error(for: 1) == .failed(1))
    }

    @Test func onlyARealHashIsAccepted() {
        defer { clean() }
        for bad in ["", "abc", String(repeating: "A", count: 64), String(repeating: "'", count: 64)] {
            #expect(script.install(hash: bad) == nil)
        }
    }
}

private final class FakeRunner: AdminRunning, @unchecked Sendable {
    var asked: [String] = []
    func run(_ request: AdminRequest) async throws { asked.append(request.explaining ?? "") }
}

@Suite struct AdminInstallerTests {
    private let runner = FakeRunner()

    @Test func neverAsksForAPasswordWithoutAHelperOrOutsideApplications() async {
        await #expect(throws: HelperError.noHelperInApp) {
            try await AdminInstaller(app: HelperWire.appPath, expectedHash: nil, runner: runner).install()
        }
        await #expect(throws: HelperError.wrongPlace) {
            try await AdminInstaller(app: "/tmp/Yawn.app", expectedHash: nil, runner: runner).install()
        }
        #expect(runner.asked.isEmpty)
    }

    @Test func saysPlainlyWhatItInstalls() async throws {
        try await AdminInstaller(app: HelperWire.appPath, expectedHash: String(repeating: "a", count: 64), runner: runner).install()
        #expect(runner.asked.count == 1)
        #expect(runner.asked[0].contains("administrator rights") && runner.asked[0].contains("password again"))
    }
}

/// No test can run the helper's own start, because it needs root. Each of these could go missing there without anybody noticing.
@Test func theHelperStartsWithAllItsSafetyNets() throws {
    let main = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/YawnHelper/main.swift"), encoding: .utf8)
    for (net, why) in [("getuid() == 0, isInstalledHelper()", "only the installed copy runs"),
                       ("alarm(busy ? 10 : 0)", "a helper that hangs is killed, and the next one puts sleep back"),
                       ("rules: .real", "only Yawn may ask"), ("leaving: .real", "it goes once Yawn is gone"),
                       ("exit(server.stop() ? 0 : 1)", "sleep comes back when it is stopped"),
                       ("server.start(listening: RootFiles().areIntact())", "no orders if others can change its files")] {
        #expect(main.contains(net), "\(why)")
    }
}

/// From 6 on every helper knows both levels of heat, so an older one than the next version no longer has to mean "stops at hot".
@Test func onlyTheFirstHelpersStopAtHot() {
    #expect(HelperWire.version == 6, "Take out Coordinator.helperStopsAtHot and SettingsView.oldHelper.")
}

/// People only get asked for their password again when the version goes up, so a changed helper must raise it.
@Test func helperChangesNeedANewVersion() throws {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/YawnHelper")
    var hash = SHA256()
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0.hasSuffix(".swift") }).sorted() {
        for line in try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8).split(separator: "\n")
        where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { hash.update(data: Data(line.utf8)) }
    }
    let now = hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    #expect(HelperWire.version == 6 && now == "8448333e54058005", "The helper changed. After a release, raise HelperWire.version. Then update this line.")
}
