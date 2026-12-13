import Foundation
import Network

/// NET-LOC HTTP transport (docs/spec/RADAR-3.md §NET.2): `PUT /loc/{mailbox}` and `GET /loc/{mailbox}` against a
/// blind mailbox. Sends only the opaque mailbox path and the sealed body; no user id, name, cookie, cache or
/// coordinates.
///
/// Opt-in (UPLINK-IOS): the transport is inert unless the user turned "Share my position with friends nearby" on
/// (RADAR-3 §3, **OFF by default**) *and* "Friend location over internet" on (**OFF by default**, Android parity)
/// *and* the build configures a base URL through `CloudBackend` (one host for Debug and Release — no host literal
/// in Swift). `AppState` follows the switches with `setOptedIn(_:)` / `setNetLocationOptIn(_:)`, so turning either
/// off stops all NET traffic immediately.
final class NetLocClient {
    /// Same Info key as every other cloud feature; the value comes from `LINKUP_CLOUD_BASE_URL` in
    /// `ios/project.yml` (see `CloudBackend`).
    static let baseURLInfoKey = CloudBackend.baseURLInfoKey

    let baseURL: URL?

    private let session: URLSession
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = false
    private var optedIn: Bool
    private var netLocationOptIn: Bool
    private var enabled: Bool
    private var monitorStarted = false

    /// - Parameter optedIn: the user privacy switch (RADAR-3 §3). Default false = nothing is sent.
    /// - Parameter netLocationOptIn: "Friend location over internet" (separate consent). Default false = nothing is sent.
    /// - Parameter configuration: test seam, so a `URLProtocol` stub can answer instead of the network.
    init(baseURLString: String?, optedIn: Bool = false, netLocationOptIn: Bool = false,
         configuration: URLSessionConfiguration? = nil) {
        let url = CloudBackend.baseURL(infoValue: baseURLString)
        baseURL = url
        self.optedIn = optedIn
        self.netLocationOptIn = netLocationOptIn
        enabled = CloudBackend.netLocEnabled(shareLocationNearby: optedIn, netLocationOptIn: netLocationOptIn,
                                             baseURL: url)
        let config = configuration ?? URLSessionConfiguration.ephemeral
        // Ephemeral + no cookies + no cache: nothing about a mailbox survives on the phone.
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        // A timeout is a normal outcome (offline, captive portal): no waiting, no retry storm.
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        if enabled {
            monitorStarted = true // an NWPathMonitor can only be started once
            startMonitor()
        }
    }

    deinit {
        monitor.cancel()
    }

    /// The user flipped "Share my position with friends nearby". OFF → no request is built, no GET is sent.
    /// The path monitor is never cancelled (it only observes connectivity and cannot be restarted).
    func setOptedIn(_ value: Bool) {
        lock.lock()
        optedIn = value
        let start = recomputeEnabledLocked()
        lock.unlock()
        if start { startMonitor() }
    }

    /// The user flipped "Friend location over internet". OFF → no request is built, no GET is sent.
    func setNetLocationOptIn(_ value: Bool) {
        lock.lock()
        netLocationOptIn = value
        let start = recomputeEnabledLocked()
        lock.unlock()
        if start { startMonitor() }
    }

    /// Caller holds `lock`. Returns true when the path monitor must be started now.
    private func recomputeEnabledLocked() -> Bool {
        enabled = CloudBackend.netLocEnabled(shareLocationNearby: optedIn, netLocationOptIn: netLocationOptIn,
                                             baseURL: baseURL)
        let start = enabled && !monitorStarted
        monitorStarted = monitorStarted || start
        return start
    }

    /// User opt-in **and** a configured host. False means every `put`/`get` completes at once as a failure.
    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    var isOptedIn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return optedIn
    }

    var isNetLocationOptedIn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return netLocationOptIn
    }

    var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }

    private func startMonitor() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.online = path.status == .satisfied
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "org.linkup.netloc.path"))
    }

    private func request(_ path: String) -> URLRequest? {
        guard isEnabled, NetLoc.isMailboxPath(path), let base = baseURL,
              let url = URL(string: path, relativeTo: base) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 10
        return req
    }

    /// Fire-and-forget PUT; `completion(true)` on 204. Offline / timeout / opted out → `completion(false)`.
    func put(path: String, body: NetLoc.Body, completion: @escaping (Bool) -> Void = { _ in }) {
        guard var req = request(path) else { return completion(false) }
        req.httpMethod = "PUT"
        req.httpBody = body.jsonData()
        session.dataTask(with: req) { _, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode == 204)
        }.resume()
    }

    /// GET; `completion(data)` with the body on 200, nil on 404 / error / opted out.
    func get(path: String, completion: @escaping (Data?) -> Void) {
        guard var req = request(path) else { return completion(nil) }
        req.httpMethod = "GET"
        session.dataTask(with: req) { data, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode == 200 ? data : nil)
        }.resume()
    }
}
