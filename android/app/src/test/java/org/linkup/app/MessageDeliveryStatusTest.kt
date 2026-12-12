package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.linkup.app.ble.ConversationHistoryStore
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.MessageDeliveryStatus
import org.linkup.app.ble.MessageStatusMachine
import org.linkup.app.protocol.Bytes8
import org.linkup.app.ui.ConversationPreviewFormatter
import java.io.File

/**
 * MSG-STATUS (489508d2) Android unit tests:
 * 1. Full lifecycle: queued (SENDING) -> handed over (SENT) -> confirmed (DELIVERED).
 * 2. Expiry transitions: SENDING -> NOT_DELIVERED and SENT -> NOT_DELIVERED at TTL.
 * 3. Out-of-order receipt before "sent" event: transitions to DELIVERED, late markSent never downgrades.
 * 4. Duplicate receipt is idempotent and preserves the first delivered hop trace.
 * 5. Persistence across restart: all 4 states survive disk reload + TTL expiry evaluated on reload.
 * 6. Retry resets NOT_DELIVERED back to SENDING with new msg_id and fresh TTL.
 * 7. Preview icons & plain attendee wording (zero "ACK"/"RECEIPT" in user-facing labels).
 */
class MessageDeliveryStatusTest {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private val alice = Bytes8.fromHex("aaaaaaaaaaaaaaaa")

    private fun msg(
        hex: String,
        tsMs: Long = 10_000L,
        ttlSec: Int = 60,
        status: MessageDeliveryStatus = MessageDeliveryStatus.SENDING,
        deliveredTrace: String? = null,
    ) = DeliveredMessageItem(
        msgId = Bytes8.fromHex(hex),
        text = "Meet at Main Stage",
        hopTraceDisplay = "me -> Alice",
        timestampMs = tsMs,
        isOutgoing = true,
        deliveredTrace = deliveredTrace,
        peerUserId = alice,
        deliveryStatus = status,
        ttlSec = ttlSec,
    )

    @Test
    fun queuedToSentToDeliveredLifecycle() {
        var nowMs = 10_000L
        val store = ConversationHistoryStore(File(tmpDir.root, "history_v1.dat"), clockMs = { nowMs })
        val id = Bytes8.fromHex("0101010101010101")
        store.addMessage(msg("0101010101010101", tsMs = nowMs, ttlSec = 120))

        assertEquals(MessageDeliveryStatus.SENDING, store.snapshot().single().deliveryStatus)

        assertTrue(store.markSent(id))
        assertEquals(MessageDeliveryStatus.SENT, store.snapshot().single().deliveryStatus)

        assertTrue(store.markDelivered(id, "me -> Bob -> Alice"))
        val delivered = store.snapshot().single()
        assertEquals(MessageDeliveryStatus.DELIVERED, delivered.deliveryStatus)
        assertEquals("me -> Bob -> Alice", delivered.deliveredTrace)

        // Even after TTL elapses, DELIVERED never flips to NOT_DELIVERED.
        nowMs += 500_000L
        assertEquals(0, store.expireStaleOutgoing(nowMs))
        assertEquals(MessageDeliveryStatus.DELIVERED, store.snapshot().single().deliveryStatus)
    }

    @Test
    fun queuedAndSentExpireToNotDeliveredAtTtl() {
        var nowMs = 10_000L
        val store = ConversationHistoryStore(File(tmpDir.root, "history_v1.dat"), clockMs = { nowMs })
        val queuedId = Bytes8.fromHex("0202020202020201")
        val sentId = Bytes8.fromHex("0202020202020202")

        store.addMessage(msg("0202020202020201", tsMs = nowMs, ttlSec = 60))
        store.addMessage(msg("0202020202020202", tsMs = nowMs, ttlSec = 60))
        store.markSent(sentId)

        // Just before TTL (59.999s): still SENDING / SENT.
        nowMs = 69_999L
        assertEquals(0, store.expireStaleOutgoing(nowMs))
        assertEquals(MessageDeliveryStatus.SENDING, store.snapshot().first { it.msgId == queuedId }.deliveryStatus)
        assertEquals(MessageDeliveryStatus.SENT, store.snapshot().first { it.msgId == sentId }.deliveryStatus)

        // At TTL (60.000s): both expire to NOT_DELIVERED.
        nowMs = 70_000L
        assertEquals(2, store.expireStaleOutgoing(nowMs))
        assertEquals(MessageDeliveryStatus.NOT_DELIVERED, store.snapshot().first { it.msgId == queuedId }.deliveryStatus)
        assertEquals(MessageDeliveryStatus.NOT_DELIVERED, store.snapshot().first { it.msgId == sentId }.deliveryStatus)
    }

    @Test
    fun receiptBeforeSentEventNeverDowngradesDelivered() {
        val store = ConversationHistoryStore(File(tmpDir.root, "history_v1.dat"), clockMs = { 10_000L })
        val id = Bytes8.fromHex("0303030303030303")
        store.addMessage(msg("0303030303030303", tsMs = 10_000L, ttlSec = 120))

        // Receipt arrives directly while still SENDING (before write-OK handover callback).
        assertTrue(store.markDelivered(id, "me -> Alice"))
        assertEquals(MessageDeliveryStatus.DELIVERED, store.snapshot().single().deliveryStatus)

        // Late handover callback must be a no-op and never downgrade DELIVERED -> SENT.
        assertFalse(store.markSent(id))
        assertEquals(MessageDeliveryStatus.DELIVERED, store.snapshot().single().deliveryStatus)
        assertEquals("me -> Alice", store.snapshot().single().deliveredTrace)
    }

    @Test
    fun duplicateReceiptIsIdempotentAndPreservesFirstTrace() {
        val store = ConversationHistoryStore(File(tmpDir.root, "history_v1.dat"), clockMs = { 10_000L })
        val id = Bytes8.fromHex("0404040404040404")
        store.addMessage(msg("0404040404040404", tsMs = 10_000L, ttlSec = 120))

        assertTrue(store.markDelivered(id, "me -> Alice"))
        assertFalse(store.markDelivered(id, "me -> Relay -> Alice"))
        val item = store.snapshot().single()
        assertEquals(MessageDeliveryStatus.DELIVERED, item.deliveryStatus)
        assertEquals("me -> Alice", item.deliveredTrace)
    }

    @Test
    fun allFourStatesPersistAcrossRestartAndEvaluateExpiryOnReload() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val t0 = 100_000L
        val store1 = ConversationHistoryStore(file, clockMs = { t0 })

        val idSending = Bytes8.fromHex("0505050505050501")
        val idSent = Bytes8.fromHex("0505050505050502")
        val idDelivered = Bytes8.fromHex("0505050505050503")
        val idExpired = Bytes8.fromHex("0505050505050504")

        store1.addMessage(msg("0505050505050501", tsMs = t0, ttlSec = 300))
        store1.addMessage(msg("0505050505050502", tsMs = t0, ttlSec = 300))
        store1.addMessage(msg("0505050505050503", tsMs = t0, ttlSec = 30))
        store1.addMessage(msg("0505050505050504", tsMs = t0, ttlSec = 30))

        store1.markSent(idSent)
        store1.markDelivered(idDelivered, "me -> Alice")

        // Relaunch 60 seconds later: idSending (TTL 300s) stays SENDING, idSent stays SENT,
        // idDelivered stays DELIVERED, and idExpired (TTL 30s) loads as NOT_DELIVERED!
        val store2 = ConversationHistoryStore(file, clockMs = { t0 + 60_000L })
        val byId = store2.snapshot().associateBy { it.msgId }

        assertEquals(MessageDeliveryStatus.SENDING, byId[idSending]?.deliveryStatus)
        assertEquals(MessageDeliveryStatus.SENT, byId[idSent]?.deliveryStatus)
        assertEquals(MessageDeliveryStatus.DELIVERED, byId[idDelivered]?.deliveryStatus)
        assertEquals("me -> Alice", byId[idDelivered]?.deliveredTrace)
        assertEquals(MessageDeliveryStatus.NOT_DELIVERED, byId[idExpired]?.deliveryStatus)
    }

    @Test
    fun retryTransitionsNotDeliveredBackToSendingWithFreshIdAndTtl() {
        var nowMs = 10_000L
        val store = ConversationHistoryStore(File(tmpDir.root, "history_v1.dat"), clockMs = { nowMs })
        val oldId = Bytes8.fromHex("0606060606060601")
        val newId = Bytes8.fromHex("0606060606060602")

        store.addMessage(msg("0606060606060601", tsMs = nowMs, ttlSec = 30))
        nowMs = 50_000L
        assertEquals(1, store.expireStaleOutgoing(nowMs))
        assertEquals(MessageDeliveryStatus.NOT_DELIVERED, store.snapshot().single().deliveryStatus)

        val retried = store.replaceForRetry(oldId, newId, newTimestampMs = nowMs, newTtlSec = 120)
        assertEquals(newId, retried?.msgId)
        assertEquals(MessageDeliveryStatus.SENDING, retried?.deliveryStatus)
        assertNull(retried?.deliveredTrace)
        assertEquals(1, store.snapshot().size)
        assertEquals(MessageDeliveryStatus.SENDING, store.snapshot().single().deliveryStatus)
    }

    @Test
    fun previewIconsAndBubbleLabelsUsePlainAttendeeWording() {
        val sending = msg("0707070707070701", status = MessageDeliveryStatus.SENDING)
        val sent = msg("0707070707070702", status = MessageDeliveryStatus.SENT)
        val delivered = msg("0707070707070703", status = MessageDeliveryStatus.DELIVERED, deliveredTrace = "me -> Alice")
        val failed = msg("0707070707070704", status = MessageDeliveryStatus.NOT_DELIVERED)

        assertEquals("\u25F7 You: Meet at Main Stage", ConversationPreviewFormatter.formatRowSubtitle(alice, sending))
        assertEquals("\u2713 You: Meet at Main Stage", ConversationPreviewFormatter.formatRowSubtitle(alice, sent))
        assertEquals("\u2713\u2713 You: Meet at Main Stage", ConversationPreviewFormatter.formatRowSubtitle(alice, delivered))
        assertEquals("! You: Meet at Main Stage", ConversationPreviewFormatter.formatRowSubtitle(alice, failed))

        val labels = listOf(
            MessageStatusMachine.bubbleLabel(MessageDeliveryStatus.SENDING),
            MessageStatusMachine.bubbleLabel(MessageDeliveryStatus.SENT),
            MessageStatusMachine.bubbleLabel(MessageDeliveryStatus.DELIVERED, "me -> Alice"),
            MessageStatusMachine.bubbleLabel(MessageDeliveryStatus.NOT_DELIVERED),
        )
        assertTrue(labels[0].contains("Sending"))
        assertTrue(labels[1].contains("Sent"))
        assertTrue(labels[2].contains("Delivered"))
        assertTrue(labels[3].contains("Not delivered") && labels[3].contains("retry", ignoreCase = true))

        for (label in labels) {
            assertFalse("Must not leak ACK in UI: $label", label.contains("ACK", ignoreCase = true))
            assertFalse("Must not leak RECEIPT in UI: $label", label.contains("RECEIPT", ignoreCase = true))
        }
    }
}
