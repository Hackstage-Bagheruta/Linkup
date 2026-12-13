package org.linkup.app.ble

import org.linkup.app.protocol.BleSpec

/**
 * Outgoing message delivery states (MSG-STATUS 489508d2 — UI-only on existing SPEC §4 RECEIPT).
 *
 * Uses plain attendee wording everywhere (never "ACK" / "RECEIPT").
 */
enum class MessageDeliveryStatus(val wireCode: String) {
    /** Queued locally, not yet handed over to any nearby phone/relay. */
    SENDING("sending"),

    /** Handed over to at least one nearby phone/relay (BLE write OK), awaiting delivery. */
    SENT("sent"),

    /** Delivery confirmed for this msg_id (keep hop trace as secondary detail). */
    DELIVERED("delivered"),

    /** TTL expired with no delivery confirmation (tap -> Retry). */
    NOT_DELIVERED("not_delivered");

    companion object {
        fun fromWireCode(code: String?): MessageDeliveryStatus? = when (code?.trim()?.lowercase()) {
            "sending" -> SENDING
            "sent" -> SENT
            "delivered" -> DELIVERED
            "not_delivered" -> NOT_DELIVERED
            else -> null
        }
    }
}

/**
 * Pure, deterministic state machine for outgoing message delivery status (MSG-STATUS 489508d2).
 */
object MessageStatusMachine {

    /**
     * Handles successful BLE handover of an outgoing message to at least one peer/relay.
     * Monotonic: never downgrades [MessageDeliveryStatus.DELIVERED] if confirmation arrived first.
     */
    fun onHandedOver(current: MessageDeliveryStatus): MessageDeliveryStatus = when (current) {
        MessageDeliveryStatus.SENDING -> MessageDeliveryStatus.SENT
        MessageDeliveryStatus.SENT -> MessageDeliveryStatus.SENT
        MessageDeliveryStatus.DELIVERED -> MessageDeliveryStatus.DELIVERED
        MessageDeliveryStatus.NOT_DELIVERED -> MessageDeliveryStatus.NOT_DELIVERED
    }

    /**
     * Handles delivery confirmation for an outgoing message.
     * Always transitions to [MessageDeliveryStatus.DELIVERED] (even if handover event arrived late
     * or confirmation is duplicated).
     */
    fun onDelivered(@Suppress("UNUSED_PARAMETER") current: MessageDeliveryStatus): MessageDeliveryStatus =
        MessageDeliveryStatus.DELIVERED

    /**
     * Computes effective status at [nowMs], transitioning unexpired non-delivered messages to
     * [MessageDeliveryStatus.NOT_DELIVERED] once `createdAtMs + ttlSec * 1000L` elapses.
     */
    fun effectiveStatus(
        stored: MessageDeliveryStatus,
        createdAtMs: Long,
        ttlSec: Int = BleSpec.DEFAULT_MSG_TTL_SEC,
        nowMs: Long = System.currentTimeMillis(),
    ): MessageDeliveryStatus {
        if (stored == MessageDeliveryStatus.DELIVERED) return MessageDeliveryStatus.DELIVERED
        if (ttlSec > 0 && nowMs >= createdAtMs + ttlSec.toLong() * 1000L) {
            return MessageDeliveryStatus.NOT_DELIVERED
        }
        return stored
    }

    /** Plain attendee status line shown below each outgoing chat bubble. */
    fun bubbleLabel(status: MessageDeliveryStatus, deliveredTrace: String? = null): String = when (status) {
        MessageDeliveryStatus.SENDING -> "\u25F7 Sending\u2026"
        MessageDeliveryStatus.SENT -> "\u2713 Sent"
        MessageDeliveryStatus.DELIVERED -> {
            if (!deliveredTrace.isNullOrBlank()) {
                "\u2713\u2713 Delivered \u00B7 $deliveredTrace"
            } else {
                "\u2713\u2713 Delivered"
            }
        }
        MessageDeliveryStatus.NOT_DELIVERED -> "! Not delivered \u00B7 Tap to retry"
    }

    /** Compact status icon prefix shown in the Conversations list preview for outgoing messages. */
    fun previewPrefix(status: MessageDeliveryStatus): String = when (status) {
        MessageDeliveryStatus.SENDING -> "\u25F7 "
        MessageDeliveryStatus.SENT -> "\u2713 "
        MessageDeliveryStatus.DELIVERED -> "\u2713\u2713 "
        MessageDeliveryStatus.NOT_DELIVERED -> "! "
    }
}
