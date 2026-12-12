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

    @Volatile
    var netlocGetCount: Int = 0
        private set

    sealed class FetchResult {
        data class Updated(val state: NetLocProtocol.ReceiverState) : FetchResult()
        data class Unchanged(val state: NetLocProtocol.ReceiverState?) : FetchResult()
        data object Rejected : FetchResult()
    }

    data class GetResponse(
        val responded: Boolean,
        val body: JSONObject?,
    )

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

    fun getMailboxWithStatus(path: String): GetResponse {
        if (!isEnabled() || !NetLocProtocol.isMailboxPath(path)) return GetResponse(responded = false, body = null)
        val url = URL("${config.baseUrl.trimEnd('/')}$path")
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = TIMEOUT_MS
            readTimeout = TIMEOUT_MS
        }
        return try {
            netlocGetCount += 1
            val code = conn.responseCode
            if (code == 404) return GetResponse(responded = true, body = null)
            if (code != 200) return GetResponse(responded = false, body = null)
            val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            GetResponse(responded = true, body = JSONObject(raw))
        } catch (_: Exception) {
            GetResponse(responded = false, body = null)
        } finally {
            conn.disconnect()
        }
    }

    fun getMailbox(path: String): JSONObject? = getMailboxWithStatus(path).body

    /**
     * Handles a fetched mailbox JSON body for [peerId], skipping the last 4 `mid`s before AEAD open
     * and enforcing the shared [LocationSharingEngine] `rxSeq` replay protection.
     */
    @Synchronized
    fun processFetchedBodyResult(
        engine: LocationSharingEngine,
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        bodyObj: JSONObject,
        nowSec: Long,
    ): FetchResult {
        val peerHex = peerId.toHex()
        val mid = bodyObj.optString("mid", "")
        val seenMids = recentMidsByPeer[peerHex]
        if (mid.isNotEmpty() && seenMids != null && seenMids.contains(mid)) {
            return FetchResult.Unchanged(receiverStateByPeer[peerHex])
        }
        val result = engine.handleIncomingNetBody(
            peerId = peerId,
            peerX25519Pub32 = peerX25519Pub32,
            bodyObj = bodyObj,
            nowSec = nowSec,
        )
        if (result !is NetLocProtocol.OpenResult.Ok) return FetchResult.Rejected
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
        return FetchResult.Updated(nextState)
    }

    fun processFetchedBody(
        engine: LocationSharingEngine,
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        bodyObj: JSONObject,
        nowSec: Long,
    ): NetLocProtocol.ReceiverState? =
        when (val res = processFetchedBodyResult(engine, peerId, peerX25519Pub32, bodyObj, nowSec)) {
            is FetchResult.Updated -> res.state
            is FetchResult.Unchanged -> res.state
            FetchResult.Rejected -> null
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
