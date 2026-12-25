import AppKit
import YawnCore

/// Gives a file to macOS's own AirDrop window, where the user clicks their iPhone. That window also says what is in the way,
/// for example Bluetooth.
@MainActor final class AirDrop: NSObject, NSSharingServiceDelegate {
    private let find: () -> NSSharingService?
    private var service: NSSharingService?      // to tell its answers from those of an older window
    private var waiting: (id: UUID, done: CheckedContinuation<PhoneSending, Never>)?

    init(_ find: @escaping () -> NSSharingService? = { NSSharingService(named: .sendViaAirDrop) }) { self.find = find }

    /// Returns once that window is closed, or the task is cancelled. The file has to stay until then.
    func send(_ file: URL) async -> PhoneSending {
        end(.closed)        // an older window that never said how it ended
        guard let service = find(), service.canPerform(withItems: [file]) else { return .notPossible }
        self.service = service
        service.delegate = self
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                waiting = (id, $0)
                service.perform(withItems: [file])
            }
        } onCancel: {
            Task { @MainActor in if self.waiting?.id == id { self.end(.closed) } }
        }
    }

    /// macOS 27 says this once the user clicks Done, not when the file has arrived.
    func sharingService(_ service: NSSharingService, didShareItems items: [Any]) { if service === self.service { end(.sent) } }
    func sharingService(_ service: NSSharingService, didFailToShareItems items: [Any], error: any Error) { if service === self.service { end(.closed) } }

    private func end(_ how: PhoneSending) {
        let done = waiting?.done
        (waiting, service) = (nil, nil)
        done?.resume(returning: how)
    }
}
