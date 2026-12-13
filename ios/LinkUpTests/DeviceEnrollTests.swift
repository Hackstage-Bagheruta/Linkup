import Foundation
#if canImport(FoundationNetworking)
// On Linux, URLRequest/HTTPURLResponse live here; on Apple platforms the import does not exist and Foundation
// already has them. Same guard as `Services/DeviceEnrollClient.swift`, which is what lets this file run on a box
// with no Xcode.
import FoundationNetworking
#endif
import XCTest
@testable import LinkUp

/// DEVICE-ENROLL-IOS: `POST /device/v1/enroll` (docs/ops/ORGANIZER-PLATFORM.md §5.0, `server/org/server.mjs`).
///
/// These cases are pure Swift on purpose: Foundation and XCTest only, no CryptoKit, no Security, no UIKit — so
/// `tools/ios/device_enroll_pure_tests.sh` executes every one of them on a Linux box with Swift 6.3.2 and no Xcode
/// (the task that added enrollment had no Mac). The install key and the signature enter the client as closures and
/// the socket enters as `DeviceEnrollTransport`, which is what makes that possible.
///
/// The bytes are pinned to `fixtures/device-enroll-v1.json`, the SAME file `tools/ios/device_enroll_wire.test.mjs`
/// feeds to the repo's own `createOrgServer`. So "the bytes Swift builds" and "the bytes the server accepts" are
/// one artifact, and a drift on either side is red on both.
final class DeviceEnrollTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    private static let stubSig = Data(repeating: 0xAB, count: DeviceEnrollConstants.signatureBytes)

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.device-enroll.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Fixture

    /// `fixtures/device-enroll-v1.json` — found through `#filePath`, so it is the repo file in Xcode and in the
    /// Linux harness alike (the copied sources keep their original path strings).
    private static func fixture() throws -> [String: Any] {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // LinkUpTests/
            .deletingLastPathComponent()   // ios/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("fixtures/device-enroll-v1.json")
        let data = try Data(contentsOf: fixtureURL)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func fixturePubkey() throws -> Data {
        try XCTUnwrap(DeviceEnrollment.data(hex: try XCTUnwrap(Self.fixture()["install_pubkey"] as? String)))
    }

    private func fixtureSigHex() throws -> String {
        try XCTUnwrap(Self.fixture()["sig_hex"] as? String)
    }

    private func fixtureTs() throws -> UInt64 {
        try XCTUnwrap((Self.fixture()["ts"] as? NSNumber)?.uint64Value)
    }

    private func string(_ key: String) throws -> String {
        try XCTUnwrap(Self.fixture()[key] as? String)
    }

    // MARK: - Stubs

    /// Queued answers for the transport, and every request it was given.
    private final class StubTransport: DeviceEnrollTransport {
        struct Reply {
            let status: Int
            let body: String
        }

        private(set) var requests: [URLRequest] = []
        private var replies: [Result<Reply, Error>]

        init(_ replies: [Result<Reply, Error>]) {
            self.replies = replies
        }

        convenience init(status: Int, body: String) {
            self.init([.success(Reply(status: status, body: body))])
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            guard !replies.isEmpty else {
                throw StubError.scriptExhausted
            }
            switch replies.removeFirst() {
            case .success(let reply):
                let http = HTTPURLResponse(
                    url: request.url!,
                    statusCode: reply.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["content-type": "application/json; charset=utf-8"]
                )!
                return (Data(reply.body.utf8), http)
            case .failure(let error):
                throw error
            }
        }

        var bodies: [String] {
            requests.map { $0.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "" }
        }

        var paths: [String] { requests.compactMap { $0.url?.path } }
    }

    private enum StubError: Error, Equatable {
        case unauthorized
        case transport
        case scriptExhausted
    }

    /// A fixed clock so `ts` — and therefore the signed bytes — is deterministic.
    private final class Clock {
        var now: UInt64
        init(_ now: UInt64) { self.now = now }
    }

    @MainActor
    private func makeEnroller(
        transport: StubTransport,
        key: Data,
        clock: Clock = Clock(1_797_100_000),
        store: DeviceEnrollmentStoring? = nil
    ) -> DeviceEnroller {
        DeviceEnroller(
            baseURL: URL(string: "https://org.invalid/")!,
            transport: transport,
            installPublicKey: { key },
            sign: { _ in Self.stubSig },
            store: store ?? UserDefaultsDeviceEnrollmentStore(defaults: defaults),
            clock: { clock.now }
        )
    }

    private static func enrolledBody(pubkeyHex: String) -> String {
        "{\"enrolled\":true,\"install_pubkey\":\"\(pubkeyHex)\",\"device_token\":\"\(pubkeyHex)\",\"token_kind\":\"install_pubkey\"}"
    }

    // MARK: - The RULED preimage (§5.0)

    func testPreimageIsTheRuledFiftySixBytes() throws {
        let pubkey = try fixturePubkey()
        let ts = try fixtureTs()
        let bytes = try XCTUnwrap(DeviceEnrollment.timedSignedBytes(ts: ts, installPublicKey: pubkey))

        XCTAssertEqual(bytes.count, DeviceEnrollConstants.timedPreimageBytes)
        XCTAssertEqual(bytes.count, try XCTUnwrap((Self.fixture()["preimage_len"] as? NSNumber)?.intValue))
        XCTAssertEqual(DeviceEnrollment.hex(bytes), try string("preimage_hex"))
        XCTAssertEqual(String(decoding: bytes.prefix(20), as: UTF8.self), "linkup-org-enroll-v1")
    }

    func testPreimageLaysTheTimestampBigEndianThenThePubkey() throws {
        let pubkey = try fixturePubkey()
        let bytes = try XCTUnwrap(DeviceEnrollment.timedSignedBytes(ts: try fixtureTs(), installPublicKey: pubkey))

        // 1797100000 = 0x6B1D91E0: four bytes, big endian, right after the 20-byte domain.
        XCTAssertEqual(Array(bytes[20..<24]), [0x6B, 0x1D, 0x91, 0xE0])
        XCTAssertEqual(Data(bytes[24..<56]), pubkey)
    }

    func testTimestampIsMaskedToU32InThePreimageAndInTheBody() throws {
        let pubkey = try fixturePubkey()
        let past2106 = UInt64(0x1_0000_0005)
        let bytes = try XCTUnwrap(DeviceEnrollment.timedSignedBytes(ts: past2106, installPublicKey: pubkey))
        XCTAssertEqual(Array(bytes[20..<24]), [0, 0, 0, 5])

        let body = try XCTUnwrap(DeviceEnrollment.data(
            hex: DeviceEnrollment.hex(try XCTUnwrap(DeviceEnrollment.requestBody(
                installPubkeyHex: try XCTUnwrap(DeviceEnrollment.installPubkeyHex(pubkey)),
                ts: past2106,
                sigHex: try fixtureSigHex()
            )))
        ))
        // The JSON `ts` is the same masked value the signature covers, so the two can never disagree.
        XCTAssertTrue(String(decoding: body, as: UTF8.self).hasSuffix("\"ts\":5}"))
    }

    func testPreimageRefusesAKeyThatIsNotThirtyTwoBytes() {
        XCTAssertNil(DeviceEnrollment.timedSignedBytes(ts: 1, installPublicKey: Data(repeating: 7, count: 31)))
        XCTAssertNil(DeviceEnrollment.timedSignedBytes(ts: 1, installPublicKey: Data(repeating: 7, count: 33)))
        XCTAssertNotNil(DeviceEnrollment.timedSignedBytes(ts: 1, installPublicKey: Data(repeating: 7, count: 32)))
    }

    // MARK: - The request body

    func testRequestBytesMatchTheSharedFixture() throws {
        let body = try XCTUnwrap(DeviceEnrollment.requestBody(
            installPubkeyHex: try string("install_pubkey"),
            ts: try fixtureTs(),
            sigHex: try fixtureSigHex()
        ))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), try string("request_body"))
    }

    func testRequestRefusesUppercaseOrShortHex() throws {
        let pubkey = try string("install_pubkey")
        let sig = try fixtureSigHex()
        XCTAssertNotNil(DeviceEnrollment.requestBody(installPubkeyHex: pubkey, ts: 1, sigHex: sig))
        // The server's regexes are [0-9a-f]: uppercase is a different string, not a lenient match.
        XCTAssertNil(DeviceEnrollment.requestBody(installPubkeyHex: pubkey.uppercased(), ts: 1, sigHex: sig))
        XCTAssertNil(DeviceEnrollment.requestBody(installPubkeyHex: pubkey, ts: 1, sigHex: sig.uppercased()))
        XCTAssertNil(DeviceEnrollment.requestBody(installPubkeyHex: String(pubkey.dropLast()), ts: 1, sigHex: sig))
        XCTAssertNil(DeviceEnrollment.requestBody(installPubkeyHex: pubkey, ts: 1, sigHex: String(sig.dropLast())))
    }

    func testSignedRequestCarriesTheInstallPubkeyAndASixtyFourByteSignature() throws {
        let pubkey = try fixturePubkey()
        let request = try XCTUnwrap(DeviceEnrollRequest(installPublicKey: pubkey, ts: 1_797_100_000, sign: { _ in Self.stubSig }))
        XCTAssertEqual(request.installPubkeyHex, DeviceEnrollment.hex(pubkey))
        XCTAssertEqual(request.sigHex, String(repeating: "ab", count: 64))
        XCTAssertEqual(request.signedBytes.count, 56)
        XCTAssertEqual(DeviceEnrollment.hex(request.signedBytes),
                       DeviceEnrollment.hex(try XCTUnwrap(DeviceEnrollment.timedSignedBytes(ts: request.ts, installPublicKey: pubkey))))
    }

    func testSignedRequestRefusesASignatureThatIsNotSixtyFourBytes() throws {
        let pubkey = try fixturePubkey()
        XCTAssertNil(DeviceEnrollRequest(installPublicKey: pubkey, ts: 1, sign: { _ in Data(repeating: 1, count: 63) }))
        XCTAssertNil(DeviceEnrollRequest(installPublicKey: pubkey, ts: 1, sign: { _ in throw StubError.transport }))
    }

    // MARK: - The 201 body

    func testEnroll201BodyIsParsedToTheInstallPubkeyBearer() throws {
        let bearer = try XCTUnwrap(DeviceEnrollment.parseEnrolled(Data(try string("enroll_201_body").utf8)))
        XCTAssertEqual(bearer.installPubkeyHex, try string("install_pubkey"))
        XCTAssertEqual(bearer.tokenKind, "install_pubkey")
        XCTAssertTrue(bearer.isInstallPubkeyBearer)
    }

    func testAnOpaqueTokenAnswerIsNotAnEnrolment() throws {
        // §5.0 [RULED]: a server that mints a secret answers a shape this client must not accept — the bearer it
        // would have to present is a credential this install never stored.
        let opaque = "{\"enrolled\":true,\"install_pubkey\":\"\(try string("install_pubkey"))\","
            + "\"device_token\":\"\(String(repeating: "cd", count: 32))\",\"token\":\"\(String(repeating: "cd", count: 32))\","
            + "\"token_kind\":\"opaque\"}"
        XCTAssertNil(DeviceEnrollment.parseEnrolled(Data(opaque.utf8)))
        let outcome = DeviceEnrollment.outcome(
            status: 201,
            body: Data(opaque.utf8),
            expectedPubkeyHex: try string("install_pubkey")
        )
        XCTAssertEqual(outcome, .refused(.badResponse))
    }

    func testA201NamingAnotherKeyIsRefused() throws {
        let outcome = DeviceEnrollment.outcome(
            status: 201,
            body: Data(Self.enrolledBody(pubkeyHex: String(repeating: "11", count: 32)).utf8),
            expectedPubkeyHex: try string("install_pubkey")
        )
        XCTAssertEqual(outcome, .refused(.badResponse))
    }

    // MARK: - Status mapping (§5.0)

    func testEveryRefusalWordMapsToOneCase() throws {
        let pubkey = try string("install_pubkey")
        func outcome(_ status: Int, _ error: String) -> DeviceEnrollOutcome {
            DeviceEnrollment.outcome(status: status, body: Data("{\"error\":\"\(error)\"}".utf8), expectedPubkeyHex: pubkey)
        }

        XCTAssertEqual(outcome(400, "ts_out_of_range"), .refused(.clockSkew))
        XCTAssertEqual(outcome(400, "invalid_install_pubkey"), .refused(.invalidInstallPubkey))
        XCTAssertEqual(outcome(400, "invalid_signature"), .refused(.badSignature))
        XCTAssertEqual(outcome(401, "bad_signature"), .refused(.badSignature))
        XCTAssertEqual(outcome(429, "rate_limited"), .refused(.rateLimited))
        XCTAssertEqual(outcome(500, "internal"), .refused(.server(status: 500, error: "internal")))
        XCTAssertEqual(outcome(400, "something_new"), .refused(.server(status: 400, error: "something_new")))
        XCTAssertEqual(
            DeviceEnrollment.outcome(status: 201, body: Data(try string("enroll_201_body").utf8), expectedPubkeyHex: pubkey),
            .enrolled(DeviceEnrollBearer(installPubkeyHex: pubkey, tokenKind: "install_pubkey"))
        )
    }

    // MARK: - Consent (§5.0: a switch, not a default the app takes)

    func testConsentGateNeedsBothTheSwitchAndAHost() {
        XCTAssertTrue(DeviceEnrollSettings.isEnabled(registerWithOrganizers: true, isConfigured: true))
        XCTAssertFalse(DeviceEnrollSettings.isEnabled(registerWithOrganizers: false, isConfigured: true))
        XCTAssertFalse(DeviceEnrollSettings.isEnabled(registerWithOrganizers: true, isConfigured: false))
        XCTAssertFalse(DeviceEnrollSettings.isEnabled(registerWithOrganizers: false, isConfigured: false))
    }

    // MARK: - The request on the wire

    @MainActor
    func testEnrollPostsTheSignedBodyWithoutABearer() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let transport = StubTransport(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))
        let enroller = makeEnroller(transport: transport, key: pubkey)

        let outcome = await enroller.enroll()

        XCTAssertEqual(outcome, .enrolled(DeviceEnrollBearer(installPubkeyHex: pubkeyHex, tokenKind: "install_pubkey")))
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/device/v1/enroll")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        // Enrollment is the one device route with no Authorization header (§5.0).
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        // The body is the RULED shape: our pubkey, our ts, our 128-hex signature.
        let body = try XCTUnwrap(transport.bodies.first)
        XCTAssertEqual(body, DeviceEnrollment.requestBody(
            installPubkeyHex: pubkeyHex,
            ts: 1_797_100_000,
            sigHex: String(repeating: "ab", count: 64)
        ).map { String(decoding: $0, as: UTF8.self) })
        XCTAssertEqual(enroller.bearerHex, pubkeyHex)
        XCTAssertTrue(enroller.isEnrolledForCurrentInstallKey())
    }

    @MainActor
    func testEnrollWithoutAnInstallKeySendsNothing() async {
        let transport = StubTransport(status: 201, body: "{}")
        let enroller = makeEnroller(transport: transport, key: Data())
        let outcome = await enroller.enroll()
        XCTAssertEqual(outcome, .refused(.noInstallKey))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    @MainActor
    func testOfflineAnswersOfflineAndStoresNothing() async throws {
        let pubkey = try fixturePubkey()
        let transport = StubTransport([.failure(URLError(.notConnectedToInternet))])
        let enroller = makeEnroller(transport: transport, key: pubkey)
        let outcome = await enroller.enroll()
        XCTAssertEqual(outcome, .refused(.offline))
        XCTAssertNil(enroller.bearerHex)
        XCTAssertNil(UserDefaultsDeviceEnrollmentStore(defaults: defaults).load())
    }

    // MARK: - Idempotent across launches

    @MainActor
    func testASecondLaunchWithTheSameKeyDoesNotEnrollAgain() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let store = UserDefaultsDeviceEnrollmentStore(defaults: defaults)

        let first = StubTransport(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))
        let firstRun = await makeEnroller(transport: first, key: pubkey, store: store).ensureEnrolled()
        XCTAssertTrue(firstRun)
        XCTAssertEqual(first.requests.count, 1)

        // A fresh process, same Keychain key and same UserDefaults: the stored fact is enough, no request at all.
        let second = StubTransport([])
        let relaunched = makeEnroller(transport: second, key: pubkey, store: UserDefaultsDeviceEnrollmentStore(defaults: defaults))
        let secondRun = await relaunched.ensureEnrolled()
        XCTAssertTrue(secondRun)
        XCTAssertTrue(second.requests.isEmpty)
        XCTAssertEqual(relaunched.bearerHex, pubkeyHex)
    }

    @MainActor
    func testStoredBearerForAnotherInstallKeyIsNotTrusted() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        // A Keychain reset gives a new key: the old fact says nothing about it.
        let store = UserDefaultsDeviceEnrollmentStore(defaults: defaults)
        store.save(DeviceEnrollBearer(installPubkeyHex: String(repeating: "22", count: 32), tokenKind: "install_pubkey"))

        let transport = StubTransport(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))
        let enroller = makeEnroller(transport: transport, key: pubkey, store: store)
        let enrolled = await enroller.ensureEnrolled()
        XCTAssertTrue(enrolled)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(store.load()?.installPubkeyHex, pubkeyHex)
    }

    @MainActor
    func testRepeatedEnrollAttemptsAreBounded() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let clock = Clock(1_797_100_000)
        let transport = StubTransport([
            .success(StubTransport.Reply(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))),
            .success(StubTransport.Reply(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))),
        ])
        let enroller = makeEnroller(transport: transport, key: pubkey, clock: clock)

        let first = await enroller.enroll()
        XCTAssertTrue(first.isEnrolled)
        // The server allows 10 enrollments per hour per install key; the client never asks twice a minute.
        let immediate = await enroller.enroll()
        XCTAssertEqual(immediate, .throttled)
        XCTAssertEqual(transport.requests.count, 1)

        clock.now += DeviceEnrollConstants.minEnrollIntervalSec
        let later = await enroller.enroll()
        XCTAssertTrue(later.isEnrolled)
        XCTAssertEqual(transport.requests.count, 2)
    }

    @MainActor
    func testAlreadyEnrolled409IsAcceptedAsEnrolled() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let store = UserDefaultsDeviceEnrollmentStore(defaults: defaults)
        let transport = StubTransport(status: 409, body: "{\"error\":\"already_enrolled\"}")
        let enroller = makeEnroller(transport: transport, key: pubkey, store: store)

        let outcome = await enroller.enroll()
        XCTAssertEqual(outcome, .alreadyEnrolled(DeviceEnrollBearer(installPubkeyHex: pubkeyHex, tokenKind: "")))
        XCTAssertTrue(outcome.isEnrolled)
        XCTAssertEqual(enroller.bearerHex, pubkeyHex)
        XCTAssertEqual(store.load()?.installPubkeyHex, pubkeyHex)

        // ... and the fact is persisted, so the next launch does not ask again.
        let relaunched = makeEnroller(transport: StubTransport([]), key: pubkey, store: UserDefaultsDeviceEnrollmentStore(defaults: defaults))
        let relaunchedEnrolled = await relaunched.ensureEnrolled()
        XCTAssertTrue(relaunchedEnrolled)
    }

    // MARK: - Refusals

    @MainActor
    func testBadSignatureIsReportedAndNotRetriedInARow() async throws {
        let pubkey = try fixturePubkey()
        let transport = StubTransport(status: 401, body: "{\"error\":\"bad_signature\"}")
        let enroller = makeEnroller(transport: transport, key: pubkey)
        let refused = await enroller.enroll()
        XCTAssertEqual(refused, .refused(.badSignature))
        let again = await enroller.enroll()
        XCTAssertEqual(again, .throttled)
        XCTAssertEqual(transport.requests.count, 1)
    }

    @MainActor
    func testClockSkewIsReportedAsSkewNotAsABadSignature() async throws {
        let pubkey = try fixturePubkey()
        let transport = StubTransport(status: 400, body: "{\"error\":\"ts_out_of_range\"}")
        let enroller = makeEnroller(transport: transport, key: pubkey)
        // The server validates `ts` BEFORE the signature (§5.0), so this is the word a wrong preimage gets: it must
        // not be reported as a signature failure, or the diagnosis points at the wrong half of the request.
        let outcome = await enroller.enroll()
        XCTAssertEqual(outcome, .refused(.clockSkew))
    }

    // MARK: - 401 on the surface: one enrollment, one retry (§5.0 / Android parity)

    @MainActor
    func testUnauthorizedReenrollsOnceThenSucceeds() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let clock = Clock(1_797_100_000)
        let transport = StubTransport([
            .success(StubTransport.Reply(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))),
        ])
        let enroller = makeEnroller(transport: transport, key: pubkey, clock: clock)

        var attempts = 0
        let answer = try await enroller.withSingleReenroll(isUnauthorized: { ($0 as? StubError) == .unauthorized }) {
            attempts += 1
            if attempts == 1 { throw StubError.unauthorized }
            return "ok"
        }

        XCTAssertEqual(answer, "ok")
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(transport.requests.count, 1, "exactly one enrollment between the two attempts")
        XCTAssertEqual(enroller.bearerHex, pubkeyHex)
    }

    @MainActor
    func testSecondUnauthorizedGivesUpAndForgetsTheEnrollment() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let clock = Clock(1_797_100_000)
        let transport = StubTransport([
            .success(StubTransport.Reply(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))),
        ])
        let enroller = makeEnroller(transport: transport, key: pubkey, clock: clock)

        do {
            _ = try await enroller.withSingleReenroll(isUnauthorized: { ($0 as? StubError) == .unauthorized }) {
                throw StubError.unauthorized
            }
            XCTFail("a second 401 must not be swallowed")
        } catch {
            XCTAssertEqual(error as? StubError, .unauthorized)
        }
        XCTAssertEqual(transport.requests.count, 1, "one enrollment, one retry, then stop")
        XCTAssertNil(enroller.bearerHex)
        XCTAssertNil(UserDefaultsDeviceEnrollmentStore(defaults: defaults).load())
    }

    @MainActor
    func testReenrollIsNotLoopedWhenTheBoundIsStillOpen() async throws {
        let pubkey = try fixturePubkey()
        let pubkeyHex = try string("install_pubkey")
        let clock = Clock(1_797_100_000)
        let transport = StubTransport(status: 201, body: Self.enrolledBody(pubkeyHex: pubkeyHex))
        let enroller = makeEnroller(transport: transport, key: pubkey, clock: clock)
        let enrolled = await enroller.enroll()
        XCTAssertTrue(enrolled.isEnrolled)

        // One second later the forced path is inside `minEnrollIntervalSec`, so it sends nothing and the caller
        // keeps its 401 instead of hammering a server that refuses this install.
        clock.now += 1
        do {
            _ = try await enroller.withSingleReenroll(isUnauthorized: { ($0 as? StubError) == .unauthorized }) {
                throw StubError.unauthorized
            }
            XCTFail("expected the original 401 to surface")
        } catch {
            XCTAssertEqual(error as? StubError, .unauthorized)
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    @MainActor
    func testANonUnauthorizedErrorIsNotRetried() async throws {
        let pubkey = try fixturePubkey()
        let transport = StubTransport([])
        let enroller = makeEnroller(transport: transport, key: pubkey)
        do {
            _ = try await enroller.withSingleReenroll(isUnauthorized: { ($0 as? StubError) == .unauthorized }) {
                throw StubError.transport
            }
            XCTFail("expected the transport error to surface")
        } catch {
            XCTAssertEqual(error as? StubError, .transport)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - Storage

    func testUserDefaultsStoreRoundTripsAndClears() throws {
        let store = UserDefaultsDeviceEnrollmentStore(defaults: defaults)
        XCTAssertNil(store.load())
        let bearer = DeviceEnrollBearer(installPubkeyHex: try string("install_pubkey"), tokenKind: "install_pubkey")
        store.save(bearer)
        XCTAssertEqual(store.load(), bearer)
        // A corrupt value is not a bearer.
        defaults.set("not-hex", forKey: UserDefaultsDeviceEnrollmentStore.pubkeyKey)
        XCTAssertNil(store.load())
        store.clear()
        XCTAssertNil(store.load())
        XCTAssertNil(defaults.string(forKey: UserDefaultsDeviceEnrollmentStore.kindKey))
    }
}
