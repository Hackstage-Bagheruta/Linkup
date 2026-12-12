import Combine
import CoreBluetooth
import CoreLocation
import Foundation
import Security
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Compass Heading Monitor

private final class HeadingMonitor: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    var onHeadingUpdate: ((Double) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.headingFilter = 2
    }

    func start() {
        guard CLLocationManager.headingAvailable() else { return }
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.startUpdatingHeading()
    }

    func stop() {
        manager.stopUpdatingHeading()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        onHeadingUpdate?(heading)
    }
}

// MARK: - QR Scan Results

enum QRScanSuccess: Equatable, Sendable {
    case pairedFriend(PairedFriend)
    case pairingRequested(peerDisplayName: String)
    case addedOrganizerKey(keyId: UInt8, label: String)

    var message: String {
        switch self {
        case .pairedFriend(let friend):
            return "Added \(friend.displayName) as a friend."
        case .pairingRequested(let peerDisplayName):
            return "Sending friend request to \(peerDisplayName)…"
        case let .addedOrganizerKey(_, label):
            // 30f6662a: no key number on release screens.
            return "Added organizer: \(label)."
        }
    }
}

// MARK: - Attendee wording for organizer compose errors (30f6662a)

extension OrganizerComposeError {
    /// Plain message for release screens; `errorDescription` keeps the technical text for logs/tests.
    var userMessage: String {
        switch self {
        case .composeLocked:
            return "Unlock your organizer key first."
        case .invalidSeedFormat:
            return "Invalid organizer key."
        case .untrustedSigningKey:
            return "Organizer key not recognized."
        case .emptyMessage:
            return "Write an announcement first."
        case .messageTooLong:
            return "Announcement is too long. Make it shorter."
        case .invalidTTL:
            return "Choose how long the announcement stays up."
        case .signingFailed:
            return "Couldn't send the announcement. Try again."
        }
    }
}

struct QRScanError: LocalizedError, Equatable, Sendable {
    let message: String

    var errorDescription: String? { message }
}

// MARK: - AppState

/// Root tabs, so a notification tap can switch to the right one.
enum AppTab: Hashable {
    case radar
    case conversations
    case stages
}

@MainActor
final class AppState: ObservableObject {
    // Identity
    let ownUserId: Data
    @Published var displayName: String
    /// True until the user has picked a username on first launch (LOW-8).
    @Published private(set) var needsUsernameOnboarding: Bool

    // BLE & Radar
    @Published var blePoweredOn: Bool = false
    /// Attendee wording for the Bluetooth state (30f6662a); `bleStatusDetail` keeps the scan/advertise split
    /// for the debug-only Developer screen.
    @Published var bleStatusText: String = "Bluetooth starting…"
    @Published private(set) var bleStatusDetail: String = "starting"
    @Published var headingDegrees: Double = 0
    @Published var discoveredPeers: [RadarPeer] = []
    @Published var peerHopTraces: [Data: [Data]] = [:]
    @Published var hllCrowdCount: Int = 0

    // Messaging & Pairing
    @Published var pairedFriends: [PairedFriend] = []
    @Published var messages: [ChatMessage] = []
    /// MSG-STATUS: outgoing `msg_id`s handed over to at least one nearby phone (persisted with history).
    @Published private(set) var handedOffMessageIds: Set<Data> = []
    @Published private(set) var lastInteractionSequence: [Data: UInt64] = [:]
    private var nextInteractionSequence: UInt64 = 0
    /// LOW-7: persisted local message history (separate from friendships and the §6.1 dedup set).
    private let conversationHistory: ConversationHistoryStore
    /// LOW-2: active inbound SAS prompt on responder (Phone B).
    @Published var activeResponderPrompt: InboundPairingPrompt?
    /// LOW-2: active outbound pairing session on initiator (Phone A).
    @Published var activeInitiatorPairing: OutboundPairingSession?
    /// LOW-2: pairing completion / timeout / key-mismatch feedback banner.
    @Published var pairingStatusBanner: String?
    private var pairingTimer: Timer?
    /// BUG d8aae86b: `reqMsgId` of the last responder prompt logged as shown (one haptic/notification per request).
    private var lastShownResponderReqMsgId: Data?

    // Organizer Broadcasts & Stages
    @Published var organizerAlerts: [OrganizerBroadcast] = []
    @Published var stages: [StageUpdateRecord] = []
    @Published var stagesNavigationPath: [StagesDestination] = []
    @Published private(set) var readAnnouncementIds: Set<Data> = []
    @Published private(set) var unlockedOrganizerKey: UnlockedOrganizerSigningKey?
    @Published private(set) var announcementNotificationStatus: AnnouncementNotificationAuthStatus = .notDetermined
    /// False until the system notification status was read once (the first-run step waits for it).
    @Published private(set) var notificationStatusKnown = false
    /// NOTIF-1: the first-launch notifications card was answered ("Allow" or "Not now"); asked once.
    @Published private(set) var notificationStepDone: Bool
    /// "Hide previews": message notifications say "New message" instead of the text.
    @Published var hideMessagePreviews: Bool {
        didSet { userDefaults.set(hideMessagePreviews, forKey: DefaultsKey.hideMessagePreviews) }
    }
    @Published var selectedTab: AppTab = .radar
    /// Set by a message-notification tap; MessagesView opens that chat and clears it.
    @Published var pendingOpenChatFriendId: Data?
    /// Chat currently on screen (no notification for it while the app is active).
    private(set) var openChatFriendId: Data?
    private(set) var appIsActive = true
    private(set) var isViewingAnnouncements: Bool = false

    // Transient UI Feedback & Event Logging
    @Published var statusBanner: String?
    @Published var errorMessage: String?
    @Published var hasStaleBondWarning: Bool = false
    @Published var staleBondPeerIds: Set<Data> = []
    @Published var logByteCount: Int = 0
    @Published var logEventCount: Int = 0

    // Core subsystems
    let eventLogger: EventLogger
    let keyStore: OrganizerKeyStore
    let pairingEngine: PairingEngine
    let relayEngine: RelayEngine
    let bleManager: LinkUpBLEManager
    let stageStore: SharedStageStore
    private var hllEstimator = HyperLogLogCrowdEstimator()
    private var stageCrowdAggregator = StageCrowdAggregator()
    /// CAL-2: per-peer p75 prefilter + dtSec Kalman + RSSI bands.
    private var rssiTrackersByPeer: [Data: Cal2RssiTracker] = [:]

    private let userDefaults: UserDefaults
    private let announcementNotificationClient: AnnouncementNotificationClient
    private let messageNotificationPoster: MessageNotificationPosting
    private var notificationRouter: LinkUpNotificationRouter?
    /// False under XCTest: tests never start CoreBluetooth on their own.
    private let autoStartsTransport: Bool
    private let headingMonitor = HeadingMonitor()
    private var seenNamesByUserId: [Data: String] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    private var didRequestNotificationPermission = false

    private enum DefaultsKey {
        static let userId = "linkup.ownUserId.v1"
        static let displayName = "linkup.displayName.v1"
        static let usernameChosen = "linkup.usernameChosen.v1"
        static let pairedFriends = "linkup.pairedFriends.v1"
        static let scannedOrgKeys = "linkup.scannedOrgKeys.v1"
        static let readAnnouncementIds = "linkup.readAnnouncementIds.v1"
        static let notificationStepDone = "linkup.notificationStepDone.v1"
        static let hideMessagePreviews = "linkup.hideMessagePreviews.v1"
    }

    init(
        userDefaults: UserDefaults = .standard,
        dedupStorageURL: URL? = nil,
        messageHistoryStorageURL: URL? = nil,
        consumedTokensStorageURL: URL? = nil,
        deviceKeyStore: DeviceKeyStore? = nil,
        announcementNotificationClient: AnnouncementNotificationClient? = nil,
        messageNotificationPoster: MessageNotificationPosting? = nil
    ) {
        self.userDefaults = userDefaults
        let underTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.autoStartsTransport = !underTests
        if let announcementNotificationClient {
            self.announcementNotificationClient = announcementNotificationClient
        } else if underTests {
            self.announcementNotificationClient = NoopAnnouncementNotificationClient()
        } else {
            self.announcementNotificationClient = UserNotificationAnnouncementClient()
        }
        if let messageNotificationPoster {
            self.messageNotificationPoster = messageNotificationPoster
        } else if underTests {
            self.messageNotificationPoster = NoopMessageNotificationPoster()
        } else {
            self.messageNotificationPoster = UserNotificationMessagePoster()
        }
        self.notificationStepDone = userDefaults.bool(forKey: DefaultsKey.notificationStepDone)
        self.hideMessagePreviews = userDefaults.bool(forKey: DefaultsKey.hideMessagePreviews)
        let storedUserId = Self.loadOrCreateUserId(from: userDefaults)
        // Decide onboarding before loadOrCreateDisplayName writes a silent default on fresh installs.
        let showOnboarding = UsernameOnboardingPolicy.shouldShowOnboarding(
            usernameChosen: userDefaults.bool(forKey: DefaultsKey.usernameChosen),
            savedName: userDefaults.string(forKey: DefaultsKey.displayName),
            deviceName: UIDevice.current.name
        )
        if !showOnboarding {
            // Migration: users who already have a real name never see onboarding.
            userDefaults.set(true, forKey: DefaultsKey.usernameChosen)
        }
        let storedName = Self.loadOrCreateDisplayName(from: userDefaults)
        self.ownUserId = storedUserId
        self.displayName = storedName
        self.needsUsernameOnboarding = showOnboarding

        let logger = EventLogger(deviceId: storedUserId)
        self.eventLogger = logger
        self.stageStore = SharedStageStore()
        let loadedKeyStore = OrganizerKeyStore.loadBundled()
        Self.restoreScannedOrganizerKeys(into: loadedKeyStore, from: userDefaults)
        self.keyStore = loadedKeyStore

        let resolvedDedupURL: URL?
        if let dedupStorageURL {
            resolvedDedupURL = dedupStorageURL
        } else if userDefaults === UserDefaults.standard {
            resolvedDedupURL = Self.defaultDedupStorageURL()
        } else {
            resolvedDedupURL = nil
        }

        let resolvedDeviceKeys: DeviceKeyStore
        if let deviceKeyStore {
            resolvedDeviceKeys = deviceKeyStore
        } else if userDefaults === UserDefaults.standard
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            resolvedDeviceKeys = DeviceKeyStore.loadOrCreateFromKeychain()
        } else {
            resolvedDeviceKeys = DeviceKeyStore()
        }

        let resolvedConsumedTokensURL: URL?
        if let consumedTokensStorageURL {
            resolvedConsumedTokensURL = consumedTokensStorageURL
        } else if userDefaults === UserDefaults.standard {
            resolvedConsumedTokensURL = Self.defaultConsumedTokensStorageURL()
        } else {
            resolvedConsumedTokensURL = nil
        }

        let nowSec = UInt64(Date().timeIntervalSince1970)
        let pairing = PairingEngine(
            ownId: storedUserId,
            deviceKeys: resolvedDeviceKeys,
            consumedTokensStorageURL: resolvedConsumedTokensURL,
            initialNow: UInt32(nowSec)
        )
        self.pairingEngine = pairing

        let relay = RelayEngine(
            ownUserId: storedUserId,
            keyStore: loadedKeyStore,
            eventLogger: logger,
            dedupStorageURL: resolvedDedupURL,
            initialNow: nowSec
        )
        relay.pairingSignerPublicKeyProvider = { frame in
            pairing.expectedSignerPublicKey(for: frame)
        }
        self.relayEngine = relay
        let localIdentity = (try? PeerIdentity(userId: storedUserId, displayName: storedName))
            ?? (try! PeerIdentity(userId: storedUserId, displayName: "FestivalGoer"))
        self.bleManager = LinkUpBLEManager(localIdentity: localIdentity, eventLogger: logger)

        self.pairedFriends = Self.loadPairedFriends(from: userDefaults)
        self.conversationHistory = ConversationHistoryStore(
            fileURL: messageHistoryStorageURL
                ?? (userDefaults === UserDefaults.standard ? Self.defaultMessageHistoryStorageURL() : nil)
        )
        restoreConversationHistory()
        self.readAnnouncementIds = Self.loadReadAnnouncementIds(from: userDefaults)
        let initialStages = stageStore.loadStages()
        self.stages = initialStages
        self.hllCrowdCount = initialStages.compactMap(\.hllCount).max() ?? 0
        let initialStats = logger.stats()
        self.logByteCount = initialStats.byteCount
        self.logEventCount = initialStats.lineCount

        self.announcementNotificationClient.onOpenAnnouncements = { [weak self] in
            Task { @MainActor in
                self?.selectedTab = .stages
                self?.openAnnouncementsDestination()
            }
        }
        if !underTests, announcementNotificationClient == nil,
           let announcementDelegate = self.announcementNotificationClient as? UNUserNotificationCenterDelegate {
            // Message taps open the chat; announcement taps keep going to the announcement client.
            let router = LinkUpNotificationRouter(forwardingTo: announcementDelegate)
            router.onOpenChat = { [weak self] friendId in
                Task { @MainActor in
                    self?.openChatFromNotification(friendId)
                }
            }
            self.notificationRouter = router
        }

        configureCallbacks()
        refreshAnnouncementNotificationStatus()
        startTransportIfFirstRunDone()
    }

    /// LOW-9: once onboarding is finished, BLE starts at launch without waiting for the UI, so a background
    /// relaunch by iOS (state restoration) recreates the CoreBluetooth managers right away. Before that, the
    /// first-run order (username → notifications → Bluetooth) still decides when Bluetooth is first asked.
    private func startTransportIfFirstRunDone() {
        guard autoStartsTransport, !started, firstRunStep == .done else { return }
        bleManager.setBackgroundScanMode(UIApplication.shared.applicationState == .background)
        start()
    }

    // MARK: - First run (NOTIF-1)

    /// username → notifications → Bluetooth (BLE starts, and asks for Bluetooth, only at `.done`).
    var firstRunStep: FirstRunStep {
        FirstRunSequencer.step(
            needsUsername: needsUsernameOnboarding,
            notificationStepDone: notificationStepDone,
            authStatus: notificationStatusKnown ? announcementNotificationStatus : nil
        )
    }

    var showsNotificationsOffBanner: Bool {
        FirstRunSequencer.showsNotificationsOffBanner(
            authStatus: notificationStatusKnown ? announcementNotificationStatus : nil
        )
    }

    /// Answers the first-launch notifications card. "Allow" shows the system prompt first and moves on
    /// only after it, so the Bluetooth prompt never stacks on top of it.
    func completeNotificationStep(allow: Bool) {
        guard allow else {
            finishNotificationStep()
            return
        }
        didRequestNotificationPermission = true
        announcementNotificationClient.requestAuthorization { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.announcementNotificationStatus = granted ? .authorized : .denied
                self.notificationStatusKnown = true
                self.finishNotificationStep()
            }
        }
    }

    private func finishNotificationStep() {
        notificationStepDone = true
        userDefaults.set(true, forKey: DefaultsKey.notificationStepDone)
    }

    // MARK: - Message notifications (NOTIF-1 / LOW-9)

    func setAppActive(_ active: Bool) {
        appIsActive = active
        // iOS only delivers scan results for service-UUID scans in the background (LOW-9).
        bleManager.setBackgroundScanMode(!active)
        if active { refreshAnnouncementNotificationStatus() }
    }

    /// The scene phase is not reported on a background relaunch, so the app state is checked as well.
    private var isInForeground: Bool {
        appIsActive && UIApplication.shared.applicationState == .active
    }

    func setOpenChat(_ friendId: Data?) {
        openChatFriendId = friendId
    }

    /// Closes the chat only if it is still the one on screen (onDisappear can run after the next onAppear).
    func clearOpenChat(_ friendId: Data) {
        if openChatFriendId == friendId { openChatFriendId = nil }
    }

    func openChatFromNotification(_ friendId: Data) {
        guard pairedFriends.contains(where: { $0.id == friendId }) else { return }
        selectedTab = .conversations
        pendingOpenChatFriendId = friendId
    }

    private func notifyIncomingMessage(_ message: ChatMessage, isNew: Bool) {
        let input = MessageNotificationPolicy.Input(
            msgIdHex: message.id.hexString,
            senderId: message.senderId,
            text: message.text,
            isOutgoing: message.isOutgoing,
            isNewMessage: isNew,
            friendName: pairedFriends.first(where: { $0.id == message.senderId })?.displayName,
            openChatFriendId: openChatFriendId,
            appIsActive: isInForeground,
            authorized: true,
            hidePreviews: hideMessagePreviews
        )
        // Cheap checks first; the authorization status is read only when a notification would be shown.
        guard MessageNotificationPolicy.content(for: input) != nil else { return }
        announcementNotificationClient.fetchAuthorizationStatus { [weak self, input] status in
            Task { @MainActor in
                guard let self else { return }
                self.announcementNotificationStatus = status
                self.notificationStatusKnown = true
                var current = input
                current.authorized = status == .authorized
                current.openChatFriendId = self.openChatFriendId
                current.appIsActive = self.isInForeground
                if let content = MessageNotificationPolicy.content(for: current) {
                    self.messageNotificationPoster.post(content)
                }
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        bleManager.start()
        headingMonitor.start()
        refreshAnnouncementNotificationStatus()
    }

    func stop() {
        guard started else { return }
        started = false
        pairingTimer?.invalidate()
        pairingTimer = nil
        bleManager.stop()
        headingMonitor.stop()
    }

    /// Validates and applies a new display name. The BLE manager re-encodes IDENTITY immediately and the
    /// pairing QR (`ownPairingURI`) is derived from `displayName`, so both pick up the change.
    @discardableResult
    func updateDisplayName(_ rawName: String) -> Result<String, UsernameValidationError> {
        let result = UsernameValidator.validate(rawName)
        guard case .success(let bounded) = result,
              let updated = try? PeerIdentity(userId: ownUserId, displayName: bounded) else {
            return result
        }
        displayName = bounded
        userDefaults.set(bounded, forKey: DefaultsKey.displayName)
        bleManager.updateLocalIdentity(updated)
        return result
    }

    /// Completes first-launch onboarding with a valid username; no-op on invalid input.
    @discardableResult
    func completeUsernameOnboarding(_ rawName: String) -> Result<String, UsernameValidationError> {
        let result = updateDisplayName(rawName)
        if case .success = result {
            userDefaults.set(true, forKey: DefaultsKey.usernameChosen)
            needsUsernameOnboarding = false
        }
        return result
    }

    // MARK: - Callbacks Wiring

    private func configureCallbacks() {
        headingMonitor.onHeadingUpdate = { [weak self] heading in
            Task { @MainActor in
                self?.headingDegrees = heading
            }
        }

        Publishers.CombineLatest3(
            bleManager.$centralState,
            bleManager.$isScanning,
            bleManager.$isAdvertising
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] state, scanning, advertising in
            guard let self else { return }
            self.blePoweredOn = (state == .poweredOn)
            switch state {
            case .poweredOn:
                self.bleStatusText = "Bluetooth on"
                self.bleStatusDetail = "poweredOn · scan=\(scanning) · adv=\(advertising)"
            case .poweredOff:
                self.bleStatusText = "Bluetooth is off"
                self.bleStatusDetail = "poweredOff"
            case .unauthorized:
                self.bleStatusText = "Allow Bluetooth in Settings"
                self.bleStatusDetail = "unauthorized"
            case .unsupported:
                self.bleStatusText = "Bluetooth unavailable on this phone"
                self.bleStatusDetail = "unsupported"
            default:
                self.bleStatusText = "Bluetooth starting…"
                self.bleStatusDetail = "state=\(state.rawValue)"
            }
        }
        .store(in: &cancellables)

        Publishers.CombineLatest(
            bleManager.$hasStaleBondError,
            bleManager.$staleBondPeerIds
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] hasError, peerIds in
            self?.hasStaleBondWarning = hasError
            self?.staleBondPeerIds = peerIds
        }
        .store(in: &cancellables)

        eventLogger.onStatsChanged = { [weak self] bytes, lines in
            Task { @MainActor in
                self?.logByteCount = bytes
                self?.logEventCount = lines
            }
        }

        let engine = self.relayEngine
        bleManager.eligibleFramesProvider = { peerUserId in
            let now = UInt64(Date().timeIntervalSince1970)
            return engine.eligibleFrames(for: peerUserId, now: now).compactMap { frame in
                guard let wire = try? frame.encode() else { return nil }
                return OutboundWireFrame(
                    msgId: frame.msgId,
                    wireData: wire,
                    type: EventLogger.frameTypeName(frame.type),
                    hop: Int(frame.hopCount),
                    maxHops: Int(frame.maxHops),
                    srcId: frame.srcId,
                    dstId: frame.dstId
                )
            }
        }

        bleManager.onFrameDeliveredToPeer = { [weak self] msgId, peerUserId in
            engine.markSent(msgId: msgId, to: peerUserId)
            Task { @MainActor in
                self?.markMessageHandedOff(msgId)
            }
        }

        bleManager.onPeerRSSI = { [weak self] identity, rssi, peripheralId in
            Task { @MainActor in
                self?.handlePeerDiscovered(
                    userId: identity.userId,
                    name: identity.displayName,
                    rssi: rssi,
                    peripheralId: peripheralId
                )
            }
        }

        bleManager.onPassiveDeviceObserved = { [weak self] deviceIdentifier, _ in
            Task { @MainActor in
                self?.recordPassiveCrowdObservation(deviceIdentifier)
            }
        }

        bleManager.onFrameReceived = { [weak self] rawFrame, _ in
            Task { @MainActor in
                self?.handleIncomingRawFrame(rawFrame, fromPeerId: nil)
            }
        }
    }

    private func handlePeerDiscovered(userId: Data, name: String, rssi: Int, peripheralId: UUID) {
        guard userId != ownUserId else { return }
        if !name.isEmpty {
            seenNamesByUserId[userId] = name
        }

        let now = Date()
        var tracker = rssiTrackersByPeer[userId] ?? Cal2RssiTracker()
        let reading = tracker.update(rawRssiDbm: Double(rssi), at: now.timeIntervalSince1970)
        rssiTrackersByPeer[userId] = tracker

        if let idx = discoveredPeers.firstIndex(where: { $0.userId == userId }) {
            discoveredPeers[idx].displayName = name.isEmpty ? discoveredPeers[idx].displayName : name
            discoveredPeers[idx].rawRSSI = rssi
            discoveredPeers[idx].smoothedRSSI = reading.filteredRssiDbm
            discoveredPeers[idx].estimatedMeters = reading.distanceM
            discoveredPeers[idx].proximity = reading.band
            discoveredPeers[idx].proximityText = reading.displayText
            discoveredPeers[idx].lastSeen = now
            discoveredPeers[idx].peripheralId = peripheralId
        } else {
            discoveredPeers.append(
                RadarPeer(
                    userId: userId,
                    displayName: name,
                    rawRSSI: rssi,
                    smoothedRSSI: reading.filteredRssiDbm,
                    estimatedMeters: reading.distanceM,
                    lastSeen: now,
                    hopCount: 0,
                    peripheralId: peripheralId,
                    proximity: reading.band,
                    proximityText: reading.displayText
                )
            )
        }
        discoveredPeers.sort { $0.smoothedRSSI > $1.smoothedRSSI }
    }

    private func recordPassiveCrowdObservation(_ deviceIdentifier: String) {
        hllEstimator.observe(address: deviceIdentifier)
        let primaryStage = stages.first?.stage
        if let primaryStage {
            stageCrowdAggregator.observe(stageId: primaryStage, deviceAddress: deviceIdentifier)
        }
        let estimate = hllEstimator.estimatedCount
        if estimate != hllCrowdCount {
            hllCrowdCount = estimate
            eventLogger.logHLLEstimate(stage: primaryStage ?? "nearby", estimate: estimate)
            if let primaryStage {
                stages = stageStore.updateHLLCount(estimate, forStage: primaryStage)
            }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    // MARK: - LOG-v1 Export & Clear

    var logFileURL: URL {
        eventLogger.exportFileURL()
    }

    func refreshLogStats() {
        let stats = eventLogger.stats()
        logByteCount = stats.byteCount
        logEventCount = stats.lineCount
    }

    func clearEventLog() {
        eventLogger.clear()
        logByteCount = 0
        logEventCount = 0
    }

    // MARK: - Frame Handling

    @discardableResult
    func handleIncomingRawFrame(
        _ rawFrame: Data,
        fromPeerId: Data? = nil,
        now: UInt32? = nil
    ) -> ReceiveOutcome {
        let resolvedNow = now ?? UInt32(Date().timeIntervalSince1970)
        let outcome = relayEngine.receive(rawFrame: rawFrame, now: resolvedNow, peerId: fromPeerId)

        if let delivered = outcome.deliveredFrame {
            processDeliveredFrame(delivered, now: UInt64(resolvedNow))
        }

        if outcome.relayed || outcome.receiptToSend != nil {
            bleManager.notifyNewEligibleFrame()
        }
        return outcome
    }

    private func processDeliveredFrame(_ frame: LinkUpFrame, now: UInt64? = nil) {
        switch frame.type {
        case .msg:
            guard let text = frame.messageText else { return }
            let msg = ChatMessage(
                id: frame.msgId,
                senderId: frame.srcId,
                recipientId: frame.dstId,
                text: text,
                createdAt: Date(timeIntervalSince1970: TimeInterval(frame.createdAt)),
                hopTrace: frame.hopTrace,
                isOutgoing: false,
                delivered: true,
                receiptTrace: nil
            )
            if !messages.contains(where: { $0.id == msg.id }) {
                messages.append(msg)
                messages.sort { $0.createdAt < $1.createdAt }
                recordInteraction(with: frame.srcId)
                persistConversationHistory()
                notifyIncomingMessage(msg, isNew: true)
            }
            peerHopTraces[frame.srcId] = frame.hopTrace
            if let idx = discoveredPeers.firstIndex(where: { $0.userId == frame.srcId }) {
                discoveredPeers[idx].hopCount = Int(frame.hopCount)
            }

        case .receipt:
            if case let .completed(peer) = pairingEngine.handleIncomingReceipt(frame) {
                let friend = addOrUpdateFriend(
                    userId: peer.userId,
                    name: peer.displayName,
                    ed25519PublicKey: peer.ed25519PublicKey,
                    x25519PublicKey: peer.x25519PublicKey
                )
                activeInitiatorPairing = nil
                updatePairingTimerState()
                let notice = "Added \(friend.displayName)"
                pairingStatusBanner = notice
                statusBanner = notice
                return
            }
            guard let ackedMsgId = frame.receiptAcknowledgedMsgId else { return }
            // MSG-STATUS: the first RECEIPT wins; a duplicate one changes nothing.
            if let idx = messages.firstIndex(where: { $0.id == ackedMsgId }), !messages[idx].delivered {
                messages[idx].delivered = true
                messages[idx].receiptTrace = frame.hopTrace
                persistConversationHistory()
            }

        case .bcast:
            guard let bcast = frame.broadcastPayload else { return }
            switch bcast.kind {
            case .alert:
                guard let alertText = bcast.alertText, !alertText.isEmpty else { return }
                let evalNow = now ?? UInt64(Date().timeIntervalSince1970)
                guard case let .valid(orgKey) = keyStore.verify(frame: frame),
                      evalNow <= frame.expiresAt + BLEConstants.clockSkewSec else {
                    return
                }
                let alert = OrganizerBroadcast(
                    id: frame.msgId,
                    keyId: bcast.keyId,
                    kind: bcast.kind.rawValue,
                    text: alertText,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(frame.createdAt)),
                    hopTrace: frame.hopTrace,
                    verified: true
                )
                if !organizerAlerts.contains(where: { $0.id == alert.id }) {
                    organizerAlerts.insert(alert, at: 0)
                    if isViewingAnnouncements {
                        if readAnnouncementIds.insert(alert.id).inserted {
                            saveReadAnnouncementIds()
                        }
                    }
                    postAnnouncementNotificationIfAuthorized(alert: alert, organizerLabel: orgKey.label)
                }

            case .stageUpdate:
                if let updated = stageStore.mergeBroadcastPayload(bcast.body, createdAt: frame.createdAt) {
                    stages = updated
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }

        case .loc:
            // Handled by LOW-1 (live encrypted location display).
            break

        case .friendReq:
            let existingKeys: (ik: Data?, xpk: Data?)? = pairedFriends
                .first(where: { $0.id == frame.srcId })
                .map { (ik: $0.ed25519PublicKey, xpk: $0.x25519PublicKey) }
            let ts = now.map(UInt32.init) ?? UInt32(Date().timeIntervalSince1970)
            switch pairingEngine.handleIncomingFriendReq(frame, existingFriendKeys: existingKeys, now: ts) {
            case let .promptAndSendAck(prompt, ackFrame):
                relayEngine.originate(ackFrame, now: UInt64(ackFrame.createdAt))
                bleManager.notifyNewEligibleFrame(for: frame.srcId)
                activeResponderPrompt = prompt
                pairingStatusBanner = nil
                updatePairingTimerState()
                responderPromptDidAppear(prompt)
            case .drop(.keyMismatch):
                eventLogger.logDrop(reason: PairingDropReason.keyMismatch.rawValue, frame: frame, peerId: frame.srcId)
                let peerName = resolveDisplayName(for: frame.srcId)
                pairingStatusBanner = "Security check failed: \(peerName)'s device keys changed. Remove the friend and re-pair or scan their new QR."
            case .drop(let reason):
                eventLogger.logDrop(reason: reason.rawValue, frame: frame, peerId: frame.srcId)
            }

        case .friendAck:
            let ts = now.map(UInt32.init) ?? UInt32(Date().timeIntervalSince1970)
            switch pairingEngine.handleIncomingFriendAck(frame, now: ts) {
            case .showSAS(let session):
                activeInitiatorPairing = session
                updatePairingTimerState()
            case .drop(let reason):
                eventLogger.logDrop(reason: reason.rawValue, frame: frame, peerId: frame.srcId)
            }

        case .friendConfirm:
            let ts = now.map(UInt32.init) ?? UInt32(Date().timeIntervalSince1970)
            switch pairingEngine.handleIncomingFriendConfirm(frame, now: ts) {
            case .heldPendingConfirm:
                activeResponderPrompt = pairingEngine.activeInboundPrompt
            case let .completed(peer, receiptFrame):
                let friend = addOrUpdateFriend(
                    userId: peer.userId,
                    name: peer.displayName,
                    ed25519PublicKey: peer.ed25519PublicKey,
                    x25519PublicKey: peer.x25519PublicKey
                )
                relayEngine.originate(receiptFrame, now: UInt64(receiptFrame.createdAt))
                bleManager.notifyNewEligibleFrame(for: frame.srcId)
                activeResponderPrompt = nil
                updatePairingTimerState()
                let notice = "Added \(friend.displayName)"
                pairingStatusBanner = notice
                statusBanner = notice
            case .drop(let reason):
                eventLogger.logDrop(reason: reason.rawValue, frame: frame, peerId: frame.srcId)
            }
        }
    }

    // MARK: - Outgoing Messaging

    @discardableResult
    func sendMessage(to friend: PairedFriend, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let utf8Count = trimmed.utf8.count
        guard utf8Count >= 1, utf8Count <= 280 else {
            errorMessage = "Message is empty or too long."
            return false
        }

        let now = UInt32(Date().timeIntervalSince1970)
        guard let frame = relayEngine.originateMessage(
            to: friend.id,
            text: trimmed,
            needsReceipt: true,
            now: now
        ) else {
            errorMessage = "Couldn't send the message. Try again."
            return false
        }

        let outgoing = ChatMessage(
            id: frame.msgId,
            senderId: ownUserId,
            recipientId: friend.id,
            text: trimmed,
            createdAt: Date(timeIntervalSince1970: TimeInterval(frame.createdAt)),
            hopTrace: [],
            isOutgoing: true,
            delivered: false,
            receiptTrace: nil
        )
        messages.append(outgoing)
        recordInteraction(with: friend.id)
        persistConversationHistory()
        // RC-3: nudge all known peers (including nearby relays) so a stale-bonded or
        // out-of-range direct peer never stalls 1-hop store-and-forward delivery.
        bleManager.notifyNewEligibleFrame(for: nil)
        return true
    }

    // MARK: - Delivery Status (MSG-STATUS)

    /// Marks an outgoing message as handed over to a nearby phone ("Sent"). Relayed frames and
    /// unknown ids are ignored; repeated hand-offs (several peers) change nothing.
    func markMessageHandedOff(_ msgId: Data) {
        guard !handedOffMessageIds.contains(msgId),
              messages.contains(where: { $0.id == msgId && $0.isOutgoing }) else { return }
        handedOffMessageIds.insert(msgId)
        persistConversationHistory()
    }

    /// Delivery state of an outgoing message; `nil` for incoming messages.
    func deliveryState(of message: ChatMessage, now: Date = Date()) -> MessageDeliveryState? {
        guard message.isOutgoing else { return nil }
        return MessageDeliveryState.resolve(
            delivered: message.delivered,
            handedOff: handedOffMessageIds.contains(message.id),
            createdAt: message.createdAt,
            now: now
        )
    }

    /// "Retry" on a "Not delivered" message: sends the same text again as a new message (new `msg_id`)
    /// and removes the expired one. Returns `false` if the message can't be retried.
    @discardableResult
    func retryMessage(_ message: ChatMessage, now: Date = Date()) -> Bool {
        guard deliveryState(of: message, now: now) == .notDelivered,
              let friend = pairedFriends.first(where: { $0.id == message.recipientId }),
              let index = messages.firstIndex(where: { $0.id == message.id }) else { return false }
        messages.remove(at: index)
        handedOffMessageIds.remove(message.id)
        if sendMessage(to: friend, text: message.text) {
            return true
        }
        messages.insert(message, at: index)
        persistConversationHistory()
        return false
    }

    private func recordInteraction(with peerId: Data) {
        nextInteractionSequence &+= 1
        lastInteractionSequence[peerId] = nextInteractionSequence
    }

    // MARK: - Local Conversation History (LOW-7)

    private func restoreConversationHistory() {
        let snapshot = conversationHistory.load()
        messages = snapshot.messages.sorted { $0.createdAt < $1.createdAt }
        lastInteractionSequence = snapshot.interactionSequenceByPeerId
        handedOffMessageIds = snapshot.handedOffMessageIds
        nextInteractionSequence = snapshot.interactionSequenceByPeerId.values.max() ?? 0
    }

    private func persistConversationHistory() {
        // Drop hand-off marks of deleted messages so the set never outlives its conversation.
        let existingIds = Set(messages.map(\.id))
        if !handedOffMessageIds.isSubset(of: existingIds) {
            handedOffMessageIds = handedOffMessageIds.filter { existingIds.contains($0) }
        }
        conversationHistory.save(
            ConversationHistoryStore.Snapshot(
                messages: messages,
                interactionSequenceByPeerId: lastInteractionSequence,
                handedOffMessageIds: handedOffMessageIds
            )
        )
    }

    /// Deletes local message history with `peerId` only (in memory and on disk).
    /// Keeps the paired friend/keys and leaves the persisted §6.1 dedup set untouched, so an
    /// already-seen `msg_id` is never re-delivered. Returns the number of removed messages.
    @discardableResult
    func deleteConversation(with peerId: Data) -> Int {
        var snapshot = ConversationHistoryStore.Snapshot(
            messages: messages,
            interactionSequenceByPeerId: lastInteractionSequence
        )
        let removed = ConversationHistoryStore.deleteConversation(with: peerId, in: &snapshot)
        messages = snapshot.messages
        lastInteractionSequence = snapshot.interactionSequenceByPeerId
        persistConversationHistory()
        return removed
    }

    /// Deletes every local message history. Paired friends and the §6.1 dedup set are kept.
    @discardableResult
    func deleteAllConversations() -> Int {
        let removed = messages.count
        messages.removeAll()
        lastInteractionSequence.removeAll()
        persistConversationHistory()
        return removed
    }

    // MARK: - Remove Friend (LOW-3)

    /// Removes a paired friend from this phone: drops the paired identity from the persisted
    /// paired-friends store and clears per-friend interaction/sort state and hop-trace cache.
    /// With `deleteMessages`, the local conversation history is also deleted via
    /// `deleteConversation(with:)`; otherwise messages stay on disk (shown again if re-paired).
    ///
    /// Never touches the persisted §6.1 dedup seen set (old `msg_id`s stay rejected) or the
    /// relay engine: afterwards frames from `friendId` are handled exactly like a non-friend's.
    /// Re-adding later through QR pairing (`handleScannedQRURI`) works normally.
    /// Returns `false` if `friendId` was not a paired friend.
    @discardableResult
    func removeFriend(_ friendId: Data, deleteMessages: Bool) -> Bool {
        guard let index = pairedFriends.firstIndex(where: { $0.id == friendId }) else { return false }
        pairedFriends.remove(at: index)
        savePairedFriends()
        peerHopTraces.removeValue(forKey: friendId)
        if deleteMessages {
            deleteConversation(with: friendId)
        } else {
            lastInteractionSequence.removeValue(forKey: friendId)
            persistConversationHistory()
        }
        return true
    }

    /// Paired friends sorted by most recent conversation activity (sent or received), newest first.
    var sortedPairedFriends: [PairedFriend] {
        Self.sortPairedFriends(
            pairedFriends,
            messages: messages,
            interactionSequenceByPeerId: lastInteractionSequence
        )
    }

    /// Pure deterministic sorter for the Messages conversation list:
    /// 1. Latest message timestamp (`createdAt`) descending (friends with messages always precede those without).
    /// 2. Monotonic interaction sequence descending (tie-breaks same-second messages).
    /// 3. `pairedAt` descending, then `displayName` ascending (case-insensitive), then `idHex` ascending.
    nonisolated static func sortPairedFriends(
        _ friends: [PairedFriend],
        messages: [ChatMessage],
        interactionSequenceByPeerId: [Data: UInt64] = [:]
    ) -> [PairedFriend] {
        var latestDateByPeer: [Data: Date] = [:]
        for message in messages {
            let peerId = message.isOutgoing ? message.recipientId : message.senderId
            if let existing = latestDateByPeer[peerId] {
                if message.createdAt > existing {
                    latestDateByPeer[peerId] = message.createdAt
                }
            } else {
                latestDateByPeer[peerId] = message.createdAt
            }
        }

        return friends.sorted { lhs, rhs in
            let lhsDate = latestDateByPeer[lhs.id]
            let rhsDate = latestDateByPeer[rhs.id]

            switch (lhsDate, rhsDate) {
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case let (.some(lDate), .some(rDate)):
                if lDate != rDate {
                    return lDate > rDate
                }
                let lSeq = interactionSequenceByPeerId[lhs.id] ?? 0
                let rSeq = interactionSequenceByPeerId[rhs.id] ?? 0
                if lSeq != rSeq {
                    return lSeq > rSeq
                }
            case (.none, .none):
                break
            }

            if lhs.pairedAt != rhs.pairedAt {
                return lhs.pairedAt > rhs.pairedAt
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.idHex < rhs.idHex
        }
    }

    func messages(for friend: PairedFriend) -> [ChatMessage] {
        messages
            .filter { msg in
                (msg.isOutgoing && msg.recipientId == friend.id)
                    || (!msg.isOutgoing && msg.senderId == friend.id)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func isPaired(_ userId: Data) -> Bool {
        pairedFriends.contains { $0.id == userId }
    }

    func organizerLabel(for keyId: UInt8) -> String {
        keyStore.label(for: keyId) ?? "Organizer #\(keyId)"
    }

    // MARK: - Hop Trace Formatting (SPEC §6.3)

    func resolveDisplayName(for userId: Data) -> String {
        if userId == ownUserId {
            return "me"
        }
        if let friend = pairedFriends.first(where: { $0.id == userId }) {
            return friend.displayName
        }
        if let seenName = seenNamesByUserId[userId], !seenName.isEmpty {
            return seenName
        }
        return Data(userId.prefix(4)).hexString
    }

    func formatHopTrace(srcId: Data, hopTrace: [Data], dstIsMe: Bool = true) -> String {
        var nodes: [String] = [resolveDisplayName(for: srcId)]
        nodes.append(contentsOf: hopTrace.map { resolveDisplayName(for: $0) })
        if dstIsMe {
            nodes.append("me")
        }
        return nodes.joined(separator: " → ")
    }

    func formatOrganizerHopTrace(keyId: UInt8, hopTrace: [Data]) -> String {
        var nodes: [String] = [organizerLabel(for: keyId)]
        nodes.append(contentsOf: hopTrace.map { resolveDisplayName(for: $0) })
        nodes.append("me")
        return nodes.joined(separator: " → ")
    }

    // MARK: - QR URIs & v1.3 Mutual Pairing (SPEC §7.4, §8)

    var ownPairingURI: String {
        QRPayload.pair(userId: ownUserId, displayName: displayName).encodeURI()
    }

    var ownPairingV2URI: String {
        pairingEngine.buildPairV2URI(displayName: displayName)
    }

    func refreshPairingV2Token(now: UInt32? = nil) {
        pairingEngine.issueQRToken(now: now)
        objectWillChange.send()
    }

    func confirmInitiatorSAS(now: UInt32? = nil) {
        guard let confirmFrame = try? pairingEngine.confirmOnInitiator(now: now) else { return }
        relayEngine.originate(confirmFrame, now: UInt64(confirmFrame.createdAt))
        bleManager.notifyNewEligibleFrame(for: confirmFrame.dstId)
        activeInitiatorPairing = pairingEngine.outboundSession
        updatePairingTimerState()
    }

    func cancelInitiatorPairing() {
        pairingEngine.cancelOutboundPairing()
        activeInitiatorPairing = nil
        updatePairingTimerState()
    }

    func confirmResponderSAS(now: UInt32? = nil) {
        if let prompt = activeResponderPrompt {
            eventLogger.logPairingPrompt(state: "confirmed", peerId: prompt.peerUserId, reqMsgId: prompt.reqMsgId)
        }
        switch pairingEngine.confirmOnResponder(now: now) {
        case let .completed(peer, receiptFrame):
            let friend = addOrUpdateFriend(
                userId: peer.userId,
                name: peer.displayName,
                ed25519PublicKey: peer.ed25519PublicKey,
                x25519PublicKey: peer.x25519PublicKey
            )
            relayEngine.originate(receiptFrame, now: UInt64(receiptFrame.createdAt))
            bleManager.notifyNewEligibleFrame(for: peer.userId)
            activeResponderPrompt = nil
            updatePairingTimerState()
            let notice = "Added \(friend.displayName)"
            pairingStatusBanner = notice
            statusBanner = notice
        case .waitingForInitiatorConfirm:
            activeResponderPrompt = pairingEngine.activeInboundPrompt
            updatePairingTimerState()
        case .noActivePrompt:
            activeResponderPrompt = nil
            updatePairingTimerState()
        }
    }

    /// Explicit Decline button only. Hiding the prompt (sheet, tab, app switch) must never call this.
    func declineResponderSAS(now: UInt32? = nil) {
        if let prompt = activeResponderPrompt {
            eventLogger.logPairingPrompt(state: "declined", peerId: prompt.peerUserId, reqMsgId: prompt.reqMsgId)
        }
        pairingEngine.declineOnResponder(now: now)
        activeResponderPrompt = nil
        updatePairingTimerState()
    }

    func tickPairing(now: UInt32? = nil) {
        let ts = now ?? UInt32(Date().timeIntervalSince1970)
        let promptBeforeTick = pairingEngine.activeInboundPrompt
        let timeouts = pairingEngine.tickTimeouts(now: ts)
        for event in timeouts {
            switch event {
            case .outboundAckTimeout:
                pairingStatusBanner = "The other person needs to update or scan your QR."
            case .outboundSASTimeout(let peerDisplayName):
                pairingStatusBanner = "Pairing with \(peerDisplayName) timed out. Scan their QR again."
            case .inboundPromptTimeout(let peerDisplayName):
                pairingStatusBanner = "Friend request from \(peerDisplayName) timed out."
                eventLogger.logPairingPrompt(
                    state: "timeout",
                    peerId: promptBeforeTick?.peerUserId,
                    reqMsgId: promptBeforeTick?.reqMsgId
                )
            }
        }

        if let retryConfirm = try? pairingEngine.buildRetryConfirmIfDue(now: ts) {
            relayEngine.originate(retryConfirm, now: UInt64(retryConfirm.createdAt))
            bleManager.notifyNewEligibleFrame(for: retryConfirm.dstId)
        }

        activeInitiatorPairing = pairingEngine.outboundSession
        activeResponderPrompt = pairingEngine.activeInboundPrompt
        updatePairingTimerState()
    }

    /// Called when a dismissal happens without Decline/Codes Match. The prompt stays pending
    /// (PairingPromptPolicy.dismissOutcome) until the user chooses or the 60 s timeout fires.
    func responderPromptDismissedWithoutChoice() {
        switch PairingPromptPolicy.dismissOutcome {
        case .keepPending:
            break
        }
    }

    /// Logs `shown` once per request and posts a local notification when the app isn't in the foreground.
    private func responderPromptDidAppear(_ prompt: InboundPairingPrompt) {
        guard PairingPromptPolicy.isNewResponderPrompt(prompt, previousReqMsgId: lastShownResponderReqMsgId) else {
            return
        }
        lastShownResponderReqMsgId = prompt.reqMsgId
        eventLogger.logPairingPrompt(state: "shown", peerId: prompt.peerUserId, reqMsgId: prompt.reqMsgId)

        // Exactly one alert per friend request: a haptic in the foreground, otherwise the notification
        // (which vibrates by itself), never both.
        guard UIApplication.shared.applicationState != .active else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let payload = AnnouncementNotificationPayload(
            identifier: "linkup.pairing.\(prompt.reqMsgId.hexString)",
            title: "Friend request",
            body: "\(prompt.peerDisplayName) wants to add you. Open LinkUp to compare the code.",
            announcementIdHex: "",
            route: "pairing"
        )
        announcementNotificationClient.fetchAuthorizationStatus { [weak self] status in
            Task { @MainActor in
                guard let self, status == .authorized else { return }
                self.announcementNotificationClient.schedule(payload, completion: nil)
            }
        }
    }

    private func updatePairingTimerState() {
        let needsTimer = (activeInitiatorPairing != nil || activeResponderPrompt != nil)
        if needsTimer {
            guard pairingTimer == nil else { return }
            pairingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.tickPairing()
                }
            }
        } else {
            pairingTimer?.invalidate()
            pairingTimer = nil
        }
    }

    @discardableResult
    func handleIncomingURL(_ url: URL) -> Result<String, Error> {
        handleURIString(url.absoluteString)
    }

    @discardableResult
    func handleScannedQRURI(_ raw: String) -> Result<QRScanSuccess, QRScanError> {
        errorMessage = nil
        statusBanner = nil

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let payload = try QRPayload.decodeURI(trimmed)
            switch payload {
            case let .pair(userId, friendName):
                let friend = addOrUpdateFriend(userId: userId, name: friendName)
                let success = QRScanSuccess.pairedFriend(friend)
                statusBanner = success.message
                return .success(success)

            case let .pairV2(userId, friendName, xpk, ik, token):
                guard userId != ownUserId else {
                    let message = "That's your own LinkUp QR code."
                    errorMessage = message
                    return .failure(QRScanError(message: message))
                }
                let (reqFrame, pending) = try pairingEngine.startOutboundPairing(
                    peerUserId: userId,
                    peerDisplayName: friendName,
                    peerX25519PublicKey: xpk,
                    peerEd25519PublicKey: ik,
                    token: token,
                    ownName: displayName
                )
                relayEngine.originate(reqFrame, now: UInt64(reqFrame.createdAt))
                bleManager.notifyNewEligibleFrame(for: userId)
                activeInitiatorPairing = pending
                pairingStatusBanner = nil
                updatePairingTimerState()
                let success = QRScanSuccess.pairingRequested(peerDisplayName: friendName)
                statusBanner = success.message
                return .success(success)

            case let .organizer(keyId, publicKey, label):
                let orgKey = try OrganizerKey(keyId: keyId, publicKey: publicKey, label: label)
                try keyStore.addKey(orgKey)
                persistScannedOrganizerKey(orgKey)
                let success = QRScanSuccess.addedOrganizerKey(keyId: keyId, label: label)
                statusBanner = success.message
                return .success(success)
            }
        } catch {
            let message = Self.describeQRError(error)
            errorMessage = message
            return .failure(QRScanError(message: message))
        }
    }

    @discardableResult
    func handleURIString(_ raw: String) -> Result<String, Error> {
        switch handleScannedQRURI(raw) {
        case .success(let success):
            return .success(success.message)
        case .failure(let scanError):
            return .failure(scanError)
        }
    }

    private static func describeQRError(_ error: Error) -> String {
        if let qrError = error as? QRPayloadError {
            switch qrError {
            // 30f6662a: one plain message for every malformed link/code; the reason is not user-actionable.
            case .unsupportedVersion:
                return "This code is from a different LinkUp version. Update the app and try again."
            case .invalidURI, .unsupportedScheme, .unsupportedHost, .missingParameter, .invalidParameter:
                return "That link didn't work. Ask your friend to show their LinkUp code again."
            }
        }
        if let orgError = error as? OrganizerKeyError {
            switch orgError {
            case .storeFull:
                return "Too many organizers saved on this phone."
            case .invalidPublicKeyLength, .invalidPublicKeyHex, .invalidQRPayload:
                return "Invalid organizer key."
            case .bundledResourceNotFound:
                return "Organizer key not recognized."
            }
        }
        return error.localizedDescription
    }

    @discardableResult
    private func addOrUpdateFriend(
        userId: Data,
        name: String,
        ed25519PublicKey: Data? = nil,
        x25519PublicKey: Data? = nil
    ) -> PairedFriend {
        let friend: PairedFriend
        if let idx = pairedFriends.firstIndex(where: { $0.id == userId }) {
            pairedFriends[idx].displayName = name
            if let ed25519PublicKey {
                pairedFriends[idx].ed25519PublicKey = ed25519PublicKey
            }
            if let x25519PublicKey {
                pairedFriends[idx].x25519PublicKey = x25519PublicKey
            }
            friend = pairedFriends[idx]
        } else {
            let newFriend = PairedFriend(
                id: userId,
                displayName: name,
                pairedAt: Date(),
                ed25519PublicKey: ed25519PublicKey,
                x25519PublicKey: x25519PublicKey
            )
            pairedFriends.append(newFriend)
            friend = newFriend
        }
        seenNamesByUserId[userId] = name
        if let peerIdx = discoveredPeers.firstIndex(where: { $0.userId == userId }) {
            discoveredPeers[peerIdx].displayName = name
        }
        savePairedFriends()
        return friend
    }

    // MARK: - Persistence Helpers

    private static func defaultDedupStorageURL() -> URL? {
        let fm = FileManager.default
        guard let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseDir
            .appendingPathComponent("LinkUp", isDirectory: true)
            .appendingPathComponent("dedup-seen-set.json")
    }

    private static func defaultMessageHistoryStorageURL() -> URL? {
        defaultDedupStorageURL()?
            .deletingLastPathComponent()
            .appendingPathComponent("message-history-v1.json")
    }

    private static func defaultConsumedTokensStorageURL() -> URL? {
        defaultDedupStorageURL()?
            .deletingLastPathComponent()
            .appendingPathComponent("pairing-consumed-tokens-v1.json")
    }

    private static func loadOrCreateUserId(from defaults: UserDefaults) -> Data {
        if let saved = defaults.data(forKey: DefaultsKey.userId),
           PeerIdentity.isValidUserId(saved) {
            return saved
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        while true {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            if status == errSecSuccess {
                let candidate = Data(bytes)
                if PeerIdentity.isValidUserId(candidate) {
                    defaults.set(candidate, forKey: DefaultsKey.userId)
                    return candidate
                }
            }
        }
    }

    private static func loadOrCreateDisplayName(from defaults: UserDefaults) -> String {
        if let saved = defaults.string(forKey: DefaultsKey.displayName),
           !saved.isEmpty {
            return PeerIdentity.truncateDisplayName(saved)
        }
        let defaultName = PeerIdentity.truncateDisplayName(UIDevice.current.name)
        let finalName = defaultName.isEmpty ? "FestivalGoer" : defaultName
        defaults.set(finalName, forKey: DefaultsKey.displayName)
        return finalName
    }

    private static func loadPairedFriends(from defaults: UserDefaults) -> [PairedFriend] {
        guard let data = defaults.data(forKey: DefaultsKey.pairedFriends),
              let decoded = try? JSONDecoder().decode([PairedFriend].self, from: data) else {
            return []
        }
        return decoded
    }

    private func savePairedFriends() {
        if let data = try? JSONEncoder().encode(pairedFriends) {
            userDefaults.set(data, forKey: DefaultsKey.pairedFriends)
        }
    }

    private static func restoreScannedOrganizerKeys(
        into keyStore: OrganizerKeyStore,
        from defaults: UserDefaults
    ) {
        guard let data = defaults.data(forKey: DefaultsKey.scannedOrgKeys),
              let savedKeys = try? JSONDecoder().decode([OrganizerKey].self, from: data) else {
            return
        }
        for key in savedKeys {
            try? keyStore.addKey(key)
        }
    }

    private func persistScannedOrganizerKey(_ key: OrganizerKey) {
        var existing: [OrganizerKey] = []
        if let data = userDefaults.data(forKey: DefaultsKey.scannedOrgKeys),
           let decoded = try? JSONDecoder().decode([OrganizerKey].self, from: data) {
            existing = decoded
        }
        existing.removeAll { $0.keyId == key.keyId }
        existing.append(key)
        if let encoded = try? JSONEncoder().encode(existing) {
            userDefaults.set(encoded, forKey: DefaultsKey.scannedOrgKeys)
        }
    }

    // MARK: - Announcements Destination, Unread State, Key-Gated Compose & Notifications (LOW-5)

    var unreadAnnouncementsCount: Int {
        organizerAlerts.reduce(into: 0) { count, alert in
            if !readAnnouncementIds.contains(alert.id) {
                count += 1
            }
        }
    }

    func isAnnouncementUnread(_ alert: OrganizerBroadcast) -> Bool {
        !readAnnouncementIds.contains(alert.id)
    }

    func openAnnouncementsDestination() {
        if stagesNavigationPath.last != .announcements {
            stagesNavigationPath.append(.announcements)
        }
    }

    func closeAnnouncementsDestination() {
        stagesNavigationPath.removeAll { $0 == .announcements }
    }

    func setViewingAnnouncements(_ isViewing: Bool) {
        isViewingAnnouncements = isViewing
        if isViewing {
            markAllAnnouncementsRead()
            requestAnnouncementNotificationPermissionIfNeeded()
        }
    }

    func markAllAnnouncementsRead() {
        var changed = false
        for alert in organizerAlerts {
            if readAnnouncementIds.insert(alert.id).inserted {
                changed = true
            }
        }
        if changed {
            saveReadAnnouncementIds()
        }
    }

    func refreshAnnouncementNotificationStatus() {
        announcementNotificationClient.fetchAuthorizationStatus { [weak self] status in
            Task { @MainActor in
                self?.announcementNotificationStatus = status
                self?.notificationStatusKnown = true
                self?.startTransportIfFirstRunDone()
            }
        }
    }

    func requestAnnouncementNotificationPermissionIfNeeded() {
        announcementNotificationClient.fetchAuthorizationStatus { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.announcementNotificationStatus = status
                guard status == .notDetermined, !self.didRequestNotificationPermission else { return }
                self.didRequestNotificationPermission = true
                self.announcementNotificationClient.requestAuthorization { [weak self] granted in
                    Task { @MainActor in
                        self?.announcementNotificationStatus = granted ? .authorized : .denied
                    }
                }
            }
        }
    }

    private func postAnnouncementNotificationIfAuthorized(
        alert: OrganizerBroadcast,
        organizerLabel: String
    ) {
        // 30f6662a: notifications are release-facing too — no hop count or key label.
        let payload = AnnouncementNotificationPayload(
            identifier: "linkup.announcement.\(alert.id.hexString)",
            title: "✓ Official: \(organizerLabel)",
            body: "\(alert.text) · Official · no signal needed",
            announcementIdHex: alert.id.hexString
        )
        announcementNotificationClient.fetchAuthorizationStatus { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.announcementNotificationStatus = status
                guard status == .authorized else { return }
                self.announcementNotificationClient.schedule(payload, completion: nil)
            }
        }
    }

    var hasOrganizerSigningKey: Bool {
        unlockedOrganizerKey != nil
    }

    var canUseDemoOrganizerTestKey1: Bool {
        OrganizerAnnouncementSigner.hasDemoTestKey1(in: keyStore)
    }

    @discardableResult
    func unlockOrganizerSigningKey(seedHex: String) -> Result<UnlockedOrganizerSigningKey, OrganizerComposeError> {
        let result = OrganizerAnnouncementSigner.unlockSigningKey(seedHex: seedHex, in: keyStore)
        switch result {
        case let .success(unlocked):
            unlockedOrganizerKey = unlocked
            errorMessage = nil
            statusBanner = "Organizer mode on: \(unlocked.label)."
        case let .failure(error):
            errorMessage = error.userMessage
        }
        return result
    }

    func lockOrganizerSigningKey() {
        unlockedOrganizerKey = nil
        statusBanner = "Organizer mode off."
    }

    @discardableResult
    func sendOrganizerAnnouncement(
        text: String,
        ttlSec: UInt16 = BLEConstants.defaultMsgTTLSec,
        now: UInt32? = nil
    ) -> Result<LinkUpFrame, OrganizerComposeError> {
        guard let signingKey = unlockedOrganizerKey else {
            errorMessage = OrganizerComposeError.composeLocked.userMessage
            return .failure(.composeLocked)
        }
        let resolvedNow = now ?? UInt32(Date().timeIntervalSince1970)
        let result = OrganizerAnnouncementSigner.makeSignedAlertFrame(
            text: text,
            ttlSec: ttlSec,
            now: resolvedNow,
            signingKey: signingKey,
            keyStore: keyStore
        )
        switch result {
        case let .success(frame):
            relayEngine.originate(frame, now: UInt64(resolvedNow))
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let localAlert = OrganizerBroadcast(
                id: frame.msgId,
                keyId: signingKey.keyId,
                kind: BroadcastKind.alert.rawValue,
                text: trimmed,
                createdAt: Date(timeIntervalSince1970: TimeInterval(frame.createdAt)),
                hopTrace: [],
                verified: true
            )
            if !organizerAlerts.contains(where: { $0.id == localAlert.id }) {
                organizerAlerts.insert(localAlert, at: 0)
            }
            if readAnnouncementIds.insert(localAlert.id).inserted {
                saveReadAnnouncementIds()
            }
            bleManager.notifyNewEligibleFrame(for: nil)
            errorMessage = nil
            statusBanner = "Announcement sent."
            return .success(frame)
        case let .failure(error):
            errorMessage = error.userMessage
            return .failure(error)
        }
    }

    private static func loadReadAnnouncementIds(from defaults: UserDefaults) -> Set<Data> {
        guard let hexIds = defaults.stringArray(forKey: DefaultsKey.readAnnouncementIds) else {
            return []
        }
        return Set(hexIds.compactMap { Data(hexString: $0) })
    }

    private func saveReadAnnouncementIds() {
        let encoded = readAnnouncementIds.map(\.hexString).sorted()
        userDefaults.set(encoded, forKey: DefaultsKey.readAnnouncementIds)
    }
}
