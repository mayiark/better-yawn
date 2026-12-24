import AppKit
import Testing
import YawnCore
@testable import Yawn

/// Stands in for macOS's AirDrop. Nothing is sent and no window opens: it only counts how often it was asked.
@MainActor private final class Pretend {
    var began = 0, isPossible = true
    private(set) var services: [NSSharingService] = []

    func make() -> NSSharingService? {
        guard isPossible else { return nil }
        let new = NSSharingService(title: "Pretend", image: NSImage(), alternateImage: nil) { [weak self] in self?.began += 1 }
        services.append(new)
        return new
    }
    func says(_ how: PhoneSending, _ place: Int) {
        let service = services[place], delegate = service.delegate
        if how == .sent { delegate?.sharingService?(service, didShareItems: []) } else {
            delegate?.sharingService?(service, didFailToShareItems: [], error: CocoaError(.userCancelled))
        }
    }
}

@MainActor struct AirDropTests {
    private let pretend = Pretend(), airDrop: AirDrop, file = URL(filePath: "/dev/null")
    init() { airDrop = AirDrop { [pretend] in pretend.make() } }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }

    @Test(arguments: [PhoneSending.sent, .closed]) func itEndsWithTheWindow(how: PhoneSending) async {
        var ended = false
        let sending = Task { defer { ended = true }; return await airDrop.send(file) }
        #expect(await until { pretend.began == 1 })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!ended)
        pretend.says(how, 0)
        #expect(await sending.value == how)
        pretend.says(.closed, 0)        // macOS says something twice
    }

    @Test func withoutAirDropItSaysSo() async {
        pretend.isPossible = false
        #expect(await airDrop.send(file) == .notPossible)
    }

    @Test func leavingThePageEndsIt() async {
        let sending = Task { await airDrop.send(file) }
        #expect(await until { pretend.began == 1 })
        sending.cancel()
        #expect(await sending.value == .closed)
        let early = Task { await airDrop.send(file) }
        early.cancel()
        #expect(await early.value == .closed)
    }

    /// The first window is still open and says something once there is a second one. Or the user left the page and came right back.
    @Test(arguments: [false, true]) func anOlderWindowSaysNothingAboutTheNewOne(leaves: Bool) async {
        let first = Task { await airDrop.send(file) }
        #expect(await until { pretend.began == 1 })
        var ended = false
        let second = Task { defer { ended = true }; return await airDrop.send(file) }
        if leaves { first.cancel() }
        #expect(await until { pretend.began == 2 })
        #expect(await first.value == .closed)
        pretend.says(.sent, 0)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!ended)
        pretend.says(.sent, 1)
        #expect(await second.value == .sent)
    }
}
