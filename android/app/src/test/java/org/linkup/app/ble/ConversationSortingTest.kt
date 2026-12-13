package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Test
import org.linkup.app.protocol.Bytes8

class ConversationSortingTest {

    private fun id(hex: String): Bytes8 = Bytes8.fromHex(hex)

    @Test
    fun friendsWithoutMessagesSortedByPairedAtDescThenNameCaseInsensitiveThenId() {
        val idA = id("a1a1a1a1a1a1a1a1")
        val idB = id("b2b2b2b2b2b2b2b2")
        val idC = id("c3c3c3c3c3c3c3c3")
        val idD = id("d4d4d4d4d4d4d4d4")

        val base = 1_797_064_800_000L
        val friendA = PairedFriendRecord(idA, "Alex", base)
        val friendB = PairedFriendRecord(idB, "Bella", base + 60_000L)
        val friendC = PairedFriendRecord(idC, "charlie", base + 60_000L)
        val friendD = PairedFriendRecord(idD, "Dana", base + 120_000L)

        val sorted = ConversationSorter.sortPairedFriends(
            listOf(friendA, friendC, friendB, friendD),
            messages = emptyList(),
        )

        // Dana (t+120s) -> Bella (t+60s, "Bella" < "charlie") -> charlie (t+60s) -> Alex (t+0)
        assertEquals(listOf(idD, idB, idC, idA), sorted.map { it.userId })
    }

    @Test
    fun sendingMessageMovesFriendToTop() {
        val idA = id("a1a1a1a1a1a1a1a1")
        val idB = id("b2b2b2b2b2b2b2b2")
        val base = 1_797_064_800_000L

        val friendA = PairedFriendRecord(idA, "Alex", base + 100_000L)
        val friendB = PairedFriendRecord(idB, "Bella", base)

        val outgoingToB = DeliveredMessageItem(
            msgId = id("1010101010101010"),
            text = "Meet at Main Stage!",
            hopTraceDisplay = "me -> Bella",
            timestampMs = base + 200_000L,
            isOutgoing = true,
            peerUserId = idB,
        )

        val sorted = ConversationSorter.sortPairedFriends(
            listOf(friendA, friendB),
            messages = listOf(outgoingToB),
            interactionSequenceByPeerId = mapOf(idB to 1L),
        )

        assertEquals(listOf(idB, idA), sorted.map { it.userId })
    }

    @Test
    fun receivingMessageMovesSenderAbovePreviousConversation() {
        val idA = id("a1a1a1a1a1a1a1a1")
        val idB = id("b2b2b2b2b2b2b2b2")
        val base = 1_797_064_800_000L

        val friendA = PairedFriendRecord(idA, "Alex", base)
        val friendB = PairedFriendRecord(idB, "Bella", base + 10_000L)

        val sentToA = DeliveredMessageItem(
            msgId = id("1111111111111111"),
            text = "On my way",
            hopTraceDisplay = "me -> Alex",
            timestampMs = base + 100_000L,
            isOutgoing = true,
            peerUserId = idA,
        )
        val receivedFromB = DeliveredMessageItem(
            msgId = id("2222222222222222"),
            text = "Near Garden Stage!",
            hopTraceDisplay = "Bella -> me",
            timestampMs = base + 120_000L,
            isOutgoing = false,
            peerUserId = idB,
        )

        // Even when messages are passed unsorted, max(timestampMs) per peer wins
        val sorted = ConversationSorter.sortPairedFriends(
            listOf(friendA, friendB),
            messages = listOf(receivedFromB, sentToA),
            interactionSequenceByPeerId = mapOf(idA to 1L, idB to 2L),
        )

        assertEquals(listOf(idB, idA), sorted.map { it.userId })
    }

    @Test
    fun sameTimestampTieBreakUsesMonotonicInteractionSequence() {
        val idA = id("a1a1a1a1a1a1a1a1")
        val idB = id("b2b2b2b2b2b2b2b2")
        val exactSameMs = 1_797_064_900_000L

        val friendA = PairedFriendRecord(idA, "Alex", exactSameMs)
        val friendB = PairedFriendRecord(idB, "Bella", exactSameMs - 60_000L)

        val msgA = DeliveredMessageItem(
            msgId = id("1111111111111111"),
            text = "Hi Alex",
            hopTraceDisplay = "me -> Alex",
            timestampMs = exactSameMs,
            isOutgoing = true,
            peerUserId = idA,
        )
        val msgB = DeliveredMessageItem(
            msgId = id("2222222222222222"),
            text = "Hey from Bella",
            hopTraceDisplay = "Bella -> me",
            timestampMs = exactSameMs,
            isOutgoing = false,
            peerUserId = idB,
        )

        val sorted = ConversationSorter.sortPairedFriends(
            listOf(friendA, friendB),
            messages = listOf(msgA, msgB),
            interactionSequenceByPeerId = mapOf(idA to 1L, idB to 2L),
        )

        assertEquals(listOf(idB, idA), sorted.map { it.userId })
    }

    @Test
    fun messagedFriendPrecedesNewlyPairedFriendWithoutMessages() {
        val idA = id("a1a1a1a1a1a1a1a1")
        val idC = id("c3c3c3c3c3c3c3c3")
        val base = 1_797_064_800_000L

        val friendA = PairedFriendRecord(idA, "Alex", base)
        val friendC = PairedFriendRecord(idC, "Cleo", base + 500_000L)

        val olderMsgA = DeliveredMessageItem(
            msgId = id("1111111111111111"),
            text = "Earlier chat",
            hopTraceDisplay = "Alex -> me",
            timestampMs = base + 10_000L,
            isOutgoing = false,
            peerUserId = idA,
        )

        val sorted = ConversationSorter.sortPairedFriends(
            listOf(friendC, friendA),
            messages = listOf(olderMsgA),
            interactionSequenceByPeerId = mapOf(idA to 1L),
        )

        assertEquals(listOf(idA, idC), sorted.map { it.userId })
    }

    @Test
    fun peerRegistryTracksPairedAtAndMessagesForPeerSortsChronologically() {
        var nowMs = 1_797_064_800_000L
        val registry = PeerSessionRegistry(clockMs = { nowMs })
        val idA = id("a1a1a1a1a1a1a1a1")
        val idB = id("b2b2b2b2b2b2b2b2")

        registry.pairFriend(idA, "Alex")
        nowMs += 5_000L
        registry.pairFriend(idB, "Bella")
        // Updating displayName preserves original pairedAtMs
        nowMs += 10_000L
        registry.pairFriend(idA, "Alex Renamed")

        val records = registry.pairedFriendRecords()
        assertEquals(listOf(idB, idA), ConversationSorter.sortPairedFriends(records, emptyList()).map { it.userId })

        val m2 = DeliveredMessageItem(id("2222222222222222"), "second", "me -> Alex", 200L, true, peerUserId = idA)
        val m1 = DeliveredMessageItem(id("1111111111111111"), "first", "Alex -> me", 100L, false, peerUserId = idA)
        val otherViaAlexRelay = DeliveredMessageItem(
            id("3333333333333333"),
            "relayed via Alex",
            "Bella -> Alex -> me",
            150L,
            false,
            peerUserId = idB,
        )

        val alexMsgs = ConversationSorter.messagesForPeer(idA, "Alex", listOf(m2, otherViaAlexRelay, m1))
        assertEquals(listOf("first", "second"), alexMsgs.map { it.text })
    }
}
