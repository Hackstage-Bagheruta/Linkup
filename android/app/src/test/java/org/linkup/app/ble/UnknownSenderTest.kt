package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8

/** F-02: an inbound MSG from an unpaired sender must produce one visible Unknown Sender row. */
class UnknownSenderTest {

    private val own = Bytes8.fromHex("aaaaaaaaaaaaaaaa")
    private val bob = Bytes8.fromHex("bbbbbbbbbbbbbbbb")
    private val cleo = Bytes8.fromHex("cccccccccccccccc")

    private fun msg(
        idByte: Byte,
        peer: Bytes8,
        text: String,
        at: Long,
        outgoing: Boolean = false,
    ) = DeliveredMessageItem(
        msgId = Bytes8(ByteArray(8) { idByte }),
        text = text,
        hopTraceDisplay = "",
        timestampMs = at,
        isOutgoing = outgoing,
        peerUserId = peer,
    )

    @Test
    fun unpairedInboundSenderBecomesOneRowWithLatestText() {
        val rows = ConversationSorter.unknownSenders(
            messages = listOf(
                msg(1, bob, "old", 100),
                msg(2, bob, "new", 200),
                msg(3, cleo, "hi from Cleo", 150),
            ),
            pairedIds = emptySet(),
            ownId = own,
        )
        assertEquals(listOf(bob, cleo), rows.map { it.peerUserId })
        assertEquals("new", rows.first().lastText)
        assertEquals(200L, rows.first().lastTimestampMs)
    }

    @Test
    fun pairedOwnAndOutgoingMessagesAreNeverUnknownRows() {
        val rows = ConversationSorter.unknownSenders(
            messages = listOf(
                msg(1, bob, "I am a friend", 100),
                msg(2, own, "to myself", 110),
                msg(3, cleo, "outgoing to unpaired", 120, outgoing = true),
            ),
            pairedIds = setOf(bob),
            ownId = own,
        )
        assertTrue(rows.isEmpty())
    }
}
