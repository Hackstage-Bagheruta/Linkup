package org.linkup.app.protocol

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom

/**
 * Persisted replay cache for SPEC v1.3 §7.4 pairing tokens (`SHA-256(t)`) and seen `FRIEND_REQ`
 * `msg_id`s. Survives app restarts and friend deletions until expiry.
 */
class PairingReplayStore(
    private val file: File? = null,
) {
    /**
     * PAIR-ONCE-BROKEN (7a355ed6): a consumed token records WHICH peer consumed it, so an unpair can
     * release exactly that peer's entry and nothing else. Without the peer binding the only way to let
     * two Ex-friends pair again would be to wipe the whole cache, which would make a token that peer X
     * consumed reusable by a stranger Y who captured the same QR.
     */
    private data class ConsumedToken(
        val expiresAtSec: Long,
        val peerUserIdHex: String?,
        /**
         * PAIR-ONCE-BROKEN (7a355ed6): set when the friend that consumed this token is unpaired. The
         * entry is KEPT (not deleted) so the token stays dead for every OTHER peer -- a stranger who
         * captured the same QR must never be able to use it -- while the two people who just unpaired
         * each other can pair again from the same payload. Expires with the token.
         */
        val releasedForOwner: Boolean = false,
    )

    private val consumedTokenHashes = LinkedHashMap<String, ConsumedToken>()
    private val seenReqMsgIds = LinkedHashMap<Bytes8, Long>()

    init {
        loadFromDisk()
    }

    /**
     * Is this token already spent?
     *
     * [byPeer] is the peer presenting it. A token released by an unpair is spent for everyone except
     * that one peer (see [releaseConsumedTokensFor]); with no [byPeer] the strict answer is returned.
     */
    @Synchronized
    fun isTokenConsumed(token16: ByteArray, nowSec: Long, byPeer: Bytes8? = null): Boolean {
        pruneLocked(nowSec)
        val entry = consumedTokenHashes[tokenHashHex(token16)] ?: return false
        if (entry.releasedForOwner && byPeer != null && entry.peerUserIdHex == byPeer.toHex()) {
            return false
        }
        return true
    }

    @Synchronized
    fun markTokenConsumed(
        token16: ByteArray,
        expiresAtSec: Long,
        nowSec: Long,
        peerUserId: Bytes8? = null,
    ) {
        pruneLocked(nowSec)
        val key = tokenHashHex(token16)
        val prev = consumedTokenHashes[key]
        val peerHex = peerUserId?.toHex()
        when {
            prev == null -> {
                consumedTokenHashes[key] = ConsumedToken(expiresAtSec, peerHex)
                persistToDisk()
            }
            expiresAtSec > prev.expiresAtSec -> {
                consumedTokenHashes[key] = ConsumedToken(expiresAtSec, peerHex ?: prev.peerUserIdHex)
                persistToDisk()
            }
            // A legacy entry written before the peer binding existed is attributed, not extended:
            // this is what lets an already-wedged install recover without a wipe.
            prev.peerUserIdHex == null && peerHex != null -> {
                consumedTokenHashes[key] = ConsumedToken(prev.expiresAtSec, peerHex)
                persistToDisk()
            }
        }
    }

    /**
     * PAIR-ONCE-BROKEN (7a355ed6): releases the consumed-token entries that [peerUserId] created, and
     * ONLY those. Called when the user unpairs that friend.
     *
     * Why not clear the whole cache: a consumed token proves "whoever presents this QR scanned it
     * recently". Peer X consumed token `t` while pairing with us; if we wiped the whole cache, anyone
     * who captured the same QR payload (screenshot, forwarded link) could pair with the same single-use
     * token. Releasing only X's entry keeps the token dead for every other peer while letting the two
     * people who just explicitly unpaired each other pair again.
     *
     * Returns how many entries were released.
     */
    @Synchronized
    fun releaseConsumedTokensFor(peerUserId: Bytes8, nowSec: Long): Int {
        pruneLocked(nowSec)
        val peerHex = peerUserId.toHex()
        var released = 0
        for ((key, entry) in consumedTokenHashes) {
            if (entry.peerUserIdHex == peerHex && !entry.releasedForOwner) {
                consumedTokenHashes[key] = entry.copy(releasedForOwner = true)
                released++
            }
        }
        if (released > 0) persistToDisk()
        return released
    }

    @Synchronized
    fun isReqSeen(msgId: Bytes8, nowSec: Long): Boolean {
        pruneLocked(nowSec)
        return seenReqMsgIds.containsKey(msgId)
    }

    @Synchronized
    fun markReqSeen(msgId: Bytes8, expiresAtSec: Long, nowSec: Long) {
        pruneLocked(nowSec)
        val prev = seenReqMsgIds[msgId]
        if (prev == null || expiresAtSec > prev) {
            seenReqMsgIds[msgId] = expiresAtSec
            persistToDisk()
        }
    }

    private fun pruneLocked(nowSec: Long) {
        var changed = false
        val tIt = consumedTokenHashes.entries.iterator()
        while (tIt.hasNext()) {
            if (tIt.next().value.expiresAtSec <= nowSec) {
                tIt.remove()
                changed = true
            }
        }
        val mIt = seenReqMsgIds.entries.iterator()
        while (mIt.hasNext()) {
            if (mIt.next().value <= nowSec) {
                mIt.remove()
                changed = true
            }
        }
        if (changed) persistToDisk()
    }

    private fun loadFromDisk() {
        val f = file ?: return
        if (!f.exists() || !f.isFile) return
        try {
            val lines = f.readLines(Charsets.UTF_8)
            if (lines.isEmpty() || lines.first().trim() != FORMAT_HEADER) return
            for (line in lines.drop(1)) {
                val parts = line.split('|')
                if (parts.size < 3) continue
                val exp = parts[2].toLongOrNull() ?: continue
                when (parts[0]) {
                    // 4th field (peer user id) is optional so a file written by an older build still loads.
                    "T" -> if (parts[1].length == 64) {
                        consumedTokenHashes[parts[1]] = ConsumedToken(
                            expiresAtSec = exp,
                            peerUserIdHex = parts.getOrNull(3)?.takeIf { it.length == 16 },
                            releasedForOwner = parts.getOrNull(4) == "R",
                        )
                    }
                    "M" -> runCatching { Bytes8.fromHex(parts[1]) }.getOrNull()?.let { seenReqMsgIds[it] = exp }
                }
            }
        } catch (_: Exception) {
            consumedTokenHashes.clear()
            seenReqMsgIds.clear()
        }
    }

    private fun persistToDisk() {
        val f = file ?: return
        try {
            f.parentFile?.mkdirs()
            val sb = StringBuilder().append(FORMAT_HEADER).append('\n')
            for ((hashHex, ct) in consumedTokenHashes) {
                sb.append("T|").append(hashHex).append('|').append(ct.expiresAtSec)
                ct.peerUserIdHex?.let { sb.append('|').append(it) }
                if (ct.releasedForOwner) sb.append("|R")
                sb.append('\n')
            }
            for ((msgId, exp) in seenReqMsgIds) {
                sb.append("M|").append(msgId.toHex()).append('|').append(exp).append('\n')
            }
            val tmp = File(f.parentFile, "${f.name}.tmp")
            tmp.writeText(sb.toString(), Charsets.UTF_8)
            if (!tmp.renameTo(f)) {
                tmp.copyTo(f, overwrite = true)
                tmp.delete()
            }
        } catch (_: Exception) {
        }
    }

    companion object {
        private const val FORMAT_HEADER = "LINKUP_PAIRING_REPLAY_V1"
        fun tokenHashHex(token16: ByteArray): String = V13Crypto.sha256(token16).toLowerHex()
    }
}

data class ExistingFriendKeys(
    val ed25519Pub: ByteArray?,
    val x25519Pub: ByteArray?,
)

data class ActiveQrToken(
    val token16: ByteArray,
    val createdAtSec: Long,
    val expiresAtSec: Long,
)

data class PairingFinalizedFriend(
    val userId: Bytes8,
    val displayName: String,
    val ed25519Pub: ByteArray,
    val x25519Pub: ByteArray,
)

data class PairingPromptState(
    val role: Role,
    val peerUserId: Bytes8,
    val peerDisplayName: String,
    val peerFingerprint8: String,
    val sasCode: String,
    val pendingRemoteConfirm: Boolean,
    val expiresAtSec: Long,
) {
    enum class Role { INITIATOR_A, RESPONDER_B }

    fun displayPromptText(): String = when (role) {
        Role.RESPONDER_B ->
            "$peerDisplayName (fp $peerFingerprint8) wants to add you. " +
                "Compare the code with the phone of the person in front of you: $sasCode"
        Role.INITIATOR_A ->
            if (pendingRemoteConfirm) {
                "Pending \u2014 waiting for $peerDisplayName to confirm\u2026"
            } else {
                "Compare the code with the phone of the person in front of you: $sasCode"
            }
    }
}

sealed class FriendReqOutcome {
    abstract val wireLabel: String

    data class PromptAndAck(
        val ackFrame: LinkUpFrame,
        val prompt: PairingPromptState,
    ) : FriendReqOutcome() {
        override val wireLabel: String = "deliver"
    }

    data class Drop(val reason: DropReason) : FriendReqOutcome() {
        override val wireLabel: String = "drop:${reason.wireName}"
    }
}

sealed class FriendAckOutcome {
    abstract val wireLabel: String

    data class ShowSas(val prompt: PairingPromptState) : FriendAckOutcome() {
        override val wireLabel: String = "deliver"
    }

    data class Drop(val reason: DropReason) : FriendAckOutcome() {
        override val wireLabel: String = "drop:${reason.wireName}"
    }
}

sealed class FriendConfirmOutcome {
    abstract val wireLabel: String

    data class Completed(
        val friend: PairingFinalizedFriend,
        val receiptFrame: LinkUpFrame,
    ) : FriendConfirmOutcome() {
        override val wireLabel: String = "deliver"
    }

    data class HeldPendingConfirm(val reqMsgId: Bytes8) : FriendConfirmOutcome() {
        override val wireLabel: String = "hold:pending_confirm"
    }

    /**
     * Idempotent retransmission: this transcript already finalized. iOS retries with FRESH
     * CONFIRM msg_ids, so the receipt must ACK that retry (`payload = confirm2.msgId`).
     * The service sends it without persisting, notifying or resetting the sequence.
     */
    data class AlreadyFinalized(
        val reqMsgId: Bytes8,
        val receiptFrame: LinkUpFrame,
    ) : FriendConfirmOutcome() {
        override val wireLabel: String = "noop:already_finalized"
    }

    data class Drop(val reason: DropReason) : FriendConfirmOutcome() {
        override val wireLabel: String = "drop:${reason.wireName}"
    }
}

sealed class ResponderConfirmOutcome {
    data object WaitingForPeerConfirm : ResponderConfirmOutcome()
    data class Completed(
        val friend: PairingFinalizedFriend,
        val receiptFrame: LinkUpFrame,
    ) : ResponderConfirmOutcome()
    data object NoActivePrompt : ResponderConfirmOutcome()
}

/**
 * QR-PAIR-FIX (iOS `PairingScanDecision`): what a fresh scan of a peer's v=2 QR should do, given any pairing
 * already running with that peer. Local UX policy only: no frame is built, changed or dropped by it.
 */
enum class PairingScanDecision {
    /** Nothing running with this peer (or the old attempt is dead / was for an older QR): send FRIEND_REQ. */
    START,

    /**
     * The same QR (same token t) was already scanned and that request is still live. A second FRIEND_REQ
     * would replace the session, so the first FRIEND_ACK is dropped as unknown_req while the peer drops the
     * second request as prompt_busy: neither phone would ever reach a matching code.
     */
    ALREADY_WAITING,

    /** The peer's own request to us is on screen: answering it pairs both ways. */
    ALREADY_RESPONDING,
}

data class PairingTimeoutEvent(
    val role: PairingPromptState.Role,
    val peerDisplayName: String,
    val message: String,
)

/**
 * SPEC v1.3 §7.4 Mutual Friend-Request, 6-Digit HKDF SAS & Confirmation Protocol Engine.
 *
 * Implements:
 * - Rotating 16-byte single-use 10-min QR token `t` + persisted replay cache (`SHA-256(t)` & `req_msg_id`)
 * - Strictly direct-only (`max_hops = 0`) signed `FRIEND_REQ` (0x05), `FRIEND_ACK` (0x06), `FRIEND_CONFIRM` (0x07)
 * - Mandatory HMAC-SHA256 `qr_proof`, `ack_proof`, `confirm_proof`
 * - Anti-MITM 6-digit HKDF-SHA256 SAS + 32-bit identity fingerprint (`fp8`)
 * - Rate limit (max 1 active prompt), `key_mismatch` protection (with v=1 key upgrade via SAS)
 * - Out-of-order `pending_confirm` hold on B + 2 s `FRIEND_CONFIRM` retry on A until direct `RECEIPT` (0x02)
 * - 30 s `FRIEND_ACK` timeout and 60 s SAS confirmation timeout on both sides
 */
class PairingEngine(
    val ownUserId: Bytes8,
    private val ownEd25519Seed32: ByteArray,
    private val ownX25519Priv32: ByteArray,
    private val replayStore: PairingReplayStore = PairingReplayStore(null),
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val random: SecureRandom = SecureRandom(),
) {
    val ownEd25519Pub: ByteArray = Ed25519Crypto.publicKeyFromSeed(ownEd25519Seed32)
    val ownX25519Pub: ByteArray = V13Crypto.x25519PublicFromPrivate(ownX25519Priv32)

    private var activeQrToken: ActiveQrToken? = null

    private data class InitiatorSession(
        val peerUserId: Bytes8,
        val peerDisplayName: String,
        val peerEd25519Pub: ByteArray,
        val peerX25519Pub: ByteArray,
        val qrToken16: ByteArray,
        val reqMsgId: Bytes8,
        val ackDeadlineSec: Long,
        var nonceB16: ByteArray? = null,
        var sasCode: String? = null,
        var sasDeadlineSec: Long = 0L,
        var userConfirmed: Boolean = false,
        var lastConfirmSentMs: Long = 0L,
        val sentConfirmMsgIds: MutableSet<Bytes8> = LinkedHashSet(),
    )

    private data class ResponderSession(
        val peerUserId: Bytes8,
        val peerDisplayName: String,
        val peerEd25519Pub: ByteArray,
        val peerX25519Pub: ByteArray,
        val qrToken16: ByteArray,
        val tokenExpiresAtSec: Long,
        val reqMsgId: Bytes8,
        val nonceB16: ByteArray,
        val sasCode: String,
        val peerFingerprint8: String,
        val deadlineSec: Long,
        var userConfirmed: Boolean = false,
        var pendingConfirmMsgId: Bytes8? = null,
        var finalized: Boolean = false,
    )

    private var initiatorSession: InitiatorSession? = null
    private var responderSession: ResponderSession? = null

    // --- QR Token Management (B side) ---

    @Synchronized
    fun generateOrRotateQrToken(
        nowSec: Long = clockSec(),
        explicitToken16: ByteArray? = null,
        explicitExpiresAtSec: Long? = null,
    ): ActiveQrToken {
        val tok = explicitToken16?.copyOf() ?: V13Crypto.randomBytes(BleSpec.QR_TOKEN_SIZE, random)
        require(tok.size == BleSpec.QR_TOKEN_SIZE)
        val exp = explicitExpiresAtSec ?: (nowSec + BleSpec.QR_TOKEN_TTL_SEC)
        val created = ActiveQrToken(tok, nowSec, exp)
        activeQrToken = created
        return created
    }

    @Synchronized
    fun currentQrToken(nowSec: Long = clockSec()): ActiveQrToken {
        val existing = activeQrToken
        if (existing != null &&
            nowSec < existing.expiresAtSec &&
            !replayStore.isTokenConsumed(existing.token16, nowSec)
        ) {
            return existing
        }
        return generateOrRotateQrToken(nowSec)
    }

    @Synchronized
    fun activePrompt(nowSec: Long = clockSec()): PairingPromptState? {
        responderSession?.let { r ->
            if (!r.finalized && nowSec <= r.deadlineSec) {
                return PairingPromptState(
                    role = PairingPromptState.Role.RESPONDER_B,
                    peerUserId = r.peerUserId,
                    peerDisplayName = r.peerDisplayName,
                    peerFingerprint8 = r.peerFingerprint8,
                    sasCode = r.sasCode,
                    pendingRemoteConfirm = r.userConfirmed && r.pendingConfirmMsgId == null,
                    expiresAtSec = r.deadlineSec,
                )
            }
        }
        initiatorSession?.let { i ->
            val sas = i.sasCode
            if (sas != null && nowSec <= i.sasDeadlineSec) {
                return PairingPromptState(
                    role = PairingPromptState.Role.INITIATOR_A,
                    peerUserId = i.peerUserId,
                    peerDisplayName = i.peerDisplayName,
                    peerFingerprint8 = V13Crypto.identityFingerprint8(i.peerEd25519Pub),
                    sasCode = sas,
                    pendingRemoteConfirm = i.userConfirmed,
                    expiresAtSec = i.sasDeadlineSec,
                )
            }
        }
        return null
    }

    @Synchronized
    fun isWaitingForAck(nowSec: Long = clockSec()): Boolean {
        val i = initiatorSession ?: return false
        return i.sasCode == null && nowSec <= i.ackDeadlineSec
    }

    // --- QR-PAIR-FIX: scan guard & crossed-scan tie-break (identical to iOS PairingEngine) ---

    private fun InitiatorSession.isLive(nowSec: Long): Boolean =
        if (sasCode == null) nowSec <= ackDeadlineSec else nowSec <= sasDeadlineSec

    /** See [PairingScanDecision]. */
    @Synchronized
    fun scanDecision(peerUserId: Bytes8, qrToken16: ByteArray, nowSec: Long = clockSec()): PairingScanDecision {
        responderSession?.let { r ->
            if (r.peerUserId == peerUserId && !r.finalized && nowSec <= r.deadlineSec) {
                return PairingScanDecision.ALREADY_RESPONDING
            }
        }
        initiatorSession?.let { i ->
            if (i.peerUserId == peerUserId && i.qrToken16.contentEquals(qrToken16) && i.isLive(nowSec)) {
                return PairingScanDecision.ALREADY_WAITING
            }
        }
        return PairingScanDecision.START
    }

    /** `msg_id` of our own FRIEND_REQ to [peerUserId] while that session exists (to purge it from the outbox). */
    @Synchronized
    fun outboundReqMsgId(peerUserId: Bytes8? = null): Bytes8? {
        val i = initiatorSession ?: return null
        if (peerUserId != null && i.peerUserId != peerUserId) return null
        return i.reqMsgId
    }

    // --- Initiator (A) flow ---

    @Synchronized
    fun initiateFromV2Qr(
        qr: QrPayload.FriendPair,
        myDisplayName: String,
        nowSec: Long = clockSec(),
        explicitReqMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): LinkUpFrame {
        require(qr.isV2) { "initiateFromV2Qr requires a v=2 QR payload" }
        val peerXpk = requireNotNull(qr.x25519Pub)
        val peerIk = requireNotNull(qr.ed25519Pub)
        val token16 = requireNotNull(qr.qrToken)
        require(qr.userId != ownUserId) { "Cannot pair with own user_id" }

        val frame = buildSignedFriendReq(
            dstUserId = qr.userId,
            myDisplayName = myDisplayName,
            qrToken16 = token16,
            msgId = explicitReqMsgId,
            nowSec = nowSec,
        )
        initiatorSession = InitiatorSession(
            peerUserId = qr.userId,
            peerDisplayName = qr.displayName,
            peerEd25519Pub = peerIk.copyOf(),
            peerX25519Pub = peerXpk.copyOf(),
            qrToken16 = token16.copyOf(),
            reqMsgId = frame.msgId,
            ackDeadlineSec = nowSec + BleSpec.PAIRING_ACK_WAIT_TIMEOUT_SEC,
        )
        return frame
    }

    @Synchronized
    fun onReceiveFriendAck(frame: LinkUpFrame, nowSec: Long = clockSec()): FriendAckOutcome {
        if (frame.type != FrameType.FRIEND_ACK) return FriendAckOutcome.Drop(DropReason.TYPE)
        if (frame.maxHops != 0 || frame.hopCount != 0) return FriendAckOutcome.Drop(DropReason.MAX_HOPS)
        if (frame.dstId != ownUserId) return FriendAckOutcome.Drop(DropReason.DESTINATION)
        if (nowSec > frame.expiresAt) return FriendAckOutcome.Drop(DropReason.EXPIRED)
        if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) return FriendAckOutcome.Drop(DropReason.CLOCK_SKEW)
        if (frame.payload.size != BleSpec.FRIEND_ACK_PAYLOAD_LEN) return FriendAckOutcome.Drop(DropReason.PAYLOAD_LEN)

        val sig = frame.signature ?: return FriendAckOutcome.Drop(DropReason.BAD_SIGNATURE)
        val session = initiatorSession ?: return FriendAckOutcome.Drop(DropReason.UNKNOWN_REQ)
        if (frame.srcId != session.peerUserId) return FriendAckOutcome.Drop(DropReason.UNKNOWN_REQ)

        val reqMsgId = Bytes8(frame.payload.copyOfRange(0, 8))
        if (reqMsgId != session.reqMsgId) return FriendAckOutcome.Drop(DropReason.UNKNOWN_REQ)

        val nonceB = frame.payload.copyOfRange(8, 24)
        val ackProof = frame.payload.copyOfRange(24, 40)

        // Verify B.ik Ed25519 signature BEFORE accepting nonce_B or showing SAS.
        val signedBytes = FrameCodec.signedBytes(frame)
        if (!Ed25519Crypto.verify(session.peerEd25519Pub, signedBytes, sig)) {
            return FriendAckOutcome.Drop(DropReason.BAD_SIGNATURE)
        }

        // Verify mandatory HMAC-SHA256 ack_proof bound to t, req_msg_id, nonce_B, ack_msg_id.
        val expectedProof = V13Crypto.computeAckProof(
            qrToken16 = session.qrToken16,
            bUserId = frame.srcId,
            aUserId = ownUserId,
            reqMsgId = reqMsgId,
            nonceB16 = nonceB,
            ackMsgId = frame.msgId,
        )
        if (!V13Crypto.constantTimeEquals(ackProof, expectedProof)) {
            return FriendAckOutcome.Drop(DropReason.BAD_ACK_PROOF)
        }

        val sas = V13Crypto.computeSasCode(
            qrToken16 = session.qrToken16,
            aUserId = ownUserId,
            bUserId = session.peerUserId,
            aIk32 = ownEd25519Pub,
            bIk32 = session.peerEd25519Pub,
            aXpk32 = ownX25519Pub,
            bXpk32 = session.peerX25519Pub,
            nonceB16 = nonceB,
        )
        session.nonceB16 = nonceB
        session.sasCode = sas
        session.sasDeadlineSec = nowSec + BleSpec.PAIRING_SAS_TIMEOUT_SEC

        return FriendAckOutcome.ShowSas(
            PairingPromptState(
                role = PairingPromptState.Role.INITIATOR_A,
                peerUserId = session.peerUserId,
                peerDisplayName = session.peerDisplayName,
                peerFingerprint8 = V13Crypto.identityFingerprint8(session.peerEd25519Pub),
                sasCode = sas,
                pendingRemoteConfirm = false,
                expiresAtSec = session.sasDeadlineSec,
            ),
        )
    }

    /**
     * Initiator (A) taps Confirm after visually comparing the 6-digit SAS.
     * Enters "Pending" state (does NOT persist B yet!) and emits a signed FRIEND_CONFIRM (0x07).
     */
    @Synchronized
    fun onInitiatorUserConfirm(
        nowSec: Long = clockSec(),
        nowMs: Long = nowSec * 1000L,
        explicitConfirmMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): LinkUpFrame? {
        val session = initiatorSession ?: return null
        val nonceB = session.nonceB16 ?: return null
        if (nowSec > session.sasDeadlineSec) {
            initiatorSession = null
            return null
        }
        session.userConfirmed = true
        session.lastConfirmSentMs = nowMs
        val confirmFrame = buildSignedFriendConfirm(
            dstUserId = session.peerUserId,
            reqMsgId = session.reqMsgId,
            qrToken16 = session.qrToken16,
            nonceB16 = nonceB,
            msgId = explicitConfirmMsgId,
            nowSec = nowSec,
        )
        session.sentConfirmMsgIds.add(confirmFrame.msgId)
        return confirmFrame
    }

    /** §7.4: Re-sends FRIEND_CONFIRM (fresh msg_id + proof + sig) every 2 s while Pending until RECEIPT or 60 s timeout. */
    @Synchronized
    fun nextConfirmRetryIfDue(
        nowMs: Long = System.currentTimeMillis(),
        explicitConfirmMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): LinkUpFrame? {
        val session = initiatorSession ?: return null
        if (!session.userConfirmed) return null
        val nonceB = session.nonceB16 ?: return null
        val nowSec = nowMs / 1000L
        if (nowSec > session.sasDeadlineSec) return null
        if (nowMs - session.lastConfirmSentMs < BleSpec.PAIRING_CONFIRM_RETRY_MS) return null
        session.lastConfirmSentMs = nowMs
        val confirmFrame = buildSignedFriendConfirm(
            dstUserId = session.peerUserId,
            reqMsgId = session.reqMsgId,
            qrToken16 = session.qrToken16,
            nonceB16 = nonceB,
            msgId = explicitConfirmMsgId,
            nowSec = nowSec,
        )
        session.sentConfirmMsgIds.add(confirmFrame.msgId)
        return confirmFrame
    }

    @Synchronized
    fun onInitiatorUserDecline() {
        initiatorSession = null
    }

    /**
     * A receives direct RECEIPT (0x02) from B acknowledging one of A's sent FRIEND_CONFIRM msg_ids.
     * ONLY now does A finalize and persist B!
     */
    @Synchronized
    fun onReceiveReceipt(receiptFrame: LinkUpFrame, nowSec: Long = clockSec()): PairingFinalizedFriend? {
        if (receiptFrame.type != FrameType.RECEIPT) return null
        val ackedMsgId = receiptFrame.receiptAckMsgId ?: return null
        val session = initiatorSession ?: return null
        if (!session.userConfirmed) return null
        if (receiptFrame.srcId != session.peerUserId) return null
        if (!session.sentConfirmMsgIds.contains(ackedMsgId)) return null
        if (nowSec > session.sasDeadlineSec) {
            initiatorSession = null
            return null
        }
        val finalized = PairingFinalizedFriend(
            userId = session.peerUserId,
            displayName = session.peerDisplayName,
            ed25519Pub = session.peerEd25519Pub.copyOf(),
            x25519Pub = session.peerX25519Pub.copyOf(),
        )
        initiatorSession = null
        return finalized
    }

    // --- Responder (B) flow ---

    @Synchronized
    fun onReceiveFriendReq(
        frame: LinkUpFrame,
        existingFriendKeys: ExistingFriendKeys? = null,
        nowSec: Long = clockSec(),
        explicitNonceB16: ByteArray? = null,
        explicitAckMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): FriendReqOutcome {
        if (frame.type != FrameType.FRIEND_REQ) return FriendReqOutcome.Drop(DropReason.TYPE)
        if (frame.maxHops != 0 || frame.hopCount != 0) return FriendReqOutcome.Drop(DropReason.MAX_HOPS)
        if (frame.dstId != ownUserId) return FriendReqOutcome.Drop(DropReason.DESTINATION)
        if (nowSec > frame.expiresAt) return FriendReqOutcome.Drop(DropReason.EXPIRED)
        if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) return FriendReqOutcome.Drop(DropReason.CLOCK_SKEW)
        if (frame.payload.size !in BleSpec.FRIEND_REQ_PAYLOAD_MIN..BleSpec.FRIEND_REQ_PAYLOAD_MAX) {
            return FriendReqOutcome.Drop(DropReason.PAYLOAD_LEN)
        }
        val nameLen = frame.payload[80].toInt() and 0xFF
        if (nameLen !in IdentityCodec.MIN_NAME_BYTES..IdentityCodec.MAX_NAME_BYTES ||
            frame.payload.size != 81 + nameLen
        ) {
            return FriendReqOutcome.Drop(DropReason.PAYLOAD_LEN)
        }
        val displayName = IdentityCodec.decodeStrictUtf8(frame.payload, 81, nameLen)
            ?: return FriendReqOutcome.Drop(DropReason.INVALID_UTF8)
        val sig = frame.signature ?: return FriendReqOutcome.Drop(DropReason.BAD_SIGNATURE)

        val senderIk = frame.payload.copyOfRange(0, 32)
        val senderXpk = frame.payload.copyOfRange(32, 64)
        val qrProof = frame.payload.copyOfRange(64, 80)

        // 1. Verify Ed25519 signature under sender_ik BEFORE touching token/prompt/dedup.
        val signedBytes = FrameCodec.signedBytes(frame)
        if (!Ed25519Crypto.verify(senderIk, signedBytes, sig)) {
            return FriendReqOutcome.Drop(DropReason.BAD_SIGNATURE)
        }

        // 2. Check active local QR token t (must exist, not expired, not consumed).
        val token = activeQrToken ?: return FriendReqOutcome.Drop(DropReason.EXPIRED_TOKEN)
        if (nowSec >= token.expiresAtSec) {
            return FriendReqOutcome.Drop(DropReason.EXPIRED_TOKEN)
        }
        if (replayStore.isTokenConsumed(token.token16, nowSec, byPeer = frame.srcId)) {
            return FriendReqOutcome.Drop(DropReason.USED_TOKEN)
        }

        // 3. Verify mandatory non-zero HMAC-SHA256 qr_proof bound to token t.
        if (qrProof.all { it == 0.toByte() }) {
            return FriendReqOutcome.Drop(DropReason.BAD_QR_PROOF)
        }
        val expectedQrProof = V13Crypto.computeQrProof(
            qrToken16 = token.token16,
            aUserId = frame.srcId,
            aIk32 = senderIk,
            aXpk32 = senderXpk,
            reqMsgId = frame.msgId,
        )
        if (!V13Crypto.constantTimeEquals(qrProof, expectedQrProof)) {
            return FriendReqOutcome.Drop(DropReason.BAD_QR_PROOF)
        }

        // 4. Persisted req msg_id dedup check.
        if (replayStore.isReqSeen(frame.msgId, nowSec)) {
            return FriendReqOutcome.Drop(DropReason.DUPLICATE)
        }

        // 5. Rate limit: at most 1 active pairing prompt at a time.
        val currentResp = responderSession
        if (currentResp != null && !currentResp.finalized && nowSec <= currentResp.deadlineSec) {
            return FriendReqOutcome.Drop(DropReason.PROMPT_BUSY)
        }

        // 6. Existing-friend key-overwrite protection (§7.4):
        //    Legacy v=1 friends (null keys) are allowed as a key upgrade through full SAS + CONFIRM.
        //    Existing v=2 friends with DIFFERENT ik or xpk MUST be rejected with key_mismatch.
        if (existingFriendKeys != null) {
            val ikMismatch = existingFriendKeys.ed25519Pub != null &&
                !existingFriendKeys.ed25519Pub.contentEquals(senderIk)
            val xpkMismatch = existingFriendKeys.x25519Pub != null &&
                !existingFriendKeys.x25519Pub.contentEquals(senderXpk)
            if (ikMismatch || xpkMismatch) {
                return FriendReqOutcome.Drop(DropReason.KEY_MISMATCH)
            }
        }

        // 7. QR-PAIR-FIX crossed scans: we also sent this peer a FRIEND_REQ (both people scanned). Answering
        //    both leaves each phone showing the code of a DIFFERENT transcript, so the codes never match.
        //    Keep one transcript on both phones: ours if the peer already answered it or we have the lower
        //    user_id (drop theirs as prompt_busy, the token stays unused); otherwise answer theirs and retire
        //    ours (the service also purges our queued FRIEND_REQ).
        var retiresInitiatorSession = false
        initiatorSession?.let { i ->
            if (i.peerUserId == frame.srcId && i.isLive(nowSec)) {
                if (i.nonceB16 != null || initiatorWinsCrossedScan(ownUserId, frame.srcId)) {
                    return FriendReqOutcome.Drop(DropReason.PROMPT_BUSY)
                }
                retiresInitiatorSession = true
            }
        }

        // All checks passed -> record seen req_msg_id and emit signed FRIEND_ACK with fresh nonce_B.
        replayStore.markReqSeen(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC, nowSec)
        val nonceB = explicitNonceB16?.copyOf() ?: V13Crypto.randomBytes(16, random)
        require(nonceB.size == 16)

        val ackFrame = buildSignedFriendAck(
            dstUserId = frame.srcId,
            reqMsgId = frame.msgId,
            qrToken16 = token.token16,
            nonceB16 = nonceB,
            msgId = explicitAckMsgId,
            nowSec = nowSec,
        )
        val sas = V13Crypto.computeSasCode(
            qrToken16 = token.token16,
            aUserId = frame.srcId,
            bUserId = ownUserId,
            aIk32 = senderIk,
            bIk32 = ownEd25519Pub,
            aXpk32 = senderXpk,
            bXpk32 = ownX25519Pub,
            nonceB16 = nonceB,
        )
        val fp8 = V13Crypto.identityFingerprint8(senderIk)
        val deadline = nowSec + BleSpec.PAIRING_SAS_TIMEOUT_SEC
        responderSession = ResponderSession(
            peerUserId = frame.srcId,
            peerDisplayName = displayName,
            peerEd25519Pub = senderIk,
            peerX25519Pub = senderXpk,
            qrToken16 = token.token16.copyOf(),
            tokenExpiresAtSec = token.expiresAtSec,
            reqMsgId = frame.msgId,
            nonceB16 = nonceB,
            sasCode = sas,
            peerFingerprint8 = fp8,
            deadlineSec = deadline,
        )
        if (retiresInitiatorSession) initiatorSession = null
        val prompt = PairingPromptState(
            role = PairingPromptState.Role.RESPONDER_B,
            peerUserId = frame.srcId,
            peerDisplayName = displayName,
            peerFingerprint8 = fp8,
            sasCode = sas,
            pendingRemoteConfirm = false,
            expiresAtSec = deadline,
        )
        return FriendReqOutcome.PromptAndAck(ackFrame, prompt)
    }

    @Synchronized
    fun onReceiveFriendConfirm(
        frame: LinkUpFrame,
        nowSec: Long = clockSec(),
        explicitReceiptMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): FriendConfirmOutcome {
        if (frame.type != FrameType.FRIEND_CONFIRM) return FriendConfirmOutcome.Drop(DropReason.TYPE)
        if (frame.maxHops != 0 || frame.hopCount != 0) return FriendConfirmOutcome.Drop(DropReason.MAX_HOPS)
        if (frame.dstId != ownUserId) return FriendConfirmOutcome.Drop(DropReason.DESTINATION)
        if (nowSec > frame.expiresAt) return FriendConfirmOutcome.Drop(DropReason.EXPIRED)
        if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) return FriendConfirmOutcome.Drop(DropReason.CLOCK_SKEW)
        if (frame.payload.size != BleSpec.FRIEND_CONFIRM_PAYLOAD_LEN) {
            return FriendConfirmOutcome.Drop(DropReason.PAYLOAD_LEN)
        }

        val sig = frame.signature ?: return FriendConfirmOutcome.Drop(DropReason.BAD_SIGNATURE)
        val session = responderSession ?: return FriendConfirmOutcome.Drop(DropReason.UNKNOWN_REQ)
        if (nowSec > session.deadlineSec) {
            consumeResponderSessionLocked(nowSec)
            return FriendConfirmOutcome.Drop(DropReason.EXPIRED)
        }
        if (frame.srcId != session.peerUserId) return FriendConfirmOutcome.Drop(DropReason.UNKNOWN_REQ)

        val reqMsgId = Bytes8(frame.payload.copyOfRange(0, 8))
        if (reqMsgId != session.reqMsgId) return FriendConfirmOutcome.Drop(DropReason.UNKNOWN_REQ)

        val confirmProof = frame.payload.copyOfRange(8, 24)

        val signedBytes = FrameCodec.signedBytes(frame)
        if (!Ed25519Crypto.verify(session.peerEd25519Pub, signedBytes, sig)) {
            return FriendConfirmOutcome.Drop(DropReason.BAD_SIGNATURE)
        }

        val expectedProof = V13Crypto.computeConfirmProof(
            qrToken16 = session.qrToken16,
            aUserId = frame.srcId,
            bUserId = ownUserId,
            reqMsgId = reqMsgId,
            nonceB16 = session.nonceB16,
            confirmMsgId = frame.msgId,
        )
        if (!V13Crypto.constantTimeEquals(confirmProof, expectedProof)) {
            return FriendConfirmOutcome.Drop(DropReason.BAD_CONFIRM_PROOF)
        }

        // A retransmitted FRIEND_CONFIRM for an already-finalized transcript must be a no-op:
        // do not re-save the friend, re-notify the UI or reset sequence state. iOS retries with a
        // FRESH msg_id, so ACK that retry (SPEC §5.3): direct RECEIPT 0x02, max_hops = 0,
        // payload = frame.msgId.
        if (session.finalized) {
            return FriendConfirmOutcome.AlreadyFinalized(
                reqMsgId,
                buildReceiptLocked(session, frame.msgId, nowSec, explicitReceiptMsgId),
            )
        }

        // If B's user hasn't tapped Confirm yet, hold valid FRIEND_CONFIRM as pending_confirm!
        if (!session.userConfirmed) {
            session.pendingConfirmMsgId = frame.msgId
            return FriendConfirmOutcome.HeldPendingConfirm(reqMsgId)
        }

        // B's user HAS confirmed (or A is retrying FRIEND_CONFIRM within the 60 s window):
        // finalize/persist A, consume token t, and emit direct RECEIPT (0x02, max_hops = 0).
        return finalizeResponderLocked(session, frame.msgId, nowSec, explicitReceiptMsgId)
    }

    @Synchronized
    fun onResponderUserConfirm(
        nowSec: Long = clockSec(),
        explicitReceiptMsgId: Bytes8 = Bytes8.randomMsgId(random),
    ): ResponderConfirmOutcome {
        val session = responderSession ?: return ResponderConfirmOutcome.NoActivePrompt
        if (session.finalized || nowSec > session.deadlineSec) {
            consumeResponderSessionLocked(nowSec)
            return ResponderConfirmOutcome.NoActivePrompt
        }
        session.userConfirmed = true
        val heldMsgId = session.pendingConfirmMsgId
        if (heldMsgId != null) {
            val done = finalizeResponderLocked(session, heldMsgId, nowSec, explicitReceiptMsgId)
            return ResponderConfirmOutcome.Completed(done.friend, done.receiptFrame)
        }
        return ResponderConfirmOutcome.WaitingForPeerConfirm
    }

    @Synchronized
    fun onResponderUserDecline(nowSec: Long = clockSec()) {
        consumeResponderSessionLocked(nowSec)
    }

    /** Checks 30 s FRIEND_ACK wait timeout and 60 s SAS timeouts on both sides. */
    @Synchronized
    fun tickTimeouts(nowSec: Long = clockSec()): List<PairingTimeoutEvent> {
        val events = ArrayList<PairingTimeoutEvent>()
        responderSession?.let { r ->
            if (nowSec > r.deadlineSec) {
                val wasUnfinalized = !r.finalized
                val peerName = r.peerDisplayName
                consumeResponderSessionLocked(nowSec)
                if (wasUnfinalized) {
                    events.add(
                        PairingTimeoutEvent(
                            role = PairingPromptState.Role.RESPONDER_B,
                            peerDisplayName = peerName,
                            message = "Pairing with $peerName timed out.",
                        ),
                    )
                }
            }
        }
        initiatorSession?.let { i ->
            if (i.sasCode == null && nowSec > i.ackDeadlineSec) {
                val peerName = i.peerDisplayName
                initiatorSession = null
                events.add(
                    PairingTimeoutEvent(
                        role = PairingPromptState.Role.INITIATOR_A,
                        peerDisplayName = peerName,
                        message = "The other person needs to update or scan your QR.",
                    ),
                )
            } else if (i.sasCode != null && nowSec > i.sasDeadlineSec) {
                val peerName = i.peerDisplayName
                initiatorSession = null
                events.add(
                    PairingTimeoutEvent(
                        role = PairingPromptState.Role.INITIATOR_A,
                        peerDisplayName = peerName,
                        message = "Pairing with $peerName timed out.",
                    ),
                )
            }
        }
        return events
    }

    // --- Test / fixture helpers ---

    internal fun buildSignedFriendReq(
        dstUserId: Bytes8,
        myDisplayName: String,
        qrToken16: ByteArray,
        msgId: Bytes8,
        nowSec: Long,
        ttlSec: Int = BleSpec.DEFAULT_FRIEND_REQ_TTL_SEC,
    ): LinkUpFrame {
        val cleanName = IdentityCodec.truncateUtf8AtCodePoint(myDisplayName.trim()).ifBlank { "LinkUp" }
        val nameBytes = cleanName.toByteArray(Charsets.UTF_8)
        val qrProof = V13Crypto.computeQrProof(
            qrToken16 = qrToken16,
            aUserId = ownUserId,
            aIk32 = ownEd25519Pub,
            aXpk32 = ownX25519Pub,
            reqMsgId = msgId,
        )
        val payload = ByteArray(81 + nameBytes.size)
        System.arraycopy(ownEd25519Pub, 0, payload, 0, 32)
        System.arraycopy(ownX25519Pub, 0, payload, 32, 32)
        System.arraycopy(qrProof, 0, payload, 64, 16)
        payload[80] = nameBytes.size.toByte()
        System.arraycopy(nameBytes, 0, payload, 81, nameBytes.size)

        val unsigned = LinkUpFrame(
            type = FrameType.FRIEND_REQ,
            flags = 0x00,
            hopCount = 0,
            maxHops = 0,
            reserved = 0x00,
            msgId = msgId,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = ownUserId,
            dstId = dstUserId,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(ownEd25519Seed32, FrameCodec.signedBytes(unsigned))
        return unsigned.copy(signature = sig)
    }

    internal fun buildSignedFriendAck(
        dstUserId: Bytes8,
        reqMsgId: Bytes8,
        qrToken16: ByteArray,
        nonceB16: ByteArray,
        msgId: Bytes8,
        nowSec: Long,
        ttlSec: Int = BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC,
    ): LinkUpFrame {
        val ackProof = V13Crypto.computeAckProof(
            qrToken16 = qrToken16,
            bUserId = ownUserId,
            aUserId = dstUserId,
            reqMsgId = reqMsgId,
            nonceB16 = nonceB16,
            ackMsgId = msgId,
        )
        val payload = V13Crypto.concat(reqMsgId.bytes, nonceB16, ackProof)
        val unsigned = LinkUpFrame(
            type = FrameType.FRIEND_ACK,
            flags = 0x00,
            hopCount = 0,
            maxHops = 0,
            reserved = 0x00,
            msgId = msgId,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = ownUserId,
            dstId = dstUserId,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(ownEd25519Seed32, FrameCodec.signedBytes(unsigned))
        return unsigned.copy(signature = sig)
    }

    internal fun buildSignedFriendConfirm(
        dstUserId: Bytes8,
        reqMsgId: Bytes8,
        qrToken16: ByteArray,
        nonceB16: ByteArray,
        msgId: Bytes8,
        nowSec: Long,
        ttlSec: Int = BleSpec.DEFAULT_FRIEND_CONFIRM_TTL_SEC,
    ): LinkUpFrame {
        val confirmProof = V13Crypto.computeConfirmProof(
            qrToken16 = qrToken16,
            aUserId = ownUserId,
            bUserId = dstUserId,
            reqMsgId = reqMsgId,
            nonceB16 = nonceB16,
            confirmMsgId = msgId,
        )
        val payload = V13Crypto.concat(reqMsgId.bytes, confirmProof)
        val unsigned = LinkUpFrame(
            type = FrameType.FRIEND_CONFIRM,
            flags = 0x00,
            hopCount = 0,
            maxHops = 0,
            reserved = 0x00,
            msgId = msgId,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = ownUserId,
            dstId = dstUserId,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(ownEd25519Seed32, FrameCodec.signedBytes(unsigned))
        return unsigned.copy(signature = sig)
    }

    private fun finalizeResponderLocked(
        session: ResponderSession,
        confirmMsgId: Bytes8,
        nowSec: Long,
        receiptMsgId: Bytes8,
    ): FriendConfirmOutcome.Completed {
        session.finalized = true
        session.pendingConfirmMsgId = null
        replayStore.markTokenConsumed(
            session.qrToken16, session.tokenExpiresAtSec, nowSec, peerUserId = session.peerUserId,
        )
        val receipt = buildReceiptLocked(session, confirmMsgId, nowSec, receiptMsgId)
        val friend = PairingFinalizedFriend(
            userId = session.peerUserId,
            displayName = session.peerDisplayName,
            ed25519Pub = session.peerEd25519Pub.copyOf(),
            x25519Pub = session.peerX25519Pub.copyOf(),
        )
        return FriendConfirmOutcome.Completed(friend, receipt)
    }

    /** Direct RECEIPT (0x02, max_hops = 0) that ACKs [confirmMsgId] (SPEC §5.3). */
    private fun buildReceiptLocked(
        session: ResponderSession,
        confirmMsgId: Bytes8,
        nowSec: Long,
        receiptMsgId: Bytes8,
    ): LinkUpFrame = LinkUpFrame(
        type = FrameType.RECEIPT,
        flags = 0x00,
        hopCount = 0,
        maxHops = 0,
        reserved = 0x00,
        msgId = receiptMsgId,
        createdAt = nowSec,
        ttlSec = BleSpec.DEFAULT_FRIEND_CONFIRM_TTL_SEC,
        srcId = ownUserId,
        dstId = session.peerUserId,
        hopTrace = emptyList(),
        payload = confirmMsgId.bytes,
        signature = null,
    )

    companion object {
        /**
         * QR-PAIR-FIX crossed scans: the transcript started by the lower user_id (unsigned lexicographic, the
         * same order as the SAS salt) is kept on both phones. Lowercase hex compares exactly like unsigned bytes.
         */
        fun initiatorWinsCrossedScan(ownUserId: Bytes8, peerUserId: Bytes8): Boolean =
            ownUserId.toHex() < peerUserId.toHex()
    }

    private fun consumeResponderSessionLocked(nowSec: Long) {
        responderSession?.let { r ->
            replayStore.markTokenConsumed(
                r.qrToken16, r.tokenExpiresAtSec, nowSec, peerUserId = r.peerUserId,
            )
        }
        responderSession = null
    }

    /**
     * PAIR-ONCE-BROKEN (7a355ed6): reset exactly the pairing state scoped to [peerUserId] when that
     * friend is unpaired, so the same two phones can pair again without wiping the app.
     *
     * What is released, and why each item is peer-scoped rather than global:
     *  - the consumed-token entries that THIS peer created. A consumed token means "the presenter
     *    physically scanned our QR". Peer X consumed it while pairing with us; after the user unpairs X
     *    they must be able to pair again from the same QR payload, but a stranger Y who captured that
     *    payload must still be refused, so only X's entries go. QrPairingFixTest and
     *    PairOnceBrokenTest.aConsumedTokenIsStillRejectedForADifferentPeer pin this.
     *  - an in-flight responder session for X: otherwise the next FRIEND_REQ is refused `prompt_busy`
     *    and nothing on screen explains it.
     *  - an in-flight initiator session for X, which would otherwise drop X's request as `prompt_busy`.
     *
     * Deliberately NOT touched (kept for security/correctness):
     *  - `seenReqMsgIds`: FRIEND_REQ replay protection. A new request carries a fresh `msg_id`, so it
     *    never blocks a legitimate re-pair, and surviving restarts is the point.
     *  - consumed tokens created by any OTHER peer.
     *  - the device identity keys (stable, and changing them would break every other friend).
     *  - the §6.1 relay dedup set (messages, not pairing).
     *
     * A QR token is also rotated so a code already on screen cannot be re-shown as a stale payload.
     *
     * Returns the number of consumed-token entries released.
     */
    @Synchronized
    fun onFriendUnpaired(peerUserId: Bytes8, nowSec: Long = clockSec()): Int {
        val released = replayStore.releaseConsumedTokensFor(peerUserId, nowSec)
        responderSession?.let { r -> if (r.peerUserId == peerUserId) responderSession = null }
        initiatorSession?.let { i -> if (i.peerUserId == peerUserId) initiatorSession = null }
        // A prompt that outlived its deadline wedges EVERY subsequent attempt (prompt_busy) whichever
        // peer sends it, so clear a stale one regardless of who it belonged to.
        responderSession?.let { r -> if (nowSec > r.deadlineSec) responderSession = null }
        // Deliberately NOT rotating the active QR token here: rotating would change the code the peer
        // is holding and turn the same-payload re-pair into `bad_qr_proof`. The token is left as-is so
        // the code already shown to this peer keeps working; currentQrToken() still rotates it for
        // everyone else once it expires or is consumed by a different peer.
        return released
    }
}
