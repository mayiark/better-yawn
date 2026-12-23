import Foundation

/// Everything Yawn ever says about its use: this Mac's model and Yawn's version, and once per installation that it is the
/// first time. See counter/ for what becomes of it.
struct UsageMessage: Equatable {
    let model, version: String
    /// The days can't be added up, because nobody knows which Macs were the same. Adding up only the first messages works.
    var isFirst = false

    /// Nil for anything the server would refuse, such as a virtual Mac.
    init?(model: String, version: String) {
        guard model.wholeMatch(of: /(Mac|MacBookAir|MacBookPro|Macmini|iMac)[0-9]{1,2},[0-9]{1,2}/) != nil,
              version.wholeMatch(of: /[0-9]{1,2}\.[0-9]{1,2}\.[0-9]{1,2}/) != nil else { return nil }
        self.model = model; self.version = version
    }

    /// The server only takes exactly these characters.
    var body: Data { Data(#"{"model":"\#(model)","version":"\#(version)"\#(isFirst ? #","first":true"# : "")}"#.utf8) }

    /// Like "Mac16,1". Everyone with the same MacBook has the same one.
    static var thisMac: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var name = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &name, &size, nil, 0) == 0 else { return "" }
        return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

/// Sends the message over a connection of its own, which ends right after.
final class UsageSender: NSObject, URLSessionTaskDelegate, Sendable {
    private let message: UsageMessage, request: URLRequest

    /// Nil without an address. Then nothing is ever sent, and nothing on the screens mentions it.
    init?(to server: URL?, model: String = UsageMessage.thisMac, version: String?) {
        guard let server, let message = UsageMessage(model: model, version: version ?? "") else { return nil }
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
    ]

    /// Never on to another server.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
