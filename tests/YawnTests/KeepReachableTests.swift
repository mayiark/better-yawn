import Foundation
import os
import Testing
import YawnCore
import YawnPower
@testable import Yawn
@testable import YawnLink

/// A minute takes thirty milliseconds.
private final class FastClock: TimeKeeping, @unchecked Sendable {
    var waits: Set<Double> = []
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { waits.insert(seconds); try await Task.sleep(for: .microseconds(seconds * 500)) }
}

private actor Helper {
    var asked: [KeptConnection?] = [], busy = false, overlapped = false, error: (any Error)?
    func keep(_ connection: KeptConnection?) async throws {
        overlapped = overlapped || busy
        busy = true
        try? await Task.sleep(for: .milliseconds(5))
        busy = false
        asked.append(connection)
        if let error { throw error }
    }
    func set(_ new: (any Error)?) { error = new }
}

private actor Heard {
    var all: [PhoneTrouble?] = []
    func hear(_ trouble: PhoneTrouble?) { all.append(trouble) }
    func has(_ trouble: PhoneTrouble?, after count: Int) -> Bool { all.count > count + 1 && all.last == .some(trouble) }
}

private func connection(_ port: UInt16) throws -> KeptConnection {
    try #require(KeptConnection(mac: "10.0.0.2", port: port, server: "104.18.0.1", serverPort: 443))
}

private func until(_ done: () async -> Bool) async -> Bool {
    for _ in 0..<1000 { if await done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
    return false
}

/// A helper that fails must not stop anything.
@Test(arguments: [true, false]) func theHelperHearsAboutEveryConnection(works: Bool) async throws {
    let first = try connection(50_001), second = try connection(50_002)
    let (stream, input) = AsyncStream<PhoneConnection>.makeStream(), helper = Helper(), clock = FastClock()
    await helper.set(works ? nil : CancellationError())
    let task = Task { await keepReachable(stream, clock: clock, isOn: { true }, tell: { _ in }) { try await helper.keep($0) } }
    for quick in [.none, .usable(second), .none, .usable(first)] as [PhoneConnection] { input.yield(quick); try await Task.sleep(for: .milliseconds(1)) }
    #expect(await until { await helper.asked.filter { $0 == first }.count >= 3 }, "it asks again now and then")
    input.yield(.usable(second))
    #expect(await until { await helper.asked.last == second })
    let since = await helper.asked.lastIndex { $0 != second }! + 1
    #expect(await until { await helper.asked.count > since + 3 })
    #expect(await helper.asked[since...].allSatisfy { $0 == second })
    input.yield(.none)
    #expect(await until { await helper.asked.last == .some(nil) })
    let count = await helper.asked.count
    try await Task.sleep(for: .milliseconds(100))
    #expect(await helper.asked.count == count, "nothing to remind it of")
    input.yield(.usable(first))
    #expect(await until { await helper.asked.last == first })
    task.cancel()
    await task.value
    try await Task.sleep(for: .milliseconds(20))
    let end = await helper.asked.count
    try await Task.sleep(for: .milliseconds(100))
    #expect(await helper.asked.count == end)
    #expect(await !helper.overlapped)
    #expect(clock.waits == [works ? 60 : 20], "the lid may close soon after the helper or macOS forgot")
}

@Test func itSaysWhatIsInTheWay() async throws {
    let (stream, input) = AsyncStream<PhoneConnection>.makeStream(), helper = Helper(), heard = Heard(), isOn = OSAllocatedUnfairLock(initialState: true)
    let task = Task { await keepReachable(stream, clock: FastClock(), isOn: { isOn.withLock { $0 } }, tell: { await heard.hear($0) }) { try await helper.keep($0) } }
    func says(_ trouble: PhoneTrouble?, _ what: Comment) async {
        let before = await heard.all.count
        #expect(await until { await heard.has(trouble, after: before) }, what)
    }
    input.yield(.none)
    #expect(await until { await heard.all == [.noServer] })
    input.yield(.unusable)
    #expect(await until { await heard.all == [.noServer, .network] })
    input.yield(.vpnOrCable)
    #expect(await until { await heard.all == [.noServer, .network, .vpnOrCable] })
    input.yield(.usable(try connection(50_001)))
    await says(nil, "it works")
    await helper.set(HelperError.noAnswer)
    await says(.helper, "missing, old or silent")
    await helper.set(HelperError.refused)
    await says(.macOS, "macOS said no")
    await helper.set(HelperError.notOnScreen)
    await says(nil, "another user is on screen, which says nothing about waking")
    await helper.set(nil)
    isOn.withLock { $0 = false }
    await says(.macOS, "switched off in macOS, and the helper can't tell")
    isOn.withLock { $0 = true }
    await says(nil, "switched on again")
    task.cancel()
    await task.value
}

/// The iPhone page and the settings never say it works when macOS can't keep the connection, but ordinary Wi-Fi isn't refused.
@Test func onlyAConnectionThatMacOSCanKeepCounts() throws {
    func live(_ mac: String, port: UInt16 = 443) -> LiveConnection {
        LiveConnection(mac: .init(address: mac, port: 50_001), server: .init(address: mac.contains(":") ? "2001:db8::2" : "104.18.0.1", port: port))
    }
    var asked: [String] = []
    func made(_ live: LiveConnection?, canKeep: Bool, isWithoutWiFi: Bool) -> PhoneConnection {
        PhoneConnection(live, canKeep: { asked.append($0); return canKeep }, isWithoutWiFi: { _ in isWithoutWiFi })
    }
    #expect(made(nil, canKeep: true, isWithoutWiFi: true) == .none)
    #expect(made(live("2001:db8::1"), canKeep: true, isWithoutWiFi: false) == .unusable, "only IPv6 on this Wi-Fi")
    #expect(made(live("2001:db8::1"), canKeep: true, isWithoutWiFi: true) == .vpnOrCable, "IPv6 through a VPN")
    #expect(asked == [])
    #expect(made(live("10.0.0.2"), canKeep: true, isWithoutWiFi: false) == .usable(try connection(50_001)))
    #expect(made(live("10.0.0.2"), canKeep: true, isWithoutWiFi: true) == .usable(try connection(50_001)), "a cable that can do it")
    #expect(made(live("10.0.0.2"), canKeep: false, isWithoutWiFi: true) == .vpnOrCable)
    #expect(made(live("10.0.0.2"), canKeep: false, isWithoutWiFi: false) == .unusable, "Wi-Fi that can't do it")
    #expect(asked == Array(repeating: "10.0.0.2", count: 4))
}

/// These lines may end up in a public report. The helper is asked every 20 seconds while it fails, and the same line each time
/// would push out everything else.
@Test func theLogSaysOnceWhetherTheConnectionIsKept() async throws {
    let (stream, input) = AsyncStream<PhoneConnection>.makeStream(), helper = Helper(), isOn = OSAllocatedUnfairLock(initialState: true)
    let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    let task = Task {
        await keepReachable(stream, clock: FastClock(), isOn: { isOn.withLock { $0 } }, log: { line in lines.withLock { $0.append(line) } },
                            tell: { _ in }) { try await helper.keep($0) }
    }
    func after(_ count: Int = 3) async {
        let before = await helper.asked.count
        #expect(await until { await helper.asked.count >= before + count })
    }
    input.yield(.usable(try connection(50_001)))
    await after()
    await helper.set(HelperError.noAnswer)
    await after()
    await helper.set(nil)
    isOn.withLock { $0 = false }
    await after()
    input.yield(.vpnOrCable)
    await after(1)
    input.yield(.unusable)
    await after(1)
    input.yield(.none)
    await after(1)
    await helper.set(CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Volumes/anna"]))
    isOn.withLock { $0 = true }
    input.yield(.usable(try connection(50_001)))
    await after()
    task.cancel()
    #expect(lines.withLock { $0 } == ["kept in sleep", "helper: noAnswer", "not kept in sleep: macOS", "not kept in sleep: VPN or cable",
                                      "not kept in sleep: this network", "helper: error"])
}
