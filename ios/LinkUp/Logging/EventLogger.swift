import Foundation

// MARK: - LOG-v1 Event Names & Detail Values

/// The 14 event names of the LinkUp `LOG-v1` Gate 2 evidence schema, plus `relay_stats` from the additive TE-0
/// relay-counters addendum (`docs/spec/LOG-v1-relay-counters.md`; Gate 2 tooling ignores unknown events).
public enum LogEventName: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case advStart = "adv_start"
    case scanStart = "scan_start"
    case peerSeen = "peer_seen"
    case gattConnect = "gatt_connect"
    case gattDisconnect = "gatt_disconnect"
    case txFrame = "tx_frame"
    case txDone = "tx_done"
    case rxFrame = "rx_frame"
    case drop = "drop"
    case deliver = "deliver"
    case relayEnqueue = "relay_enqueue"
    case receiptRx = "receipt_rx"
    case bcastVerify = "bcast_verify"
    case hllEstimate = "hll_estimate"
    case relayStats = "relay_stats"
    /// BUG d8aae86b: LOW-2 responder SAS prompt lifecycle (shown / confirmed / declined / timeout).
    case pairingPrompt = "pairing_prompt"
    /// PAIR-ACK (field bug fe31fd99 / 362c3875): a `FRIEND_ACK` was queued for an initiator we may not be able
    /// to reach. `detail.had_identified_link` says whether the responder already had an `IDENTITY`-identified
    /// peripheral for that peer (the field logs showed `false`, which is why the ACK never left).
    case pairingAckQueued = "pairing_ack_queued"
    /// PAIR-ACK: the queued `FRIEND_ACK` actually left the phone, with the delivery path that carried it
    /// (`same-link` | `pull` | `identity-connect`) and the time since it was queued.
    case pairingAckTxPath = "pairing_ack_tx_path"
    /// PAIR-ACK-STALE-BOND (632ae482): a connect to a peripheral in the 60 s stale-bond backoff was allowed early
    /// because a pairing delivery is urgent. `detail.attempt` counts such retries on that peripheral.
    case pairingAckRetry = "pairing_ack_retry"
    /// LOC-FAR (6db53ab1): one r6 GPS point as buckets (halo, GPS distance, fresh RSSI, label, RSSI override).
    /// Never coordinates (LOC-FUSE §8).
    case radarPlot = "radar_plot"
    #if DEBUG
    /// SPIKE-COPY-RESULTS (task b3f7d823): one Nearby Interaction sample from the two-phone UWB debug spike
    /// (`docs/ops/IOS-UWB-SPIKE.md` §4.2). Additive LOG-v1 event under the same addendum rules as
    /// `relay_stats`/`radar_plot`: Gate 2 tooling ignores an `ev` it does not grade
    /// (`docs/spec/LOG-v1-relay-counters.md`). `#if DEBUG` because the spike — the only writer — does not exist
    /// in a release build. Detail: `distance_cm`, `has_direction`, `age_ms`, and nothing else.
    case uwbSample = "uwb_sample"
    #endif
    /// UWB-CAPS: once per launch, what this phone's Nearby Interaction hardware reports (no peer, no coordinates).
    case uwbCaps = "uwb_caps"
    /// OWN-VELOCITY: the phone's own velocity estimate while Find is open (≤ 1/s), as buckets only: `speed_b`,
    /// `source` (gps | pdr | stationary), `hdg_acc_b`, `sigma_b`. Never coordinates, never a raw course.
    case velocitySample = "velocity_sample"
    #if DEBUG
    /// FIND-X-BUTTON-HANG (task aeb2124f): one record per step of leaving Find — `close_tap` (the handler ran),
    /// `stop_begin` / `stop_end` (the blocking teardown, with `elapsed_ms`), `stop_noop` (a tap that found Find
    /// already closed, which is what a second tap during teardown becomes) and `stop_skipped` (a queued teardown that
    /// belonged to a session a newer Find already replaced). Detail is `phase`, `friend_present`, `turn_active` and,
    /// when known, `elapsed_ms` — booleans, a phase name and a duration, never a peer id and never a token.
    ///
    /// Additive LOG-v1 event under the `uwb_exchange` addendum rules (`docs/spec/LOG-v1-relay-counters.md`): an
    /// existing name keeps its meaning, and Gate 2 tooling ignores an `ev` it does not grade. It is a new name rather
    /// than a phase on `find_gate` because `find_gate` means "a Find start attempt and the condition that refused it",
    /// and one tap in the field has to answer "handler ran / state was / teardown undid it" by itself.
    case findClose = "find_close"
    /// UWB-GUIDED-TURN instrumentation: the Find guidance state changed (`walking` | `turning` | `settled`). Written
    /// on CHANGE only, so it is self-rate-limiting. Additive LOG-v1 event under the `relay_stats` addendum rules.
    case promptStateChanged = "prompt_state_changed"
    /// UWB-FIND-TOKEN field diagnostics: one line per RANGE exchange step (request sent / deferred / answered /
    /// accepted / refused + reason, byte counts only). Never the token. DEBUG builds only.
    case uwbExchange = "uwb_exchange"
    /// UWB-GUIDED-TURN: the turn observed from the own-heading stream so far, in whole degrees (≤ 1/s). A field run
    /// can then answer "did the turn actually reach 60°?" instead of asking the tester what they thought they did.
    case turnAccumulatedDeg = "turn_accumulated_deg"
    /// UWB-GUIDED-TURN: a bearing was obtained and latched — `bearing`, `sigma`, `travel_cm`, and nothing that
    /// identifies the peer (the record's `peer` key stays null, as everywhere in this file).
    case arrowObtained = "arrow_obtained"
    /// UWB-GUIDED-TURN: a latched bearing was dropped, with the rule that dropped it: `peer_changed`,
    /// `distance_jumped`, `ttl_expired`, `travelled`.
    case arrowInvalidated = "arrow_invalidated"
    /// UWB-FIND-GATE-DIAG (task e97f4f81): one record per Find start attempt, saying whether the Nearby Interaction
    /// session started and, when it did not, WHICH condition refused (`flag_off` … `peer_token_refused`) with the
    /// capability answers that produced it. Additive LOG-v1 event under the `uwb_exchange` addendum rules
    /// (`docs/spec/LOG-v1-relay-counters.md`): an existing name keeps its meaning, and Gate 2 tooling ignores an `ev`
    /// it does not grade. Detail is a single token-free `line` (never a token, never a peer id).
    case findGate = "find_gate"
    /// FIND-DIRECTION-TELEMETRY (task b38e79f6): one record **per obtained Find arrow**, with the two candidate
    /// bearings the own-velocity solver could pick between, which one it drew, the margin between them, the walked
    /// path's curvature over the solve window, the signed range rate, and both heading references.
    ///
    /// Additive LOG-v1 event under the `uwb_exchange` addendum rules (`docs/spec/LOG-v1-relay-counters.md`): an
    /// existing name keeps its meaning, and Gate 2 tooling ignores an `ev` it does not grade. A new name rather than
    /// more keys on `arrow_obtained` because that event's three keys are pinned by `GuidedTurnLogTests`.
    /// `docs/ops/FIND-DIRECTION-TELEMETRY.md` is the reading guide. No peer id, no coordinates, no token.
    case findBearing = "find_bearing"
    #endif
    /// FIND-DISTANCE-TRUTH (task 727cf0a4): the Nearby Interaction configuration a session actually ran with —
    /// `camera_assistance` (bool) and `path` (`find`). Additive LOG-v1 event under the `relay_stats` addendum rules
    /// (Gate 2 ignores an `ev` it does not grade); booleans only, no token, no coordinates.
    ///
    /// It exists because the spike logs this choice and the Find path used to take the platform default silently:
    /// camera assistance changes what the radio measures, so the one accuracy-affecting setting must be visible in a
    /// field log rather than inferred from a build.
    case uwbConfig = "uwb_config"
}

/// Typed JSON value for the `detail` dictionary of a `LOG-v1` record.
public enum LogDetailValue: Encodable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case stringArray([String])

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .stringArray(value):
            try container.encode(value)
        }
    }
}

/// Single `LOG-v1` JSONL record.
///
/// Custom `encode(to:)` explicitly emits ALL 12 keys (`v`, `ts_ms`, `dev`, `os`, `ev`,
/// `msg_id`, `type`, `hop`, `src`, `dst`, `peer`, `detail`) with explicit JSON `null`
/// for optional fields that are `nil`.
public struct LogEventRecord: Encodable, Equatable, Sendable {
    public let v: Int
    public let tsMs: Int64
    public let dev: String
    public let os: String
    public let ev: LogEventName
    public let msgId: String?
    public let type: String?
    public let hop: Int?
    public let src: String?
    public let dst: String?
    public let peer: String?
    public let detail: [String: LogDetailValue]

    public enum CodingKeys: String, CodingKey {
        case v
        case tsMs = "ts_ms"
        case dev
        case os
        case ev
        case msgId = "msg_id"
        case type
        case hop
        case src
        case dst
        case peer
        case detail
    }

    public init(
        tsMs: Int64,
        dev: String,
        ev: LogEventName,
        msgId: String? = nil,
        type: String? = nil,
        hop: Int? = nil,
        src: String? = nil,
        dst: String? = nil,
        peer: String? = nil,
        detail: [String: LogDetailValue] = [:]
    ) {
        self.v = 1
        self.tsMs = tsMs
        self.dev = dev
        self.os = "ios"
        self.ev = ev
        self.msgId = msgId
        self.type = type
        self.hop = hop
        self.src = src
        self.dst = dst
        self.peer = peer
        self.detail = detail
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(tsMs, forKey: .tsMs)
        try container.encode(dev, forKey: .dev)
        try container.encode(os, forKey: .os)
        try container.encode(ev.rawValue, forKey: .ev)

        if let msgId {
            try container.encode(msgId, forKey: .msgId)
        } else {
            try container.encodeNil(forKey: .msgId)
        }

        if let type {
            try container.encode(type, forKey: .type)
        } else {
            try container.encodeNil(forKey: .type)
        }

        if let hop {
            try container.encode(hop, forKey: .hop)
        } else {
            try container.encodeNil(forKey: .hop)
        }

        if let src {
            try container.encode(src, forKey: .src)
        } else {
            try container.encodeNil(forKey: .src)
        }

        if let dst {
            try container.encode(dst, forKey: .dst)
        } else {
            try container.encodeNil(forKey: .dst)
        }

        if let peer {
            try container.encode(peer, forKey: .peer)
        } else {
            try container.encodeNil(forKey: .peer)
        }

        try container.encode(detail, forKey: .detail)
    }
}

// MARK: - EventLogger (Thread-Safe 5 MB Ring-Capped JSONL File)

/// Thread-safe, offline-only `LOG-v1` JSONL event logger backed by a ring-capped file
/// in the app's `Documents` directory (default cap: 5 MB).
public final class EventLogger {
    public static let defaultMaxBytes: Int = 5 * 1024 * 1024
    public static let defaultFileName: String = "linkup-events.jsonl"

    public let fileURL: URL
    public let maxBytes: Int
    public let deviceIdHex: String

    private let queue = DispatchQueue(label: "org.linkup.eventlogger.v1", qos: .utility)
    private let encoder: JSONEncoder

    /// Optional callback invoked after writes/clears with updated `(byteCount, lineCount)`.
    public var onStatsChanged: ((_ byteCount: Int, _ lineCount: Int) -> Void)?

    public init(
        deviceId: Data,
        fileURL: URL? = nil,
        maxBytes: Int = defaultMaxBytes
    ) {
        self.deviceIdHex = Self.hex16(deviceId)
        self.maxBytes = max(256, maxBytes)

        if let fileURL {
            self.fileURL = fileURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = docs.appendingPathComponent(Self.defaultFileName, isDirectory: false)
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        self.encoder = enc
    }

    // MARK: - Core File Operations

    /// Enqueues a `LOG-v1` record to be appended as one `\n`-terminated UTF-8 JSON line.
    public func log(_ record: LogEventRecord) {
        queue.async { [weak self] in
            self?.appendLocked(record)
        }
    }

    /// Blocks until all previously enqueued log writes have completed.
    public func flush() {
        queue.sync {}
    }

    /// Ensures the `.jsonl` file exists (even if empty) and returns its local URL for offline export.
    public func exportFileURL() -> URL {
        queue.sync {
            ensureFileExistsLocked()
            return fileURL
        }
    }

    /// Truncates the `.jsonl` file cleanly to 0 bytes.
    public func clear() {
        queue.sync {
            ensureParentDirectoryLocked()
            try? Data().write(to: fileURL, options: .atomic)
            onStatsChanged?(0, 0)
        }
    }

    /// Returns the current file size in bytes and number of JSONL event lines.
    public func stats() -> (byteCount: Int, lineCount: Int) {
        queue.sync {
            computeStatsLocked()
        }
    }

    // MARK: - Typed Helpers for All 14 LOG-v1 Events

    public func logAdvStart(nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .advStart,
            detail: [:]
        ))
    }

    public func logScanStart(nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .scanStart,
            detail: [:]
        ))
    }

    public func logPeerSeen(peerId: Data?, rssi: Int, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .peerSeen,
            peer: peerId.map(Self.hex16),
            detail: ["rssi": .int(rssi)]
        ))
    }

    public func logGattConnect(peerId: Data?, mtu: Int, writeSize: Int, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .gattConnect,
            peer: peerId.map(Self.hex16),
            detail: ["mtu": .int(mtu), "w": .int(writeSize)]
        ))
    }

    public func logGattDisconnect(
        peerId: Data?,
        reason: String,
        extra: [String: LogDetailValue] = [:],
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .gattDisconnect,
            peer: peerId.map(Self.hex16),
            detail: Self.merged(["reason": .string(reason)], extra)
        ))
    }

    public func logTxFrame(
        msgId: Data,
        type: String?,
        hop: Int?,
        srcId: Data?,
        dstId: Data?,
        peerId: Data,
        chunks: Int,
        maxHops: Int? = nil,
        nowMs: Int64? = nil
    ) {
        var detail: [String: LogDetailValue] = ["chunks": .int(chunks)]
        if let maxHops {
            detail["max_hops"] = .int(maxHops)
        }
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .txFrame,
            msgId: Self.hex16(msgId),
            type: type,
            hop: hop,
            src: srcId.map(Self.hex16),
            dst: dstId.map(Self.hex16),
            peer: Self.hex16(peerId),
            detail: detail
        ))
    }

    public func logTxDone(
        msgId: Data,
        type: String?,
        hop: Int?,
        srcId: Data?,
        dstId: Data?,
        peerId: Data,
        extra: [String: LogDetailValue] = [:],
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .txDone,
            msgId: Self.hex16(msgId),
            type: type,
            hop: hop,
            src: srcId.map(Self.hex16),
            dst: dstId.map(Self.hex16),
            peer: Self.hex16(peerId),
            detail: extra
        ))
    }

    public func logRxFrame(
        byteCount: Int,
        frame: LinkUpFrame? = nil,
        peerId: Data? = nil,
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .rxFrame,
            msgId: frame.map { Self.hex16($0.msgId) },
            type: frame.map { Self.frameTypeName($0.type) },
            hop: frame.map { Int($0.hopCount) },
            src: frame.map { Self.hex16($0.srcId) },
            dst: frame.map { Self.hex16($0.dstId) },
            peer: peerId.map(Self.hex16),
            detail: ["bytes": .int(byteCount)]
        ))
    }

    public func logDrop(
        reason: String,
        frame: LinkUpFrame? = nil,
        peerId: Data? = nil,
        extra: [String: LogDetailValue] = [:],
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .drop,
            msgId: frame.map { Self.hex16($0.msgId) },
            type: frame.map { Self.frameTypeName($0.type) },
            hop: frame.map { Int($0.hopCount) },
            src: frame.map { Self.hex16($0.srcId) },
            dst: frame.map { Self.hex16($0.dstId) },
            peer: peerId.map(Self.hex16),
            detail: Self.merged(["reason": .string(reason)], extra)
        ))
    }

    public func logDeliver(
        frame: LinkUpFrame,
        peerId: Data? = nil,
        nowMs: Int64? = nil
    ) {
        let traceHex = frame.hopTrace.map(Self.hex16)
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .deliver,
            msgId: Self.hex16(frame.msgId),
            type: Self.frameTypeName(frame.type),
            hop: Int(frame.hopCount),
            src: Self.hex16(frame.srcId),
            dst: Self.hex16(frame.dstId),
            peer: peerId.map(Self.hex16),
            detail: ["hop_trace": .stringArray(traceHex)]
        ))
    }

    public func logRelayEnqueue(
        frame: LinkUpFrame,
        peerId: Data? = nil,
        extra: [String: LogDetailValue] = [:],
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .relayEnqueue,
            msgId: Self.hex16(frame.msgId),
            type: Self.frameTypeName(frame.type),
            hop: Int(frame.hopCount),
            src: Self.hex16(frame.srcId),
            dst: Self.hex16(frame.dstId),
            peer: peerId.map(Self.hex16),
            detail: Self.merged(["max_hops": .int(Int(frame.maxHops))], extra)
        ))
    }

    public func logReceiptRx(
        frame: LinkUpFrame,
        peerId: Data? = nil,
        extra: [String: LogDetailValue] = [:],
        nowMs: Int64? = nil
    ) {
        var detail: [String: LogDetailValue] = [:]
        if let acked = frame.receiptAcknowledgedMsgId {
            detail["acked_msg_id"] = .string(Self.hex16(acked))
            // LOG-v1 relay-counters addendum name for the same value.
            detail["ack_msg_id"] = .string(Self.hex16(acked))
            detail["queue_pruned"] = .bool(true)
        }
        detail = Self.merged(detail, extra)
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .receiptRx,
            msgId: Self.hex16(frame.msgId),
            type: Self.frameTypeName(frame.type),
            hop: Int(frame.hopCount),
            src: Self.hex16(frame.srcId),
            dst: Self.hex16(frame.dstId),
            peer: peerId.map(Self.hex16),
            detail: detail
        ))
    }

    public func logBcastVerify(
        frame: LinkUpFrame,
        ok: Bool,
        keyId: UInt8,
        peerId: Data? = nil,
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .bcastVerify,
            msgId: Self.hex16(frame.msgId),
            type: Self.frameTypeName(frame.type),
            hop: Int(frame.hopCount),
            src: Self.hex16(frame.srcId),
            dst: Self.hex16(frame.dstId),
            peer: peerId.map(Self.hex16),
            detail: ["ok": .bool(ok), "key_id": .int(Int(keyId))]
        ))
    }

    public func logHLLEstimate(stage: String, estimate: Int, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .hllEstimate,
            detail: ["stage": .string(stage), "est": .int(estimate)]
        ))
    }

    /// TE-0 addendum `relay_stats`: cumulative relay counters, written every 60 s while the transport runs.
    public func logRelayStats(_ detail: [String: LogDetailValue], nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .relayStats,
            detail: detail
        ))
    }

    /// LOC-FAR `radar_plot` (LOC-FUSE §8): `detail` from `Radar6.logDetail`, buckets only, never coordinates.
    public func logRadarPlot(peerId: Data?, detail: [String: LogDetailValue], nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .radarPlot,
            peer: peerId.map(Self.hex16),
            detail: detail
        ))
    }

    #if DEBUG
    /// SPIKE-COPY-RESULTS `uwb_sample` (task b3f7d823, `docs/ops/IOS-UWB-SPIKE.md` §4.2): one UWB spike sample.
    ///
    /// `distanceB` is the raw distance the spike screen prints as `Distance (raw)`, **in integral centimetres** —
    /// the same resolution as the screen's `%.2f m`, kept integral so the JSONL stays cheap to grep and diff.
    /// `UWBSpikeSampleEvent.noFiniteDistance` (-1) means the OS reported no finite distance; it is never 0.
    /// `hasDirection` is whether the OS measured a bearing **for that sample**, not whether the screen would draw
    /// an arrow (`UWB-FINDING` REQ-C adds the 5 s hold and the gate on top). `ageMs` is how old that sample was
    /// when this record was written. No coordinates, no token, no peer id — see `UWBSpikeSampleEvent`'s comment.
    public func logUWBSample(distanceB: Int, hasDirection: Bool, ageMs: Int, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .uwbSample,
            detail: [
                UWBSpikeSampleEvent.distanceKey: .int(distanceB),
                UWBSpikeSampleEvent.hasDirectionKey: .bool(hasDirection),
                UWBSpikeSampleEvent.ageKey: .int(ageMs),
            ]
        ))
    }
    #endif

    /// OWN-VELOCITY `velocity_sample`: `detail` from `OwnVelocityEstimator.logBuckets`, buckets only.
    public func logVelocitySample(buckets: [String: String], nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .velocitySample,
            peer: nil,
            detail: buckets.mapValues { LogDetailValue.string($0) }
        ))
    }

    #if DEBUG
    // MARK: UWB-GUIDED-TURN instrumentation (DEBUG only)

    /// `prompt_state_changed`: the Find guidance state changed (`walking` | `turning` | `settled`). Emitted on CHANGE
    /// only by the caller, so the event rate is bounded by the state machine rather than by a timer.
    public func logPromptStateChanged(_ state: String, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .promptStateChanged,
            peer: nil,
            detail: [GuidedTurnLogEvent.stateKey: .string(state)]
        ))
    }

    /// `turn_accumulated_deg`: the rotation observed so far, in whole degrees (positive = clockwise). The caller
    /// rate-limits it to ≤ 1/s, the same as `velocity_sample`.
    public func logTurnAccumulatedDeg(_ deg: Double, nowMs: Int64? = nil) {
        let value = deg.isFinite ? Int(deg.rounded()) : 0
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .turnAccumulatedDeg,
            peer: nil,
            detail: [GuidedTurnLogEvent.degreesKey: .int(value)]
        ))
    }

    /// `arrow_obtained`: a bearing was latched. `travelM` is logged as `travel_cm` (integral centimetres) for the
    /// same reason `uwb_sample.distance_cm` is: `LogDetailValue` has no double, and whole metres would erase the
    /// sub-metre part of the latch's 3 m travel budget.
    public func logArrowObtained(bearingDeg: Double, sigmaDeg: Double, travelM: Double, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .arrowObtained,
            peer: nil,
            detail: [
                GuidedTurnLogEvent.bearingKey: .int(bearingDeg.isFinite ? Int(bearingDeg.rounded()) : 0),
                GuidedTurnLogEvent.sigmaKey: .int(sigmaDeg.isFinite ? Int(sigmaDeg.rounded()) : 0),
                GuidedTurnLogEvent.travelKey: .int(travelM.isFinite ? Int((travelM * 100).rounded()) : 0),
            ]
        ))
    }

    /// `arrow_invalidated`: the latch dropped a bearing. `reason` is a `BearingLatch.Invalidation.rawValue`.
    public func logArrowInvalidated(reason: String, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .arrowInvalidated,
            peer: nil,
            detail: [GuidedTurnLogEvent.reasonKey: .string(reason)]
        ))
    }

    /// `find_bearing` (FIND-DIRECTION-TELEMETRY, task b38e79f6): one obtained Find arrow, with the number the field
    /// report is actually about — the SECOND candidate bearing the solver passed over, and the cost margin it passed
    /// it over by. `detail` is built by `FindBearingEvent.detail(_:)`, which owns the key set and every sentinel.
    ///
    /// `peer` stays `nil` like every other record in this file: the detail carries `peer_open` (is the arrow's peer
    /// the friend Find is open for) instead, which is the identity the tester already has and nobody else does.
    public func logFindBearing(detail: [String: LogDetailValue], nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .findBearing,
            peer: nil,
            detail: detail
        ))
    }

    /// The `detail` keys of the four UWB-GUIDED-TURN events. Pinned by a test, because a renamed key silently breaks
    /// the field run's grep rather than failing anything.
    public enum GuidedTurnLogEvent {
        public static let stateKey = "state"
        public static let degreesKey = "deg"
        public static let bearingKey = "bearing"
        public static let sigmaKey = "sigma"
        public static let travelKey = "travel_cm"
        public static let reasonKey = "reason"
    }
    #endif

    /// UWB-CAPS: the four NIDeviceCapability booleans, so a field log answers "can this phone give a direction
    /// without the camera?" without anyone reading the screen.
    #if DEBUG
    /// UWB-FIND-GATE-DIAG: one Find start attempt. `refusal` is `none` when the gate passed, otherwise the
    /// `PrecisionRanging.StartRefusal` raw value; `line` carries the same verdict plus the capability answers.
    /// Strings only — a token never reaches this record.
    public func logFindGate(refusal: String, line: String, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .findGate,
            peer: nil,
            detail: [
                "refusal": .string(String(refusal.prefix(48))),
                "line": .string(String(line.prefix(240))),
            ]
        ))
    }
    /// FIND-X-BUTTON-HANG: one step of leaving Find. `phase` is one of `FindCloseLogEvent`'s five names;
    /// `friend_present` is whether Find still had a friend when the step ran (the X must see `true` at the tap and
    /// `false` at `stop_begin`); `elapsed_ms` is how long the blocking teardown took, present only on `stop_end`.
    /// No peer id and no token: the whole record is two booleans, a phase name and a duration.
    public func logFindClose(phase: String, friendPresent: Bool, turnActive: Bool, elapsedMs: Int? = nil,
                             nowMs: Int64? = nil) {
        var detail: [String: LogDetailValue] = [
            FindCloseLogEvent.phaseKey: .string(phase),
            FindCloseLogEvent.friendPresentKey: .bool(friendPresent),
            FindCloseLogEvent.turnActiveKey: .bool(turnActive),
        ]
        if let elapsedMs {
            detail[FindCloseLogEvent.elapsedKey] = .int(elapsedMs)
        }
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .findClose,
            peer: nil,
            detail: detail
        ))
    }

    /// The `detail` values and keys of `find_close`. Pinned by a test: a renamed phase silently breaks the one grep
    /// a field run is read with, instead of failing anything.
    public enum FindCloseLogEvent {
        public static let phaseKey = "phase"
        public static let friendPresentKey = "friend_present"
        public static let turnActiveKey = "turn_active"
        public static let elapsedKey = "elapsed_ms"

        /// The tap handler ran, while Find still had a friend.
        public static let tap = "close_tap"
        /// The blocking teardown (NI invalidate + CoreMotion stop) started.
        public static let begin = "stop_begin"
        /// The blocking teardown returned, with `elapsed_ms`.
        public static let end = "stop_end"
        /// A tap that found Find already closed — a retry during teardown lands here, and that is the whole point.
        public static let noop = "stop_noop"
        /// A queued teardown skipped because a newer Find session replaced the one it belonged to.
        public static let skipped = "stop_skipped"

        /// Every phase, in the order one field tap produces them.
        public static let all = [tap, begin, end, noop, skipped]
    }
    /// UWB-FIND-TOKEN: the exchange's own status line (no token bytes, no peer id).
    public func logUWBExchange(line: String, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .uwbExchange,
            peer: nil,
            detail: ["line": .string(String(line.prefix(120)))]
        ))
    }
    #endif

    public func logUWBCaps(detail: [String: LogDetailValue], nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .uwbCaps,
            peer: nil,
            detail: detail
        ))
    }

    /// FIND-DISTANCE-TRUTH `uwb_config`: the camera-assistance value an NI session was configured with, and which
    /// path configured it (`find`). Between this and `uwb_caps` (the hardware answer), a field log can say what the
    /// radio was actually asked to do.
    public func logUWBConfig(cameraAssistance: Bool, path: String, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .uwbConfig,
            peer: nil,
            detail: ["camera_assistance": .bool(cameraAssistance), "path": .string(path)]
        ))
    }

    /// LOW-2 responder prompt lifecycle. `state` is one of shown, confirmed, declined, timeout.
    public func logPairingPrompt(state: String, peerId: Data?, reqMsgId: Data?, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .pairingPrompt,
            msgId: reqMsgId.map(Self.hex16),
            peer: peerId.map(Self.hex16),
            detail: ["state": .string(state)]
        ))
    }

    /// PAIR-ACK: the responder queued a `FRIEND_ACK`, with the transport facts that decide whether it can leave.
    /// `had_identified_link == false` is the field-bug case: nothing could connect to the initiator until it was
    /// discovered and its `IDENTITY` read. `active_sessions` / `free_slots` separate that from a saturated
    /// `SPEC.md §3.3` connection budget, and `background_scan` flags the throttled-scan case.
    public func logPairingAckQueued(
        msgId: Data,
        peerId: Data,
        context: LinkUpBLEManager.PairingDeliveryContext,
        windowSec: Int,
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .pairingAckQueued,
            msgId: Self.hex16(msgId),
            type: Self.frameTypeName(.friendAck),
            peer: Self.hex16(peerId),
            detail: [
                "had_identified_link": .bool(context.hasIdentifiedLink),
                "transport_running": .bool(context.isTransportRunning),
                "background_scan": .bool(context.isBackgroundScanMode),
                "active_sessions": .int(context.activeSessions),
                "free_slots": .int(context.freeSlots),
                "window_s": .int(windowSec),
            ]
        ))
    }

    /// PAIR-ACK: the ACK left the phone. `path` is `same-link` | `pull` | `identity-connect`; `ms_since_req`
    /// is the time from queueing to the write response of the frame's last chunk.
    public func logPairingAckTxPath(
        msgId: Data,
        peerId: Data,
        path: String,
        hadIdentifiedLink: Bool,
        msSinceReq: Int,
        nowMs: Int64? = nil
    ) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .pairingAckTxPath,
            msgId: Self.hex16(msgId),
            type: Self.frameTypeName(.friendAck),
            peer: Self.hex16(peerId),
            detail: [
                "path": .string(path),
                "had_identified_link": .bool(hadIdentifiedLink),
                "ms_since_req": .int(msSinceReq),
            ]
        ))
    }

    /// PAIR-ACK-STALE-BOND: one early retry against a stale-bond peripheral inside a pairing urgent window.
    public func logPairingAckRetry(peerId: Data?, attempt: Int, msSinceFailure: Int, nowMs: Int64? = nil) {
        log(LogEventRecord(
            tsMs: nowMs ?? Self.currentTimeMillis(),
            dev: deviceIdHex,
            ev: .pairingAckRetry,
            msgId: nil,
            type: nil,
            peer: peerId.map(Self.hex16),
            detail: [
                "reason": .string("stale_bond"),
                "attempt": .int(attempt),
                "ms_since_failure": .int(msSinceFailure),
            ]
        ))
    }

    // MARK: - Formatting Helpers

    /// `base` with `extra` added; keys already in `base` are kept (the v1 keys never change meaning).
    static func merged(_ base: [String: LogDetailValue], _ extra: [String: LogDetailValue]) -> [String: LogDetailValue] {
        base.merging(extra) { original, _ in original }
    }

    public static func frameTypeName(_ type: FrameType) -> String {
        switch type {
        case .msg: return "MSG"
        case .receipt: return "RECEIPT"
        case .bcast: return "BCAST"
        case .loc: return "LOC"
        case .friendReq: return "FRIEND_REQ"
        case .friendAck: return "FRIEND_ACK"
        case .friendConfirm: return "FRIEND_CONFIRM"
        }
    }

    public static func hex16(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func currentTimeMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    // MARK: - Private Ring-File Internals (called on `queue`)

    private func ensureParentDirectoryLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func ensureFileExistsLocked() {
        ensureParentDirectoryLocked()
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        }
    }

    private func appendLocked(_ record: LogEventRecord) {
        guard var lineData = try? encoder.encode(record) else { return }
        lineData.append(0x0A) // '\n'
        guard lineData.count <= maxBytes else { return }

        ensureFileExistsLocked()

        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lineData)
        } else {
            try? lineData.write(to: fileURL, options: .atomic)
        }

        trimIfNeededLocked()

        if let onStatsChanged {
            // BUGHUNT-1 F9: `computeStatsLocked` reads the whole ring file (up to 5 MB) and counts newlines, and
            // the callback then hops to the main actor. Running that per log line turned every `peer_seen` /
            // `tx_frame` into a full-file read plus a `@Published` update; the counters only need to be roughly
            // current, so they are refreshed at most once per second (`refreshLogStats()` still forces a read).
            let nowSec = Date().timeIntervalSince1970
            if nowSec - lastStatsPublishAt >= Self.minStatsPublishIntervalSec {
                lastStatsPublishAt = nowSec
                let current = computeStatsLocked()
                onStatsChanged(current.byteCount, current.lineCount)
            }
        }
    }

    /// Minimum interval between stats publications to `onStatsChanged` (BUGHUNT-1 F9).
    public static let minStatsPublishIntervalSec: TimeInterval = 1.0
    /// When `onStatsChanged` last fired (logger-queue only).
    private var lastStatsPublishAt: TimeInterval = 0

    private func trimIfNeededLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileSize = attrs[.size] as? Int,
              fileSize > maxBytes,
              let data = try? Data(contentsOf: fileURL),
              data.count > maxBytes
        else {
            return
        }

        let minStart = data.count - maxBytes
        let sliceStart: Int

        if minStart > 0 && data[minStart - 1] == 0x0A {
            // Exact newline boundary already
            sliceStart = minStart
        } else if let nextNewline = data[minStart..<data.count].firstIndex(of: 0x0A) {
            sliceStart = nextNewline + 1
        } else {
            // No newline found in the trailing window; truncate cleanly to empty
            sliceStart = data.count
        }

        let trimmed = Data(data[sliceStart..<data.count])
        try? trimmed.write(to: fileURL, options: .atomic)
    }

    private func computeStatsLocked() -> (byteCount: Int, lineCount: Int) {
        guard let data = try? Data(contentsOf: fileURL) else {
            return (0, 0)
        }
        var lines = 0
        for byte in data where byte == 0x0A {
            lines += 1
        }
        return (data.count, lines)
    }
}
