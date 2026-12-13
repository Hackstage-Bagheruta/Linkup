package org.linkup.app.uwbspike

import org.linkup.app.protocol.FindCompass

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): the shared-rules verdict, ported straight from
 * `core/uwb/uwb.mjs` so both platforms answer from one contract instead of two opinions.
 *
 * The JS module is the authority: modes `android-jetpack` / `apple-ni-peer` /
 * `ni-accessory-compatible` / `none`, reasons `ok` / `foreground_only` / `consent` / `oob` /
 * `permission` / `unsupported` / `mode_mismatch` / `security_review`, and `UWB.minAndroidApi = 31`.
 * The evaluation order below is `negotiate()`'s order and must stay that way — the deny reasons are
 * user-facing copy, and "unsupported" and "permission" do not mean the same thing to a person.
 *
 * Nothing here touches a radio, Android or the LinkUp wire: it is the debug screen's arithmetic and
 * the unit tests' subject.
 */

/** `UWB.modes`. */
enum class UwbMode(val wire: String) {
    ANDROID_JETPACK("android-jetpack"),
    APPLE_NI_PEER("apple-ni-peer"),
    NI_ACCESSORY_COMPATIBLE("ni-accessory-compatible"),
    NONE("none"),
}

/** `UWB_REASONS`. */
enum class UwbReason(val wire: String) {
    OK("ok"),
    FOREGROUND_ONLY("foreground_only"),
    CONSENT("consent"),
    OOB("oob"),
    PERMISSION("permission"),
    UNSUPPORTED("unsupported"),
    MODE_MISMATCH("mode_mismatch"),
    SECURITY_REVIEW("security_review"),
}

/** One side's capability tuple, exactly `normalizeCapability()`'s shape. */
data class UwbCapability(
    val mode: UwbMode = UwbMode.NONE,
    val apiLevel: Int? = null,
    val hardware: Boolean = false,
    /** `granted` | `denied` | `unknown`, i.e. `UWB.permissions`. */
    val permission: String = "unknown",
    val distance: Boolean = false,
    val direction: Boolean = false,
    val securityApproved: Boolean = false,
)

/** `negotiate()`'s return value: whether to start, under which mode, why, and what to show. */
data class UwbVerdict(
    val useUwb: Boolean,
    val mode: UwbMode,
    val reason: UwbReason,
    val distance: Boolean,
    val direction: Boolean,
)

object UwbSpikeContract {

    /** `UWB.minAndroidApi` — `androidx.core.uwb`'s floor, and the number the screen prints. */
    const val MIN_ANDROID_API = 31

    /** `UWB.minAccessoryApi` — Android Ranging module, accessory-compatible mode. */
    const val MIN_ACCESSORY_API = 36

    /** `UWB.maxFixAgeSec`: a fresh UWB observation; older is stale and falls back to BLE. */
    const val MAX_FIX_AGE_SEC = 3

    val PERMISSIONS = listOf("granted", "denied", "unknown")

    /**
     * Byte-for-byte port of `negotiate(localRaw, remoteRaw, context)`.
     *
     * Every parameter default matches the JS defaults: `radarOpen`/`appForeground`/`consent` default
     * to true and `authenticatedOob` defaults to **false**, because a session that was not
     * authenticated out of band is the spoofing vector `UWB-FINDING` §3.3 names.
     */
    fun negotiate(
        local: UwbCapability,
        remote: UwbCapability,
        radarOpen: Boolean = true,
        appForeground: Boolean = true,
        consent: Boolean = true,
        authenticatedOob: Boolean = false,
    ): UwbVerdict {
        fun deny(reason: UwbReason) = UwbVerdict(false, UwbMode.NONE, reason, false, false)

        if (!radarOpen || !appForeground) return deny(UwbReason.FOREGROUND_ONLY)
        if (!consent) return deny(UwbReason.CONSENT)
        if (!authenticatedOob) return deny(UwbReason.OOB)
        if (!local.hardware || !remote.hardware) return deny(UwbReason.UNSUPPORTED)
        if (local.mode == UwbMode.NONE || remote.mode == UwbMode.NONE) return deny(UwbReason.UNSUPPORTED)
        if (local.permission != "granted" || remote.permission != "granted") return deny(UwbReason.PERMISSION)
        if (local.mode != remote.mode) return deny(UwbReason.MODE_MISMATCH)

        if (local.mode == UwbMode.ANDROID_JETPACK) {
            for (side in listOf(local, remote)) {
                val apiLevel = side.apiLevel ?: continue
                if (apiLevel < MIN_ANDROID_API) return deny(UwbReason.UNSUPPORTED)
            }
        }
        if (local.mode == UwbMode.NI_ACCESSORY_COMPATIBLE) {
            for (side in listOf(local, remote)) {
                val apiLevel = side.apiLevel ?: continue
                if (apiLevel < MIN_ACCESSORY_API) return deny(UwbReason.UNSUPPORTED)
            }
            if (!local.securityApproved || !remote.securityApproved) return deny(UwbReason.SECURITY_REVIEW)
        }

        return UwbVerdict(
            useUwb = true,
            mode = local.mode,
            reason = UwbReason.OK,
            distance = local.distance && remote.distance,
            direction = local.direction && remote.direction,
        )
    }
}

/**
 * The session gate: two distinct questions, and conflating them is the `UWB-FINDING` §4.2 defect.
 *
 * - **Distance** needs precise distance on both ends. Without it there is no session at all.
 * - **Direction** needs an azimuthal angle on both ends. Without it the session still runs — a
 *   distance is a good outcome — but no arrow may ever be drawn.
 *
 * `directionExpected` is a *prediction* from two capability reports, never a measurement. The screen
 * waits for a real sample either way, which is why [UwbSpikeFinding.declare] ignores it entirely.
 */
object UwbSpikeGate {

    enum class GateRefusal(val wire: String) {
        LOCAL_NO_DISTANCE("local_no_distance"),
        PEER_NO_DISTANCE("peer_no_distance"),
        PEER_IS_SELF("peer_is_self"),
    }

    sealed class GateDecision {
        data class Proceed(val directionExpected: Boolean) : GateDecision()
        data class SpikeRefused(val refusal: GateRefusal) : GateDecision()
    }

    fun decide(local: UwbCapability, peer: UwbCapability, peerIsSelf: Boolean = false): GateDecision {
        if (peerIsSelf) return GateDecision.SpikeRefused(GateRefusal.PEER_IS_SELF)
        if (!local.distance) return GateDecision.SpikeRefused(GateRefusal.LOCAL_NO_DISTANCE)
        if (!peer.distance) return GateDecision.SpikeRefused(GateRefusal.PEER_NO_DISTANCE)
        return GateDecision.Proceed(directionExpected = local.direction && peer.direction)
    }
}

/** What the screen is allowed to show, as data. Nothing here draws anything. */
data class UwbSpikeReading(
    val mode: SpikeMode,
    val reason: SpikeReason,
    val label: String,
    /** Non-null **iff** the OS measured a direction and it is fresh. Never inferred from distance. */
    val arrowDeg: Double?,
    val distanceMeters: Float?,
) {
    /** FIND-COMPASS mode spellings, consumed not extended. */
    enum class SpikeMode(val wire: String) {
        ARROW("arrow"),
        LOOK_AROUND("look_around"),
        NO_DATA("no_data"),
    }

    /** `FINDING_REASON` spellings restricted to what this spike can produce. */
    enum class SpikeReason(val wire: String) {
        OK("ok"),
        UWB_DIRECTION_MISSING("uwb_direction_missing"),
        DIRECTION_STALE("direction_stale"),
        UWB_DISTANCE_UNAVAILABLE("uwb_distance_unavailable"),
        RANGING_REFUSED("ranging_refused"),
    }
}

object UwbSpikeFinding {

    /**
     * FIND-COMPASS `arrowExitSec`, taken from the shipped constant rather than retyped, so the spike
     * and the product cannot drift. A held bearing is allowed for 5 s, then the arrow must go.
     */
    const val DIRECTION_HOLD_SEC: Long = FindCompass.ARROW_EXIT_SEC

    /** `UWB-FINDING` §6.5: the shipped marker for a distance without a bearing. */
    const val DIRECTION_UNKNOWN_SUFFIX = " \u00B7 direction unknown"

    const val CLOSEST_LABEL = "Close by"
    const val CLOSEST_METERS = 1f

    fun label(distanceMeters: Float?): String {
        if (distanceMeters == null || !distanceMeters.isFinite() || distanceMeters < 0f) {
            return "Nearby, no direction"
        }
        if (distanceMeters < CLOSEST_METERS) return CLOSEST_LABEL
        return "~" + String.format("%.1f", distanceMeters.toDouble()) + " m"
    }

    /**
     * The single decision the whole screen rests on (`UWB-FINDING` REQ-C): a distance without a
     * bearing is a good outcome, a distance presented as if it came with a direction is the defect.
     *
     * @param directionDeg the OS-measured azimuth, or null when the OS reported no direction at all.
     * @param directionSampledAtMillis when that azimuth was measured, or null if it never was.
     */
    fun declare(
        distanceMeters: Float?,
        directionDeg: Float?,
        directionSampledAtMillis: Long?,
        nowMillis: Long,
    ): UwbSpikeReading {
        val text = label(distanceMeters)
        if (distanceMeters == null || !distanceMeters.isFinite() || distanceMeters < 0f) {
            return UwbSpikeReading(
                UwbSpikeReading.SpikeMode.NO_DATA,
                UwbSpikeReading.SpikeReason.UWB_DISTANCE_UNAVAILABLE,
                text,
                null,
                null,
            )
        }

        if (directionDeg == null || !directionDeg.isFinite()) {
            return UwbSpikeReading(
                UwbSpikeReading.SpikeMode.LOOK_AROUND,
                UwbSpikeReading.SpikeReason.UWB_DIRECTION_MISSING,
                text + DIRECTION_UNKNOWN_SUFFIX,
                null,
                distanceMeters,
            )
        }

        val holdMillis = DIRECTION_HOLD_SEC * 1_000L
        val age = directionSampledAtMillis?.let { nowMillis - it }
        if (age == null || age < -holdMillis || age > holdMillis) {
            return UwbSpikeReading(
                UwbSpikeReading.SpikeMode.LOOK_AROUND,
                UwbSpikeReading.SpikeReason.DIRECTION_STALE,
                text + DIRECTION_UNKNOWN_SUFFIX,
                null,
                distanceMeters,
            )
        }

        return UwbSpikeReading(
            UwbSpikeReading.SpikeMode.ARROW,
            UwbSpikeReading.SpikeReason.OK,
            text,
            normalizeDegrees(directionDeg.toDouble()),
            distanceMeters,
        )
    }

    /** The gate refused: nothing was measured, so there is no label to attach to and no arrow. */
    fun refused(refusal: String): UwbSpikeReading = UwbSpikeReading(
        UwbSpikeReading.SpikeMode.LOOK_AROUND,
        UwbSpikeReading.SpikeReason.RANGING_REFUSED,
        "UWB not available with this peer ($refusal)",
        null,
        null,
    )

    fun normalizeDegrees(degrees: Double): Double {
        if (!degrees.isFinite()) return 0.0
        val remainder = degrees % 360.0
        val positive = if (remainder < 0) remainder + 360.0 else remainder
        return if (positive >= 360.0 || positive == 0.0) 0.0 else positive
    }
}

/**
 * The decisive number (`docs/ops/IOS-UWB-SPIKE.md` §4.1): how many samples arrived, and how many of
 * them actually carried a direction. If `samplesWithDirection` stays 0 on both phones, the arrow is
 * a distance-only outcome in practice and no amount of UI can change that.
 *
 * Counting is over **raw session samples**, not over what the screen drew: a sample whose bearing has
 * already aged past the hold still counts, because the radio did measure it.
 */
data class UwbSpikeTally(val samples: Long = 0L, val samplesWithDirection: Long = 0L) {
    fun record(distanceMeters: Float?, directionDeg: Float?): UwbSpikeTally {
        val hasDistance = distanceMeters != null && distanceMeters.isFinite() && distanceMeters >= 0f
        val hasDirection = directionDeg != null && directionDeg.isFinite()
        return UwbSpikeTally(
            samples = samples + if (hasDistance || hasDirection) 1 else 0,
            samplesWithDirection = samplesWithDirection + if (hasDirection) 1 else 0,
        )
    }
}
