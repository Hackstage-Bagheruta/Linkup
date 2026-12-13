package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.linkup.app.ble.ConversationDismissal
import org.linkup.app.ble.ConversationHistoryStore
import org.linkup.app.ble.ConversationSorter
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import java.io.File

/**
 * STUCK-UNKNOWN-SENDER (b7636b55): a conversation with an unpaired sender must be dismissible from the
 * Messages tab like any friend's conversation, and dismissing must delete that sender's stored messages for
 * good (across a relaunch).
 *
 * Repro from the human lead: A and B are friends, A sends a message, B removes A BEFORE it arrives, so B is
 * left with an inbound message from a sender who is no longer a friend. The F-02 row (30a8d85) shows it but
 * had no dismissal, so it sat in the Messages tab for ever.
 *
 * These are pure JVM tests over the same model the Messages tab is built from (`ConversationSorter` +
 * `ConversationHistoryStore` + `ConversationDismissal`); the row button itself is Android UI, verified on a
 * phone. Mirrors iOS `UnknownSenderDismissalTests`.
 */
class UnknownSenderDismissalTest {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private fun id(hex: String): Bytes8 = Bytes8.fromHex(hex)

    private val me = id("c3c3c3c3c3c3c3c3")
    private val friend = id("a1a1a1a1a1a1a1a1")
    private val stranger = id("5e5e5e5e5e5e5e5e")

    private fun inbound(msgId: String, text: String, from: Bytes8, atMs: Long) =
        DeliveredMessageItem(
            msgId = id(msgId),
            text = text,
            hopTraceDisplay = "",
            timestampMs = atMs,
            isOutgoing = false,
            peerUserId = from,
        )

    private fun store(file: File) = ConversationHistoryStore(file)

    private fun unknownIds(store: ConversationHistoryStore, paired: Set<Bytes8> = emptySet()): List<Bytes8> =
        ConversationSorter.unknownSenders(store.snapshot(), paired, me).map { it.peerUserId }

    // MARK: - 1. Dismiss removes the row AND the stored messages, across a relaunch

    @Test
    fun dismissingAnUnknownSenderClearsTheRowAndTheStoredMessagesAcrossRelaunch() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val store = store(file)
        store.addMessage(inbound("1000000000000051", "hey", stranger, 1_000L))
        store.addMessage(inbound("10000000000000a1", "from my friend", friend, 1_001L))

        // The row the Messages tab shows for the unknown sender, and the dismissal it must offer.
        val rows = ConversationSorter.unknownSenders(store.snapshot(), setOf(friend), me)
        assertEquals(listOf(stranger), rows.map { it.peerUserId })

        val target = ConversationDismissal.targetForUnknownSender(rows.first(), displayName = stranger.shortHex())
        assertTrue(target.isUnknownSender)
        assertEquals(stranger, target.peerUserId)
        // Same confirm-and-delete semantics as a friend's conversation.
        assertEquals("Delete conversation", target.confirmLabel)
        assertTrue(target.message.contains("from this phone only"))

        // Exactly what the row's dialog does.
        assertEquals(1, store.deleteConversation(target.peerUserId))

        val reloaded = store(file)
        assertTrue(unknownIds(reloaded, setOf(friend)).isEmpty())
        assertEquals(listOf("from my friend"), reloaded.snapshot().map { it.text })
    }

    @Test
    fun deletingAnUnpairedSenderIdOnlyTouchesThatSender() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val store = store(file)
        store.addMessage(inbound("1000000000000051", "spam 1", stranger, 1_000L))
        store.addMessage(inbound("1000000000000052", "spam 2", stranger, 1_001L))
        store.addMessage(inbound("10000000000000a1", "keep me", friend, 1_002L))

        assertEquals(2, store.deleteConversation(stranger))
        assertEquals(listOf("keep me"), store.snapshot().map { it.text })
    }

    // MARK: - 2. Policy: a later message from the same claimed id re-appears (no silent block)

    @Test
    fun dismissalDoesNotBlockLaterMessagesFromTheSameId() {
        val file = File(tmpDir.root, "messages/history_v1.dat")
        val store = store(file)
        store.addMessage(inbound("1000000000000051", "first", stranger, 1_000L))
        val row = ConversationSorter.unknownSenders(store.snapshot(), emptySet(), me).first()
        store.deleteConversation(ConversationDismissal.targetForUnknownSender(row, stranger.shortHex()).peerUserId)
        assertTrue(unknownIds(store).isEmpty())

        // A NEW msg_id from the same claimed id arrives after the dismissal.
        store.addMessage(inbound("1000000000000052", "again", stranger, 2_000L))
        assertEquals("must not be silently blocked", listOf(stranger), unknownIds(store))

        // ... and it is dismissible again, so nothing accumulates that the UI cannot clear.
        assertEquals(1, store.deleteConversation(stranger))
        assertTrue(unknownIds(store(file)).isEmpty())
    }

    // MARK: - 3. Re-pair: no ghost duplicate

    @Test
    fun rePairingAfterDismissalShowsTheFriendOnceWithNoGhostConversation() {
        var clock = 1_797_070_000_000L
        val registry = PeerSessionRegistry(clockMs = { clock })
        registry.pairFriend(friend, "Alex")
        val friends = registry.pairedFriends().map { (userId, name) ->
            org.linkup.app.ble.PairedFriendRecord(userId, name, 1_000L)
        }

        val file = File(tmpDir.root, "messages/history_v1.dat")
        val store = store(file)
        store.addMessage(inbound("10000000000000a1", "hi", friend, 1_000L))
        store.deleteConversation(friend) // B dismissed it

        // B re-adds A: A appears exactly once, under Friends, with no ghost conversation.
        val split = ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertTrue(split.conversationRows.isEmpty())
        assertEquals(listOf(friend), split.friendsWithoutMessages.map { it.userId })
        assertTrue(unknownIds(store, registry.pairedFriends().keys).isEmpty())

        // Kept messages instead of delete: re-pairing re-attaches to the friend row, still one row, no duplicate.
        store.addMessage(inbound("10000000000000a2", "kept", friend, 2_000L))
        val kept = ConversationSorter.partitionConversationsAndFriends(friends, store.snapshot())
        assertEquals(listOf(friend), kept.conversationRows.map { it.userId })
        assertTrue(unknownIds(store, registry.pairedFriends().keys).isEmpty())
    }

    // MARK: - 4. In-flight: friend removed while the frame is still in the relay path

    @Test
    fun frameArrivingAfterUnpairLandsInTheDismissibleUnknownBucket() {
        var clock = 1_797_070_000_000L
        val registry = PeerSessionRegistry(clockMs = { clock })
        registry.pairFriend(friend, "Alex")
        clock += 1_000
        assertTrue(registry.removeFriend(friend))

        val file = File(tmpDir.root, "messages/history_v1.dat")
        val store = store(file)
        assertTrue(unknownIds(store, registry.pairedFriends().keys).isEmpty())

        // The in-flight frame is delivered AFTER the removal: stored as an unpaired inbound row (F-02).
        store.addMessage(inbound("10000000000000a1", "in flight", friend, 3_000L))
        assertEquals(listOf(friend), unknownIds(store, registry.pairedFriends().keys))

        // ... and that bucket is dismissible, so nothing can sit there unremovably.
        val row = ConversationSorter.unknownSenders(store.snapshot(), registry.pairedFriends().keys, me).first()
        assertEquals(1, store.deleteConversation(ConversationDismissal.targetForUnknownSender(row, friend.shortHex()).peerUserId))
        assertTrue(unknownIds(store(file), registry.pairedFriends().keys).isEmpty())
        assertFalse(file.length() == 0L)
    }
}
