package org.linkup.app.deviceapi

import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import org.linkup.app.uplink.UplinkConfig

/**
 * ANNOUNCE-KEY-FETCH: the phone fetches the desk's **public** organizer key over HTTPS instead of
 * being handed it by a paste/QR (Path A) or a debug-only bundled anchor (Path B).
 *
 * Why a fetch at all: a desk frame verifies only if the phone's own organizer table holds the `pk`
 * behind the frame's `key_id`, and the live desk generates its seed on the host, so no shipped file can
 * pre-fill it (`docs/ops/ANNOUNCE-KEY-TRUST.md` §1). The desk's public half is not a secret, so a plain
 * `GET` over the origin the app already talks to is enough — no bearer, no install identity, nothing
 * about the phone leaves the app.
 *
 * **The wire contract** (`GET /org/v1/keys`, 200, `application/json`), documented here because the
 * server route does not exist yet; see `docs/ops/ANNOUNCE-KEY-FETCH.md`:
 *
 * ```json
 * { "schema": "linkup-org-keys-v1", "ttl_sec": 1800,
 *   "keys": [ { "key_id": 1, "pk": "<64 hex>", "src_id": "<16 hex>", "label": "Nibiru desk" } ] }
 * ```
 *
 * A bare array (`[{"key_id":1,"pk":"…","label":"…"}]`, the `org_keys.json` shape) is accepted too, so a
 * static `keys.json` on the same origin works without a server change. `src_id` is optional but, when
 * present, must equal `SHA-256(pk)[0..8]` — the same binding §7.1 checks on the frame.
 *
 * **Trust rules (the whole point of this class).** Every one of them is a unit test:
 *
 * 1. **HTTPS only, and no fallback.** The origin goes through [UplinkConfig.resolve], the app's single
 *    HTTPS validator. A build whose origin is `http://…`, blank, or has a path/userinfo refuses to fetch
 *    at all ([OrgKeyFetchOutcome.NotConfigured]) and no socket is opened. There is no plaintext
 *    fallback, ever — a key is only ever learned over TLS from the configured desk origin.
 * 2. **Cached, with a TTL that only governs refetching.** Inside the TTL, [refresh] returns
 *    [OrgKeyFetchOutcome.Cached] and makes no request. Past it, one request is made. Expiry never
 *    withdraws a key: [cachedKeys] keeps returning the last accepted set, so *a cached key keeps
 *    verifying* — the announcement a phone already accepted does not stop rendering because a refresh
 *    was late.
 * 3. **A failed fetch never widens trust.** Transport failure, non-200, unparsable body, bad hex, an
 *    out-of-range `key_id`, a `src_id` that does not match `pk`, a duplicate `key_id` or more than
 *    [BleSpec.MAX_ORG_KEYS] entries all leave [cachedKeys] exactly as it was — and the response is
 *    rejected **whole**, never in part. Nothing is added on a bad answer, and nothing is dropped either.
 * 4. **No unverified fallback for display.** This class hands keys to [org.linkup.app.protocol.OrgKeyStore]
 *    (via `trustFetched`) and nothing else; it never produces, caches or shows announcement text. A
 *    frame still has to pass `OrgKeyStore.verifyBroadcast` (`src_id` + Ed25519) before the UI sees it,
 *    so a fetched key that is wrong makes frames *dismissed*, never *displayed*.
 *
 * Everything here is pure Kotlin over [DeviceApiTransport] and a clock seam, so a JVM test drives the
 * real class with a fake transport: no Android, no Robolectric, no network.
 */
object OrgKeysContract {

    /** The route this client expects on the desk origin (see the class doc for the body shape). */
    const val PATH = DeviceApiPaths.ORG_KEYS

    /** Envelope schema this client writes/accepts. A bare array is also accepted. */
    const val SCHEMA = "linkup-org-keys-v1"

    /** Used when the response carries no usable `ttl_sec`. Matches the announcement row `ttl_sec`. */
    const val DEFAULT_TTL_SEC = 1800L

    /** Refuse an absurd TTL: a desk cannot pin trust for a week by accident. */
    const val MAX_TTL_SEC = 86_400L
}

/** What one `GET /org/v1/keys` body parsed to. */
sealed class OrgKeysParse {
    /** A complete, internally consistent key list. [keys] may be empty (a desk with no key yet). */
    data class Ok(val keys: List<OrganizerKey>, val ttlSec: Long) : OrgKeysParse()

    /** Any defect at all. The caller must keep the previously trusted set. */
    data class Invalid(val reason: String) : OrgKeysParse()
}

/** Pure parser for the `GET /org/v1/keys` body. Never throws; every defect is a [OrgKeysParse.Invalid]. */
object OrgKeysFeed {

    private val HEX64 = Regex("^[0-9a-fA-F]{64}$")
    private val HEX16 = Regex("^[0-9a-fA-F]{16}$")

    fun parse(body: String): OrgKeysParse {
        val text = body.trim()
        if (text.isEmpty()) return OrgKeysParse.Invalid("empty_body")
        val array: JSONArray
        var ttlSec = OrgKeysContract.DEFAULT_TTL_SEC
        try {
            if (text.startsWith("[")) {
                array = JSONArray(text)
            } else {
                val obj = JSONObject(text)
                val schema = obj.optString("schema", OrgKeysContract.SCHEMA)
                if (schema != OrgKeysContract.SCHEMA) return OrgKeysParse.Invalid("schema")
                array = obj.optJSONArray("keys") ?: return OrgKeysParse.Invalid("keys_missing")
                if (obj.has("ttl_sec")) {
                    val raw = obj.opt("ttl_sec")
                    if (raw !is Number) return OrgKeysParse.Invalid("ttl_sec")
                    val ttl = raw.toLong()
                    if (ttl !in 1..OrgKeysContract.MAX_TTL_SEC) return OrgKeysParse.Invalid("ttl_sec")
                    ttlSec = ttl
                }
            }
        } catch (_: Exception) {
            return OrgKeysParse.Invalid("malformed_json")
        }

        if (array.length() > BleSpec.MAX_ORG_KEYS) return OrgKeysParse.Invalid("too_many_keys")
        val out = ArrayList<OrganizerKey>(array.length())
        val seen = HashSet<Int>()
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: return OrgKeysParse.Invalid("entry_shape")
            val keyId = obj.opt("key_id")
            if (keyId !is Number) return OrgKeysParse.Invalid("key_id")
            val id = keyId.toInt()
            // 1..8 (§7.2); 0 is the self-signed/install slot and is never an organizer identity.
            if (id < 1 || id > BleSpec.MAX_ORG_KEYS) return OrgKeysParse.Invalid("key_id")
            if (!seen.add(id)) return OrgKeysParse.Invalid("duplicate_key_id")

            val pkText = obj.optString("pk", "")
            if (!HEX64.matches(pkText)) return OrgKeysParse.Invalid("pk_hex")
            val pk = pkText.hexToBytes()
            if (pk.size != 32) return OrgKeysParse.Invalid("pk_len")

            if (obj.has("src_id")) {
                val srcText = obj.optString("src_id", "")
                if (!HEX16.matches(srcText)) return OrgKeysParse.Invalid("src_id_hex")
                val derived = Ed25519Crypto.orgSrcId(pk).toHex()
                if (!derived.equals(srcText, ignoreCase = true)) return OrgKeysParse.Invalid("src_id")
            }

            val label = obj.optString("label", "").ifBlank { "Organizer #$id" }
            out.add(OrganizerKey(keyId = id, publicKey = pk, label = label))
        }
        return OrgKeysParse.Ok(out, ttlSec)
    }
}

/** The result of one [OrgKeysFetcher.refresh] call. */
sealed class OrgKeyFetchOutcome {
    /** The cached set is still inside its TTL: no request was made, these keys stay trusted. */
    data class Cached(val keys: List<OrganizerKey>, val expiresAtSec: Long) : OrgKeyFetchOutcome()

    /**
     * The response was accepted and validated. [keys] is the new fetched set ([added] / [replaced] say
     * what changed relative to the previous one, for the log). An empty [keys] means the desk published
     * no key: trust narrows, which can only ever *stop* frames rendering, never start.
     */
    data class Fetched(
        val keys: List<OrganizerKey>,
        val added: List<OrganizerKey>,
        val replaced: List<OrganizerKey>,
        val expiresAtSec: Long,
        val ttlSec: Long,
    ) : OrgKeyFetchOutcome()

    /** Nothing changed. [reason] is a stable word for the log; [keptKeys] is still the trusted set. */
    data class Failed(val reason: String, val keptKeys: List<OrganizerKey>) : OrgKeyFetchOutcome()

    /** This build has no usable HTTPS origin, so no fetch is even attempted. */
    object NotConfigured : OrgKeyFetchOutcome()
}

/**
 * The `/org/v1/keys` client: fetch the desk's public organizer key, validate it, cache it under a TTL.
 * See [OrgKeysContract] and the file docblock for the contract and the four trust rules.
 */
class OrgKeysFetcher(
    baseUrl: String = UplinkConfig.baseUrl,
    private val transport: DeviceApiTransport = HttpDeviceApiTransport(),
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
) {

    private val base: String? = UplinkConfig.resolve(baseUrl)
    private val lock = Any()

    private var cached: List<OrganizerKey> = emptyList()
    private var fetchedAtSec: Long? = null
    private var expiresAtSec: Long? = null

    /** Last failure word, for diagnostics only. A failure never mutates [cachedKeys]. */
    @Volatile
    var lastFailureReason: String? = null
        private set

    /** False when this build has no usable HTTPS origin: [refresh] short-circuits, no socket opens. */
    val configured: Boolean get() = base != null

    /** The last accepted set. Keeps returning it past the TTL, so a cached key keeps verifying. */
    fun cachedKeys(): List<OrganizerKey> = synchronized(lock) { cached }

    fun cacheExpiresAtSec(): Long? = synchronized(lock) { expiresAtSec }

    fun lastFetchedAtSec(): Long? = synchronized(lock) { fetchedAtSec }

    /** True while a refresh would be served from cache (TTL not elapsed since the last success). */
    fun isFresh(nowSec: Long = clockSec()): Boolean = synchronized(lock) {
        val exp = expiresAtSec ?: return false
        cached.isNotEmpty() && nowSec < exp
    }

    /**
     * One bounded `GET`. [force] ignores the TTL (a user pressing "refresh now"); it is the only way a
     * caller can cause a second request inside the window.
     *
     * Idempotent from the trust point of view: the accepted set is replaced only by a *fully valid*
     * response, and every failure path returns the previous set untouched.
     */
    fun refresh(nowSec: Long = clockSec(), force: Boolean = false): OrgKeyFetchOutcome {
        val root = base ?: return OrgKeyFetchOutcome.NotConfigured
        synchronized(lock) {
            val exp = expiresAtSec
            if (!force && exp != null && nowSec < exp && cached.isNotEmpty()) {
                return OrgKeyFetchOutcome.Cached(cached, exp)
            }
            val result = try {
                transport.send(method = "GET", url = root + OrgKeysContract.PATH, bearer = null, jsonBody = null)
            } catch (_: Throwable) {
                // A transport that throws is a transport that failed: one verdict, no trust change.
                DeviceApiHttpResult(0, "")
            }
            if (result.status != 200) {
                val reason = if (result.status == 0) "offline" else "status_${result.status}"
                lastFailureReason = reason
                return OrgKeyFetchOutcome.Failed(reason, cached)
            }
            when (val parsed = OrgKeysFeed.parse(result.body)) {
                is OrgKeysParse.Invalid -> {
                    lastFailureReason = "invalid_${parsed.reason}"
                    return OrgKeyFetchOutcome.Failed("invalid_${parsed.reason}", cached)
                }
                is OrgKeysParse.Ok -> {
                    val previous = cached.associateBy { it.keyId }
                    val added = parsed.keys.filter { previous[it.keyId] == null }
                    val replaced = parsed.keys.filter {
                        val old = previous[it.keyId]
                        old != null && old.publicKey != it.publicKey
                    }
                    cached = parsed.keys
                    fetchedAtSec = nowSec
                    expiresAtSec = nowSec + parsed.ttlSec
                    lastFailureReason = null
                    return OrgKeyFetchOutcome.Fetched(
                        keys = parsed.keys,
                        added = added,
                        replaced = replaced,
                        expiresAtSec = nowSec + parsed.ttlSec,
                        ttlSec = parsed.ttlSec,
                    )
                }
            }
        }
    }
}
