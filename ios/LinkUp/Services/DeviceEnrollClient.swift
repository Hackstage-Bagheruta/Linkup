import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// DEVICE-ENROLL-IOS: the enrollment client — `POST /device/v1/enroll` (docs/ops/ORGANIZER-PLATFORM.md §5.0,
// `server/org/server.mjs`), and the one place that decides whether this install may use the `/device/v1` surface
// at all. Mirrors the Android reference client (`feat/android-device-api` a2e7ed1,
// `deviceapi/DeviceApiClient.kt`) rule for rule, because the two phones talk to the same handler:
//
//  1. The install key is the LOW-6 §5 anonymous report key, and no second key store is introduced here. The key
//     arrives as two closures (`installPublicKey`, `sign`) so this file stays Foundation-only; `AppState` wires
//     them to the existing `AnonymousReportKeyStoring`.
//  2. The bearer IS the install pubkey hex (§5.0 [RULED]). Nothing expires, so nothing can silently 401
//     mid-event, and the persisted "token" is a fact about this install, not a secret.
//  3. Idempotent across launches: the server's own `ON CONFLICT(install_pk) DO UPDATE` makes re-enrolling
//     harmless (it answers the same 201), and this client does not even ask when the stored fact already names
//     the current install key. Enrollments are also bounded to one per `minEnrollIntervalSec`, because the
//     server allows 10 per hour per install key and a refusing key must never become a loop.
//  4. 401 on the device surface = "this install is not enrolled here". ONE enrollment, ONE retry of the same
//     request, then give up (`withSingleReenroll`).
//
// Privacy: the bytes that leave the phone are the pubkey hex, `ts`, the signature, and (on the surface) the
// bearer — the same anonymous key the phone already signs its reports with. No name, no user_id, no coordinate,
// no BLE address.

/// The seam between this client and the socket. `URLSession` in the app; a stub in the pure tests
/// (`tools/ios/device_enroll_pure_tests.sh`), which is how the request bytes are asserted without a server.
protocol DeviceEnrollTransport: AnyObject {
    func send(_ request: URLRequest) async throws -> (Data, URLResponse)
}

/// Same privacy stance as `HeatmapSyncClient` and `AnnouncementsSyncClient`: an ephemeral session with no
/// cookies, no cache and no credentials, and a request timeout short enough to skip a round rather than block one.
final class URLSessionDeviceEnrollTransport: DeviceEnrollTransport {
    private let session: URLSession

    /// - Parameter configuration: test seam, so a `URLProtocol` stub can answer instead of the network.
    init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        // A phone in a crowd loses the network constantly and every round is cheap to skip.
        // `waitsForConnectivity` is an Apple-only setting: swift-corelibs-foundation (the Linux build this file is
        // unit-tested on) exposes it get-only, so the guard is about the SDK, not about behaviour we want on iOS.
        #if os(iOS)
        config.waitsForConnectivity = false
        #endif
        session = URLSession(configuration: config)
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// `POST /device/v1/enroll` plus the enrollment fact it produces (§5.0).
///
/// Everything is on the main actor because every caller is (`AppState` runs the sync round on its 2 s tick);
/// there is one mutable state machine here and it must not be raced by a second tick.
@MainActor
final class DeviceEnroller {
    let baseURL: URL

    private let transport: DeviceEnrollTransport
    /// 32 raw bytes of the install (LOW-6 anonymous report) public key, read per attempt so a key created after
    /// init is still used.
    private let installPublicKey: () -> Data?
    /// Ed25519 over the 56-byte preimage, with that same install key.
    private let sign: (Data) throws -> Data
    private let store: DeviceEnrollmentStoring
    private let clock: () -> UInt64
    private let minEnrollIntervalSec: UInt64

    /// The persisted/enrolled fact for the current install key, nil until the server has confirmed it.
    private(set) var bearer: DeviceEnrollBearer?
    private var lastAttemptAt: UInt64?
    private var lastForcedAt: UInt64?
    private var inFlight = false

    init(
        baseURL: URL,
        transport: DeviceEnrollTransport = URLSessionDeviceEnrollTransport(),
        installPublicKey: @escaping () -> Data?,
        sign: @escaping (Data) throws -> Data,
        store: DeviceEnrollmentStoring,
        clock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970) },
        minEnrollIntervalSec: UInt64 = DeviceEnrollConstants.minEnrollIntervalSec
    ) {
        self.baseURL = baseURL
        self.transport = transport
        self.installPublicKey = installPublicKey
        self.sign = sign
        self.store = store
        self.clock = clock
        self.minEnrollIntervalSec = minEnrollIntervalSec
        self.bearer = store.load()
    }

    /// The bearer the device surface expects: the install pubkey hex (§5.0), or nil before enrollment.
    var bearerHex: String? { bearer?.installPubkeyHex }

    /// `POST /device/v1/enroll` on this build's host.
    var enrollURL: URL {
        baseURL.appendingPathComponent(String(DeviceEnrollConstants.path.dropFirst()))
    }

    /// The current install key as 64 lowercase hex, or nil when no 32-byte key is available.
    func currentInstallPubkeyHex() -> String? {
        guard let key = installPublicKey() else { return nil }
        return DeviceEnrollment.installPubkeyHex(key)
    }

    /// True when the stored fact is about the key this run would enroll (a key reset makes it stale).
    func isEnrolledForCurrentInstallKey() -> Bool {
        guard let bearer, let pubkeyHex = currentInstallPubkeyHex() else { return false }
        return bearer.installPubkeyHex == pubkeyHex
    }

    /// Enrollment is needed before the first poll; this is the call that makes a fresh install work.
    /// - Returns: true when the device surface may now be used.
    @discardableResult
    func ensureEnrolled() async -> Bool {
        guard let pubkeyHex = currentInstallPubkeyHex() else { return false }
        if let bearer {
            if bearer.installPubkeyHex == pubkeyHex { return true }
            // The stored fact is about a different install key (Keychain reset): it says nothing about this one.
            clearEnrollment()
        }
        return await enroll(force: false).isEnrolled
    }

    /// One enrollment attempt.
    ///
    /// - Parameter force: the "the server just 401'd us, so its `devices` row is gone" path. It is allowed even
    ///   right after a success, but never twice inside `minEnrollIntervalSec` — that is the "not in a loop" rule.
    @discardableResult
    func enroll(force: Bool = false) async -> DeviceEnrollOutcome {
        guard !inFlight else { return .throttled }
        guard let installPublicKey = installPublicKey(),
              installPublicKey.count == DeviceEnrollConstants.installPubkeyBytes else {
            return .refused(.noInstallKey)
        }
        let t = clock()
        // Bounded against the most recent attempt of EITHER kind. A 401 that arrives seconds after a successful
        // enrollment cannot be repaired by enrolling again (the same key would earn the same row), so the forced
        // path is bounded too: a genuine "the server lost our row" recovery is delayed at most
        // `minEnrollIntervalSec`, which is the price of never looping on a refusing server.
        let lastAttempt = [lastAttemptAt, force ? lastForcedAt : nil].compactMap { $0 }.max()
        if let lastAttempt, elapsed(since: lastAttempt, now: t) < minEnrollIntervalSec { return .throttled }
        lastAttemptAt = t
        if force { lastForcedAt = t }

        // The body is built from the same masked `ts` the signature covers, so the two can never disagree.
        guard let enrollment = DeviceEnrollRequest(installPublicKey: installPublicKey, ts: t, sign: sign),
              let body = enrollment.jsonBody else {
            return .refused(.badSignature)
        }

        var request = URLRequest(url: enrollURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        // Deliberately no Authorization header: enrollment is the one device route that takes none (§5.0).

        inFlight = true
        let outcome: DeviceEnrollOutcome
        do {
            let (data, response) = try await transport.send(request)
            guard let http = response as? HTTPURLResponse else {
                inFlight = false
                return .refused(.badResponse)
            }
            outcome = DeviceEnrollment.outcome(
                status: http.statusCode,
                body: data,
                expectedPubkeyHex: enrollment.installPubkeyHex
            )
        } catch is URLError {
            outcome = .refused(.offline)
        } catch {
            outcome = .refused(.badResponse)
        }
        inFlight = false

        if let confirmed = outcome.bearer {
            bearer = confirmed
            store.save(confirmed)
        }
        // A refusal does NOT clear a stored fact: `bad_signature`/`ts_out_of_range` say something about this
        // attempt, not about a row the server may still hold (and the bearer would keep working for reads).
        return outcome
    }

    /// One authorized request with the §5.0 401 contract: re-enroll ONCE, retry the same request ONCE, then stop.
    ///
    /// A second 401 means the server no longer knows this install key, so the stored fact is dropped and the next
    /// launch starts clean instead of presenting a bearer that is refused forever.
    ///
    /// The error type stays the caller's (`AnnouncementsSyncError.unauthorized` here), so this helper needs no
    /// knowledge of the surface it is guarding.
    func withSingleReenroll<T>(
        isUnauthorized: (Error) -> Bool,
        _ attempt: () async throws -> T
    ) async throws -> T {
        do {
            return try await attempt()
        } catch {
            guard isUnauthorized(error) else { throw error }
            guard await enroll(force: true).isEnrolled else { throw error }
            do {
                return try await attempt()
            } catch {
                if isUnauthorized(error) { clearEnrollment() }
                throw error
            }
        }
    }

    /// Forgets the enrollment fact (a second 401, a key change, or the user turning the switch off).
    func clearEnrollment() {
        bearer = nil
        store.clear()
    }

    /// Symmetric, so a clock set backwards does not wedge the bound until the phone catches up.
    private func elapsed(since past: UInt64, now: UInt64) -> UInt64 {
        now > past ? now - past : past - now
    }
}
