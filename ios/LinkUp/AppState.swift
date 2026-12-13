import Combine
import CoreBluetooth
import CoreLocation
import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Compass Heading Monitor

private final class HeadingMonitor: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    var onHeadingUpdate: ((Double, Double) -> Void)?
    /// OWN-VELOCITY: raw heading (deg), whether it is true north (else magnetic), accuracy (deg), sample time.
    ///
    /// FIND-DIRECTION-TELEMETRY (b38e79f6): `magnetic` and `trueHeading` are passed SEPARATELY as well, because the
    /// declination between them is the one systematic skew a PDR-built velocity — and therefore a range-rate arrow —
    /// inherits, and a field log that only carries the already-resolved heading cannot show it. `CLHeading` reports
    /// `trueHeading == -1` until it can resolve one (needs a location fix), which is why the resolved value falls back
    /// to magnetic and the pair is logged with its own two sentinels.
    var onRawHeading: ((_ heading: Double, _ isTrueNorth: Bool, _ accuracy: Double, _ at: Date,
                        _ magnetic: Double, _ trueHeading: Double) -> Void)?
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
        // P1 (11a6cd45 / audit be1b09e0 §4.1): a magnetic compass needs NO Location permission, so the launch
        // path never asks for one. `startUpdatingHeading()` works with zero grants; `startUpdatingLocation()`
        // simply delivers nothing until the user opts in from the offline map or RADAR-3 sharing.
        startHeading()
        // CAL-3: with When-In-Use permission, fixes place the phone inside a stage polygon. No permission →
        // no fixes → crowd shown as "Near you" without a stage. LOW-6: the Report button and the 50 m prompt
        // need fixes too, also on devices without a compass (so location no longer waits for heading).
        startLocation()
    }

    /// The only place this class can ask for Location: an explicit in-app choice that needs own GPS
    /// (RADAR-3 "Share my position with friends nearby"). Never called from launch, onboarding or the radar
    /// appearing on screen.
    func requestLocationAuthorization() {
        guard manager.authorizationStatus == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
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
        onRawHeading?(heading, newHeading.trueHeading >= 0, newHeading.headingAccuracy, newHeading.timestamp,
                      newHeading.magneticHeading, newHeading.trueHeading)
    }
}

// MARK: - QR Scan Results

enum QRScanSuccess: Equatable, Sendable {
    case pairedFriend(PairedFriend)
    case pairingRequested(peerDisplayName: String)
    /// QR-PAIR-FIX: the scanned friend's own request to us is already on screen; no second request is sent.
    case pairingAlreadyInProgress(peerDisplayName: String)
    case addedOrganizerKey(keyId: UInt8, label: String)
    /// AUDIT-2 (e9d18722): scanned organizer key staged until the attendee confirms it.
    case organizerKeyNeedsConfirmation(label: String)

    var message: String {
        switch self {
        case .pairedFriend(let friend):
            return "Added \(friend.displayName) as a friend."
        case .pairingRequested(let peerDisplayName):
            return "Sending friend request to \(peerDisplayName)…"
        case .pairingAlreadyInProgress(let peerDisplayName):
            return "\(peerDisplayName) is already adding you. Compare the code on both phones."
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
    #if DEBUG
    /// UWB-FIND-TOKEN: the in-band `RANGE` token exchange, when `linkup.uwbRangeTokenExchange.v1` turned it on.
    /// `nil` in every Release build (the type does not exist there) and nil in Debug unless the flag is set.
    private var uwbRangeExchange: UWBRangeTokenExchange?
    /// RANGE-CARRIER-RX-PEER: the `CBCentral` that wrote the frame being processed right now (main actor, set only
    /// for the duration of one `handleIncomingRawFrame` call from the BLE write path).
    private var currentRxWriterCentralId: UUID?
    /// Last line from the exchange, for a bug report. Byte counts and refusal names only — never a token.
    @Published private(set) var uwbTokenExchangeLog: String? {
        didSet {
            #if DEBUG
            if let line = uwbTokenExchangeLog { eventLogger.logUWBExchange(line: line) }
            #endif
        }
    }
    #endif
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

    /// PAIR-ACK (field bug fe31fd99 / 362c3875): a `FRIEND_ACK` we queued for an initiator and still owe it.
    struct PendingPairingAck: Equatable {
        let msgId: Data
        let hadIdentifiedLink: Bool
        let queuedAt: Date
    }

    /// How a `FRIEND_ACK` leaves the phone (`pairing_ack_tx_path`). `SPEC.md §3` has no notify/indicate path
    /// ("the sender is always the central"), so a frame can only leave by connecting to the peer's peripheral:
    /// `identity-connect` means that connect had to read the peer's `IDENTITY` first because the peer was not
    /// identified yet (the field failure); `same-link` and `pull` are named for completeness and are not
    /// implementable on the v1 GATT profile.
    enum PairingAckPath: String {
        case sameLink = "same-link"
        case pull = "pull"
        case identityConnect = "identity-connect"
    }

    /// PAIR-ACK: queued ACKs by initiator `user_id`, cleared when the transport confirms the write.
    private var pendingPairingAckByPeer: [Data: PendingPairingAck] = [:]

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
    /// ANNOUNCE-IOS (§5.3): "Organizer announcements online". ON by default so a phone that already has the
    /// organizer host actually receives the desk's signed announcements (it never did before this task: nothing
    /// under `ios/` called `/device/v1`). Turning it OFF makes no request at all, and it is inert on a build with
    /// no host. Only the anonymous install key (§3 bearer) and `?since=`/`?zone=` leave the phone.
    @Published var fetchAnnouncementsOnline: Bool {
        didSet { userDefaults.set(fetchAnnouncementsOnline, forKey: DefaultsKey.fetchAnnouncementsOnline) }
    }
    /// DEVICE-ENROLL-IOS (§5.0): "Register this phone with organizers". This is the affordance enrollment needs:
    /// the desk's device surface authenticates an install by a row keyed on this phone's anonymous install key,
    /// and creating that row is a request of its own (the app cannot delete it later — the contract has no
    /// route for that, so the switch is honest about it in its footer). ON by default, like the announcement
    /// fetch it enables: a fresh install that never enrolled answers `401 unauthorized` to the very feed the
    /// demo needs. Turning it OFF forgets the local enrollment and sends no enrollment request.
    @Published var registerAnnouncementsDevice: Bool {
        didSet {
            userDefaults.set(registerAnnouncementsDevice, forKey: DefaultsKey.registerAnnouncementsDevice)
            if oldValue && !registerAnnouncementsDevice {
                deviceEnroller?.clearEnrollment()
            }
        }
    }
    /// RADAR-3 (docs/spec/RADAR-3.md §3): "Share my position with friends nearby". Default OFF until accepted.
    /// Turning it OFF sends one encrypted FLAG_STOP to nearby friends that recently got our position.
    #if DEBUG
    /// QR-MUTUAL-SCAN-FALLBACK: the human lead's demo fallback, **DEBUG builds only and OFF by default**.
    ///
    /// ON = a `v=2` QR scan adds the friend from the keys the code already carries (`id`, `n`, `pk`, `ik`) instead of
    /// running `FRIEND_REQ` → `FRIEND_ACK` → SAS → `FRIEND_CONFIRM`. Each phone still scans the other's code; only the
    /// round-trip that would re-deliver those four fields is skipped. Writes through `addOrUpdateFriend`, the same
    /// writer a completed handshake uses, so the friend is indistinguishable afterwards. No frame, no new opcode.
    /// Refusals (own code, v1 keyless, malformed) are unchanged. See `QRMutualScanFallback` and the "Pairing (debug)"
    /// row in Settings › Developer.
    @Published var qrMutualScanFallbackEnabled: Bool {
        didSet { userDefaults.set(qrMutualScanFallbackEnabled, forKey: QRMutualScanFallback.defaultsKey) }
    }
    #endif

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
            if !oldValue && shareLocationNearby {
                // P1 (11a6cd45): Location is asked ONLY here — an explicit in-app choice that needs own GPS.
                // Launch, onboarding and opening the radar never ask.
                headingMonitor.requestLocationAuthorization()
                radar3Tick()
            }
            refreshRadar3BackgroundLocation()
        }
    }
    /// NET-LOC opt-in (Android parity, UplinkOptIn.KEY_NET_LOCATION; alex-claude ruling #7503): "Friend location
    /// over internet", a SEPARATE consent for the blind-mailbox upload, default OFF. NET-LOC runs only with this ON
    /// and `shareLocationNearby` ON and a build host. Turning it OFF first sends one NET FLAG_STOP (like the sharing
    /// switch), so no mailbox keeps our coordinates.
    @Published var netLocationOptIn: Bool {
        didSet {
            guard netLocationOptIn != oldValue else { return }
            userDefaults.set(netLocationOptIn, forKey: DefaultsKey.netLocationOptIn)
            if oldValue && !netLocationOptIn { sendRadar3NetStops() }
            netLocClient.setNetLocationOptIn(netLocationOptIn)
            if netLocationOptIn && shareLocationNearby { radar3Tick() }
        }
    }
    /// NET-LOC transport state (both switches + a build host), for Settings tests and diagnostics.
    var netLocTransportEnabled: Bool { netLocClient.isEnabled }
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
    /// HEAT-GRID v2: the newest verified, unexpired ~50 m cell snapshot (BLE v2 BCAST or `GET /grid`), any venue.
    @Published private(set) var heatGridSnapshot: HeatGridSnapshot?
    @Published private(set) var announcementNotificationStatus: AnnouncementNotificationAuthStatus = .notDetermined
    /// False until the system notification status was read once.
    @Published private(set) var notificationStatusKnown = false
    /// P1 (11a6cd45): step 2 of the first run was answered once ("Enable Bluetooth" or "Not now"); asked once.
    @Published private(set) var bluetoothStepAnswered: Bool
    /// P1: the user turned the transport on (at the step, or later from the radar banner). Persisted, so a
    /// "Not now" is never silently undone by a later launch.
    @Published private(set) var bluetoothUserEnabled: Bool
    /// Limited Read-Only Mode: no BLE transport because the user has not enabled Bluetooth (yet).
    /// Cached stages, saved conversations, the offline map and "My QR" keep working (`LimitedMode.capabilities`).
    var limitedMode: Bool { !bluetoothUserEnabled }
    /// "Hide previews": message notifications say "New message" instead of the text.
    @Published var hideMessagePreviews: Bool {
        didSet { userDefaults.set(hideMessagePreviews, forKey: DefaultsKey.hideMessagePreviews) }
    }
    /// "Mute alerts" (Android parity, b491a7dd): no message or announcement notifications while ON. Messages and
    /// announcements still arrive and show in the app. Default OFF.
    @Published var muteAlerts: Bool {
        didSet { userDefaults.set(muteAlerts, forKey: DefaultsKey.muteAlerts) }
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
    /// 42c15e2f (DEBUG only): obstacle-blocked peer IDs mirrored from `bleManager` for DeveloperView.
    @Published private(set) var demoBlockedPeers: Set<Data> = []
    #endif
    private var crowdRefreshTimer: Timer?
    /// LOC-FAR: last `radar_plot` detail + time per friend (RAM only, throttles the LOG-v1 record).
    private var radar6PlotLogState: [Data: (detail: [String: String], at: Double)] = [:]
    /// RADAR-PRECISION F1: per-friend "RSSI contradicts GPS" hysteresis (RAM only).
    private var radar6Contradiction: [Data: Radar6.ContradictionState] = [:]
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
    /// PIN-1: when the current Find was opened (RAM only), so a pin that expires during this Find stays on screen
    /// as "Pin expired" instead of silently switching targets.
    private var findStartedAt: Date?
    /// FIND-WARMTH (d4b9c76f): level by distance (2 s median + hysteresis) of the found friend; the Kalman RSSI
    /// only drives the small secondary trend arrow. RAM only.
    private var findWarmthTracker = FindWarmth.Tracker()
    @Published private(set) var findWarmth: FindWarmth.Output?
    private var findWarmthLastStepAt: Double?
    /// FIND-COMPASS (a72003be): one compass state for the friend open in Find, stepped once per radar tick
    /// (never per redraw, or the enter counter would outrun the data). RAM only; reset when the selection changes.
    private var findCompassState = FindCompass.State()
    /// FIND-COMPASS-TAB-STARTFIND: wall-clock seconds of the last NI start attempt for the open Find session, the
    /// clock `FindRangingKeepalive.shouldAttempt` rate-bounds the retries on.
    private var findRangingAttemptAt: Double?
    @Published private(set) var findCompass: FindCompass.Output?
    /// OWN-VELOCITY: this phone's own velocity (east/north m/s) while Find is open, nil otherwise. Input of the
    /// near-field velocity direction solver; RAM only, never sent or persisted from here.
    @Published private(set) var ownVelocity: OwnVelocity?
    /// Runs CMDeviceMotion / CMPedometer only while Find is open and the app is in the foreground.
    private let ownVelocitySource = OwnVelocitySource()
    /// FIELD-AUDIT (feat/field-permission-audit): the ONE capability audit, shared by the compact banner on Radar
    /// and Find and by the "Field readiness" panel. `lazy` so it can read this object's own published answers
    /// without an init-order dance, and `ObservableObject` so a refresh repaints both surfaces. RAM only.
    lazy var fieldReadiness: FieldReadinessMonitor = FieldReadinessMonitor(
        bluetooth: { [unowned self] in self.bluetoothAvailability },
        notifications: { [unowned self] in
            (known: self.notificationStatusKnown, status: self.announcementNotificationStatus)
        }
    )
    /// `velocity_sample` LOG-v1 rate limit (≤ 1/s).
    private var lastVelocityLogMs: Int64?
    private var findUsedUWB = false
    private var findUWBTask: Task<Void, Never>?
    /// FIND-X-BUTTON-HANG (task aeb2124f): bumped every time Find's UI state is published closed, so the deferred
    /// teardown can tell the session it belongs to from a session that started after the tap. Without it, closing
    /// Find and immediately opening another friend would let the stale block stop the NI session and the CoreMotion
    /// source the new Find had just started. RAM only.
    private var findStopGeneration = 0
    private(set) var radar6FindSessions = 0
    private(set) var radar6FindUWBUsed = 0
    private(set) var radar6PointTicks = 0
    private(set) var radar6ListTicks = 0

    // MARK: UWB-GUIDED-TURN state (RAM only, one per Find session)
    //
    // Stored here rather than next to the methods: a Swift extension cannot declare storage, and the Find guidance
    // methods live in the `extension AppState` that owns the radar tick.

    /// The walk/turn state the Find copy is driven by (defects 2 + 3), fed from the own-heading stream
    /// (`headingMonitor.onRawHeading` — the same samples the velocity estimator gets) plus this walk's PDR travel
    /// (`OwnVelocitySource.travelM`), and stepped once a second from the radar tick so a turn that ended between two
    /// headings leaves `.turning` on time. The turn is OBSERVED here instead of being requested in words from a user
    /// who cannot judge 90 degrees.
    private(set) var findTurn = TurnGuidance()
    /// `prompt_state_changed` / `turn_accumulated_deg` rate limit (≤ 1/s) and the last state written.
    private var lastTurnLogMs: Int64?
    private var lastPromptState: TurnGuidance.Phase?

    // MARK: FIND-DIRECTION-TELEMETRY (task b38e79f6)

    /// The magnetic and true headings as `CLHeading` reported them, -1 when it could not. Distinct from
    /// `headingDegrees`, which is already resolved to one of the two (true when available) and smoothed: the
    /// difference between these two IS the declination a PDR-built bearing inherits, and it cannot be recovered from
    /// the resolved value after the fact.
    private var lastMagneticHeadingDeg: Double = -1
    private var lastTrueHeadingDeg: Double = -1
    /// Ordinal of the Find session the arrows belong to: 1 for the first Find of the launch, +1 on every `startFind`.
    /// It is what groups "one walk" in `tools/ios/triage_events.mjs` without naming a peer — the record has no user id
    /// and no token, only this counter and `peer_open`.
    private(set) var findWalkOrdinal = 0
    /// `OwnVelocitySource.travelM` at the moment the guidance prompt last changed, metres. `find_bearing` logs the
    /// difference, because "how far did you walk AFTER the phone told you to turn" is the number that says whether the
    /// prompt worked, and the absolute total does not.
    private var travelAtPromptChangeM: Double = 0
    /// How many `velocity_sample` records have been written: the number a field run is read for, because zero of them
    /// is exactly what "Find never started, so `startFind` never started the motion source" looks like.
    private(set) var velocitySamplesLogged = 0
    /// `arrow_obtained` / `arrow_invalidated` rate limit (≤ 1/s).
    private var lastArrowLogMs: Int64?
    /// `find_bearing` rate limit (≤ 5/s). FIND-DIRECTION-TELEMETRY: far looser than `arrow_obtained`'s 1/s because the
    /// record exists to be counted per arrow, and the existing 1/s gate silently drops arrows a walk actually produced.
    private var lastFindBearingLogMs: Int64?

    // MARK: LOC-RSSI-EST / LOC-FUSE state (finder-side only, RAM only, never logged or persisted)

    /// LOC-RSSI-EST C1 input: the finder's own GPS track for the last 60 s (`maxWalkWindowSec`).
    private var ownTrackForRssi: [RssiEst.TrackPoint] = []
    /// LOC-RSSI-EST C1 input: this finder's BLE RSSI samples per friend for the last 60 s.
    private var rssiSamplesByFriend: [Data: [(t: Double, rssi: Double)]] = [:]
    /// LOC-RSSI-EST C1 output for the friend open in Find (method C `rssi` of LOC-FUSE).
    private(set) var findWalkEstimate: RssiEst.WalkEstimate?
    /// When the current walk estimate was computed (its LOC-FUSE `at`, local seconds).
    private(set) var findWalkEstimateAt: Double?
    private var findWalkEstimateKey: (count: Int, newest: Double)?
    /// LOC-RSSI-EST C2: body-turn capture in progress (finder turns 360°, phone against the chest).
    private(set) var findTurnStartedAt: Double?
    private(set) var findTurnSamples: [(headingDeg: Double, rssi: Double)] = []
    /// LOC-RSSI-EST C2 output: a bearing cone for Find, never a position.
    private(set) var findTurnBearing: RssiEst.TurnBearing?
    /// A body turn lasts this long (a slow 360°); the capture also stops early on full coverage.
    static let findTurnDurationSec: Double = 12
    #if DEBUG
    /// UI tests: `-LinkUpUITestRadar6` seeds fake friends (no BLE, no location prompt).
    let radar6UITestFixture = ProcessInfo.processInfo.arguments.contains("-LinkUpUITestRadar6")
    /// UI tests: `-LinkUpUITestLocAssist` (LOC-ASSIST 0fff0301): no own GPS, two friends at Sala Halo heard strongly.
    let locAssistUITestFixture = ProcessInfo.processInfo.arguments.contains("-LinkUpUITestLocAssist")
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
    /// RADAR-INDOOR-1 (5f65ead9, F6): fold of the own fixes' accuracy / motion-accuracy fields (never coordinates).
    private var indoorFixState = IndoorFix.State()
    /// F6 "positioning is approximate here": >= 20 s of Wi-Fi-grade own fixes. While true the radar shows no
    /// bearing (F2), distances come from the Bluetooth bands, and the friend row says "GPS imprecise here".
    @Published private(set) var ownPositionApproximate = false
    /// LOC-ASSIST phase 1 (0fff0301): my approximate position from nearby friends when my own fix is missing,
    /// stale, poor or indoor-wrong. LOCAL ONLY: map dot + venue pick; never sent in LOC / NET-LOC / uploads.
    @Published private(set) var assistedOwnPosition: LocAssist.Estimate?
    // LOW-6 issue reports (docs/spec/LOW-6.md §4, §5)
    private var issueReportStore = IssueReportStore()
    private let anonymousReportKeyStore: AnonymousReportKeyStoring
    private lazy var anonymousReportSourceId: Data = IssueReportCodec.sourceId(
        for: anonymousReportKeyStore.loadOrCreate().publicKey.rawRepresentation
    )
    /// PRIV-KEYLINK (HEAT.md §3.1): signs the crowd uplinks (POST /crowd). Derived one-way from the report key,
    /// so the server cannot link this install's crowd uplinks to its REPORTs by key. REPORT/VOTE keep the report key.
    private lazy var crowdSigningKey: Curve25519.Signing.PrivateKey =
        CrowdKey.signingKey(fromReportKey: anonymousReportKeyStore.loadOrCreate())
    /// created_at of the REPORTs this phone sent (sender-side rate limit), persisted.
    private var ownIssueReportTimes: [UInt32] = []
    /// report_id → report expires_at, persisted until expiry.
    private var votedIssueReportIds: [Data: UInt32] = [:]
    private var promptedIssueReportIds: [Data: UInt32] = [:]
    /// PRIV-IOS-REPORTSTORE (8a56d26a): msg_id → expires_at of the REPORT/VOTE/RESOLVE events applied in THIS
    /// process. RAM only, like Android: report frames (with exact lat/lon) are never written to disk. After a
    /// relaunch the store is empty and is refilled from peers (BLE) or the server (LOW-6 §6); this set tells a
    /// dedup-dropped re-delivery of a frame the persisted §6.1 dedup set already knows apart from one already applied.
    private var appliedIssueReportMsgIds: [Data: UInt64] = [:]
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
    /// HEAT-GRID v2 (docs/spec/HEAT-GRID.md): verified grid snapshots (RAM only) and the v2 sync cadence.
    private var heatGridStore = HeatGridClientStore()
    private var lastGridUplinkAt: UInt64?
    private var lastGridFetchAt: UInt64?
    // ANNOUNCE-IOS (4a890f62): `GET /device/v1/announcements?since=` (ORGANIZER-PLATFORM §5.3).
    /// The device announcement transport when the build has an organizer host; nil otherwise. Whether it may
    /// actually be used is a separate, runtime consent gate (`announcementsSyncAllowed`).
    private let announcementsSync: AnnouncementsSyncService?
    /// The `?since=` cursor: always the SERVER's `server_time`, never this phone's clock (§5.3), and monotonic.
    private var announcementsSince: UInt64?
    private var lastAnnouncementFetchAt: UInt64?
    private var announcementsSyncInFlight = false
    // ANNOUNCE-TRUST-FETCH: `GET /org/v1/keys` — the desk's **public** key, fetched over HTTPS instead of pasted
    // or bundled (Models/OrganizerKeyFetch.swift holds the trust rules R1–R7).
    /// The public-keys transport when the build has an organizer host; nil otherwise. Having it is not permission:
    /// it is only used from inside the announcement round, behind the same consent gate.
    private let organizerKeysSync: OrganizerKeysService?
    /// The cached fetched-key snapshot, its TTL, and the single admission path into `keyStore`.
    let organizerKeyTrust: OrganizerKeyTrustStore
    // DEVICE-ENROLL-IOS: `POST /device/v1/enroll` (§5.0). The enroller owns the install-key enrollment fact and
    // the 401 contract; nil on a build with no organizer host (`deviceEnrollAllowed` is the runtime gate).
    private let deviceEnroller: DeviceEnroller?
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
    /// BUGHUNT-1 F1: a peer that has not advertised for this long is no longer "nearby".
    ///
    /// `discoveredPeers` was append-only: a friend who walked away kept the RSSI, the CAL-2 band and the derived
    /// distance of their last advert, and the radar list ("Friends nearby") has no age gate of its own, so it
    /// went on saying "Very close · About 1 m" hours later. 20 s is twice the CAL-2 10 s window and ~10 crowd
    /// ticks, so a peer that is genuinely there is never dropped by a missed advert.
    static let peerStaleAfterSec: TimeInterval = 20
    /// BUGHUNT-1 F1: cap on the remembered `user_id → name` map (peer-controlled keys: any phone can present a
    /// fresh `user_id`, and a name is cosmetic — hop traces fall back to hex when it is evicted).
    static let maxRememberedPeerNames = 512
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
        // P1 (11a6cd45): step 2 of the first run. `answered` keeps "Not now" honest across launches;
        // `enabled` is what actually gates the CoreBluetooth managers.
        static let bluetoothStepAnswered = "linkup.permOnboarding.bluetoothAnswered.v1"
        static let bluetoothUserEnabled = "linkup.permOnboarding.bluetoothEnabled.v1"
        static let hideMessagePreviews = "linkup.hideMessagePreviews.v1"
        static let muteAlerts = "linkup.muteAlerts.v1"
        /// Legacy (pre PRIV-IOS-REPORTSTORE): raw REPORT/VOTE/RESOLVE frames. No longer written; removed at launch.
        static let legacyIssueReportFrames = "linkup.issueReportFrames.v1"
        static let ownIssueReportTimes = "linkup.ownIssueReportTimes.v1"
        static let votedIssueReportIds = "linkup.votedIssueReportIds.v1"
        static let promptedIssueReportIds = "linkup.promptedIssueReportIds.v1"
        static let shareCrowdData = "linkup.shareCrowdData.v1"
        static let fetchAnnouncementsOnline = "linkup.fetchAnnouncementsOnline.v1"
        static let registerAnnouncementsDevice = "linkup.registerAnnouncementsDevice.v1"
        static let showsHeatmapLayer = "linkup.showsHeatmapLayer.v1"
        static let shareLocationNearby = "linkup.radar3.shareNearby.v1"
        static let netLocationOptIn = "linkup.netLocationOptIn.v1"
        static let radar3PromptSeen = "linkup.radar3.promptSeen.v1"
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
        announcementsSyncService: AnnouncementsSyncService? = nil,
        organizerKeysService: OrganizerKeysService? = nil,
        organizerKeyTrust: OrganizerKeyTrustStore? = nil,
        deviceEnroller: DeviceEnroller? = nil,
        heatZones: HeatZonesDocument? = nil,
        uwbCoordinator: RadarUWBCoordinator? = nil
    ) {
        self.venueCatalog = venueCatalog
        self.activeVenueSelection = VenueSelector.selectVenue(venueCatalog)
        self.userDefaults = userDefaults
        let underTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.autoStartsTransport = !underTests
        let reportKeyStore: AnonymousReportKeyStoring = anonymousReportKeyStore
            ?? (underTests ? InMemoryAnonymousReportKeyStore() : KeychainAnonymousReportKeyStore())
        self.anonymousReportKeyStore = reportKeyStore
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
        let storedBluetoothAnswered = userDefaults.object(forKey: DefaultsKey.bluetoothStepAnswered) as? Bool
        let storedBluetoothEnabled = userDefaults.object(forKey: DefaultsKey.bluetoothUserEnabled) as? Bool
        let bluetoothOnboarding = BluetoothOnboardingDefaults.initialState(
            usernameChosen: userDefaults.bool(forKey: DefaultsKey.usernameChosen),
            storedAnswered: storedBluetoothAnswered,
            storedEnabled: storedBluetoothEnabled
        )
        self.bluetoothStepAnswered = bluetoothOnboarding.answered
        self.bluetoothUserEnabled = bluetoothOnboarding.enabled
        if bluetoothOnboarding.answered, storedBluetoothAnswered == nil {
            // Upgrade from a build without step 2: record the answer so the step never appears later.
            userDefaults.set(true, forKey: DefaultsKey.bluetoothStepAnswered)
            userDefaults.set(bluetoothOnboarding.enabled, forKey: DefaultsKey.bluetoothUserEnabled)
        }
        self.hideMessagePreviews = userDefaults.bool(forKey: DefaultsKey.hideMessagePreviews)
        self.muteAlerts = userDefaults.bool(forKey: DefaultsKey.muteAlerts)
        self.shareCrowdData = userDefaults.bool(forKey: DefaultsKey.shareCrowdData)
        // ANNOUNCE-IOS: ON unless the user turned the organizer announcements fetch off (§5.3 consent gate).
        self.fetchAnnouncementsOnline = userDefaults.object(forKey: DefaultsKey.fetchAnnouncementsOnline) as? Bool ?? true
        // DEVICE-ENROLL-IOS: ON unless the user turned enrollment off; a build with no host stays inert either way.
        self.registerAnnouncementsDevice = userDefaults.object(forKey: DefaultsKey.registerAnnouncementsDevice) as? Bool ?? true
        let storedShareLocationNearby = userDefaults.bool(forKey: DefaultsKey.shareLocationNearby)
        self.shareLocationNearby = storedShareLocationNearby
        #if DEBUG
        self.qrMutualScanFallbackEnabled = QRMutualScanFallback.isEnabled(in: userDefaults)
        #endif
        let storedNetLocationOptIn = userDefaults.bool(forKey: DefaultsKey.netLocationOptIn)
        self.netLocationOptIn = storedNetLocationOptIn
        // UPLINK-IOS: the host comes from the build (`LinkUpNetLocBaseURL` ← `LINKUP_CLOUD_BASE_URL`), the
        // opt-ins from the two switches above. All three must hold, and both switches are OFF by default.
        self.netLocClient = NetLocClient(
            baseURLString: Bundle.main.object(forInfoDictionaryKey: CloudBackend.baseURLInfoKey) as? String,
            optedIn: storedShareLocationNearby,
            netLocationOptIn: storedNetLocationOptIn
        )
        self.showsHeatmapLayer = userDefaults.object(forKey: DefaultsKey.showsHeatmapLayer) as? Bool ?? true
        self.heatZones = heatZones ?? HeatZonesDocument.loadBundled()
        // UPLINK-IOS: a real crowd transport as soon as the build has a host. Consent is checked per round by
        // `heatmapSyncAllowed`, so having the object is not permission to use it. Tests inject their own mock
        // and never get a real URLSession.
        let cloudBaseURL: URL? = underTests ? nil : CloudBackend.baseURL()
        self.heatmapSync = heatmapSyncService
            ?? cloudBaseURL.map { HeatmapSyncClient(baseURL: $0) as HeatmapSyncService }
        // ANNOUNCE-IOS (§5.3): the device announcements transport, same host and same "having it is not
        // permission" rule as the crowd transport (`announcementsSyncAllowed`). The bearer IS this install's
        // anonymous Ed25519 public key (§3/§5.0), read per request through the key store — never a new secret.
        // DEVICE-ENROLL-IOS: ONE install key for both halves of the device surface. Enrollment signs with it
        // (§5.0) and the announcement feed presents its pubkey as the bearer (§3), so the two must be the same
        // key or the feed would present a key the desk never enrolled. Named once here instead of repeating the
        // key-store call at both sites, where the second one could drift.
        let installKey: () -> Curve25519.Signing.PrivateKey = { reportKeyStore.loadOrCreate() }
        self.announcementsSync = announcementsSyncService
            ?? cloudBaseURL.map { baseURL in
                AnnouncementsSyncClient(baseURL: baseURL, bearer: {
                    DeviceEnrollment.installPubkeyHex(installKey().publicKey.rawRepresentation)
                }) as AnnouncementsSyncService
            }
        // ANNOUNCE-TRUST-FETCH: the desk's public key, from the same host and over HTTPS only (R3). No bearer —
        // `/org/v1/keys` is public by design, which is what lets a **fresh install that never enrolled** verify the
        // desk's next announcement with no paste step. Under XCTest this stays nil and tests inject a mock.
        self.organizerKeysSync = organizerKeysService
            ?? cloudBaseURL.map { OrganizerKeysClient(baseURL: $0) as OrganizerKeysService }
        // DEVICE-ENROLL-IOS (§5.0): enrollment signs with the SAME install key the announcements client presents
        // as its bearer — the LOW-6 §5 anonymous report key, already persisted in the Keychain by
        // `AnonymousReportKeyStoring`. Signing with anything else would enroll a key that can never post a report
        // (`frame.src_id == SHA-256(install_pubkey)[0..8]`), which is why no second key store is created here.
        self.deviceEnroller = deviceEnroller
            ?? cloudBaseURL.map { baseURL in
                DeviceEnroller(
                    baseURL: baseURL,
                    installPublicKey: { installKey().publicKey.rawRepresentation },
                    sign: { try installKey().signature(for: $0) },
                    store: UserDefaultsDeviceEnrollmentStore(defaults: userDefaults)
                )
            }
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
        // ANNOUNCE-TRUST-FETCH R7 — precedence for a key_id slot is fetched > imported > bundled, and this is the
        // order that implements it: the bundle was loaded first (`loadBundled`, incl. the DEBUG demo key at
        // key_id 1), the user's confirmed imports second, the fetched desk key **last**, so it wins the slot it
        // claims (`OrganizerKeyStore.addKey` replaces by key_id). The collision this settles: the live desk
        // publishes key_id 1 and a DEBUG build already bundles the RFC 8032 demo key at key_id 1 — see
        // `OrganizerKeyTrustOrder.priority(_:)` for why the fetched key must win.
        let trust = organizerKeyTrust ?? OrganizerKeyTrustStore.load(defaults: userDefaults)
        // R2: cached keys go back into the store for verification regardless of age, so a phone that was offline
        // for a week still verifies the frames it already knew how to verify.
        trust.restore(into: loadedKeyStore)
        self.organizerKeyTrust = trust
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

        // UWB-FIND-TOKEN (task 9f2d80e4, lead 2026-12-13): this used to be `exchange: nil` unconditionally, which is
        // why `startFind()` could never start an NI session and `relay_stats.find_uwb_used` stayed 0. A DEBUG build
        // with `linkup.uwbRangeTokenExchange.v1` set gets the in-band RANGE exchange over the existing BLE link;
        // every other build — including every Release build — takes the same `exchange: nil` path as before.
        var resolvedCoordinator = uwbCoordinator
        #if DEBUG
        if resolvedCoordinator == nil, RadarUWBPolicy.isRangeExchangeEnabled(in: userDefaults) {
            let exchange = UWBRangeTokenExchange(
                isPaired: { [weak self] id in self?.isPaired(id) ?? false },
                send: { [weak self] carrier, dst in
                    self?.bleManager.sendDebugRangeCarrier(carrier, to: dst) ?? false
                }
            )
            exchange.onEvent = { [weak self] line in self?.uwbTokenExchangeLog = line }
            self.uwbRangeExchange = exchange
            resolvedCoordinator = RadarUWBCoordinator(
                userDefaults: userDefaults,
                exchange: exchange,
                isPairedFriend: { [weak self] id in self?.isPaired(id) ?? false }
            )
        }
        #endif
        self.uwbCoordinator = resolvedCoordinator ?? RadarUWBCoordinator(
            userDefaults: userDefaults,
            exchange: nil,
            isPairedFriend: { [weak self] id in self?.isPaired(id) ?? false }
        )
        #if DEBUG
        if let exchange = uwbRangeExchange {
            // A peer's RANGE request can arrive before this phone's own session minted a token; announcing it is
            // what lets the exchange answer with a token that belongs to the session that is really running.
            // `uwbCoordinator` is an IUO property, so it must be unwrapped explicitly here: inside this
            // initialiser the implicit unwrap does not apply (found by alex-claude's first real Xcode build).
            // `self.` is required: inside this initialiser the bare name is the `uwbCoordinator:` PARAMETER (nil in
            // production), so `uwbCoordinator?.` silently registered nothing.
            self.uwbCoordinator.setLocalTokenHandler { friendID, token in
                exchange.announce(localToken: token, for: friendID)
            }
            self.uwbCoordinator.setLocalTokenRetractHandler {
                exchange.retractLocalToken()
            }
        }
        // UWB-FIND-GATE-DIAG: one `find_gate` record per Find start attempt. Without it the gate's verdict exists
        // only on the screen, and field run #2 could not say which of five conditions refused (find_sessions > 0,
        // find_uwb_used = 0, zero RANGE frames). Strings only: the line carries no token and no peer id.
        self.uwbCoordinator.setGateDiagnosticSink { [weak self] diagnostic in
            self?.eventLogger.logFindGate(
                refusal: diagnostic.refusal?.rawValue ?? "none",
                line: diagnostic.line
            )
        }
        #endif

        configureCallbacks()
        refreshAnnouncementNotificationStatus()
        startTransportIfFirstRunDone()
        eventLogger.logUWBCaps(detail: NearbyInteractionPeerRanging.capabilitySnapshot().mapValues { .bool($0) })
        // FIND-DISTANCE-TRUTH (task 727cf0a4): the Find NI path configures camera assistance through the SAME helper
        // the DEBUG spike uses (`UWBSessionGate.cameraAssistanceEnabled`), and it logs the chosen value instead of
        // taking the platform default in silence. The spike sheet's meter is the distance truth, so the only
        // accuracy-affecting setting must not be able to differ invisibly.
        self.uwbCoordinator.onCameraAssistanceDecision = { [weak self] cameraAssistance in
            self?.eventLogger.logUWBConfig(cameraAssistance: cameraAssistance, path: "find")
        }
    }

    /// LOW-9: once onboarding is finished, BLE starts at launch without waiting for the UI, so a background
    /// relaunch by iOS (state restoration) recreates the CoreBluetooth managers right away. Before that, the
    /// first-run order (username → notifications → Bluetooth) still decides when Bluetooth is first asked.
    private func startTransportIfFirstRunDone() {
        guard autoStartsTransport, !started, firstRunStep == .done else { return }
        bleManager.setBackgroundScanMode(UIApplication.shared.applicationState == .background)
        start()
    }

    // MARK: - First run (P1 permission onboarding, task 11a6cd45)

    /// username → Bluetooth. Two steps; the only OS prompt the first run can produce is Bluetooth, and only
    /// from an explicit button on step 2 (audit be1b09e0 §5.1).
    var firstRunStep: FirstRunStep {
        #if DEBUG
        if radar6UITestFixture || locAssistUITestFixture { return .done }
        #endif
        return FirstRunSequencer.step(
            needsUsername: needsUsernameOnboarding,
            bluetoothStepAnswered: bluetoothStepAnswered
        )
    }

    var showsNotificationsOffBanner: Bool {
        MessageNotificationPolicy.showsOffBanner(
            systemDenied: FirstRunSequencer.showsNotificationsOffBanner(
                authStatus: notificationStatusKnown ? announcementNotificationStatus : nil
            ),
            muted: muteAlerts
        )
    }

    /// Whether the off banner must send the user to iOS Settings (system permission denied), as opposed to
    /// only unmuting LinkUp's own "Mute alerts".
    var notificationsDeniedBySystem: Bool {
        FirstRunSequencer.showsNotificationsOffBanner(
            authStatus: notificationStatusKnown ? announcementNotificationStatus : nil
        )
    }

    /// Answers step 2. "Enable Bluetooth" is the ONLY caller that starts the transport before the tab bar
    /// appears, so it is the only thing that can make iOS show the Bluetooth prompt. "Not now" persists a
    /// Limited Read-Only Mode and asks nothing.
    func completeBluetoothStep(enable: Bool) {
        answerBluetoothStep(enabled: enable)
        if enable {
            startBluetoothTransport()
        }
    }

    /// "Enable Bluetooth" from the radar banner (or Settings) once Limited Read-Only Mode is on. Same effect as
    /// answering the step with "Enable": the system prompt appears now, not earlier.
    func enableBluetoothFromLimitedMode() {
        guard !bluetoothUserEnabled else {
            refreshBluetoothState()
            return
        }
        answerBluetoothStep(enabled: true)
        startBluetoothTransport()
    }

    private func answerBluetoothStep(enabled: Bool) {
        bluetoothStepAnswered = true
        bluetoothUserEnabled = enabled
        userDefaults.set(true, forKey: DefaultsKey.bluetoothStepAnswered)
        userDefaults.set(enabled, forKey: DefaultsKey.bluetoothUserEnabled)
    }

    /// Starts the transport if the user has enabled it; the CoreBluetooth managers are created inside
    /// `LinkUpBLEManager.start()`, which is what makes iOS ask for Bluetooth.
    private func startBluetoothTransport() {
        guard autoStartsTransport else { return }
        bleManager.start()
        refreshBluetoothState()
    }

    /// Public outcome of the Bluetooth permission for the shared permission card.
    var bluetoothPermissionOutcome: PermissionOutcome {
        if bluetoothAvailability == .permissionDenied { return .denied }
        if bluetoothAvailability == .unsupported { return .restricted }
        if bluetoothAvailability == .available { return .granted }
        // Never started (Limited Mode) or still initializing: the OS has not answered yet.
        return .notDetermined
    }

    // MARK: - Message notifications (NOTIF-1 / LOW-9)

    func setAppActive(_ active: Bool) {
        appIsActive = active
        // iOS only delivers scan results for service-UUID scans in the background (LOW-9).
        bleManager.setBackgroundScanMode(!active)
        if active {
            refreshAnnouncementNotificationStatus()
            // P1 (audit be1b09e0 §5.4): returning from iOS Settings re-reads the Bluetooth answer, so a
            // permission granted there activates the feature immediately instead of on the next launch.
            refreshBluetoothState()
        }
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

    /// LOC-ASSIST: the automatic venue pick uses the assisted position while my own fix is not usable
    /// (e.g. no GPS inside Sala Halo); a manual pick still wins.
    private var venueSelectionFix: (lat: Double, lon: Double)? {
        if let a = assistedOwnPosition { return (lat: a.latitude, lon: a.longitude) }
        return lastVenueGPSFix
    }

    private func recomputeVenueSelection() {
        let updated = VenueSelector.selectVenue(
            venueCatalog,
            gpsFix: venueSelectionFix,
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
            text: PinLink.previewText(message.text) ?? MeetLink.previewText(message.text),
            isOutgoing: message.isOutgoing,
            isNewMessage: isNew,
            friendName: pairedFriends.first(where: { $0.id == message.senderId })?.displayName,
            openChatFriendId: openChatFriendId,
            appIsActive: isInForeground,
            authorized: true,
            hidePreviews: hideMessagePreviews,
            muted: muteAlerts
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
                current.muted = self.muteAlerts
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
        if locAssistUITestFixture {
            startLocAssistFixture()
            return
        }
        #endif
        forceQuitNotifications.enable()
        // P1 (11a6cd45): Limited Read-Only Mode never creates the CoreBluetooth managers, so the OS Bluetooth
        // prompt can only appear after the user answered step 2 with "Enable Bluetooth" (or the radar banner).
        if bluetoothUserEnabled {
            bleManager.start()
        }
        headingMonitor.start()
        refreshAnnouncementNotificationStatus()
        startCrowdRefresh()
        startRelayStats()
        startRadar3Timer()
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
        radar6StepContradictions(now: now)
        radar6CountTick(now: now)
    }

    /// RADAR-PRECISION F1: one hysteresis step per friend per radar tick (RAM only). The instantaneous rule runs on
    /// the same GPS distance the plot uses; `radar6Plot` then reads the held `active` state.
    private func radar6StepContradictions(now: Date) {
        let t = now.timeIntervalSince1970
        var next: [Data: Radar6.ContradictionState] = [:]
        for friend in pairedFriends where friend.x25519PublicKey != nil {
            let instant = radar6PlotCore(for: friend.id, now: now, rssiContradicted: nil)?.plot.rssiOverride ?? false
            next[friend.id] = (radar6Contradiction[friend.id] ?? Radar6.ContradictionState()).step(now: t, contradicted: instant)
        }
        radar6Contradiction = next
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
        // F6: Wi-Fi-grade own fixes for >= 20 s — no direction can be trusted here, whatever the friend sends.
        if ownPositionApproximate, friend.x25519PublicKey != nil { return .gpsImprecise }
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
            // RANGE-CARRIER-RX-PEER: this LOC opened with the paired friend's static key, so its src_id is
            // authenticated - the only evidence allowed to name the central that wrote it.
            if let centralId = currentRxWriterCentralId {
                bleManager.bindVerifiedWriter(centralId: centralId, userId: frame.srcId, hopCount: frame.hopCount)
            }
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
        refreshLocAssist(now: now)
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
        headingMonitor.onRawHeading = { [weak self] heading, isTrueNorth, accuracy, at, magnetic, trueHeading in
            Task { @MainActor in
                guard let self else { return }
                // FIND-DIRECTION-TELEMETRY: keep BOTH references so `find_bearing` can print the declination it is
                // actually flying on, instead of the tester deducing it from two different readings.
                self.lastMagneticHeadingDeg = magnetic
                self.lastTrueHeadingDeg = trueHeading
                self.ownVelocitySource.ingest(headingDeg: heading, isTrueNorth: isTrueNorth, accuracyDeg: accuracy, at: at)
                // UWB-GUIDED-TURN (defect 2): the SAME sample also drives the observed turn, so the guidance and the
                // estimator can never disagree about the rotation.
                self.noteFindTurnSample(headingDeg: heading,
                                        atMs: Int64((at.timeIntervalSince1970 * 1000).rounded()))
            }
        }
        ownVelocitySource.onEstimate = { [weak self] velocity in
            self?.applyOwnVelocity(velocity)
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
        // FIND-VELOCITY: the range-rate solver uses this phone's fused own velocity (GPS / PDR / stationary).
        uwbCoordinator.ownVelocityProvider = { [weak self] in
            guard let v = self?.ownVelocity else { return nil }
            return v.isStationary ? (east: 0, north: 0) : (east: v.eastMps, north: v.northMps)
        }
        // UWB-MEASURED-PITCH (31bc4253): the Find azimuth projects the NI direction with a MEASURED pitch when one
        // exists, instead of the 45° constant that cost 14.2° of bearing at 2 m and could flip the arrow below 1.5 m.
        // Same `OwnVelocitySource` samples that already drive step detection — no second motion manager, no extra
        // permission. nil (permission denied / no sample) degrades to the constant and says so in the Find path line.
        uwbCoordinator.deviceGravityProvider = { [weak self] in self?.ownVelocitySource.latestGravity }
        // And push it on its OWN cadence (0.5 s), because a compass heading only fires when the yaw changes: a user who
        // tilts the phone without turning it would otherwise keep a stale pitch, which is the bug this removes.
        ownVelocitySource.onGravity = { [weak self] gravity in
            self?.uwbCoordinator.updateAttitude(.fromGravity(x: gravity?.x, y: gravity?.y, z: gravity?.z))
        }
        // UWB-GUIDED-TURN: the latch's travel budget is measured on the same PDR total the guidance uses.
        uwbCoordinator.ownTravelProvider = { [weak self] in self?.ownVelocitySource.travelM ?? 0 }
        #if DEBUG
        uwbCoordinator.onArrowObtained = { [weak self] held in
            guard let self else { return }
            self.logFindArrow(obtained: held, invalidated: nil)
        }
        uwbCoordinator.onArrowInvalidated = { [weak self] reason in
            guard let self else { return }
            self.logFindArrow(obtained: nil, invalidated: reason)
        }
        // FIND-DIRECTION-TELEMETRY (task b38e79f6): ONE `find_bearing` record per OBTAINED arrow, completed here with
        // the facts only this class holds — both heading references and the declination between them, the guidance
        // turn, the travel since the prompt, and which Find session (walk) the arrow belongs to.
        uwbCoordinator.onArrowBearing = { [weak self] inputs in
            guard let self else { return }
            self.logFindBearingEvent(inputs)
        }
        #endif

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothState()
                // OWN-VELOCITY: motion sensors resume only if Find is still open.
                if self?.findFriendId != nil { self?.ownVelocitySource.start() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.uwbStartTask?.cancel()
                self?.uwbStartTask = nil
                self?.uwbCoordinator.handleAppBackground()
                // OWN-VELOCITY: no background motion use.
                self?.ownVelocitySource.stop()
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
                self?.notePairingAckDelivered(msgId: msgId, peerId: peerUserId)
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

        bleManager.onFrameReceived = { [weak self] rawFrame, centralId in
            Task { @MainActor in
                guard let self else { return }
                // RANGE-CARRIER-RX-PEER: remember which central wrote this frame while it is processed, so an
                // authenticated LOC can bind that central to the friend (never from the raw write itself).
                self.currentRxWriterCentralId = centralId
                defer { self.currentRxWriterCentralId = nil }
                self.handleIncomingRawFrame(rawFrame, fromPeerId: nil)
            }
        }

        #if DEBUG
        // UWB-FIND-TOKEN: a `RANGE` (0x08) carrier never enters `handleIncomingRawFrame` — it is not a LinkUpFrame
        // and must not touch the relay/dedup path. It goes straight to the token exchange, which owns every
        // refusal decision.
        bleManager.onDebugRangeCarrier = { [weak self] carrier, peerId in
            Task { @MainActor in
                guard let self, let exchange = self.uwbRangeExchange else { return }
                self.noteUWBRangeCarrier(exchange.accept(carrier, from: peerId))
            }
        }
        #endif
    }

    /// PAIR-ACK: the transport wrote the `FRIEND_ACK` to the initiator (`SPEC.md §6.2` `sent_to` arrived), so the
    /// path is now known — log `pairing_ack_tx_path` with it and how long the ACK took to leave after the REQ.
    private func notePairingAckDelivered(msgId: Data, peerId: Data) {
        guard let pending = pendingPairingAckByPeer[peerId], pending.msgId == msgId else { return }
        pendingPairingAckByPeer.removeValue(forKey: peerId)
        eventLogger.logPairingAckTxPath(
            msgId: msgId,
            peerId: peerId,
            path: PairingAckPath.identityConnect.rawValue,
            hadIdentifiedLink: pending.hadIdentifiedLink,
            msSinceReq: Int(Date().timeIntervalSince(pending.queuedAt) * 1000)
        )
    }

    private func handlePeerDiscovered(
        userId: Data,
        name: String,
        rssi: Int,
        peripheralId: UUID,
        now: Date = Date()
    ) {
        guard userId != ownUserId else { return }
        if !name.isEmpty {
            if seenNamesByUserId[userId] == nil, seenNamesByUserId.count >= Self.maxRememberedPeerNames {
                seenNamesByUserId.removeAll(keepingCapacity: true)
            }
            seenNamesByUserId[userId] = name
        }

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

        // RADAR-CAL-1 (91bddc30 Part A): resolve TX power via `txPowerForPlatform(peerPlatform)` so iOS and Android
        // share the same core default when the peer platform is unknown (nil until carried on the wire).
        var tracker = rssiTrackersByPeer[userId] ?? Cal2RssiTracker(peerPlatform: nil)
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
                radar6StepFindWarmth(now: now, kalmanRssi: reading.filteredRssiDbm)
            }
            // LOC-RSSI-EST (method C): the walk aperture pairs the finder's RSSI series with the finder's own
            // GPS track, and a body-turn capture needs (heading, RSSI) while the finder rotates. RAM only.
            // RADAR-PRECISION F4: the body turn gets the RAW advert RSSI (CAL-2's lag biased the bearing ~60°).
            radarRecordRssiSample(friendId: userId, t: now.timeIntervalSince1970, rssi: reading.filteredRssiDbm,
                                  rawRssi: Double(rssi))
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

    /// BUGHUNT-1 F1: drops peers whose last advert is older than `peerStaleAfterSec`, together with their CAL-2
    /// filter state, so the radar list, `radar3SeenAgo` and the "Friends nearby" count all describe *now*.
    ///
    /// Called from the 2 s crowd tick (`refreshCrowdDisplay`), which is also the first thing that runs when the
    /// app comes back to the foreground — exactly where the list used to stay frozen at the last background
    /// advert. Peer-keyed state belonging to friends survives (a friend's history is managed by
    /// `radar6PeerHistory` / `locationSharing`, not here).
    private func pruneStalePeers(now: Date) {
        guard !discoveredPeers.isEmpty else { return }
        let before = discoveredPeers.count
        discoveredPeers.removeAll { now.timeIntervalSince($0.lastSeen) > Self.peerStaleAfterSec }
        let removed = before - discoveredPeers.count
        guard removed > 0 else { return }
        let live = Set(discoveredPeers.map(\.userId))
        rssiTrackersByPeer = rssiTrackersByPeer.filter { live.contains($0.key) }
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
                // ANNOUNCE-IOS: the desk's signed announcements, on the same tick (§5.3, 60 s cadence inside).
                self?.refreshAnnouncements()
            }
        }
    }

    /// Foreground accounting: only active, unfiltered scanning counts (iOS background scans are filtered).
    private var isScanningInForeground: Bool {
        bleManager.isScanning && UIApplication.shared.applicationState == .active
    }

    func refreshCrowdDisplay(now: Date = Date()) {
        let t = now.timeIntervalSince1970
        pruneStalePeers(now: now)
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

    // MARK: - BUGHUNT-1 test seams

    /// Drives one peer discovery at an explicit `now`. CoreBluetooth cannot report a real advert in a unit test,
    /// and the staleness rules below are about the clock, so `now` has to be injectable.
    internal func registerPeerForTesting(userId: Data, name: String, rssi: Int, peripheralId: UUID, now: Date) {
        handlePeerDiscovered(userId: userId, name: name, rssi: rssi, peripheralId: peripheralId, now: now)
    }

    /// Live entry counts of the peer-keyed caches (`discoveredPeers`, CAL-2 trackers, remembered names).
    internal var peerCacheCountsForTesting: (peers: Int, trackers: Int, names: Int) {
        (discoveredPeers.count, rssiTrackersByPeer.count, seenNamesByUserId.count)
    }

    #if DEBUG
    // MARK: - Debug Diagnostic Seams (42c15e2f, DEBUG only)

    /// Mirrors Android `setDemoBlockedPeer`: drops direct RX from `id` (logged as LOG-v1 `demo_obstacle`)
    /// and skips outbound transfers to `id` so 1–2 hop relay paths can be exercised on a 3-phone table.
    func setDemoBlockedPeer(_ id: Data, _ blocked: Bool) {
        bleManager.setDemoBlockedPeer(id, blocked)
        demoBlockedPeers = bleManager.demoBlockedPeers
    }

    /// Mirrors Android `resetPassiveCrowdCounter`: resets the windowed passive HLL sketches, close-ring
    /// estimator, hysteresis, pending advert batcher, published crowd count/display, and shared widget store.
    func resetPassiveCrowdCounter() {
        windowedCrowd = WindowedCrowdEstimator()
        closeRingCrowd = WindowedCrowdEstimator()
        crowdLevelHysteresis = CrowdLevelHysteresis()
        _ = advertBatcher.drain()
        hllCrowdCount = 0
        crowdDisplay = .insufficient(devices: 0)
        localCrowdLevel = nil
        storedPeopleRange = nil
        storedCrowdStage = nil
        stages = stageStore.setLocalCrowd(0, peopleRange: nil, forStage: nil)
        WidgetCenter.shared.reloadAllTimelines()
        eventLogger.logHLLEstimate(stage: crowdStageName ?? "Near you", estimate: 0)
    }
    #endif

    // MARK: - Frame Handling

    /// ANNOUNCE-PEER-RELAY: signed organizer frames this phone cannot judge yet because it has not fetched the
    /// matching organizer key. Held, never displayed; re-verified through `handleIncomingRawFrame` the moment the
    /// key arrives (`confirmPendingOrganizerKeyImport`). Reference behaviour: `core/announce/ingest.mjs` (`pending`).
    let organizerKeyWaitlist = OrganizerFrameKeyWaitlist()

    @discardableResult
    /// INVARIANT (RANGE-CARRIER-RX-PEER, review r2): this function must stay fully synchronous - no `await`, no
    /// `Task {}`, no queue hop. `currentRxWriterCentralId` is ambient state set around this call by the BLE write
    /// path; a suspension point here would let a LOC from central B bind central A.
    func handleIncomingRawFrame(
        _ rawFrame: Data,
        fromPeerId: Data? = nil,
        now: UInt32? = nil
    ) -> ReceiveOutcome {
        let resolvedNow = now ?? UInt32(Date().timeIntervalSince1970)
        #if DEBUG
        let decodedForObstacle = try? LinkUpFrame.decode(rawFrame)
        let directSenderId: Data? = fromPeerId ?? decodedForObstacle.flatMap { frame in
            frame.hopCount == 0 ? frame.srcId : frame.hopTrace.last
        }
        if let directSenderId, bleManager.isDemoBlockedPeer(directSenderId) {
            eventLogger.logDrop(
                reason: DropReason.demoObstacle.rawValue,
                frame: decodedForObstacle,
                peerId: directSenderId
            )
            return .drop(.demoObstacle)
        }
        #endif
        let outcome = relayEngine.receive(rawFrame: rawFrame, now: resolvedNow, peerId: fromPeerId)

        // ANNOUNCE-PEER-RELAY: "this phone does not have that organizer key yet" is a WAIT, not a verdict. The
        // frame is held (invisible: no alert, no notification, nothing counted as delivered) and re-verified when
        // the key arrives. Every other drop — bad signature, wrong src_id, expired, bad destination — is final and
        // is never held, so no peer can park a frame here hoping it is shown later.
        if OrganizerFrameKeyWaitlist.shouldHold(outcome: outcome) {
            organizerKeyWaitlist.hold(rawFrame)
            return outcome
        }

        if let delivered = outcome.deliveredFrame {
            processDeliveredFrame(delivered, now: UInt64(resolvedNow))
        } else if outcome == .drop(.duplicate) {
            rehydrateIssueReportIfNeeded(rawFrame, now: resolvedNow)
        }

        if outcome.relayed || outcome.receiptToSend != nil {
            bleManager.notifyNewEligibleFrame()
        }
        return outcome
    }

    /// ANNOUNCE-PEER-RELAY: re-runs every held frame through `handleIncomingRawFrame` once an organizer key has
    /// been added. Deliberately NOT a second verifier: the bytes go back to the one receive path, so the codec, the
    /// key table and the dedup set are the same ones a radio copy meets.
    ///
    /// - Returns: how many frames left the waitlist (delivered, or finally refused).
    @discardableResult
    func reverifyHeldOrganizerFrames() -> Int {
        organizerKeyWaitlist.drain { [weak self] rawFrame in
            guard let self else { return true }
            let outcome = self.handleIncomingRawFrame(rawFrame)
            return !OrganizerFrameKeyWaitlist.shouldHold(outcome: outcome)
        }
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
                // future_timestamp / expired / newer-than-latest rules. Payload version 2 is a HEAT-GRID cell grid.
                guard let raw = try? frame.encode() else { return }
                let t = now ?? UInt64(Date().timeIntervalSince1970)
                if HeatGridCodec.isGridPayload(frame.payload) {
                    applyHeatGridFrame(raw, nowSec: t)
                } else {
                    applyHeatmapFrame(raw, nowSec: t)
                }
            }

        case .loc:
            handleIncomingLoc(frame, now: now)

        case .friendReq:
            let existingKeys: (ik: Data?, xpk: Data?)? = pairedFriends
                .first(where: { $0.id == frame.srcId })
                .map { (ik: $0.ed25519PublicKey, xpk: $0.x25519PublicKey) }
            let ts = now.map(UInt32.init) ?? UInt32(Date().timeIntervalSince1970)
            let outboundBeforeReq = pairingEngine.outboundSession
            switch pairingEngine.handleIncomingFriendReq(frame, existingFriendKeys: existingKeys, now: ts) {
            case let .promptAndSendAck(prompt, ackFrame):
                // FASTPAIR-ACK trace: stage 1 (built) and 2 (queued) on the responder.
                ackStageLog(
                    "ack_built msg=\(ackFrame.msgId.hexString) dst=\(ackFrame.dstId.hexString) " +
                    "req=\(prompt.reqMsgId.hexString) maxHops=\(ackFrame.maxHops) ttl=\(ackFrame.ttlSec)",
                    frame: ackFrame
                )
                // QR-PAIR-FIX crossed scans: the engine answered the peer's request and retired ours, so our
                // own FRIEND_REQ must not leave later and open a second prompt on the peer.
                if let retired = outboundBeforeReq,
                   retired.peerUserId == frame.srcId,
                   pairingEngine.outboundSession == nil {
                    relayEngine.removeQueuedFrame(msgId: retired.reqMsgId)
                    activeInitiatorPairing = nil
                }
                relayEngine.originate(ackFrame, now: UInt64(ackFrame.createdAt))
                // PAIR-ACK (field bug fe31fd99 / 362c3875): at this instant the responder usually has never
                // scanned the initiator, so `notifyNewEligibleFrame` had nothing to connect to and the ACK sat
                // in the outbox until its 30 s TTL expired. Ask the transport for an urgent discovery +
                // IDENTITY connect for this peer and record whether it already had a link, so the next field
                // log names the cause.
                let ackWindow = TimeInterval(PairingEngine.friendAckTTLSec)
                let delivery = bleManager.requestUrgentDelivery(
                    for: frame.srcId,
                    windowSeconds: ackWindow
                )
                pendingPairingAckByPeer[frame.srcId] = PendingPairingAck(
                    msgId: ackFrame.msgId,
                    hadIdentifiedLink: delivery.hasIdentifiedLink,
                    queuedAt: Date()
                )
                eventLogger.logPairingAckQueued(
                    msgId: ackFrame.msgId,
                    peerId: frame.srcId,
                    context: delivery,
                    windowSec: Int(ackWindow)
                )
                ackStageLog(
                    "ack_queued msg=\(ackFrame.msgId.hexString) peer=\(frame.srcId.hexString) " +
                    "identifiedLink=\(delivery.hasIdentifiedLink) transport=\(delivery.isTransportRunning) " +
                    "background=\(delivery.isBackgroundScanMode) freeSlots=\(delivery.freeSlots)",
                    frame: ackFrame
                )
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
            // FASTPAIR-ACK trace: stage 4 (received on the initiator), with the session state that decides it.
            let pendingSession = pairingEngine.outboundSession
            ackStageLog(
                "ack_received msg=\(frame.msgId.hexString) src=\(frame.srcId.hexString) " +
                "req=\(frame.friendAckPayload?.reqMsgId.hexString ?? "none") " +
                "session=\(pendingSession == nil ? "none" : pendingSession!.reqMsgId.hexString) " +
                "sessionPeer=\(pendingSession?.peerUserId.hexString ?? "none")",
                frame: frame
            )
            switch pairingEngine.handleIncomingFriendAck(frame, now: ts) {
            case .showSAS(let session):
                ackStageLog("ack_matched msg=\(frame.msgId.hexString) sas_shown=true", frame: frame)
                activeInitiatorPairing = session
                updatePairingTimerState()
            case .drop(let reason):
                // Stage 5: the reason this ACK did not become six digits.
                ackStageLog("ack_dropped reason=\(reason.rawValue) msg=\(frame.msgId.hexString)", frame: frame)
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
                // PAIR-ACK: the RECEIPT is the same one-shot situation as the ACK — `SPEC.md §7.4` says A keeps
                // the friend only once this RECEIPT arrives, so it gets the same urgent delivery window.
                bleManager.requestUrgentDelivery(
                    for: frame.srcId,
                    windowSeconds: TimeInterval(PairingEngine.friendAckTTLSec)
                )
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

    /// HEAT-GRID v2: applies a BLE or `GET /grid` frame (same verify path) and refreshes the map snapshot.
    @discardableResult
    func applyHeatGridFrame(_ raw: Data, nowSec: UInt64) -> HeatGridClientStore.ApplyResult {
        let result = heatGridStore.apply(rawFrame: raw, keyStore: keyStore, nowSec: nowSec)
        updateHeatGridLayer(nowSec: nowSec)
        return result
    }

    /// The phone's own fix as `HeatmapUplinkRules.Fix` (shared by the v1 and v2 uplink plans).
    private var crowdUplinkFix: HeatmapUplinkRules.Fix? {
        lastLocation.map {
            HeatmapUplinkRules.Fix(
                lat: $0.coordinate.latitude,
                lon: $0.coordinate.longitude,
                accuracyM: $0.horizontalAccuracy,
                timestampSec: $0.timestamp.timeIntervalSince1970
            )
        }
    }

    /// HEAT-GRID v2: whether this phone may send a `POST /grid` now — the `/crowd` gates with its own cell instead
    /// of a Nibiru zone, and its own 60 s floor (the server keeps a separate v2 rate table).
    func gridUplinkPlan(now: Date) -> Result<HeatGridUplinkRules.Plan, HeatGridUplinkRules.Blocked> {
        HeatGridUplinkRules.plan(
            sharingEnabled: shareCrowdData,
            crowd: crowdDisplay,
            crowdLevel: localCrowdLevel,
            fix: crowdUplinkFix,
            lastUploadAt: lastGridUplinkAt,
            nowSec: UInt64(now.timeIntervalSince1970)
        )
    }

    /// PRIV-KEYLINK: `POST /grid` is signed with the crowd key, never with the anonymous report key.
    func signGridUplink(_ plan: HeatGridUplinkRules.Plan) throws -> GridUplink {
        try GridUplink.signed(plan, key: crowdSigningKey)
    }

    /// Whether this phone may send a crowd report now (HEAT.md §2 rules 1–4 + the 60 s throttle).
    func crowdUplinkPlan(now: Date) -> Result<HeatmapUplinkRules.Plan, HeatmapUplinkRules.Blocked> {
        HeatmapUplinkRules.plan(
            sharingEnabled: shareCrowdData,
            crowd: crowdDisplay,
            crowdLevel: localCrowdLevel,
            fix: crowdUplinkFix,
            zones: heatZones?.zones ?? [],
            lastUploadAt: lastCrowdUplinkAt,
            nowSec: UInt64(now.timeIntervalSince1970)
        )
    }

    /// PRIV-KEYLINK: every crowd uplink is signed with the crowd key, never with the anonymous report key.
    func signCrowdUplink(_ plan: HeatmapUplinkRules.Plan) throws -> CrowdUplink {
        try CrowdUplink.signed(plan, key: crowdSigningKey)
    }

    /// One sync round: POST /crowd when the plan allows, GET /heatmap every re-emit period (90 s). A newer
    /// verified GET frame is also queued for BLE unchanged (hop 0, same signature), HEAT.md §6.
    /// Then the HEAT-GRID v2 round (`runHeatGridSync`). All requests sit behind the opt-in gate: opted out (the
    /// default) → no network call at all.
    func runHeatmapSync(now: Date) async {
        guard let heatmapSync, heatmapSyncAllowed else { return }
        let t = UInt64(now.timeIntervalSince1970)
        if case let .success(plan) = crowdUplinkPlan(now: now),
           let uplink = try? signCrowdUplink(plan) {
            // Counted as an attempt either way, so a failing server is not hit every tick.
            lastCrowdUplinkAt = t
            _ = try? await heatmapSync.postCrowd(uplink)
        }
        // Symmetric window: a clock set back by more than the re-emit period must not block GET until it catches up.
        if Self.reemitDue(last: lastHeatmapFetchAt, now: t) {
            lastHeatmapFetchAt = t
            if let response = try? await heatmapSync.fetchHeatmap(), let raw = response.frameData,
               case .applied = applyHeatmapFrame(raw, nowSec: t), let frame = try? LinkUpFrame.decode(raw) {
                relayEngine.originate(frame, now: t)
                bleManager.notifyNewEligibleFrame(for: nil)
            }
        }
        await runHeatGridSync(heatmapSync, now: now)
    }

    /// HEAT-GRID v2 round (Android `runGrid` + `runGridUplink`, same order): `GET /grid?cell=<own cell>` once per
    /// re-emit period (90 s), then `POST /grid` when the plan allows (60 s floor). Runs only inside
    /// `runHeatmapSync`, i.e. behind the same opt-in and foreground gates as `/crowd`. A verified, newer region
    /// frame is also queued for BLE unchanged (hop 0, same signature), HEAT §6.
    private func runHeatGridSync(_ heatmapSync: HeatmapSyncService, now: Date) async {
        let t = UInt64(now.timeIntervalSince1970)
        // Own cell from any last fix (no accuracy gate for a read, as on Android); no fix → no request.
        if let location = lastLocation,
           let ownCell = HeatGrid.cellIdOf(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude),
           Self.reemitDue(last: lastGridFetchAt, now: t) {
            lastGridFetchAt = t
            if let response = try? await heatmapSync.fetchGrid(cellId: ownCell),
               response.verifiedSnapshot(keyStore: keyStore, nowSec: t) != nil,
               let raw = response.frameData,
               case .applied = applyHeatGridFrame(raw, nowSec: t), let frame = try? LinkUpFrame.decode(raw) {
                relayEngine.originate(frame, now: t)
                bleManager.notifyNewEligibleFrame(for: nil)
            }
        }
        if case let .success(plan) = gridUplinkPlan(now: now), let uplink = try? signGridUplink(plan) {
            // Counted as an attempt either way, like /crowd.
            lastGridUplinkAt = t
            _ = try? await heatmapSync.postGrid(uplink)
        }
    }

    // MARK: - ANNOUNCE-IOS: device announcement fetch (ORGANIZER-PLATFORM §5.3)

    /// Consent gate for `GET /device/v1/announcements`: the user's "Organizer announcements online" switch and a
    /// build with an organizer host. Either missing → no request at all.
    private var announcementsSyncAllowed: Bool {
        AnnouncementsSyncSettings.isEnabled(fetchOnline: fetchAnnouncementsOnline, isConfigured: announcementsSync != nil)
    }

    /// The app's existing 2 s tick asks for a fetch; the 60 s cadence and the consent gate decide below. Like the
    /// crowd transport, no announcement traffic while the app is in the background.
    func refreshAnnouncements(now: Date = Date()) {
        guard announcementsSyncAllowed, appIsActive, !announcementsSyncInFlight else { return }
        let t = UInt64(now.timeIntervalSince1970)
        guard AnnouncementsCursor.isDue(last: lastAnnouncementFetchAt, now: t) else { return }
        announcementsSyncInFlight = true
        Task { @MainActor [weak self] in
            await self?.runAnnouncementsSync(now: now)
            self?.announcementsSyncInFlight = false
        }
    }

    /// One fetch round: enroll if this install has never enrolled here, then
    /// `GET /device/v1/announcements?since=<server clock>&zone=<my zone>`, then verify every row and feed the
    /// survivors to the BLE receive path. Any failure (offline, a refused enrollment, 5xx, an unusable body) is a
    /// skipped minute — no retry storm, nothing displayed.
    func runAnnouncementsSync(now: Date) async {
        guard announcementsSyncAllowed, let service = announcementsSync else { return }
        let t = UInt64(now.timeIntervalSince1970)
        lastAnnouncementFetchAt = t
        // DEVICE-ENROLL-IOS (§5.0): a fresh install has no `devices` row on the desk, so the feed would answer
        // `401 unauthorized` and the announcement would never arrive. Enroll FIRST, and only once per install key:
        // a stored fact for this key means no request at all, which is what makes this idempotent across launches.
        if deviceEnrollAllowed {
            await deviceEnroller?.ensureEnrolled()
        }
        // ANNOUNCE-TRUST-FETCH: the desk's key has to be in the store *before* the rows are verified, or every row
        // is `unknown_key` (which is exactly what happened before this task). Same tick, same consent gate; at most
        // one key round per TTL (R1). A failure here is not fatal: the round continues and the frames that the keys
        // **already** in the store can verify are still verified (R2/R4).
        await refreshOrganizerKeysIfDue(nowSec: t)
        let zones = AnnouncementsQuery.zoneIds(
            lat: lastLocation?.coordinate.latitude,
            lon: lastLocation?.coordinate.longitude,
            zones: heatZones?.zones ?? []
        )
        let response: AnnouncementsResponse?
        do {
            response = try await fetchAnnouncements(service: service, zones: zones)
        } catch {
            // 401 is the enrolled-elsewhere / row-went-away case, already retried once inside
            // `fetchAnnouncements`. Everything else is a skipped minute, exactly as before this task.
            return
        }
        guard let response else { return }
        // §5.3: the cursor is the server's clock, and it only moves forward.
        announcementsSince = AnnouncementsCursor.next(current: announcementsSince, serverTime: response.serverTime)
        applyAnnouncementRows(response.announcements, nowSec: t)
    }

    /// One authorized `GET /device/v1/announcements`, with the §5.0 401 contract when enrollment is part of this
    /// build: a 401 means "this install is not enrolled here", so enroll once and retry the same request once
    /// (`DeviceEnroller.withSingleReenroll`). Without an enroller the request is simply attempted, and the 401 is
    /// the skipped minute `AnnouncementsSyncClient` already answers.
    private func fetchAnnouncements(
        service: AnnouncementsSyncService,
        zones: [Int]
    ) async throws -> AnnouncementsResponse? {
        let attempt: () async throws -> AnnouncementsResponse? = { [weak self] in
            guard let self else { throw AnnouncementsSyncError.offline }
            return try await service.fetchAnnouncements(since: self.announcementsSince, zones: zones)
        }
        guard deviceEnrollAllowed, let deviceEnroller else { return try await attempt() }
        return try await deviceEnroller.withSingleReenroll(
            isUnauthorized: { ($0 as? AnnouncementsSyncError) == .unauthorized },
            attempt
        )
    }

    /// DEVICE-ENROLL-IOS consent gate: the "Register this phone with organizers" switch **and** a build with an
    /// organizer host. Either missing → no enrollment request at all.
    private var deviceEnrollAllowed: Bool {
        DeviceEnrollSettings.isEnabled(
            registerWithOrganizers: registerAnnouncementsDevice,
            isConfigured: deviceEnroller != nil
        )
    }

    /// DEVICE-ENROLL-IOS test seam: the bearer this install presents to `/device/v1` once enrolled (nil before).
    var deviceEnrollBearerForTesting: String? { deviceEnroller?.bearerHex }

    /// Verifies every fetched row with the same codec + organizer key table as BLE (§5.3) and then hands it to the
    /// ONE receive path, so an unsigned, mis-signed, mislabelled or expired frame can never reach
    /// `organizerAlerts`. A verified frame also enters the relay queue exactly as if it had arrived over BLE
    /// (`RelayEngine.receive` relays a hop-0 BCAST), which is how offline phones around this one get it (§7).
    /// - Returns: how many rows ended up delivered to this phone.
    @discardableResult
    func applyAnnouncementRows(_ rows: [AnnouncementDTO], nowSec: UInt64) -> Int {
        var delivered = 0
        for row in rows {
            switch row.announcementGate(keyStore: keyStore, nowSec: nowSec) {
            case let .verified(verified):
                let outcome = handleIncomingRawFrame(verified.rawFrame, now: UInt32(clamping: nowSec))
                if outcome.deliveredFrame != nil { delivered += 1 }
            case let .awaitingKey(rawFrame, _):
                // ANNOUNCE-PEER-RELAY: the desk's row is fine, this phone just lacks the key. Hold the frame; it is
                // NOT delivered, NOT counted, NOT shown. `confirmPendingOrganizerKeyImport` re-verifies it.
                organizerKeyWaitlist.hold(rawFrame)
            case .refused:
                continue
            }
        }
        return delivered
    }

    /// ANNOUNCE-IOS test seam: the current `?since=` cursor (nil until the first usable answer).
    var announcementsSinceForTesting: UInt64? { announcementsSince }

    // MARK: - ANNOUNCE-TRUST-FETCH: `GET /org/v1/keys` (trust rules R1–R7)

    /// One public-keys round, on the announcement cadence, when the cached set is stale or absent (R1).
    ///
    /// Everything that can go wrong collapses into "no change": offline, a 500, an HTML captive portal, a body
    /// that is not the announced shape, an empty `keys` array. None of it widens trust (R4) and none of it removes
    /// a key (R2/R6) — the store simply keeps what it had. There is deliberately no fallback that accepts
    /// unverified frames: `AnnouncementDTO.verifiedAnnouncement` still returns nil for a `key_id` the store does not
    /// hold, so an unverifiable announcement is never displayed.
    ///
    /// The keys land in the same `keyStore` the BLE receive path, the relay engine and the heatmap codec already
    /// consult, so there is exactly one trust table and no second display path.
    /// - Returns: how many key_id slots were admitted (0 when the round was skipped, refused or empty).
    @discardableResult
    func refreshOrganizerKeysIfDue(nowSec: UInt64) async -> Int {
        guard let service = organizerKeysSync, organizerKeyTrust.isRefreshDue(now: nowSec) else { return 0 }
        guard let response = try? await service.fetchKeys() else { return 0 }
        let admitted = organizerKeyTrust.admit(response, now: nowSec, into: keyStore)
        // ANNOUNCE-TRUST-FETCH × ANNOUNCE-PEER-RELAY: a key entering the table ends the `.awaitingKey` wait for the
        // frames that were held, which is the same event `confirmPendingOrganizerKeyImport` reacts to for a pasted
        // key. Without this the very first announcement a fresh install sees would be fetched as `.awaitingKey`
        // (no key yet), held, and then stay held for ever, because nothing else ever adds a key to this phone.
        // A wait still only ever ends in verification: `reverifyHeldOrganizerFrames` re-runs the ordinary receive
        // path (`handleIncomingRawFrame`), never a display of unverified bytes.
        if admitted > 0 {
            reverifyHeldOrganizerFrames()
        }
        return admitted
    }

    /// ANNOUNCE-TRUST-FETCH test seam: `true` while the cached snapshot is inside its TTL (R1).
    func organizerKeyCacheIsFreshForTesting(nowSec: UInt64) -> Bool {
        !organizerKeyTrust.isRefreshDue(now: nowSec)
    }

    /// GET cadence shared by `/heatmap` and `/grid`: once per re-emit period, symmetric so a clock set back does
    /// not block fetching until it catches up.
    private static func reemitDue(last: UInt64?, now t: UInt64) -> Bool {
        guard let last else { return true }
        return (t > last ? t - last : last - t) >= UInt64(HeatConstants.reemitSec)
    }

    /// HEAT-GRID v2: publishes the unexpired grid snapshot (nil once it expired, so nothing stale is drawn).
    private func updateHeatGridLayer(nowSec: UInt64) {
        let current = heatGridStore.current(nowSec: nowSec)
        if current != heatGridSnapshot { heatGridSnapshot = current }
    }

    /// Fresh organizer STAGE_UPDATE crowd levels win on stage zones (HEAT.md §5.5); then one row per zone.
    private func updateHeatmapLayer(nowSec: UInt64) {
        updateHeatGridLayer(nowSec: nowSec)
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
        if findFriendId != nil { ownVelocitySource.ingest(location: location) }
        indoorFixState = IndoorFix.step(indoorFixState, IndoorFix.Sample(
            at: location.timestamp.timeIntervalSince1970,
            accuracyM: location.horizontalAccuracy,
            speedAccuracy: location.speedAccuracy,
            courseAccuracy: location.courseAccuracy
        ))
        if ownPositionApproximate != indoorFixState.approximate {
            ownPositionApproximate = indoorFixState.approximate
        }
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
                  let category = IssueReportCategory.category(code: report.category) else { return nil }
            return IssueReportPin(
                id: report.id, category: category, latitude: report.latitude, longitude: report.longitude,
                createdAt: report.createdAt, expiresAt: report.expiresAt, yes: state.yes, no: state.no,
                status: state.status, isOwn: report.reporter == anonymousReportSourceId,
                hasVoted: votedIssueReportIds[report.id] != nil || report.votes[anonymousReportSourceId] != nil,
                countsAreApproximate: true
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
        if case let .success(event) = IssueReportCodec.decode(frame: frame, keyStore: keyStore) {
            applyIssueReportEvent(event, frame: frame)
        }
        bleManager.notifyNewEligibleFrame(for: nil)
        refreshIssueReports(now: now)
    }

    /// Applies a verified event. RAM only (PRIV-IOS-REPORTSTORE): nothing about the frame is persisted.
    private func applyIssueReportEvent(_ event: IssueReportEvent, frame: LinkUpFrame) {
        issueReportStore.apply(event)
        if appliedIssueReportMsgIds.count >= Self.appliedIssueReportPruneThreshold {
            let t = UInt64(Date().timeIntervalSince1970)
            appliedIssueReportMsgIds = appliedIssueReportMsgIds.filter { $0.value + BLEConstants.clockSkewSec >= t }
        }
        appliedIssueReportMsgIds[event.msgId] = frame.expiresAt
    }

    private static let appliedIssueReportPruneThreshold = 1_024

    /// LOW-6 §6 after a relaunch: a peer (BLE) or the server (`GET /v1/reports/active` frames, fed through
    /// `handleIncomingRawFrame` exactly like BLE) re-delivers a REPORT/VOTE/RESOLVE whose msg_id is still in the
    /// persisted §6.1 dedup set. The relay layer drops it as a duplicate (no second relay, same dedup by msg_id);
    /// if this process has not applied it yet, it is verified and applied to the in-memory store here.
    /// The relay engine already checked validity and expiry before its dedup step.
    private func rehydrateIssueReportIfNeeded(_ rawFrame: Data, now: UInt32) {
        guard let frame = try? LinkUpFrame.decode(rawFrame), frame.type == .bcast,
              let kind = frame.broadcastPayload?.kind, kind.isIssueReportKind,
              appliedIssueReportMsgIds[frame.msgId] == nil,
              UInt64(now) <= frame.expiresAt,
              case let .success(event) = IssueReportCodec.decode(frame: frame, keyStore: keyStore) else { return }
        applyIssueReportEvent(event, frame: frame)
        refreshIssueReports(now: Date(timeIntervalSince1970: TimeInterval(now)))
    }

    private func restoreIssueReports(now: UInt32) {
        // PRIV-IOS-REPORTSTORE: one-time cleanup of the frame trail older builds wrote (exact lat/lon at 1e-6,
        // up to 1024 own + received frames). Reports are RAM-only now; this runs on every launch and is a no-op
        // once the key is gone.
        userDefaults.removeObject(forKey: DefaultsKey.legacyIssueReportFrames)
        ownIssueReportTimes = (userDefaults.array(forKey: DefaultsKey.ownIssueReportTimes) as? [Int] ?? [])
            .compactMap { UInt32(exactly: $0) }
        votedIssueReportIds = loadIssueReportIdMap(key: DefaultsKey.votedIssueReportIds, now: now)
        promptedIssueReportIds = loadIssueReportIdMap(key: DefaultsKey.promptedIssueReportIds, now: now)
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

    /// STUCK-UNKNOWN-SENDER (b7636b55): dismiss the conversation of a sender who is not a paired friend (an
    /// F-02 inbound row). Deletes that sender's stored messages from this phone and persists immediately, so the
    /// row is still gone after a relaunch. Same primitive as `deleteConversation(with:)`, which was never
    /// friend-only — what was missing was any affordance that reached it for an unpaired id.
    ///
    /// POLICY: deletion, never a silent block. A plain MSG carries no verified signature (`RelayEngine` verifies
    /// BCAST / FRIEND_REQ / ACK / CONFIRM only), so `src_id` is an unauthenticated claim; remembering the id as
    /// blocked would let anyone nearby censor a third party's later messages with one junk frame. A later
    /// message from the same id therefore re-appears as an unknown-sender row, dismissible again, and each
    /// re-appearance needs a fresh `msg_id` (§6.1 dedup refuses replays) plus radio presence — no amplification.
    /// Friendships, the relay queue and the persisted dedup seen set are untouched.
    @discardableResult
    func dismissUnknownSender(_ senderId: Data) -> Int {
        deleteConversation(with: senderId)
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
        bleManager.forgetWriterBinding(userId: friendId)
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
        // PAIR-ONCE-BROKEN (7a355ed6): the pairing engine kept the QR token this friend consumed and any
        // in-flight SAS prompt, so a second attempt was refused `used_token` / `promptBusy` and the UI
        // said nothing. Release exactly this peer's pairing state (other peers' tokens stay spent).
        pairingEngine.onFriendUnpaired(friendId)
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
        // QR-PAIR-FIX: same one-shot situation as the responder's FRIEND_ACK/RECEIPT (PAIR-ACK): the 60 s SAS
        // window is all A has, so the first FRIEND_CONFIRM gets the urgent IDENTITY-connect window too.
        bleManager.requestUrgentDelivery(
            for: confirmFrame.dstId,
            windowSeconds: TimeInterval(PairingEngine.friendConfirmTTLSec)
        )
        activeInitiatorPairing = pairingEngine.outboundSession
        updatePairingTimerState()
    }

    func cancelInitiatorPairing() {
        // QR-PAIR-FIX: a cancelled request must not still reach the peer later and open a prompt there
        // that nobody on this phone will answer.
        if let session = pairingEngine.outboundSession {
            relayEngine.removeQueuedFrame(msgId: session.reqMsgId)
        }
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
            // PAIR-ACK: same one-shot RECEIPT situation as above (§7.4) — urgent, not just cooldown-bypassed.
            bleManager.requestUrgentDelivery(
                for: peer.userId,
                windowSeconds: TimeInterval(PairingEngine.friendAckTTLSec)
            )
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

    /// FASTPAIR-ACK (632ae482): ONE additive DEBUG line per FRIEND_ACK stage, so a single field run names the
    /// stage that eats the ACK instead of guessing. Release builds compile it away; no wire change.
    /// Grep the device log for:  LINKUP-ACK
    ///   ack_built     responder: the engine produced a signed ACK (and the 6-digit SAS)
    ///   ack_queued    responder: it is in the outbox; identifiedLink=false means no route existed yet
    ///   ack_written   responder: the transport actually put it on the link to that peer
    ///   ack_received  initiator: an ACK reached the app, with our own session id for comparison
    ///   ack_matched   initiator: it matched and the six digits were shown
    ///   ack_dropped   either side, with `reason=` (unknown_req / bad_ack_proof / expired / ...)
    func ackStageLog(_ stage: String, frame: LinkUpFrame?) {
        #if DEBUG
        var line = "LINKUP-ACK " + stage
        if let frame {
            line += " type=\(frame.type) hop=\(frame.hopCount)/\(frame.maxHops) createdAt=\(frame.createdAt)"
        }
        print(line)
        #endif
    }

    func tickPairing(now: UInt32? = nil) {
        let ts = now ?? UInt32(Date().timeIntervalSince1970)
        let promptBeforeTick = pairingEngine.activeInboundPrompt
        let timeouts = pairingEngine.tickTimeouts(now: ts)
        for event in timeouts {
            switch event {
            case .outboundAckTimeout:
                // STUCK-ACK-COPY (632ae482): this is the INITIATOR's screen; the old text handed it the
                // responder's instruction ("the other person needs to ... scan your QR").
                pairingStatusBanner = PairingTimeoutCopy.outboundAckTimeout()
                ackStageLog("ack_dropped reason=initiator_ack_timeout msg=none", frame: nil)
            case .outboundSASTimeout(let peerDisplayName):
                pairingStatusBanner = PairingTimeoutCopy.outboundSASTimeout(peerDisplayName: peerDisplayName)
            case .inboundPromptTimeout(let peerDisplayName):
                pairingStatusBanner = PairingTimeoutCopy.inboundPromptTimeout(peerDisplayName: peerDisplayName)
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
                // QR-MUTUAL-SCAN-FALLBACK (DEBUG, default OFF): add the friend from the keys this very code carries
                // and skip only the handshake round-trip. `QRMutualScanFallback.decide` is a pure function: with the
                // flag off it returns `.existingPath` and every line below runs exactly as it does today.
                #if DEBUG
                if qrMutualScanFallbackEnabled {
                    switch QRMutualScanFallback.decide(payload: payload, ownUserId: ownUserId, enabled: true) {
                    case let .addLocally(seed):
                        // The same writer, with the same four fields, that a completed handshake calls.
                        let friend = addOrUpdateFriend(
                            userId: seed.userId,
                            name: seed.displayName,
                            ed25519PublicKey: seed.ed25519PublicKey,
                            x25519PublicKey: seed.x25519PublicKey
                        )
                        // Nothing is in flight: no outbound session, no queued FRIEND_REQ, no SAS timer to run.
                        activeInitiatorPairing = nil
                        let success = QRScanSuccess.pairedFriend(friend)
                        statusBanner = success.message
                        return .success(success)
                    case let .refuse(refusal):
                        // Fail closed, with the wording the existing path already uses for the same failure.
                        let message = QRMutualScanFallback.refusalMessage(refusal)
                        errorMessage = message
                        return .failure(QRScanError(message: message))
                    case .existingPath:
                        break
                    }
                }
                #endif
                switch pairingEngine.scanDecision(peerUserId: userId, token: token) {
                case .alreadyResponding:
                    // QR-PAIR-FIX: the friend's request is already on screen; answering it pairs both ways.
                    let success = QRScanSuccess.pairingAlreadyInProgress(peerDisplayName: friendName)
                    statusBanner = success.message
                    return .success(success)
                case .alreadyWaiting:
                    // QR-PAIR-FIX: same QR scanned twice. Restarting would orphan the first request (its
                    // FRIEND_ACK dropped as unknown_req, the second request dropped as prompt_busy).
                    bleManager.requestUrgentDelivery(
                        for: userId,
                        windowSeconds: TimeInterval(PairingEngine.outboundAckTimeoutSec)
                    )
                    let success = QRScanSuccess.pairingRequested(peerDisplayName: friendName)
                    statusBanner = success.message
                    return .success(success)
                case .start:
                    break
                }
                // A dead or superseded request (older QR, other friend) must not leave after the new one.
                if let previous = pairingEngine.outboundSession {
                    relayEngine.removeQueuedFrame(msgId: previous.reqMsgId)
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
                // QR-PAIR-FIX: the initiator usually has not IDENTITY-read the responder yet either, so the
                // ordinary nudge found no peripheral and the request waited behind the 5 s unknown-peer
                // backoff / crowd throttle while A's 30 s FRIEND_ACK timer ran ("The other person needs to
                // update or scan your QR."). Same urgent window the responder already uses for FRIEND_ACK.
                bleManager.requestUrgentDelivery(
                    for: userId,
                    windowSeconds: TimeInterval(PairingEngine.outboundAckTimeoutSec)
                )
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
            // ANNOUNCE-PEER-RELAY: announcements held for this key are verified NOW, through the ordinary receive
            // path — a wait can only end in verification, never in trust.
            reverifyHeldOrganizerFrames()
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
        // b491a7dd: "Mute alerts" suppresses the system notification (the announcement still shows in the app).
        guard MessageNotificationPolicy.shouldNotifyAnnouncement(muted: muteAlerts, isDuplicate: false) else { return }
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
                guard status == .authorized, !self.muteAlerts else { return }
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
    /// nil → no GPS / UWB / RSSI estimate: listed under "Nearby, no direction".
    let plot: Radar6.Plot?
    let rssiDistanceM: Double?
    /// Seconds since the friend's position arrived (nil for UWB / RSSI only).
    let updatedAgeSec: Int?
    let viaInternet: Bool
    let uwb: Bool
    /// LOC-FUSE: the methods that produced this fix (`ble` / `net` / `rssi`, or `uwb`), shown as "GPS·NET·RSSI".
    var sources: [String] = []
    /// LOC-FUSE: the methods disagree — the fix survives, but the card says the location is imprecise.
    var conflict: Bool = false
}

extension AppState {
    private static let radar6HistoryKeepSec: Double = 60

    func radar6RecordOwnFix(_ fix: Radar6.Fix) {
        radar6OwnHistory.append(fix)
        radar6OwnHistory.removeAll { fix.t - $0.t > Radar6.smoothWindowSec }
        // LOC-RSSI-EST C1 pairs RSSI with the finder's own track over the whole walk window (60 s).
        ownTrackForRssi.append(RssiEst.TrackPoint(latitude: fix.latitude, longitude: fix.longitude,
                                                 t: fix.t, accuracyM: fix.accuracyM))
        ownTrackForRssi.removeAll { fix.t - ($0.t ?? fix.t) > RssiEst.maxWalkWindowSec }
    }

    /// One BLE RSSI sample of `friendId` on the finder's clock; keeps the walk window and, while a body turn
    /// is running for that friend, records the (heading, RSSI) pair the body-turn fit needs.
    fileprivate func radarRecordRssiSample(friendId: Data, t: Double, rssi: Double, rawRssi: Double? = nil) {
        guard t.isFinite, rssi.isFinite else { return }
        var list = rssiSamplesByFriend[friendId] ?? []
        list.append((t: t, rssi: rssi))
        list.removeAll { t - $0.t > RssiEst.maxWalkWindowSec }
        rssiSamplesByFriend[friendId] = list
        if friendId == findFriendId {
            if findTurnStartedAt != nil, headingDegrees.isFinite, findTurnSamples.count < 240 {
                // Body attenuation of the rotating finder: one (heading, RAW RSSI) pair per advert, the heading
                // taken at that advert (F4: the Kalman-filtered value lags a 30°/s turn by ~2 s).
                let sample = (rawRssi?.isFinite == true) ? rawRssi! : rssi
                findTurnSamples.append((headingDeg: headingDegrees, rssi: sample))
            }
            refreshFindWalkEstimate(now: t)
        }
    }

    /// LOC-RSSI-EST C1 for the friend open in Find (5–15 m accuracy, method C `rssi` of LOC-FUSE).
    /// Recomputed only when a new sample arrives: the grid posterior is the expensive part of method C.
    private func refreshFindWalkEstimate(now: Double) {
        guard let id = findFriendId else {
            findWalkEstimate = nil
            findWalkEstimateAt = nil
            findWalkEstimateKey = nil
            return
        }
        let samples = rssiSamplesByFriend[id] ?? []
        guard samples.count >= Int(RssiEst.minWalkSamples), let newest = samples.last?.t else {
            findWalkEstimate = nil
            findWalkEstimateAt = nil
            findWalkEstimateKey = nil
            return
        }
        if let key = findWalkEstimateKey, key.count == samples.count, key.newest == newest { return }
        let estimate = RssiEst.estimateFromWalk(
            samples.map { RssiEst.Sample(t: $0.t, rssi: $0.rssi) },
            ownTrack: ownTrackForRssi
        )
        findWalkEstimate = estimate
        findWalkEstimateAt = estimate == nil ? nil : newest
        findWalkEstimateKey = (count: samples.count, newest: newest)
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

    /// LOC-FUSE §2: this friend's location methods on the local (finder) receive clock, in the reference's
    /// order — A `ble` (RADAR-3 `LOC`), B `net` (NET-LOC mailbox), C `rssi` (LOC-RSSI-EST walk aperture).
    /// Method C is computed on this phone only and only for the friend open in Find, so it costs no radio.
    func fuseSources(for friendId: Data, now: Double) -> [LocFuse.Source] {
        let ts = UInt32(max(0, min(now, Double(UInt32.max))))
        var out: [LocFuse.Source] = []
        if let ble = Radar3.cachedFix(locationSharing.entry(for: friendId), now: ts) {
            out.append(LocFuse.Source(source: LocFuse.Method.ble, latitude: ble.latitude,
                                      longitude: ble.longitude, accuracyM: ble.accuracyMeters,
                                      at: Double(ble.rxAt)))
        }
        if let net = locationSharing.netEntry(for: friendId)?.netFix, let rx = net.rxAt {
            out.append(LocFuse.Source(source: LocFuse.Method.net, latitude: net.latitude,
                                      longitude: net.longitude, accuracyM: net.accuracyMeters, at: Double(rx)))
        }
        if friendId == findFriendId, let at = findWalkEstimateAt,
           let source = RssiEst.toFuseSource(findWalkEstimate, at: at) {
            out.append(source)
        }
        return out
    }

    /// r6 plot for one friend: UWB point if RADAR-2 ranges it, else the LOC-FUSE fix (weighted mean of the
    /// methods, outliers eliminated) handed to `Radar6.plotGPS`, else nil ("Nearby, no direction").
    /// With no NET / RSSI evidence the fusion returns the BLE fix itself, so the radar degrades to exactly the
    /// GPS point it draws today — it never invents a fix.
    func radar6Plot(for friendId: Data, now: Date = Date())
        -> (plot: Radar6.Plot, ageSec: Int?, viaInternet: Bool, uwb: Bool, sources: [String], conflict: Bool)? {
        let held = radar6Contradiction[friendId]?.active ?? false
        guard let r = radar6PlotCore(for: friendId, now: now, rssiContradicted: held) else { return nil }
        if !r.uwb || r.plot.gpsDistanceM != nil {
            let blePeer = discoveredPeers.first { $0.userId == friendId }
            radar6LogPlot(friendId: friendId, plot: r.plot, blePeer: blePeer, now: now.timeIntervalSince1970)
        }
        return r
    }

    /// F2: compass accuracy for the bearing gate. A negative CLHeading accuracy means INVALID (or no heading yet)
    /// on a device, so it is passed through and hides the bearing. The simulator has no compass at all: there it
    /// counts as unknown (nil = usable) so the UI tests and demos still show bearings.
    private var radar6HeadingAccuracyDeg: Double? {
        #if targetEnvironment(simulator)
        return headingAccuracyDegrees >= 0 ? headingAccuracyDegrees : nil
        #else
        return headingAccuracyDegrees
        #endif
    }

    /// `radar6Plot` without the LOG side effect. `rssiContradicted` nil = the instantaneous F1 rule.
    private func radar6PlotCore(for friendId: Data, now: Date, rssiContradicted: Bool?)
        -> (plot: Radar6.Plot, ageSec: Int?, viaInternet: Bool, uwb: Bool, sources: [String], conflict: Bool)? {
        if case let .uwb(bearing, distance) = radarDirectionSources[friendId],
           let p = Radar6.plotUWB(bearingDeg: bearing, distanceM: distance,
                                  bearingSigmaDeg: uwbCoordinator.bearingSigmaDegrees(for: friendId)) {
            // UWB outranks the fusion at Find range (LOC-FUSE §1): shown as a source, never fused.
            return (p, nil, false, true, ["uwb"], false)
        }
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
        // Peer: the FUSED fix (LOC-FUSE §3–§6), not only the BLE one. `peerHistory` stays the raw history:
        // r6's 10 s smoothing is about a moving friend, not about which transport delivered the fix.
        let sources = fuseSources(for: friendId, now: t)
        guard let fused = LocFuse.fuse(sources, now: t), let peer = LocFuse.peerFix(fused, now: t) else {
            return nil
        }
        let viaInternet = !fused.used.contains(LocFuse.Method.ble)
        let history = radar6PeerHistory[friendId] ?? []
        let peerHistory = history.filter { $0.viaInternet == viaInternet }.map(\.fix)
        // LOC-FAR + RADAR-PRECISION F1: the friend's fresh BLE signal (CAL-2 Kalman RSSI) bounds the distance.
        let blePeer = discoveredPeers.first { $0.userId == friendId }
        guard let gpsPlot = Radar6.plotGPS(now: t, own: ownNow, peer: peer, ownHistory: ownHistory,
                                        peerHistory: peerHistory,
                                        rssiDbm: blePeer?.smoothedRSSI,
                                        rssiAgeSec: blePeer.map { t - $0.lastSeen.timeIntervalSince1970 },
                                        rssiDistanceM: blePeer?.estimatedMeters,
                                        rssiContradicted: rssiContradicted,
                                        headingAccuracyDeg: radar6HeadingAccuracyDeg) else { return nil }
        // RADAR-INDOOR-1 (F6): my own position is approximate here → no bearing (F2) and the distance comes
        // from the Bluetooth bands when the friend is heard (fresh RSSI); without RSSI the GPS distance stays,
        // still without a direction. `rssiOverride` is left alone: it feeds the F1 hysteresis.
        var plot = gpsPlot
        if IndoorFix.effects(approximate: ownPositionApproximate).bearingKnown == false {
            plot.bearingKnown = false
            let rssiAge = blePeer.map { t - $0.lastSeen.timeIntervalSince1970 }
            if let peer = blePeer, let age = rssiAge, age >= 0, age <= Radar6.closeRssiMaxAgeSec,
               peer.estimatedMeters.isFinite {
                let r = Swift.max(0, peer.estimatedMeters)
                let l = Radar6.rssiLabel(r)
                plot.distanceM = r
                plot.precision = l.precision
                plot.label = l.label
            }
        }
        // Age of the freshest method that contributed: the fused fix is stamped `now`, but the GPS reading
        // inside it may be tens of seconds old, and the card must say so.
        let contributing = sources.filter { fused.used.contains($0.source) }
        let ageSec = Int(max(0, (contributing.map { t - $0.at }.min()) ?? 0).rounded())
        if case let .uwb(_, uwbDistance) = radarDirectionSources[friendId], uwbDistance.isFinite {
            // Distance-only UWB (bearing outside the NI field of view): UWB distance, and NO bearing (F2):
            // a perfect distance must not be paired with a GPS direction that may be garbage indoors.
            var p = plot
            p.distanceM = uwbDistance
            p.rssiOverride = false // UWB ranging outranks the RSSI estimate
            p.precision = Radar6.precision(distanceM: uwbDistance, haloM: p.haloM)
            p.label = Radar6.label(distanceM: uwbDistance, haloM: p.haloM)
            p.bearingKnown = false
            return (p, ageSec, viaInternet, true, fused.used, fused.conflict)
        }
        return (plot, ageSec, viaInternet, false, fused.used, fused.conflict)
    }

    /// LOC-FAR (LOC-FUSE §8): LOG-v1 `radar_plot` buckets for a GPS point, at most once per friend per 30 s
    /// unless the detail changes. Never coordinates.
    private func radar6LogPlot(friendId: Data, plot: Radar6.Plot, blePeer: RadarPeer?, now t: Double) {
        let rssiAge = blePeer.map { t - $0.lastSeen.timeIntervalSince1970 }
        let fresh = (rssiAge.map { $0 >= 0 && $0 <= Radar6.closeRssiMaxAgeSec } ?? false) ? blePeer?.smoothedRSSI : nil
        let detail = Radar6.logDetail(plot, freshRssiDbm: fresh)
        if let last = radar6PlotLogState[friendId], last.detail == detail, t - last.at < Radar6.logMinIntervalSec { return }
        radar6PlotLogState[friendId] = (detail, t)
        var values: [String: LogDetailValue] = detail.mapValues { .string($0) }
        values["rssi_override"] = .bool(plot.rssiOverride)
        values["bearing"] = .bool(plot.bearingKnown)
        eventLogger.logRadarPlot(peerId: friendId, detail: values, nowMs: Int64(t * 1000))
    }

    // MARK: - LOC-ASSIST phase 1 (0fff0301, docs/spec/LOC-ASSIST.md)

    /// Anchors = paired friends with a LOC fix (BLE LOC, else NET-LOC) and a fresh BLE sighting. A NET fix is
    /// aged on the older of its sender `created_at` and our receive time, so a re-delivered old mailbox fix
    /// cannot pose as fresh.
    func locAssistAnchors(now: Date) -> [LocAssist.Anchor] {
        let t = now.timeIntervalSince1970
        let ts = UInt32(max(0, min(t, Double(UInt32.max))))
        let ble = Dictionary(discoveredPeers.map { ($0.userId, $0) }, uniquingKeysWith: { a, _ in a })
        return pairedFriends.compactMap { friend in
            guard let peer = ble[friend.id] else { return nil }
            let fix: (lat: Double, lon: Double, acc: Double, at: Double)?
            if let b = Radar3.cachedFix(locationSharing.entry(for: friend.id), now: ts) {
                fix = (b.latitude, b.longitude, b.accuracyMeters, Double(b.rxAt))
            } else if let n = locationSharing.netEntry(for: friend.id)?.netFix, let rx = n.rxAt {
                fix = (n.latitude, n.longitude, n.accuracyMeters, Double(min(rx, n.createdAt)))
            } else {
                fix = nil
            }
            guard let fix else { return nil }
            return LocAssist.Anchor(id: friend.id.hexString, latitude: fix.lat, longitude: fix.lon, accuracyM: fix.acc,
                                    rxAt: fix.at, rssiDbm: peer.smoothedRSSI,
                                    rssiAgeSec: t - peer.lastSeen.timeIntervalSince1970,
                                    rssiDistanceM: peer.estimatedMeters)
        }
    }

    /// LOC-FAR inside LOC-ASSIST: my GPS is "indoor-wrong" when a friend's fresh RSSI bounds the distance below
    /// the GPS distance (RADAR-PRECISION F1 `rssiContradictsGps`, the rule behind the radar's "close by").
    private func ownFixIndoorWrong(own: CLLocation, anchors: [LocAssist.Anchor]) -> Bool {
        anchors.contains { a in
            let d = RadarDirectionMath.haversineDistanceMeters(lat1: own.coordinate.latitude, lon1: own.coordinate.longitude,
                                                               lat2: a.latitude, lon2: a.longitude)
            return Radar6.rssiContradictsGps(gpsDistanceM: d, rssiDbm: a.rssiDbm, rssiAgeSec: a.rssiAgeSec)
        }
    }

    func refreshLocAssist(now: Date = Date()) {
        let t = now.timeIntervalSince1970
        let anchors = locAssistAnchors(now: now)
        let own = lastLocation.flatMap { loc -> LocAssist.Own? in
            guard loc.horizontalAccuracy > 0 else { return nil }
            return LocAssist.Own(latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude,
                                 accuracyM: loc.horizontalAccuracy, ageSec: t - loc.timestamp.timeIntervalSince1970,
                                 indoorWrong: ownFixIndoorWrong(own: loc, anchors: anchors))
        }
        let estimate = LocAssist.estimate(now: t, own: own, anchors: anchors)
        guard estimate != assistedOwnPosition else { return }
        assistedOwnPosition = estimate
        recomputeVenueSelection()
    }

    /// Every paired friend the radar can show: a point (fused GPS / UWB) or, if only seen over BLE, a list row.
    func radar6Friends(now: Date = Date()) -> [Radar6Friend] {
        let ble = Dictionary(discoveredPeers.map { ($0.userId, $0) }, uniquingKeysWith: { a, _ in a })
        return pairedFriends.compactMap { f in
            let peer = ble[f.id]
            let name = f.displayName.isEmpty ? (peer?.displayName ?? "Friend") : f.displayName
            if let r = radar6Plot(for: f.id, now: now) {
                return Radar6Friend(id: f.id, name: name, plot: r.plot, rssiDistanceM: peer?.estimatedMeters,
                                    updatedAgeSec: r.ageSec, viaInternet: r.viaInternet, uwb: r.uwb,
                                    sources: r.sources, conflict: r.conflict)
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
        radar6AdvanceFindTurn(now: now)
        // UWB-GUIDED-TURN: step the observed turn and expire a latched arrow whose measurement stopped arriving.
        if findFriendId != nil { radar6StepGuidedTurn(now: now) }
        // FIND-COMPASS-TAB-STARTFIND (bus 10124): while Find is open, make sure the session's NI start actually
        // happened — a refusal at open time or a session that died since is retried here, on the same consent + gate
        // path the Find button uses, rate-bounded by `FindRangingKeepalive`. Runs on every tick Find is open,
        // including while the Find screen is minimised behind the Compass dial and the tab is in the background.
        if findFriendId != nil { ensureFindRanging(now: now) }
        // FIND-WARMTH: a GPS-only friend sends no adverts, so the 1 s tick also samples the distance.
        if findFriendId != nil { radar6StepFindWarmth(now: now) }
        if findFriendId != nil { radar6StepFindCompass(now: now) }
    }

    // MARK: UWB-GUIDED-TURN (observation of the turn, the latched arrow, and their instrumentation)

    /// One own-heading sample into the turn state machine (defect 2). Called from the same raw-heading callback that
    /// feeds `OwnVelocitySource`, so the guidance and the estimator cannot disagree about which way the phone turned,
    /// and a no-op unless Find is open (the machine is a per-Find walk).
    func noteFindTurnSample(headingDeg: Double, atMs nowMs: Int64) {
        guard findFriendId != nil else { return }
        findTurn.note(headingDeg: headingDeg, atMs: nowMs, travelM: ownVelocitySource.travelM)
        logFindTurn(nowMs: nowMs)
    }

    /// The once-a-second half: without it a turn that ended between two heading samples would stay `.turning` (and a
    /// latched arrow whose ranges stopped arriving would never expire, because a session that stopped ranging sends
    /// no change callback to run the TTL on).
    func radar6StepGuidedTurn(now: Date = Date()) {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let travel = ownVelocitySource.travelM
        findTurn.tick(atMs: nowMs, travelM: travel)
        uwbCoordinator.tickBearingLatch(travelM: travel)
        logFindTurn(nowMs: nowMs)
    }

    /// DEBUG instrumentation (bug reports from the field): `prompt_state_changed` on CHANGE, `turn_accumulated_deg`
    /// at most once a second. No coordinates, no peer id — the state name and a whole number of degrees.
    private func logFindTurn(nowMs: Int64) {
        #if DEBUG
        guard findFriendId != nil else { return }
        if findTurn.phase != lastPromptState {
            lastPromptState = findTurn.phase
            // FIND-DIRECTION-TELEMETRY: a prompt change is the start of a new "since the prompt" baseline.
            travelAtPromptChangeM = ownVelocitySource.travelM
            eventLogger.logPromptStateChanged(findTurn.phase.rawValue, nowMs: nowMs)
        }
        if let last = lastTurnLogMs, nowMs - last < 1_000 { return }
        lastTurnLogMs = nowMs
        eventLogger.logTurnAccumulatedDeg(findTurn.turnDeg, nowMs: nowMs)
        #endif
    }

    /// DEBUG instrumentation for the arrow: `arrow_obtained` / `arrow_invalidated`, rate-limited to one a second,
    /// which is far more than the events themselves need but bounds a flapping latch.
    private func logFindArrow(obtained held: BearingLatch.Held?, invalidated reason: BearingLatch.Invalidation?) {
        #if DEBUG
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        if let last = lastArrowLogMs, nowMs - last < 1_000 { return }
        if let held {
            lastArrowLogMs = nowMs
            eventLogger.logArrowObtained(bearingDeg: held.bearingDeg, sigmaDeg: held.sigmaDeg,
                                         travelM: held.travelM, nowMs: nowMs)
        }
        if let reason {
            lastArrowLogMs = nowMs
            eventLogger.logArrowInvalidated(reason: reason.rawValue, nowMs: nowMs)
        }
        #endif
    }

    #if DEBUG
    /// FIND-DIRECTION-TELEMETRY (task b38e79f6): complete and write one `find_bearing` record for an obtained arrow.
    ///
    /// The coordinator fills what it can see (bearing, sigma, both candidate bearings and their margin, the signed
    /// range rate, the window's shape, the distance, the source, the live heading, the pitch); this adds the four
    /// things it cannot — the magnetic heading, the true heading and the declination derived from them, the observed
    /// turn, the travel since the prompt, and the walk ordinal — and writes it.
    ///
    /// Bounded, and honestly so: the underlying callback fires only when the latch's held bearing CHANGES, and a
    /// flapping latch is capped at one record per 200 ms here, so a pathological peer cannot turn a single walk into
    /// a megabyte of log while a real walk is still recorded in full. Nothing that the report groups by is dropped by
    /// that cap: the report counts records, not time.
    private func logFindBearingEvent(_ coordinatorInputs: FindBearingEvent.Inputs) {
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        if let last = lastFindBearingLogMs, nowMs - last < 200 { return }
        lastFindBearingLogMs = nowMs
        var inputs = coordinatorInputs
        inputs.headingMagneticDeg = lastMagneticHeadingDeg >= 0 ? lastMagneticHeadingDeg : nil
        inputs.headingTrueDeg = lastTrueHeadingDeg >= 0 ? lastTrueHeadingDeg : nil
        inputs.headingAccuracyDeg = headingAccuracyDegrees >= 0 ? headingAccuracyDegrees : nil
        inputs.turnDeg = findTurn.turnDeg
        inputs.travelSincePromptM = max(0, coordinatorInputs.travelM - travelAtPromptChangeM)
        inputs.walk = max(1, findWalkOrdinal)
        inputs.peerOpen = true
        eventLogger.logFindBearing(detail: FindBearingEvent.detail(inputs), nowMs: nowMs)
    }

    /// The DEBUG Find-path line's inputs (`FindPathStatus`). Counters only: no coordinates, no peer id — the live
    /// Nearby Interaction peer appears as "open friend" / "not the open friend", which is the identity the tester
    /// already knows. Read once a second by `DeveloperView`, which is also how "we tested the wrong screen" is caught
    /// next time.
    var debugFindPathStatus: FindPathStatus.Inputs {
        FindPathStatus.Inputs(
            findSessions: radar6FindSessions,
            findUWBUsed: radar6FindUWBUsed,
            velocitySamples: velocitySamplesLogged,
            motionSourceStarted: ownVelocitySource.isRunning,
            findOpen: findFriendId != nil,
            rangeExchangeWired: uwbRangeExchange != nil,
            rangeRequestsSent: uwbRangeExchange?.requestsSent ?? 0,
            rangeRequestsAnswered: uwbRangeExchange?.requestsAnswered ?? 0,
            rangeResponsesAccepted: uwbRangeExchange?.responsesAccepted ?? 0,
            rangeRequestsDeferred: uwbRangeExchange?.requestsDeferred ?? 0,
            rangeStaleRefusals: uwbRangeExchange?.staleRequestsRefused ?? 0,
            lastRefusal: uwbRangeExchange?.lastRefusal?.rawValue,
            activePeerIsOpenFriend: debugActivePeerIsOpenFriend,
            turnPhase: findTurn.phase.rawValue,
            turnDeg: Int(findTurn.turnDeg.rounded()),
            travelM: ownVelocitySource.travelM,
            arrowHeld: debugLatchedArrowHeld,
            pitch: uwbCoordinator?.pitchDebugValue ?? FindPathStatus.assumedPitch,
            refusal: debugRangeRateRefusal,
            arrowOrigin: debugFindArrowOrigin,
            arrowAgeSec: debugFindArrowAgeSec,
            sessionRefusal: debugRangingDiagnostics.lastRefusal?.rawValue,
            sessionRefusalAgeSec: debugRangingDiagnostics.lastRefusalAgeSec,
            capabilities: debugFindCapabilities
        )
    }

    /// UWB-FIND-GATE-DIAG: the ranging gate's diagnostics (last start refusal + age + capability answers + the
    /// exchange's token-refusal word). Read-only, and cheap: one struct of value types.
    private var debugRangingDiagnostics: PrecisionRanging.Diagnostics {
        uwbCoordinator.rangingDiagnostics
    }

    /// The capability answers the Find start gate reads, in the shape the debug line prints them.
    private var debugFindCapabilities: FindPathStatus.Capabilities {
        let caps = debugRangingDiagnostics.capabilities
        return FindPathStatus.Capabilities(
            osSupported: caps.osSupported,
            appActive: caps.appActive,
            preciseDistance: caps.supportsPreciseDistance,
            direction: caps.supportsDirection,
            measured: caps.measured
        )
    }

    /// Why the range-rate solver has no bearing at this instant, or nil once it has one. This is the number the next
    /// field run is read for: it says whether the walk was too short, the peer looked stationary, or the geometry was
    /// mirror-ambiguous, instead of leaving "no arrow appeared" as the whole record.
    private var debugRangeRateRefusal: String? {
        guard let outcome = uwbCoordinator.rangeRateOutcome, !outcome.isUsable else { return nil }
        return outcome.reason.isEmpty ? nil : outcome.reason
    }

    /// True when the latch is holding a bearing for the friend Find has open: the arrow the screen will draw, and the
    /// only state in which the guidance prompt is allowed to disappear.
    private var debugLatchedArrowHeld: Bool {
        guard let id = findFriendId else { return false }
        return uwbCoordinator.latchedBearing(for: id) != nil
    }

    /// FIND-DIRECTION-UI-TRUTH (task b38e79f6): which arrow Find is drawing, for the DEBUG line and the DEBUG Find
    /// row. `.solved` wins when the latch holds an angle for the open friend — that is the branch `bearingFix` hands
    /// over on a phone whose `NINearbyObject.direction` is nil.
    var debugFindArrowOrigin: FindArrowTruth.Origin? {
        guard let id = findFriendId else { return nil }
        if uwbCoordinator.latchedBearing(for: id) != nil { return .solved }
        return uwbCoordinator.bearingFix(for: id)?.bearingOrigin
    }

    /// Age of the drawn angle, seconds: the HOLD's age when the solver produced it, the sample's age otherwise.
    var debugFindArrowAgeSec: Double? {
        guard let id = findFriendId else { return nil }
        if let held = uwbCoordinator.latchedBearingAgeSec(for: id) { return held }
        return uwbCoordinator.bearingFix(for: id)?.bearingAgeSeconds
    }

    /// Is the live Nearby Interaction peer the friend Find is open for.
    private var debugActivePeerIsOpenFriend: Bool {
        guard let id = findFriendId, let active = uwbCoordinator.activeFriendID else { return false }
        return id == active
    }
    #endif

    // MARK: LOC-RSSI-EST C2: Find body turn ("Turn 360° to find the direction")

    /// Ends the capture once a full turn is in the bag (or the window closes) and fits the cardioid.
    private func radar6AdvanceFindTurn(now: Date) {
        guard let startedAt = findTurnStartedAt else { return }
        let elapsed = now.timeIntervalSince1970 - startedAt
        let covered = findTurnCoverageDeg
        guard elapsed >= Self.findTurnDurationSec || covered >= 330 else { return }
        findTurnStartedAt = nil
        // A cone, never a position: a body-turn bearing does not enter LOC-FUSE (LOC-FUSE §1).
        findTurnBearing = RssiEst.estimateBearingFromTurn(findTurnSamples.map {
            RssiEst.HeadingSample(headingDeg: $0.headingDeg, rssi: $0.rssi)
        })
    }

    // MARK: Find mode

    /// UWB-GUIDED-TURN (defect 3): the line Find shows while there is no arrow, or nil.
    ///
    /// This replaces the one-shot "turn a corner (about 90 degrees) and stop" sentence, which asked the user to
    /// perform a manoeuvre with a precision they cannot judge and then said nothing about whether they had. The state
    /// comes from the observed turn (`TurnGuidance`), the words from `GuidedTurnCopy`, and the prompt disappears the
    /// moment a bearing is on screen — so "did my action do anything?" is answered by the screen instead of by the
    /// user's memory of what they were told.
    /// - Parameter friend: the friend the caller already resolved for this tick (the Find screen passes its own, so
    ///   the plot is not built twice per frame).
    func findGuidedPrompt(friend: Radar6Friend?, now: Date = Date()) -> String? {
        guard findFriendId != nil else { return nil }
        // Guidance is about the walk toward a friend this screen can actually see (any source). With nothing plotted
        // there is no walk to guide, and the empty state already says what to do.
        guard let friend, friend.plot != nil || friend.rssiDistanceM != nil else { return nil }
        return GuidedTurnCopy.text(
            phase: findTurn.phase,
            travelM: findTurn.travelM,
            turnDeg: findTurn.turnDeg,
            hasArrow: findArrowVisible(friend: friend)
        )
    }

    /// True when Find is drawing a bearing right now — the arrow the guidance promises. The SAME rule the view
    /// renders (`FindCompass.screen(...) == .arrow`), so the prompt can neither sit under a visible arrow nor vanish
    /// while the screen shows nothing.
    func findArrowVisible(friend: Radar6Friend?) -> Bool {
        guard findFriendId != nil, friend != nil else { return false }
        if case .arrow = FindCompass.screen(findCompass, hasFriend: true, headingDeg: headingDegrees,
                                            headingAccuracyDeg: findCompassHeadingAccuracyDeg) {
            return true
        }
        return false
    }

    /// Opens Find for a paired friend: REQ every 2 s, best-for-navigation GPS, NI (UWB) for this friend only.
    func startFind(_ friendId: Data) {
        guard isPaired(friendId) else { return }
        // FIND-X-BUTTON-HANG (task aeb2124f): a previous Find is torn down SYNCHRONOUSLY here, not through
        // `stopFind()`. The new session starts a few lines below, and `stopFind()` now defers its teardown one turn —
        // so going through it would let the deferred block stop the NI session and the CoreMotion source this call
        // just started. `publishFindClosed()` bumps `findStopGeneration`, so a teardown already queued for the old
        // session skips itself instead of running twice.
        if let previous = findFriendId {
            publishFindClosed()
            teardownFindSensors(for: previous)
        }
        findFriendId = friendId
        findStartedAt = Date()
        resetFindWarmth()
        resetFindCompass()
        findUsedUWB = false
        findWalkEstimate = nil
        findWalkEstimateAt = nil
        findWalkEstimateKey = nil
        findTurnStartedAt = nil
        findTurnSamples = []
        findTurnBearing = nil
        radar6FindSessions += 1
        headingMonitor.setFindMode(true)
        lastVelocityLogMs = nil
        // UWB-GUIDED-TURN: a new Find session starts its own walk (turn accumulator, travel baseline, log state).
        findTurn.reset()
        lastPromptState = nil
        lastTurnLogMs = nil
        lastArrowLogMs = nil
        // FIND-DIRECTION-TELEMETRY: one Find = one walk. The ordinal is what `find_bearing` records are grouped by, so
        // it must advance here and nowhere else.
        findWalkOrdinal += 1
        lastFindBearingLogMs = nil
        travelAtPromptChangeM = 0
        if UIApplication.shared.applicationState != .background { ownVelocitySource.start() }
        // FIND-COMPASS-TAB-STARTFIND: this is attempt #1 on the keepalive's clock, so the first automatic retry is a
        // full `FindRangingKeepalive.retryIntervalSec` away rather than immediately after the tap.
        findRangingAttemptAt = Date().timeIntervalSince1970
        findUWBTask?.cancel()
        findUWBTask = Task { @MainActor [weak self] in
            await self?.uwbCoordinator.startFind(for: friendId)
        }
        radar3Tick()
    }

    /// FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6): re-attempt the open Find session's NI start, on the
    /// same consent + gate path `RadarView.openFind` reaches — at most once per
    /// `FindRangingKeepalive.retryIntervalSec`, and only while the session has no NI session behind it.
    ///
    /// This is the seam every Find surface that is not a user's "open a new Find" tap calls: the 1 s radar tick
    /// (which runs while Find is open whether the Find screen is showing, minimised behind the Compass dial, or the
    /// tab is in the background — `radar6CountTick`'s own guard), the Compass dial's tap and the Find screen's
    /// `onAppear`. The pure rule decides; this only pays for the attempt the rule allowed.
    ///
    /// Why it must exist: `startFind` runs once per session. A gate refusal at that moment (the app still launching
    /// or coming back from the background is `ni_unavailable_state`) or a session that died since leaves the Find
    /// session open with no ranging, guidance still ticking, and the peer's `RANGE` requests unanswered for as long
    /// as the user keeps the screen open. Each retry re-enters `RadarUWBCoordinator.startFind`
    /// (`setConsent(true)` + `ranging.start(ignoringFlag: true)`), so it also writes a fresh `find_gate` record —
    /// the one piece of evidence the 09:03–09:06 trace was missing.
    func ensureFindRanging(now: Date = Date()) {
        guard let id = findFriendId else { return }
        let t = now.timeIntervalSince1970
        guard FindRangingKeepalive.shouldAttempt(findOpen: true, paired: isPaired(id),
                                                 session: findRangingSession,
                                                 lastAttemptAt: findRangingAttemptAt, now: t) else { return }
        findRangingAttemptAt = t
        findUWBTask?.cancel()
        findUWBTask = Task { @MainActor [weak self] in
            await self?.uwbCoordinator.ensureFindRanging(for: id)
        }
    }

    /// The ranging layer's state in the keepalive's vocabulary (`FindRangingKeepalive.Session`). `.bluetooth` is the
    /// "no session" case: never started, refused at the gate, or stopped since.
    private var findRangingSession: FindRangingKeepalive.Session {
        switch uwbCoordinator.state {
        case .bluetooth: return .none
        case .negotiating: return .negotiating
        case .waiting: return .waiting
        case .precision: return .precision
        case .denied: return .denied
        }
    }

    /// Leaves Find: no more 2 s REQ, GPS back to normal, NI session closed.
    ///
    /// FIND-X-BUTTON-HANG (task aeb2124f) — this used to publish the state and then do the sensor/NI teardown inline,
    /// inside the tap handler, on the main thread. `uwbCoordinator.stopFind` invalidates a NearbyInteraction session
    /// and `ownVelocitySource.stop()` stops CoreMotion: while those run nothing can redraw, so the `fullScreenCover`
    /// stayed up and the X looked dead ("often does nothing or the screen appears to hang"). Worse, because
    /// `findFriendId` was cleared first, a second tap during that window hit the guard below and returned silently —
    /// the retry a user naturally makes was swallowed by design.
    ///
    /// Now the state change is published synchronously, so the dismissal is committed and animates on the render
    /// server regardless of what the main thread does next, and the blocking teardown runs one turn later, guarded by
    /// `findStopGeneration` so a Find opened in the meantime is never torn down by this stale block. Debug builds log
    /// one `find_close` line per phase, so a single field tap answers handler ran / state was / teardown undid it.
    func stopFind() {
        guard let id = findFriendId else {
            // The retry case: a tap that arrives after the state was published (i.e. during teardown). It is a no-op
            // by design, and it is logged, because "the X did nothing" is exactly this line in a field log.
            logFindClose(phase: EventLogger.FindCloseLogEvent.noop, friendPresent: false,
                         turnActive: findTurnStartedAt != nil)
            return
        }
        let turnActive = findTurnStartedAt != nil
        publishFindClosed()
        logFindClose(phase: EventLogger.FindCloseLogEvent.tap, friendPresent: true, turnActive: turnActive)
        let generation = findStopGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + FindCloseTiming.teardownDelaySeconds) { [weak self] in
            guard let self else { return }
            guard self.findStopGeneration == generation else {
                self.logFindClose(phase: EventLogger.FindCloseLogEvent.skipped, friendPresent: self.findFriendId != nil,
                                  turnActive: false)
                return
            }
            let startedAt = DispatchTime.now().uptimeNanoseconds
            self.logFindClose(phase: EventLogger.FindCloseLogEvent.begin, friendPresent: self.findFriendId != nil,
                              turnActive: false)
            self.teardownFindSensors(for: id)
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
            self.logFindClose(phase: EventLogger.FindCloseLogEvent.end, friendPresent: self.findFriendId != nil,
                              turnActive: false, elapsedMs: elapsedMs)
        }
    }

    /// FIND-X-BUTTON-HANG: the cheap half of leaving Find — everything the Find screen draws from, and nothing that
    /// talks to a framework. Runs synchronously, on the tap's own turn, so the cover can dismiss immediately.
    private func publishFindClosed() {
        findStopGeneration &+= 1
        findFriendId = nil
        findStartedAt = nil
        resetFindWarmth()
        resetFindCompass()
        findWalkEstimate = nil
        findWalkEstimateAt = nil
        findWalkEstimateKey = nil
        findTurnStartedAt = nil
        findTurnSamples = []
        findTurnBearing = nil
        findUWBTask?.cancel()
        findUWBTask = nil
        findRangingAttemptAt = nil
    }

    /// FIND-X-BUTTON-HANG: the half that blocks — NI session invalidation and the CoreMotion stop. Never call this on
    /// the runloop turn of a tap: that is the freeze the X was reported with. `stopFind()` defers it; `startFind()`
    /// calls it synchronously only because it must finish before the next session starts.
    private func teardownFindSensors(for id: Data) {
        uwbCoordinator.stopFind(for: id)
        headingMonitor.setFindMode(false)
        ownVelocitySource.stop()
        findTurn.reset()
        lastPromptState = nil
        if ownVelocity != nil { ownVelocity = nil }
        refreshRadar3BackgroundLocation()
    }

    /// FIND-X-BUTTON-HANG: the one field tap diagnostic. One line per phase, no peer id, no token.
    private func logFindClose(phase: String, friendPresent: Bool, turnActive: Bool, elapsedMs: Int? = nil) {
        #if DEBUG
        eventLogger.logFindClose(phase: phase, friendPresent: friendPresent, turnActive: turnActive,
                                 elapsedMs: elapsedMs)
        #endif
    }

    // MARK: PIN-1 static friend pin (docs/spec/PIN-1.md)
    //
    // A pin is one point in time, sent by a user tap, to one friend, inside an ordinary E2E MSG. Nothing here sends
    // on its own (never an auto-reply) and nothing here logs: pins live in the message history and in RAM only.

    /// The own fix a pin is formatted from: the phone's last GPS fix (never a picked or relayed point).
    func pinOwnFix() -> PinLink.Fix? {
        guard let location = lastLocation, location.horizontalAccuracy > 0 else { return nil }
        return PinLink.Fix(lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                           accM: location.horizontalAccuracy, t: location.timestamp.timeIntervalSince1970)
    }

    /// Why "Send location" / Accept cannot send right now, or nil when a pin can be formatted (§2.2).
    func pinSendBlocker(now: Date = Date()) -> PinLink.FormatError? {
        guard let fix = pinOwnFix() else { return .invalidCoordinate }
        do {
            _ = try PinLink.formatPinLine(fix, now: now.timeIntervalSince1970)
            return nil
        } catch {
            return (error as? PinLink.FormatError) ?? .invalidCoordinate
        }
    }

    /// "Send location" / Accept: a pin from the own current fix. Returns false (nothing sent) when refused.
    @discardableResult
    func sendPin(to friend: PairedFriend, sentence: String = PinLink.defaultPinSentence, now: Date = Date()) -> Bool {
        guard let fix = pinOwnFix(),
              let composed = try? PinLink.formatPinMessage(sentence: sentence, fix: fix, now: now.timeIntervalSince1970)
        else {
            errorMessage = "Your location isn't available right now."
            return false
        }
        return sendMessage(to: friend, text: composed.message)
    }

    /// "Request location": no coordinates.
    @discardableResult
    func sendPinRequest(to friend: PairedFriend, sentence: String = PinLink.defaultRequestSentence) -> Bool {
        sendMessage(to: friend, text: PinLink.formatRequestMessage(sentence: sentence).message)
    }

    /// Decline on a request card: no coordinates.
    @discardableResult
    func sendPinDecline(to friend: PairedFriend, sentence: String = PinLink.defaultDeclineSentence) -> Bool {
        sendMessage(to: friend, text: PinLink.formatDeclineMessage(sentence: sentence).message)
    }

    /// Texts this friend SENT me, in history order (my own pins are never a target).
    private func incomingTexts(from friendId: Data) -> [String] {
        messages.filter { !$0.isOutgoing && $0.senderId == friendId }.map(\.text)
    }

    /// The friend's latest FRESH pin (largest t, a tie goes to the later message), recomputed from the history.
    func latestFreshPin(from friendId: Data, now: Date = Date()) -> PinLink.Pin? {
        PinLink.latestFreshPin(in: incomingTexts(from: friendId), now: now.timeIntervalSince1970)?.pin
    }

    /// The pin Find points to for the friend open in Find: the latest fresh pin; once it expires during THIS Find
    /// it is kept (guidance then says "Pin expired") unless the friend is live on the radar, which then takes over.
    func findPin(now: Date = Date(), liveFriendVisible: Bool) -> PinLink.Pin? {
        guard let id = findFriendId else { return nil }
        if let fresh = latestFreshPin(from: id, now: now) { return fresh }
        guard !liveFriendVisible, let started = findStartedAt else { return nil }
        let t = now.timeIntervalSince1970
        var held: PinLink.Pin?
        for text in incomingTexts(from: id) {
            guard let pin = PinLink.parse(text)?.pin,
                  PinLink.status(t: pin.t, now: t) == .expired,
                  Double(pin.t) + PinLink.ttlSec >= started.timeIntervalSince1970 else { continue }
            if let current = held, pin.t < current.t { continue }
            held = pin
        }
        return held
    }

    /// `pinGuidance` from my LIVE position (a fix older than the radar's own-fix limit counts as no fix).
    func pinGuidance(to pin: PinLink.Pin?, now: Date = Date()) -> PinLink.Guidance {
        let own = lastLocation.flatMap { location -> CLLocation? in
            let age = now.timeIntervalSince(location.timestamp)
            return location.horizontalAccuracy > 0 && age <= Radar3.ownFixMaxAgeSec ? location : nil
        }
        return PinLink.guidance(ownLat: own?.coordinate.latitude, ownLon: own?.coordinate.longitude,
                                ownAccM: own?.horizontalAccuracy, pin: pin, now: now.timeIntervalSince1970)
    }

    /// Find with a pin: guidance toward `findPin`, or nil when the friend has no pin (FindCompass unchanged).
    func findPinGuidance(now: Date = Date(), liveFriendVisible: Bool) -> (pin: PinLink.Pin, guidance: PinLink.Guidance)? {
        guard let pin = findPin(now: now, liveFriendVisible: liveFriendVisible) else { return nil }
        return (pin, pinGuidance(to: pin, now: now))
    }

    /// Direct GPS-to-pin compass navigation using own `(lat, lon)` -> friend's static `(lat, lon)`.
    /// Keeps a recent own GPS fix (up to 120 s) so indoor compass navigation never drops the arrow prematurely.
    func directPinNav(to pin: PinLink.Pin?, now: Date = Date()) -> DirectPinNav {
        let own = lastLocation.flatMap { location -> CLLocation? in
            let age = now.timeIntervalSince(location.timestamp)
            return location.horizontalAccuracy > 0 && age <= 120 ? location : nil
        }
        return DirectPinNav.make(
            ownLat: own?.coordinate.latitude,
            ownLon: own?.coordinate.longitude,
            pin: pin,
            headingDeg: headingDegrees,
            now: now.timeIntervalSince1970
        )
    }

    /// Direct pin navigation for the friend currently open in Find, or nil when the friend has no pin yet.
    func findDirectPinNav(now: Date = Date(), liveFriendVisible: Bool) -> (pin: PinLink.Pin, nav: DirectPinNav)? {
        guard let pin = findPin(now: now, liveFriendVisible: liveFriendVisible) else { return nil }
        return (pin, directPinNav(to: pin, now: now))
    }

    /// Chat "Find" on a pin card: open Find for that friend on the Compass tab.
    func findFromPin(_ friendId: Data) {
        startFind(friendId)
        selectedTab = .radar
    }

    // MARK: FIND-COMPASS (a72003be, core/radar/compass.mjs)

    private func resetFindCompass() {
        findCompassState = FindCompass.State()
        if findCompass != nil { findCompass = nil }
    }

    /// FIND-COMPASS input for one friend: its live UWB fix, its r6 point, its Bluetooth-only list row, or nil
    /// (not nearby).
    ///
    /// UWB first (LOC-FUSE §1 already ranks a UWB fix above the fusion at Find range): the OS's own distance and
    /// direction for the friend Find is open for beat a GPS bearing derived from two error bars, and the ±σ wedge
    /// is the one `UWBBearingSigma` derived from that same vector. Everything else is unchanged: with no UWB fix
    /// this returns exactly what it returned before.
    /// FIND-UWB-DISTANCE (human lead 2026-12-13): the raw UWB distance for the friend Find is open for — the same
    /// `NINearbyObject.distance` sample the spike displayed, unsmoothed and unbanded — as the Find screen's main
    /// number. Nil when no UWB range exists for that friend (then the Bluetooth/GPS wording is shown as before).
    var findUWBDistanceText: String? {
        guard let id = findFriendId,
              UWBFindFeed.admits(fixFriendID: id, activePeerID: uwbCoordinator.activeFriendID, findFriendID: id),
              let fix = uwbCoordinator.bearingFix(for: id) else { return nil }
        return UWBFindDistance.display(fix.distanceM, ageSeconds: fix.ageSeconds)
    }

    func findCompassPlot(for friend: Radar6Friend?) -> FindCompass.PlotInput? {
        guard let friend else { return nil }
        let uwb = uwbFindPlot(for: friend.id)
        let gps = friend.plot.map { FindCompass.PlotInput(point: $0) }
        let list = FindCompass.PlotInput.list(rssiDistanceM: friend.rssiDistanceM)
        // FIND-DIRECTION-UI-TRUTH (task b38e79f6): the DIRECTION question, not the distance one.
        //
        // FIND-DISTANCE-TRUTH's `UWBFindSource.preferred` (`UWB > GPS > RSSI`) is the rule for the NUMBER, and it is
        // still what `UWBFindFeed.choose` falls back to. It is the wrong rule for the ARROW: on a phone whose
        // `NINearbyObject.direction` is nil (15 Pro / 15 Pro Max) the UWB plot is distance-only, `preferred` picks it
        // anyway, and Find loses an arrow that `RadarUWBCoordinator.latchedOr` had already solved for the same friend
        // from the same radio. A source that cannot point no longer shadows one that can.
        return UWBFindFeed.choose(uwb: uwb, gps: gps, rssi: list)
    }

    /// The UWB fix for the Find screen, or nil when the live NI peer is not the friend Find is open for.
    private func uwbFindPlot(for friendID: Data) -> FindCompass.PlotInput? {
        guard UWBFindFeed.admits(fixFriendID: friendID,
                                 activePeerID: uwbCoordinator.activeFriendID,
                                 findFriendID: findFriendId),
              let fix = uwbCoordinator.bearingFix(for: friendID) else { return nil }
        return UWBFindFeed.plot(bearingDeg: fix.bearingDeg, distanceM: fix.distanceM,
                                bearingSigmaDeg: fix.bearingSigmaDeg, ageSeconds: fix.ageSeconds,
                                bearingAgeSeconds: fix.bearingAgeSeconds)
    }

    #if DEBUG
    /// One line of the DEBUG RANGE exchange for a bug report: which outcome, how many bytes, never which token.
    private func noteUWBRangeCarrier(_ outcome: UWBRangeTokenAccept) {
        switch outcome {
        case .notACarrier:
            uwbTokenExchangeLog = "range carrier: not a carrier"
        case let .refused(refusal, peer):
            uwbTokenExchangeLog = "range carrier refused: \(refusal.rawValue) (peer \(peer == nil ? "unknown" : "known"))"
        case .deferred:
            uwbTokenExchangeLog = "range request deferred: no local token yet"
        case let .replied(_, bytes):
            uwbTokenExchangeLog = "range request answered (\(bytes) B token)"
        case let .accepted(_, bytes):
            uwbTokenExchangeLog = "range response accepted (\(bytes) B token)"
        }
    }
    #endif

    /// Heading accuracy the compass gate reads: the same value the r6 bearing gate uses (F2).
    var findCompassHeadingAccuracyDeg: Double? { radar6HeadingAccuracyDeg }

    /// One compass tick for the friend open in Find, with the true heading the radar uses.
    func radar6StepFindCompass(now: Date = Date()) {
        guard let id = findFriendId else { return }
        let friend = radar6Friends(now: now).first { $0.id == id }
        let out = FindCompass.step(plot: findCompassPlot(for: friend), headingDeg: headingDegrees,
                                   headingAccuracyDeg: radar6HeadingAccuracyDeg, prev: findCompassState,
                                   now: now.timeIntervalSince1970)
        findCompassState = out.state
        if out != findCompass { findCompass = out }
    }

    // MARK: OWN-VELOCITY (own velocity for the near-field direction solver)

    /// Publishes the latest own-velocity estimate and writes `velocity_sample` at most once per second while
    /// Find is open (buckets only, never coordinates or a raw course).
    func applyOwnVelocity(_ velocity: OwnVelocity?, now: Date = Date()) {
        guard findFriendId != nil else {
            if ownVelocity != nil { ownVelocity = nil }
            return
        }
        if velocity != ownVelocity { ownVelocity = velocity }
        guard let velocity else { return }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        if let last = lastVelocityLogMs, nowMs - last < 1_000 { return }
        lastVelocityLogMs = nowMs
        velocitySamplesLogged += 1
        eventLogger.logVelocitySample(
            buckets: OwnVelocityEstimator.logBuckets(velocity, headingAccuracyDeg: radar6HeadingAccuracyDeg),
            nowMs: nowMs
        )
    }

    /// FIELD-AUDIT (feat/field-permission-audit): one snapshot of the own-velocity path for the "Field readiness"
    /// panel. Read-only and RAM only: it is the live line that shows the current m/s AND whether motion samples
    /// are arriving at all, which is the pair of facts whose absence made this week's field failure a guessing
    /// game. Deliberately computed from the live objects rather than cached.
    var ownVelocityProbeInput: OwnVelocityProbeInput {
        OwnVelocityProbeInput(
            isFindOpen: findFriendId != nil,
            lastMotionSampleAtMs: ownVelocitySource.lastMotionSampleAtMs,
            estimate: ownVelocity,
            nowMs: Int64((Date().timeIntervalSince1970 * 1000).rounded())
        )
    }

    // MARK: FIND-WARMTH (d4b9c76f, core/radar/warmth.mjs)

    private func resetFindWarmth() {
        findWarmthTracker = FindWarmth.Tracker()
        findWarmthLastStepAt = nil
        if findWarmth != nil { findWarmth = nil }
    }

    /// One warmth sample of the found friend: the best distance now (UWB, GPS/fused outside its halo, CAL-2 RSSI)
    /// plus, on an advert, its Kalman RSSI. Called on each advert of the found friend and on the 1 s radar tick;
    /// distance samples closer than 0.2 s apart are skipped (RSSI is still recorded for the trend).
    func radar6StepFindWarmth(now: Date = Date(), kalmanRssi: Double? = nil) {
        guard let id = findFriendId else { return }
        let t = now.timeIntervalSince1970
        var distance: Double?
        if kalmanRssi == nil || findWarmthLastStepAt.map({ t - $0 >= 0.2 }) ?? true {
            let friend = radar6Friends(now: now).first { $0.id == id }
            distance = FindWarmth.bestDistance(
                uwbM: friend?.uwb == true ? friend?.plot?.distanceM : nil,
                gpsDistanceM: friend?.uwb == true ? nil : friend?.plot?.distanceM,
                gpsHaloM: friend?.plot?.haloM,
                rssiDistanceM: friend?.rssiDistanceM
            )?.distanceM
            findWarmthLastStepAt = t
        }
        let out = findWarmthTracker.step(now: t, distanceM: distance, rssi: kalmanRssi)
        if out != findWarmth { findWarmth = out }
    }

    /// LOC-RSSI-EST C2: starts the "Turn 360° to find the direction" capture (finder turns with the phone
    /// against the chest; body attenuation makes a cardioid whose peak points at the friend).
    func startFindTurn(now: Date = Date()) {
        guard findFriendId != nil else { return }
        findTurnSamples = []
        findTurnBearing = nil
        findTurnStartedAt = now.timeIntervalSince1970
    }

    /// Cancels a running body turn without producing a cone.
    func cancelFindTurn() {
        findTurnStartedAt = nil
        findTurnSamples = []
        findTurnBearing = nil
    }

    var isFindingTurn: Bool { findTurnStartedAt != nil }

    /// Heading coverage of the capture so far (deg of the 360°), so the UI can say "keep turning".
    var findTurnCoverageDeg: Double {
        guard findTurnStartedAt != nil, !findTurnSamples.isEmpty else { return 0 }
        let width = 360.0 / RssiEst.turnSectorCount
        let sectors = Set(findTurnSamples.map {
            min(Int(RssiEst.turnSectorCount) - 1,
                max(0, Int((RadarDirectionMath.normalizeDegrees($0.headingDeg) / width).rounded(.down))))
        })
        return Double(sectors.count) * width
    }

    // MARK: UI-test fixture (DEBUG only)

    #if DEBUG
    /// LOC-ASSIST map fixture: my GPS is missing; Ana and Bob (good fixes inside Sala Halo) are heard at
    /// −55 / −62 dBm, so the map shows "Approximate, via nearby friends" and the venue auto-selects Sala Halo.
    private func startLocAssistFixture() {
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
            self.lastLocation = nil
            self.locationSharing.debugSetReceivedFix(for: ana, Radar3.ReceivedFix(
                latitude: 44.47522, longitude: 26.06903, accuracyMeters: 6, rxAt: UInt32(t)
            ))
            self.locationSharing.debugSetReceivedFix(for: bob, Radar3.ReceivedFix(
                latitude: 44.47515, longitude: 26.06895, accuracyMeters: 8, rxAt: UInt32(t)
            ))
            let now = Date()
            self.discoveredPeers = [
                RadarPeer(userId: ana, displayName: "Ana", rawRSSI: -55, smoothedRSSI: -55, estimatedMeters: 2,
                          lastSeen: now, peripheralId: UUID()),
                RadarPeer(userId: bob, displayName: "Bob", rawRSSI: -62, smoothedRSSI: -62, estimatedMeters: 4,
                          lastSeen: now, peripheralId: UUID()),
            ]
            self.refreshLocAssist(now: now)
        }
        seed()
        radar6FixtureTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in seed() }
        }
    }

    private func startRadar6Fixture() {
        let ana = Data(hexString: "a1a1a1a1a1a1a1a1")!
        let bob = Data(hexString: "b2b2b2b2b2b2b2b2")!
        let cleo = Data(hexString: "c3c3c3c3c3c3c3c3")!
        let key = Data(repeating: 9, count: 32)
        pairedFriends = [
            PairedFriend(id: ana, displayName: "Ana", pairedAt: Date(), ed25519PublicKey: nil, x25519PublicKey: key),
            PairedFriend(id: bob, displayName: "Bob", pairedAt: Date(), ed25519PublicKey: nil, x25519PublicKey: key),
            PairedFriend(id: cleo, displayName: "Cleo", pairedAt: Date(), ed25519PublicKey: nil, x25519PublicKey: key),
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
            // RADAR-PRECISION F2: Cleo ~4 m away with an 18 m Wi-Fi-grade fix (d ≤ u) → "close by", direction
            // unknown: drawn on the centre marker, never at a guessed bearing.
            self.locationSharing.debugSetReceivedFix(for: cleo, Radar3.ReceivedFix(
                latitude: 43.96583, longitude: 28.64303, accuracyMeters: 18, rxAt: UInt32(t)
            ))
            let now = Date()
            self.discoveredPeers = [
                // RSSI consistent with ~18 m (F1 bound at −82 dBm ≈ 65 m), so the GPS point is not contradicted.
                RadarPeer(userId: ana, displayName: "Ana", rawRSSI: -82, smoothedRSSI: -82, estimatedMeters: 15,
                          lastSeen: now, peripheralId: UUID()),
                RadarPeer(userId: bob, displayName: "Bob", rawRSSI: -70, smoothedRSSI: -70, estimatedMeters: 8,
                          lastSeen: now, peripheralId: UUID()),
            ]
        }
        seed()
        radar6FixtureTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                seed()
                // The fixture runs no radar3 timer: step the FIND-COMPASS once per fixture tick instead.
                if self?.findFriendId != nil { self?.radar6StepFindCompass() }
            }
        }
    }
    #endif
}
