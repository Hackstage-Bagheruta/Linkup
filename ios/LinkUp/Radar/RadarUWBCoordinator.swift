import Foundation

// MARK: - RADAR-2 iOS UWB Feature Flag, Device-Frame Bearing Math, Precedence & Coordinator

/// Feature flag for RADAR-2 (iOS Nearby Interaction UWB on the Radar).
/// OFF by default until physical 2-iPhone verification completes; enable via UserDefaults
/// `linkup.radar2Uwb.v1` or launch argument `-linkup.radar2Uwb.v1 YES`.
public enum RadarUWBPolicy {
    public static let enabledDefaultsKey = "linkup.radar2Uwb.v1"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledDefaultsKey)
    }

    #if DEBUG
    /// UWB-FIND-TOKEN (task 9f2d80e4, human lead 2026-12-13): the in-band `RANGE` discovery-token exchange over the
    /// existing BLE link, **DEBUG builds only**, off by default. Set it with
    /// `-linkup.uwbRangeTokenExchange.v1 YES` on both phones (see `docs/ops/IOS-UWB-SPIKE.md` §7a).
    ///
    /// This is the flag that replaces `exchange: nil` in `AppState`. It is deliberately a *separate* key from
    /// `linkup.radar2Uwb.v1`: Find starts NI regardless of the RADAR-2 flag (`startFind` passes `ignoringFlag`), so
    /// the debug carrier needs its own switch, and a Release build has neither.
    public static let rangeExchangeDefaultsKey = "linkup.uwbRangeTokenExchange.v1"

    /// Field-test default, not a product decision: a DEBUG build with the key unset exchanges tokens so the phones
    /// on the field sheet run the build the repo describes. Release has no exchange at all (this whole block is DEBUG).
    public static let rangeExchangeUnsetDefault = true

    public static func isRangeExchangeEnabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: rangeExchangeDefaultsKey) as? Bool) ?? rangeExchangeUnsetDefault
    }
    #endif
}

/// Converts Nearby Interaction's device-local 3D unit vector (`NINearbyObject.direction`) into
/// an honest horizontal azimuth and world bearing for `RadarDirectionSource.uwb`.
///
/// Nearby Interaction device coordinate frame (portrait, screen facing user):
/// - `+x`: right edge of the phone (+90° clockwise from forward)
/// - `+y`: top edge of the phone (forward when lying flat on a table)
/// - `-z`: out the back camera (forward when held vertically upright)
///
/// Projecting onto the horizontal forward axis `cos(pitch) * y - sin(pitch) * z` with default
/// `pitch = π/4` handles flat-on-table (`z ≈ 0`), handheld 45° (`y ≈ -z`), and vertical (`y ≈ 0`)
/// without degenerating. When the horizontal projection magnitude is `< 0.05` (peer directly
/// overhead/underneath along the phone's normal axis), direction is reported as unknown (`nil`)
/// rather than inventing a bearing.
// UWB-MEASURED-PITCH (31bc4253): the azimuth PROJECTION (`defaultPitchRadians`, `minHorizontalProjection`,
// `relativeAzimuthDegrees`) moved into `ios/LinkUp/Radar/UWBFindBearing.swift`, which is Foundation-only and is therefore
// compiled and EXECUTED by `tools/ios/uwb_spike_pure_tests.sh` instead of merely parsed. What stays here is the glue that
// needs `PrecisionObservation` / `RadarDirectionSource`.
extension UWBDirectionMath {
    /// Converts a `PrecisionObservation` + current compass heading into a `RadarDirectionSource.uwb`.
    /// When `direction` is missing or degenerate, emits `.uwb(bearingDegrees: .nan, distanceMeters:)`
    /// so `RadarDirectionMath.evaluate` plots a precise UWB distance ring with no invented bearing.
    static func directionSource(
        from observation: PrecisionObservation,
        deviceHeadingDegrees: Double,
        devicePitchRadians: Double = defaultPitchRadians
    ) -> RadarDirectionSource? {
        directionSource(
            from: observation,
            deviceHeadingDegrees: deviceHeadingDegrees,
            attitude: .assumed(pitchRadians: devicePitchRadians)
        )
    }

    /// The measured-attitude overload. A measured attitude removes the pitch term from the bearing instead of pricing
    /// it at 10°; everything else (heading cancellation, the horizon guard, the `NaN` distance-only fallback) is
    /// identical by construction, because both overloads run the same projection.
    static func directionSource(
        from observation: PrecisionObservation,
        deviceHeadingDegrees: Double,
        attitude: UWBDeviceAttitude
    ) -> RadarDirectionSource? {
        let meters = Double(observation.meters)
        guard meters.isFinite, meters >= 0 else {
            return nil
        }
        guard let direction = observation.direction,
              deviceHeadingDegrees.isFinite,
              let relativeAzimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: attitude) else {
            return .uwb(bearingDegrees: .nan, distanceMeters: meters)
        }
        let absoluteBearing = RadarDirectionMath.normalizeDegrees(deviceHeadingDegrees + relativeAzimuth)
        return .uwb(bearingDegrees: absoluteBearing, distanceMeters: meters)
    }
}

/// Source precedence for RADAR-2 + RADAR-3 + RADAR-1:
/// **UWB (fresh, with direction) > GPS bearing + UWB distance (when UWB is distance-only) > reliable GPS > UWB (distance-only) > GPS/RSSI ring**.
/// Never invents a bearing when no reliable directional source is available.
public enum RadarDirectionPrecedence {
    /// Merges an active `.uwb` measurement with an optional `.gps` fallback:
    /// - UWB with finite bearing -> keeps UWB bearing and UWB distance.
    /// - UWB with `NaN` bearing (distance-only, e.g. iPhone 15 outside NI FOV) + reliable GPS ->
    ///   keeps the GPS bearing and takes the precise distance from UWB.
    /// - UWB with `NaN` bearing + no reliable GPS -> keeps the distance-only UWB ring (no fake bearing).
    public static func merge(
        uwb: RadarDirectionSource,
        gps: RadarDirectionSource?,
        deviceHeadingDegrees: Double = 0
    ) -> RadarDirectionSource? {
        guard case let .uwb(bearing, distance) = uwb, distance.isFinite, distance >= 0 else {
            return nil
        }
        if bearing.isFinite {
            return .uwb(bearingDegrees: bearing, distanceMeters: distance)
        }
        if let gps,
           case let .reliableBearing(gpsBearing, _, _, _) = RadarDirectionMath.evaluate(
               source: gps,
               deviceHeadingDegrees: deviceHeadingDegrees
           ) {
            return .uwb(bearingDegrees: gpsBearing, distanceMeters: distance)
        }
        return .uwb(bearingDegrees: .nan, distanceMeters: distance)
    }

    public static func resolve(
        uwb: RadarDirectionSource?,
        gps: RadarDirectionSource?,
        rssiDistanceMeters: Double,
        deviceHeadingDegrees: Double
    ) -> RadarDirectionSource {
        if let uwb,
           let merged = merge(uwb: uwb, gps: gps, deviceHeadingDegrees: deviceHeadingDegrees) {
            return merged
        }
        if let gps {
            return gps
        }
        let safeRssi = rssiDistanceMeters.isFinite ? max(0.0, rssiDistanceMeters) : 0.0
        return .rssiOnly(distanceMeters: safeRssi)
    }
}

/// Coordinates `PrecisionRanging` for paired iPhone friends on the Radar screen:
/// - Gated by feature flag (`RadarUWBPolicy`, default OFF) and per-friend in-memory consent.
/// - Refuses unpaired peers (`isPairedFriend`).
/// - Feeds fresh UWB observations into `uwbSources` (`[Data: RadarDirectionSource]`) at NI update rate (~10 Hz).
/// - Automatically clears UWB sources and falls back to GPS/RADAR-1 on session loss, denial, expiry,
///   backgrounding, radar exit, consent withdrawal, or unpairing.
@MainActor
final class RadarUWBCoordinator {
    private let ranging: PrecisionRanging
    private let isPairedFriend: (Data) -> Bool
    private var headingDegrees: Double = 0.0
    /// UWB-MEASURED-PITCH (31bc4253): where the azimuth's pitch comes from. `.assumed(45°)` is the historical
    /// constant and the fallback; `.measured(gravity:)` is a real CoreMotion gravity sample. The measured error budget
    /// (`tools/ranging/bearing_error_budget.mjs`) puts the constant at 14.2° median bearing error at 2 m and a full
    /// sign flip below ~1.5 m, which is the "direction is sometimes off" report this replaces.
    private var attitude: UWBDeviceAttitude = .defaultAssumed
    /// Feeds the latest device-frame gravity (x, y, z, in g, pointing down) or nil when Motion & Fitness is denied /
    /// no sample has arrived. AppState wires this to the SAME `OwnVelocitySource` that already runs CMDeviceMotion, so
    /// there is no second motion manager, no second permission prompt and no extra battery.
    var deviceGravityProvider: (() -> (x: Double, y: Double, z: Double)?)?
    private var isRadarVisible: Bool = false

    /// UWB-DIRECTION-ALGO (563ada23): bearing from the peer's UWB RANGE plus the walker's own velocity, for the
    /// case the platform cannot serve — a Nearby Interaction session with no native direction. Nil unless
    /// `linkup.uwbRangeRateBearing.v1` is on (the `RadarUWBPolicy` pattern, default OFF).
    private let rangeRate: RangeRateBearingTracker?
    /// The walker's own velocity source. Also nil unless that flag is on: a phone that never reports a walking
    /// speed simply never gets a range-rate arrow, which is the honest outcome rather than a guessed one.
    private let pedometer: PedometerVelocitySource?
    /// True once a compass heading has actually arrived. Until it has, the direction of travel is unknown, and
    /// feeding a default of 0 deg would be "you are walking due north" invented from nothing.
    private var hasHeading = false
    /// FIND-VELOCITY: the walker's fused own velocity (OwnVelocityEstimator: GPS Doppler / PDR / stationary),
    /// east/north m/s. Preferred over the pedometer-only source when set; nil answer = no estimate right now.
    var ownVelocityProvider: (() -> (east: Double, north: Double)?)?

    /// UWB-GUIDED-TURN (defect 1): the arrow this screen draws is LATCHED. `RangeRateBearingTracker.bearing()` is a
    /// windowed number with a 2 s freshness gate, which is right for a number and wrong for an arrow: a bearing that
    /// appears and is retracted in the next window reads as a bug. This holds a recovered bearing for the current
    /// peer until one of four explicit rules fires (`BearingLatch`). Nil when the range-rate path is off.
    private var latch: BearingLatch?
    /// The walker's own PDR travel since Find opened, metres (`OwnVelocitySource.travelM`). The latch's travel rule
    /// and the guidance's WALKING floor are measured on it, so it is read at observation time rather than pushed.
    var ownTravelProvider: (() -> Double)?
    /// DEBUG instrumentation: an arrow was obtained / dropped, so the next field run is numbers, not impressions.
    var onArrowObtained: ((BearingLatch.Held) -> Void)?
    var onArrowInvalidated: ((BearingLatch.Invalidation) -> Void)?
    #if DEBUG
    /// FIND-DIRECTION-TELEMETRY (task b38e79f6): the OBTAINED-arrow record, filled as far as this call site can fill
    /// it — bearing, sigma, the two candidate bearings and their margin, the signed range rate, the window's shape,
    /// the peer distance, the source and the live heading. `AppState` completes it with what only it knows (both
    /// heading references and the declination, the guidance turn, the session ordinal) and writes `find_bearing`.
    ///
    /// A separate callback rather than more arguments on `onArrowObtained`, so the four UWB-GUIDED-TURN events keep
    /// their pinned shapes and a caller that only wants `arrow_obtained` does not have to know this exists.
    var onArrowBearing: ((FindBearingEvent.Inputs) -> Void)?
    #endif


    /// The clock the latch measures its TTL on: monotonic uptime in milliseconds, never wall time, so a system clock
    /// change can neither resurrect nor expire a held arrow. AppState's timer tick passes the same clock.
    static func latchNowMs() -> Int64 { Int64((ProcessInfo.processInfo.systemUptime * 1000).rounded()) }

    /// Active fresh `.uwb` sources keyed by friend `userId` (empty whenever no fresh NI fix exists).
    private(set) var uwbSources: [Data: RadarDirectionSource] = [:]
    /// Called whenever `uwbSources` or `state` changes (e.g. to refresh `AppState.radarDirectionSources`).
    var onChange: (() -> Void)?
    /// FIND-DISTANCE-TRUTH: the camera-assistance value the running `NISession` was configured with, reported once per
    /// session so the Find path logs the same accuracy-affecting choice the DEBUG spike logs.
    var onCameraAssistanceDecision: ((_ cameraAssistance: Bool) -> Void)?

    init(
        ranging: PrecisionRanging,
        isPairedFriend: @escaping (Data) -> Bool,
        rangeRateEnabled: Bool = false
    ) {
        self.ranging = ranging
        self.isPairedFriend = isPairedFriend
        self.rangeRate = rangeRateEnabled ? RangeRateBearingTracker() : nil
        self.pedometer = rangeRateEnabled ? PedometerVelocitySource() : nil
        self.latch = rangeRateEnabled ? BearingLatch() : nil
        self.ranging.onChange = { [weak self] in
            self?.syncFromRanging()
        }
        self.ranging.onConfiguration = { [weak self] cameraAssistance in
            self?.onCameraAssistanceDecision?(cameraAssistance)
        }
    }

    /// Production convenience constructor: disabled unless `linkup.radar2Uwb.v1` is set in `defaults`.
    convenience init(
        userDefaults: UserDefaults = .standard,
        exchange: AuthenticatedRangingExchange? = nil,
        isPairedFriend: @escaping (Data) -> Bool
    ) {
        let enabled = RadarUWBPolicy.isEnabled(in: userDefaults)
        let ranging = PrecisionRanging(
            native: NearbyInteractionPeerRanging(),
            exchange: exchange,
            enabled: enabled
        )
        self.init(
            ranging: ranging,
            isPairedFriend: isPairedFriend,
            // Find mode starts a session regardless of `linkup.radar2Uwb.v1` (r6 `startFind`), so the range-rate
            // arrow is gated on its own key: it is a different claim about the same session.
            rangeRateEnabled: RangeRateBearingPolicy.isEnabled(in: userDefaults)
        )
    }

    var isEnabled: Bool { ranging.isEnabled }
    var state: PrecisionRanging.State { ranging.state }
    var activeFriendID: Data? { ranging.selectedFriend }

    /// True when the radar can offer the UWB precision toggle for `friendID` (flag ON, paired,
    /// hardware + authenticated exchange available).
    func canStartPrecision(for friendID: Data) -> Bool {
        ranging.isEnabled
            && isPairedFriend(friendID)
            && ranging.isHardwareAvailable
            && ranging.isExchangeAvailable
    }

    func hasConsent(for friendID: Data) -> Bool {
        ranging.hasConsent(for: friendID)
    }

    /// True when the friend currently has a fresh NI precision observation and should show the "Precise" badge.
    func showsPreciseBadge(for friendID: Data) -> Bool {
        ranging.state == .precision
            && ranging.selectedFriend == friendID
            && uwbSources[friendID] != nil
    }

    /// Record explicit per-friend in-memory consent. Unpaired peers are ignored; revoking stops an active session.
    func setConsent(_ granted: Bool, for friendID: Data) {
        guard !granted || isPairedFriend(friendID) else { return }
        ranging.setConsent(granted, for: friendID)
        syncFromRanging()
    }

    /// Start a Nearby Interaction session for a paired, consented friend while the Radar is visible.
    func start(for friendID: Data) async {
        guard isRadarVisible, isPairedFriend(friendID) else {
            stop()
            return
        }
        await ranging.start(friendID: friendID)
        syncFromRanging()
    }

    func stop() {
        ranging.stop()
        rangeRate?.reset()
        latch?.reset()
        pedometer?.stop()
        syncFromRanging()
    }

    /// r6 Find mode (9ba33e47): iPhone↔iPhone NI session ONLY while Find is open, regardless of the
    /// `linkup.radar2Uwb.v1` flag. Opening Find is the consent for that friend; closing it withdraws it.
    /// Still needs NI hardware and an authenticated token exchange (inert while `exchange` is nil).
    func startFind(for friendID: Data) async {
        guard isPairedFriend(friendID) else { return }
        ranging.setConsent(true, for: friendID)
        // UWB-DIRECTION-ALGO: the range-rate solver needs the walker's own velocity, so the pedometer runs for
        // exactly as long as the Find session does (and is inert when it has no motion permission).
        pedometer?.start()
        // UWB-GUIDED-TURN: a new Find session holds no arrow and no traveller baseline.
        rangeRate?.reset()
        latch?.reset()
        await ranging.start(friendID: friendID, ignoringFlag: true)
        syncFromRanging()
        // UWB-TOKEN-RACE (field b9bbdee): the first phone to open Find used to give up for good after one 8 s wait
        // if the friend had not opened Find yet. While Find stays open for this friend, retry an attempt that
        // ended because the peer's token did not arrive; each retry mints a fresh session, so the token we answer
        // with always belongs to a live one.
        // Review B (RB-1): the loop also watches a session that is running — it may end later (silent, lost) while
        // Find is still open, and then it is retried the same way.
        var attempt = 1
        while !Task.isCancelled, ranging.hasConsent(for: friendID), attempt < PrecisionRanging.findMaxAttempts {
            try? await Task.sleep(nanoseconds: UInt64(PrecisionRanging.findRetryDelaySec * 1_000_000_000))
            guard !Task.isCancelled, ranging.hasConsent(for: friendID) else { break }
            switch ranging.state {
            case .negotiating, .waiting, .precision:
                continue
            case .denied:
                return
            case .bluetooth:
                guard PrecisionRanging.shouldRetryFind(attempt: attempt,
                                                       consented: true,
                                                       state: .bluetooth,
                                                       lastRefusal: ranging.lastStartRefusal) else { return }
                attempt += 1
                await ranging.start(friendID: friendID, ignoringFlag: true)
                syncFromRanging()
            }
        }
    }


    func stopFind(for friendID: Data) {
        ranging.setConsent(false, for: friendID)
        ranging.stop()
        rangeRate?.reset()
        latch?.reset()
        pedometer?.stop()
        syncFromRanging()
    }

    /// FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6): re-attempt the Find session's NI start when it has no
    /// session behind it — the seam every non-tap surface calls.
    ///
    /// # Why this exists
    ///
    /// `startFind` runs exactly once per Find session (`AppState.startFind` is its only caller). If that one attempt
    /// was refused at the gate (`ni_unavailable_state` — the exact state a phone is in when Find is tapped while the
    /// app is still launching or coming back from the background) or the session died later
    /// (`PrecisionRangingEvent.lost` → `stop()`), the Find session stays open with **no** ranging for its whole
    /// lifetime: guidance keeps ticking (`prompt_state_changed`), the peer keeps sending `RANGE` token requests this
    /// phone cannot answer (no `NISession` → no local token), and the `find_gate` record that would name the refusal
    /// is the one from before, never a new one. That is the 09:03–09:06 trace: an open Find session, zero ranging,
    /// zero `find_gate`, the opener retrying every ~9 s into a phone that has nothing to answer with.
    ///
    /// # What it does
    ///
    /// Nothing but re-enter the **same consent + gate path** `RadarView.openFind` reaches:
    /// `setConsent(true)` + `ranging.start(ignoringFlag: true)`, which writes exactly one `find_gate` record per
    /// attempt (`PrecisionRanging.record`). It refuses to do anything when a session already exists
    /// (`negotiating`/`waiting`/`precision`) or the peer denied (`.denied` — the peer said no; only a fresh Find may
    /// ask again), and it is a no-op for an unpaired friend. The rate bound lives in the pure rule the app layer
    /// applies (`FindRangingKeepalive.shouldAttempt`), so this seam stays trivially safe to call from a 1 s tick.
    ///
    /// The resets `startFind` performs (range-rate window, latch, pedometer) are no-ops in the only state this
    /// method runs in: with no session, the latch's TTL (`BearingLatch.ttlMs`, 3 s of no peer range) has already
    /// dropped any hold, so nothing a retry touches is still live.
    func ensureFindRanging(for friendID: Data) async {
        guard isPairedFriend(friendID) else { return }
        guard ranging.state == .bluetooth else { return }
        await startFind(for: friendID)
    }

    func setRadarVisible(_ visible: Bool) {
        isRadarVisible = visible
        if !visible {
            stop()
        }
    }

    #if DEBUG
    /// UWB-FIND-TOKEN (DEBUG wiring): forwards the local session token to the exchange so a peer's `RANGE` request
    /// can be answered with the token of the `NISession` that is actually running. Nothing calls this outside a
    /// DEBUG build, and the exchange never stores a token on disk.
    func setLocalTokenHandler(_ handler: ((Data, Data) -> Void)?) {
        ranging.onLocalToken = handler
    }

    /// UWB-TOKEN-RACE: forwards "the session behind the last token ended" to the exchange.
    func setLocalTokenRetractHandler(_ handler: (() -> Void)?) {
        ranging.onLocalTokenRetracted = handler
    }

    /// UWB-FIND-GATE-DIAG: one value per Find start attempt (which condition refused, and the capability answers that
    /// produced it), forwarded to the app so it can write the `find_gate` record. DEBUG only, like the event.
    func setGateDiagnosticSink(_ sink: ((PrecisionRanging.GateDiagnostic) -> Void)?) {
        ranging.onGateDiagnostic = sink
    }
    #endif

    /// UWB-FIND-GATE-DIAG: the ranging gate's state for the Find-path debug line — the last refusal and its age, the
    /// capability answers, and the exchange's separate token-refusal word. Reads only; starts nothing.
    var rangingDiagnostics: PrecisionRanging.Diagnostics { ranging.diagnostics }

    func handleAppBackground() {
        isRadarVisible = false
        stop()
    }

    func handleFriendUnpaired(_ friendID: Data) {
        ranging.setConsent(false, for: friendID)
        syncFromRanging()
    }

    /// Recomputes world bearing for any active UWB observation when compass heading or device tilt updates.
    ///
    /// `pitchRadians` is now OPTIONAL and nil means "ask the attitude provider": passing a number keeps the old
    /// behaviour (a fixed assumption, which is what the pre-fix call sites and tests used), nil takes the measured
    /// gravity when one is available and degrades to the 45° constant when it is not.
    func updateHeading(degrees: Double, pitchRadians: Double? = nil) {
        headingDegrees = degrees
        if let pitchRadians {
            attitude = .assumed(pitchRadians: pitchRadians)
        } else if let gravity = deviceGravityProvider?() {
            attitude = .fromGravity(x: gravity.x, y: gravity.y, z: gravity.z)
        } else {
            attitude = .defaultAssumed
        }
        if degrees.isFinite { hasHeading = true }
        if ranging.state == .precision {
            syncFromRanging()
        }
    }

    /// Sets the attitude directly (the gravity stream can arrive between heading ticks) and recomputes.
    func updateAttitude(_ attitude: UWBDeviceAttitude) {
        self.attitude = attitude
        if ranging.state == .precision {
            syncFromRanging()
        }
    }

    /// `pitch measured 37 deg` / `pitch assumed 45 deg` for the DEBUG Find-path line, so a field tester can see which
    /// source produced the arrow on this tick.
    var pitchDebugLabel: String { attitude.debugLabel }

    /// `measured 37 deg` / `assumed 45 deg`: the value half, which is what the one-line Find diagnostics read.
    var pitchDebugValue: String { attitude.debugValue }

    /// True when the pitch behind the current azimuth is a real gravity sample rather than the constant.
    var isPitchMeasured: Bool { attitude.isMeasured }

    /// UWB-FIND-TOKEN: the live NI fix for `friendID` as the Find compass needs it — absolute bearing (heading +
    /// the OS's relative azimuth), the OS distance, and the honest `±` sigma. `nil` unless this friend is the
    /// current NI peer with a fresh observation that carries a measured direction: a distance-only fix (peer
    /// outside the NI field of view) never produces a bearing here, and `AppState.radar6PlotCore` keeps showing it
    /// as a precise distance with no arrow.
    func bearingFix(for friendID: Data) -> UWBFindFix? {
        // FIND-DISTANCE-TRUTH (task 727cf0a4): the Find fix is built from the LAST sample with its age, not from the
        // 2 s fresh-only estimate. A gap then shows an old number and its age instead of a blank, which is what the
        // spike has always done. The bearing is the part that must be fresh: an angle from a sample the session
        // stopped refreshing is refused below, while the distance stays.
        guard ranging.selectedFriend == friendID,
              isPairedFriend(friendID),
              let sample = ranging.lastSample(for: friendID) else {
            return nil
        }
        let observation = sample.observation
        let meters = Double(observation.meters)
        guard meters.isFinite, meters >= 0 else { return nil }
        let sigma = observation.bearingSigmaDeg ?? UWBBearingSigma.maximumDegrees
        let fresh = !sample.isStale(staleAfter: ranging.staleAfter)
        let fix = UWBFindFix(
            bearingDeg: .nan,
            distanceM: meters,
            bearingSigmaDeg: sigma,
            ageSeconds: sample.ageSeconds
        )
        guard fresh,
              let direction = observation.direction,
              let relativeAzimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: attitude) else {
            // FIND-DIRECTION-UI-TRUTH (task b38e79f6): no native direction — the 15 Pro / 15 Pro Max case, where
            // `uwb_caps` logs `direction=false, precise_distance=true`. The RANGE still arrives, so our own
            // range-rate solver can have a bearing for this friend in `latch` (filled by `directionSource` below),
            // and until this branch existed that solved angle never reached the Find screen: `bearingFix` returned a
            // distance-only fix, `UWBFindFeed.plot` marked it `bearingKnown: false`, and Find said "Direction unknown
            // here" while the friend's radar plot carried an arrow from the same radio.
            //
            // The held angle is handed over with TWO ages, which is the whole point of `bearingAgeSeconds`: the
            // distance is as old as the sample, the ANGLE is as old as the hold. `UWBFindFeed.plot` withdraws the
            // angle past `FindArrowTruth.solvedHoldMaxAgeSec`, so a stopped walker loses the arrow instead of
            // keeping a frozen one.
            if let held = latch?.held,
               let age = latch?.heldAgeSec(nowMs: Self.latchNowMs()) {
                let heldSigma = latch?.sigmaDeg(for: friendID.hexString) ?? held.sigmaDeg
                return UWBFindFix(
                    bearingDeg: RadarDirectionMath.normalizeDegrees(held.bearingDeg),
                    distanceM: meters,
                    bearingSigmaDeg: max(UWBBearingSigma.minimumDegrees, heldSigma),
                    ageSeconds: sample.ageSeconds,
                    bearingAgeSeconds: age,
                    bearingOrigin: .solved
                )
            }
            // Distance-only (or stale) fix: a precise distance that may not point (F2/REQ-C). Never nil here - the
            // number is still a measurement; only the arrow is withheld.
            return fix
        }
        // UWB-MEASURED-PITCH: recompute the sigma from the attitude in use. The OS-derived value was computed against
        // the 45-degree assumption (NearbyInteractionPeerRanging), so keeping it here would draw a 10-degree-assumption
        // wedge around a measured-pitch bearing - wide in the wrong places, narrow in the wrong places, and dishonest
        // in both directions.
        let measuredSigma = UWBBearingSigma.degrees(from: direction, attitude: attitude)
            ?? observation.bearingSigmaDeg
            ?? UWBBearingSigma.maximumDegrees
        return UWBFindFix(
            bearingDeg: RadarDirectionMath.normalizeDegrees(headingDegrees + relativeAzimuth),
            distanceM: meters,
            bearingSigmaDeg: measuredSigma,
            ageSeconds: sample.ageSeconds,
            // A measured angle is as fresh as its sample: the OS took it in the same sample the distance came from,
            // so the two ages are the same number and nothing changes for a phone whose `direction` is real.
            bearingAgeSeconds: sample.ageSeconds,
            bearingOrigin: .measured
        )
    }

    /// The `±` sigma the Find wedge is drawn from. A native azimuth carries the OS-derived sigma; a LATCHED
    /// range-rate bearing carries the solver's own, so the arrow is drawn as wide as the recovery actually was
    /// instead of as a zero-width line. `nil` when there is no live observation at all, which keeps
    /// `Radar6.plotUWB` on its historical `haloM: 0` default.
    func bearingSigmaDegrees(for friendID: Data) -> Double? {
        guard ranging.state == .precision,
              ranging.selectedFriend == friendID,
              let observation = ranging.estimate(for: friendID) else { return nil }
        if let direction = observation.direction,
           let measured = UWBBearingSigma.degrees(from: direction, attitude: attitude) {
            return measured
        }
        if let native = observation.bearingSigmaDeg { return native }
        return latch?.sigmaDeg(for: friendID.hexString)
    }

    /// The bearing the latch is holding for `friendID`, or nil. Diagnostics only (DEBUG screen / instrumentation):
    /// the plot itself reads it through `directionSource`.
    func latchedBearing(for friendID: Data) -> BearingLatch.Held? {
        guard let held = latch?.held, held.peerKey == friendID.hexString else { return nil }
        return held
    }

    /// How old the latched bearing for `friendID` is, seconds, or `nil` when nothing is held for it.
    ///
    /// FIND-DIRECTION-UI-TRUTH (task b38e79f6): the DEBUG Find-path line prints this next to `arrow held`, because
    /// "the arrow was on screen" and "the arrow was on screen pointing where the friend was eight seconds ago" are
    /// the same string otherwise.
    func latchedBearingAgeSec(for friendID: Data) -> Double? {
        guard let held = latch?.held, held.peerKey == friendID.hexString else { return nil }
        return latch?.heldAgeSec(nowMs: Self.latchNowMs())
    }

    /// Merges active UWB sources into `AppState.radarDirectionSources` in place without disturbing
    /// `.gps` entries owned by RADAR-3:
    /// - Active `.uwb` entries with a finite bearing override any existing `.gps` / `.rssiOnly` entry (`uwb > gps > rssi`).
    /// - Active `.uwb` entries with a `NaN` bearing (NI distance-only outside FOV) keep the reliable GPS bearing
    ///   (from `gpsFallback` or an existing `.gps` entry in `sources`) while taking the precise distance from UWB.
    /// - Stale/ended `.uwb` entries are removed so RADAR-3's next refresh restores `.gps` (or `.rssiOnly`).
    /// - `.gps` entries for other friends are never modified or cleared.
    func applyToRadarDirectionSources(
        _ sources: inout [Data: RadarDirectionSource],
        gpsFallback: (Data) -> RadarDirectionSource? = { _ in nil }
    ) {
        for (friendID, existing) in sources {
            if case .uwb = existing, uwbSources[friendID] == nil {
                sources.removeValue(forKey: friendID)
            }
        }
        for (friendID, uwbSource) in uwbSources {
            let existingGPS: RadarDirectionSource?
            if case .gps = sources[friendID] {
                existingGPS = sources[friendID]
            } else {
                existingGPS = nil
            }
            let gps = gpsFallback(friendID) ?? existingGPS
            if let merged = RadarDirectionPrecedence.merge(
                uwb: uwbSource,
                gps: gps,
                deviceHeadingDegrees: headingDegrees
            ) {
                sources[friendID] = merged
            }
        }
    }

    /// Resolves the final `RadarDirectionSource` for `friendID` with precedence `UWB > GPS > RSSI`.
    func effectiveDirectionSource(
        for friendID: Data,
        gpsFallback: RadarDirectionSource?,
        rssiDistanceMeters: Double,
        deviceHeadingDegrees: Double
    ) -> RadarDirectionSource {
        // Re-check freshness synchronously in case the clock advanced past `staleAfter` between timer ticks.
        let freshUWB: RadarDirectionSource?
        if ranging.state == .precision,
           let obs = ranging.estimate(for: friendID) {
            freshUWB = directionSource(for: obs, friendID: friendID)
        } else {
            freshUWB = nil
        }
        return RadarDirectionPrecedence.resolve(
            uwb: freshUWB,
            gps: gpsFallback,
            rssiDistanceMeters: rssiDistanceMeters,
            deviceHeadingDegrees: deviceHeadingDegrees
        )
    }

    private func syncFromRanging() {
        var next: [Data: RadarDirectionSource] = [:]
        // DIRFRAME (task b38e79f6): read the sample WITH its age, so the range-rate solver can stamp the range
        // with the instant it was measured instead of the instant this function happened to run. `syncFromRanging`
        // is called from every heading callback and every gravity tick as well as from every observation, and a
        // re-read of one observation must not become a second range sample (see `RangeRateBearingTracker.note`).
        if ranging.state == .precision,
           let friendID = ranging.selectedFriend,
           isPairedFriend(friendID),
           let sample = ranging.lastSample(for: friendID),
           !sample.isStale(staleAfter: ranging.staleAfter),
           let source = directionSource(for: sample.observation, friendID: friendID,
                                        ageSeconds: sample.ageSeconds) {
            next[friendID] = source
        }
        uwbSources = next
        onChange?()
    }

    /// UWB-DIRECTION-ALGO (563ada23): THE CALL SITE. The UWB direction source for one observation.
    ///
    /// A native direction is used whenever the platform measured one. When it did not — `direction == nil`, which
    /// on our phones is every session without camera assistance, because `uwb_caps` logs
    /// `direction=false, camera_assistance=true` — the peer RANGE is fed to the range-rate solver together with
    /// the walker's own velocity, and a recovered bearing fills in the arrow the platform could not produce.
    ///
    /// Nothing is invented. With no recovered bearing the source stays distance-only (`NaN` bearing), which the
    /// Find screen already renders as "look around"; and if the walker is standing still, or the friend looks
    /// stationary because no peer velocity ever arrived, the solver refuses and this returns the same
    /// distance-only source it would have returned before.
    private func directionSource(for observation: PrecisionObservation, friendID: Data,
                                 ageSeconds: Double = 0) -> RadarDirectionSource? {
        let native = UWBDirectionMath.directionSource(
            from: observation,
            deviceHeadingDegrees: headingDegrees,
            attitude: attitude
        )
        guard let native else { return nil }
        guard case let .uwb(bearing, distance) = native else { return native }
        // A finite bearing is the platform's own measurement: it wins, and no work is done. Any latched range-rate
        // bearing is dropped, so a bearing recovered from the radio can never resurface after the OS started
        // measuring a better one.
        if bearing.isFinite {
            latch?.reset()
            return native
        }
        guard let rangeRate else { return native }
        // x is EAST and y is NORTH — the convention core/ranging/velocity_bearing.mjs and the Swift port share.
        let velocity: (x: Double, y: Double)
        if let provider = ownVelocityProvider {
            guard let v = provider(), v.east.isFinite, v.north.isFinite else { return latchedOr(native) }
            velocity = (x: v.east, y: v.north)
        } else {
            guard let pedometer, hasHeading, headingDegrees.isFinite else { return latchedOr(native) }
            let speed = pedometer.speedMps
            let headingRad = headingDegrees * Double.pi / 180
            guard speed.isFinite, speed >= 0 else { return latchedOr(native) }
            velocity = (x: speed * sin(headingRad), y: speed * cos(headingRad))
        }
        rangeRate.note(rangeMeters: Double(distance), velocity: velocity, ageSeconds: ageSeconds)
        // Defect 1: the arrow is what the LATCH holds, never the tracker's last window directly. `solve` only fills
        // an empty latch; a held arrow is not replaced while it is still valid (see `BearingLatch.update`).
        let solved = rangeRate.bearing().map {
            BearingLatch.Candidate(bearingDeg: $0.bearingDeg, sigmaDeg: $0.sigmaDeg)
        }
        let travel = ownTravelProvider?() ?? 0
        let before = latch?.held
        let invalidation = latch?.update(
            nowMs: Self.latchNowMs(),
            peerKey: friendID.hexString,
            rangeM: Double(distance),
            travelM: travel,
            solve: solved
        )
        if let invalidation { onArrowInvalidated?(invalidation) }
        if let obtained = latch?.held, obtained != before { onArrowObtained?(obtained) }
        #if DEBUG
        // FIND-DIRECTION-TELEMETRY: ONE record per OBTAINED arrow — i.e. exactly when the latch's held bearing changed,
        // which is the same condition `arrow_obtained` fires on — but carrying the candidate pair the solver passed
        // over. `rangeRateOutcome` is the last window's own numbers, so this describes the solve the arrow came from
        // rather than a fresh guess about it.
        if let obtained = latch?.held, obtained != before, let emit = onArrowBearing {
            // `rangeRate` is the non-optional `guard let` binding above; Xcode rejects `?.` on it
            // (613d566 / FIND-COMPASS-TAB-STARTFIND both fixed the same line).
            let outcome: RangeRateBearingTracker.Outcome? = rangeRate.outcome
            let age = max(0, Self.latchNowMsSeconds() - (outcome?.takenAt ?? Self.latchNowMsSeconds()))
            emit(FindBearingEvent.Inputs(
                bearingDeg: obtained.bearingDeg,
                headingDeg: headingDegrees.isFinite ? headingDegrees : nil,
                sigmaDeg: obtained.sigmaDeg,
                candidates: outcome?.candidates,
                rangeRateMps: outcome?.rangeRateMps,
                travelM: travel,
                windowTurnDeg: outcome?.windowTurnDeg,
                windowTravelM: outcome?.windowTravelM,
                arrowAgeSeconds: age,
                fresh: age < RangeRateBearingTracker.freshness,
                distanceM: Double(distance),
                source: Self.sourceName(outcome),
                pairs: outcome?.nPairs ?? 0,
                pitch: attitude.debugValue
            ))
        }
        #endif
        return latchedOr(native)
    }

    #if DEBUG
    /// The wall the arrow leans on, in seconds on the same monotonic clock the latch uses.
    static func latchNowMsSeconds() -> Double { Double(latchNowMs()) / 1000 }

    /// `native` | `velocity` | `none`. This is the answer to "did the OS measure this, or did our own-velocity solver
    /// recover it?" — the first question a wrong-direction report has to settle, because on an iPhone 15 Pro the
    /// answer for every arrow so far is `velocity` and a native-shaped answer would mean the hardware changed.
    static func sourceName(_ outcome: RangeRateBearingTracker.Outcome?) -> String {
        guard let outcome, outcome.isUsable else { return RangeRateBearing.Source.none.rawValue }
        return RangeRateBearing.Source.velocity.rawValue
    }
    #endif

    /// The latched bearing as a direction source, or `native` (a distance-only UWB ring) when nothing is held.
    private func latchedOr(_ native: RadarDirectionSource) -> RadarDirectionSource {
        guard let held = latch?.held else { return native }
        guard case let .uwb(_, distance) = native else { return native }
        return .uwb(bearingDegrees: held.bearingDeg, distanceMeters: distance)
    }

    /// One latch tick with no new observation: rule 3 (the TTL) fires when the peer's ranges stopped arriving, and
    /// the sources are re-synced so the arrow actually disappears instead of lingering on screen. AppState calls this
    /// from the 1 s radar tick, because a session that stops ranging sends no `onChange` to run it.
    func tickBearingLatch(travelM: Double) {
        guard latch?.held != nil else { return }
        let invalidation = latch?.update(
            nowMs: Self.latchNowMs(),
            peerKey: nil,          // a timer tick makes no identity claim
            rangeM: nil,           // and carries no measurement
            travelM: travelM,
            solve: nil
        )
        guard let invalidation else { return }
        onArrowInvalidated?(invalidation)
        syncFromRanging()
    }

    /// Whatever the last range-rate window decided, usable or not. Nil when the feature is off. The Find screen
    /// can use `reason` to say why there is no arrow instead of silently showing nothing.
    var rangeRateOutcome: RangeRateBearingTracker.Outcome? { rangeRate?.outcome }

    #if DEBUG
    /// DEBUG seam (the `setDemoBlockedPeer` pattern): drive the range-rate arrow without UWB hardware.
    func debugInjectRangeRateBearing(_ bearingDeg: Double?, sigmaDeg: Double?, reason: String = "") {
        rangeRate?.debugInject(bearingDeg: bearingDeg, sigmaDeg: sigmaDeg, reason: reason)
    }
    #endif
}
