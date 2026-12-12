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
    var onHeadingUpdate: ((Double, Double) -> Void)?
    /// CAL-3: location fixes for the offline stage geofence (stays on the device).
    var onLocationUpdate: ((CLLocation) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.headingFilter = 2
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 5
    }

    private var running = false
    private var locationRunning = false
    private var headingRunning = false
    /// RADAR-3 §3.1: true only inside the background location window.
    private(set) var backgroundWindowOpen = false

    func start() {
        guard !running else { return }
        running = true
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        startHeading()
        // CAL-3: with When-In-Use permission, fixes place the phone inside a stage polygon. No permission →
        // no fixes → crowd shown as "Near you" without a stage. LOW-6: the Report button and the 50 m prompt
        // need fixes too, also on devices without a compass (so location no longer waits for heading).
        startLocation()
    }

    func stop() {
        running = false
        setBackgroundWindow(false, inForeground: true)
        manager.stopUpdatingHeading()
        headingRunning = false
        manager.stopUpdatingLocation()
        locationRunning = false
    }

    /// RADAR-3 §3.1 (human-lead decision): background GPS only inside the window (sharing ON + "Always" +
    /// a keyed friend seen ≤ 60 s). `allowsBackgroundLocationUpdates` is true only inside it, so the app keeps
    /// receiving fixes when it goes to the background; outside it, background updates are stopped.
    /// Never requests "Always".
    func setBackgroundWindow(_ open: Bool, inForeground: Bool) {
        let allowed = open && hasAlwaysAuthorization
        if allowed != backgroundWindowOpen {
            backgroundWindowOpen = allowed
            if allowed {
                manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
                // r5 (a): no distance filter inside the window, so a phone standing still keeps a fresh fix.
                manager.distanceFilter = kCLDistanceFilterNone
                manager.pausesLocationUpdatesAutomatically = false
                manager.showsBackgroundLocationIndicator = true
                manager.allowsBackgroundLocationUpdates = true
            } else {
                manager.allowsBackgroundLocationUpdates = false
                manager.showsBackgroundLocationIndicator = false
                manager.pausesLocationUpdatesAutomatically = true
            }
        }
        guard running else { return }
        if inForeground {
            startHeading()
            startLocation()
        } else {
            // No compass in the background; GPS only inside the window.
            if headingRunning { manager.stopUpdatingHeading(); headingRunning = false }
            if allowed {
                startLocation()
            } else if locationRunning {
                manager.stopUpdatingLocation()
                locationRunning = false
            }
        }
    }

    /// r5 (#4682): continuous fixes (no distance filter) while the radar is open or a friend is nearby with
    /// sharing ON (foreground), and inside the background location window (§3.1, decision (a)). With the 5 m
    /// filter a phone standing still gets no new fix, its own fix ages past 10 s, and nothing is plotted/sent.
    func setContinuousFixes(_ on: Bool) {
        let filter = on ? kCLDistanceFilterNone : 5
        if manager.distanceFilter != filter { manager.distanceFilter = filter }
    }

    /// r6 Find mode: best-for-navigation fixes, no distance filter (≈ 1 Hz). Off → back to ten-meter accuracy.
    func setFindMode(_ on: Bool) {
        let accuracy = on ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyNearestTenMeters
        if manager.desiredAccuracy != accuracy { manager.desiredAccuracy = accuracy }
        if on { setContinuousFixes(true) }
    }

    private func startHeading() {
        guard !headingRunning, CLLocationManager.headingAvailable() else { return }
        manager.startUpdatingHeading()
        headingRunning = true
    }

    private func startLocation() {
        guard !locationRunning else { return }
        manager.startUpdatingLocation()
        locationRunning = true
    }

    /// RADAR-3 §3.1: proximity sharing in the background only with an existing "Always" grant (never requested).
    var hasAlwaysAuthorization: Bool {
        manager.authorizationStatus == .authorizedAlways
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let last = locations.last { onLocationUpdate?(last) }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        onHeadingUpdate?(heading, newHeading.headingAccuracy)
    }
}

// MARK: - QR Scan Results

enum QRScanSuccess: Equatable, Sendable {
    case pairedFriend(PairedFriend)
    case pairingRequested(peerDisplayName: String)
    case addedOrganizerKey(keyId: UInt8, label: String)
    /// AUDIT-2 (e9d18722): scanned organizer key staged until the attendee confirms it.
    case organizerKeyNeedsConfirmation(label: String)

    var message: String {
        switch self {
        case .pairedFriend(let friend):
            return "Added \(friend.displayName) as a friend."
        case .pairingRequested(let peerDisplayName):
            return "Sending friend request to \(peerDisplayName)…"
        case let .addedOrganizerKey(_, label):
            // 30f6662a: no key number on release screens.
            return "Added organizer: \(label)."
        case let .organizerKeyNeedsConfirmation(label):
            return "Confirm organizer \(label) before it is added."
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
    @Published var bluetoothAvailability: BluetoothAvailability = .starting
    /// Attendee wording for the Bluetooth state (30f6662a); `bleStatusDetail` keeps the scan/advertise split
    /// for the debug-only Developer screen.
    @Published var bleStatusText: String = "Bluetooth starting…"
    @Published private(set) var bleStatusDetail: String = "starting"
    @Published var headingDegrees: Double = 0
    @Published var headingAccuracyDegrees: Double = -1
    @Published var headingConeSpreadDegrees: Double = HeadingSmoother.coneSpreadDegrees(forAccuracy: -1)
    @Published var radarDirectionSources: [Data: RadarDirectionSource] = [:]
    /// RADAR-2: friend currently receiving a fresh UWB NI fix (drives the "Precise" badge in RadarView).
    @Published private(set) var uwbPreciseFriendId: Data? = nil
    /// RADAR-2: current Nearby Interaction state (`.bluetooth` whenever flag is OFF or session inactive).
    @Published private(set) var uwbRangingState: PrecisionRanging.State = .bluetooth
    private var headingSmoother = HeadingSmoother()
    /// RADAR-2: coordinates Nearby Interaction UWB behind `linkup.radar2Uwb.v1` (default OFF).
    private(set) var uwbCoordinator: RadarUWBCoordinator!
    private var uwbStartTask: Task<Void, Never>?
    @Published var discoveredPeers: [RadarPeer] = []
    @Published var peerHopTraces: [Data: [Data]] = [:]
    /// CAL-1: devices seen in the last 2-minute window (not cumulative).
    @Published var hllCrowdCount: Int = 0
    /// CAL-1: what the UI shows for "people around now" ("—" until enough foreground scanning / devices).
    @Published private(set) var crowdDisplay: CrowdDisplay = .insufficient(devices: 0)
    /// Range last written to the shared stage store (widget), so it is only rewritten on change.
    private var storedPeopleRange: String?
    /// Stage the local crowd estimate was last written to (nil = none).
    private var storedCrowdStage: String?

    /// CAL-1 crowd chip text for release screens: the people range, "—" with too little data,
    /// or "Crowd estimate unavailable" with Bluetooth off. Never a single people number.
    var crowdChipText: String {
        ReleaseWording.peopleRange(crowdDisplay.rangeText, bluetoothOn: blePoweredOn)
    }
    /// CAL-3: local crowd level 0…4 from the close ring (after hysteresis), `nil` without enough data.
    @Published private(set) var localCrowdLevel: Int?
    /// CAL-3: stage whose polygon contains the latest location fix; `nil` → "Near you".
    @Published private(set) var crowdStageName: String?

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

    /// AUDIT-2 (e9d18722): organizer key scanned from a QR code, waiting for the attendee's
    /// confirmation (label + fingerprint). Nothing is stored while this is set.
    @Published var pendingOrganizerKeyImport: PendingOrganizerKeyImport?
    @Published var stages: [StageUpdateRecord] = []
    @Published var stagesNavigationPath: [StagesDestination] = []
    /// VENUE-HALO: multi-venue catalog & active venue selection (manual override or GPS auto-select).
    @Published private(set) var venueCatalog: VenueCatalogDocument
    @Published var manualVenueId: String? = nil
    @Published private(set) var activeVenueSelection: VenueSelection
    private var lastVenueGPSFix: (lat: Double, lon: Double)?
    /// MEET-1: set by "Open on map"; the Stages map consumes it (camera + pin) and clears it.
    @Published var mapFocusRequest: MapFocusRequest?
    @Published private(set) var readAnnouncementIds: Set<Data> = []
    @Published private(set) var unlockedOrganizerKey: UnlockedOrganizerSigningKey?
    /// LOW-6: active and Confirmed issue reports for the map (orange dots) and the organizer list.
    @Published private(set) var issueReportPins: [IssueReportPin] = []
    /// LOW-6 §5: whether the Report button can be used (fresh GPS fix inside the festival, rate limit).
    @Published private(set) var issueReportAvailability: IssueReportAvailability = .noFix
    /// LOW-6 §5: "Is this still valid?" for a report within 50 m, asked once per report.
    @Published private(set) var issueReportPrompt: IssueReportPin?
    /// HEAT-2: "Share crowd data" (docs/spec/HEAT.md §2 rule 1). Default OFF (opt-in, HEAT.md §8.2 proposal).
    @Published var shareCrowdData: Bool {
        didSet { userDefaults.set(shareCrowdData, forKey: DefaultsKey.shareCrowdData) }
    }
    /// RADAR-3 (docs/spec/RADAR-3.md §3): "Share my position with friends nearby". Default OFF until accepted.
    /// Turning it OFF sends one encrypted FLAG_STOP to nearby friends that recently got our position.
    @Published var shareLocationNearby: Bool {
        didSet {
            userDefaults.set(shareLocationNearby, forKey: DefaultsKey.shareLocationNearby)
            if oldValue && !shareLocationNearby {
                sendRadar3Stops()
                sendRadar3NetStops()
            }
            // UPLINK-IOS: this switch is also the NET-LOC opt-in (§NET), applied after the one last FLAG_STOP
            // PUT so that opting out leaves no mailbox with our coordinates. OFF = no PUT and no GET at all.
            netLocClient.setOptedIn(shareLocationNearby)
            if !oldValue && shareLocationNearby { radar3Tick() }
            refreshRadar3BackgroundLocation()
        }
    }
    /// RADAR-3 §3: one-time prompt the first time the radar opens with sharing OFF and a keyed friend.
    @Published private(set) var radar3SharePromptPending = false
    /// RADAR-3: the radar screen is on screen (set by `RadarView`).
    @Published private(set) var isRadarVisible = false
    /// HEAT-2: heatmap layer on the map (on/off button), on by default.
    @Published var showsHeatmapLayer: Bool {
        didSet { userDefaults.set(showsHeatmapLayer, forKey: DefaultsKey.showsHeatmapLayer) }
    }
    /// HEAT-2: one row per heat zone (organizer level > snapshot level > unknown).
    @Published private(set) var heatmapZoneLevels: [HeatmapZoneLevel] = []
    /// HEAT-2: newest `updated_at` / `snapshot_at` behind the levels shown, nil with nothing to show.
    @Published private(set) var heatmapUpdatedAt: Date?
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
    /// RADAR-3: LOC 0x04 crypto, seq counters and the RAM-only per-friend radar state.
    let locationSharing: LocationSharingEngine
    let relayEngine: RelayEngine
    let bleManager: LinkUpBLEManager
    let stageStore: SharedStageStore
    /// CAL-1: ring of 8 × 15 s sketches; replaces the cumulative sketch that never forgot rotated addresses.
    private var windowedCrowd = WindowedCrowdEstimator()
    #if DEBUG
    /// CAL-4: per-15 s calibration records (DEBUG builds only), see docs/CALIBRATION_PLAN.md.
    private var calibrationRecorder = CalibrationRecorder()
    let calibrationLog = CalibrationLogFile()
    #endif
    private var crowdRefreshTimer: Timer?
    /// TE-1 / LOG-v1 relay counters: `relay_stats` every 60 s while the transport runs.
    private var relayStatsTimer: Timer?
    /// RADAR-3: 1 s policy tick (cheap; sending is rate-limited per friend by `Radar3.senderDecision`).
    private var radar3Timer: Timer?

    // MARK: RADAR r6 state (9ba33e47): friend as a point, Find mode

    /// Own fixes of the last few seconds for `Radar6.smoothFixes` (RAM only, never logged / persisted).
    private var radar6OwnHistory: [Radar6.Fix] = []
    /// Friends' received fixes (BLE LOC or NET) for smoothing; `maxAge` = 45 s BLE / 60 s NET. RAM only.
    private var radar6PeerHistory: [Data: [(fix: Radar6.Fix, maxAge: Double, viaInternet: Bool)]] = [:]
    /// Friend currently open in Find mode (full screen), nil otherwise.
    @Published private(set) var findFriendId: Data?
    /// Kalman-smoothed RSSI of the found friend (last 10 s) for warmer / colder.
    private(set) var findRssiSamples: [(t: Double, rssi: Double)] = []
    private var findUsedUWB = false
    private var findUWBTask: Task<Void, Never>?
    private(set) var radar6FindSessions = 0
    private(set) var radar6FindUWBUsed = 0
    private(set) var radar6PointTicks = 0
    private(set) var radar6ListTicks = 0
    #if DEBUG
    /// UI tests: `-LinkUpUITestRadar6` seeds fake friends (no BLE, no location prompt).
    let radar6UITestFixture = ProcessInfo.processInfo.arguments.contains("-LinkUpUITestRadar6")
    private var radar6FixtureTimer: Timer?
    #endif
    /// RADAR-3 §7 LOG-v1 counters (cumulative, in `relay_stats`; never coordinates).
    private(set) var radar3LocTx = 0
    private(set) var radar3LocRx = 0
    private(set) var radar3LocDrop = 0
    /// NET-LOC (§NET) counters for relay_stats (never coordinates, mailbox ids or bodies).
    private(set) var radar3NetTx = 0
    private(set) var radar3NetRx = 0
    private(set) var radar3NetDrop = 0
    /// NET-LOC: friends currently drawn from a mailbox fix → its age in seconds ("via internet · N s").
    @Published private(set) var radar3NetAgeSec: [Data: UInt32] = [:]
    /// NET-LOC transport (docs/spec/RADAR-3.md §NET). Opt-in, never on by itself: inert until the user turns
    /// "Share my position with friends nearby" on (§3, OFF by default) *and* the build configures a base URL.
    /// The host comes from `CloudBackend` (`LinkUpNetLocBaseURL`, set once in ios/project.yml); no host here.
    private let netLocClient: NetLocClient
    /// #4569: why no LOC was sent (cumulative friend-ticks per reason; never coordinates).
    private(set) var radar3SkipCounts: [String: Int] = [:]
    static let relayStatsIntervalSec: TimeInterval = 60
    private var lastCrowdTick: Date?
    private var lastCrowdWidgetReload: Date = .distantPast
    private var stageCrowdAggregator = StageCrowdAggregator()
    /// CAL-2: per-peer p75 prefilter + dtSec Kalman + RSSI bands.
    private var rssiTrackersByPeer: [Data: Cal2RssiTracker] = [:]
    /// Bucket of the last batcher drain (see ingestFinishedBucketAdverts).
    private var lastAdvertFlushEpoch: Int64?
    /// CAL-3: adverts are collected on the BLE queue and drained by the 2 s refresh (no Task per advert).
    /// DEBUG keeps raw samples so the CAL-4 calibration log still sees every advert.
    #if DEBUG
    private let advertBatcher = PassiveAdvertBatcher(keepsSamples: true)
    #else
    private let advertBatcher = PassiveAdvertBatcher()
    #endif
    /// CAL-3: same 2-minute ring, fed only with close-ring adverts (≥ −70 dBm after the offset).
    private var closeRingCrowd = WindowedCrowdEstimator()
    private var crowdLevelHysteresis = CrowdLevelHysteresis()
    private let stageGeofence = StageGeofence.bundled
    private var lastLocation: CLLocation?
    // LOW-6 issue reports (docs/spec/LOW-6.md §4, §5)
    private var issueReportStore = IssueReportStore()
    private let anonymousReportKeyStore: AnonymousReportKeyStoring
    private lazy var anonymousReportSourceId: Data = IssueReportCodec.sourceId(
        for: anonymousReportKeyStore.loadOrCreate().publicKey.rawRepresentation
    )
    /// created_at of the REPORTs this phone sent (sender-side rate limit), persisted.
    private var ownIssueReportTimes: [UInt32] = []
    /// report_id → report expires_at, persisted until expiry.
    private var votedIssueReportIds: [Data: UInt32] = [:]
    private var promptedIssueReportIds: [Data: UInt32] = [:]
    /// Verified REPORT/VOTE/RESOLVE frames in arrival order (hex, expires_at), replayed on launch.
    private var storedIssueReportFrames: [(hex: String, expiresAt: UInt32)] = []
    private static let maxStoredIssueReportFrames = 1_024
    // HEAT-2 crowd heatmap (docs/spec/HEAT.md)
    /// Fixed Nibiru zones (fixtures/map/heat_zones.json), nil if the resource is missing.
    let heatZones: HeatZonesDocument?
    private var heatmapStore = HeatmapClientStore()
    /// POST /crowd + GET /heatmap (`HeatmapSyncClient`) when the build has a crowd server; nil otherwise.
    /// Whether it may actually be used is a separate, runtime consent gate (`heatmapSyncAllowed`).
    private let heatmapSync: HeatmapSyncService?
    private var lastCrowdUplinkAt: UInt64?
    private var lastHeatmapFetchAt: UInt64?
    private var heatmapSyncInFlight = false
    /// A location fix older than this no longer places the phone at a stage.
    private static let maxLocationAgeSec: TimeInterval = 120

    private let userDefaults: UserDefaults
    private let announcementNotificationClient: AnnouncementNotificationClient
    private let messageNotificationPoster: MessageNotificationPosting
    private let forceQuitNotifications: ForceQuitNotificationCoordinator
    private var lifecycleObservers: [NSObjectProtocol] = []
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
        static let issueReportFrames = "linkup.issueReportFrames.v1"
        static let ownIssueReportTimes = "linkup.ownIssueReportTimes.v1"
        static let votedIssueReportIds = "linkup.votedIssueReportIds.v1"
        static let promptedIssueReportIds = "linkup.promptedIssueReportIds.v1"
        static let shareCrowdData = "linkup.shareCrowdData.v1"
        static let showsHeatmapLayer = "linkup.showsHeatmapLayer.v1"
        static let shareLocationNearby = "linkup.radar3.shareNearby.v1"
        static let radar3PromptSeen = "linkup.radar3.promptSeen.v1"
        // ORG-IOS (task f0ff4363): /device/v1 state.
        static let shareIssueReportsOnline = "linkup.org.shareReportsOnline.v1"
        static let organizerDeviceToken = "linkup.org.deviceToken.v1"
        static let serverResolvedReportIds = "linkup.org.serverResolvedReportIds.v1"
        static let announcementSyncState = "linkup.org.announcementSync.v1"
    }

    init(
        userDefaults: UserDefaults = .standard,
        dedupStorageURL: URL? = nil,
        messageHistoryStorageURL: URL? = nil,
        consumedTokensStorageURL: URL? = nil,
        deviceKeyStore: DeviceKeyStore? = nil,
        announcementNotificationClient: AnnouncementNotificationClient? = nil,
        messageNotificationPoster: MessageNotificationPosting? = nil,
        forceQuitNotificationScheduler: ForceQuitNotificationScheduling? = nil,
        anonymousReportKeyStore: AnonymousReportKeyStoring? = nil,
        venueCatalog: VenueCatalogDocument = VenueCatalogDocument.loadBundled(),
        heatmapSyncService: HeatmapSyncService? = nil,
        heatZones: HeatZonesDocument? = nil,
        uwbCoordinator: RadarUWBCoordinator? = nil,
        organizerDeviceAPI: OrganizerDeviceAPI? = nil,
        deviceOutboxFileURL: URL? = nil
    ) {
        self.venueCatalog = venueCatalog
        self.activeVenueSelection = VenueSelector.selectVenue(venueCatalog)
        self.userDefaults = userDefaults
        let underTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.autoStartsTransport = !underTests
        self.anonymousReportKeyStore = anonymousReportKeyStore
            ?? (underTests ? InMemoryAnonymousReportKeyStore() : KeychainAnonymousReportKeyStore())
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
        let forceQuitScheduler: ForceQuitNotificationScheduling
        if let forceQuitNotificationScheduler {
            forceQuitScheduler = forceQuitNotificationScheduler
        } else if underTests {
            forceQuitScheduler = NoopForceQuitNotificationScheduler()
        } else {
            forceQuitScheduler = UserNotificationForceQuitScheduler()
        }
        self.forceQuitNotifications = ForceQuitNotificationCoordinator(scheduler: forceQuitScheduler)
        self.notificationStepDone = userDefaults.bool(forKey: DefaultsKey.notificationStepDone)
        self.hideMessagePreviews = userDefaults.bool(forKey: DefaultsKey.hideMessagePreviews)
        self.shareCrowdData = userDefaults.bool(forKey: DefaultsKey.shareCrowdData)
        let storedShareLocationNearby = userDefaults.bool(forKey: DefaultsKey.shareLocationNearby)
        self.shareLocationNearby = storedShareLocationNearby
        // UPLINK-IOS: the host comes from the build (`LinkUpNetLocBaseURL` ← `LINKUP_CLOUD_BASE_URL`), the
        // opt-in from the switch above. Both must hold, and the switch is OFF by default.
        self.netLocClient = NetLocClient(
            baseURLString: Bundle.main.object(forInfoDictionaryKey: CloudBackend.baseURLInfoKey) as? String,
            optedIn: storedShareLocationNearby
        )
        self.showsHeatmapLayer = userDefaults.object(forKey: DefaultsKey.showsHeatmapLayer) as? Bool ?? true
        self.heatZones = heatZones ?? HeatZonesDocument.loadBundled()
        // UPLINK-IOS: a real crowd transport as soon as the build has a host. Consent is checked per round by
        // `heatmapSyncAllowed`, so having the object is not permission to use it. Tests inject their own mock
        // and never get a real URLSession.
        let cloudBaseURL: URL? = underTests ? nil : CloudBackend.baseURL()
        self.heatmapSync = heatmapSyncService
            ?? cloudBaseURL.map { HeatmapSyncClient(baseURL: $0) as HeatmapSyncService }
        // ORG-IOS: the `/device/v1` client exists only when this build has a cloud host (`CloudBackend`, i.e.
        // CONTRACT v0's https://linkup.zuik.us.to), and never in unit tests unless a stub is injected.
        let deviceClient: OrganizerDeviceAPI? = organizerDeviceAPI
            ?? (underTests ? nil : CloudBackend.baseURL().map { OrganizerDeviceClient(baseURL: $0) })
        self.organizerDeviceAPI = deviceClient
        let storedDeviceToken = userDefaults.string(forKey: DefaultsKey.organizerDeviceToken)
        self.deviceToken = storedDeviceToken
        (deviceClient as? OrganizerDeviceClient)?.deviceToken = storedDeviceToken
        let outbox = DeviceReportOutbox(
            fileURL: deviceOutboxFileURL
                ?? (userDefaults === UserDefaults.standard ? Self.defaultDeviceOutboxStorageURL() : nil)
        )
        self.deviceReportOutbox = outbox
        self.announcementSync = OrganizerAnnouncementSyncState.decode(
            userDefaults.data(forKey: DefaultsKey.announcementSyncState)
        )
        self.serverResolvedReportIds = Self.loadResolvedReportIds(userDefaults)
        self.shareIssueReportsOnline = userDefaults.object(forKey: DefaultsKey.shareIssueReportsOnline) as? Bool ?? true
        self.deviceOutboxCount = outbox.count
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
        let keysInKeychain: Bool
        if let deviceKeyStore {
            resolvedDeviceKeys = deviceKeyStore
            keysInKeychain = false
        } else if userDefaults === UserDefaults.standard
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            resolvedDeviceKeys = DeviceKeyStore.loadOrCreateFromKeychain()
            keysInKeychain = true
        } else {
            resolvedDeviceKeys = DeviceKeyStore()
            keysInKeychain = false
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
        self.locationSharing = LocationSharingEngine(
            ownId: storedUserId,
            deviceKeys: resolvedDeviceKeys,
            sequenceKeychainService: keysInKeychain ? DeviceKeyStore.keychainService : nil
        )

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
        restoreIssueReports(now: UInt32(Date().timeIntervalSince1970))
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

        if !underTests {
            // NOTIF-2: only applicationWillTerminate. UIScene.didDisconnectNotification is NOT used:
            // iOS also disconnects a scene to free memory while the process (and BLE) keeps running,
            // which would post a false "LinkUp is closed". The coordinator arms after onboarding.
            let coordinator = forceQuitNotifications
            lifecycleObservers.append(
                NotificationCenter.default.addObserver(
                    forName: UIApplication.willTerminateNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    coordinator.scheduleIfNeeded()
                }
            )
        }

        self.uwbCoordinator = uwbCoordinator ?? RadarUWBCoordinator(
            userDefaults: userDefaults,
            exchange: nil,
            isPairedFriend: { [weak self] id in self?.isPaired(id) ?? false }
        )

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
        #if DEBUG
        if radar6UITestFixture { return .done }
        #endif
        return FirstRunSequencer.step(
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
        // ORG-IOS: a new announcement or a resolved report should not wait for the next 60 s tick.
        if active { organizerSyncTick() }
        refreshRadar3BackgroundLocation()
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

    /// MEET-1 "Open on map": switch to the Stages tab's map and focus the camera on the place.
    func openOnMap(_ place: MeetLink.Place) {
        stagesNavigationPath.removeAll()
        selectedTab = .stages
        mapFocusRequest = MapFocusRequest(place: place)
    }

    // MARK: - Multi-Venue Selection (VENUE-HALO)

    var activeVenue: VenueEntry { activeVenueSelection.venue }
    var activeVenueHasHeatmap: Bool { activeVenueSelection.hasHeatmap }
    var activeVenueStages: [String] { activeVenueSelection.stages }

    func selectManualVenue(_ venueId: String?) {
        manualVenueId = venueId
        recomputeVenueSelection()
    }

    func updateVenueSelectionForGPS(lat: Double, lon: Double) {
        lastVenueGPSFix = (lat: lat, lon: lon)
        recomputeVenueSelection()
    }

    private func recomputeVenueSelection() {
        let updated = VenueSelector.selectVenue(
            venueCatalog,
            gpsFix: lastVenueGPSFix,
            manualVenueId: manualVenueId
        )
        if updated != activeVenueSelection {
            activeVenueSelection = updated
        }
    }

    private func notifyIncomingMessage(_ message: ChatMessage, isNew: Bool) {
        let input = MessageNotificationPolicy.Input(
            msgIdHex: message.id.hexString,
            senderId: message.senderId,
            text: MeetLink.previewText(message.text),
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
        #if DEBUG
        if radar6UITestFixture {
            startRadar6Fixture()
            return
        }
        #endif
        forceQuitNotifications.enable()
        bleManager.start()
        headingMonitor.start()
        refreshAnnouncementNotificationStatus()
        startCrowdRefresh()
        startRelayStats()
        startRadar3Timer()
        startOrganizerSync()
    }

    func stop() {
        guard started else { return }
        started = false
        pairingTimer?.invalidate()
        pairingTimer = nil
        bleManager.stop()
        headingMonitor.stop()
        crowdRefreshTimer?.invalidate()
        crowdRefreshTimer = nil
        relayStatsTimer?.invalidate()
        relayStatsTimer = nil
        organizerSyncTimer?.invalidate()
        organizerSyncTimer = nil
        radar3Timer?.invalidate()
        radar3Timer = nil
        lastCrowdTick = nil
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

    /// Rechecks CoreBluetooth radio availability (called on foreground return / return from Settings,
    /// or directly with an `overrideState` in tests).
    func refreshBluetoothState(overrideState: CBManagerState? = nil) {
        if let overrideState {
            applyBluetoothState(
                overrideState,
                scanning: bleManager.isScanning,
                advertising: bleManager.isAdvertising
            )
        } else {
            bleManager.refreshRadioState()
        }
    }

    private func applyBluetoothState(_ state: CBManagerState, scanning: Bool, advertising: Bool) {
        bluetoothAvailability = BluetoothAvailability(cbState: state)
        blePoweredOn = (state == .poweredOn)
        switch state {
        case .poweredOn:
            bleStatusText = "Bluetooth on"
            bleStatusDetail = "poweredOn · scan=\(scanning) · adv=\(advertising)"
        case .poweredOff:
            bleStatusText = "Bluetooth is off"
            bleStatusDetail = "poweredOff"
        case .unauthorized:
            bleStatusText = "Allow Bluetooth in Settings"
            bleStatusDetail = "unauthorized"
        case .unsupported:
            bleStatusText = "Bluetooth unavailable on this phone"
            bleStatusDetail = "unsupported"
        default:
            bleStatusText = "Bluetooth starting…"
            bleStatusDetail = "state=\(state.rawValue)"
        }
    }

    // MARK: - RADAR-1 Heading & Direction

    func applyHeadingUpdate(rawDegrees: Double, accuracyDegrees: Double) {
        let sample = headingSmoother.update(rawHeadingDegrees: rawDegrees, accuracyDegrees: accuracyDegrees)
        headingDegrees = sample.degrees
        headingAccuracyDegrees = sample.accuracyDegrees
        headingConeSpreadDegrees = sample.coneSpreadDegrees
        uwbCoordinator?.updateHeading(degrees: sample.degrees)
    }

    func directionSource(for peer: RadarPeer) -> RadarDirectionSource {
        radarDirectionSources[peer.userId] ?? .rssiOnly(distanceMeters: peer.estimatedMeters)
    }

    // MARK: - RADAR-3 Friend GPS on the radar (docs/spec/RADAR-3.md; never on the map)

    /// Called by `RadarView` on appear / disappear.
    func setRadarVisible(_ visible: Bool) {
        guard isRadarVisible != visible else { return }
        isRadarVisible = visible
        if visible {
            if !shareLocationNearby,
               !userDefaults.bool(forKey: DefaultsKey.radar3PromptSeen),
               pairedFriends.contains(where: { $0.x25519PublicKey != nil }) {
                radar3SharePromptPending = true
            }
            radar3Tick()
        }
    }

    /// One-time prompt answer: [Share] turns sharing ON; [Not now] is remembered either way.
    func answerRadar3SharePrompt(share: Bool) {
        userDefaults.set(true, forKey: DefaultsKey.radar3PromptSeen)
        radar3SharePromptPending = false
        if share { shareLocationNearby = true }
    }

    private func startRadar3Timer() {
        radar3Timer?.invalidate()
        radar3Timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.radar3Tick()
            }
        }
    }

    /// Seconds since the friend's last BLE sighting, or nil when it is not in the discovered list.
    func radar3SeenAgo(_ friendId: Data, now: Date) -> Double? {
        discoveredPeers.first(where: { $0.userId == friendId }).map { max(0, now.timeIntervalSince($0.lastSeen)) }
    }

    private func radar3OwnPosition(now: Date) -> Radar3.OwnPosition? {
        guard let location = lastLocation, location.horizontalAccuracy > 0 else { return nil }
        return Radar3.OwnPosition(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyMeters: location.horizontalAccuracy,
            ageSec: now.timeIntervalSince(location.timestamp)
        )
    }

    /// Runs `Radar3.senderDecision` for every keyed friend, sends what is due, and refreshes the radar sources.
    func radar3Tick(now: Date = Date()) {
        let ts = UInt32(now.timeIntervalSince1970)
        locationSharing.pruneExpired(now: ts)
        let foreground = isInForeground
        let own = radar3OwnPosition(now: now)
        for friend in pairedFriends {
            guard let xpk = friend.x25519PublicKey else {
                radar3CountSkip("no_key")
                continue
            }
            let input = Radar3.SenderInput(
                now: ts,
                sharingEnabled: shareLocationNearby,
                radarOpen: isRadarVisible && foreground,
                appForeground: foreground,
                backgroundLocation: headingMonitor.hasAlwaysAuthorization,
                friendHasKey: true,
                friendSeenAgo: radar3SeenAgo(friend.id, now: now),
                lastTxAt: locationSharing.lastTxAt[friend.id],
                reqUntil: locationSharing.entry(for: friend.id)?.reqUntil,
                ownFix: own.map { Radar3.OwnFixState(ageSec: $0.ageSec, accuracyMeters: $0.accuracyMeters) },
                findMode: findFriendId == friend.id && foreground,
                lastReqAt: locationSharing.entry(for: friend.id)?.lastReqAt
            )
            let decision = Radar3.senderDecision(input)
            if case let .skip(reason) = decision { radar3CountSkip(reason) }
            guard case let .send(flags, coords, _) = decision else { continue }
            let position = coords ? own.map { (latitude: $0.latitude, longitude: $0.longitude, accuracyMeters: $0.accuracyMeters) } : nil
            guard let frame = locationSharing.makeFrame(to: friend.id, peerXpk: xpk, flags: flags, coords: position, now: ts) else {
                radar3SkipCounts["loc_skip_buildfail", default: 0] += 1
                continue
            }
            originateLoc(frame)
        }
        radar3NetTick(now: now, own: own, foreground: foreground)
        refreshRadar3Sources(now: now)
        refreshRadar3BackgroundLocation(now: now)
        radar6CountTick(now: now)
    }

    // MARK: - NET-LOC (docs/spec/RADAR-3.md §NET): the same LOC ciphertext through a blind mailbox

    /// `NetLoc.netDecision` per keyed friend: PUT our sealed `LOC` and/or GET the friend's mailbox.
    private func radar3NetTick(now: Date, own: Radar3.OwnPosition?, foreground: Bool) {
        guard netLocClient.isEnabled else { return }
        let ts = UInt32(now.timeIntervalSince1970)
        let online = netLocClient.isOnline
        for friend in pairedFriends {
            guard let xpk = friend.x25519PublicKey else { continue }
            let decision = NetLoc.netDecision(NetLoc.DecisionInput(
                now: ts,
                netEnabled: true,
                online: online,
                appForeground: foreground,
                friendHasKey: true,
                friendInBle: (radar3SeenAgo(friend.id, now: now) ?? .infinity) <= Radar3.proximityWindowSec,
                sharingEnabled: shareLocationNearby,
                radarOpen: isRadarVisible && foreground,
                netReqUntil: locationSharing.netEntry(for: friend.id)?.netReqUntil,
                ownFix: own.map { Radar3.OwnFixState(ageSec: $0.ageSec, accuracyMeters: $0.accuracyMeters) },
                lastPutAt: locationSharing.lastNetPutAt[friend.id],
                lastGetAt: locationSharing.lastNetGetAt[friend.id]
            ))
            if let put = decision.put {
                let position = put.coords
                    ? own.map { (latitude: $0.latitude, longitude: $0.longitude, accuracyMeters: $0.accuracyMeters) }
                    : nil
                if let p = locationSharing.makeNetPut(to: friend.id, peerXpk: xpk, flags: put.flags, coords: position, now: ts) {
                    netLocClient.put(path: p.path, body: p.body)
                    radar3NetTx += 1
                }
            }
            if decision.get {
                locationSharing.markNetGet(friend.id, now: ts)
                let friendId = friend.id
                for path in locationSharing.netReaderPaths(from: friendId, peerXpk: xpk, now: ts) {
                    netLocClient.get(path: path) { [weak self] data in
                        guard let data else { return }
                        Task { @MainActor in self?.handleNetBody(data, from: friendId) }
                    }
                }
            }
        }
    }

    private func handleNetBody(_ data: Data, from friendId: Data, now: Date = Date()) {
        let ts = UInt32(now.timeIntervalSince1970)
        guard case let .success(body) = NetLoc.parseBody(json: data) else {
            radar3NetDrop += 1
            return
        }
        let xpk = pairedFriends.first(where: { $0.id == friendId })?.x25519PublicKey
        switch locationSharing.handleNetBody(body, from: friendId, senderXpk: xpk, now: ts) {
        case let .success(p):
            radar3NetRx += 1
            if p.isRequest {
                radar3Tick() // answer right away (the NET put is still rate-limited to 15 s)
            } else {
                refreshRadar3Sources(now: now)
            }
        case .failure(.unchangedMid):
            break // §NET.4 rule 6: same blob polled again, not a drop
        case .failure:
            radar3NetDrop += 1
        }
    }

    /// Toggle ON → OFF: one NET `FLAG_STOP` to every mailbox that got our coordinates in the last 120 s.
    private func sendRadar3NetStops(now: Date = Date()) {
        guard netLocClient.isEnabled else { return }
        let ts = UInt32(now.timeIntervalSince1970)
        let candidates = pairedFriends.map {
            NetLoc.StopCandidate(
                id: $0.id,
                hasKey: $0.x25519PublicKey != nil,
                lastCoordsPutAt: locationSharing.lastNetCoordsPutAt[$0.id]
            )
        }
        for id in NetLoc.netStopTargets(now: ts, friends: candidates) {
            guard let xpk = pairedFriends.first(where: { $0.id == id })?.x25519PublicKey,
                  let stop = locationSharing.makeNetStop(to: id, peerXpk: xpk, now: ts) else { continue }
            netLocClient.put(path: stop.path, body: stop.body)
            radar3NetTx += 1
        }
    }

    /// Radar peers: BLE-discovered peers plus paired friends drawn only from a NET fix (not in BLE range).
    var radarPeers: [RadarPeer] {
        let bleIds = Set(discoveredPeers.map(\.userId))
        let netOnly = pairedFriends.compactMap { f -> RadarPeer? in
            guard !bleIds.contains(f.id), radar3NetAgeSec[f.id] != nil else { return nil }
            return RadarPeer(
                userId: f.id,
                displayName: f.displayName,
                rawRSSI: 0,
                smoothedRSSI: -200,
                estimatedMeters: 0,
                peripheralId: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                proximityText: Radar3Wording.viaInternet
            )
        }
        return discoveredPeers + netOnly
    }

    /// RADAR-3 §3.1: opens / closes the iOS background location window (no permanent background GPS).
    private func refreshRadar3BackgroundLocation(now: Date = Date()) {
        let open = Radar3.backgroundLocationWindow(
            sharingEnabled: shareLocationNearby,
            alwaysGranted: headingMonitor.hasAlwaysAuthorization,
            keyedFriendSeenAgo: pairedFriends.filter { $0.x25519PublicKey != nil }.map { radar3SeenAgo($0.id, now: now) }
        )
        // Only a real background state stops GPS (a brief `.inactive`, e.g. a pulled-down banner, does not).
        let foreground = UIApplication.shared.applicationState != .background
        headingMonitor.setBackgroundWindow(open, inForeground: foreground)
        let friendNearby = shareLocationNearby && pairedFriends.contains {
            $0.x25519PublicKey != nil && (radar3SeenAgo($0.id, now: now) ?? .infinity) <= Radar3.proximityWindowSec
        }
        // Background: only inside the window (sharing ON + Always + keyed friend seen ≤ 60 s); outside it
        // background GPS is stopped anyway and the 5 m filter is restored.
        headingMonitor.setContinuousFixes(
            foreground ? (isRadarVisible || friendNearby || findFriendId != nil) : headingMonitor.backgroundWindowOpen
        )
    }

    private func radar3CountSkip(_ reason: String) {
        guard let key = Radar3.skipCounterKey(reason) else { return }
        radar3SkipCounts[key, default: 0] += 1
    }

    /// r5 (#4682): sharing ON but no "Always" grant → one hint line on the radar (never a system request).
    var radar3NeedsAlwaysHint: Bool {
        shareLocationNearby && !headingMonitor.hasAlwaysAuthorization
    }

    /// #4569: radar hint for a paired friend ("Re-pair…" / "GPS imprecise here"), text only.
    func radar3Hint(for peer: RadarPeer) -> Radar3.RadarHint? {
        guard let friend = pairedFriends.first(where: { $0.id == peer.userId }) else { return nil }
        let source = directionSource(for: peer)
        if case .uwb = source { return nil }
        let ts = UInt32(Date().timeIntervalSince1970)
        let plot = RadarDirectionMath.evaluate(source: source, deviceHeadingDegrees: headingDegrees)
        var reliable = false
        if case .reliableBearing = plot { reliable = true }
        return Radar3.radarHint(
            hasKey: friend.x25519PublicKey != nil,
            hasPeerFix: Radar3.cachedFix(locationSharing.entry(for: friend.id), now: ts) != nil,
            plotReliable: reliable
        )
    }

    private func originateLoc(_ frame: LinkUpFrame) {
        relayEngine.removeQueuedOwnLoc(to: frame.dstId)
        relayEngine.originate(frame, now: UInt64(frame.createdAt))
        bleManager.notifyNewEligibleFrame(for: frame.dstId)
        radar3LocTx += 1
    }

    private func sendRadar3Stops(now: Date = Date()) {
        let ts = UInt32(now.timeIntervalSince1970)
        let candidates = pairedFriends.compactMap { f -> Radar3.StopCandidate? in
            guard f.x25519PublicKey != nil else { return nil }
            return Radar3.StopCandidate(
                id: f.id,
                hasKey: true,
                seenAgo: radar3SeenAgo(f.id, now: now),
                lastCoordsTxAt: locationSharing.lastCoordsTxAt[f.id]
            )
        }
        for id in Radar3.stopTargets(now: ts, friends: candidates) {
            guard let xpk = pairedFriends.first(where: { $0.id == id })?.x25519PublicKey,
                  let stop = locationSharing.makeStopFrame(to: id, peerXpk: xpk, now: ts) else { continue }
            originateLoc(stop)
        }
    }

    private func handleIncomingLoc(_ frame: LinkUpFrame, now: UInt64?) {
        let ts = now.map { UInt32(truncatingIfNeeded: $0) } ?? UInt32(Date().timeIntervalSince1970)
        let xpk = pairedFriends.first(where: { $0.id == frame.srcId })?.x25519PublicKey
        switch locationSharing.handleIncomingLocFrame(frame, senderX25519PublicKey: xpk, now: ts) {
        case let .accepted(_, plaintext, _):
            radar3LocRx += 1
            if plaintext.isRequest {
                radar3Tick() // answer at the fast rate right away
            } else {
                refreshRadar3Sources(now: Date())
            }
        case let .drop(reason):
            radar3LocDrop += 1
            // Metadata only (msg_id / src / reason); the payload and coordinates are never logged.
            eventLogger.logDrop(reason: "loc_\(reason.rawValue)", frame: frame, peerId: frame.srcId)
        }
    }

    /// Feeds `radarDirectionSources` from the RAM fixes: `.gps` while both fixes are valid (§6), never the map.
    /// When a friend has an active UWB fix (RADAR-2): finite UWB bearing wins; distance-only UWB (`NaN` bearing)
    /// keeps the reliable GPS bearing while taking the precise distance from UWB.
    func refreshRadar3Sources(now: Date = Date()) {
        let ts = UInt32(now.timeIntervalSince1970)
        let own = radar3OwnPosition(now: now)
        radar6RecordPeerFixes(now: ts)
        for friend in pairedFriends where friend.x25519PublicKey != nil {
            let selection = Radar3.selectSource(
                now: ts,
                uwb: nil,
                own: own,
                entry: locationSharing.entry(for: friend.id),
                netFix: locationSharing.netEntry(for: friend.id)?.netFix,
                rssiDistanceMeters: nil
            )
            let gpsSource: RadarDirectionSource? = (selection.kind == .gps || selection.kind == .net) ? selection.source : nil
            if let uwbSource = uwbCoordinator.uwbSources[friend.id] {
                if let merged = RadarDirectionPrecedence.merge(
                    uwb: uwbSource,
                    gps: gpsSource,
                    deviceHeadingDegrees: headingDegrees
                ), radarDirectionSources[friend.id] != merged {
                    radarDirectionSources[friend.id] = merged
                }
                if radar3NetAgeSec[friend.id] != nil { radar3NetAgeSec[friend.id] = nil }
                continue
            }
            let current = radarDirectionSources[friend.id]
            if case .uwb = current { continue }
            if let gpsSource {
                if current != gpsSource { radarDirectionSources[friend.id] = gpsSource }
            } else if case .gps = current {
                radarDirectionSources.removeValue(forKey: friend.id)
            }
            let netAge = selection.kind == .net ? selection.ageSec : nil
            if radar3NetAgeSec[friend.id] != netAge { radar3NetAgeSec[friend.id] = netAge }
        }
    }

    private func radar3GPSSource(for friendId: Data, now: Date = Date()) -> RadarDirectionSource? {
        guard pairedFriends.first(where: { $0.id == friendId })?.x25519PublicKey != nil else { return nil }
        let selection = Radar3.selectSource(
            now: UInt32(now.timeIntervalSince1970),
            uwb: nil,
            own: radar3OwnPosition(now: now),
            entry: locationSharing.entry(for: friendId),
            netFix: locationSharing.netEntry(for: friendId)?.netFix,
            rssiDistanceMeters: nil
        )
        return (selection.kind == .gps || selection.kind == .net) ? selection.source : nil
    }

    // MARK: - RADAR-2 UWB Precision Ranging

    func setUWBVisibleOnRadar(_ visible: Bool) {
        if !visible {
            uwbStartTask?.cancel()
            uwbStartTask = nil
        }
        uwbCoordinator.setRadarVisible(visible)
    }

    func canOfferPrecisionUWB(for friendId: Data) -> Bool {
        uwbCoordinator.canStartPrecision(for: friendId)
    }

    func isPrecisionUWBActive(for friendId: Data) -> Bool {
        uwbCoordinator.activeFriendID == friendId && uwbCoordinator.state != .bluetooth && uwbCoordinator.state != .denied
    }

    func showsPreciseBadge(for friendId: Data) -> Bool {
        uwbPreciseFriendId == friendId && uwbCoordinator.showsPreciseBadge(for: friendId)
    }

    func togglePrecisionUWB(for friendId: Data) {
        guard isPaired(friendId) else { return }
        if isPrecisionUWBActive(for: friendId) {
            uwbStartTask?.cancel()
            uwbStartTask = nil
            uwbCoordinator.setConsent(false, for: friendId)
            return
        }
        guard uwbCoordinator.canStartPrecision(for: friendId) else { return }
        uwbCoordinator.setConsent(true, for: friendId)
        uwbStartTask?.cancel()
        uwbStartTask = Task { @MainActor [weak self] in
            await self?.uwbCoordinator.start(for: friendId)
        }
    }

    private func syncUWBToRadarSources() {
        var updated = radarDirectionSources
        let hadUWB = updated.values.contains { if case .uwb = $0 { return true }; return false }
        let now = Date()
        uwbCoordinator.applyToRadarDirectionSources(&updated, gpsFallback: { [self] friendId in
            radar3GPSSource(for: friendId, now: now)
        })
        if updated != radarDirectionSources {
            radarDirectionSources = updated
        }
        let hasUWBNow = updated.values.contains { if case .uwb = $0 { return true }; return false }
        // When UWB ends, immediately restore any fresh RADAR-3 GPS fix without waiting for the 1 s tick.
        if hadUWB && !hasUWBNow {
            refreshRadar3Sources()
        }
        let nextPrecise: Data?
        if let active = uwbCoordinator.activeFriendID, uwbCoordinator.showsPreciseBadge(for: active) {
            nextPrecise = active
        } else {
            nextPrecise = nil
        }
        if nextPrecise != uwbPreciseFriendId {
            uwbPreciseFriendId = nextPrecise
        }
        if uwbCoordinator.state != uwbRangingState {
            uwbRangingState = uwbCoordinator.state
        }
    }

    // MARK: - Callbacks Wiring

    private func configureCallbacks() {
        headingMonitor.onHeadingUpdate = { [weak self] rawHeading, accuracy in
            Task { @MainActor in
                self?.applyHeadingUpdate(rawDegrees: rawHeading, accuracyDegrees: accuracy)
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
            self.applyBluetoothState(state, scanning: scanning, advertising: advertising)
        }
        .store(in: &cancellables)

        uwbCoordinator.onChange = { [weak self] in
            self?.syncUWBToRadarSources()
        }

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothState()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.uwbStartTask?.cancel()
                self?.uwbStartTask = nil
                self?.uwbCoordinator.handleAppBackground()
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
        // TE-1 local relay policy: baseline unless `linkup.te1RelayPolicy.v1` is set (no wire change).
        let relayPolicy = RelayPolicy.fromDefaults(userDefaults)
        engine.setRelayPolicy(relayPolicy)
        bleManager.setRelayPolicy(relayPolicy)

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

        bleManager.txDoneDetailProvider = { msgId, _ in
            engine.txDoneDetail(msgId: msgId, now: UInt64(Date().timeIntervalSince1970))
        }

        bleManager.onLinkUpDensityChanged = { density in
            engine.setLocalDensity(density)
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

        // CAL-3: runs on the BLE queue for every advert; only a locked dictionary write, no main-actor hop.
        bleManager.onPassiveDeviceObserved = { [advertBatcher] deviceIdentifier, rssi in
            advertBatcher.record(deviceId: deviceIdentifier, rssi: rssi, at: Date().timeIntervalSince1970)
        }

        headingMonitor.onLocationUpdate = { [weak self] location in
            Task { @MainActor in
                self?.handleLocationFix(location)
                self?.updateVenueSelectionForGPS(
                    lat: location.coordinate.latitude,
                    lon: location.coordinate.longitude
                )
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
        #if DEBUG
        let t = now.timeIntervalSince1970
        // CAL-3 batching: the finished bucket's ambient adverts may still be in the batcher; feed them
        // before this peer advert rolls the bucket (only on the first peer advert of a new bucket).
        if windowedCrowd.epoch(of: t) != lastAdvertFlushEpoch {
            let current = ingestFinishedBucketAdverts(now: t, stage: crowdStageName)
            // CAL-4 ordering: credit scan time up to the bucket boundary before the roll.
            let boundary = Double(windowedCrowd.epoch(of: t)) * windowedCrowd.constants.bucketSec
            if let last = lastCrowdTick, isScanningInForeground {
                let from = max(last.timeIntervalSince1970, t - Self.maxCreditedScanGapSec)
                if from < boundary {
                    windowedCrowd.recordScanInterval(from: from, to: boundary)
                    lastCrowdTick = Date(timeIntervalSince1970: boundary)
                }
            }
            rollCalibrationBucketIfNeeded(now: t)
            ingestAdvertBatch(current, stage: crowdStageName)
        }
        rollCalibrationBucketIfNeeded(now: t)
        calibrationRecorder.observePeer(idHex: EventLogger.hex16(userId), rssi: rssi, at: t)
        #endif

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
            if findFriendId == userId {
                findRssiSamples.append((t: now.timeIntervalSince1970, rssi: reading.filteredRssiDbm))
                findRssiSamples.removeAll { now.timeIntervalSince1970 - $0.t > 10 }
            }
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

    /// CAL-3: stage the phone is in, from the latest fresh location fix and the map's stage polygons.
    private func geofencedStageName(now: Date) -> String? {
        guard let location = lastLocation,
              now.timeIntervalSince(location.timestamp) <= Self.maxLocationAgeSec,
              let stageGeofence else { return nil }
        return stageGeofence.stageName(at: location.coordinate)
    }

    /// Drains the batcher and feeds adverts from finished buckets first, oldest bucket first. In DEBUG each
    /// bucket is rolled (CAL-4) only after all its adverts are in and before a newer bucket reaches the
    /// estimator. Returns the current bucket's adverts for the caller to feed after its own roll.
    private func ingestFinishedBucketAdverts(now t: Double, stage: String?) -> [PassiveAdvertBatcher.Advert] {
        let currentEpoch = windowedCrowd.epoch(of: t)
        lastAdvertFlushEpoch = currentEpoch
        let batch = advertBatcher.drain()
        let olderByEpoch = Dictionary(grouping: batch.filter { $0.epoch < currentEpoch }, by: \.epoch)
        for epoch in olderByEpoch.keys.sorted() {
            #if DEBUG
            rollCalibrationBucketIfNeeded(now: Double(epoch) * windowedCrowd.constants.bucketSec)
            #endif
            ingestAdvertBatch(olderByEpoch[epoch] ?? [], stage: stage)
        }
        return batch.filter { $0.epoch >= currentEpoch }
    }

    /// Feeds one drained batch into the crowd estimators.
    private func ingestAdvertBatch(_ batch: [PassiveAdvertBatcher.Advert], stage: String?) {
        for advert in batch {
            #if DEBUG
            // CAL-4: the recorder still sees every advert (raw samples, at most 16 per device per bucket).
            for rssi in advert.samples {
                calibrationRecorder.observeAmbient(address: advert.deviceId, rssi: rssi, at: advert.seenAt)
            }
            #endif
            windowedCrowd.observe(address: advert.deviceId, at: advert.seenAt)
            if CrowdLevelModel.isInCloseRing(rssi: advert.rssi) {
                closeRingCrowd.observe(address: advert.deviceId, at: advert.seenAt)
            }
            if let stage {
                stageCrowdAggregator.observe(stageId: stage, deviceAddress: advert.deviceId)
            }
        }
    }

    /// CAL-3: the level to show for where the phone is. The organizer level of the geofenced stage wins while
    /// fresh (< 15 min); otherwise the local close-ring level.
    var fusedCrowdLevel: FusedCrowdLevel? {
        let organizer = crowdStageName.flatMap { name in stages.first { $0.stage == name } }
        return FusedCrowdLevel.fuse(
            organizerLevel: organizer?.crowd,
            organizerUpdatedAt: organizer?.updatedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            localLevel: localCrowdLevel,
            now: Date()
        )
    }

    // MARK: - CAL-1 Crowd Window Refresh

    private static let crowdRefreshIntervalSec: TimeInterval = 2
    /// Longest gap credited as scanning per tick, so time spent suspended is never counted.
    private static let maxCreditedScanGapSec: TimeInterval = 5
    private static let crowdWidgetReloadMinIntervalSec: TimeInterval = 60

    private func startRelayStats() {
        relayStatsTimer?.invalidate()
        relayStatsTimer = Timer.scheduledTimer(withTimeInterval: Self.relayStatsIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.logRelayStats()
            }
        }
    }

    /// Writes one LOG-v1 `relay_stats` record (cumulative counters, TE-0 addendum).
    func logRelayStats() {
        var radar3: [String: LogDetailValue] = [
            "loc_tx": .int(radar3LocTx),
            "loc_rx": .int(radar3LocRx),
            "loc_drop": .int(radar3LocDrop),
            "net_tx": .int(radar3NetTx),
            "net_rx": .int(radar3NetRx),
            "net_drop": .int(radar3NetDrop),
            "find_sessions": .int(radar6FindSessions),
            "find_uwb_used": .int(radar6FindUWBUsed),
            "r6_point": .int(radar6PointTicks),
            "r6_list": .int(radar6ListTicks),
        ]
        for key in ["loc_skip_nokey", "loc_skip_nofix", "loc_skip_toggle", "loc_skip_notnearby",
                    "loc_skip_background", "loc_skip_buildfail"] {
            radar3[key] = .int(radar3SkipCounts[key] ?? 0)
        }
        eventLogger.logRelayStats(Self.relayStatsDetail(
            engine: relayEngine.statsSnapshot(),
            transport: bleManager.relayTransportCountersSnapshot()
        ).merging(radar3) { current, _ in current })
    }

    static func relayStatsDetail(engine: RelayEngineStats, transport: RelayTransportCounters) -> [String: LogDetailValue] {
        [
            "policy": .string(engine.policy),
            "tx_frames": .int(transport.txFrames),
            "rx_frames": .int(engine.rxFrames),
            "rx_dup": .int(engine.rxDup),
            "connects": .int(transport.connects),
            "identity_connects": .int(transport.identityConnects),
            "connect_failures": .int(transport.connectFailures),
            "queue_len": .int(engine.queueLen),
            "evicted_own": .int(engine.evictedOwn),
            "evicted_relayed": .int(engine.evictedRelayed),
            "policy_dropped": .int(engine.policyDropped),
            "policy_refused": .int(engine.policyRefused),
            "receipt_purges": .int(engine.receiptPurges),
            "density": .int(transport.density),
        ]
    }

    private func startCrowdRefresh() {
        crowdRefreshTimer?.invalidate()
        lastCrowdTick = Date()
        crowdRefreshTimer = Timer.scheduledTimer(withTimeInterval: Self.crowdRefreshIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshCrowdDisplay()
                self?.refreshIssueReports()
                self?.refreshHeatmap()
            }
        }
    }

    /// Foreground accounting: only active, unfiltered scanning counts (iOS background scans are filtered).
    private var isScanningInForeground: Bool {
        bleManager.isScanning && UIApplication.shared.applicationState == .active
    }

    func refreshCrowdDisplay(now: Date = Date()) {
        let t = now.timeIntervalSince1970
        // CAL-3: geofenced stage (nil = "Near you") replaces stages.first.
        let stage = geofencedStageName(now: now)
        if stage != crowdStageName {
            crowdStageName = stage
        }
        let currentBucketAdverts = ingestFinishedBucketAdverts(now: t, stage: stage)

        var creditFrom: Double? = nil
        if let last = lastCrowdTick, isScanningInForeground {
            creditFrom = max(last.timeIntervalSince1970, t - Self.maxCreditedScanGapSec)
        }
        #if DEBUG
        // CAL-4: credit scan time up to the bucket boundary first, so the finished bucket's fg_sec is complete.
        let boundary = Double(windowedCrowd.epoch(of: t)) * windowedCrowd.constants.bucketSec
        if let from = creditFrom, from < boundary {
            windowedCrowd.recordScanInterval(from: from, to: boundary)
            creditFrom = boundary
        }
        rollCalibrationBucketIfNeeded(now: t)
        #endif
        if let from = creditFrom {
            windowedCrowd.recordScanInterval(from: from, to: t)
        }
        lastCrowdTick = now

        ingestAdvertBatch(currentBucketAdverts, stage: stage)

        let display = windowedCrowd.display(at: t)
        if display != crowdDisplay {
            crowdDisplay = display
        }
        // Same minimum-data rule as the people range: no level while the display shows "—".
        let rawLevel: Int? = display.text == nil
            ? nil
            : CrowdLevelModel.level(closeRingCount: Int(closeRingCrowd.estimate(at: t).rounded()))
        let level = crowdLevelHysteresis.update(rawLevel: rawLevel, epoch: windowedCrowd.epoch(of: t))
        if level != localCrowdLevel {
            localCrowdLevel = level
        }

        let devices = display.devices
        let range = display.rangeText
        guard devices != hllCrowdCount || range != storedPeopleRange || stage != storedCrowdStage else { return }
        if devices != hllCrowdCount {
            hllCrowdCount = devices
            eventLogger.logHLLEstimate(stage: stage ?? "nearby", estimate: devices)
        }
        storedPeopleRange = range
        storedCrowdStage = stage
        // CAL-3: only the geofenced stage gets the count (no fix → "near you", no stage). Switching
        // stage (or losing the fix) clears the previous stage's range so it never goes stale.
        stages = stageStore.setLocalCrowd(devices, peopleRange: range, forStage: stage)
        if now.timeIntervalSince(lastCrowdWidgetReload) >= Self.crowdWidgetReloadMinIntervalSec {
            lastCrowdWidgetReload = now
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    #if DEBUG
    /// Writes the finished bucket before `t` reaches the estimator, so the oldest slot is still intact.
    private func rollCalibrationBucketIfNeeded(now t: Double) {
        guard let finished = calibrationRecorder.rollIfNeeded(now: t) else { return }
        let atEnd = finished.endSec - 0.001
        let record = CalibrationWindowRecord(
            v: 1,
            kind: "cal_window",
            os: "ios",
            model: CalibrationLogFile.hardwareModel,
            dev: eventLogger.deviceIdHex,
            bucketStartMs: Int64(finished.startSec * 1000),
            tsMs: Int64(finished.endSec * 1000),
            nWindow: (windowedCrowd.estimate(at: atEnd) * 100).rounded() / 100,
            closeRingN: finished.closeRingN,
            closeRingDbm: calibrationRecorder.closeRingDbm,
            fgSec: (windowedCrowd.foregroundSec(at: atEnd) * 10).rounded() / 10,
            bucketDevices: finished.bucketDevices,
            droppedDevices: finished.droppedDevices,
            peers: finished.peers
        )
        calibrationLog.append(record)
    }
    #endif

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

            case .issueReport, .issueVote, .issueResolve:
                // Already verified at the §6.1 verify step; decoded again for its fields.
                guard case let .success(event) = IssueReportCodec.decode(frame: frame, keyStore: keyStore) else { return }
                applyIssueReportEvent(event, frame: frame)
                refreshIssueReports(now: Date(timeIntervalSince1970: TimeInterval(now ?? UInt64(Date().timeIntervalSince1970))))

            case .heatmap:
                // Verified at the §6.1 verify step (and relayed by the engine); the store adds the HEAT §5.5
                // future_timestamp / expired / newer-than-latest rules.
                guard let raw = try? frame.encode() else { return }
                let t = now ?? UInt64(Date().timeIntervalSince1970)
                applyHeatmapFrame(raw, nowSec: t)
            }

        case .loc:
            handleIncomingLoc(frame, now: now)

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

    // MARK: - HEAT-2 Crowd Heatmap (docs/spec/HEAT.md)

    /// UPLINK-IOS consent gate: a crowd server is configured **and** the user turned "Share crowd data" on
    /// (HEAT.md §2 rule 1, §8.2). OFF by default, so no `POST /crowd` and no `GET /heatmap` until then.
    private var heatmapSyncAllowed: Bool {
        HeatmapSyncSettings.isEnabled(shareCrowdData: shareCrowdData, isConfigured: heatmapSync != nil)
    }

    /// 2 s tick: organizer stage levels, the map rows, then (only with a consenting user and a sync service)
    /// uplink / GET. No crowd-server traffic while the app is in the background: LinkUp keeps running there for
    /// BLE and location, but online uploads are foreground-only (`RADAR-3.md` §NET.4 rule 5, `HEAT.md` §1).
    func refreshHeatmap(now: Date = Date()) {
        updateHeatmapLayer(nowSec: UInt64(now.timeIntervalSince1970))
        guard heatmapSyncAllowed, appIsActive, !heatmapSyncInFlight else { return }
        heatmapSyncInFlight = true
        Task { @MainActor [weak self] in
            await self?.runHeatmapSync(now: now)
            self?.heatmapSyncInFlight = false
        }
    }

    /// Applies a BLE or GET /heatmap frame (same decode path) and refreshes the map rows.
    @discardableResult
    func applyHeatmapFrame(_ raw: Data, nowSec: UInt64) -> HeatmapClientStore.ApplyResult {
        let result = heatmapStore.apply(rawFrame: raw, keyStore: keyStore, nowSec: nowSec)
        updateHeatmapLayer(nowSec: nowSec)
        return result
    }

    // ORG-IOS (task f0ff4363): the `/device/v1` online transport — the LOW-6 mirror plus verified HTTPS
    // announcements. `organizerDeviceAPI` is nil when this build has no organizer host, which keeps every online
    // path inert (LOW-6 stays BLE-only, exactly as before). Nothing here is on the BLE queue.
    /// `POST /device/v1/frames` + `GET /device/v1/reports/active?since=` + `GET /device/v1/announcements?since=`
    /// (LOW-6 §6 and the announcements read). Nil = this build has no cloud host: every online path stays inert.
    private let organizerDeviceAPI: OrganizerDeviceAPI?
    /// Bearer token minted by `POST /device/v1/enroll`, persisted; `nil` until the first enroll succeeds (and again
    /// after a 401, which makes the next round enroll afresh).
    private var deviceToken: String? {
        didSet {
            if let deviceToken, !deviceToken.isEmpty {
                userDefaults.set(deviceToken, forKey: DefaultsKey.organizerDeviceToken)
            } else {
                userDefaults.removeObject(forKey: DefaultsKey.organizerDeviceToken)
            }
        }
    }
    private var deviceReportOutbox: DeviceReportOutbox
    private var announcementSync: OrganizerAnnouncementSyncState
    /// Server-side exact counts/status per report (`report_id` → state). In memory only: a cache of the last `GET`;
    /// the frames themselves are replayed through the BLE path and persisted there.
    private var serverReportStates: [Data: IssueReportState] = [:]
    /// Foreground poll period of the device API (announcements fetch + outbox retry).
    static let organizerSyncIntervalSec: TimeInterval = 60
    private var organizerSyncTimer: Timer?
    private var deviceSyncInFlight = false
    private var deviceEnrollInFlight = false
    /// `since` cursor of `GET /device/v1/reports/active`, in memory: the frames are re-fetched on relaunch anyway
    /// and the relay engine dedups them by `msg_id`.
    private var activeReportsSince: UInt32 = 0
    /// Reports the *server* says are resolved or dismissed: hidden like a resolved BLE report, never a BLE frame.
    @Published private(set) var serverResolvedReportIds: Set<Data> = []
    /// Queued-but-unsent `/device/v1` frames, for the status line.
    @Published private(set) var deviceOutboxCount: Int = 0
    /// The queued frames themselves (diagnostics and tests): one entry per LOW-6 `msg_id`, in queue order.
    var deviceOutboxEntries: [DeviceReportOutbox.Entry] { deviceReportOutbox.entries }
    /// Priority-2 announcement fetched over HTTPS, shown as an in-app banner on top of Messages/Announcements.
    @Published var priorityAnnouncementBanner: OrganizerBroadcast?
    /// "Send my reports to the organizers when online". OFF = the mirror queues nothing (LOW-6 BLE unchanged).
    @Published var shareIssueReportsOnline: Bool {
        didSet {
            userDefaults.set(shareIssueReportsOnline, forKey: DefaultsKey.shareIssueReportsOnline)
            if !shareIssueReportsOnline {
                deviceReportOutbox.removeAll()
                deviceReportOutbox.save()
                deviceOutboxCount = 0
                serverReportStates = [:]
            } else {
                organizerSyncTick()
            }
        }
    }

    /// Whether this phone may send a crowd report now (HEAT.md §2 rules 1–4 + the 60 s throttle).
    func crowdUplinkPlan(now: Date) -> Result<HeatmapUplinkRules.Plan, HeatmapUplinkRules.Blocked> {
        let fix = lastLocation.map {
            HeatmapUplinkRules.Fix(
                lat: $0.coordinate.latitude,
                lon: $0.coordinate.longitude,
                accuracyM: $0.horizontalAccuracy,
                timestampSec: $0.timestamp.timeIntervalSince1970
            )
        }
        return HeatmapUplinkRules.plan(
            sharingEnabled: shareCrowdData,
            crowd: crowdDisplay,
            crowdLevel: localCrowdLevel,
            fix: fix,
            zones: heatZones?.zones ?? [],
            lastUploadAt: lastCrowdUplinkAt,
            nowSec: UInt64(now.timeIntervalSince1970)
        )
    }

    /// One sync round: POST /crowd when the plan allows, GET /heatmap every re-emit period (90 s). A newer
    /// verified GET frame is also queued for BLE unchanged (hop 0, same signature), HEAT.md §6.
    /// Both requests sit behind the opt-in gate: opted out (the default) → no network call at all.
    func runHeatmapSync(now: Date) async {
        guard let heatmapSync, heatmapSyncAllowed else { return }
        let t = UInt64(now.timeIntervalSince1970)
        if case let .success(plan) = crowdUplinkPlan(now: now),
           let uplink = try? CrowdUplink.signed(plan, key: anonymousReportKeyStore.loadOrCreate()) {
            // Counted as an attempt either way, so a failing server is not hit every tick.
            lastCrowdUplinkAt = t
            _ = try? await heatmapSync.postCrowd(uplink)
        }
        // Symmetric window: a clock set back by more than the re-emit period must not block GET until it catches up.
        if let last = lastHeatmapFetchAt, (t > last ? t - last : last - t) < UInt64(HeatConstants.reemitSec) { return }
        lastHeatmapFetchAt = t
        guard let response = try? await heatmapSync.fetchHeatmap(), let raw = response.frameData else { return }
        if case .applied = applyHeatmapFrame(raw, nowSec: t), let frame = try? LinkUpFrame.decode(raw) {
            relayEngine.originate(frame, now: t)
            bleManager.notifyNewEligibleFrame(for: nil)
        }
    }

    /// Fresh organizer STAGE_UPDATE crowd levels win on stage zones (HEAT.md §5.5); then one row per zone.
    private func updateHeatmapLayer(nowSec: UInt64) {
        guard let zones = heatZones?.zones else { return }
        for zone in zones {
            guard let stage = zone.stage,
                  let record = stages.first(where: { $0.stage == stage }),
                  let crowd = record.crowd, let updatedAt = record.updatedAt else { continue }
            heatmapStore.recordOrganizerStageLevel(
                zoneId: zone.id, level: UInt8(CrowdScale.clampedLevel(crowd)), updatedAt: updatedAt
            )
        }
        var newest: UInt32?
        let rows = zones.map { zone -> HeatmapZoneLevel in
            let effective = heatmapStore.effectiveLevel(zoneId: zone.id, nowSec: nowSec)
            if effective.level != nil, let at = effective.updatedAt {
                newest = max(newest ?? at, at)
            }
            return HeatmapZoneLevel(id: zone.id, level: effective.level, source: effective.source)
        }
        if rows != heatmapZoneLevels { heatmapZoneLevels = rows }
        let updated = newest.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        if updated != heatmapUpdatedAt { heatmapUpdatedAt = updated }
    }

    // MARK: - LOW-6 Issue Reports (docs/spec/LOW-6.md)

    enum IssueReportSendError: Error, Equatable {
        case unavailable(IssueReportAvailability)
        case signingFailed
    }

    /// Organizers (an unlocked organizer key, as in LOW-5) see the report list and can resolve reports.
    var canResolveIssueReports: Bool { unlockedOrganizerKey != nil }

    /// CAL-3 geofence + LOW-6 Report button / 50 m prompt. The fix stays on the device; it is only put in a
    /// REPORT when the user taps Report.
    func handleLocationFix(_ location: CLLocation, now: Date = Date()) {
        lastLocation = location
        if location.horizontalAccuracy > 0 {
            radar6RecordOwnFix(Radar6.Fix(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                accuracyM: location.horizontalAccuracy,
                t: location.timestamp.timeIntervalSince1970
            ))
        }
        refreshIssueReports(now: now)
        refreshRadar3Sources(now: now)
    }

    func issueReportAvailability(now: Date) -> IssueReportAvailability {
        guard let fix = freshReportFix(now: now) else { return .noFix }
        guard IssueReportRules.inBounds(latE6: fix.latE6, lonE6: fix.lonE6) else { return .outsideFestival }
        guard IssueReportRules.canSendReport(ownReportTimes: ownIssueReportTimes, now: UInt32(now.timeIntervalSince1970)) else {
            return .rateLimited
        }
        return .ready
    }

    private func freshReportFix(now: Date) -> (latE6: Int32, lonE6: Int32)? {
        guard let location = lastLocation,
              location.horizontalAccuracy >= 0,
              now.timeIntervalSince(location.timestamp) <= IssueReportRules.maxFixAgeSec,
              let latE6 = IssueReportRules.toMicro(location.coordinate.latitude),
              let lonE6 = IssueReportRules.toMicro(location.coordinate.longitude) else { return nil }
        return (latE6, lonE6)
    }

    /// Sends a REPORT of `category` at the phone's own GPS fix (never a point picked on the map).
    @discardableResult
    func sendIssueReport(category: IssueReportCategory, now: Date = Date()) -> Result<LinkUpFrame, IssueReportSendError> {
        let availability = issueReportAvailability(now: now)
        guard availability == .ready, let fix = freshReportFix(now: now) else {
            errorMessage = availability.message
            return .failure(.unavailable(availability))
        }
        let t = UInt32(now.timeIntervalSince1970)
        guard let frame = try? IssueReportCodec.makeReportFrame(
            category: category, latE6: fix.latE6, lonE6: fix.lonE6, createdAt: t,
            key: anonymousReportKeyStore.loadOrCreate()
        ) else {
            return .failure(.signingFailed)
        }
        ownIssueReportTimes.append(t)
        ownIssueReportTimes = ownIssueReportTimes.filter { t < $0 + 2 * IssueReportRules.rateLimitWindowSec }
        userDefaults.set(ownIssueReportTimes.map(Int.init), forKey: DefaultsKey.ownIssueReportTimes)
        originateIssueReportFrame(frame, now: now)
        statusBanner = "Report sent to people nearby."
        return .success(frame)
    }

    /// Yes / No on someone else's report (once per report; own reports can't be voted on).
    @discardableResult
    func voteOnIssueReport(id: Data, yes: Bool, now: Date = Date()) -> Bool {
        let t = UInt32(now.timeIntervalSince1970)
        guard let report = issueReportStore.reports[id],
              let state = issueReportStore.state(id: id, now: t), state.status.isVisible,
              report.reporter != anonymousReportSourceId,
              votedIssueReportIds[id] == nil,
              report.votes[anonymousReportSourceId] == nil,
              let frame = try? IssueReportCodec.makeVoteFrame(
                yes: yes, reportId: id,
                ttlSec: IssueReportRules.voteTtlSec(reportExpiresAt: report.expiresAt, now: t),
                createdAt: t, key: anonymousReportKeyStore.loadOrCreate()
              ) else {
            return false
        }
        votedIssueReportIds[id] = report.expiresAt
        saveIssueReportIdMap(votedIssueReportIds, key: DefaultsKey.votedIssueReportIds)
        originateIssueReportFrame(frame, now: now)
        return true
    }

    /// Organizer "Resolved": a signed RESOLVE removes the dot for everyone.
    @discardableResult
    func resolveIssueReport(id: Data, now: Date = Date()) -> Bool {
        guard let signingKey = unlockedOrganizerKey else {
            errorMessage = OrganizerComposeError.composeLocked.userMessage
            return false
        }
        guard let frame = try? IssueReportCodec.makeResolveFrame(
            reportId: id, createdAt: UInt32(now.timeIntervalSince1970), signingKey: signingKey, keyStore: keyStore
        ) else {
            errorMessage = OrganizerComposeError.signingFailed.userMessage
            return false
        }
        originateIssueReportFrame(frame, now: now)
        statusBanner = "Report marked resolved."
        return true
    }

    /// Answer to "Is this still valid?" (`nil` = Not now; the prompt is not shown again for that report).
    func answerIssueReportPrompt(yes: Bool?, now: Date = Date()) {
        guard let prompt = issueReportPrompt else { return }
        issueReportPrompt = nil
        if let yes {
            voteOnIssueReport(id: prompt.id, yes: yes, now: now)
        }
        refreshIssueReports(now: now)
    }

    /// Recomputes the map pins, the Report button state and the 50 m prompt.
    func refreshIssueReports(now: Date = Date()) {
        let t = UInt32(now.timeIntervalSince1970)
        issueReportStore.prune(now: t)
        let pins = issueReportStore.reports.values.compactMap { report -> IssueReportPin? in
            guard let state = issueReportStore.state(id: report.id, now: t), state.status.isVisible,
                  !serverResolvedReportIds.contains(report.id),
                  let category = IssueReportCategory.category(code: report.category) else { return nil }
            // ORG-IOS: the server's counts are every vote, not just the BLE subset, so they are shown without "~";
            // offline (`serverReportStates` empty) the LOW-6 "~" approximation stays exactly as it was.
            let server = serverReportStates[report.id]
            if let server, !server.status.isVisible { return nil }
            let confirmed = server?.status == .escalated || state.status == .escalated
            return IssueReportPin(
                id: report.id, category: category, latitude: report.latitude, longitude: report.longitude,
                createdAt: report.createdAt, expiresAt: report.expiresAt,
                yes: server?.yes ?? state.yes, no: server?.no ?? state.no,
                status: confirmed ? .escalated : .active, isOwn: report.reporter == anonymousReportSourceId,
                hasVoted: votedIssueReportIds[report.id] != nil || report.votes[anonymousReportSourceId] != nil,
                countsAreApproximate: server == nil
            )
        }
        .sorted { lhs, rhs in
            // Confirmed first, then newest, then by id (stable, so an unchanged list is not republished).
            if lhs.isConfirmed != rhs.isConfirmed { return lhs.isConfirmed }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.hexString < rhs.id.hexString
        }
        if pins != issueReportPins { issueReportPins = pins }

        let availability = issueReportAvailability(now: now)
        if availability != issueReportAvailability { issueReportAvailability = availability }

        if let prompt = issueReportPrompt {
            // Drop a prompt whose report ended meanwhile; keep it otherwise.
            if !pins.contains(where: { $0.id == prompt.id }) { issueReportPrompt = nil }
            return
        }
        guard let location = lastLocation,
              now.timeIntervalSince(location.timestamp) <= IssueReportRules.maxFixAgeSec else { return }
        let candidate = pins
            .map { pin in
                (pin, IssueReportRules.distanceM(lat1: location.coordinate.latitude, lon1: location.coordinate.longitude,
                                                 lat2: pin.latitude, lon2: pin.longitude))
            }
            .filter { pin, distance in
                IssueReportRules.shouldPrompt(status: pin.status, distance: distance, isOwnReport: pin.isOwn,
                                              alreadyVoted: pin.hasVoted,
                                              alreadyPrompted: promptedIssueReportIds[pin.id] != nil)
            }
            .min { $0.1 < $1.1 }?.0
        if let candidate {
            promptedIssueReportIds[candidate.id] = candidate.expiresAt
            saveIssueReportIdMap(promptedIssueReportIds, key: DefaultsKey.promptedIssueReportIds)
            issueReportPrompt = candidate
        }
    }

    private func originateIssueReportFrame(_ frame: LinkUpFrame, now: Date) {
        relayEngine.originate(frame, now: UInt64(now.timeIntervalSince1970))
        // ORG-IOS: BLE is unchanged and always runs first; the online mirror is only queued afterwards (value type
        // + small JSON file), so a slow network can never delay the BLE frame.
        mirrorIssueReportFrameOnline(frame, now: now)
        if case let .success(event) = IssueReportCodec.decode(frame: frame, keyStore: keyStore) {
            applyIssueReportEvent(event, frame: frame)
        }
        bleManager.notifyNewEligibleFrame(for: nil)
        refreshIssueReports(now: now)
    }

    /// Applies a verified event and keeps its frame so reports survive a relaunch.
    private func applyIssueReportEvent(_ event: IssueReportEvent, frame: LinkUpFrame) {
        issueReportStore.apply(event)
        guard let raw = try? frame.encode() else { return }
        storedIssueReportFrames.append((raw.hexString, UInt32(clamping: frame.expiresAt)))
        if storedIssueReportFrames.count > Self.maxStoredIssueReportFrames {
            storedIssueReportFrames.removeFirst(storedIssueReportFrames.count - Self.maxStoredIssueReportFrames)
        }
        saveIssueReportFrames()
    }

    private func restoreIssueReports(now: UInt32) {
        ownIssueReportTimes = (userDefaults.array(forKey: DefaultsKey.ownIssueReportTimes) as? [Int] ?? [])
            .compactMap { UInt32(exactly: $0) }
        votedIssueReportIds = loadIssueReportIdMap(key: DefaultsKey.votedIssueReportIds, now: now)
        promptedIssueReportIds = loadIssueReportIdMap(key: DefaultsKey.promptedIssueReportIds, now: now)
        let saved = userDefaults.array(forKey: DefaultsKey.issueReportFrames) as? [[String: Any]] ?? []
        for entry in saved {
            guard let hex = entry["frame"] as? String, let expiresAt = entry["expires_at"] as? Int,
                  expiresAt + Int(IssueReportRules.rateLimitWindowSec) > Int(now),
                  let raw = Data(hexString: hex),
                  case let .success(event) = IssueReportCodec.decode(rawFrame: raw, keyStore: keyStore) else { continue }
            issueReportStore.apply(event)
            storedIssueReportFrames.append((hex, UInt32(clamping: expiresAt)))
        }
    }

    private func saveIssueReportFrames() {
        let encoded = storedIssueReportFrames.map { ["frame": $0.hex, "expires_at": Int($0.expiresAt)] as [String: Any] }
        userDefaults.set(encoded, forKey: DefaultsKey.issueReportFrames)
    }

    // MARK: - ORG-IOS: `/device/v1` online transport (LOW-6 §6 frames + verified announcements)

    /// Consent of the user *and* a host in this build, re-read every round (same shape as `heatmapSyncAllowed`):
    /// holding the client is not permission to use it, and switching the toggle off stops queueing and polling.
    /// OFF means LOW-6 stays exactly as before: BLE only, no network.
    var issueReportSyncAllowed: Bool { shareIssueReportsOnline && organizerDeviceAPI != nil }

    /// Whether this build has a `/device/v1` host at all: `SettingsView` only offers the switch when it can work.
    var organizerDeviceSyncAvailable: Bool { organizerDeviceAPI != nil }

    /// Dismisses the priority-2 in-app banner (the announcement itself stays in Messages).
    func dismissPriorityAnnouncementBanner() {
        priorityAnnouncementBanner = nil
    }

    /// Milliseconds-since-epoch for the LOG-v1 records this transport emits.
    private static func logMs(_ now: UInt32) -> Int64 { Int64(now) * 1_000 }

    private static func defaultDeviceOutboxStorageURL() -> URL? {
        defaultDedupStorageURL()?
            .deletingLastPathComponent()
            .appendingPathComponent("device-outbox-v1.json")
    }

    /// Grows with the number of *server-resolved reports this phone ever saw*, which is bounded in practice by the
    /// festival itself (LOW-6 reports live 20 min – 3 h); the ids are 16-byte hex strings, so even an absurd turnout
    /// keeps this a small `UserDefaults` array. Nothing else in the app writes to this key.
    private static func loadResolvedReportIds(_ defaults: UserDefaults) -> Set<Data> {
        let saved = defaults.array(forKey: DefaultsKey.serverResolvedReportIds) as? [String] ?? []
        return Set(saved.compactMap { Data(hexString: $0) })
    }

    private func saveServerResolvedReportIds() {
        userDefaults.set(
            serverResolvedReportIds.map(\.hexString).sorted(),
            forKey: DefaultsKey.serverResolvedReportIds
        )
    }

    private func saveAnnouncementSyncState() {
        userDefaults.set(announcementSync.encoded(), forKey: DefaultsKey.announcementSyncState)
    }

    /// Mirrors a phone-originated LOW-6 frame to `POST /device/v1/frames`, offline-safe.
    ///
    /// Only REPORT and VOTE are mirrored: a RESOLVE is signed by an organizer key and belongs to the desk. The frame
    /// is stored *exactly as signed*, so the server decodes it with `core/reports/report.mjs` — no second model, no
    /// re-encoding. BLE has already been handed the frame by `originateIssueReportFrame` before this runs, and this
    /// only appends to a value type plus a small JSON file: it can never delay the radio.
    private func mirrorIssueReportFrameOnline(_ frame: LinkUpFrame, now: Date) {
        guard issueReportSyncAllowed else { return }
        guard case let .success(event) = IssueReportCodec.decode(frame: frame, keyStore: keyStore) else { return }
        let kind: DeviceReportOutbox.Kind
        switch event.body {
        case .report(_, _, _): kind = .report
        case .vote(_, _): kind = .vote
        case .resolve(_, _): return
        }
        guard let raw = try? frame.encode() else { return }
        let t = UInt32(now.timeIntervalSince1970)
        deviceReportOutbox.prune(now: t)
        guard deviceReportOutbox.enqueue(
            id: event.msgId.hexString,
            frameHex: raw.hexString,
            kind: kind,
            createdAt: event.createdAt,
            expiresAt: UInt32(clamping: frame.expiresAt)
        ) else { return }
        deviceReportOutbox.save()
        if deviceOutboxCount != deviceReportOutbox.count { deviceOutboxCount = deviceReportOutbox.count }
        // Try immediately when the phone has a network; offline this is a no-op that keeps the entry queued.
        organizerSyncTick(now: now)
    }

    /// Starts the foreground 60 s round (enroll, drain the outbox, refresh exact counts and announcements).
    private func startOrganizerSync() {
        organizerSyncTimer?.invalidate()
        organizerSyncTimer = Timer.scheduledTimer(
            withTimeInterval: Self.organizerSyncIntervalSec,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.organizerSyncTick() }
        }
        organizerSyncTimer?.tolerance = 5
        organizerSyncTick()
    }

    /// One round, if allowed right now. Foreground only: no `/device/v1` traffic while the app is in the
    /// background (the same rule as the crowd uplink; BLE keeps running there).
    func organizerSyncTick(now: Date = Date()) {
        guard issueReportSyncAllowed, isInForeground, !deviceSyncInFlight else { return }
        deviceSyncInFlight = true
        Task { @MainActor [weak self] in
            await self?.runOrganizerSyncRound(now: now)
            self?.deviceSyncInFlight = false
        }
    }

    /// The round itself, spelled out so a test can drive it deterministically (no wall-clock sleeping).
    /// Every step is independently fallible and silent: a failure never surfaces as a user-facing error.
    func runOrganizerSyncRound(now: Date = Date()) async {
        guard issueReportSyncAllowed, let api = organizerDeviceAPI else { return }
        let t = UInt32(now.timeIntervalSince1970)
        guard let token = await ensureDeviceToken(api: api) else { return }
        await flushDeviceOutbox(api: api, now: t)
        await refreshActiveReports(api: api, now: t)
        await refreshOrganizerAnnouncements(api: api, deviceToken: token, now: t)
    }

    /// `POST /device/v1/enroll` once per install; the token is persisted and reused until the server rejects it.
    @discardableResult
    func ensureDeviceToken(api: OrganizerDeviceAPI) async -> String? {
        if let deviceToken, !deviceToken.isEmpty { return deviceToken }
        guard !deviceEnrollInFlight else { return nil }
        deviceEnrollInFlight = true
        defer { deviceEnrollInFlight = false }
        let key = anonymousReportKeyStore.loadOrCreate()
        let publicKey = key.publicKey.rawRepresentation
        guard let proof = try? key.signature(
            for: OrganizerDeviceClient.enrollProofMessage(installPublicKey: publicKey)
        ) else { return nil }
        guard let token = try? await api.enroll(installPublicKey: publicKey, proof: proof),
              !token.isEmpty else { return nil }
        deviceToken = token
        (api as? OrganizerDeviceClient)?.deviceToken = token
        return token
    }

    /// Drains what is due, oldest first. Each entry is one LOW-6 `msg_id`; a 204/duplicate answer is success, so an
    /// idempotent resend just clears the entry. Offline stops the round and leaves the backoff ladder in charge.
    func flushDeviceOutbox(api: OrganizerDeviceAPI, now: UInt32) async {
        deviceReportOutbox.prune(now: now)
        let due = deviceReportOutbox.dueEntries(now: now)
        guard !due.isEmpty else {
            if deviceOutboxCount != deviceReportOutbox.count { deviceOutboxCount = deviceReportOutbox.count }
            return
        }
        for entry in due {
            guard let frame = entry.frameData else {
                deviceReportOutbox.remove(id: entry.id)
                continue
            }
            do {
                let response = try await api.postFrame(frame)
                if response.accepted {
                    deviceReportOutbox.remove(id: entry.id)
                } else {
                    deviceReportOutbox.recordFailure(
                        id: entry.id, now: now, error: response.reason ?? "rejected"
                    )
                }
            } catch OrganizerDeviceAPIError.unauthorized {
                // The token died (server rotated it): forget it, re-enroll on the next round, keep the entry.
                deviceToken = nil
                (api as? OrganizerDeviceClient)?.deviceToken = nil
                deviceReportOutbox.recordFailure(id: entry.id, now: now, error: "unauthorized")
                break
            } catch {
                deviceReportOutbox.recordFailure(id: entry.id, now: now, error: Self.describe(error))
                break
            }
        }
        deviceReportOutbox.save()
        if deviceOutboxCount != deviceReportOutbox.count { deviceOutboxCount = deviceReportOutbox.count }
    }

    /// `GET /device/v1/reports/active?since=`: exact counts + status for the pins, and the signed frames this phone
    /// has not seen. Frames take the ordinary BLE path (`handleIncomingRawFrame`), so they are verified, deduped,
    /// applied and relayed exactly like a radio frame — the server is a second *transport*, never a second decoder.
    func refreshActiveReports(api: OrganizerDeviceAPI, now: UInt32) async {
        guard let response = try? await api.fetchActive(since: activeReportsSince) else { return }
        var states: [Data: IssueReportState] = [:]
        var resolved: Set<Data> = []
        for dto in response.reports {
            guard let id = Data(hexString: dto.reportId) else { continue }
            if let status = IssueReportStatus(rawValue: dto.status), !status.isVisible {
                resolved.insert(id)
            } else {
                states[id] = IssueReportState(
                    yes: dto.yes,
                    no: dto.no,
                    status: IssueReportStatus(rawValue: dto.status) ?? .active
                )
            }
        }
        if serverReportStates != states { serverReportStates = states }
        if !resolved.isSubset(of: serverResolvedReportIds) {
            serverResolvedReportIds.formUnion(resolved)
            saveServerResolvedReportIds()
        }
        for hex in response.frames {
            guard let raw = Data(hexString: hex) else { continue }
            handleIncomingRawFrame(raw, fromPeerId: nil, now: now)
        }
        if response.serverTime > activeReportsSince { activeReportsSince = response.serverTime }
        refreshIssueReports(now: Date(timeIntervalSince1970: TimeInterval(now)))
    }

    /// `GET /device/v1/announcements?since=`: id-deduped, then each frame goes through the BLE BCAST path.
    func refreshOrganizerAnnouncements(api: OrganizerDeviceAPI, deviceToken: String, now: UInt32) async {
        let pollStart = now
        guard let items = try? await api.fetchAnnouncements(
            since: announcementSync.requestSince,
            deviceToken: deviceToken
        ) else { return }
        for item in items {
            ingestOrganizerAnnouncement(item, now: now)
        }
        // The cursor moves to when the poll *started*, so anything published mid-flight is fetched again and the id
        // set turns that repeat into a no-op.
        announcementSync.advanceSince(pollStart)
        saveAnnouncementSyncState()
    }

    /// One fetched announcement, through the *same* decode path as a BLE BCAST: frame bytes → relay engine (verify
    /// against `org_keys.json`, dedup, relay) → `processDeliveredFrame` (Messages + notification). A frame whose
    /// signature or key does not verify is dropped there and LOG-v1-logged with the radio's own drop reasons; an
    /// item the API itself cannot decode is logged here as `device_v1_announcement_rejected`.
    @discardableResult
    func ingestOrganizerAnnouncement(_ item: DeviceAnnouncementDTO, now: UInt32) -> Bool {
        guard announcementSync.shouldIngest(id: item.id) else { return false }
        guard now <= item.expiresTs else {
            // Late but not broken: `GET` may return a frame that expired while in flight.
            announcementSync.markSeen(id: item.id)
            return false
        }
        guard let raw = item.frameData else {
            announcementSync.markSeen(id: item.id)
            eventLogger.logDrop(
                reason: "device_v1_announcement_rejected",
                extra: ["why": .string("bad_frame"), "ann_id": .string(item.id)],
                nowMs: Self.logMs(now)
            )
            return false
        }
        let outcome = handleIncomingRawFrame(raw, fromPeerId: nil, now: now)
        announcementSync.markSeen(id: item.id)
        guard let delivered = outcome.deliveredFrame else { return false }
        if delivered.type == .bcast, item.isPriorityBanner,
           let alert = organizerAlerts.first(where: { $0.id == delivered.msgId }) {
            // Priority 2: on top of Messages, a banner (shown until dismissed).
            priorityAnnouncementBanner = alert
        }
        return true
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case OrganizerDeviceAPIError.offline: return "offline"
        case OrganizerDeviceAPIError.notEnrolled: return "not_enrolled"
        case OrganizerDeviceAPIError.unauthorized: return "unauthorized"
        case OrganizerDeviceAPIError.rateLimited: return "rate_limited"
        case let OrganizerDeviceAPIError.rejected(code): return "rejected:\(code)"
        case let OrganizerDeviceAPIError.server(status): return "server:\(status)"
        case OrganizerDeviceAPIError.badResponse: return "bad_response"
        default: return "error"
        }
    }

    private func loadIssueReportIdMap(key: String, now: UInt32) -> [Data: UInt32] {
        let raw = userDefaults.dictionary(forKey: key) as? [String: Int] ?? [:]
        var result: [Data: UInt32] = [:]
        for (hex, expiresAt) in raw where expiresAt > Int(now) {
            if let id = Data(hexString: hex), let e = UInt32(exactly: expiresAt) { result[id] = e }
        }
        return result
    }

    private func saveIssueReportIdMap(_ map: [Data: UInt32], key: String) {
        let now = UInt32(Date().timeIntervalSince1970)
        let kept = map.filter { $0.value > now }
        userDefaults.set(Dictionary(uniqueKeysWithValues: kept.map { ($0.key.hexString, Int($0.value)) }), forKey: key)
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
        // RADAR-3 §3: unpairing sends FLAG_STOP if the friend recently got our position, then forgets them.
        if let xpk = pairedFriends[index].x25519PublicKey, locationSharing.lastCoordsTxAt[friendId] != nil {
            let ts = UInt32(Date().timeIntervalSince1970)
            if let stop = locationSharing.makeStopFrame(to: friendId, peerXpk: xpk, now: ts) { originateLoc(stop) }
        }
        // NET-LOC: same for a mailbox that may still hold our coordinates (review #4926).
        if netLocClient.isEnabled, let xpk = pairedFriends[index].x25519PublicKey,
           locationSharing.lastNetCoordsPutAt[friendId] != nil,
           let stop = locationSharing.makeNetStop(to: friendId, peerXpk: xpk, now: UInt32(Date().timeIntervalSince1970)) {
            netLocClient.put(path: stop.path, body: stop.body)
            radar3NetTx += 1
        }
        radar3NetAgeSec.removeValue(forKey: friendId)
        if findFriendId == friendId { stopFind() }
        radar6PeerHistory.removeValue(forKey: friendId)
        locationSharing.forgetPeer(friendId)
        uwbCoordinator.handleFriendUnpaired(friendId)
        radarDirectionSources.removeValue(forKey: friendId)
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
            case let .pair(userId, _):
                // AUDIT-3: a v1 QR has no LOW-2 location keys. Do not add a keyless friend;
                // refuse the scan and ask the friend to update. Own-QR is refused first.
                let message: String
                if userId == ownUserId {
                    message = "That's your own LinkUp QR code."
                } else {
                    message = "Ask your friend to update LinkUp."
                }
                errorMessage = message
                return .failure(QRScanError(message: message))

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
                // AUDIT-2 (e9d18722): a QR code alone must never add or replace a trusted organizer.
                switch OrganizerKeyImportPlanner.decide(
                    keyId: keyId,
                    publicKey: publicKey,
                    label: label,
                    store: keyStore
                ) {
                case let .needsConfirmation(pending):
                    pendingOrganizerKeyImport = pending
                    let success = QRScanSuccess.organizerKeyNeedsConfirmation(label: pending.label)
                    statusBanner = success.message
                    return .success(success)
                case let .alreadyImported(existingLabel):
                    let success = QRScanSuccess.addedOrganizerKey(keyId: keyId, label: existingLabel)
                    statusBanner = success.message
                    return .success(success)
                case .storeFull:
                    let message = "Too many organizers saved on this phone."
                    errorMessage = message
                    return .failure(QRScanError(message: message))
                }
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

    // MARK: - AUDIT-2: confirmed organizer key imports (e9d18722)

    /// Stores the scanned organizer key after the attendee confirmed label + fingerprint.
    /// Returns the message to show; also sets `statusBanner`/`errorMessage`.
    @discardableResult
    func confirmPendingOrganizerKeyImport() -> String {
        guard let pending = pendingOrganizerKeyImport else { return "Nothing to add." }
        pendingOrganizerKeyImport = nil
        do {
            let orgKey = try pending.makeKey()
            try keyStore.addKey(orgKey)
            persistScannedOrganizerKey(orgKey)
            let message = "Added organizer: \(orgKey.label)."
            statusBanner = message
            return message
        } catch {
            let message = Self.describeQRError(error)
            errorMessage = message
            return message
        }
    }

    /// Drops the scanned organizer key; nothing is stored or persisted.
    func cancelPendingOrganizerKeyImport() {
        pendingOrganizerKeyImport = nil
        statusBanner = nil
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

// MARK: - RADAR r6 (SPEC_CHANGE #6814): friend always a POINT, "Nearby, no direction" list, Find mode

/// One paired friend as the r6 radar shows it.
struct Radar6Friend: Identifiable, Equatable {
    let id: Data
    let name: String
    /// nil → no GPS / UWB: listed under "Nearby, no direction".
    let plot: Radar6.Plot?
    let rssiDistanceM: Double?
    /// Seconds since the friend's position arrived (nil for UWB / RSSI only).
    let updatedAgeSec: Int?
    let viaInternet: Bool
    let uwb: Bool
}

extension AppState {
    private static let radar6HistoryKeepSec: Double = 60

    func radar6RecordOwnFix(_ fix: Radar6.Fix) {
        radar6OwnHistory.append(fix)
        radar6OwnHistory.removeAll { fix.t - $0.t > Radar6.smoothWindowSec }
    }

    /// Copies the newest BLE / NET fix of every keyed friend into the smoothing history (once per fix).
    fileprivate func radar6RecordPeerFixes(now: UInt32) {
        for friend in pairedFriends where friend.x25519PublicKey != nil {
            var list = radar6PeerHistory[friend.id] ?? []
            if let f = Radar3.cachedFix(locationSharing.entry(for: friend.id), now: now) {
                let fix = Radar6.Fix(latitude: f.latitude, longitude: f.longitude, accuracyM: f.accuracyMeters, t: Double(f.rxAt))
                if !list.contains(where: { $0.fix == fix }) {
                    list.append((fix, Double(Radar3.cacheTtlSec), false))
                }
            }
            if let n = locationSharing.netEntry(for: friend.id)?.netFix, let rx = n.rxAt {
                let fix = Radar6.Fix(latitude: n.latitude, longitude: n.longitude, accuracyM: n.accuracyMeters, t: Double(rx))
                if !list.contains(where: { $0.fix == fix }) {
                    list.append((fix, Double(Radar3.netFixMaxAgeSec), true))
                }
            }
            list.removeAll { Double(now) - $0.fix.t > Self.radar6HistoryKeepSec }
            radar6PeerHistory[friend.id] = list.isEmpty ? nil : list
        }
    }

    /// r6 plot for one friend: UWB point if RADAR-2 ranges it, else a GPS point from the smoothed positions
    /// (own fix ≤ 10 s, friend fix within its TTL), else nil.
    func radar6Plot(for friendId: Data, now: Date = Date()) -> (plot: Radar6.Plot, ageSec: Int?, viaInternet: Bool, uwb: Bool)? {
        if case let .uwb(bearing, distance) = radarDirectionSources[friendId],
           let p = Radar6.plotUWB(bearingDeg: bearing, distanceM: distance) {
            return (p, nil, false, true)
        }
        // r6 rule 1 validity (own fix ≤ 10 s, BLE LOC ≤ 45 s / NET ≤ 60 s) is RADAR-3's source selection.
        let gpsValid: Bool
        switch radarDirectionSources[friendId] {
        case .gps, .uwb: gpsValid = true
        default: gpsValid = false
        }
        guard gpsValid else { return nil }
        let t = now.timeIntervalSince1970
        guard let location = lastLocation, location.horizontalAccuracy > 0 else { return nil }
        let ownNow = Radar6.OwnNow(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyM: location.horizontalAccuracy,
            ageSec: max(0, t - location.timestamp.timeIntervalSince1970)
        )
        let ownCurrentT = location.timestamp.timeIntervalSince1970
        let ownHistory = radar6OwnHistory.filter { $0.t != ownCurrentT }
        // Peer: the source RADAR-3 selected (BLE LOC first, else NET), with that source's earlier fixes.
        let history = radar6PeerHistory[friendId] ?? []
        let ts = UInt32(t)
        let ble = Radar3.cachedFix(locationSharing.entry(for: friendId), now: ts)
        let viaInternet = ble == nil
        let peer: Radar6.Fix
        if let ble {
            peer = Radar6.Fix(latitude: ble.latitude, longitude: ble.longitude, accuracyM: ble.accuracyMeters, t: Double(ble.rxAt))
        } else if let n = locationSharing.netEntry(for: friendId)?.netFix, let rx = n.rxAt {
            peer = Radar6.Fix(latitude: n.latitude, longitude: n.longitude, accuracyM: n.accuracyMeters, t: Double(rx))
        } else {
            return nil
        }
        let peerHistory = history.filter { $0.viaInternet == viaInternet && $0.fix != peer }.map(\.fix)
        let maxAge = Double(viaInternet ? Radar3.netFixMaxAgeSec : Radar3.cacheTtlSec)
        guard let plot = Radar6.plotGPS(now: t, own: ownNow, peer: peer, ownHistory: ownHistory,
                                        peerHistory: peerHistory, peerMaxAgeSec: maxAge) else { return nil }
        let ageSec = Int(max(0, t - peer.t))
        if case let .uwb(_, uwbDistance) = radarDirectionSources[friendId], uwbDistance.isFinite {
            // Distance-only UWB (bearing outside the NI field of view): GPS bearing, UWB distance.
            var p = plot
            p.distanceM = uwbDistance
            p.precision = Radar6.precision(distanceM: uwbDistance, haloM: p.haloM)
            p.label = Radar6.label(distanceM: uwbDistance, haloM: p.haloM)
            return (p, ageSec, viaInternet, true)
        }
        return (plot, ageSec, viaInternet, false)
    }

    /// Every paired friend the radar can show: a point (GPS / UWB) or, if only seen over BLE, a list row.
    func radar6Friends(now: Date = Date()) -> [Radar6Friend] {
        let ble = Dictionary(discoveredPeers.map { ($0.userId, $0) }, uniquingKeysWith: { a, _ in a })
        return pairedFriends.compactMap { f in
            let peer = ble[f.id]
            let name = f.displayName.isEmpty ? (peer?.displayName ?? "Friend") : f.displayName
            if let r = radar6Plot(for: f.id, now: now) {
                return Radar6Friend(id: f.id, name: name, plot: r.plot, rssiDistanceM: peer?.estimatedMeters,
                                    updatedAgeSec: r.ageSec, viaInternet: r.viaInternet, uwb: r.uwb)
            }
            guard let peer else { return nil }
            return Radar6Friend(id: f.id, name: name, plot: nil, rssiDistanceM: peer.estimatedMeters,
                                updatedAgeSec: nil, viaInternet: false, uwb: false)
        }
        .sorted { ($0.name.lowercased(), $0.id.hexString) < ($1.name.lowercased(), $1.id.hexString) }
    }

    fileprivate func radar6CountTick(now: Date) {
        guard isRadarVisible || findFriendId != nil else { return }
        for f in radar6Friends(now: now) {
            if f.plot != nil { radar6PointTicks += 1 } else { radar6ListTicks += 1 }
        }
        if findFriendId != nil, !findUsedUWB, let id = findFriendId, radar6Plot(for: id, now: now)?.uwb == true {
            findUsedUWB = true
            radar6FindUWBUsed += 1
        }
    }

    // MARK: Find mode

    /// Opens Find for a paired friend: REQ every 2 s, best-for-navigation GPS, NI (UWB) for this friend only.
    func startFind(_ friendId: Data) {
        guard isPaired(friendId) else { return }
        if findFriendId != nil { stopFind() }
        findFriendId = friendId
        findRssiSamples = []
        findUsedUWB = false
        radar6FindSessions += 1
        headingMonitor.setFindMode(true)
        findUWBTask?.cancel()
        findUWBTask = Task { @MainActor [weak self] in
            await self?.uwbCoordinator.startFind(for: friendId)
        }
        radar3Tick()
    }

    /// Leaves Find: no more 2 s REQ, GPS back to normal, NI session closed.
    func stopFind() {
        guard let id = findFriendId else { return }
        findFriendId = nil
        findRssiSamples = []
        findUWBTask?.cancel()
        findUWBTask = nil
        uwbCoordinator.stopFind(for: id)
        headingMonitor.setFindMode(false)
        refreshRadar3BackgroundLocation()
    }

    /// Warmer / colder from the RSSI trend of the found friend.
    var findTrend: Radar6.Trend {
        Radar6.rssiTrend(findRssiSamples)
    }

    // MARK: UI-test fixture (DEBUG only)

    #if DEBUG
    private func startRadar6Fixture() {
        let ana = Data(hexString: "a1a1a1a1a1a1a1a1")!
        let bob = Data(hexString: "b2b2b2b2b2b2b2b2")!
        let key = Data(repeating: 9, count: 32)
        pairedFriends = [
            PairedFriend(id: ana, displayName: "Ana", pairedAt: Date(), ed25519PublicKey: nil, x25519PublicKey: key),
            PairedFriend(id: bob, displayName: "Bob", pairedAt: Date(), ed25519PublicKey: nil, x25519PublicKey: key),
        ]
        let seed = { [weak self] in
            guard let self else { return }
            let t = Date().timeIntervalSince1970
            self.lastLocation = CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 43.9658, longitude: 28.6430), altitude: 0,
                horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: Date()
            )
            // Ana ~18 m north-east with GPS (RAM receiver entry, as if a LOC arrived); Bob only over Bluetooth.
            self.locationSharing.debugSetReceivedFix(for: ana, Radar3.ReceivedFix(
                latitude: 43.96592, longitude: 28.64315, accuracyMeters: 6, rxAt: UInt32(t)
            ))
            self.radarDirectionSources[ana] = .gps(selfLat: 43.9658, selfLon: 28.6430, selfAccuracyMeters: 5,
                                                   peerLat: 43.96592, peerLon: 28.64315, peerAccuracyMeters: 6)
            let now = Date()
            self.discoveredPeers = [
                RadarPeer(userId: ana, displayName: "Ana", rawRSSI: -60, smoothedRSSI: -60, estimatedMeters: 15,
                          lastSeen: now, peripheralId: UUID()),
                RadarPeer(userId: bob, displayName: "Bob", rawRSSI: -70, smoothedRSSI: -70, estimatedMeters: 8,
                          lastSeen: now, peripheralId: UUID()),
            ]
        }
        seed()
        radar6FixtureTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in seed() }
        }
    }
    #endif
}
