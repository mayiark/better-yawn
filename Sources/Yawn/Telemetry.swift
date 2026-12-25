import Foundation

/// Everything Yawn ever says about its use: its version, and once per installation that it is the first time. See counter/ for
/// what becomes of it.
struct UsageMessage: Equatable {
    let version: String
    /// The messages of several days can't be added up, because nobody knows which ones came from the same Mac.
    /// But the first messages can.
    var isFirst = false

    /// Nil for anything the server would refuse.
    init?(version: String) {
        guard version.wholeMatch(of: /[0-9]{1,2}\.[0-9]{1,2}\.[0-9]{1,2}/) != nil else { return nil }
        self.version = version
    }

    /// The server only takes exactly these characters.
    var body: Data { Data(#"{"version":"\#(version)"\#(isFirst ? #","first":true"# : "")}"#.utf8) }
}

/// Sends the message over a connection of its own, which ends right after.
final class UsageSender: NSObject, URLSessionTaskDelegate, Sendable {
    private let message: UsageMessage, request: URLRequest

    /// Nil without an address or a proper version. Then nothing is ever sent, and no window mentions it.
    init?(to server: URL?, version: String?) {
        guard let server, let message = UsageMessage(version: version ?? "") else { return nil }
        var request = URLRequest(url: server, timeoutInterval: 20)
        request.httpMethod = "POST"
        // macOS would fill these in with its version, the user's languages and the kind of content.
        request.setValue("Yawn", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        self.message = message; self.request = request
    }

    /// False only if the message was surely not counted: it never left this Mac, or it was one too many just then (429), which
    /// the counter says before it counts. After any other answer, or none, it may have been.
    func send(isFirst: Bool) async -> Bool {
        var message = message, request = request
        message.isFirst = isFirst
        request.httpBody = message.body
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 30
        let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do { return (try await session.data(for: request).1 as? HTTPURLResponse)?.statusCode != 429 } catch let error as URLError { return !Self.neverLeft.contains(error.code) } catch {}
        return true
    }

    private static let neverLeft: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff,
        // The message only goes to somebody with the right certificate, so not to a hotel's sign-in page.
        .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
    ]

    /// Never follows a redirect to another address.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
