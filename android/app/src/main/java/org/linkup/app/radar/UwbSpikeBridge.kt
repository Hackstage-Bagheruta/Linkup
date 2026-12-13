package org.linkup.app.radar

import java.security.MessageDigest

/**
 * UWB-SPIKE-BRIDGE (task 70c69146): a DEBUG-ONLY token exchange that lets two UWB phones range in
 * the field today, without the parked RANGE 0x08 wire change.
 *
 * Why the token and not a wire frame: [PrecisionRanging] needs the peer's UWB address, its complex
 * channel, a session id and a 16-byte session key before it can start a session. Today the only
 * specified carrier for those is RANGE 0x08, which is parked awaiting the human lead. This file
 * carries them as ordinary text instead - printable as a QR or pasted into an existing chat message -
 * so nothing enters a LOW-6 frame and no spec changes.
 *
 * Chosen variant: (a) QR / plain text, not (b) a 6-digit code. A 6-digit code carries ~20 bits, which
 * cannot hold two 2-byte UWB addresses plus a session id, and deriving the 16-byte session key from it
 * would only pretend to have entropy. Text carries the real values with no typing ambiguity.
 *
 * The session key here is derived from the two public addresses, so it is NOT confidential. That is
 * acceptable only because every entry point lives in `src/debug/` and is absent from release builds
 * (proved by `UwbSpikeEntryPointReleaseAbsentTest`), and it is the reason this must never ship.
 *
 * Nothing in this file touches Android: it is the pure part that the JVM tests replay.
 */

/** Which platform produced the token. iOS has no spike entry point, so a token never says Ios yet. */
internal enum class UwbSpikePlatform(val wire: String) {
    Android("android"),
    Ios("ios"),
    ;

    companion object {
        fun fromWire(value: String): UwbSpikePlatform? = entries.firstOrNull { it.wire == value }
    }
}

/**
 * One phone's half of the exchange. It carries both of this phone's UWB addresses because the stack
 * hands out a separate local address per session scope, and we only know which role we play after
 * both tokens are known.
 */
internal class UwbSpikeToken(
    val platform: UwbSpikePlatform,
    val controllerAddress: ByteArray,
    val controleeAddress: ByteArray,
    val channel: Int,
    val preambleIndex: Int,
) {
    val controllerAddressHex: String get() = controllerAddress.toHex()

    val controleeAddressHex: String get() = controleeAddress.toHex()
}

internal object UwbSpikeTokenCodec {
    const val PREFIX = "linkup-uwb-spike"
    const val VERSION = "v1"
    private const val SCHEME = PREFIX + ":" + VERSION
    private const val FIELD_COUNT = 7
    private const val ADDRESS_MIN_BYTES = 1
    private const val ADDRESS_MAX_BYTES = 32
    private val CHANNELS = setOf(5, 6, 9)

    /** `linkup-uwb-spike:v1:<platform>:<controller addr>:<controlee addr>:<channel>:<preamble>` */
    fun encode(token: UwbSpikeToken): String =
        listOf(
            SCHEME,
            token.platform.wire,
            token.controllerAddressHex,
            token.controleeAddressHex,
            token.channel.toString(),
            token.preambleIndex.toString(),
        ).joinToString(":")

    /** Strict on purpose: a half-typed token must be refused, never guessed into a session. */
    fun decode(text: String): UwbSpikeToken? {
        val parts = text.trim().split(":")
        if (parts.size != FIELD_COUNT) return null
        if (parts[0] + ":" + parts[1] != SCHEME) return null
        val platform = UwbSpikePlatform.fromWire(parts[2]) ?: return null
        val controller = parts[3].toAddressBytes() ?: return null
        val controlee = parts[4].toAddressBytes() ?: return null
        val channel = parts[5].toIntOrNull() ?: return null
        if (channel !in CHANNELS) return null
        val preamble = parts[6].toIntOrNull() ?: return null
        if (preamble !in 0..255) return null
        return UwbSpikeToken(platform, controller, controlee, channel, preamble)
    }

    private fun String.toAddressBytes(): ByteArray? {
        if (length % 2 != 0) return null
        if (length / 2 !in ADDRESS_MIN_BYTES..ADDRESS_MAX_BYTES) return null
        val out = ByteArray(length / 2)
        for (i in out.indices) {
            val hi = hexDigit(this[2 * i]) ?: return null
            val lo = hexDigit(this[2 * i + 1]) ?: return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    private fun hexDigit(c: Char): Int? = when (c) {
        in '0'..'9' -> c - '0'
        in 'a'..'f' -> c - 'a' + 10
        in 'A'..'F' -> c - 'A' + 10
        else -> null
    }
}

internal enum class UwbSpikeRefusal {
    /** No peer token entered yet: the honest answer is BLE warmth plus "direction unknown". */
    MissingPeerToken,

    /** The two tokens name the same UWB address, i.e. this phone scanned its own token. */
    SameAddress,

    /** Controller and controlee must agree on the channel or the stack never hears the peer. */
    ChannelMismatch,

    /** Same for the preamble index. */
    PreambleMismatch,
}

internal data class UwbSpikePlan(
    val role: UwbRole,
    val session: AuthorizedUwbSession,
    val peerPlatform: UwbSpikePlatform,
)

internal sealed class UwbSpikeResolution {
    data class Ready(val plan: UwbSpikePlan) : UwbSpikeResolution()

    data class Refused(val reason: UwbSpikeRefusal) : UwbSpikeResolution()
}

internal object UwbSpikePairing {
    /** How long a token typed on one phone stays usable on the other. */
    const val SESSION_TTL_NANOS: Long = 300_000_000_000L

    private const val KDF_TAG = "linkup-uwb-spike:v1"

    /**
     * Resolve the two tokens into a single session. The result is symmetric: both phones derive the
     * same session id, the same 16-byte key and opposite roles from the same pair of tokens, with no
     * extra typing and no "who goes first" rule.
     */
    fun resolve(own: UwbSpikeToken, peer: UwbSpikeToken?, nowNanos: Long): UwbSpikeResolution {
        if (peer == null) return UwbSpikeResolution.Refused(UwbSpikeRefusal.MissingPeerToken)
        if (own.controllerAddress.contentEquals(peer.controllerAddress)) {
            return UwbSpikeResolution.Refused(UwbSpikeRefusal.SameAddress)
        }
        if (own.channel != peer.channel) return UwbSpikeResolution.Refused(UwbSpikeRefusal.ChannelMismatch)
        if (own.preambleIndex != peer.preambleIndex) {
            return UwbSpikeResolution.Refused(UwbSpikeRefusal.PreambleMismatch)
        }

        val ownIsController = compareAddresses(own.controllerAddress, peer.controllerAddress) > 0
        val role = if (ownIsController) UwbRole.Controller else UwbRole.Controlee
        // The role decides which of the peer's two addresses this phone must range against.
        val peerAddress = if (ownIsController) peer.controleeAddress else peer.controllerAddress
        val peerIdentity = (if (ownIsController) peer.controleeAddressHex else peer.controllerAddressHex)
        // The session parameters come from the two controller-scope addresses in canonical order, so
        // both phones derive exactly the same id and key without a "who goes first" rule.
        val low: ByteArray
        val high: ByteArray
        if (ownIsController) {
            low = peer.controllerAddress
            high = own.controllerAddress
        } else {
            low = own.controllerAddress
            high = peer.controllerAddress
        }

        val session = AuthorizedUwbSession(
            PrecisionPeer(peerIdentity, PrecisionMode.AndroidJetpackProvisioned),
            role,
            peerAddress,
            UwbChannel(own.channel, own.preambleIndex),
            sessionIdFor(low, high),
            sessionKeyFor(low, high),
            nowNanos + SESSION_TTL_NANOS,
        )
        return UwbSpikeResolution.Ready(UwbSpikePlan(role, session, peer.platform))
    }

    /**
     * Unsigned, length-then-value order so both phones reach the same answer for any byte arrays the
     * stack hands out, including the 2-byte provisioned-unicast and 8-byte accessory formats.
     */
    fun compareAddresses(left: ByteArray, right: ByteArray): Int {
        if (left.size != right.size) return left.size - right.size
        for (i in left.indices) {
            val a = left[i].toInt() and 0xFF
            val b = right[i].toInt() and 0xFF
            if (a != b) return a - b
        }
        return 0
    }

    fun sessionIdFor(low: ByteArray, high: ByteArray): Int {
        val digest = digest(listOf(KDF_TAG, "session-id", low.toHex(), high.toHex()))
        val id = ((digest[0].toInt() and 0xFF) shl 24) or
            ((digest[1].toInt() and 0xFF) shl 16) or
            ((digest[2].toInt() and 0xFF) shl 8) or
            (digest[3].toInt() and 0xFF)
        // 0 is the stack's "no session" value, so it can never be handed to a session.
        return if (id == 0) 1 else id
    }

    fun sessionKeyFor(low: ByteArray, high: ByteArray): ByteArray =
        digest(listOf(KDF_TAG, "session-key", low.toHex(), high.toHex())).copyOf(16)

    private fun digest(parts: List<String>): ByteArray =
        MessageDigest.getInstance("SHA-256").apply {
            update(parts.joinToString("|").toByteArray(Charsets.UTF_8))
        }.digest()
}

/**
 * The debug entry point's only exchange implementation: it hands [PrecisionRanging] the session the
 * two tokens already agreed on, and refuses to hand over anything when they disagree. Consent is
 * implicit in both people typing/scanning the other's token, and it never outlives the tokens.
 */
internal class UwbSpikeExchange(
    private val ownToken: UwbSpikeToken,
    private val peerToken: UwbSpikeToken?,
    private val nowNanos: () -> Long,
) : AuthenticatedUwbExchange {
    /** Resolved once, when the two tokens first meet, so the session's deadline is anchored there. */
    val resolution: UwbSpikeResolution by lazy {
        UwbSpikePairing.resolve(ownToken, peerToken, nowNanos())
    }

    override suspend fun exchange(
        peer: PrecisionPeer,
        role: UwbRole,
        offer: UwbOffer,
    ): AuthorizedUwbSession? {
        val plan = (resolution as? UwbSpikeResolution.Ready)?.plan ?: return null
        // The adapter opened its own scope for `role`; a session for the other role, for another
        // peer, or one that names this phone's own address can never be used.
        if (plan.role != role) return null
        if (plan.session.peer.pairedIdentity != peer.pairedIdentity) return null
        if (offer.address.contentEquals(plan.session.peerAddress)) return null
        if (offer.address.size != plan.session.peerAddress.size) return null
        if (plan.session.expiresAtNanos <= nowNanos()) return null
        return plan.session
    }
}

/** Why the debug entry point is or is not usable on this phone. */
internal enum class UwbSpikeGate {
    Available,

    /** Compiled into a build that can reach devices: the token UI must not exist there. */
    DebugBuildRequired,

    /** The merged adapter needs Android 14 (API 34) for the provisioned unicast mode. */
    ApiTooOld,

    /** No UWB radio: the honest answer is BLE warmth, not an error and not an arrow. */
    UwbRadioMissing,

    /** Hardware is there but the runtime permission was never granted. */
    PermissionMissing,
}

internal object UwbSpikeEntry {
    const val MIN_SDK = 34

    fun gate(
        debugBuild: Boolean,
        sdkInt: Int,
        hasUwbFeature: Boolean,
        hasPermission: Boolean,
    ): UwbSpikeGate = when {
        !debugBuild -> UwbSpikeGate.DebugBuildRequired
        sdkInt < MIN_SDK -> UwbSpikeGate.ApiTooOld
        !hasUwbFeature -> UwbSpikeGate.UwbRadioMissing
        !hasPermission -> UwbSpikeGate.PermissionMissing
        else -> UwbSpikeGate.Available
    }

    /** Copy for the screen. A refusal states what this phone can do, never an error code. */
    fun refusalText(gate: UwbSpikeGate): String = when (gate) {
        UwbSpikeGate.Available -> ""
        UwbSpikeGate.DebugBuildRequired ->
            "UWB spike is a debug-only tool: this build cannot exchange a ranging token."
        UwbSpikeGate.ApiTooOld ->
            "This phone cannot range in 3D: precision ranging needs Android 14 or newer."
        UwbSpikeGate.UwbRadioMissing ->
            "This phone has no UWB radio, so distance and direction stay on Bluetooth warmth."
        UwbSpikeGate.PermissionMissing ->
            "Allow Nearby device ranging (UWB_RANGING) to start a precision session."
    }
}

internal data class UwbSpikeReadout(
    val distanceText: String,
    val directionText: String,
    val arrowDegrees: Float?,
    val refusal: UwbSpikeRefusal?,
)

internal object UwbSpikePresentation {
    const val DIRECTION_UNKNOWN = "direction unknown"
    const val DISTANCE_UNKNOWN = "distance unknown"

    fun refusalText(reason: UwbSpikeRefusal): String = when (reason) {
        UwbSpikeRefusal.MissingPeerToken -> "Enter the other phone's token first: $DIRECTION_UNKNOWN."
        UwbSpikeRefusal.SameAddress -> "That is this phone's own token. Use the other phone's."
        UwbSpikeRefusal.ChannelMismatch -> "The two tokens name different UWB channels."
        UwbSpikeRefusal.PreambleMismatch -> "The two tokens name different preamble indexes."
    }

    /**
     * The screen never invents a bearing. A missing sample keeps BLE warmth, a cross-platform peer
     * shows "direction unknown" because Apple's Nearby Interaction token is not usable here, and only
     * a device-reported azimuth on an Android pair becomes an arrow.
     */
    fun readout(
        distanceMeters: Float?,
        azimuthDegrees: Float?,
        peerPlatform: UwbSpikePlatform?,
    ): UwbSpikeReadout {
        val distance = distanceMeters?.takeIf { it.isFinite() && it >= 0f }
        val azimuth = azimuthDegrees?.takeIf { it.isFinite() && it in -180f..180f }
        val arrow = azimuth?.takeIf { peerPlatform == UwbSpikePlatform.Android }
        return UwbSpikeReadout(
            distanceText = distance?.let { "~" + metersText(it) + " m" } ?: DISTANCE_UNKNOWN,
            directionText = arrow?.let { "arrow " + it.toInt() + " deg" } ?: DIRECTION_UNKNOWN,
            arrowDegrees = arrow,
            refusal = null,
        )
    }

    /** Whole metres outdoors, one decimal inside the last 10 m where it actually matters. */
    private fun metersText(meters: Float): String = if (meters < 10f) {
        val tenths = (meters * 10f).toInt()
        "${tenths / 10}.${tenths % 10}"
    } else {
        meters.toInt().toString()
    }
}

private fun ByteArray.toHex(): String {
    val out = StringBuilder(size * 2)
    for (b in this) {
        val v = b.toInt() and 0xFF
        out.append("0123456789abcdef"[v ushr 4])
        out.append("0123456789abcdef"[v and 0x0F])
    }
    return out.toString()
}
