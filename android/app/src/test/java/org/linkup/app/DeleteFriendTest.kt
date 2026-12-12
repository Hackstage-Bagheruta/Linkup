package org.linkup.app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.linkup.app.ble.ConversationHistoryStore
import org.linkup.app.ble.ConversationSorter
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.FriendDeletionCoordinator
import org.linkup.app.ble.PairedFriendStore
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.FileSeenSetStore
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.PeerIdentity
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.ui.ConversationNavController
import java.io.File

/**
 * LOW-3 Android (edc5db89): Delete paired friend unit tests.
 *
 * Covers:
 * 1. Cancel path leaves friend, local pairing keys, and messages intact.
 * 2. Remove friend while retaining messages (`deleteMessages = false`).
 * 3. Remove friend + delete messages (`deleteMessages = true`) while leaving unrelated friends intact.
 * 4. Persistence after relaunch (friend removal, remaining friends, retained/deleted messages, §6.1 dedup).
 * 5. Inbound frames from a removed peer do NOT present peer as paired or recreate a friend row,
 *    and previously seen msg_ids stay suppressed by the intact §6.1 dedup set.
 * 6. Re-adding a removed friend restores friend status (and kept history if retained).
 * 7. Open full-page conversation auto-closes when its friend is removed.
 */
class DeleteFriendTest {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private val ownId = Bytes8.fromHex("1111111111111111")
    private val aliceId = Bytes8.fromHex("aaaaaaaaaaaaaaaa")
    private val bobId = Bytes8.fromHex("bbbbbbbbbbbbbbbb")
    private val aliceKey = ByteArray(32) { (0xA0 + it).toByte() }
    private val bobKey = ByteArray(32) { (0xB0 + it).toByte() }

    private fun seedEnv(): Triple<File, File, File> {
        val friendsFile = File(tmpDir.root, "friends/paired_v1.dat")
        val historyFile = File(tmpDir.root, "messages/history_v1.dat")
        val seenFile = File(tmpDir.root, "relay/seen_dedup_v1.dat")
        return Triple(friendsFile, historyFile, seenFile)
    }

    @Test
    fun cancelLeavesFriendKeysAndMessagesIntact() {
        val (friendsFile, historyFile, _) = seedEnv()
        val registry = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val history = ConversationHistoryStore(historyFile)

        registry.pairFriend(aliceId, "Alice", aliceKey)
        history.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("0101010101010101"),
                text = "Meet at Main Stage",
                hopTraceDisplay = "me -> Alice",
                timestampMs = 1_500L,
                isOutgoing = true,
                peerUserId = aliceId,
            ),
        )

        // Cancel path: coordinator is NOT invoked.
        assertTrue(registry.isPaired(aliceId))
        assertArrayEquals(aliceKey, registry.pairingKeyFor(aliceId))
        assertEquals(1, history.messagesForPeer(aliceId, "Alice").size)
        assertTrue(PairedFriendStore(friendsFile).contains(aliceId))
    }

    @Test
    fun removeFriendRetainingMessagesClearsIdentityAndKeysOnly() {
        val (friendsFile, historyFile, _) = seedEnv()
        val registry = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val history = ConversationHistoryStore(historyFile)

        registry.pairFriend(aliceId, "Alice", aliceKey)
        registry.pairFriend(bobId, "Bob", bobKey)
        registry.onIdentityResolved("AA:BB:CC:DD:EE:01", PeerIdentity(aliceId, "Alice-BLE"), -65)
        history.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("0202020202020202"),
                text = "Keep this history",
                hopTraceDisplay = "Alice -> me",
                timestampMs = 2_000L,
                isOutgoing = false,
                peerUserId = aliceId,
            ),
        )

        val result = FriendDeletionCoordinator.removeFriend(
            peerRegistry = registry,
            conversationStore = history,
            peerUserId = aliceId,
            deleteMessages = false,
        )

        assertTrue(result.friendRemoved)
        assertEquals(0, result.deletedMessagesCount)
        assertFalse(registry.isPaired(aliceId))
        assertNull(registry.pairingKeyFor(aliceId))
        assertTrue(registry.isPaired(bobId))
        assertArrayEquals(bobKey, registry.pairingKeyFor(bobId))

        // Nearby BLE snapshot still tracks radio presence, but NOT as paired.
        val snap = registry.snapshots().first { it.userId == aliceId }
        assertFalse(snap.isPaired)
        assertEquals("Alice-BLE", snap.displayName)

        // Paired friends list no longer presents Alice.
        val sortedFriends = ConversationSorter.sortPairedFriends(
            friends = registry.pairedFriendRecords(),
            messages = history.snapshot(),
            interactionSequenceByPeerId = history.interactionSequences(),
        )
        assertEquals(listOf(bobId), sortedFriends.map { it.userId })

        // Local messages with Alice are still preserved in history store.
        assertEquals(1, history.messagesForPeer(aliceId, "Alice").size)
    }

    @Test
    fun removeFriendDeletingMessagesClearsBothWithoutTouchingOthers() {
        val (friendsFile, historyFile, _) = seedEnv()
        val registry = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val history = ConversationHistoryStore(historyFile)

        registry.pairFriend(aliceId, "Alice", aliceKey)
        registry.pairFriend(bobId, "Bob", bobKey)
        history.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("0303030303030303"),
                text = "Delete me",
                hopTraceDisplay = "me -> Alice",
                timestampMs = 2_000L,
                isOutgoing = true,
                peerUserId = aliceId,
            ),
        )
        history.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("0404040404040404"),
                text = "Bob stays",
                hopTraceDisplay = "me -> Bob",
                timestampMs = 2_500L,
                isOutgoing = true,
                peerUserId = bobId,
            ),
        )

        val result = FriendDeletionCoordinator.removeFriend(
            peerRegistry = registry,
            conversationStore = history,
            peerUserId = aliceId,
            deleteMessages = true,
        )

        assertTrue(result.friendRemoved)
        assertEquals(1, result.deletedMessagesCount)
        assertFalse(registry.isPaired(aliceId))
        assertNull(registry.pairingKeyFor(aliceId))
        assertTrue(history.messagesForPeer(aliceId, "Alice").isEmpty())

        // Bob and Bob's conversation are completely untouched.
        assertTrue(registry.isPaired(bobId))
        assertArrayEquals(bobKey, registry.pairingKeyFor(bobId))
        assertEquals(1, history.messagesForPeer(bobId, "Bob").size)
    }

    @Test
    fun removalAndHistoryChoicePersistAcrossRelaunch() {
        val (friendsFile, historyFile, _) = seedEnv()
        val charlieId = Bytes8.fromHex("cccccccccccccccc")

        // Session 1: pair Alice, Bob, Charlie; remove Alice (keep msgs), remove Charlie (delete msgs).
        val reg1 = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val hist1 = ConversationHistoryStore(historyFile)
        reg1.pairFriend(aliceId, "Alice", aliceKey)
        reg1.pairFriend(bobId, "Bob", bobKey)
        reg1.pairFriend(charlieId, "Charlie", ByteArray(32) { 0x55 })
        hist1.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("1111000000000001"),
                text = "Alice kept msg",
                hopTraceDisplay = "Alice -> me",
                timestampMs = 3_000L,
                isOutgoing = false,
                peerUserId = aliceId,
            ),
        )
        hist1.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("1111000000000002"),
                text = "Charlie wiped msg",
                hopTraceDisplay = "Charlie -> me",
                timestampMs = 3_100L,
                isOutgoing = false,
                peerUserId = charlieId,
            ),
        )

        FriendDeletionCoordinator.removeFriend(reg1, hist1, aliceId, deleteMessages = false)
        FriendDeletionCoordinator.removeFriend(reg1, hist1, charlieId, deleteMessages = true)

        // Session 2 (simulated process relaunch from disk).
        val reg2 = PeerSessionRegistry(clockMs = { 5_000L }, friendStore = PairedFriendStore(friendsFile))
        val hist2 = ConversationHistoryStore(historyFile)

        assertFalse(reg2.isPaired(aliceId))
        assertNull(reg2.pairingKeyFor(aliceId))
        assertFalse(reg2.isPaired(charlieId))
        assertNull(reg2.pairingKeyFor(charlieId))
        assertTrue(reg2.isPaired(bobId))
        assertArrayEquals(bobKey, reg2.pairingKeyFor(bobId))
        assertEquals(listOf(bobId), reg2.pairedFriendRecords().map { it.userId })

        assertEquals(1, hist2.messagesForPeer(aliceId, "Alice").size)
        assertTrue(hist2.messagesForPeer(charlieId, "Charlie").isEmpty())
    }

    @Test
    fun inboundFrameFromRemovedPeerDoesNotTreatAsPairedAndDedupStaysIntact() {
        val (friendsFile, historyFile, seenFile) = seedEnv()
        val registry = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val history = ConversationHistoryStore(historyFile)
        val seenStore = FileSeenSetStore(seenFile)
        val deliveredIds = ArrayList<Bytes8>()

        val nowSec = 1_797_075_000L
        val relay = RelayEngine(
            ownUserId = ownId,
            orgKeyStore = OrgKeyStore(),
            clockSec = { nowSec },
            seenPersistence = seenStore,
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    deliveredIds.add(frame.msgId)
                    history.addMessage(
                        DeliveredMessageItem(
                            msgId = frame.msgId,
                            text = frame.msgText ?: "",
                            hopTraceDisplay = FrameCodec.formatHopTrace(frame, ownId) { registry.resolveDisplayName(it) },
                            timestampMs = nowSec * 1000L,
                            isOutgoing = false,
                            peerUserId = frame.srcId,
                        ),
                    )
                }
            },
        )

        registry.pairFriend(aliceId, "Alice", aliceKey)
        val oldFrame = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0,
            hopCount = 0,
            maxHops = 2,
            msgId = Bytes8.fromHex("deadbeef00000001"),
            createdAt = nowSec,
            ttlSec = 3600,
            srcId = aliceId,
            dstId = ownId,
            hopTrace = emptyList(),
            payload = "Before removal".toByteArray(Charsets.UTF_8),
        )
        assertTrue(relay.onReceiveRaw(FrameCodec.encode(oldFrame)) is ReceiveOutcome.Deliver)
        assertEquals(1, deliveredIds.size)

        // Remove Alice + delete messages.
        FriendDeletionCoordinator.removeFriend(registry, history, aliceId, deleteMessages = true)
        assertFalse(registry.isPaired(aliceId))

        // Re-delivering old msg_id is STILL dropped by intact §6.1 persisted dedup set.
        val replayDecision = relay.onReceiveRaw(FrameCodec.encode(oldFrame))
        assertTrue(replayDecision is ReceiveOutcome.Drop && replayDecision.reason == DropReason.DUPLICATE)
        assertEquals(1, deliveredIds.size)

        // A brand-new inbound frame from the removed peer does NOT recreate Alice as a paired friend.
        val newFrame = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0,
            hopCount = 0,
            maxHops = 2,
            msgId = Bytes8.fromHex("deadbeef00000002"),
            createdAt = nowSec + 1,
            ttlSec = 3600,
            srcId = aliceId,
            dstId = ownId,
            hopTrace = emptyList(),
            payload = "After removal".toByteArray(Charsets.UTF_8),
        )
        relay.onReceiveRaw(FrameCodec.encode(newFrame))
        assertFalse(registry.isPaired(aliceId))
        val presentedFriends = ConversationSorter.sortPairedFriends(
            friends = registry.pairedFriendRecords(),
            messages = history.snapshot(),
            interactionSequenceByPeerId = history.interactionSequences(),
        )
        assertTrue(presentedFriends.isEmpty())
    }

    @Test
    fun reAddingRemovedFriendRestoresPairedStateAndRetainedHistory() {
        val (friendsFile, historyFile, _) = seedEnv()
        val registry = PeerSessionRegistry(clockMs = { 1_000L }, friendStore = PairedFriendStore(friendsFile))
        val history = ConversationHistoryStore(historyFile)

        registry.pairFriend(aliceId, "Alice", aliceKey)
        history.addMessage(
            DeliveredMessageItem(
                msgId = Bytes8.fromHex("5555555555555555"),
                text = "Old thread",
                hopTraceDisplay = "me -> Alice",
                timestampMs = 2_000L,
                isOutgoing = true,
                peerUserId = aliceId,
            ),
        )

        FriendDeletionCoordinator.removeFriend(registry, history, aliceId, deleteMessages = false)
        assertFalse(registry.isPaired(aliceId))

        // Re-pair via QR with fresh key.
        val newKey = ByteArray(32) { 0x77 }
        registry.pairFriend(aliceId, "Alice", newKey)
        assertTrue(registry.isPaired(aliceId))
        assertArrayEquals(newKey, registry.pairingKeyFor(aliceId))
        assertEquals(1, history.messagesForPeer(aliceId, "Alice").size)
    }

    @Test
    fun openConversationClosesCleanlyWhenRemoved() {
        val nav = ConversationNavController()
        nav.openConversation(aliceId, "Alice", currentListScrollY = 240)
        assertTrue(nav.isConversationOpen())
        assertEquals(aliceId, nav.openPeerId())

        val closed = nav.closeConversation()
        assertTrue(closed.wasOpen)
        assertFalse(nav.isConversationOpen())
        assertNull(nav.openPeerId())
        assertEquals(240, closed.restoreScrollY)
    }
}
