import CryptoKit
import XCTest
@testable import LinkUp

private final class MockAnnouncementNotificationClient: AnnouncementNotificationClient {
    var onOpenAnnouncements: (() -> Void)?
    var status: AnnouncementNotificationAuthStatus
    var grantOnRequest: Bool
    private(set) var requestAuthorizationCallCount = 0
    private(set) var scheduledPayloads: [AnnouncementNotificationPayload] = []

    init(status: AnnouncementNotificationAuthStatus = .authorized, grantOnRequest: Bool = true) {
        self.status = status
        self.grantOnRequest = grantOnRequest
    }

    func fetchAuthorizationStatus(completion: @escaping @Sendable (AnnouncementNotificationAuthStatus) -> Void) {
        completion(status)
    }

    func requestAuthorization(completion: @escaping @Sendable (Bool) -> Void) {
        requestAuthorizationCallCount += 1
        status = grantOnRequest ? .authorized : .denied
        completion(grantOnRequest)
    }

    func schedule(_ payload: AnnouncementNotificationPayload, completion: (@Sendable (Error?) -> Void)?) {
        scheduledPayloads.append(payload)
        completion?(nil)
    }
}

@MainActor
final class AnnouncementsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.announcements.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeAppState(
        notificationClient: MockAnnouncementNotificationClient,
        defaults overrideDefaults: UserDefaults? = nil
    ) -> AppState {
        let targetDefaults = overrideDefaults ?? defaults!
        let state = AppState(
            userDefaults: targetDefaults,
            dedupStorageURL: nil,
            announcementNotificationClient: notificationClient
        )
        // Ensure Demo Organizer Test Key #1 is present in keyStore even if test bundle omits org_keys.json.
        if state.keyStore.key(for: 1) == nil,
           let pk = Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex) {
            try? state.keyStore.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1")
        }
        return state
    }

    private func drainMainActor() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    private func makeSignedAlertBytes(
        text: String,
        createdAt: UInt32,
        ttlSec: UInt16 = 3600,
        keyStore: OrganizerKeyStore,
        tamperSignature: Bool = false
    ) throws -> Data {
        let unlocked = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex,
            in: keyStore
        ).get()
        var frame = try OrganizerAnnouncementSigner.makeSignedAlertFrame(
            text: text,
            ttlSec: ttlSec,
            now: createdAt,
            signingKey: unlocked,
            keyStore: keyStore
        ).get()

        if tamperSignature, var sig = frame.signature {
            sig[0] ^= 0xFF
            frame = LinkUpFrame(
                type: frame.type,
                flags: frame.flags,
                hopCount: frame.hopCount,
                maxHops: frame.maxHops,
                msgId: frame.msgId,
                createdAt: frame.createdAt,
                ttlSec: frame.ttlSec,
                srcId: frame.srcId,
                dstId: frame.dstId,
                hopTrace: frame.hopTrace,
                payload: frame.payload,
                signature: sig
            )
        }
        return try frame.encode()
    }

    // MARK: - 1. Navigation & Route Handling

    func testAnnouncementsNavigationOpenCloseAndNotificationTap() async {
        let mockClient = MockAnnouncementNotificationClient(status: .authorized)
        let appState = makeAppState(notificationClient: mockClient)

        XCTAssertTrue(appState.stagesNavigationPath.isEmpty)

        appState.openAnnouncementsDestination()
        XCTAssertEqual(appState.stagesNavigationPath, [.announcements])

        // Idempotent when already pushed
        appState.openAnnouncementsDestination()
        XCTAssertEqual(appState.stagesNavigationPath, [.announcements])

        appState.closeAnnouncementsDestination()
        XCTAssertTrue(appState.stagesNavigationPath.isEmpty)

        // Notification tap routes back into the dedicated Announcements destination
        mockClient.onOpenAnnouncements?()
        await drainMainActor()
        XCTAssertEqual(appState.stagesNavigationPath, [.announcements])
    }

    // MARK: - 2. Unread/Read State & Persistence

    func testUnreadCountIncrementsClearsOnViewAndPersistsReadState() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .authorized)
        let appState = makeAppState(notificationClient: mockClient)
        let now: UInt32 = 1_750_000_000

        let raw1 = try makeSignedAlertBytes(
            text: "Gate B water refill is open",
            createdAt: now,
            keyStore: appState.keyStore
        )
        let outcome1 = appState.handleIncomingRawFrame(raw1, now: now)
        await drainMainActor()

        XCTAssertNotNil(outcome1.deliveredFrame)
        XCTAssertEqual(appState.organizerAlerts.count, 1)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 1)
        XCTAssertTrue(appState.isAnnouncementUnread(appState.organizerAlerts[0]))

        // Duplicate delivery does not increment unread or notify again
        let dupOutcome = appState.handleIncomingRawFrame(raw1, now: now + 5)
        await drainMainActor()
        XCTAssertEqual(dupOutcome, .drop(.duplicate))
        XCTAssertEqual(appState.organizerAlerts.count, 1)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 1)
        XCTAssertEqual(mockClient.scheduledPayloads.count, 1)

        // Entering Announcements marks all existing alerts read and persists read IDs
        let readAlertId = appState.organizerAlerts[0].id
        appState.setViewingAnnouncements(true)
        await drainMainActor()
        XCTAssertEqual(appState.unreadAnnouncementsCount, 0)
        XCTAssertFalse(appState.isAnnouncementUnread(appState.organizerAlerts[0]))

        // Receiving another alert while already viewing Announcements marks it read immediately
        let raw2 = try makeSignedAlertBytes(
            text: "Main Stage headline starts in 10 min",
            createdAt: now + 10,
            keyStore: appState.keyStore
        )
        _ = appState.handleIncomingRawFrame(raw2, now: now + 10)
        await drainMainActor()
        XCTAssertEqual(appState.organizerAlerts.count, 2)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 0)

        // Leaving Announcements causes subsequent alerts to count as unread again
        appState.setViewingAnnouncements(false)
        let raw3 = try makeSignedAlertBytes(
            text: "Shuttle bus leaves Gate A at 02:00",
            createdAt: now + 20,
            keyStore: appState.keyStore
        )
        _ = appState.handleIncomingRawFrame(raw3, now: now + 20)
        await drainMainActor()
        XCTAssertEqual(appState.unreadAnnouncementsCount, 1)

        // Persisted read set survives re-initialization
        let restarted = makeAppState(notificationClient: mockClient, defaults: defaults)
        XCTAssertTrue(restarted.readAnnouncementIds.contains(readAlertId))
    }

    // MARK: - 3. Signed Valid vs. Expired vs. Bad-Signature Receipt

    func testValidSignedAlertPostsLocalNotificationWhenAuthorized() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .authorized)
        let appState = makeAppState(notificationClient: mockClient)
        let now: UInt32 = 1_750_000_100

        let raw = try makeSignedAlertBytes(
            text: "Medical tent moved behind Sound Tower",
            createdAt: now,
            keyStore: appState.keyStore
        )
        let outcome = appState.handleIncomingRawFrame(raw, now: now)
        await drainMainActor()

        XCTAssertNotNil(outcome.deliveredFrame)
        XCTAssertTrue(outcome.relayed)
        XCTAssertEqual(appState.organizerAlerts.first?.text, "Medical tent moved behind Sound Tower")
        XCTAssertEqual(mockClient.scheduledPayloads.count, 1)
        XCTAssertTrue(mockClient.scheduledPayloads[0].title.contains("Demo Organizer Test Key 1"))
        XCTAssertTrue(mockClient.scheduledPayloads[0].body.contains("Medical tent moved behind Sound Tower"))
    }

    func testExpiredSignedAlertIsDroppedWithoutUnreadOrNotification() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .authorized)
        let appState = makeAppState(notificationClient: mockClient)
        let createdAt: UInt32 = 1_750_000_000
        let ttl: UInt16 = 60
        let expiredNow = createdAt + UInt32(ttl) + UInt32(BLEConstants.clockSkewSec) + 5

        let raw = try makeSignedAlertBytes(
            text: "Expired storm alert",
            createdAt: createdAt,
            ttlSec: ttl,
            keyStore: appState.keyStore
        )
        let outcome = appState.handleIncomingRawFrame(raw, now: expiredNow)
        await drainMainActor()

        XCTAssertEqual(outcome, .drop(.expired))
        XCTAssertTrue(appState.organizerAlerts.isEmpty)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 0)
        XCTAssertTrue(mockClient.scheduledPayloads.isEmpty)
    }

    func testBadSignatureAlertIsDroppedWithoutUnreadOrNotification() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .authorized)
        let appState = makeAppState(notificationClient: mockClient)
        let now: UInt32 = 1_750_000_200

        let raw = try makeSignedAlertBytes(
            text: "Forged organizer alert",
            createdAt: now,
            keyStore: appState.keyStore,
            tamperSignature: true
        )
        let outcome = appState.handleIncomingRawFrame(raw, now: now)
        await drainMainActor()

        XCTAssertEqual(outcome, .drop(.badSignature))
        XCTAssertTrue(appState.organizerAlerts.isEmpty)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 0)
        XCTAssertTrue(mockClient.scheduledPayloads.isEmpty)
    }

    // MARK: - 4. Key-Gated Organizer Compose & End-to-End Verification

    func testOrganizerComposeIsKeyGatedAndSignsVerifiableBroadcast() async throws {
        let senderClient = MockAnnouncementNotificationClient(status: .authorized)
        let sender = makeAppState(notificationClient: senderClient)
        let now: UInt32 = 1_750_000_300

        // Blocked while locked
        XCTAssertFalse(sender.hasOrganizerSigningKey)
        XCTAssertEqual(
            sender.sendOrganizerAnnouncement(text: "Blocked alert", now: now),
            .failure(.composeLocked)
        )
        XCTAssertTrue(sender.organizerAlerts.isEmpty)
        XCTAssertEqual(sender.relayEngine.queuedCount, 0)

        // Malformed seed rejected
        XCTAssertEqual(
            sender.unlockOrganizerSigningKey(seedHex: "not-hex"),
            .failure(.invalidSeedFormat)
        )
        XCTAssertFalse(sender.hasOrganizerSigningKey)

        // Valid 32-byte seed whose public key is NOT in org_keys rejected
        let randomSeedHex = Curve25519.Signing.PrivateKey().rawRepresentation.hexString
        XCTAssertEqual(
            sender.unlockOrganizerSigningKey(seedHex: randomSeedHex),
            .failure(.untrustedSigningKey)
        )
        XCTAssertFalse(sender.hasOrganizerSigningKey)

        // Trusted Demo Organizer Test Key #1 unlocks compose
        let unlockResult = sender.unlockOrganizerSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex
        )
        guard case let .success(unlocked) = unlockResult else {
            return XCTFail("Expected Demo Test Key #1 unlock to succeed, got \(unlockResult)")
        }
        XCTAssertEqual(unlocked.keyId, 1)
        XCTAssertTrue(sender.hasOrganizerSigningKey)

        // Empty and oversized alerts rejected
        XCTAssertEqual(
            sender.sendOrganizerAnnouncement(text: "   ", now: now),
            .failure(.emptyMessage)
        )
        let tooLong = String(repeating: "A", count: BLEConstants.maxBcastAlertBodySize + 1)
        if case .failure(.messageTooLong) = sender.sendOrganizerAnnouncement(text: tooLong, now: now) {
            // Expected
        } else {
            XCTFail("Expected messageTooLong error")
        }

        // Valid announcement signs, queues for BLE relay, marks read locally, and verifies on a peer
        let sendResult = sender.sendOrganizerAnnouncement(
            text: "Main Stage surprise guest at 23:00!",
            ttlSec: 3600,
            now: now
        )
        let frame = try sendResult.get()
        XCTAssertEqual(sender.organizerAlerts.count, 1)
        XCTAssertEqual(sender.unreadAnnouncementsCount, 0)
        XCTAssertEqual(sender.relayEngine.queuedCount, 1)
        XCTAssertTrue(senderClient.scheduledPayloads.isEmpty)

        // End-to-end verification on a second attendee device
        let peerDefaults = UserDefaults(suiteName: "linkup.tests.announcements.peer.\(UUID().uuidString)")!
        defer { peerDefaults.removePersistentDomain(forName: peerDefaults.description) }
        let peerClient = MockAnnouncementNotificationClient(status: .authorized)
        let receiver = makeAppState(notificationClient: peerClient, defaults: peerDefaults)
        let wireBytes = try frame.encode()
        let rxOutcome = receiver.handleIncomingRawFrame(wireBytes, now: now + 2)
        await drainMainActor()

        XCTAssertNotNil(rxOutcome.deliveredFrame)
        XCTAssertEqual(receiver.organizerAlerts.first?.text, "Main Stage surprise guest at 23:00!")
        XCTAssertEqual(receiver.unreadAnnouncementsCount, 1)
        XCTAssertEqual(peerClient.scheduledPayloads.count, 1)

        // Re-locking blocks subsequent compose
        sender.lockOrganizerSigningKey()
        XCTAssertFalse(sender.hasOrganizerSigningKey)
        XCTAssertEqual(
            sender.sendOrganizerAnnouncement(text: "After lock", now: now + 5),
            .failure(.composeLocked)
        )
    }

    // MARK: - 5. Notification Permission Denied & Single-Prompt Behavior

    func testDemoOrganizerKeyIsDebugOnlyAndBundledResourceIsEmpty() throws {
        let store = OrganizerKeyStore.loadBundled()
#if DEBUG
        XCTAssertTrue(
            OrganizerAnnouncementSigner.hasDemoTestKey1(in: store),
            "debug builds inject the RFC 8032 demo organizer key"
        )
#else
        XCTAssertNil(store.key(for: 1), "release builds must not trust the demo organizer key")
#endif
        // AUDIT-1: the shipped resource itself is empty; debug code adds the key in memory only.
        if let url = Bundle.main.url(forResource: "org_keys", withExtension: "json") {
            let text = try String(contentsOf: url, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(text, "[]", "org_keys.json must ship empty and never contain the demo key")
        }
    }

    func testPermissionDeniedSuppressesLocalNotificationWithoutPromptLoop() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .denied, grantOnRequest: false)
        let appState = makeAppState(notificationClient: mockClient)
        let now: UInt32 = 1_750_000_400

        appState.requestAnnouncementNotificationPermissionIfNeeded()
        await drainMainActor()
        XCTAssertEqual(mockClient.requestAuthorizationCallCount, 0)
        XCTAssertEqual(appState.announcementNotificationStatus, .denied)

        let raw = try makeSignedAlertBytes(
            text: "Rain ponchos available at Info Booth",
            createdAt: now,
            keyStore: appState.keyStore
        )
        let outcome = appState.handleIncomingRawFrame(raw, now: now)
        await drainMainActor()

        // Feed & unread badge still update cleanly, but NO local notification is scheduled
        XCTAssertNotNil(outcome.deliveredFrame)
        XCTAssertEqual(appState.organizerAlerts.count, 1)
        XCTAssertEqual(appState.unreadAnnouncementsCount, 1)
        XCTAssertTrue(mockClient.scheduledPayloads.isEmpty)
    }

    func testPermissionRequestedOnceWhenNotDeterminedAndRespectsDenial() async throws {
        let mockClient = MockAnnouncementNotificationClient(status: .notDetermined, grantOnRequest: false)
        let appState = makeAppState(notificationClient: mockClient)
        let now: UInt32 = 1_750_000_500

        // Launching / initializing AppState must NOT prompt for notification permission on top of onboarding
        await drainMainActor()
        XCTAssertEqual(mockClient.requestAuthorizationCallCount, 0)

        // Entering Announcements prompts once when status is .notDetermined
        appState.setViewingAnnouncements(true)
        await drainMainActor()
        XCTAssertEqual(mockClient.requestAuthorizationCallCount, 1)
        XCTAssertEqual(appState.announcementNotificationStatus, .denied)

        // Re-entering or calling again does not re-prompt
        appState.setViewingAnnouncements(false)
        appState.setViewingAnnouncements(true)
        await drainMainActor()
        XCTAssertEqual(mockClient.requestAuthorizationCallCount, 1)

        // Alert received after user denied permission does not schedule notification
        appState.setViewingAnnouncements(false)
        let raw = try makeSignedAlertBytes(
            text: "Parking exit C open",
            createdAt: now,
            keyStore: appState.keyStore
        )
        _ = appState.handleIncomingRawFrame(raw, now: now)
        await drainMainActor()
        XCTAssertEqual(appState.organizerAlerts.count, 1)
        XCTAssertTrue(mockClient.scheduledPayloads.isEmpty)
    }
}
