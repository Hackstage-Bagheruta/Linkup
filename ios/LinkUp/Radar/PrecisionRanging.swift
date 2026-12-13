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
    /// FIND-DISTANCE-TRUTH (task 727cf0a4): the Nearby Interaction configuration the adapter actually ran.
    ///
    /// The spike sets `config.isCameraAssistanceEnabled` through `UWBSessionGate.cameraAssistanceEnabled(…)` and
    /// logs the choice; the Find adapter used to take the platform default silently. Both paths now go through that
    /// one helper, and this event is how the Find path can log the same value instead of leaving it invisible.
    case configured(cameraAssistance: Bool)
}

/// One observation plus how old it is.
///
/// The spike keeps the last sample on screen; the Find path used to delete the measurement after
/// `staleAfter` seconds, so a momentary NI gap blanked the distance *and* the arrow. Age is the honest carrier:
/// the number stays visible, and whoever draws it decides what an old sample may still be used for.
struct PrecisionSample: Equatable {
    let observation: PrecisionObservation
    /// Seconds between the OS delivering the sample and this read, never negative.
    let ageSeconds: Double

    /// `age >= window`, the same boundary `UWBFindDistance.isStale` uses (and the one `estimate(for:)` has always
    /// applied: `age < window` = fresh).
    func isStale(staleAfter: TimeInterval) -> Bool {
        ageSeconds.isFinite && ageSeconds >= staleAfter
    }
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
    /// How old the last sample may be before it stops counting as *fresh*. FIND-DISTANCE-TRUTH: this is a label,
    /// not an expiry — `estimate(for:)` applies it (the radar must not draw a stale ring), `lastSample(for:)` does
    /// not (Find keeps the number on screen and says how old it is).
    let staleAfter: TimeInterval
    /// The camera-assistance value the running `NISession` was configured with, from the adapter
    /// (`PrecisionRangingEvent.configured`). `nil` until a session has run.
    private(set) var cameraAssistance: Bool?
    /// Called once per configured session, so the app can log the Find path's accuracy-affecting choice.
    var onConfiguration: ((_ cameraAssistance: Bool) -> Void)?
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

    /// - Parameter staleAfter: how old a sample may be and still count as fresh. Defaults to the one constant the
    ///   Find copy also uses (`UWBFindDistance.staleAfterSeconds`), so "old" means the same thing on both sides.
    init(native: NativePeerRanging, exchange: AuthenticatedRangingExchange? = nil,
         enabled: Bool = false, staleAfter: TimeInterval = UWBFindDistance.staleAfterSeconds,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.native = native
        self.exchange = exchange
        self.isEnabled = enabled
        self.staleAfter = max(0.01, staleAfter)
        self.clock = clock
    }

    var isHardwareAvailable: Bool { native.isAvailable }
    var isExchangeAvailable: Bool { exchange?.isAvailable ?? false }

    func hasConsent(for friendID: Data) -> Bool {
        consentedFriends.contains(friendID)
    }

    /// The last observation for `friendID` **with its age**, whatever that age is. `nil` only when there is no
    /// observation at all (never started, stopped, or nothing has ever arrived).
    ///
    /// FIND-DISTANCE-TRUTH: this is what a gap should look like. The spike keeps the last sample on screen; the Find
    /// path may now do the same and print how old the number is, instead of going blank after two seconds.
    func lastSample(for friendID: Data) -> PrecisionSample? {
        guard friendID == selectedFriend, let (observation, timestamp) = fix else { return nil }
        return PrecisionSample(observation: observation, ageSeconds: max(0, clock() - timestamp))
    }

    /// The last observation only while it is **fresh** (`age < staleAfter`).
    ///
    /// This is the window the radar path needs — a ring drawn for a peer that stopped answering would be a lie —
    /// and it is deliberately *not* the Find path's rule any more: Find reads `lastSample` and prints the age
    /// (`UWBFindDistance.copy(_:ageSeconds:)`).
    func estimate(for friendID: Data) -> PrecisionObservation? {
        guard let sample = lastSample(for: friendID), !sample.isStale(staleAfter: staleAfter) else { return nil }
        return sample.observation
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
        case let .configured(cameraAssistance):
            // FIND-DISTANCE-TRUTH: report the choice; it changes accuracy, so it must never be silent.
            self.cameraAssistance = cameraAssistance
            onConfiguration?(cameraAssistance)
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
            expiry = Task { [weak self, staleAfter] in
                try? await Task.sleep(nanoseconds: UInt64(staleAfter * 1_000_000_000))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                // FIND-DISTANCE-TRUTH: mark the session quiet, do NOT delete the measurement. `estimate(for:)`
                // already refuses a stale sample for the radar, and Find keeps the number with its age.
                // Erasing `fix` here is what used to blank the distance and the arrow on a momentary gap.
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
