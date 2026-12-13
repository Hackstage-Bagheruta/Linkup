import Foundation

struct PrecisionObservation: Equatable {
    let meters: Float
    // Nearby Interaction's device coordinate frame, not compass or map coordinates.
    let direction: SIMD3<Float>?
    /// UWB-FIND-TOKEN: azimuth sigma in degrees for `direction`, derived from the vector itself
    /// (`UWBBearingSigma`). `nil` when the adapter reported no direction or no sigma — Find then draws no arrow
    /// rather than claiming an arbitrarily thin one.
    let bearingSigmaDeg: Double?

    init(meters: Float, direction: SIMD3<Float>?, bearingSigmaDeg: Double? = nil) {
        self.meters = meters
        self.direction = direction
        self.bearingSigmaDeg = bearingSigmaDeg
    }
}

enum PrecisionRangingEvent {
    case observation(PrecisionObservation?)
    case denied
    case lost
}

@MainActor
protocol NativePeerRanging: AnyObject {
    var isAvailable: Bool { get }
    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data
    func run(peerToken: Data) throws
    func stop()
}

struct RangingExchangeRequest {
    let friendID: Data
    let mode: String
    let nonce: UUID
    let localToken: Data
}

struct AuthenticatedRangingReply {
    let friendID: Data
    let mode: String
    let nonce: UUID
    let peerToken: Data
    let peerConsented: Bool
}

/// Return only after verifying the remote paired identity and authenticated
/// transcript covering the full request, response token and session consent.
@MainActor
protocol AuthenticatedRangingExchange {
    var isAvailable: Bool { get }
    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply
}

@MainActor
final class PrecisionRanging {
    static let mode = "apple-ni-peer"

    enum State: Equatable {
        case bluetooth, negotiating, waiting, precision, denied
    }

    private let native: NativePeerRanging
    private let exchange: AuthenticatedRangingExchange?
    let isEnabled: Bool
    private let clock: () -> TimeInterval
    private let freshness: TimeInterval
    private var generation = UUID()
    private var expiry: Task<Void, Never>?
    private var fix: (PrecisionObservation, TimeInterval)?
    private(set) var selectedFriend: Data?
    private var consentedFriends: Set<Data> = []
    private(set) var state: State = .bluetooth
    var onChange: (() -> Void)?
    #if DEBUG
    /// UWB-FIND-TOKEN: reports `(friendID, localToken)` right after the local `NISession` minted it, so the in-band
    /// `RANGE` exchange can answer a peer's request with a token that belongs to the session that is actually
    /// running. Declared and called only in a DEBUG build — nothing here exists in a Release build.
    var onLocalToken: ((_ friendID: Data, _ token: Data) -> Void)?
    #endif

    init(native: NativePeerRanging, exchange: AuthenticatedRangingExchange? = nil,
         enabled: Bool = false, freshness: TimeInterval = 2,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.native = native
        self.exchange = exchange
        self.isEnabled = enabled
        self.freshness = max(0.01, freshness)
        self.clock = clock
    }

    var isHardwareAvailable: Bool { native.isAvailable }
    var isExchangeAvailable: Bool { exchange?.isAvailable ?? false }

    func hasConsent(for friendID: Data) -> Bool {
        consentedFriends.contains(friendID)
    }

    func estimate(for friendID: Data) -> PrecisionObservation? {
        guard friendID == selectedFriend, let (observation, timestamp) = fix else { return nil }
        let age = clock() - timestamp
        guard age >= 0, age < freshness else { return nil }
        return observation
    }

    /// Record explicit local consent for this friend. Consent is held only in memory.
    func setConsent(_ granted: Bool, for friendID: Data) {
        if granted {
            consentedFriends.insert(friendID)
        } else {
            consentedFriends.remove(friendID)
            if selectedFriend == friendID { stop() }
        }
    }

    /// Call from a deliberate foreground Radar action for a paired friend.
    /// `ignoringFlag`: r6 Find mode starts NI for the found friend regardless of `linkup.radar2Uwb.v1`
    /// (still needs consent, hardware and an authenticated exchange).
    func start(friendID: Data, ignoringFlag: Bool = false) async {
        stop()
        guard isEnabled || ignoringFlag, consentedFriends.contains(friendID), native.isAvailable, let exchange, exchange.isAvailable,
              !Task.isCancelled else { return }
        let current = generation
        selectedFriend = friendID
        setState(.negotiating)
        guard generation == current else { return }
        do {
            let localToken = try native.prepare { [weak self] event in
                guard let self, self.generation == current else { return }
                self.handle(event)
            }
            guard generation == current else { return }
            #if DEBUG
            onLocalToken?(friendID, localToken)
            #endif
            let request = RangingExchangeRequest(
                friendID: friendID, mode: Self.mode, nonce: UUID(), localToken: localToken
            )
            let requestedAt = clock()
            let reply = try await exchange.exchangeToken(request)
            guard generation == current else { return }
            try Task.checkCancellation()
            guard consentedFriends.contains(friendID), reply.friendID == request.friendID,
                  reply.mode == request.mode, reply.nonce == request.nonce,
                  reply.peerConsented, !reply.peerToken.isEmpty,
                  clock() - requestedAt < 15 else {
                stop()
                return
            }
            setState(.waiting)
            guard generation == current else { return }
            try native.run(peerToken: reply.peerToken)
        } catch {
            if generation == current { stop() }
        }
    }

    /// Call on Radar exit, app background, selected friend change, or consent withdrawal.
    func stop() {
        finish(in: .bluetooth)
    }

    private func finish(in next: State) {
        generation = UUID()
        expiry?.cancel()
        expiry = nil
        fix = nil
        selectedFriend = nil
        native.stop()
        setState(next)
    }

    private func handle(_ event: PrecisionRangingEvent) {
        switch event {
        case .denied:
            if let selectedFriend { consentedFriends.remove(selectedFriend) }
            finish(in: .denied)
        case .lost:
            stop()
        case .observation(let observation):
            guard state == .waiting || state == .precision else { return }
            expiry?.cancel()
            guard let observation, observation.meters.isFinite, observation.meters >= 0 else {
                fix = nil
                setState(.waiting)
                return
            }
            let current = generation
            fix = (observation, clock())
            expiry = Task { [weak self, freshness] in
                try? await Task.sleep(nanoseconds: UInt64(freshness * 1_000_000_000))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.fix = nil
                self.setState(.waiting)
            }
            setState(.precision)
        }
    }

    private func setState(_ state: State) {
        self.state = state
        onChange?()
    }
}
