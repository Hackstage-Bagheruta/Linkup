package org.linkup.app.protocol

import kotlin.math.ceil
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * TE-1 local relay policy (`docs/research/transport-efficiency.md` §4, defaults from TE-0
 * `docs/research/relay-sim-results.md`, preset `te1_l2_nothrottle`).
 *
 * Every rule is local: no byte on the air changes, and phones with and without TE-1 interoperate
 * (`SPEC.md` §6.2: relayed frames MAY be limited by local policy). [RelayPolicy.BASELINE] keeps
 * the v1.2 behaviour exactly. Mirrors `core/relay/policies.mjs` and `ios/LinkUp/Protocol/RelayPolicy.swift`.
 */
data class RelayPolicy(
    val name: String,
    /** §4.1: after this many duplicate receptions of a relay copy, offer it to its `dst` only (null = off). */
    val dupSuppressC: Int? = null,
    val bcastDupSuppressC: Int = 4,
    /** §4.2: copy budget for relay copies (null = off). Relayed BCAST: unlimited below `highDensity`, then log2 fanout. */
    val copyBudget: CopyBudget? = null,
    /** §4.3: purge queued STAGE_UPDATE / HEATMAP frames superseded by a newer one for the same key. */
    val supersede: Boolean = false,
    /** §4.4: at most this many queued relay copies per `src_id` (null = off). */
    val perSourceCap: Int? = null,
    /** §4.4: evict other relayed < waiting-for-dst < own; never evict an own frame for a relayed one. */
    val classEviction: Boolean = false,
    /** §4.5: connection ranking (dst first, RSSI floor, exploration slot). */
    val rankConnections: Boolean = false,
    val rssiFloorDbm: Int = -88,
    val explorationSlots: Int = 1,
    /** §4.6: identity-read throttle (null = off). TE-0 decision: a separate flag, default OFF. */
    val identityThrottle: IdentityThrottle? = null,
) {
    /** Copy budget L for a relay copy: linear from [lowL] at [lowDensity] LinkUp neighbours to [highL] at [highDensity]. */
    data class CopyBudget(
        val lowDensity: Int = 10,
        val lowL: Int = 4,
        val highDensity: Int = 50,
        val highL: Int = 2,
    )

    /** Identity-read throttle: at [density] or more neighbours, at most one unknown-peer connect per [minIntervalSec]. */
    data class IdentityThrottle(
        val density: Int = 30,
        val minIntervalSec: Double = 2.5,
    ) {
        val minIntervalMs: Long
            get() = (minIntervalSec * 1000.0).roundToInt().toLong()
    }

    val isBaseline: Boolean
        get() = this == BASELINE

    val enabled: Boolean
        get() = !isBaseline

    /**
     * Whether a queued frame may be offered to [toPeerId] under this policy.
     * Own frames and delivery to the frame's `dst` are never limited.
     */
    fun mayOffer(
        frame: LinkUpFrame,
        isOwn: Boolean,
        toPeerId: Bytes8,
        dupCount: Int,
        nonDstSends: Int,
        density: Int,
    ): Boolean {
        if (isOwn || frame.dstId == toPeerId) return true
        val c = dupSuppressC
        if (c != null) {
            val threshold = if (frame.type == FrameType.BCAST) bcastDupSuppressC else c
            if (dupCount >= threshold) return false
        }
        val budget = copyBudget
        if (budget != null) {
            val limit = if (frame.type == FrameType.BCAST) {
                if (density < budget.highDensity) return true
                bcastFanout(density)
            } else {
                copyBudget(density, budget)
            }
            if (nonDstSends >= limit) return false
        }
        return true
    }

    /**
     * TE-1 §4.6 helper: returns `true` when an unknown-peer IDENTITY-read connect should be
     * throttled given current LinkUp [density] and [lastUnknownConnectMs] timestamp.
     * Always returns `false` when [identityThrottle] is `null` (default OFF).
     */
    fun shouldThrottleIdentityConnect(
        density: Int,
        lastUnknownConnectMs: Long,
        nowMs: Long,
    ): Boolean {
        val throttle = identityThrottle ?: return false
        if (density < throttle.density) return false
        if (lastUnknownConnectMs == Long.MIN_VALUE) return false
        return (nowMs - lastUnknownConnectMs) < throttle.minIntervalMs
    }

    companion object {
        /** Shipping v1.2 behaviour: every rule off. */
        val BASELINE = RelayPolicy(name = "baseline")

        /** TE-0 recommended defaults (`te1_l2_nothrottle`, decided in bus #3331). */
        val TE1 = RelayPolicy(
            name = "te1_l2_nothrottle",
            dupSuppressC = 2,
            bcastDupSuppressC = 4,
            copyBudget = CopyBudget(),
            supersede = true,
            perSourceCap = 16,
            classEviction = true,
            rankConnections = true,
            rssiFloorDbm = -88,
            explorationSlots = 1,
            identityThrottle = null,
        )

        /** SharedPreferences feature-flag keys (both default OFF). */
        const val ENABLED_PREFS_KEY = "linkup.te1RelayPolicy.v1"
        const val IDENTITY_THROTTLE_PREFS_KEY = "linkup.te1IdentityThrottle.v1"

        /** HEAT-0 wire kind byte (0x06), checked without modifying wire enums. */
        const val BCAST_KIND_HEATMAP_CODE: Byte = 0x06

        /**
         * TE-1 is OFF unless [enabled] is `true`. The identity throttle is a separate flag
         * on top of TE-1, also OFF by default.
         */
        fun fromFlags(enabled: Boolean, identityThrottleEnabled: Boolean = false): RelayPolicy {
            if (!enabled) return BASELINE
            return if (identityThrottleEnabled) {
                TE1.copy(name = "te1_l2", identityThrottle = IdentityThrottle())
            } else {
                TE1
            }
        }

        /** Resolves [RelayPolicy] from a boolean preference lookup (e.g. `SharedPreferences::getBoolean`). */
        fun fromFlagLookup(getBoolean: (key: String, defaultValue: Boolean) -> Boolean): RelayPolicy =
            fromFlags(
                enabled = getBoolean(ENABLED_PREFS_KEY, false),
                identityThrottleEnabled = getBoolean(IDENTITY_THROTTLE_PREFS_KEY, false),
            )

        /** L(density), matching `copyBudgetFor` in `core/relay/policies.mjs` and iOS `RelayPolicy.copyBudget`. */
        fun copyBudget(density: Int, budget: CopyBudget = CopyBudget()): Int {
            if (density <= budget.lowDensity) return budget.lowL
            if (density >= budget.highDensity) return budget.highL
            val f = (density - budget.lowDensity).toDouble() / (budget.highDensity - budget.lowDensity).toDouble()
            val l = (budget.lowL.toDouble() + f * (budget.highL - budget.lowL).toDouble()).roundToInt()
            return max(budget.highL, l)
        }

        /** Relayed BCAST fanout at high density: max(2, ceil(log2(max(1, density) + 1))). */
        fun bcastFanout(density: Int): Int =
            max(2, ceil(log2(max(1, density).toDouble() + 1.0)).toInt())

        /** Eviction class (lower is evicted first): 0 other relayed, 1 waiting for its dst, 2 own. */
        fun evictionClass(frame: LinkUpFrame, isOwn: Boolean): Int {
            if (isOwn) return 2
            if (frame.type != FrameType.BCAST && frame.hopCount >= frame.maxHops) return 1
            return 0
        }

        /**
         * Supersede key: frames with the same key replace each other, newest `created_at` wins.
         * - STAGE_UPDATE: per signer and stage.
         * - HEATMAP: per signer (one global snapshot).
         * ALERT and LOW-6 REPORT/VOTE/RESOLVE are never superseded.
         */
        fun supersedeKey(frame: LinkUpFrame): String? {
            if (frame.type != FrameType.BCAST || frame.payload.size < 2) return null
            val kindCode = frame.payload[1]
            if (kindCode == BCAST_KIND_HEATMAP_CODE) {
                return "heatmap|${frame.srcId.toHex()}"
            }
            if (kindCode != BleSpec.BCAST_KIND_STAGE_UPDATE) return null
            val body = frame.bcastBodyText ?: return null
            val update = StageUpdateParser.parse(body, frame.createdAt) ?: return null
            return "stage|${frame.srcId.toHex()}|${update.stage}"
        }
    }
}

/** Cumulative relay counters for the LOG-v1 `relay_stats` event (TE-0 addendum), queue side. */
data class RelayEngineStats(
    val policy: String = RelayPolicy.BASELINE.name,
    val rxFrames: Int = 0,
    val rxDup: Int = 0,
    val queueLen: Int = 0,
    val evictedOwn: Int = 0,
    val evictedRelayed: Int = 0,
    val policyDropped: Int = 0,
    val policyRefused: Int = 0,
    val receiptPurges: Int = 0,
)

/** Cumulative connection counters for the LOG-v1 `relay_stats` event (TE-0 addendum), transport side. */
data class RelayTransportCounters(
    val connects: Int = 0,
    val identityConnects: Int = 0,
    val connectFailures: Int = 0,
    val txFrames: Int = 0,
    val density: Int = 0,
)

/** Combined `relay_stats` snapshot matching `docs/spec/LOG-v1-relay-counters.md`. */
data class RelayStats(
    val policy: String = RelayPolicy.BASELINE.name,
    val txFrames: Int = 0,
    val rxFrames: Int = 0,
    val rxDup: Int = 0,
    val connects: Int = 0,
    val identityConnects: Int = 0,
    val connectFailures: Int = 0,
    val queueLen: Int = 0,
    val evictedOwn: Int = 0,
    val evictedRelayed: Int = 0,
    val density: Int = 0,
    val policyDropped: Int = 0,
    val policyRefused: Int = 0,
    val receiptPurges: Int = 0,
    /** RADAR-3 §7: LOC frames sent / accepted / dropped since start (extra keys, gate2 ignores). */
    val locTx: Int = 0,
    val locRx: Int = 0,
    val locDrop: Int = 0,
    /** NET-LOC §NET: blind-mailbox PUT / GET / accepted / dropped since start. */
    val netlocPut: Int = 0,
    val netlocGet: Int = 0,
    val netlocRx: Int = 0,
    val netlocDrop: Int = 0,
    /** RADAR-6 Phase 2: Find-mode sessions started, friends drawn as r6 points, list entries. */
    val findSessions: Int = 0,
    val r6Point: Int = 0,
    val r6List: Int = 0,
) {
    fun toDetailMap(): Map<String, Any> = linkedMapOf(
        "policy" to policy,
        "tx_frames" to txFrames,
        "rx_frames" to rxFrames,
        "rx_dup" to rxDup,
        "connects" to connects,
        "identity_connects" to identityConnects,
        "connect_failures" to connectFailures,
        "queue_len" to queueLen,
        "evicted_own" to evictedOwn,
        "evicted_relayed" to evictedRelayed,
        "density" to density,
        "policy_dropped" to policyDropped,
        "policy_refused" to policyRefused,
        "receipt_purges" to receiptPurges,
        "loc_tx" to locTx,
        "loc_rx" to locRx,
        "loc_drop" to locDrop,
        "netloc_put" to netlocPut,
        "netloc_get" to netlocGet,
        "netloc_rx" to netlocRx,
        "netloc_drop" to netlocDrop,
        "find_sessions" to findSessions,
        "r6_point" to r6Point,
        "r6_list" to r6List,
    )

    companion object {
        fun from(
            engine: RelayEngineStats,
            transport: RelayTransportCounters,
            locTx: Int = 0,
            locRx: Int = 0,
            locDrop: Int = 0,
            netlocPut: Int = 0,
            netlocGet: Int = 0,
            netlocRx: Int = 0,
            netlocDrop: Int = 0,
            findSessions: Int = 0,
            r6Point: Int = 0,
            r6List: Int = 0,
        ): RelayStats = RelayStats(
            policy = engine.policy,
            txFrames = transport.txFrames,
            rxFrames = engine.rxFrames,
            rxDup = engine.rxDup,
            connects = transport.connects,
            identityConnects = transport.identityConnects,
            connectFailures = transport.connectFailures,
            queueLen = engine.queueLen,
            evictedOwn = engine.evictedOwn,
            evictedRelayed = engine.evictedRelayed,
            density = transport.density,
            policyDropped = engine.policyDropped,
            policyRefused = engine.policyRefused,
            receiptPurges = engine.receiptPurges,
            locTx = locTx,
            locRx = locRx,
            locDrop = locDrop,
            netlocPut = netlocPut,
            netlocGet = netlocGet,
            netlocRx = netlocRx,
            netlocDrop = netlocDrop,
            findSessions = findSessions,
            r6Point = r6Point,
            r6List = r6List,
        )
    }
}
