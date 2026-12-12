import Foundation

struct PrecisionObservation: Equatable {
    let meters: Float
    // Nearby Interaction's device coordinate frame, not compass or map coordinates.
    let direction: SIMD3<Float>?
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

/// An implementation must bind both one-use tokens and explicit session consent
/// to the selected paired identity, mode, and a fresh authenticated exchange.
@MainActor
protocol AuthenticatedRangingExchange {
    var isAvailable: Bool { get }
    func exchangeToken(for friendID: Data, mode: String, localToken: Data) async throws -> Data
}

@MainActor
final class PrecisionRanging {
    static let mode = "apple-ni-peer"

    enum State: Equatable {
        case bluetooth, negotiating, waiting, precision, denied
    }

    private let native: NativePeerRanging
    private let exchange: AuthenticatedRangingExchange?
    private let enabled: Bool
    private let clock: () -> TimeInterval
    private let freshness: TimeInterval = 2
    private var generation = UUID()
    private var expiry: Task<Void, Never>?
    private var fix: (PrecisionObservation, TimeInterval)?
    private var selectedFriend: Data?
    private(set) var state: State = .bluetooth
    var onChange: (() -> Void)?

    init(native: NativePeerRanging, exchange: AuthenticatedRangingExchange? = nil,
         enabled: Bool = false, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.native = native
        self.exchange = exchange
        self.enabled = enabled
        self.clock = clock
    }

    func estimate(for friendID: Data) -> PrecisionObservation? {
        guard friendID == selectedFriend, let (observation, timestamp) = fix,
              clock() - timestamp < freshness else { return nil }
        return observation
    }

    /// Call from a deliberate foreground Radar action for a paired friend.
    func start(friendID: Data) async {
        stop()
        guard enabled, native.isAvailable, let exchange, exchange.isAvailable,
              !Task.isCancelled else { return }
        let current = generation
        selectedFriend = friendID
        setState(.negotiating)
        do {
            let localToken = try native.prepare { [weak self] event in
                guard let self, self.generation == current else { return }
                self.handle(event)
            }
            let peerToken = try await exchange.exchangeToken(
                for: friendID, mode: Self.mode, localToken: localToken
            )
            guard generation == current else { return }
            try Task.checkCancellation()
            setState(.waiting)
            try native.run(peerToken: peerToken)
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
            fix = (observation, clock())
            expiry = Task { [weak self, freshness] in
                try? await Task.sleep(nanoseconds: UInt64(freshness * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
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
