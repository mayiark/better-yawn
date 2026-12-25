import Foundation
import YawnCore

/// A running Claude Code or Codex.
struct AgentProcess: Equatable {
    struct Command: Equatable {
        var pid: pid_t
        /// Seconds the Mac had been awake, like `Moment.awake`, because the clock may be set between a prompt and its command.
        var started: TimeInterval
        /// CPU seconds, open ports and last visible output of the command and everything it started. The CPU seconds
        /// include what already ended, or a script that runs many short programs would look idle.
        var cpu: TimeInterval
        var listens: Bool
        var output: TimeInterval?
        /// Changes when one of them reads or writes a file, or a program it started ends. A copy, a script or a loop that asks
        /// for news does one of these, however little CPU it takes. A program that only looks for changed files does none.
        var steps: UInt64 = 0
        /// Whether one of them has a TCP connection, so it may be sending or receiving something.
        var isConnected = false
    }
    var agent: AgentKind
    var pid: pid_t, parent: pid_t = 0
    var started: TimeInterval
    var cpu: TimeInterval = 0
    var commands: [Command] = []
    /// When Claude Code last drew on its terminal. At work it does so every second, also while the model says nothing.
    /// Nil if it has none, or only prints its answer at the end.
    var drew: TimeInterval?
    /// In Terminal, Codex starts a server in the background that does all the work, and the program in the window only shows
    /// it. But a `worker` does its own: Claude Code, the ChatGPT app's Codex, `codex exec` and `codex --no-daemon`.
    /// `claude remote-control` is a `doorman`: it waits for the phone and starts a program of its own for each chat. So does
    /// `claude daemon`, which stays there after `claude --bg`, and `claude agents` only shows a list of those chats.
    /// All three keep asking for news, which is enough to look like work. Whatever else stays open without a chat only waits
    /// and stays below `busyAgent`, also on slow cores: MCP servers, signing in, the lists of old chats, Codex's servers.
    /// ChatGPT also works in the cloud, and has a `hand` here that runs its commands. No events come from that.
    enum Role { case worker, server, window, doorman, hand }
    var role = Role.worker
    /// Whether it doesn't use the user's settings. Then it tells nothing, however well Yawn is connected.
    var hasOwnSettings = false
}

enum ProcessSnapshot {
    static func now() -> [AgentProcess] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var agents: [AgentProcess] = [], children: [pid_t: [pid_t]] = [:]
        for pid in pids.prefix(Int(max(0, count))) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { continue }
            let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6, parent = pid_t(info.pbi_ppid)
            children[parent, default: []].append(pid)
            let path = path(of: pid)
            if let agent = agent(at: path) {
                agents.append(AgentProcess(agent: agent, pid: pid, parent: parent, started: started, cpu: cpu(of: pid),
                                           drew: agent == .claude ? drew(pid) : nil, role: agent == .codex ? codexRole(pid) : claudeRole(pid),
                                           hasOwnSettings: withArguments(of: pid) { hasOwnSettings(path, in: $0) } ?? false))
            }
        }
        let known = Set(agents.map(\.pid)), now = Clock.read().now.awake
        for i in agents.indices {
            for child in children[agents[i].pid] ?? [] {
                // Both agents start each command in its own login session; MCP servers and helpers stay in the agent's.
                // Under a second old is most likely a hook, not a command.
                guard getsid(child) == child, !known.contains(child), let started = started(child), now - started > 1,
                      // Claude keeps a git file watcher running that looks just like a command.
                      !hasArgument("fsmonitor--daemon", child) else { continue }
                var family = [child], next = 0
                while next < family.count { family += children[family[next]] ?? []; next += 1 }
                agents[i].commands.append(.init(pid: child, started: started, cpu: family.reduce(0) { $0 + cpu(of: $1, withEnded: true) },
                                                listens: family.contains(where: listens), output: family.compactMap(output).max(),
                                                steps: family.reduce(0) { $0 &+ steps(of: $1) }, isConnected: family.contains(where: isConnected)))
            }
        }
        return agents
    }

    /// YawnHook has the same test.
    static func agent(at path: String) -> AgentKind? {
        // The desktop app is "Claude", with a capital. The command line tool's file is named after its version.
        // Installed with npm it is claude.exe, on a Mac too. Nix puts a script in the program's place and renames the program.
        if ["/claude", "/claude.exe", "/.claude-wrapped"].contains(where: path.hasSuffix) || path.contains("/claude/versions/") { return .claude }
        return ["/codex", "/.codex-wrapped"].contains(where: path.hasSuffix) ? .codex : nil
    }

    private static func path(of pid: pid_t) -> String {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        // An update deletes the program's file while it runs. Then only the block still says how it was started.
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : withArguments(of: pid, path(in:)) ?? ""
    }

    /// If in doubt it is a worker, whose work always counts.
    private static func codexRole(_ pid: pid_t) -> AgentProcess.Role { withArguments(of: pid, codexRole(in:)) ?? .worker }

    /// The prompt may contain the same words: `codex "review my code"` is a window.
    static func codexRole(in block: UnsafeRawBufferPointer) -> AgentProcess.Role {
        // The user chooses the names of profiles and folders, so they may be the same as a command.
        func isCodex(_ commands: String...) -> Bool { isCommand(commands, in: block, notAfter: ["-p", "--profile", "-C", "--cd", "--add-dir"]) }
        if isCodex("app-server") { return hasArgument("--listen", in: block) ? .server : .worker }
        if isCodex("exec-server") { return .hand }
        let hasNoServer = hasArgument(in: block) { $1.elementsEqual("--no-daemon".utf8) }
        return hasNoServer || isCodex("exec", "e", "review", "mcp-server") ? .worker : .window      // `e` is short for `exec`
    }

    /// Claude Code has five names for the first. `claude --remote-control` is a normal chat.
    private static func claudeRole(_ pid: pid_t) -> AgentProcess.Role {
        withArguments(of: pid) { block in
            isCommand(["remote-control", "rc", "remote", "sync", "bridge", "daemon", "agents"], in: block) ? .doorman : .worker
        } ?? .worker
    }

    /// Xcode keeps both agents in its own folder, and gives each another one for its settings. Other programs, and scripts,
    /// tell Claude Code to leave the user's settings out.
    static func hasOwnSettings(_ path: String, in block: UnsafeRawBufferPointer) -> Bool {
        var next = false        // `--setting-sources user` and `--setting-sources=user` are the same
        return path.contains("/Xcode/") || hasArgument(in: block) { _, one in
            let name = "--setting-sources", value = next ? one[...] : one.starts(with: (name + "=").utf8) ? one.dropFirst(name.utf8.count + 1) : nil
            next = one.elementsEqual(name.utf8)
            return ["--bare", "--safe-mode"].contains { one.elementsEqual($0.utf8) }
                || value.map { !$0.split(separator: UInt8(ascii: ",")).contains { $0.elementsEqual("user".utf8) } } ?? false
        }
    }

    /// `withEnded` adds the children it waited for until they ended.
    static func cpu(of pid: pid_t, withEnded: Bool = false) -> TimeInterval {
        guard let info = usage(of: pid) else { return 0 }
        return seconds(info.ri_user_time + info.ri_system_time + (withEnded ? info.ri_child_user_time + info.ri_child_system_time : 0))
    }

    /// See `Command.steps`. What macOS still has in memory isn't read from the disk, but the place in the open file moves on.
    static func steps(of pid: pid_t) -> UInt64 {
        let places = files(of: pid).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.reduce(UInt64(0)) { sum, file in
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size,
                  info.pvi.vi_stat.vst_mode & S_IFMT == S_IFREG else { return sum }     // a watcher keeps opening folders
            return sum &+ UInt64(bitPattern: Int64(info.pfi.fi_offset))
        }
        guard let info = usage(of: pid) else { return places }
        return places &+ info.ri_logical_writes &+ info.ri_diskio_bytesread &+ info.ri_child_user_time &+ info.ri_child_system_time
    }

    /// See `Command.started`. Nil if it is gone.
    static func started(_ pid: pid_t) -> TimeInterval? { usage(of: pid).map { seconds($0.ri_proc_start_abstime) } }

    private static func usage(of pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info : nil
    }

    /// From the unit macOS counts in, which stands still during sleep.
    private static func seconds(_ ticks: UInt64) -> TimeInterval {
        var base = mach_timebase_info()
        guard mach_timebase_info(&base) == KERN_SUCCESS else { return 0 }
        return Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
    }

    /// Whether it waits for TCP connections, as a dev server does.
    static func listens(_ pid: pid_t) -> Bool { hasSocket(pid, in: TSI_S_LISTEN) }
    static func isConnected(_ pid: pid_t) -> Bool { hasSocket(pid, in: TSI_S_ESTABLISHED) }

    private static func hasSocket(_ pid: pid_t, in state: Int32) -> Bool {
        files(of: pid).contains { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            return proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size
                && info.psi.soi_kind == Int32(SOCKINFO_TCP) && info.psi.soi_proto.pri_tcp.tcpsi_state == state
        }
    }

    private static func files(of pid: pid_t) -> ArraySlice<proc_fdinfo> {
        let entry = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(max(0, proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))) / entry)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * entry))
        return files.prefix(Int(max(0, used)) / entry)
    }

    /// When it last wrote to the file or terminal its output goes to. Pipes don't say.
    static func output(_ pid: pid_t) -> TimeInterval? { [1, 2].compactMap { written(pid, $0)?.time }.max() }

    private static func written(_ pid: pid_t, _ number: Int32) -> (time: TimeInterval, toTerminal: Bool)? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, number, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        let file = info.pvip.vip_vi.vi_stat
        let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // Everybody shares /dev/null, so its time says nothing.
        let toTerminal = path.hasPrefix("/dev/ttys")
        return toTerminal || mode_t(file.vst_mode) & S_IFMT == S_IFREG ? (TimeInterval(file.vst_mtime), toTerminal) : nil
    }

    /// See `AgentProcess.drew`.
    static func drew(_ pid: pid_t) -> TimeInterval? {
        guard let last = written(pid, 1), last.toTerminal, withArguments(of: pid, onlyPrints) == false else { return nil }
        return last.time
    }

    /// `claude -p`, also as `claude -cp`. If in doubt it does.
    static func onlyPrints(in block: UnsafeRawBufferPointer) -> Bool {
        let dash = UInt8(ascii: "-")
        return hasArgument(in: block) { number, text in
            number > 0 && text.first == dash && (text.starts(with: "--print".utf8) || text.dropFirst().first != dash && text.contains(UInt8(ascii: "p")))
        }
    }

    /// macOS only gives a program's arguments together with its environment, which may hold passwords. So nothing in there
    /// but the path is made into text, and all of it is wiped right after. Nil if the program is gone.
    private static func withArguments<Result>(of pid: pid_t, _ look: (UnsafeRawBufferPointer) -> Result) -> Result? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 8)
        defer { memset_s(block.baseAddress!, block.count, 0, block.count); block.deallocate() }
        guard sysctl(&name, 3, block.baseAddress!, &size, nil, 0) == 0 else { return nil }
        return look(UnsafeRawBufferPointer(rebasing: block.prefix(size)))
    }

    /// Whether one of a program's arguments contains `text`.
    static func hasArgument(_ text: String, _ pid: pid_t) -> Bool { withArguments(of: pid) { hasArgument(text, in: $0) } ?? false }

    /// The program's path, which comes after the number of arguments.
    static func path(in block: UnsafeRawBufferPointer) -> String {
        guard block.count > 4, let end = block[4...].firstIndex(of: 0) else { return "" }
        return String(decoding: block[4..<end], as: UTF8.self)
    }

    /// The block has the number of arguments, the program's path, zeros up to a multiple of 8, the arguments, and then the
    /// environment, which this never gets to. Each text ends with a zero.
    static func hasArgument(_ text: String, in block: UnsafeRawBufferPointer) -> Bool {
        // Much faster than Swift's `contains`. A command can be very long.
        hasArgument(in: block) { memmem($1.baseAddress!, $1.count, text, text.utf8.count) != nil }
    }

    /// Whether the first word after the program's name is one of `names`. Many people have an alias that puts options before
    /// it, as in `claude --model opus agents`. The word right after an option may be its value. After one of `options` it always is.
    static func isCommand(_ names: [String], in block: UnsafeRawBufferPointer, notAfter options: [String] = []) -> Bool {
        var found = false, isAfterOption = false, isValue = false
        _ = hasArgument(in: block) { number, text in
            if number == 0 { return false }
            if isValue { (isValue, isAfterOption) = (false, false); return false }
            found = names.contains { text.elementsEqual($0.utf8) }
            let isOption = text.first == UInt8(ascii: "-"), isLast = found || !isOption && !isAfterOption
            isAfterOption = isOption
            isValue = options.contains { text.elementsEqual($0.utf8) }
            return isLast
        }
        return found
    }

    private static func hasArgument(in block: UnsafeRawBufferPointer, _ isIt: (_ number: Int, UnsafeRawBufferPointer) -> Bool) -> Bool {
        guard block.count > 4, let path = block[4...].firstIndex(of: 0) else { return false }
        var next = 4 + ((path - 4) / 8 + 1) * 8, left = block.loadUnaligned(as: Int32.self), number = 0
        guard next < block.count, block[path..<next].allSatisfy({ $0 == 0 }) else { return false }
        while left > 0, let end = block[next...].firstIndex(of: 0) {
            if isIt(number, UnsafeRawBufferPointer(rebasing: block[next..<end])) { return true }
            next = end + 1; left -= 1; number += 1
        }
        return false
    }
}
