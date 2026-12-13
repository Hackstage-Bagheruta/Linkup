package org.linkup.app.uwbspike

import java.security.MessageDigest

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): the one thing an Android pair must agree on, derived from the
 * only thing the QR actually carries.
 *
 * iOS hands over an `NIDiscoveryToken` and the OS does the rest. Android has no such token
 * (`docs/ops/UWB-FIELD-TEST.md` §2 is a MUST-NOT on that path), so the out-of-band payload carries a
 * **16-byte session identifier** and both phones derive the DS-TWR session from it, symmetrically:
 *
 * | Derived | Bytes | Note |
 * |---|---|---|
 * | `sessionId` | 4 | the `Int` `RangingParameters` takes, forced positive and non-zero |
 * | one UWB address per phone | 8 + 8 | assigned by a stable order of the two identifiers |
 * | `sessionKeyInfo` | 16 | the same value on both phones |
 *
 * Neither phone is privileged: the identifier that sorts lower takes the controller role and the
 * first address, which is why [derive] on phone A and phone B of the same pair produces mirrored
 * plans (pinned by `UwbSpikeSessionPlanTest`).
 *
 * # This is a bootstrap, not a security primitive
 *
 * The derivation is a SHA-256 of a label and the two identifiers. That makes two people holding two
 * QRs agree; it does **not** authenticate a peer, and it is not claimed to. What authenticates this
 * exchange is a human standing next to you — the same reason the iOS twin cannot ship, and the reason
 * every file in this package lives in `src/debug/`.
 */
data class UwbSpikeSessionPlan(
    val role: SpikeRole,
    val sessionId: Int,
    val ownAddress: ByteArray,
    val peerAddress: ByteArray,
    val sessionKey: ByteArray,
    /** The peer's 8-hex `k`, so a screen can prove which code it is running against. */
    val peerFingerprint: String,
) {
    enum class SpikeRole(val wire: String) {
        CONTROLLER("controller"),
        CONTROLEE("controlee"),
    }

    val ownAddressHex: String get() = ownAddress.joinToString("") { "%02x".format(it) }
    val peerAddressHex: String get() = peerAddress.joinToString("") { "%02x".format(it) }
}

object UwbSpikeSessionPlanFactory {

    enum class PlanRefusal(val wire: String) {
        /** Both QRs are the same code: a phone cannot range against itself. */
        PEER_IS_SELF("peer_is_self"),

        /** Not a 16-byte Android session identifier (the codec normally stops this first). */
        BAD_SESSION_ID("bad_session_id"),
    }

    sealed class PlanResult {
        data class Derived(val plan: UwbSpikeSessionPlan) : PlanResult()
        data class Refused(val refusal: PlanRefusal, val detail: String) : PlanResult()
    }

    private const val LABEL = "linkup-uwb-spike-v1"
    private const val ADDRESS_BYTES = 8
    private const val KEY_BYTES = 16

    fun derive(ownSessionId: ByteArray, peerSessionId: ByteArray): PlanResult {
        if (ownSessionId.size != UwbSpikePayloadCodec.SESSION_ID_BYTES ||
            peerSessionId.size != UwbSpikePayloadCodec.SESSION_ID_BYTES
        ) {
            return PlanResult.Refused(
                PlanRefusal.BAD_SESSION_ID,
                "${ownSessionId.size}/${peerSessionId.size} B, want ${UwbSpikePayloadCodec.SESSION_ID_BYTES}",
            )
        }
        if (ownSessionId.contentEquals(peerSessionId)) {
            return PlanResult.Refused(PlanRefusal.PEER_IS_SELF, "scanned this phone's own code")
        }

        val ownHex = ownSessionId.toHex()
        val peerHex = peerSessionId.toHex()
        // A stable order of the pair, so both phones derive the same two addresses.
        val first = if (ownHex < peerHex) ownSessionId else peerSessionId
        val second = if (ownHex < peerHex) peerSessionId else ownSessionId

        val base = MessageDigest.getInstance("SHA-256").run {
            update(LABEL.toByteArray(Charsets.UTF_8))
            update(first)
            update(second)
            digest()
        }
        val tail = MessageDigest.getInstance("SHA-256").run {
            update(base)
            update(0x01.toByte())
            digest()
        }

        var sessionId = ((base[0].toInt() and 0xFF) shl 24) or
            ((base[1].toInt() and 0xFF) shl 16) or
            ((base[2].toInt() and 0xFF) shl 8) or
            (base[3].toInt() and 0xFF)
        sessionId = sessionId and 0x7FFFFFFF
        if (sessionId == 0) sessionId = 0x5350494B // "SPIK": a zero session id is not a session

        val firstAddress = base.copyOfRange(4, 4 + ADDRESS_BYTES)
        val secondAddress = base.copyOfRange(4 + ADDRESS_BYTES, 4 + 2 * ADDRESS_BYTES)
        val sessionKey = tail.copyOfRange(0, KEY_BYTES)

        val ownIsFirst = ownHex < peerHex
        return PlanResult.Derived(
            UwbSpikeSessionPlan(
                role = if (ownIsFirst) {
                    UwbSpikeSessionPlan.SpikeRole.CONTROLLER
                } else {
                    UwbSpikeSessionPlan.SpikeRole.CONTROLEE
                },
                sessionId = sessionId,
                ownAddress = if (ownIsFirst) firstAddress else secondAddress,
                peerAddress = if (ownIsFirst) secondAddress else firstAddress,
                sessionKey = sessionKey,
                peerFingerprint = UwbSpikePayloadCodec.checksumHex(peerSessionId),
            ),
        )
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}
