package org.linkup.app.protocol

/**
 * AUDIT-3: what a scanned `linkup://pair` QR is allowed to do.
 *
 * A v1 QR has no LOW-2 X25519/Ed25519 keys, so adding it creates a friend with no location on the
 * radar. Refuse it and ask the friend to update. Scanning your own QR is refused explicitly.
 * Decoding remains in [QrPayloadCodec]; this is only the import policy and is unit-testable.
 */
sealed class FriendQrDecision {
    /** The QR belongs to this phone; never add yourself as a friend. */
    object OwnCode : FriendQrDecision()

    /** A v1 QR from another phone; do not add a keyless friend. */
    object V1NeedsUpdate : FriendQrDecision()

    /** A v2 QR from another phone; start the LOW-2 pairing request. */
    data class PairV2(val payload: QrPayload.FriendPair) : FriendQrDecision()
}

object QrScanPolicy {
    fun decide(payload: QrPayload.FriendPair, ownUserId: Bytes8): FriendQrDecision = when {
        payload.userId == ownUserId -> FriendQrDecision.OwnCode
        !payload.isV2 -> FriendQrDecision.V1NeedsUpdate
        else -> FriendQrDecision.PairV2(payload)
    }
}
