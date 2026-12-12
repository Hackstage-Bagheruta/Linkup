package org.linkup.app.protocol

/**
 * PAIR-ACK (`513d0bd2`): the gate sequence in front of an `IDENTITY` connect to an **unidentified** MAC,
 * split out of `LinkUpGattClient.handleScanResult` so the acceptance rule can be unit tested without a
 * `BluetoothAdapter` (the same reason iOS split `beginUnknownPeripheralConnect` out of
 * `tryConnectUnknownPeripheral`).
 *
 * Two modes:
 * - ordinary: the 3 s -> 6 s -> 12 s per-address backoff (`OutboundRetryPolicy.isAddressBackedOff`) then the
 *   TE-1 identity-connect throttle (`RelayConnectionController.tryAcquireIdentityConnect`);
 * - urgent pairing: while a `FRIEND_ACK`/`RECEIPT` window is open, those two are replaced by the 1 s urgent
 *   gate (per address *and* globally), so the initiator's next advert becomes the identity connect that
 *   drains the queued pairing frame. Purely local policy: no wire change, `SPEC.md §3.3`'s 4-connection cap
 *   and the iOS-overflow probe limiter still apply outside this decision.
 */
object IdentityConnectGate {

    enum class Outcome {
        /** Start the outbound session (it reads `IDENTITY` and drains eligible frames). */
        CONNECT,

        /** Ordinary mode: this address is inside its failure backoff. */
        SKIP_BACKOFF,

        /** Ordinary mode: the crowd identity throttle does not allow another `IDENTITY` read yet. */
        SKIP_THROTTLE,

        /** Urgent mode: the 1 s urgent rate limit is not satisfied yet. */
        SKIP_URGENT_RATE,
    }

    /**
     * @param urgentPairing a pairing frame window is open ([PairingAckPolicy.hasUrgentDelivery]).
     * @param isAddressBackedOff `OutboundRetryPolicy.isAddressBackedOff` for this MAC (read only in ordinary
     *   mode, so callers may compute it eagerly).
     * @param acquireUrgent [PairingAckPolicy.tryAcquireUrgentIdentityConnect] — records the attempt.
     * @param acquireIdentityThrottle `RelayConnectionController.tryAcquireIdentityConnect` — records the attempt.
     */
    fun decide(
        urgentPairing: Boolean,
        isAddressBackedOff: Boolean,
        acquireUrgent: () -> Boolean,
        acquireIdentityThrottle: () -> Boolean,
    ): Outcome {
        if (urgentPairing) {
            return if (acquireUrgent()) Outcome.CONNECT else Outcome.SKIP_URGENT_RATE
        }
        if (isAddressBackedOff) return Outcome.SKIP_BACKOFF
        return if (acquireIdentityThrottle()) Outcome.CONNECT else Outcome.SKIP_THROTTLE
    }
}
