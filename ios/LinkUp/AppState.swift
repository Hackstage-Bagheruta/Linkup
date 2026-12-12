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

// MARK: - AppState

@MainActor
final class AppState: ObservableObject {
    // Identity
    let ownUserId: Data
    @Published var displayName: String

    // BLE & Radar
    @Published var blePoweredOn: Bool = false
    @Published var bleStatusText: String = "Bluetooth starting…"
    @Published var headingDegrees: Double = 0
    @Published var discoveredPeers: [RadarPeer] = []
    @Published var peerHopTraces: [Data: [Data]] = [:]
    @Published var hllCrowdCount: Int = 0

    // Messaging & Pairing
    @Published var pairedFriends: [PairedFriend] = []
    @Published var messages: [ChatMessage] = []

    // Organizer Broadcasts & Stages
    @Published var organizerAlerts: [OrganizerBroadcast] = []
    @Published var stages: [StageUpdateRecord] = []

    // Transient UI Feedback
    @Published var statusBanner: String?
    @Published var errorMessage: String?

    // Core subsystems
    let keyStore: OrganizerKeyStore
    let relayEngine: RelayEngine
    let bleManager: LinkUpBLEManager
    let stageStore: SharedStageStore
    private var hllEstimator = HyperLogLogCrowdEstimator()
    private var stageCrowdAggregator = StageCrowdAggregator()
    private var rssiFiltersByPeer: [Data: RSSIKalmanFilter] = [:]

    private let headingMonitor = HeadingMonitor()
    private var seenNamesByUserId: [Data: String] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    private enum DefaultsKey {
        static let userId = "linkup.ownUserId.v1"
        static let displayName = "linkup.displayName.v1"
        static let pairedFriends = "linkup.pairedFriends.v1"
    }

    init() {
        let storedUserId = Self.loadOrCreateUserId()
        let storedName = Self.loadOrCreateDisplayName()
        self.ownUserId = storedUserId
        self.displayName = storedName

        self.stageStore = SharedStageStore()
        self.keyStore = OrganizerKeyStore.loadBundled()
        self.relayEngine = RelayEngine(ownUserId: storedUserId, keyStore: keyStore)
        let localIdentity = (try? PeerIdentity(userId: storedUserId, displayName: storedName))
            ?? (try! PeerIdentity(userId: storedUserId, displayName: "FestivalGoer"))
        self.bleManager = LinkUpBLEManager(localIdentity: localIdentity)

        self.pairedFriends = Self.loadPairedFriends()
        let initialStages = stageStore.loadStages()
        self.stages = initialStages
        self.hllCrowdCount = initialStages.compactMap(\.hllCount).max() ?? 0

        configureCallbacks()
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        bleManager.start()
        headingMonitor.start()
    }

    func stop() {
        guard started else { return }
        started = false
        bleManager.stop()
        headingMonitor.stop()
    }

    func updateDisplayName(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = PeerIdentity.truncateDisplayName(trimmed.isEmpty ? "FestivalGoer" : trimmed)
        displayName = bounded
        UserDefaults.standard.set(bounded, forKey: DefaultsKey.displayName)
        if let updated = try? PeerIdentity(userId: ownUserId, displayName: bounded) {
            bleManager.updateLocalIdentity(updated)
        }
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
                if scanning && advertising {
                    self.bleStatusText = "BLE Active (Scan + Adv)"
                } else if scanning {
                    self.bleStatusText = "BLE Scanning"
                } else if advertising {
                    self.bleStatusText = "BLE Advertising"
                } else {
                    self.bleStatusText = "Bluetooth Ready"
                }
            case .poweredOff:
                self.bleStatusText = "Bluetooth Off"
            case .unauthorized:
                self.bleStatusText = "Bluetooth Permission Needed"
            case .unsupported:
                self.bleStatusText = "BLE Unsupported"
            default:
                self.bleStatusText = "Bluetooth Starting…"
            }
        }
        .store(in: &cancellables)

        let engine = self.relayEngine
        bleManager.eligibleFramesProvider = { peerUserId in
            let now = UInt64(Date().timeIntervalSince1970)
            return engine.eligibleFrames(for: peerUserId, now: now).compactMap { frame in
                guard let wire = try? frame.encode() else { return nil }
                return OutboundWireFrame(msgId: frame.msgId, wireData: wire)
            }
        }

        bleManager.onFrameDeliveredToPeer = { msgId, peerUserId in
            engine.markSent(msgId: msgId, to: peerUserId)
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

        var filter = rssiFiltersByPeer[userId] ?? RSSIKalmanFilter()
        let reading = filter.update(rssi: rssi)
        rssiFiltersByPeer[userId] = filter

        let now = Date()
        if let idx = discoveredPeers.firstIndex(where: { $0.userId == userId }) {
            discoveredPeers[idx].displayName = name.isEmpty ? discoveredPeers[idx].displayName : name
            discoveredPeers[idx].rawRSSI = rssi
            discoveredPeers[idx].smoothedRSSI = reading.smoothedRSSI
            discoveredPeers[idx].estimatedMeters = reading.estimatedMeters
            discoveredPeers[idx].lastSeen = now
            discoveredPeers[idx].peripheralId = peripheralId
        } else {
            discoveredPeers.append(
                RadarPeer(
                    userId: userId,
                    displayName: name,
                    rawRSSI: rssi,
                    smoothedRSSI: reading.smoothedRSSI,
                    estimatedMeters: reading.estimatedMeters,
                    lastSeen: now,
                    hopCount: 0,
                    peripheralId: peripheralId
                )
            )
        }
        discoveredPeers.sort { $0.estimatedMeters < $1.estimatedMeters }
    }

    private func recordPassiveCrowdObservation(_ deviceIdentifier: String) {
        hllEstimator.observe(address: deviceIdentifier)
        if let primaryStage = stages.first?.stage {
            stageCrowdAggregator.observe(stageId: primaryStage, deviceAddress: deviceIdentifier)
        }
        let estimate = hllEstimator.estimatedCount
        if estimate != hllCrowdCount {
            hllCrowdCount = estimate
            if let primaryStage = stages.first?.stage {
                stages = stageStore.updateHLLCount(estimate, forStage: primaryStage)
            }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    // MARK: - Frame Handling

    func handleIncomingRawFrame(_ rawFrame: Data, fromPeerId: Data? = nil) {
        let now = UInt32(Date().timeIntervalSince1970)
        let outcome = relayEngine.receive(rawFrame: rawFrame, now: now)

        if let delivered = outcome.deliveredFrame {
            processDeliveredFrame(delivered)
        }

        if outcome.relayed || outcome.receiptToSend != nil {
            bleManager.notifyNewEligibleFrame()
        }
    }

    private func processDeliveredFrame(_ frame: LinkUpFrame) {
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
            }
            peerHopTraces[frame.srcId] = frame.hopTrace
            if let idx = discoveredPeers.firstIndex(where: { $0.userId == frame.srcId }) {
                discoveredPeers[idx].hopCount = Int(frame.hopCount)
            }

        case .receipt:
            guard let ackedMsgId = frame.receiptAcknowledgedMsgId else { return }
            if let idx = messages.firstIndex(where: { $0.id == ackedMsgId }) {
                messages[idx].delivered = true
                messages[idx].receiptTrace = frame.hopTrace
            }

        case .bcast:
            guard let bcast = frame.broadcastPayload else { return }
            switch bcast.kind {
            case .alert:
                guard let alertText = bcast.alertText, !alertText.isEmpty else { return }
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
                }

            case .stageUpdate:
                if let updated = stageStore.mergeBroadcastPayload(bcast.body, createdAt: frame.createdAt) {
                    stages = updated
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
    }

    // MARK: - Outgoing Messaging

    @discardableResult
    func sendMessage(to friend: PairedFriend, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let utf8Count = trimmed.utf8.count
        guard utf8Count >= 1, utf8Count <= 280 else {
            errorMessage = "Message must be 1 to 280 UTF-8 bytes."
            return false
        }

        let now = UInt32(Date().timeIntervalSince1970)
        guard let frame = relayEngine.originateMessage(
            to: friend.id,
            text: trimmed,
            needsReceipt: true,
            now: now
        ) else {
            errorMessage = "Failed to encode message frame."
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
        bleManager.notifyNewEligibleFrame(for: friend.id)
        return true
    }

    func messages(for friend: PairedFriend) -> [ChatMessage] {
        messages.filter { msg in
            (msg.isOutgoing && msg.recipientId == friend.id)
                || (!msg.isOutgoing && msg.senderId == friend.id)
        }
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

    // MARK: - QR URIs (SPEC §8)

    var ownPairingURI: String {
        QRPayload.pair(userId: ownUserId, displayName: displayName).encodeURI()
    }

    @discardableResult
    func handleIncomingURL(_ url: URL) -> Result<String, Error> {
        handleURIString(url.absoluteString)
    }

    @discardableResult
    func handleURIString(_ raw: String) -> Result<String, Error> {
        errorMessage = nil
        statusBanner = nil

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let payload = try QRPayload.decodeURI(trimmed)
            switch payload {
            case let .pair(userId, friendName):
                addOrUpdateFriend(userId: userId, name: friendName)
                let notice = "Paired with \(friendName) (\(Data(userId.prefix(4)).hexString))"
                statusBanner = notice
                return .success(notice)

            case let .organizer(keyId, publicKey, label):
                try keyStore.addKey(keyId: keyId, publicKey: publicKey, label: label)
                let notice = "Added organizer key #\(keyId): \(label)"
                statusBanner = notice
                return .success(notice)
            }
        } catch {
            errorMessage = Self.describeQRError(error)
            return .failure(error)
        }
    }

    private static func describeQRError(_ error: Error) -> String {
        if let qrError = error as? QRPayloadError {
            switch qrError {
            case .invalidURI:
                return "Invalid LinkUp URI format."
            case .unsupportedScheme(let scheme):
                return "Unsupported URI scheme '\(scheme)'. Expected linkup://."
            case .unsupportedHost(let host):
                return "Unknown linkup:// action '\(host)'."
            case .unsupportedVersion(let version):
                return "Unsupported QR version v=\(version). Only v=1 is supported."
            case .missingParameter(let name):
                return "Missing required QR parameter '\(name)'."
            case .invalidParameter(let name):
                return "Invalid value for QR parameter '\(name)'."
            }
        }
        return error.localizedDescription
    }

    private func addOrUpdateFriend(userId: Data, name: String) {
        if let idx = pairedFriends.firstIndex(where: { $0.id == userId }) {
            pairedFriends[idx].displayName = name
        } else {
            pairedFriends.append(PairedFriend(id: userId, displayName: name, pairedAt: Date()))
        }
        seenNamesByUserId[userId] = name
        savePairedFriends()
    }

    // MARK: - Persistence Helpers

    private static func loadOrCreateUserId() -> Data {
        if let saved = UserDefaults.standard.data(forKey: DefaultsKey.userId),
           PeerIdentity.isValidUserId(saved) {
            return saved
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        while true {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            if status == errSecSuccess {
                let candidate = Data(bytes)
                if PeerIdentity.isValidUserId(candidate) {
                    UserDefaults.standard.set(candidate, forKey: DefaultsKey.userId)
                    return candidate
                }
            }
        }
    }

    private static func loadOrCreateDisplayName() -> String {
        if let saved = UserDefaults.standard.string(forKey: DefaultsKey.displayName),
           !saved.isEmpty {
            return PeerIdentity.truncateDisplayName(saved)
        }
        let defaultName = PeerIdentity.truncateDisplayName(UIDevice.current.name)
        let finalName = defaultName.isEmpty ? "FestivalGoer" : defaultName
        UserDefaults.standard.set(finalName, forKey: DefaultsKey.displayName)
        return finalName
    }

    private static func loadPairedFriends() -> [PairedFriend] {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.pairedFriends),
              let decoded = try? JSONDecoder().decode([PairedFriend].self, from: data) else {
            return []
        }
        return decoded
    }

    private func savePairedFriends() {
        if let data = try? JSONEncoder().encode(pairedFriends) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.pairedFriends)
        }
    }
}
