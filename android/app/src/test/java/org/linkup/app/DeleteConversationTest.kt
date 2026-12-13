package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.linkup.app.ble.ConversationHistoryStore
import org.linkup.app.ble.ConversationSorter
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.FileSeenSetStore
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import java.io.File

class DeleteConversationTest {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private fun id(hex: String): Bytes8 = Bytes8.fromHex(hex)

    @Test
    fun deleteConversationClearsTargetPeerHistoryAndPersistsAcrossReload() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val alice = id("a1a1a1a1a1a1a1a1")
        val bob = id("b2b2b2b2b2b2b2b2")

        val store = ConversationHistoryStore(file)
        store.addMessage(DeliveredMessageItem(id("1000000000000001"), "hi alice", "me -> Alice", 1_000L, true, peerUserId = alice))
        store.addMessage(DeliveredMessageItem(id("1000000000000002"), "yo from alice", "Alice -> me", 2_000L, false, peerUserId = alice))
        store.addMessage(DeliveredMessageItem(id("2000000000000001"), "hi bob", "me -> Bob", 3_000L, true, peerUserId = bob))

        val removed = store.deleteConversation(alice, "Alice")
        assertEquals(2, removed)
        assertEquals(0, store.messagesForPeer(alice, "Alice").size)
        assertEquals(listOf("hi bob"), store.messagesForPeer(bob, "Bob").map { it.text })

        // Reload persisted file: Alice stays at 0 messages, Bob persists cleanly
        val reloaded = ConversationHistoryStore(file)
        assertEquals(0, reloaded.messagesForPeer(alice, "Alice").size)
        assertEquals(listOf("hi bob"), reloaded.messagesForPeer(bob, "Bob").map { it.text })
    }

    @Test
    fun deleteConversationKeepsFriendPairedAndDropsBelowActiveConversations() {
        var clock = 1_797_070_000_000L
        val registry = PeerSessionRegistry(clockMs = { clock })
        val alice = id("a1a1a1a1a1a1a1a1")
        val bob = id("b2b2b2b2b2b2b2b2")

        registry.pairFriend(alice, "Alice")
        clock += 1_000L
        registry.pairFriend(bob, "Bob")

        val store = ConversationHistoryStore(null)
        store.addMessage(DeliveredMessageItem(id("2000000000000001"), "old bob", "me -> Bob", 10_000L, true, peerUserId = bob))
        store.addMessage(DeliveredMessageItem(id("1000000000000001"), "newer alice", "Alice -> me", 20_000L, false, peerUserId = alice))

        // Before delete: Alice is #1 (newer msg)
        val beforeOrder = ConversationSorter.sortPairedFriends(
            registry.pairedFriendRecords(),
            store.snapshot(),
            store.interactionSequences(),
        )
        assertEquals(listOf(alice, bob), beforeOrder.map { it.userId })

        // Delete Alice's conversation -> Alice stays paired, drops below Bob (who still has msgs)
        store.deleteConversation(alice, "Alice")
        assertTrue(registry.pairedFriends().containsKey(alice))
        assertEquals("Alice", registry.pairedFriends()[alice])

        val afterOrder = ConversationSorter.sortPairedFriends(
            registry.pairedFriendRecords(),
            store.snapshot(),
            store.interactionSequences(),
        )
        assertEquals(listOf(bob, alice), afterOrder.map { it.userId })
    }

    @Test
    fun deleteConversationPreservesDedupSetSoOldMsgIdNeverReappearsAndNewMsgStartsFresh() {
        val ownId = id("0101010101010101")
        val alice = id("a1a1a1a1a1a1a1a1")
        val seenFile = File(tmpDir.root, "relay/seen_dedup_v1.dat")
        val historyFile = File(tmpDir.root, "messages/history_v1.dat")
        val nowSec = 1_797_075_000L

        val registry = PeerSessionRegistry()
        registry.pairFriend(alice, "Alice")

        val history = ConversationHistoryStore(historyFile)
        val engine = RelayEngine(
            ownUserId = ownId,
            orgKeyStore = OrgKeyStore(),
            clockSec = { nowSec },
            seenPersistence = FileSeenSetStore(seenFile),
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    history.addMessage(
                        DeliveredMessageItem(
                            msgId = frame.msgId,
                            text = frame.msgText ?: "",
                            hopTraceDisplay = "Alice -> me",
                            timestampMs = nowSec * 1000L,
                            isOutgoing = false,
                            peerUserId = frame.srcId,
                        ),
                    )
                }
            },
        )

        val oldMsgId = id("aaaaaaaaaaaaaaaa")
        val oldFrame = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0,
            hopCount = 0,
            maxHops = 2,
            msgId = oldMsgId,
            createdAt = nowSec,
            ttlSec = 3600,
            srcId = alice,
            dstId = ownId,
            hopTrace = emptyList(),
            payload = "Old message before delete".toByteArray(Charsets.UTF_8),
        )
        assertTrue(engine.onReceiveRaw(FrameCodec.encode(oldFrame)) is ReceiveOutcome.Deliver)
        assertEquals(1, history.messagesForPeer(alice, "Alice").size)

        // Delete Alice's conversation (persisted + in-memory); friend & dedup remain intact
        assertEquals(1, history.deleteConversation(alice, "Alice"))
        assertEquals(0, history.messagesForPeer(alice, "Alice").size)
        assertTrue(registry.pairedFriends().containsKey(alice))

        // Replaying the old msg_id over BLE MUST be dropped as DUPLICATE and NOT reappear
        val replayDecision = engine.onReceiveRaw(FrameCodec.encode(oldFrame))
        assertTrue(replayDecision is ReceiveOutcome.Drop && replayDecision.reason == DropReason.DUPLICATE)
        assertEquals(0, history.messagesForPeer(alice, "Alice").size)

        // Even after restarting both stores from disk, old msg_id stays blocked
        val historyAfterRestart = ConversationHistoryStore(historyFile)
        val engineAfterRestart = RelayEngine(
            ownUserId = ownId,
            orgKeyStore = OrgKeyStore(),
            clockSec = { nowSec + 5 },
            seenPersistence = FileSeenSetStore(seenFile),
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    historyAfterRestart.addMessage(
                        DeliveredMessageItem(
                            msgId = frame.msgId,
                            text = frame.msgText ?: "",
                            hopTraceDisplay = "Alice -> me",
                            timestampMs = (nowSec + 5) * 1000L,
                            isOutgoing = false,
                            peerUserId = frame.srcId,
                        ),
                    )
                }
            },
        )
        val replayAfterRestart = engineAfterRestart.onReceiveRaw(FrameCodec.encode(oldFrame))
        assertTrue(replayAfterRestart is ReceiveOutcome.Drop && replayAfterRestart.reason == DropReason.DUPLICATE)
        assertEquals(0, historyAfterRestart.messagesForPeer(alice, "Alice").size)

        // New message with fresh msg_id starts a clean new conversation normally
        val newFrame = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0,
            hopCount = 0,
            maxHops = 2,
            msgId = id("bbbbbbbbbbbbbbbb"),
            createdAt = nowSec + 5,
            ttlSec = 3600,
            srcId = alice,
            dstId = ownId,
            hopTrace = emptyList(),
            payload = "Fresh chat after delete!".toByteArray(Charsets.UTF_8),
        )
        assertTrue(engineAfterRestart.onReceiveRaw(FrameCodec.encode(newFrame)) is ReceiveOutcome.Deliver)
        assertEquals(listOf("Fresh chat after delete!"), historyAfterRestart.messagesForPeer(alice, "Alice").map { it.text })
    }

    @Test
    fun deleteAllConversationsClearsAllThreadsAndKeepsFriendsIntact() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val alice = id("a1a1a1a1a1a1a1a1")
        val bob = id("b2b2b2b2b2b2b2b2")
        val registry = PeerSessionRegistry()
        registry.pairFriend(alice, "Alice")
        registry.pairFriend(bob, "Bob")

        val store = ConversationHistoryStore(file)
        store.addMessage(DeliveredMessageItem(id("1000000000000001"), "hi alice", "me -> Alice", 1_000L, true, peerUserId = alice))
        store.addMessage(DeliveredMessageItem(id("2000000000000001"), "hi bob", "me -> Bob", 2_000L, true, peerUserId = bob))

        assertEquals(2, store.deleteAllConversations())
        assertTrue(store.snapshot().isEmpty())
        assertTrue(ConversationHistoryStore(file).snapshot().isEmpty())
        assertEquals(setOf(alice, bob), registry.pairedFriends().keys)
    }

    @Test
    fun afterDeleteConversationFriendLeavesConversationRowsButStaysInPairedFriends() {
        val file = File(tmpDir.root, "messages/history_partition_v1.dat")
        val alice = id("a1a1a1a1a1a1a1a1")
        val bob = id("b2b2b2b2b2b2b2b2")
        val friends = listOf(
            org.linkup.app.ble.PairedFriendRecord(alice, "Alice", pairedAtMs = 100L),
            org.linkup.app.ble.PairedFriendRecord(bob, "Bob", pairedAtMs = 200L),
        )
        val store = ConversationHistoryStore(file)
        store.addMessage(DeliveredMessageItem(id("1000000000000001"), "hi alice", "me -> Alice", 1_000L, true, peerUserId = alice))
        store.addMessage(DeliveredMessageItem(id("2000000000000001"), "hi bob", "me -> Bob", 2_000L, true, peerUserId = bob))

        val before = org.linkup.app.ble.ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertEquals(listOf(bob, alice), before.conversationRows.map { it.userId })
        assertTrue(before.friendsWithoutMessages.isEmpty())

        // Delete Bob's conversation -> Bob disappears from conversationRows, remains in friendsWithoutMessages
        store.deleteConversation(bob)
        val afterBobDelete = org.linkup.app.ble.ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertEquals(listOf(alice), afterBobDelete.conversationRows.map { it.userId })
        assertEquals(listOf(bob), afterBobDelete.friendsWithoutMessages.map { it.userId })

        // Delete Alice's conversation -> conversationRows empty ("No conversations yet"), both still paired friends
        store.deleteConversation(alice)
        val afterAllDelete = org.linkup.app.ble.ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertTrue(afterAllDelete.conversationRows.isEmpty())
        assertEquals(listOf(bob, alice), afterAllDelete.friendsWithoutMessages.map { it.userId })

        // New message to Bob puts Bob back into conversationRows
        store.addMessage(DeliveredMessageItem(id("2000000000000002"), "back again", "me -> Bob", 3_000L, true, peerUserId = bob))
        val afterNewMsg = org.linkup.app.ble.ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertEquals(listOf(bob), afterNewMsg.conversationRows.map { it.userId })
        assertEquals(listOf(alice), afterNewMsg.friendsWithoutMessages.map { it.userId })
    }
}
