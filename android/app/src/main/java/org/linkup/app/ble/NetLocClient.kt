package org.linkup.app.ble

import org.json.JSONObject
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.LocationSharingEngine
import org.linkup.app.protocol.NetLocProtocol
import java.net.HttpURLConnection
import java.net.URL
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap

/**
 * NET-LOC blind-mailbox HTTP client + per-friend RAM state (docs/spec/RADAR-3.md §NET).
 *
 * Disabled by default (`enabled = false`, `baseUrl = ""`) until a host is configured.
 * Keeps `last_net_mid` per friend in RAM so unchanged GET blobs do not trip replay counters.
 */
data class NetLocConfig(
    val enabled: Boolean = false,
    val baseUrl: String = "",
)

class NetLocClient(
    private val config: NetLocConfig = NetLocConfig(),
) {
    private val recentMidsByPeer = ConcurrentHashMap<String, ArrayDeque<String>>()
    private val receiverStateByPeer = ConcurrentHashMap<String, NetLocProtocol.ReceiverState>()

    /** Requires HTTPS so plaintext URLs cannot leak mailbox metadata or fail ATS. */
    fun isEnabled(): Boolean {
        if (!config.enabled) return false
        val trimmed = config.baseUrl.trim()
        return trimmed.startsWith("https://", ignoreCase = true) && trimmed.length > "https://".length
    }

    fun currentFix(peerId: Bytes8, nowSec: Long): NetLocProtocol.NetFix? {
        val state = receiverStateByPeer[peerId.toHex()] ?: return null
        return state.netFix?.takeIf { NetLocProtocol.isNetFixFresh(it, nowSec) }
    }

    fun reqUntil(peerId: Bytes8): Long? = receiverStateByPeer[peerId.toHex()]?.netReqUntil

    fun putMailbox(request: NetLocProtocol.PutRequest): Int {
        if (!isEnabled() || !NetLocProtocol.isMailboxPath(request.path)) return -1
        val url = URL("${config.baseUrl.trimEnd('/')}${request.path}")
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "PUT"
            connectTimeout = TIMEOUT_MS
            readTimeout = TIMEOUT_MS
            doOutput = true
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
        }
        return try {
            val payload = request.body.toJsonObject().toString().toByteArray(Charsets.UTF_8)
            conn.outputStream.use { it.write(payload) }
            conn.responseCode
        } catch (_: Exception) {
            -1
        } finally {
            conn.disconnect()
        }
    }

    fun getMailbox(path: String): JSONObject? {
        if (!isEnabled() || !NetLocProtocol.isMailboxPath(path)) return null
        val url = URL("${config.baseUrl.trimEnd('/')}$path")
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = TIMEOUT_MS
            readTimeout = TIMEOUT_MS
        }
        return try {
            if (conn.responseCode != 200) return null
            val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            JSONObject(raw)
        } catch (_: Exception) {
            null
        } finally {
            conn.disconnect()
        }
    }

    /**
     * Handles a fetched mailbox JSON body for [peerId], skipping the last 4 `mid`s before AEAD open
     * and enforcing the shared [LocationSharingEngine] `rxSeq` replay protection.
     */
    @Synchronized
    fun processFetchedBody(
        engine: LocationSharingEngine,
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        bodyObj: JSONObject,
        nowSec: Long,
    ): NetLocProtocol.ReceiverState? {
        val peerHex = peerId.toHex()
        val mid = bodyObj.optString("mid", "")
        val seenMids = recentMidsByPeer[peerHex]
        if (mid.isNotEmpty() && seenMids != null && seenMids.contains(mid)) {
            return receiverStateByPeer[peerHex]
        }
        val result = engine.handleIncomingNetBody(
            peerId = peerId,
            peerX25519Pub32 = peerX25519Pub32,
            bodyObj = bodyObj,
            nowSec = nowSec,
        )
        if (result !is NetLocProtocol.OpenResult.Ok) return null
        if (mid.isNotEmpty()) {
            val deque = recentMidsByPeer.getOrPut(peerHex) { ArrayDeque(MAX_RECENT_MIDS) }
            if (deque.size >= MAX_RECENT_MIDS) deque.removeFirst()
            deque.addLast(mid)
        }
        val nextState = NetLocProtocol.applyNet(
            prev = receiverStateByPeer[peerHex],
            p = result.value,
            createdAtSec = bodyObj.getLong("ts"),
            nowSec = nowSec,
        )
        receiverStateByPeer[peerHex] = nextState
        return nextState
    }

    @Synchronized
    fun forgetPeer(peerId: Bytes8) {
        val peerHex = peerId.toHex()
        recentMidsByPeer.remove(peerHex)
        receiverStateByPeer.remove(peerHex)
    }

    @Synchronized
    fun clearAll() {
        recentMidsByPeer.clear()
        receiverStateByPeer.clear()
    }

    companion object {
        private const val TIMEOUT_MS = 5_000
        private const val MAX_RECENT_MIDS = 4
    }
}
