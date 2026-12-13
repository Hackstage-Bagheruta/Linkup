import Combine
import CoreBluetooth
import Foundation

/// Lightweight outbound wire frame descriptor passed from `RelayEngine` / `AppState`
/// into `LinkUpBLEManager` so the BLE transport stays decoupled from `Protocol/` internals.
public struct OutboundWireFrame: Equatable, Sendable {
    /// 8-byte `msg_id` used to track `sent_to` and cooldown bypass.
    public let msgId: Data
    /// Serialized frame bytes (`<= 512` bytes) ready for chunking per `SPEC.md §4`.
    public let wireData: Data
    /// Optional frame metadata for `LOG-v1` `tx_frame` / `tx_done` telemetry.
    public let type: String?
    public let hop: Int?
    public let maxHops: Int?
    public let srcId: Data?
    public let dstId: Data?

    public init(
        msgId: Data,
        wireData: Data,
        type: String? = nil,
        hop: Int? = nil,
        maxHops: Int? = nil,
        srcId: Data? = nil,
        dstId: Data? = nil
    ) {
        self.msgId = msgId
        self.wireData = wireData
        self.type = type
        self.hop = hop
        self.maxHops = maxHops
        self.srcId = srcId
        self.dstId = dstId
    }
}

/// Dual-role CoreBluetooth transport (GATT Peripheral + GATT Central) implementing `SPEC.md §3`, `§4`, `§6`.
///
/// - **Peripheral role**: hosts `LINKUP` service with `IDENTITY` (read with ATT Read Blob offset slicing)
///   and `INBOX` (write with response), advertising only `[CBAdvertisementDataServiceUUIDsKey]` (foreground-only).
/// - **Central role**: scans for `LINKUP` peers (plus optional passive scan for `HyperLogLogEstimator`),
///   caches `peripheral.identifier -> PeerIdentity`, keys outbound state & cooldowns by `user_id` to survive
///   Android RPA rotation, sizes chunks via `.withoutResponse` (`min(512, maxWrite)`), writes sequentially
///   `.withResponse`, marks `sentTo` only after the last chunk's write response, disconnects when 0 eligible
///   frames remain, and enforces a 10 s per-peer cooldown (bypassed when a new frame becomes eligible) and
///   at most 4 concurrent outbound connections.
public final class LinkUpBLEManager: NSObject,
    ObservableObject,
    CBCentralManagerDelegate,
    CBPeripheralManagerDelegate,
    CBPeripheralDelegate
{
    // MARK: - Spec Constants (§3.3, §4)

    public static let maxConcurrentConnections: Int = 4
    public static let peerCooldownSeconds: TimeInterval = 10.0
    public static let unknownPeerRetryBackoffSeconds: TimeInterval = 5.0
    public static let pairingErrorBackoffSeconds: TimeInterval = 60.0
    public static let connectWatchdogSeconds: TimeInterval = 10.0
    public static let postDisconnectRedrainDelaySeconds: TimeInterval = 0.25
    public static let maxFrameBytes: Int = 512
    public static let minWriteSizeBytes: Int = 20
    /// TE-1: density window, publish interval and ranked-pass coalescing delay.
    public static let densityWindowSeconds: TimeInterval = 60
    public static let densityPublishIntervalSeconds: TimeInterval = 5
    public static let rankedPassDelaySeconds: TimeInterval = 0.3
    /// PAIR-ACK (field bug): while a queued frame is urgent (a `FRIEND_ACK` for a peer we have not identified
    /// yet), an `IDENTITY`-connect may be attempted at most this often instead of the 5 s unknown-peer backoff
    /// and the crowd identity throttle, which together outlived the ACK's 30 s TTL in the field.
    /// Local policy only: `SPEC.md §3.3` still caps 4 simultaneous outbound connections and forbids a 10 s
    /// reconnect *unless a new frame became eligible for that peer* — a fresh `FRIEND_ACK` is exactly that.
    public static let urgentDeliveryRetryInterval: TimeInterval = 1.0

    /// PAIR-ACK-STALE-BOND (632ae482, field trace 2026-12-13 07:55, Ania <- Rares): a `CBError 14` on the
    /// initiator's peripheral starts the 60 s stale-bond backoff, and a `FRIEND_ACK` lives 30 s, so one stale-bond
    /// failure just before the REQ meant the ACK was never even attempted (`pairing_ack_queued`, then 46 s with zero
    /// `gatt_connect`). While a delivery is urgent the backoff shrinks to this interval since the last failure; the
    /// same peripheral did connect between failures in the field (identity ok x12 vs stale_bond x33), so a retry is
    /// worth a radio slot. Outside an urgent window the 60 s backoff is unchanged.
    public static let urgentStaleBondRetryInterval: TimeInterval = 3.0
    /// No early retry is started this close to the end of the pairing window: the initiator stops waiting at
    /// about the same instant (`outboundAckTimeoutSec == friendAckTTLSec`), so a send started later is wasted.
    public static let urgentStaleBondDeadlineMargin: TimeInterval = 2.0
    /// Review nit 2 (dstid): every failed retry re-arms the 60 s backoff, so a permanently stale bond plus an
    /// urgent window would retry every 3 s forever. At most this many early retries per peripheral until a
    /// connect succeeds (`clearStaleBondBackoff`); after that the full 60 s backoff holds.
    public static let urgentStaleBondMaxRetries = 3

    // MARK: - BUGHUNT-1 F2: per-peripheral state lifetime

    /// A peripheral handle not seen for this long is dropped from every per-peripheral dictionary.
    ///
    /// CoreBluetooth reports a *new* `peripheral.identifier` whenever the peer rotates its resolvable private
    /// address (Android does this every ~15 min, iOS on reinstall/restart), so `peripheralsById`,
    /// `identityByPeripheralId`, `latestRSSIByPeripheralId`, `lastPeerSeenLogByPeripheralId` and
    /// `lastAttemptByUnknownPeripheralId` otherwise grow for the whole session — and `peripheralsById` holds a
    /// strong `CBPeripheral` for each one.
    public static let stalePeripheralStateSec: TimeInterval = 300
    /// How often the prune above runs (it walks a handful of dictionaries, so not on every advert).
    public static let peripheralStatePruneIntervalSec: TimeInterval = 30

    // MARK: - Published UI State (updated on main queue)

    @Published public private(set) var centralState: CBManagerState = .unknown
    @Published public private(set) var peripheralState: CBManagerState = .unknown
    @Published public private(set) var isScanning: Bool = false
    @Published public private(set) var isAdvertising: Bool = false
    @Published public private(set) var connectedPeerCount: Int = 0
    @Published public private(set) var knownPeers: [Data: PeerIdentity] = [:]
    @Published public private(set) var hasStaleBondError: Bool = false
    @Published public private(set) var staleBondPeerIds: Set<Data> = []

    // MARK: - Callbacks (wired by AppState / RelayEngine)

    /// Invoked on `bleQueue` when a complete frame (`<= 512` bytes) is reassembled from `INBOX` writes.
    public var onFrameReceived: ((_ frameData: Data, _ centralId: UUID) -> Void)?

    /// Invoked on `bleQueue` when RSSI is observed for a LinkUp peer whose `IDENTITY` is known.
    public var onPeerRSSI: ((_ peer: PeerIdentity, _ rssi: Int, _ peripheralId: UUID) -> Void)?

    /// Invoked on `bleQueue` for EVERY discovered BLE peripheral (including non-LinkUp devices
    /// in foreground scan mode) to feed `HyperLogLogCrowdEstimator` (`TEST_MATRIX F3-03`).
    public var onPassiveDeviceObserved: ((_ deviceIdentifier: String, _ rssi: Int) -> Void)?

    /// Legacy UUID-typed passive BLE observation hook (invoked alongside `onPassiveDeviceObserved`).
    public var onPassiveBLEDevice: ((_ peripheralId: UUID, _ rssi: Int) -> Void)?

    /// Diagnostic log hook.
    public var onLog: ((_ message: String) -> Void)?

    /// Data-source closure returning eligible outbound frames for `peerUserId` (ordered `dst_id == P` first
    /// per `SPEC.md §6.2`).
    public var eligibleFramesProvider: ((_ peerUserId: Data) -> [OutboundWireFrame])?

    /// Invoked when the write response for a frame's **last chunk** succeeds, so `RelayEngine` can add
    /// `peerUserId` to that frame's `sent_to` set (`SPEC.md §6.2`).
    public var onFrameDeliveredToPeer: ((_ msgId: Data, _ peerUserId: Data) -> Void)?

    /// TE-1 / LOG-v1 relay counters: extra `tx_done` detail for a frame just handed over (`sent_count`, `own`,
    /// `q_age_ms`), read after `onFrameDeliveredToPeer` so `sent_count` includes this send. Invoked on `bleQueue`.
    public var txDoneDetailProvider: ((_ msgId: Data, _ peerUserId: Data) -> [String: LogDetailValue])?

    /// TE-1: number of distinct LinkUp peers advertising nearby in the last 60 s (the policy's density input).
    /// Invoked on `bleQueue` when the value changes, at most every 5 s.
    public var onLinkUpDensityChanged: ((_ density: Int) -> Void)?

    // MARK: - Private BLE State (accessed exclusively on `bleQueue`)

    private let bleQueue = DispatchQueue(label: "org.linkup.ble.transport", qos: .userInitiated)
    private let eventLogger: EventLogger?

    private var centralManager: CBCentralManager!
    private var peripheralManager: CBPeripheralManager!

    private var isRunning: Bool = false
    /// `false` (default, foreground) scans with `withServices: nil` so HLL counts non-LinkUp BLE adverts.
    /// `true` (background) scans with `withServices: [BLEConstants.serviceUUID]` per iOS CoreBluetooth rules.
    private var isBackgroundScanMode: Bool = false
    private var serviceAdded: Bool = false

    private var localIdentity: PeerIdentity
    private var localIdentityData: Data

    private var chunkReassembler = ChunkReassembler()

    /// Strong references to discovered peripherals (required by CoreBluetooth).
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    /// Cached `peripheral.identifier -> PeerIdentity` (`SPEC.md §3.2`).
    private var identityByPeripheralId: [UUID: PeerIdentity] = [:]
    /// RANGE-CARRIER-RX-PEER (da438063): `CBCentral.identifier -> user_id` for the write path, which the
    /// peripheral-keyed map above can never answer (different UUID per role). `bleQueue`-only.
    private var centralPeerBinder = CentralPeerBinder()
    /// Most recent known peripheral handle for each `user_id`.
    private var latestPeripheralIdByUserId: [Data: UUID] = [:]
    /// Most recent valid RSSI observed per peripheral handle.
    private var latestRSSIByPeripheralId: [UUID: Int] = [:]

    /// Active outbound connections keyed by `peripheral.identifier`. Max 4 (`SPEC.md §3.3`).
    private var activeSessions: [UUID: OutboundSession] = [:]

    /// Per-peer `frame_seq` counter (`SPEC.md §4`, wraps at `65535`).
    private var frameSeqByUserId: [Data: UInt16] = [:]

    /// Timestamp of last disconnect per `user_id` for the 10 s cooldown (`SPEC.md §3.3`).
    private var lastDisconnectByUserId: [Data: Date] = [:]
    /// Frame `msg_id`s already seen as eligible on the last connection to `user_id`,
    /// used to detect when a *new* frame becomes eligible and bypass the 10 s cooldown.
    private var lastSeenEligibleMsgIdsByUserId: [Data: Set<Data>] = [:]
    /// Explicit cooldown bypass set triggered by `notifyNewEligibleFrame(for:)`.
    private var cooldownBypassUserIds: Set<Data> = []
    /// Short retry backoff for unknown peripherals whose `IDENTITY` could not be read.
    private var lastAttemptByUnknownPeripheralId: [UUID: Date] = [:]
    /// PAIR-ACK (field bug fe31fd99 / 362c3875): peers we must hand a queued frame to *now*, with a deadline.
    /// The `FRIEND_ACK` case is the one that matters: 30 s TTL, and the responder usually has **no** identified
    /// peripheral for the initiator, so `notifyNewEligibleFrame(for:)` alone connects nowhere.
    private var urgentDeliveryUntilByUserId: [Data: Date] = [:]
    /// PAIR-ACK-STALE-BOND: which urgent windows belong to a pairing frame (FRIEND_ACK / RECEIPT). Only those may
    /// shorten the stale-bond backoff; the DEBUG RANGE carrier's window must not spend radio on broken bonds.
    private var urgentDeliveryIsPairingByUserId: [Data: Bool] = [:]
    private var staleBondRetryAttemptsByPeripheralId: [UUID: Int] = [:]
    /// Review nit 1: one scheduled early-retry wake-up per peripheral (`StaleBondRetryScheduler` decides whether one
    /// is worth booking). Cancelled on stop, on a successful connect, and when the friend is removed.
    private var staleBondRetryWorkItemsByPeripheralId: [UUID: DispatchWorkItem] = [:]
    #if DEBUG
    /// 42c15e2f (DEBUG only): obstacle filter peer IDs for 3-phone 1–2 hop relay QA (mirrors Android `setDemoBlockedPeer`).
    private let demoBlockedLock = NSLock()
    private var demoBlockedPeerIds: Set<Data> = []
    #endif
    /// Last urgent `IDENTITY`-connect attempt (global rate limit for the urgent window).
    private var lastUrgentUnknownConnectAt: Date = .distantPast
    /// Extended 60 s backoff for peripherals failing with `CBError.Code.peerRemovedPairingInformation` (code 14).
    private var pairingErrorBackoffUntilByPeripheralId: [UUID: Date] = [:]
    /// Peripherals currently flagged with a stale OS Bluetooth bond (`CBError 14`).
    private var staleBondPeripheralIds: Set<UUID> = []
    /// Known `user_id` associated with each stale-bonded peripheral (when identified).
    private var staleBondPeerIdsByPeripheralId: [UUID: Data] = [:]
    /// Per-peripheral connect watchdog timers (`bleQueue`-only; prevents permanent `activeSessions` leaks).
    private var connectWatchdogsByPeripheralId: [UUID: DispatchWorkItem] = [:]
    /// Coalesces one-shot post-disconnect re-drain triggers per `user_id` (`bleQueue`-only).
    private var scheduledRedrainUserIds: Set<Data> = []
    /// Per-peripheral throttle timestamp for `peer_seen` LOG-v1 events (max 1 Hz per peer).
    private var lastPeerSeenLogByPeripheralId: [UUID: Date] = [:]
    /// Last advert seen per peripheral handle (BUGHUNT-1 F2): the staleness clock for the prune below.
    private var lastAdvertByPeripheralId: [UUID: Date] = [:]
    /// Throttles `pruneStalePeripheralState` so it runs at most every `peripheralStatePruneIntervalSec`.
    private var lastPeripheralStatePruneAt: Date = .distantPast

    #if DEBUG
    // UWB-FIND-TOKEN: carriers waiting for a link to `user_id` (`bleQueue`-only). Bounded on purpose — a token
    // exchange is two carriers, and a queue that grew here would be a leak on a busy festival radar.
    private var debugRangeCarriersByUserId: [Data: [Data]] = [:]
    private static let debugRangeCarrierQueueLimit = 4
    internal private(set) var debugRangeCarriersReceived = 0
    internal private(set) var debugRangeCarriersSent = 0
    #endif

    // MARK: TE-1 relay policy state (`bleQueue`-only)

    /// Local relay policy (`RelayPolicy.baseline` unless the TE-1 flag is on). Only the connection rules live here;
    /// the queue rules are in `RelayEngine`.
    private var relayPolicy: RelayPolicy = .baseline
    /// Last advert time per LinkUp peripheral, for the 60 s density window.
    private var linkUpLastSeenByPeripheralId: [UUID: Date] = [:]
    private var linkUpDensity: Int = 0
    private var lastDensityPublishAt: Date = .distantPast
    /// Identity-throttle clock: last unknown-peripheral (IDENTITY read) connect attempt.
    private var lastUnknownConnectAt: Date = .distantPast
    private var rankedPassScheduled: Bool = false
    private var transportCounters = RelayTransportCounters()

    // Injectable timing & transport hooks for deterministic XCTests (`bleQueue`-only, nil in production).
    internal var connectWatchdogTimeoutSeconds: TimeInterval = LinkUpBLEManager.connectWatchdogSeconds
    internal var postDisconnectRedrainDelay: TimeInterval = LinkUpBLEManager.postDisconnectRedrainDelaySeconds
    internal var testConnectOverride: ((_ peripheralId: UUID, _ peerId: Data?) -> Void)?
    internal var testCancelConnectOverride: ((_ peripheralId: UUID) -> Void)?

    // MARK: - Session Types

    private struct OutboundFrameTask {
        let msgId: Data
        let type: String?
        let hop: Int?
        let srcId: Data?
        let dstId: Data?
        let chunks: [Data]
        var nextChunkIndex: Int = 0
        /// UWB-FIND-TOKEN (DEBUG only): an opaque `RANGE` carrier, not a `LinkUpFrame`. It is written on the same
        /// `INBOX` path but never reported as `sent_to`, never logged as a relay frame, and never relayed.
        var isDebugCarrier: Bool = false
    }

    private final class OutboundSession {
        let peripheralId: UUID
        let peripheral: CBPeripheral?
        var identity: PeerIdentity?
        var identityCharacteristic: CBCharacteristic?
        var inboxCharacteristic: CBCharacteristic?
        var writeSize: Int = LinkUpBLEManager.minWriteSizeBytes
        var pendingFrames: [OutboundFrameTask] = []
        var isWriting: Bool = false
        var loggedConnect: Bool = false
        // LOG-v1 relay counters (gatt_disconnect purpose / outcome / frames_tx / dur_ms).
        let startedAt = Date()
        let readsIdentity: Bool
        var framesTx: Int = 0
        /// TE-1: this session uses the exploration slot (a below-floor peer).
        var isExploration: Bool = false

        init(peripheralId: UUID, peripheral: CBPeripheral?, identity: PeerIdentity?) {
            self.peripheralId = peripheralId
            self.peripheral = peripheral
            self.identity = identity
            self.readsIdentity = identity == nil
        }

        /// `identity`, `data` or `identity+data` (LOG-v1 relay-counters addendum).
        var purpose: String {
            if readsIdentity { return framesTx > 0 ? "identity+data" : "identity" }
            return "data"
        }

        /// True if the link went away with a frame partly written.
        var hasPartialFrame: Bool {
            guard let first = pendingFrames.first else { return false }
            return first.nextChunkIndex > 0
        }


        convenience init(peripheral: CBPeripheral, identity: PeerIdentity?) {
            self.init(peripheralId: peripheral.identifier, peripheral: peripheral, identity: identity)
        }
    }

    // MARK: - Initialization

    public init(localIdentity: PeerIdentity, eventLogger: EventLogger? = nil) {
        self.localIdentity = localIdentity
        self.localIdentityData = IdentityCodec.encode(localIdentity)
        self.eventLogger = eventLogger
        super.init()
        // NOTIF-1: the CoreBluetooth managers are created lazily in `start()`. Creating them shows the system
        // Bluetooth prompt, which must come after username onboarding and the notifications step.
    }

    /// LOW-9: state-restoration identifiers. With the `bluetooth-central` / `bluetooth-peripheral` background
    /// modes, iOS relaunches LinkUp in the background for a BLE event after it terminated the app for memory,
    /// as long as the managers are recreated with the same identifiers at launch. A force-quit app is not
    /// relaunched (Apple limitation).
    public static let centralRestoreIdentifier = "org.linkup.app.central"
    public static let peripheralRestoreIdentifier = "org.linkup.app.peripheral"

    /// Creates the CoreBluetooth managers on first use (shows the Bluetooth permission prompt once).
    private func ensureManagers() {
        if centralManager == nil {
            centralManager = CBCentralManager(
                delegate: self,
                queue: bleQueue,
                options: [
                    CBCentralManagerOptionShowPowerAlertKey: true,
                    CBCentralManagerOptionRestoreIdentifierKey: Self.centralRestoreIdentifier,
                ]
            )
        }
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(
                delegate: self,
                queue: bleQueue,
                options: [
                    CBPeripheralManagerOptionShowPowerAlertKey: true,
                    CBPeripheralManagerOptionRestoreIdentifierKey: Self.peripheralRestoreIdentifier,
                ]
            )
        }
    }

    // MARK: - Public Control API

    /// Starts both GATT peripheral advertising and central scanning (foreground-only per `SPEC.md §3.1`).
    public func start() {
        ensureManagers()
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.log("BLE transport start requested")
            self.ensurePeripheralRunning()
            self.ensureCentralScanning()
        }
    }

    /// Stops advertising, stops scanning, and disconnects all active outbound connections.
    public func stop() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false

            if self.peripheralManager?.isAdvertising == true {
                self.peripheralManager?.stopAdvertising()
            }
            if self.centralManager?.isScanning == true {
                self.centralManager?.stopScan()
            }
            for workItem in self.connectWatchdogsByPeripheralId.values {
                workItem.cancel()
            }
            self.connectWatchdogsByPeripheralId.removeAll()
            // Review nit 1: a stopped transport retries nothing. The wake-up also re-checks `isRunning` at fire
            // time, but cancelling here is what keeps a stop (radar closed, friend change) from leaving a timer
            // pinned to the queue for up to `urgentStaleBondRetryInterval`.
            self.cancelAllStaleBondRetryWakeUps()
            self.scheduledRedrainUserIds.removeAll()
            for session in self.activeSessions.values {
                if let peripheral = session.peripheral {
                    self.centralManager?.cancelPeripheralConnection(peripheral)
                }
            }
            self.activeSessions.removeAll()
            // BUGHUNT-1 F3: a stopped transport has no live links, so no half-reassembled frame can ever
            // complete. Keeping them would let a later reconnect's chunk at the same `frame_seq` mix with them.
            self.chunkReassembler.removeAll()
            self.centralPeerBinder.removeAll()
            self.publishState(isScanning: false, isAdvertising: false, connectedCount: 0)
            self.log("BLE transport stopped")
        }
    }

    /// Updates the local `IDENTITY` characteristic payload served to connecting peers.
    public func updateLocalIdentity(_ identity: PeerIdentity) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.localIdentity = identity
            self.localIdentityData = IdentityCodec.encode(identity)
            self.log("Updated local IDENTITY (\(self.localIdentityData.count) B)")
        }
    }

    /// Switches between foreground passive crowd scanning (`withServices: nil`, default) and
    /// background LinkUp-only scanning (`withServices: [BLEConstants.serviceUUID]`).
    public func setBackgroundScanMode(_ isBackground: Bool) {
        bleQueue.async { [weak self] in
            guard let self, self.isBackgroundScanMode != isBackground else { return }
            self.isBackgroundScanMode = isBackground
            if self.isRunning, self.centralManager?.state == .poweredOn {
                self.centralManager?.stopScan()
                self.ensureCentralScanning()
            }
        }
    }

    /// Backwards-compatible wrapper for `setBackgroundScanMode(_:)`.
    public func setPassiveCrowdScanEnabled(_ enabled: Bool) {
        setBackgroundScanMode(!enabled)
    }

    /// Signals that a new outbound frame has been enqueued (for a specific `peerUserId`, or `nil` for
    /// relay/broadcast frames), allowing immediate reconnect by bypassing the 10 s cooldown (`SPEC.md §3.3`).
    public func notifyNewEligibleFrame(for peerUserId: Data? = nil) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let userId = peerUserId {
                self.cooldownBypassUserIds.insert(userId)
                self.tryConnectKnownPeerIfNeeded(userId: userId)
            } else {
                for userId in self.latestPeripheralIdByUserId.keys {
                    self.cooldownBypassUserIds.insert(userId)
                    self.tryConnectKnownPeerIfNeeded(userId: userId)
                }
            }
        }
    }

    /// PAIR-ACK: the transport facts that decide whether a queued one-shot frame (a `FRIEND_ACK`) can leave
    /// right now. Logged on `pairing_ack_queued`, so the next field log says *why* an ACK had no path:
    /// never-saw-the-peer (`hasIdentifiedLink == false`), backgrounded/throttled scan, or no free slot.
    public struct PairingDeliveryContext: Equatable, Sendable {
        /// An `IDENTITY`-identified peripheral exists for the peer: the ordinary delivery path works.
        public let hasIdentifiedLink: Bool
        public let isTransportRunning: Bool
        public let isBackgroundScanMode: Bool
        /// Outbound GATT sessions in flight (`SPEC.md §3.3` cap: `LinkUpBLEManager.maxConcurrentConnections`).
        public let activeSessions: Int
        public var freeSlots: Int { max(0, LinkUpBLEManager.maxConcurrentConnections - activeSessions) }

        public init(
            hasIdentifiedLink: Bool,
            isTransportRunning: Bool,
            isBackgroundScanMode: Bool,
            activeSessions: Int
        ) {
            self.hasIdentifiedLink = hasIdentifiedLink
            self.isTransportRunning = isTransportRunning
            self.isBackgroundScanMode = isBackgroundScanMode
            self.activeSessions = activeSessions
        }
    }

    /// PAIR-ACK (field bug fe31fd99 / 362c3875): called by `AppState` right after it queues a `FRIEND_ACK`
    /// for `peerUserId`.
    ///
    /// When a peripheral for that peer is already `IDENTITY`-identified (the ordinary path, and the case that
    /// worked in the field) a known-peer connect starts immediately. When it is **not** — the failing case —
    /// the scan is restarted so a fresh advert arrives now instead of waiting for an idle/backgrounded scan, and
    /// for `windowSeconds` (the ACK's 30 s TTL) `beginUnknownPeripheralConnect` relaxes the 5 s unknown-peer
    /// backoff and the crowd identity throttle to `urgentDeliveryRetryInterval`, so the next advert can become an
    /// `IDENTITY` connect that finds the peer and drains the ACK over the ordinary responder-as-central write
    /// path (`SPEC.md §3`: "the sender is always the central"). The window ends when the peer's queue is drained
    /// or the deadline passes.
    ///
    /// Synchronous on purpose: the caller logs the returned context, and nothing on `bleQueue` blocks on main.
    @discardableResult
    public func requestUrgentDelivery(
        for peerUserId: Data,
        windowSeconds: TimeInterval = 30,
        isPairing: Bool = true
    ) -> PairingDeliveryContext {
        bleQueue.sync {
            requestUrgentDeliveryOnQueue(for: peerUserId, windowSeconds: windowSeconds, isPairing: isPairing)
        }
    }

    /// The `bleQueue` half of `requestUrgentDelivery`, for callers that are already on the queue (the DEBUG
    /// RANGE carrier queue), where `bleQueue.sync` would deadlock.
    @discardableResult
    private func requestUrgentDeliveryOnQueue(for peerUserId: Data,
                                              windowSeconds: TimeInterval,
                                              isPairing: Bool = true) -> PairingDeliveryContext {
        let now = Date()
        pruneUrgentDeliveries(now: now)
        urgentDeliveryUntilByUserId[peerUserId] = now.addingTimeInterval(windowSeconds)
        urgentDeliveryIsPairingByUserId[peerUserId] = isPairing
        // `SPEC.md §3.3`: an immediate reconnect is allowed because a new frame became eligible.
        cooldownBypassUserIds.insert(peerUserId)
        let hasLink = latestPeripheralIdByUserId[peerUserId] != nil
        if hasLink {
            tryConnectKnownPeerIfNeeded(userId: peerUserId)
        } else {
            restartScanForUrgentDelivery()
        }
        return PairingDeliveryContext(
            hasIdentifiedLink: hasLink,
            isTransportRunning: isRunning,
            isBackgroundScanMode: isBackgroundScanMode,
            activeSessions: activeSessions.count
        )
    }

    private func pruneUrgentDeliveries(now: Date = Date()) {
        urgentDeliveryUntilByUserId = urgentDeliveryUntilByUserId.filter { now < $0.value }
        urgentDeliveryIsPairingByUserId = urgentDeliveryIsPairingByUserId.filter { urgentDeliveryUntilByUserId[$0.key] != nil }
    }

    private func hasUrgentDelivery(now: Date = Date()) -> Bool {
        pruneUrgentDeliveries(now: now)
        return !urgentDeliveryUntilByUserId.isEmpty
    }

    /// Drops every urgent window for `peerUserId` (its queue is drained) and the scan restart is no longer
    /// needed. Called on `bleQueue`.
    private func clearUrgentDelivery(for peerUserId: Data) {
        urgentDeliveryUntilByUserId.removeValue(forKey: peerUserId)
    }

    /// Stops and restarts scanning so the peer's advert is reported again right away (background scans are
    /// low-duty-cycle and may not repeat a peripheral for a while).
    private func restartScanForUrgentDelivery() {
        guard isRunning, centralManager?.state == .poweredOn else { return }
        centralManager?.stopScan()
        ensureCentralScanning()
    }

    #if DEBUG
    /// 42c15e2f (DEBUG only): blocks/unblocks direct RX and outbound BLE transfers for a peer `user_id`
    /// so 1–2 hop relay and dedup/TTL paths can be verified on a 3-phone table (mirrors Android `setDemoBlockedPeer`).
    public func setDemoBlockedPeer(_ id: Data, _ blocked: Bool) {
        demoBlockedLock.lock()
        if blocked {
            demoBlockedPeerIds.insert(id)
        } else {
            demoBlockedPeerIds.remove(id)
        }
        demoBlockedLock.unlock()
    }

    /// UWB-FIND-TOKEN (DEBUG only): one reassembled `RANGE` carrier arrived on the `INBOX` path, with the paired
    /// `user_id` behind that link when the `IDENTITY` read already completed (nil otherwise — an unidentified peer
    /// can never be authenticated, so the exchange refuses it). Invoked on `bleQueue`.
    public var onDebugRangeCarrier: ((_ carrier: Data, _ peerUserId: Data?) -> Void)?

    /// UWB-FIND-TOKEN (DEBUG only): queues one opaque `RANGE` carrier for `peerUserId` on the existing `INBOX`
    /// write path and asks the transport to open (or reuse) a link to that peer.
    ///
    /// Returns `false` when the radio is not running, so the caller refuses the exchange (`noTransport`) instead of
    /// silently waiting for a link that will never come. Nothing here is compiled in a Release build.
    @discardableResult
    public func sendDebugRangeCarrier(_ carrier: Data, to peerUserId: Data) -> Bool {
        bleQueue.sync {
            guard isRunning, carrier.count <= Self.maxFrameBytes, !carrier.isEmpty else { return false }
            var queue = debugRangeCarriersByUserId[peerUserId] ?? []
            queue.append(carrier)
            if queue.count > Self.debugRangeCarrierQueueLimit {
                queue.removeFirst(queue.count - Self.debugRangeCarrierQueueLimit)
            }
            debugRangeCarriersByUserId[peerUserId] = queue
            // A carrier is a reason to hold a link: reuse one, or let the urgent path relax the scan/connect gates
            // so the next advert from the peer becomes a connection immediately.
            requestUrgentDeliveryOnQueue(for: peerUserId, windowSeconds: 15, isPairing: false)
            log("Queued a debug RANGE carrier \(carrier.count) B for a paired peer")
            return true
        }
    }

    /// Drains every queued carrier for `userId` (`bleQueue`-only, called by the outbound drain).
    private func takeDebugRangeCarriers(for userId: Data) -> [Data] {
        defer { debugRangeCarriersByUserId[userId] = nil }
        return debugRangeCarriersByUserId[userId] ?? []
    }

    public func isDemoBlockedPeer(_ id: Data) -> Bool {
        demoBlockedLock.lock()
        defer { demoBlockedLock.unlock() }
        return demoBlockedPeerIds.contains(id)
    }

    public var demoBlockedPeers: Set<Data> {
        demoBlockedLock.lock()
        defer { demoBlockedLock.unlock() }
        return demoBlockedPeerIds
    }
    #endif

    /// Triggers a pass over known peers to deliver any eligible frames.
    public func triggerTransferCheck() {
        bleQueue.async { [weak self] in
            guard let self,
                  self.isRunning,
                  (self.testConnectOverride != nil || self.centralManager?.state == .poweredOn)
            else { return }
            for userId in self.latestPeripheralIdByUserId.keys {
                self.tryConnectKnownPeerIfNeeded(userId: userId)
            }
        }
    }

    /// Re-reads the current CoreBluetooth central manager state on `bleQueue` and publishes
    /// any change on the main queue (safe to call on foreground return or before `start()`).
    public func refreshRadioState() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            let state = central.state
            DispatchQueue.main.async { [weak self] in
                guard let self, self.centralState != state else { return }
                self.centralState = state
            }
        }
    }

    /// TE-1: installs the local relay policy's connection rules (ranking, RSSI floor, exploration, identity throttle).
    public func setRelayPolicy(_ policy: RelayPolicy) {
        bleQueue.async { [weak self] in
            self?.relayPolicy = policy
        }
    }

    /// Snapshot of the cumulative connection counters for `relay_stats` (call off `bleQueue`).
    public func relayTransportCountersSnapshot() -> RelayTransportCounters {
        bleQueue.sync {
            var counters = transportCounters
            // Count from the 60 s window now, so relay_stats stays fresh even when no advert arrives.
            let now = Date()
            counters.density = linkUpLastSeenByPeripheralId.values.filter {
                now.timeIntervalSince($0) <= Self.densityWindowSeconds
            }.count
            return counters
        }
    }

    // MARK: - Peripheral Role Setup & Delegate (§3.1, §3.2, §4)

    private func ensurePeripheralRunning() {
        guard isRunning, peripheralManager?.state == .poweredOn else { return }

        if !serviceAdded {
            let identityChar = CBMutableCharacteristic(
                type: BLEConstants.identityCharacteristicUUID,
                properties: [.read],
                value: nil,
                permissions: [.readable]
            )
            let inboxChar = CBMutableCharacteristic(
                type: BLEConstants.inboxCharacteristicUUID,
                properties: [.write],
                value: nil,
                permissions: [.writeable]
            )
            let service = CBMutableService(type: BLEConstants.serviceUUID, primary: true)
            service.characteristics = [identityChar, inboxChar]
            peripheralManager?.removeAllServices()
            peripheralManager?.add(service)
        } else if peripheralManager?.isAdvertising != true {
            startAdvertisingLinkUpService()
        }
    }

    private func startAdvertisingLinkUpService() {
        guard isRunning, peripheralManager?.state == .poweredOn else { return }
        // SPEC.md §3.1: primary advertisement contains only the 128-bit LINKUP service UUID.
        peripheralManager?.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [BLEConstants.serviceUUID]
        ])
    }

    /// LOW-9: called before `peripheralManagerDidUpdateState` after a background relaunch. The GATT service is
    /// re-added from scratch in `ensurePeripheralRunning` (it removes all services first), so nothing to adopt.
    public func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = (dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService])?.count ?? 0
        serviceAdded = false
        log("Peripheral manager restored by iOS (\(services) services)")
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let state = peripheral.state
        DispatchQueue.main.async { [weak self] in
            self?.peripheralState = state
        }
        log("Peripheral manager state: \(state.rawValue)")

        if state == .poweredOn {
            ensurePeripheralRunning()
        } else {
            serviceAdded = false
            publishState(isAdvertising: false)
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            log("Failed to add LINKUP GATT service: \(error.localizedDescription)")
            return
        }
        serviceAdded = true
        log("Added LINKUP GATT service")
        startAdvertisingLinkUpService()
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            log("Failed to start advertising: \(error.localizedDescription)")
            publishState(isAdvertising: false)
            return
        }
        publishState(isAdvertising: true)
        eventLogger?.logAdvStart()
        log("Started advertising LINKUP service")
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == BLEConstants.identityCharacteristicUUID else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }

        // SPEC.md §3.2: honour ATT Read Blob offset for IDENTITY values > 20 B at MTU 23.
        let data = localIdentityData
        guard request.offset <= data.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }

        request.value = data.subdata(in: request.offset..<data.count)
        peripheral.respond(to: request, withResult: .success)
    }

    /// BUGHUNT-1 F3: drop a central's half-reassembled frame as soon as its link goes away.
    ///
    /// `ChunkReassembler` used to hear about a disconnect only from a test: an abandoned assembly then sat in
    /// `inFlight` until the 10 s timeout, and a reconnect from the same central starting again at `frame_seq 0`
    /// could append its chunks to the stale partial (a mixed frame is then rejected by the §5 length check, so it
    /// is wasted radio time, not a hole — but it is also one more way for `inFlight` to grow).
    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        chunkReassembler.handleDisconnect(connectionId: central.identifier.uuidString)
        log("Central \(central.identifier.uuidString.prefix(8)) left; dropped its partial frames")
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let firstRequest = requests.first else { return }

        let now = Date()
        chunkReassembler.pruneExpired(now: now)

        for request in requests {
            guard request.characteristic.uuid == BLEConstants.inboxCharacteristicUUID else {
                peripheral.respond(to: firstRequest, withResult: .attributeNotFound)
                return
            }
            guard let chunk = request.value else {
                continue
            }
            let centralId = request.central.identifier
            if let completeFrame = chunkReassembler.ingest(chunk: chunk, from: centralId, now: now) {
                if completeFrame.count <= Self.maxFrameBytes {
                    #if DEBUG
                    // UWB-FIND-TOKEN: a `RANGE` (0x08) token carrier is not a `LinkUpFrame` — no `dst_id`, no hop
                    // trace, no relay, no dedup. It leaves the ordinary path here, before any frame decoding, and a
                    // Release build compiles none of this: `0x08` stays "Other → drop" (docs/SPEC.md §5.1).
                    if UWBRangeCarrier.looksLikeCarrier(completeFrame) {
                        let peerUserId = writerUserId(centralId)
                        debugRangeCarriersReceived += 1
                        if let peerUserId {
                            log("Debug RANGE carrier \(completeFrame.count) B (peer known: true)")
                            onDebugRangeCarrier?(completeFrame, peerUserId)
                        } else {
                            // RANGE-CARRIER-RX-PEER: not refused - parked until this central writes a frame
                            // that names it (hop 0), then delivered with the right peer.
                            let parkedCount = centralPeerBinder.park(carrier: completeFrame, centralId: centralId, now: now)
                            log("Debug RANGE carrier \(completeFrame.count) B parked (peer unknown yet, \(parkedCount) waiting)")
                        }
                        continue
                    }
                    #endif
                    let decoded = try? LinkUpFrame.decode(completeFrame)
                    let peerId = writerUserId(centralId)
                    eventLogger?.logRxFrame(
                        byteCount: completeFrame.count,
                        frame: decoded,
                        peerId: peerId
                    )
                    log("Reassembled \(completeFrame.count) B frame from central \(centralId.uuidString.prefix(8))")
                    onFrameReceived?(completeFrame, centralId)
                } else {
                    eventLogger?.logDrop(
                        reason: DropReason.oversized.rawValue,
                        frame: nil,
                        peerId: writerUserId(centralId)
                    )
                    log("Dropped oversized reassembled frame (\(completeFrame.count) B)")
                }
            }
        }

        // CoreBluetooth requires responding once to the first request in the batch.
        peripheral.respond(to: firstRequest, withResult: .success)
    }

    /// RANGE-CARRIER-RX-PEER: `AppState` authenticated a frame that `centralId` wrote (a `LOC` opened with paired
    /// friend `userId`'s key). Only this call ever binds a central; carriers parked for it are delivered now.
    public func bindVerifiedWriter(centralId: UUID, userId: Data, hopCount: UInt8) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let released = self.centralPeerBinder.learnVerified(
                centralId: centralId,
                hopCount: hopCount,
                srcId: userId,
                now: Date()
            )
            #if DEBUG
            if !released.isEmpty {
                self.log("Debug RANGE carrier x\(released.count) released (writer verified)")
                for carrier in released { self.onDebugRangeCarrier?(carrier, userId) }
            }
            #else
            _ = released
            #endif
        }
    }

    /// RANGE-CARRIER-RX-PEER: the friend was removed; no central keeps naming them.
    ///
    /// PAIR-ACK-STALE-BOND (review nit 1): also drops any scheduled early retry aimed at that friend, so a removed
    /// friend cannot be woken back onto the radio by a timer that was booked before the removal.
    public func forgetWriterBinding(userId: Data) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.centralPeerBinder.forget(userId: userId)
            for (peripheralId, peer) in self.staleBondPeerIdsByPeripheralId where peer == userId {
                self.cancelStaleBondRetryWakeUp(peripheralId: peripheralId)
            }
            for (peripheralId, peer) in self.identityByPeripheralId where peer.userId == userId {
                self.cancelStaleBondRetryWakeUp(peripheralId: peripheralId)
            }
        }
    }

    /// The `user_id` of the central that wrote to our inbox: the peripheral-role map first (same UUID only when
    /// CoreBluetooth happens to reuse it), then the binding learned from that central's verified hop-0 frames.
    private func writerUserId(_ centralId: UUID) -> Data? {
        identityByPeripheralId[centralId]?.userId ?? centralPeerBinder.userId(for: centralId)
    }

    // MARK: - Central Role Setup & Delegate (§3.2, §3.3, §6.2)

    private func ensureCentralScanning() {
        guard isRunning, centralManager?.state == .poweredOn else { return }
        // Foreground default uses `withServices: nil` so passive HLL observes all nearby BLE devices
        // (including non-LinkUp adverts); background mode filters on `LINKUP` per iOS CoreBluetooth rules.
        let serviceFilter: [CBUUID]? = isBackgroundScanMode ? [BLEConstants.serviceUUID] : nil
        centralManager?.scanForPeripherals(
            withServices: serviceFilter,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        publishState(isScanning: true)
        eventLogger?.logScanStart()
        log("Started central scan (backgroundMode=\(isBackgroundScanMode))")
    }

    /// LOW-9: called before `centralManagerDidUpdateState` after a background relaunch. Per-connection state
    /// (chunk queues, IDENTITY) did not survive, so restored connections are closed and peers are found again
    /// by the normal scan/connect path.
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for peripheral in restored where peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        log("Central manager restored by iOS (\(restored.count) peripherals)")
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        DispatchQueue.main.async { [weak self] in
            self?.centralState = state
        }
        log("Central manager state: \(state.rawValue)")

        if state == .poweredOn {
            ensureCentralScanning()
        } else {
            for workItem in connectWatchdogsByPeripheralId.values {
                workItem.cancel()
            }
            connectWatchdogsByPeripheralId.removeAll()
            scheduledRedrainUserIds.removeAll()
            activeSessions.removeAll()
            publishState(isScanning: false, connectedCount: 0)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let peripheralId = peripheral.identifier
        let rssiValue = RSSI.intValue

        // 1. Feed the passive crowd estimator with every BLE advert (including non-LinkUp devices), except
        //    fixed iBeacon / Eddystone infrastructure beacons, which are not people (CAL-3).
        if !AdvertClassifier.isInfrastructureBeacon(advertisementData: advertisementData) {
            onPassiveDeviceObserved?(peripheralId.uuidString, rssiValue)
            onPassiveBLEDevice?(peripheralId, rssiValue)
        }

        // 2. In foreground unfiltered scan mode, drop non-LinkUp peripherals immediately (never connect).
        if !isBackgroundScanMode {
            let advertisedUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
            let overflowUUIDs = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
            let isLinkUpPeer = advertisedUUIDs.contains(BLEConstants.serviceUUID)
                || overflowUUIDs.contains(BLEConstants.serviceUUID)
            guard isLinkUpPeer else {
                return
            }
        }

        // CoreBluetooth reports 127 when RSSI is unavailable.
        guard rssiValue != 127 else { return }

        // 3. Proceed with LinkUp peer discovery / RSSI / connect flow.
        peripheralsById[peripheralId] = peripheral
        latestRSSIByPeripheralId[peripheralId] = rssiValue

        let now = Date()
        lastAdvertByPeripheralId[peripheralId] = now
        pruneStalePeripheralState(now: now)
        updateLinkUpDensity(seen: peripheralId, now: now)
        let lastPeerLog = lastPeerSeenLogByPeripheralId[peripheralId]
        if lastPeerLog == nil || now.timeIntervalSince(lastPeerLog!) >= 1.0 {
            lastPeerSeenLogByPeripheralId[peripheralId] = now
            eventLogger?.logPeerSeen(peerId: identityByPeripheralId[peripheralId]?.userId, rssi: rssiValue)
        }

        if let identity = identityByPeripheralId[peripheralId] {
            latestPeripheralIdByUserId[identity.userId] = peripheralId
            onPeerRSSI?(identity, rssiValue, peripheralId)
            tryConnectKnownPeerIfNeeded(userId: identity.userId)
        } else {
            tryConnectUnknownPeripheral(peripheral)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let peripheralId = peripheral.identifier
        cancelConnectWatchdog(for: peripheralId)
        clearStaleBondBackoff(for: peripheralId)
        guard let session = activeSessions[peripheralId] else {
            central.cancelPeripheralConnection(peripheral)
            return
        }

        log("Connected to peripheral \(peripheralId.uuidString.prefix(8))")
        publishState(connectedCount: activeSessions.count)

        session.peripheral?.delegate = self
        session.peripheral?.discoverServices([BLEConstants.serviceUUID])
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let peripheralId = peripheral.identifier
        handleFailedOutboundConnect(for: peripheralId, error: error)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let peripheralId = peripheral.identifier
        handleOutboundDisconnect(for: peripheralId, error: error)
    }

    internal func handleFailedOutboundConnect(for peripheralId: UUID, error: Error?) {
        cancelConnectWatchdog(for: peripheralId)
        let session = activeSessions.removeValue(forKey: peripheralId)
        let userId = session?.identity?.userId
        if let userId {
            lastDisconnectByUserId[userId] = Date()
        } else {
            lastAttemptByUnknownPeripheralId[peripheralId] = Date()
        }
        publishState(connectedCount: activeSessions.count)
        let isStaleBond = handleDisconnectError(
            for: peripheralId,
            peerId: userId,
            error: error,
            defaultReason: "connect_failed",
            extra: disconnectDetail(session, outcome: "connect_failed")
        )
        scheduleRankedPass()
        if !isStaleBond {
            log("Failed to connect to \(peripheralId.uuidString.prefix(8)): \(error?.localizedDescription ?? "unknown")")
        }
    }

    internal func handleOutboundDisconnect(for peripheralId: UUID, error: Error?) {
        cancelConnectWatchdog(for: peripheralId)
        let session = activeSessions.removeValue(forKey: peripheralId)
        let userId = session?.identity?.userId
        if let userId {
            lastDisconnectByUserId[userId] = Date()
        } else {
            lastAttemptByUnknownPeripheralId[peripheralId] = Date()
        }
        publishState(connectedCount: activeSessions.count)
        let isStaleBond = handleDisconnectError(
            for: peripheralId,
            peerId: userId,
            error: error,
            defaultReason: "normal",
            extra: disconnectDetail(session, outcome: "ok")
        )
        scheduleRankedPass()
        if !isStaleBond {
            log("Disconnected from \(peripheralId.uuidString.prefix(8))\(error.map { " (\($0.localizedDescription))" } ?? "")")
            if let userId, shouldRedrainAfterDisconnect(userId: userId) {
                schedulePostDisconnectRedrain(for: userId)
            }
        }
    }

    // MARK: - CBPeripheralDelegate (§3.2, §3.3, §4, §6.2)

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == BLEConstants.serviceUUID })
        else {
            log("LINKUP service not found on \(peripheral.identifier.uuidString.prefix(8))")
            disconnect(peripheral)
            return
        }

        peripheral.discoverCharacteristics(
            [BLEConstants.identityCharacteristicUUID, BLEConstants.inboxCharacteristicUUID],
            for: service
        )
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil,
              let session = activeSessions[peripheral.identifier],
              let characteristics = service.characteristics
        else {
            disconnect(peripheral)
            return
        }

        session.identityCharacteristic = characteristics.first {
            $0.uuid == BLEConstants.identityCharacteristicUUID
        }
        session.inboxCharacteristic = characteristics.first {
            $0.uuid == BLEConstants.inboxCharacteristicUUID
        }

        // SPEC.md §3.3: MUST use `.withoutResponse` for chunk sizing (NEVER `.withResponse`).
        let negotiatedWriteSize = peripheral.maximumWriteValueLength(for: .withoutResponse)
        session.writeSize = max(Self.minWriteSizeBytes, min(Self.maxFrameBytes, negotiatedWriteSize))

        if session.identity == nil {
            guard let identityChar = session.identityCharacteristic else {
                log("Missing IDENTITY characteristic on \(peripheral.identifier.uuidString.prefix(8))")
                disconnect(peripheral)
                return
            }
            peripheral.readValue(for: identityChar)
        } else {
            if !session.loggedConnect {
                session.loggedConnect = true
                eventLogger?.logGattConnect(
                    peerId: session.identity?.userId,
                    mtu: session.writeSize + 3,
                    writeSize: session.writeSize
                )
            }
            startOutboundTransferOrDisconnect(for: session)
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == BLEConstants.identityCharacteristicUUID,
              let session = activeSessions[peripheral.identifier]
        else {
            return
        }

        guard error == nil,
              let data = characteristic.value,
              let identity = IdentityCodec.decode(data)
        else {
            log("Failed to decode IDENTITY from \(peripheral.identifier.uuidString.prefix(8))")
            lastAttemptByUnknownPeripheralId[peripheral.identifier] = Date()
            disconnect(peripheral)
            return
        }

        // Ignore our own identity if somehow discovered.
        guard identity.userId != localIdentity.userId else {
            disconnect(peripheral)
            return
        }

        identityByPeripheralId[peripheral.identifier] = identity
        latestPeripheralIdByUserId[identity.userId] = peripheral.identifier
        session.identity = identity

        let snapshot = Dictionary(
            identityByPeripheralId.values.map { ($0.userId, $0) },
            uniquingKeysWith: { _, newest in newest }
        )
        DispatchQueue.main.async { [weak self] in
            self?.knownPeers = snapshot
        }

        if let rssi = latestRSSIByPeripheralId[peripheral.identifier] {
            onPeerRSSI?(identity, rssi, peripheral.identifier)
        }

        if !session.loggedConnect {
            session.loggedConnect = true
            eventLogger?.logGattConnect(
                peerId: identity.userId,
                mtu: session.writeSize + 3,
                writeSize: session.writeSize
            )
        }

        log("Identified peer '\(identity.displayName)' (W=\(session.writeSize) B)")
        startOutboundTransferOrDisconnect(for: session)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == BLEConstants.inboxCharacteristicUUID,
              let session = activeSessions[peripheral.identifier],
              let identity = session.identity
        else {
            return
        }

        if let error {
            log("Chunk write failed for '\(identity.displayName)': \(error.localizedDescription)")
            session.isWriting = false
            // Do NOT mark `sent_to` on write failure.
            disconnect(peripheral)
            return
        }

        guard !session.pendingFrames.isEmpty else {
            session.isWriting = false
            startOutboundTransferOrDisconnect(for: session)
            return
        }

        session.pendingFrames[0].nextChunkIndex += 1

        if session.pendingFrames[0].nextChunkIndex >= session.pendingFrames[0].chunks.count {
            let completed = session.pendingFrames.removeFirst()
            if completed.isDebugCarrier {
                #if DEBUG
                // UWB-FIND-TOKEN: a carrier is not a relayed frame, so it earns no `sent_to` and no `tx_done`.
                debugRangeCarriersSent += 1
                log("Delivered a debug RANGE carrier to '\(identity.displayName)'")
                #endif
            } else {
                session.framesTx += 1
                transportCounters.txFrames += 1
                // SPEC.md §6.2: mark `sent_to` only when the write response for the frame's LAST chunk arrives.
                onFrameDeliveredToPeer?(completed.msgId, identity.userId)
                eventLogger?.logTxDone(
                    msgId: completed.msgId,
                    type: completed.type,
                    hop: completed.hop,
                    srcId: completed.srcId,
                    dstId: completed.dstId,
                    peerId: identity.userId,
                    extra: txDoneDetailProvider?(completed.msgId, identity.userId) ?? [:]
                )
                log("Delivered frame \(completed.msgId.prefix(4).map { String(format: "%02x", $0) }.joined()) to '\(identity.displayName)'")
            }
        }

        if !session.pendingFrames.isEmpty {
            writeNextChunk(for: session)
        } else {
            session.isWriting = false
            // Re-check once in case a new frame became eligible mid-transfer; otherwise disconnect (§3.3).
            startOutboundTransferOrDisconnect(for: session)
        }
    }

    // MARK: - Connection Policy & Chunk Sequencing (§3.3, §4, §6.2)

    private func tryConnectUnknownPeripheral(_ peripheral: CBPeripheral) {
        let peripheralId = peripheral.identifier
        guard beginUnknownPeripheralConnect(peripheralId: peripheralId, peripheral: peripheral) else {
            return
        }
        if let testConnectOverride {
            testConnectOverride(peripheralId, nil)
        } else {
            centralManager?.connect(peripheral, options: nil)
        }
    }

    /// Every `SPEC.md §3.3` gate for an `IDENTITY` connect to a still-unidentified peripheral. Returns `true`
    /// when the caller must start the connection (the session and its watchdog are already registered).
    ///
    /// Split out of `tryConnectUnknownPeripheral` so the PAIR-ACK path can be driven in tests: a `CBPeripheral`
    /// has no public initializer, so the policy half must not require one (`testConnectOverride` stands in for
    /// `centralManager.connect`).
    ///
    /// PAIR-ACK (field bug): while a delivery is urgent, the per-peripheral 5 s backoff and the crowd identity
    /// throttle are replaced by `urgentDeliveryRetryInterval`. That is the whole bug: the ACK expires after 30 s
    /// but the first `IDENTITY` connect to the initiator was gated behind them, so nothing was ever tried.
    @discardableResult
    internal func beginUnknownPeripheralConnect(
        peripheralId: UUID,
        peripheral: CBPeripheral? = nil,
        now: Date = Date()
    ) -> Bool {
        guard isRunning,
              (testConnectOverride != nil || centralManager?.state == .poweredOn),
              activeSessions[peripheralId] == nil,
              activeSessions.count < Self.maxConcurrentConnections
        else {
            return false
        }

        if isStaleBondBlockingConnect(peripheralId: peripheralId, now: now) {
            // Review nit 1: inside a pairing window the refusal is temporary - book the wake-up that makes the
            // retry happen at failedAt + urgentStaleBondRetryInterval instead of leaving it to the next advert.
            scheduleStaleBondRetryWakeUp(peripheralId: peripheralId, peerUserId: staleBondPeerIdsByPeripheralId[peripheralId], now: now)
            return false
        }

        if hasUrgentDelivery(now: now) {
            if now.timeIntervalSince(lastAttemptByUnknownPeripheralId[peripheralId] ?? .distantPast)
                < Self.urgentDeliveryRetryInterval {
                return false
            }
            if now.timeIntervalSince(lastUrgentUnknownConnectAt) < Self.urgentDeliveryRetryInterval {
                return false
            }
            lastUrgentUnknownConnectAt = now
        } else {
            if let lastAttempt = lastAttemptByUnknownPeripheralId[peripheralId] {
                // BUGHUNT-1 F8: a negative elapsed time (wall clock moved back) is not a backoff.
                let sinceAttempt = now.timeIntervalSince(lastAttempt)
                if sinceAttempt >= 0, sinceAttempt < Self.unknownPeerRetryBackoffSeconds {
                    return false
                }
            }

            // TE-1 §4.6 (separate flag, default off): in a dense crowd, at most one IDENTITY-read connect per interval.
            if let throttle = relayPolicy.identityThrottle,
               linkUpDensity >= throttle.density,
               now.timeIntervalSince(lastUnknownConnectAt) < throttle.minIntervalSec {
                return false
            }
            lastUnknownConnectAt = now
        }

        noteStaleBondRetryIfAny(peripheralId: peripheralId, now: now)
        let session = OutboundSession(peripheralId: peripheralId, peripheral: peripheral, identity: nil)
        activeSessions[peripheralId] = session
        countConnectAttempt(session)
        scheduleConnectWatchdog(for: peripheralId)
        return true
    }

    /// A known peer that passes every §3.3 gate (running, not connected, a free slot, eligible frames, cooldown,
    /// stale-bond backoff) and could be connected now.
    private struct KnownPeerCandidate {
        let userId: Data
        let peripheralId: UUID
        let peripheral: CBPeripheral?
        let eligibleCount: Int
        let hasDirectFrame: Bool
        let rssi: Int
    }

    private func evaluateKnownPeer(userId: Data) -> KnownPeerCandidate? {
        #if DEBUG
        if isDemoBlockedPeer(userId) {
            log("Demo obstacle active -> skipping transfer to \(userId.hexString.prefix(8))")
            return nil
        }
        #endif
        guard isRunning,
              (testConnectOverride != nil || centralManager?.state == .poweredOn),
              let peripheralId = latestPeripheralIdByUserId[userId]
        else {
            return nil
        }
        let peripheral = peripheralsById[peripheralId]
        guard testConnectOverride != nil || peripheral != nil else {
            return nil
        }

        // Already connected or connecting to this peer.
        if activeSessions[peripheralId] != nil {
            return nil
        }

        // Enforce max 4 simultaneous outbound connections (§3.3).
        guard activeSessions.count < Self.maxConcurrentConnections else {
            return nil
        }

        let eligibleFrames = eligibleFramesProvider?(userId) ?? []
        guard !eligibleFrames.isEmpty else {
            return nil
        }

        let eligibleIds = Set(eligibleFrames.map(\.msgId))
        let previousIds = lastSeenEligibleMsgIdsByUserId[userId] ?? []
        let hasNewEligibleFrame = !eligibleIds.isSubset(of: previousIds) || cooldownBypassUserIds.contains(userId)

        // SPEC.md §3.3: MUST NOT reconnect to the same peer for 10 s unless a new frame becomes eligible.
        // BUGHUNT-1 F8: the cooldown only applies to an elapsed time it can actually trust. `Date` is the wall
        // clock, so after an NTP correction (or the user changing the date) that moves the clock back,
        // `timeIntervalSince` is negative and a plain `< 10` comparison keeps the cooldown "unexpired" until the
        // clock catches up — every queued frame for that peer stuck behind it. A negative elapsed time is not a
        // cooldown, it is a broken measurement, so the reconnect is allowed.
        let sinceDisconnect = lastDisconnectByUserId[userId].map { Date().timeIntervalSince($0) }
        if let sinceDisconnect, sinceDisconnect >= 0, sinceDisconnect < Self.peerCooldownSeconds,
           !hasNewEligibleFrame {
            return nil
        }

        // Respect 60 s stale-bond backoff even when new frames are eligible (shortened only while urgent).
        if isStaleBondBlockingConnect(peripheralId: peripheralId, now: Date()) {
            return nil
        }

        return KnownPeerCandidate(
            userId: userId,
            peripheralId: peripheralId,
            peripheral: peripheral,
            eligibleCount: eligibleFrames.count,
            hasDirectFrame: eligibleFrames.contains { $0.dstId == userId },
            rssi: latestRSSIByPeripheralId[peripheralId] ?? Int.min
        )
    }

    private func tryConnectKnownPeerIfNeeded(userId: Data) {
        guard let candidate = evaluateKnownPeer(userId: userId) else {
            return
        }
        guard relayPolicy.rankConnections else {
            startKnownPeerSession(candidate, exploration: false)
            return
        }

        // TE-1 §4.5 connection ranking. A peer we hold a frame for (dst) connects at once. Others:
        // - below the RSSI floor only through the exploration slot;
        // - the last free slot goes to the best-ranked candidate (ranked pass), not the first advert to arrive.
        if candidate.hasDirectFrame {
            startKnownPeerSession(candidate, exploration: false)
            return
        }
        if candidate.rssi < relayPolicy.rssiFloorDbm {
            let exploring = activeSessions.values.filter(\.isExploration).count
            if exploring < relayPolicy.explorationSlots {
                startKnownPeerSession(candidate, exploration: true)
            }
            return
        }
        if Self.maxConcurrentConnections - activeSessions.count <= 1 {
            scheduleRankedPass()
            return
        }
        startKnownPeerSession(candidate, exploration: false)
    }

    /// RC-3: Do NOT consume `cooldownBypassUserIds` or overwrite `lastSeenEligibleMsgIdsByUserId` until the
    /// connection actually succeeds (`startOutboundTransferOrDisconnect`), so a transient connect failure never
    /// traps new outbound frames behind a 10 s cooldown.
    private func startKnownPeerSession(_ candidate: KnownPeerCandidate, exploration: Bool) {
        let identity = identityByPeripheralId[candidate.peripheralId]
        let session = OutboundSession(
            peripheralId: candidate.peripheralId,
            peripheral: candidate.peripheral,
            identity: identity
        )
        session.isExploration = exploration
        activeSessions[candidate.peripheralId] = session
        countConnectAttempt(session)
        scheduleConnectWatchdog(for: candidate.peripheralId)
        if let testConnectOverride {
            testConnectOverride(candidate.peripheralId, candidate.userId)
        } else if let peripheral = candidate.peripheral {
            centralManager?.connect(peripheral, options: nil)
        }
    }

    // MARK: - TE-1 Ranked Pass, Density & Counters

    /// Coalesces a ranked pass shortly after a contended-slot request or a freed slot (TE-1 ranking only).
    private func scheduleRankedPass() {
        guard relayPolicy.rankConnections, !rankedPassScheduled else { return }
        rankedPassScheduled = true
        bleQueue.asyncAfter(deadline: .now() + Self.rankedPassDelaySeconds) { [weak self] in
            guard let self else { return }
            self.rankedPassScheduled = false
            self.runRankedPass()
        }
    }

    /// Fills free slots in rank order: dst first, then most eligible frames, then strongest RSSI (≥ floor).
    internal func runRankedPass() {
        guard relayPolicy.rankConnections else { return }
        let candidates = latestPeripheralIdByUserId.keys
            .compactMap { evaluateKnownPeer(userId: $0) }
            .filter { $0.hasDirectFrame || $0.rssi >= relayPolicy.rssiFloorDbm }
            .sorted(by: Self.rankedBefore)
        for candidate in candidates {
            guard activeSessions.count < Self.maxConcurrentConnections else { break }
            guard activeSessions[candidate.peripheralId] == nil else { continue }
            startKnownPeerSession(candidate, exploration: false)
        }
    }

    private static func rankedBefore(_ a: KnownPeerCandidate, _ b: KnownPeerCandidate) -> Bool {
        if a.hasDirectFrame != b.hasDirectFrame { return a.hasDirectFrame }
        if a.eligibleCount != b.eligibleCount { return a.eligibleCount > b.eligibleCount }
        if a.rssi != b.rssi { return a.rssi > b.rssi }
        return a.userId.lexicographicallyPrecedes(b.userId)
    }

    /// BUGHUNT-1 F2: drops per-peripheral transport state for handles we have not seen for
    /// `stalePeripheralStateSec`, so the RPA rotation of the crowd cannot grow these dictionaries for the whole
    /// session (and hold a strong `CBPeripheral` per dead handle).
    ///
    /// Anything with a live outbound session is kept; a `user_id → peripheralId` mapping whose handle has just
    /// been dropped is removed too, so `evaluateKnownPeer` never dials a handle that is minutes old (each such
    /// attempt used to burn a §3.3 slot and a 10 s connect watchdog).
    private func pruneStalePeripheralState(now: Date, force: Bool = false) {
        guard force || now.timeIntervalSince(lastPeripheralStatePruneAt) >= Self.peripheralStatePruneIntervalSec else {
            return
        }
        lastPeripheralStatePruneAt = now

        let idleCutoff = Self.stalePeripheralStateSec
        func lastSeen(_ peripheralId: UUID) -> Date? {
            lastAdvertByPeripheralId[peripheralId] ?? lastPeerSeenLogByPeripheralId[peripheralId]
        }

        var staleIds: [UUID] = []
        for peripheralId in Array(peripheralsById.keys) where activeSessions[peripheralId] == nil {
            guard let seen = lastSeen(peripheralId) else {
                staleIds.append(peripheralId) // never advertised since it was cached
                continue
            }
            if now.timeIntervalSince(seen) >= idleCutoff { staleIds.append(peripheralId) }
        }
        for peripheralId in Array(latestRSSIByPeripheralId.keys)
        where activeSessions[peripheralId] == nil && !staleIds.contains(peripheralId) {
            guard let seen = lastSeen(peripheralId) else { continue }
            if now.timeIntervalSince(seen) >= idleCutoff { staleIds.append(peripheralId) }
        }
        if !staleIds.isEmpty {
            for peripheralId in staleIds {
                peripheralsById.removeValue(forKey: peripheralId)
                identityByPeripheralId.removeValue(forKey: peripheralId)
                latestRSSIByPeripheralId.removeValue(forKey: peripheralId)
                lastPeerSeenLogByPeripheralId.removeValue(forKey: peripheralId)
                lastAdvertByPeripheralId.removeValue(forKey: peripheralId)
                lastAttemptByUnknownPeripheralId.removeValue(forKey: peripheralId)
                pairingErrorBackoffUntilByPeripheralId.removeValue(forKey: peripheralId)
            }
            let staleIdSet = Set(staleIds)
            let staleUserIds = latestPeripheralIdByUserId
                .filter { staleIdSet.contains($0.value) }
                .map(\.key)
            for userId in staleUserIds {
                latestPeripheralIdByUserId.removeValue(forKey: userId)
                lastSeenEligibleMsgIdsByUserId.removeValue(forKey: userId)
                cooldownBypassUserIds.remove(userId)
            }
            log("Pruned \(staleIds.count) stale peripheral handle(s), \(staleUserIds.count) user_id link(s)")
        }

        // The 60 s stale-bond backoff also ends; keeping the flags forever would leave the banner on.
        let expiredBonds = Set(staleBondPeripheralIds.filter { !isInStaleBondBackoff(peripheralId: $0, now: now) })
        if !expiredBonds.isEmpty {
            staleBondPeripheralIds.subtract(expiredBonds)
            for peripheralId in expiredBonds {
                staleBondPeerIdsByPeripheralId.removeValue(forKey: peripheralId)
            }
            publishStaleBondState()
        }
    }

    private func updateLinkUpDensity(seen peripheralId: UUID, now: Date) {
        linkUpLastSeenByPeripheralId[peripheralId] = now
        guard now.timeIntervalSince(lastDensityPublishAt) >= Self.densityPublishIntervalSeconds else { return }
        lastDensityPublishAt = now
        linkUpLastSeenByPeripheralId = linkUpLastSeenByPeripheralId.filter {
            now.timeIntervalSince($0.value) <= Self.densityWindowSeconds
        }
        let density = linkUpLastSeenByPeripheralId.count
        guard density != linkUpDensity else { return }
        linkUpDensity = density
        onLinkUpDensityChanged?(density)
    }

    private func countConnectAttempt(_ session: OutboundSession) {
        transportCounters.connects += 1
        if session.readsIdentity {
            transportCounters.identityConnects += 1
        }
    }

    /// LOG-v1 relay-counters `gatt_disconnect` detail for an outbound session; counts failures.
    private func disconnectDetail(_ session: OutboundSession?, outcome proposed: String) -> [String: LogDetailValue] {
        guard let session else { return [:] }
        let outcome = (proposed == "ok" && session.hasPartialFrame) ? "aborted_mid_frame" : proposed
        if outcome != "ok" {
            transportCounters.connectFailures += 1
        }
        return [
            "purpose": .string(session.purpose),
            "outcome": .string(outcome),
            "frames_tx": .int(session.framesTx),
            "dur_ms": .int(Int(Date().timeIntervalSince(session.startedAt) * 1000)),
        ]
    }

    // MARK: - Connect Watchdog & Post-Disconnect Re-Drain (LOW-4 RC-2, RC-3)

    private func scheduleConnectWatchdog(for peripheralId: UUID) {
        cancelConnectWatchdog(for: peripheralId)
        let workItem = DispatchWorkItem { [weak self] in
            self?.handleConnectWatchdogTimeout(for: peripheralId)
        }
        connectWatchdogsByPeripheralId[peripheralId] = workItem
        bleQueue.asyncAfter(deadline: .now() + connectWatchdogTimeoutSeconds, execute: workItem)
    }

    internal func cancelConnectWatchdog(for peripheralId: UUID) {
        connectWatchdogsByPeripheralId.removeValue(forKey: peripheralId)?.cancel()
    }

    internal func handleConnectWatchdogTimeout(for peripheralId: UUID) {
        connectWatchdogsByPeripheralId.removeValue(forKey: peripheralId)
        guard let session = activeSessions.removeValue(forKey: peripheralId) else {
            return
        }
        let peerId = session.identity?.userId
        if let peripheral = session.peripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        testCancelConnectOverride?(peripheralId)

        if let peerId {
            lastDisconnectByUserId[peerId] = Date()
        } else {
            lastAttemptByUnknownPeripheralId[peripheralId] = Date()
        }
        publishState(connectedCount: activeSessions.count)
        eventLogger?.logGattDisconnect(
            peerId: peerId,
            reason: "connect_timeout",
            extra: disconnectDetail(session, outcome: "timeout")
        )
        scheduleRankedPass()
        log("Connect watchdog timed out for \(peripheralId.uuidString.prefix(8)) after \(connectWatchdogTimeoutSeconds)s; slot freed")
    }

    private func shouldRedrainAfterDisconnect(userId: Data) -> Bool {
        guard isRunning, (testConnectOverride != nil || centralManager?.state == .poweredOn) else {
            return false
        }
        guard let peripheralId = latestPeripheralIdByUserId[userId],
              !isStaleBondBlockingConnect(peripheralId: peripheralId, now: Date())
        else {
            return false
        }
        let eligibleFrames = eligibleFramesProvider?(userId) ?? []
        guard !eligibleFrames.isEmpty else {
            return false
        }
        if cooldownBypassUserIds.contains(userId) {
            return true
        }
        let eligibleIds = Set(eligibleFrames.map(\.msgId))
        let previousIds = lastSeenEligibleMsgIdsByUserId[userId] ?? []
        return !eligibleIds.isSubset(of: previousIds)
    }

    private func schedulePostDisconnectRedrain(for userId: Data) {
        guard !scheduledRedrainUserIds.contains(userId) else { return }
        scheduledRedrainUserIds.insert(userId)
        bleQueue.asyncAfter(deadline: .now() + postDisconnectRedrainDelay) { [weak self] in
            guard let self else { return }
            self.scheduledRedrainUserIds.remove(userId)
            self.tryConnectKnownPeerIfNeeded(userId: userId)
        }
    }

    // MARK: - Testing Seams (bleQueue-serialized, internal only)

    /// PAIR-ACK: marks the transport as started without touching CoreBluetooth (tests only; `start()` would
    /// create the real managers and ask for the Bluetooth permission).
    /// A connect attempt that failed before `didConnect`: frees the slot the way the failure callback does.
    internal func simulateConnectFailedForTesting(peripheralId: UUID) {
        activeSessions.removeValue(forKey: peripheralId)
        cancelConnectWatchdog(for: peripheralId)
    }

    internal func markRunningForTesting() {
        bleQueue.sync { self.isRunning = true }
    }

    internal func registerKnownPeerForTesting(peripheralId: UUID, identity: PeerIdentity) {
        bleQueue.sync {
            self.isRunning = true
            self.identityByPeripheralId[peripheralId] = identity
            self.latestPeripheralIdByUserId[identity.userId] = peripheralId
        }
    }

    internal func simulateConnectedAndTransferredForTesting(peripheralId: UUID, userId: Data, eligibleMsgIds: Set<Data>) {
        bleQueue.sync {
            self.cancelConnectWatchdog(for: peripheralId)
            self.cooldownBypassUserIds.remove(userId)
            self.lastSeenEligibleMsgIdsByUserId[userId] = eligibleMsgIds
        }
    }

    internal func setRelayPolicyForTesting(_ policy: RelayPolicy) {
        bleQueue.sync { self.relayPolicy = policy }
    }

    internal func setPeerRSSIForTesting(peripheralId: UUID, rssi: Int) {
        bleQueue.sync { self.latestRSSIByPeripheralId[peripheralId] = rssi }
    }

    internal func runRankedPassForTesting() {
        bleQueue.sync { self.runRankedPass() }
    }

    internal func tryConnectKnownPeerForTesting(userId: Data) {
        bleQueue.sync { self.tryConnectKnownPeerIfNeeded(userId: userId) }
    }

    /// PAIR-ACK: `true` when an `IDENTITY`-identified peripheral exists for `userId` — the field logs show this
    /// was `false` for the initiator, which is why the ACK had nowhere to go.
    internal func hasIdentifiedLinkForTesting(userId: Data) -> Bool {
        bleQueue.sync { self.latestPeripheralIdByUserId[userId] != nil }
    }

    /// PAIR-ACK: `true` while the urgent delivery window for `userId` is still open.
    internal func hasUrgentDeliveryForTesting(userId: Data, now: Date = Date()) -> Bool {
        bleQueue.sync {
            guard let until = self.urgentDeliveryUntilByUserId[userId] else { return false }
            return now < until
        }
    }

    /// PAIR-ACK: simulates a `LINKUP` advert from a peripheral whose `IDENTITY` is not known yet (CoreBluetooth
    /// cannot build a `CBPeripheral` in a test) and runs the real unknown-peripheral policy. Returns `true` when
    /// the policy started a connect (delivered through `testConnectOverride`).
    @discardableResult
    internal func simulateUnknownPeerAdvertForTesting(peripheralId: UUID, now: Date = Date()) -> Bool {
        bleQueue.sync {
            guard self.beginUnknownPeripheralConnect(peripheralId: peripheralId, peripheral: nil, now: now) else {
                return false
            }
            self.testConnectOverride?(peripheralId, nil)
            return true
        }
    }

    /// PAIR-ACK: stamps a failed `IDENTITY` read so the 5 s retry backoff applies, as after a wrong-peripheral
    /// connect in the field.
    internal func markUnknownConnectAttemptForTesting(peripheralId: UUID, at date: Date = Date()) {
        bleQueue.sync { self.lastAttemptByUnknownPeripheralId[peripheralId] = date }
    }

    /// PAIR-ACK: forces a crowd-density value so the TE-1 identity throttle can be exercised.
    internal func setLinkUpDensityForTesting(_ density: Int) {
        bleQueue.sync { self.linkUpDensity = density }
    }

    /// PAIR-ACK: number of frames the transport is currently pushing to `userId` after an `IDENTITY` read
    /// (i.e. what the next `startOutboundTransferOrDisconnect` would write).
    internal func eligibleFrameCountForTesting(userId: Data) -> Int {
        bleQueue.sync { (self.eligibleFramesProvider?(userId) ?? []).count }
    }

    internal func explorationSessionCountForTesting() -> Int {
        bleQueue.sync { self.activeSessions.values.filter(\.isExploration).count }
    }

    internal func activeSessionCountForTesting() -> Int {
        bleQueue.sync { self.activeSessions.count }
    }

    internal func hasCooldownBypassForTesting(userId: Data) -> Bool {
        bleQueue.sync { self.cooldownBypassUserIds.contains(userId) }
    }

    internal func triggerDisconnectForTesting(peripheralId: UUID, error: Error? = nil) {
        bleQueue.sync {
            self.handleOutboundDisconnect(for: peripheralId, error: error)
        }
    }

    internal func triggerFailToConnectForTesting(peripheralId: UUID, error: Error? = nil) {
        bleQueue.sync {
            self.handleFailedOutboundConnect(for: peripheralId, error: error)
        }
    }

    internal func flushBleQueueForTesting() {
        bleQueue.sync {}
    }

    // MARK: BUGHUNT-1 test seams

    /// Records what `centralManager(_:didDiscover:…)` records, without a `CBPeripheral` (CoreBluetooth has no
    /// public initializer for one).
    internal func recordPeripheralAdvertForTesting(peripheralId: UUID, rssi: Int, at date: Date) {
        bleQueue.sync {
            latestRSSIByPeripheralId[peripheralId] = rssi
            lastAdvertByPeripheralId[peripheralId] = date
            lastPeerSeenLogByPeripheralId[peripheralId] = date
        }
    }

    /// Runs the stale-peripheral prune at an explicit `now`.
    internal func pruneStalePeripheralStateForTesting(now: Date) {
        bleQueue.sync { self.pruneStalePeripheralState(now: now, force: true) }
    }

    /// `(rssi, seen, identity, lastAttempt)` entry counts of the per-peripheral dictionaries.
    internal func peripheralStateCountsForTesting() -> (rssi: Int, seen: Int, identity: Int, attempts: Int) {
        bleQueue.sync {
            (latestRSSIByPeripheralId.count, lastAdvertByPeripheralId.count,
             identityByPeripheralId.count, lastAttemptByUnknownPeripheralId.count)
        }
    }

    /// `true` when `userId` is still mapped to a peripheral handle.
    internal func hasKnownPeripheralForTesting(userId: Data) -> Bool {
        bleQueue.sync { latestPeripheralIdByUserId[userId] != nil }
    }

    /// Number of half-reassembled inbound frames currently held.
    internal var pendingFrameAssemblyCountForTesting: Int {
        bleQueue.sync { chunkReassembler.pendingCount }
    }

    /// Stamps a disconnect for a known peer, so the §3.3 cooldown can be driven at an explicit clock value.
    internal func stampDisconnectForTesting(peerId: Data, at date: Date) {
        bleQueue.sync { lastDisconnectByUserId[peerId] = date }
    }

    /// Runs the real §3.3 gate for `userId` and reports whether a connect would be attempted.
    internal func canConnectKnownPeerForTesting(userId: Data) -> Bool {
        bleQueue.sync { evaluateKnownPeer(userId: userId) != nil }
    }

    /// Fires the pending connect watchdog for `peripheralId` now (instead of waiting for the timer), so
    /// tests do not race a real deadline. Returns `false` if no watchdog was scheduled.
    @discardableResult
    internal func fireConnectWatchdogForTesting(peripheralId: UUID) -> Bool {
        bleQueue.sync {
            guard let workItem = self.connectWatchdogsByPeripheralId[peripheralId] else { return false }
            workItem.cancel()
            self.handleConnectWatchdogTimeout(for: peripheralId)
            return true
        }
    }

    // MARK: - Stale OS Bluetooth Bond Backoff Helpers (CBError 14)

    /// Returns `true` iff `error` is `CBError.Code.peerRemovedPairingInformation` (code 14).
    public static func isStaleBondError(_ error: Error?) -> Bool {
        guard let error else { return false }
        if let cbError = error as? CBError {
            return cbError.code == .peerRemovedPairingInformation
        }
        let nsError = error as NSError
        return nsError.domain == CBErrorDomain
            && nsError.code == CBError.Code.peerRemovedPairingInformation.rawValue
    }

    /// Returns `true` if `peripheralId` is currently within the 60 s stale-bond backoff window at `now`.
    internal func isInStaleBondBackoff(peripheralId: UUID, now: Date = Date()) -> Bool {
        guard let backoffUntil = pairingErrorBackoffUntilByPeripheralId[peripheralId] else {
            return false
        }
        return now < backoffUntil
    }

    /// The connect gate: the 60 s stale-bond backoff, except while a delivery is urgent (a pairing `FRIEND_ACK` /
    /// `RECEIPT`), when a retry is allowed `urgentStaleBondRetryInterval` after the last stale-bond failure.
    ///
    /// Scope (review of 9b14579): only a PAIRING window counts (never the RANGE carrier's). When the failed
    /// peripheral's peer is known, only that peer's own window counts; when it is not (the field case: the
    /// responder has no IDENTITY for the initiator yet, `had_identified_link=false`) any pairing window counts,
    /// because there is no other way to tell which handle is the initiator.
    internal func isStaleBondBlockingConnect(peripheralId: UUID, now: Date = Date()) -> Bool {
        guard isInStaleBondBackoff(peripheralId: peripheralId, now: now) else { return false }
        guard (staleBondRetryAttemptsByPeripheralId[peripheralId] ?? 0) < Self.urgentStaleBondMaxRetries else {
            return true
        }
        guard let deadline = pairingUrgentDeadline(forStaleBondPeripheral: peripheralId, now: now),
              now < deadline.addingTimeInterval(-Self.urgentStaleBondDeadlineMargin),
              let backoffUntil = pairingErrorBackoffUntilByPeripheralId[peripheralId] else { return true }
        let failedAt = backoffUntil.addingTimeInterval(-Self.pairingErrorBackoffSeconds)
        return now.timeIntervalSince(failedAt) < Self.urgentStaleBondRetryInterval
    }

    private func pairingUrgentDeadline(forStaleBondPeripheral peripheralId: UUID, now: Date) -> Date? {
        pruneUrgentDeliveries(now: now)
        let pairing = urgentDeliveryUntilByUserId.filter { urgentDeliveryIsPairingByUserId[$0.key] == true }
        if let peer = staleBondPeerIdsByPeripheralId[peripheralId] ?? identityByPeripheralId[peripheralId]?.userId {
            return pairing[peer]
        }
        return pairing.values.max()
    }

    /// Books (or replaces) the one wake-up that retries a stale-bond peripheral `urgentStaleBondRetryInterval` after
    /// its last failure, while a pairing window still has room. The decision itself is
    /// `StaleBondRetryScheduler.scheduledRetryDelay` (Foundation-only, so it is unit-tested on a Linux host).
    ///
    /// No double-connect with the ranked pass: the wake-up does not connect anything itself — it re-runs
    /// `tryConnectKnownPeerIfNeeded` / `beginUnknownPeripheralConnect`, which re-check the gate, the free slots and
    /// the eligible-frame rule, so a pass that already connected in the meantime makes this a no-op. Booking twice
    /// for the same peripheral cancels the earlier item, so at most one timer is live per peripheral.
    internal func scheduleStaleBondRetryWakeUp(peripheralId: UUID, peerUserId: Data?, now: Date = Date()) {
        guard isRunning else { return }
        let deadline = peerUserId.flatMap { urgentDeliveryUntilByUserId[$0] }
            ?? pairingUrgentDeadline(forStaleBondPeripheral: peripheralId, now: now)
        let backoffUntil = pairingErrorBackoffUntilByPeripheralId[peripheralId]
        guard let delay = StaleBondRetryScheduler.scheduledRetryDelay(
            failedAt: backoffUntil?.addingTimeInterval(-Self.pairingErrorBackoffSeconds),
            now: now,
            deadline: deadline,
            retryInterval: Self.urgentStaleBondRetryInterval,
            deadlineMargin: Self.urgentStaleBondDeadlineMargin,
            attemptsUsed: staleBondRetryAttemptsByPeripheralId[peripheralId] ?? 0,
            maxAttempts: Self.urgentStaleBondMaxRetries
        ) else {
            cancelStaleBondRetryWakeUp(peripheralId: peripheralId)
            return
        }
        cancelStaleBondRetryWakeUp(peripheralId: peripheralId)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.staleBondRetryWorkItemsByPeripheralId.removeValue(forKey: peripheralId)
            // Re-check at fire time: the window may have closed, a connect may have happened, or the friend may be
            // gone. Everything below is idempotent; the guards only avoid wasted radio slots.
            guard self.isRunning, self.activeSessions[peripheralId] == nil else { return }
            if let peerUserId {
                guard self.urgentDeliveryUntilByUserId[peerUserId].map({ Date() < $0 }) ?? false else { return }
                self.tryConnectKnownPeerIfNeeded(userId: peerUserId)
            } else {
                // No known peer (the field case: `had_identified_link=false`) - go through the gated IDENTITY path.
                _ = self.beginUnknownPeripheralConnect(peripheralId: peripheralId, now: Date())
            }
        }
        staleBondRetryWorkItemsByPeripheralId[peripheralId] = work
        bleQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Cancels the pending wake-up for `peripheralId` (stop, successful connect, friend removed, window closed).
    internal func cancelStaleBondRetryWakeUp(peripheralId: UUID) {
        staleBondRetryWorkItemsByPeripheralId.removeValue(forKey: peripheralId)?.cancel()
    }

    /// Cancels every pending wake-up (transport stop).
    internal func cancelAllStaleBondRetryWakeUps() {
        for work in staleBondRetryWorkItemsByPeripheralId.values { work.cancel() }
        staleBondRetryWorkItemsByPeripheralId.removeAll()
    }

    /// Records + logs one early stale-bond retry (called where a connect is actually started).
    private func noteStaleBondRetryIfAny(peripheralId: UUID, now: Date) {
        guard isInStaleBondBackoff(peripheralId: peripheralId, now: now),
              let backoffUntil = pairingErrorBackoffUntilByPeripheralId[peripheralId] else { return }
        let attempt = (staleBondRetryAttemptsByPeripheralId[peripheralId] ?? 0) + 1
        staleBondRetryAttemptsByPeripheralId[peripheralId] = attempt
        let failedAt = backoffUntil.addingTimeInterval(-Self.pairingErrorBackoffSeconds)
        eventLogger?.logPairingAckRetry(
            peerId: staleBondPeerIdsByPeripheralId[peripheralId],
            attempt: attempt,
            msSinceFailure: Int(now.timeIntervalSince(failedAt) * 1000)
        )
    }

    /// Clears any active stale-bond backoff for `peripheralId` (invoked on successful `didConnect`).
    internal func clearStaleBondBackoff(for peripheralId: UUID) {
        cancelStaleBondRetryWakeUp(peripheralId: peripheralId)
        pairingErrorBackoffUntilByPeripheralId.removeValue(forKey: peripheralId)
        staleBondRetryAttemptsByPeripheralId.removeValue(forKey: peripheralId)
        staleBondPeripheralIds.remove(peripheralId)
        staleBondPeerIdsByPeripheralId.removeValue(forKey: peripheralId)
        publishStaleBondState()
    }

    private func publishStaleBondState() {
        let hasError = !staleBondPeripheralIds.isEmpty
        let peerIds = Set(staleBondPeerIdsByPeripheralId.values)
        DispatchQueue.main.async { [weak self] in
            self?.hasStaleBondError = hasError
            self?.staleBondPeerIds = peerIds
        }
    }

    /// Processes a connect failure or disconnect error, applying the 60 s backoff and logging
    /// `gatt_disconnect` with `reason == "stale_bond"` + `"Forget Device"` hint for `CBError 14`.
    @discardableResult
    internal func handleDisconnectError(
        for peripheralId: UUID,
        peerId: Data?,
        error: Error?,
        defaultReason: String,
        extra: [String: LogDetailValue] = [:],
        now: Date = Date()
    ) -> Bool {
        if Self.isStaleBondError(error) {
            pairingErrorBackoffUntilByPeripheralId[peripheralId] =
                now.addingTimeInterval(Self.pairingErrorBackoffSeconds)
            staleBondPeripheralIds.insert(peripheralId)
            if let peerId {
                staleBondPeerIdsByPeripheralId[peripheralId] = peerId
            }
            publishStaleBondState()
            eventLogger?.logGattDisconnect(peerId: peerId, reason: "stale_bond", extra: extra)
            log(
                "Stale OS Bluetooth bond on \(peripheralId.uuidString.prefix(8)) (CBError 14); "
                + "backing off \(Int(Self.pairingErrorBackoffSeconds))s — Forget Device in Settings > Bluetooth"
            )
            return true
        }

        eventLogger?.logGattDisconnect(
            peerId: peerId,
            reason: error?.localizedDescription ?? defaultReason,
            extra: extra
        )
        return false
    }

    private func startOutboundTransferOrDisconnect(for session: OutboundSession) {
        guard let identity = session.identity,
              session.inboxCharacteristic != nil,
              let peripheral = session.peripheral
        else {
            if let peripheral = session.peripheral {
                disconnect(peripheral)
            }
            return
        }

        #if DEBUG
        if isDemoBlockedPeer(identity.userId) {
            log("Demo obstacle active -> skipping transfer to \(identity.userId.hexString.prefix(8))")
            disconnect(peripheral)
            return
        }
        #endif

        let eligibleFrames = eligibleFramesProvider?(identity.userId) ?? []
        cooldownBypassUserIds.remove(identity.userId)
        lastSeenEligibleMsgIdsByUserId[identity.userId] = Set(eligibleFrames.map(\.msgId))

        #if DEBUG
        // UWB-FIND-TOKEN: a queued `RANGE` carrier is work for this link exactly like an eligible frame is, so it
        // must be taken *before* the "nothing to send → disconnect" rule below.
        let debugCarriers = takeDebugRangeCarriers(for: identity.userId)
        let hasWork = !eligibleFrames.isEmpty || !debugCarriers.isEmpty
        #else
        let hasWork = !eligibleFrames.isEmpty
        #endif

        // SPEC.md §3.3: disconnect immediately once 0 eligible frames remain.
        guard hasWork else {
            // PAIR-ACK: nothing left for this peer — the ACK (if any) is delivered, stop relaxing the gates.
            clearUrgentDelivery(for: identity.userId)
            disconnect(peripheral)
            return
        }

        var tasks: [OutboundFrameTask] = []
        tasks.reserveCapacity(eligibleFrames.count)

        for frame in eligibleFrames {
            guard !frame.wireData.isEmpty, frame.wireData.count <= Self.maxFrameBytes else {
                continue
            }
            let seq = nextFrameSeq(for: identity.userId)
            let chunks = ChunkEncoder.encode(
                frame: frame.wireData,
                frameSeq: seq,
                maxWriteSize: session.writeSize
            )
            guard !chunks.isEmpty else { continue }
            let decoded: LinkUpFrame? = (frame.type == nil || frame.maxHops == nil)
                ? (try? LinkUpFrame.decode(frame.wireData))
                : nil
            let frameType = frame.type ?? decoded.map { EventLogger.frameTypeName($0.type) }
            let frameHop = frame.hop ?? decoded.map { Int($0.hopCount) }
            let frameMaxHops = frame.maxHops ?? decoded.map { Int($0.maxHops) }
            let frameSrc = frame.srcId ?? decoded?.srcId
            let frameDst = frame.dstId ?? decoded?.dstId
            eventLogger?.logTxFrame(
                msgId: frame.msgId,
                type: frameType,
                hop: frameHop,
                srcId: frameSrc,
                dstId: frameDst,
                peerId: identity.userId,
                chunks: chunks.count,
                maxHops: frameMaxHops
            )
            tasks.append(
                OutboundFrameTask(
                    msgId: frame.msgId,
                    type: frameType,
                    hop: frameHop,
                    srcId: frameSrc,
                    dstId: frameDst,
                    chunks: chunks
                )
            )
        }

        #if DEBUG
        // One task per carrier: the `ChunkEncoder` fragments it for the negotiated MTU, so a token larger than one
        // GATT write still travels. `isDebugCarrier` keeps it out of `sent_to` and out of the relay logs.
        for carrier in debugCarriers {
            guard !carrier.isEmpty, carrier.count <= Self.maxFrameBytes else { continue }
            let seq = nextFrameSeq(for: identity.userId)
            let chunks = ChunkEncoder.encode(frame: carrier, frameSeq: seq, maxWriteSize: session.writeSize)
            guard !chunks.isEmpty else { continue }
            tasks.append(
                OutboundFrameTask(
                    msgId: Data(),
                    type: "range",
                    hop: nil,
                    srcId: localIdentity.userId,
                    dstId: identity.userId,
                    chunks: chunks,
                    isDebugCarrier: true
                )
            )
        }
        #endif

        guard !tasks.isEmpty else {
            disconnect(peripheral)
            return
        }

        session.pendingFrames = tasks
        session.isWriting = true
        // FASTPAIR-ACK (632ae482): stage 3 - the ACK is actually on the link. Grep the device log for LINKUP-ACK.
        #if DEBUG
        for task in tasks where (task.type ?? "").lowercased().contains("ack") {
            print("LINKUP-ACK ack_written msg=\(task.msgId.hexString) "
                + "peer=\(session.identity?.userId.hexString ?? "unknown") "
                + "type=\(task.type ?? "?") chunks=\(task.chunks.count)")
        }
        #endif
        writeNextChunk(for: session)
    }

    private func writeNextChunk(for session: OutboundSession) {
        guard let peripheral = session.peripheral,
              let inboxChar = session.inboxCharacteristic,
              let currentTask = session.pendingFrames.first,
              currentTask.nextChunkIndex < currentTask.chunks.count
        else {
            if let peripheral = session.peripheral {
                disconnect(peripheral)
            }
            return
        }

        let chunk = currentTask.chunks[currentTask.nextChunkIndex]
        // SPEC.md §3.3: writes are sequential and `.withResponse`.
        peripheral.writeValue(chunk, for: inboxChar, type: .withResponse)
    }

    private func disconnect(_ peripheral: CBPeripheral) {
        centralManager?.cancelPeripheralConnection(peripheral)
    }

    private func nextFrameSeq(for userId: Data) -> UInt16 {
        let current = frameSeqByUserId[userId] ?? 0
        frameSeqByUserId[userId] = current &+ 1
        return current
    }

    private func publishState(
        isScanning: Bool? = nil,
        isAdvertising: Bool? = nil,
        connectedCount: Int? = nil
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let isScanning { self.isScanning = isScanning }
            if let isAdvertising { self.isAdvertising = isAdvertising }
            if let connectedCount { self.connectedPeerCount = connectedCount }
        }
    }

    private func log(_ message: String) {
        onLog?("[BLE] \(message)")
    }
}
