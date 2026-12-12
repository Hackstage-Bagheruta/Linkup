import Foundation
import Network

/// NET-LOC HTTP transport (docs/spec/RADAR-3.md §NET.2): `PUT /loc/{mailbox}` and `GET /loc/{mailbox}` against a
/// blind mailbox. Sends only the opaque mailbox path and the sealed body; no user id, name, cookie, cache or
/// coordinates. OFF unless `NetLoc.netLocEnabled` and a base URL is configured (`LinkUpNetLocBaseURL`, empty by
/// default: the host is the human lead's decision).
final class NetLocClient {
    static let baseURLInfoKey = "LinkUpNetLocBaseURL"

    let baseURL: URL?
    let isEnabled: Bool
    private let session: URLSession
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = false

    init(baseURLString: String?, enabled: Bool = NetLoc.netLocEnabled) {
        let trimmed = baseURLString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = trimmed.isEmpty ? nil : URL(string: trimmed)
        baseURL = url
        isEnabled = enabled && url != nil
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        if isEnabled {
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                self.lock.lock()
                self.online = path.status == .satisfied
                self.lock.unlock()
            }
            monitor.start(queue: DispatchQueue(label: "org.linkup.netloc.path"))
        }
    }

    deinit {
        monitor.cancel()
    }

    var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }

    private func request(_ path: String) -> URLRequest? {
        guard isEnabled, NetLoc.isMailboxPath(path), let base = baseURL,
              let url = URL(string: path, relativeTo: base) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    /// Fire-and-forget PUT; `completion(true)` on 204.
    func put(path: String, body: NetLoc.Body, completion: @escaping (Bool) -> Void = { _ in }) {
        guard var req = request(path) else { return completion(false) }
        req.httpMethod = "PUT"
        req.httpBody = body.jsonData()
        session.dataTask(with: req) { _, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode == 204)
        }.resume()
    }

    /// GET; `completion(data)` with the body on 200, nil on 404 / error.
    func get(path: String, completion: @escaping (Data?) -> Void) {
        guard var req = request(path) else { return completion(nil) }
        req.httpMethod = "GET"
        session.dataTask(with: req) { data, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode == 200 ? data : nil)
        }.resume()
    }
}
