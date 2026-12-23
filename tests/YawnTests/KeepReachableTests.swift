import Foundation
import Testing
import YawnCore
import YawnPower
@testable import Yawn

/// A minute takes thirty milliseconds.
private final class FastClock: TimeKeeping, @unchecked Sendable {
    var waits: Set<Double> = []
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { waits.insert(seconds); try await Task.sleep(for: .microseconds(seconds * 500)) }
}

private actor Helper {
    var asked: [KeptConnection?] = [], busy = false, overlapped = false
    func keep(_ connection: KeptConnection?) async throws {
        overlapped = overlapped || busy
        busy = true
        try? await Task.sleep(for: .milliseconds(5))
        busy = false
        asked.append(connection)
        throw CancellationError()       // a helper that fails must not stop anything
    }
}

@Test func theHelperHearsAboutEveryConnection() async throws {
    let first = try #require(KeptConnection(mac: "10.0.0.2", port: 50_001, server: "104.18.0.1", serverPort: 443))
    let second = try #require(KeptConnection(mac: "10.0.0.2", port: 50_002, server: "104.18.0.1", serverPort: 443))
    let (stream, input) = AsyncStream<KeptConnection?>.makeStream(), helper = Helper(), clock = FastClock()
    let task = Task { await keepReachable(stream, clock: clock) { try await helper.keep($0) } }
    func until(_ done: ([KeptConnection?]) -> Bool) async -> Bool {
        for _ in 0..<1000 { if done(await helper.asked) { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    for quick in [nil, second, nil, first] { input.yield(quick); try await Task.sleep(for: .milliseconds(1)) }
    #expect(await until { $0.filter { $0 == first }.count >= 3 }, "it asks again now and then")
    input.yield(second)
    #expect(await until { $0.last == second })
    let since = await helper.asked.lastIndex { $0 != second }! + 1
    #expect(await until { $0.count > since + 3 })
    #expect(await helper.asked[since...].allSatisfy { $0 == second })
    input.yield(nil)
    #expect(await until { $0.last == .some(nil) })
    let count = await helper.asked.count
    try await Task.sleep(for: .milliseconds(100))
    #expect(await helper.asked.count == count, "nothing to remind it of")
    input.yield(first)
    #expect(await until { $0.last == first })
    task.cancel()
    await task.value
    try await Task.sleep(for: .milliseconds(20))
    let end = await helper.asked.count
    try await Task.sleep(for: .milliseconds(100))
    #expect(await helper.asked.count == end)
    #expect(await !helper.overlapped)
    #expect(clock.waits == [60], "the lid may close soon after the helper or macOS forgot")
}
