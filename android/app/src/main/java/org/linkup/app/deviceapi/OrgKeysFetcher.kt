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
 * **The wire contract** (`GET /org/v1/keys`, 200, `application/json`), matched field-for-field with the
 * iOS half (`ios/LinkUp/Models/OrganizerKeyFetch.swift`) so both platforms read one shape:
 *
 * The route exists on `feat/org-keys-endpoint` (not deployed yet). What it really answers, taken from
 * `keysResponse()` in `server/org/keys.mjs`, is:
 *
 * ```json
 * { "keys": [ { "key_id": 1, "pk_hex": "<64 hex>", "src_id": "<16 hex>",
 *               "created_ts": 1797000000, "status": "active" } ],
 *   "authoritative_key_ids": [1], "precedence": "server_wins",
 *   "collisions": [ { "key_id": 1, "resolution": "server_wins", … } ], "server_time": 1797132100 }
 * ```
 *
 * `pk_hex` is the wire spelling (`ORG_KEY_FIELDS`, and what the iOS DTO decodes); `pk` — the
 * `org_keys.json` spelling — is accepted as well, so a static `keys.json` or a bare array works too.
 * An optional `ttl_sec` (this route does not send one) overrides the default. `precedence` is recorded
 * for the log and **never obeyed**: the client's order is fixed by the ruling, since letting the wire
 * choose could hand `key_id 1` back to the repo-published demo key. `src_id` is optional but, when
 * present, must equal `SHA-256(pk)[0..8]` — the same binding §7.1 checks on the frame.
 *
 * The body is read **row by row**, exactly like iOS: one unusable row (a `key_id` outside 1..8, a `pk`
 * that is not 64 hex, a `src_id` that disagrees with its `pk`) is skipped and costs only itself, a
 * duplicate `key_id` keeps the last row, and an object with no `keys` array is a valid "nothing
 * published" answer. Only a body that is not JSON at all is a hard refusal.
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
 * 3. **A failed fetch never widens trust, and never narrows it either.** Transport failure, non-200, an
 *    unparsable body: [cachedKeys] is left byte-identical. And a *successful* but shorter answer is not
 *    a revocation (iOS R6): the cache is the union of what was already trusted and what the desk now
 *    serves, so a rollout glitch cannot silently un-trust the key that is signing right now. Rotation
 *    is the desk republishing the same `key_id` with a new `pk`, which replaces that slot.
 * 4. **No unverified fallback for display.** This class hands keys to [org.linkup.app.protocol.OrgKeyStore]
 *    (via `trustFetched`) and nothing else; it never produces, caches or shows announcement text. A
 *    frame still has to pass `OrgKeyStore.verifyBroadcast` (`src_id` + Ed25519) before the UI sees it,
 *    so a fetched key that is wrong makes frames *dismissed*, never *displayed*.
 * 5. **A fetched key owns its `key_id` (iOS R7, fetched > imported > bundled).** The store consults it
 *    ahead of a bundled/imported key at the same id, which is what stops the repo-published DEBUG demo
 *    key at `key_id 1` from validating a forged "official" announcement once the real desk key is known.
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
    /**
     * The usable rows, in wire order with duplicates resolved last-wins. [keys] may be empty (a desk
     * that publishes nothing yet, or a body whose every row was unusable) — the caller treats that as
     * "nothing to change", never as a revocation.
     */
    data class Ok(
        val keys: List<OrganizerKey>,
        val ttlSec: Long,
        val skipped: Int,
        /** The server's own `precedence` token, recorded for the log. Never acted on: the client's
         *  order is fixed by the ruling, because letting the wire choose could hand key_id 1 back to
         *  the repo-published demo key. */
        val precedence: String? = null,
    ) : OrgKeysParse()

    /** Not a JSON body at all (a captive portal, an error page). The caller keeps the previous set. */
    data class Invalid(val reason: String) : OrgKeysParse()
}

/** Pure parser for the `GET /org/v1/keys` body. Never throws; every defect is counted or is a [OrgKeysParse.Invalid]. */
object OrgKeysFeed {

    private val HEX64 = Regex("^[0-9a-fA-F]{64}$")
    private val HEX16 = Regex("^[0-9a-fA-F]{16}$")

    fun parse(body: String): OrgKeysParse {
        val text = body.trim()
        if (text.isEmpty()) return OrgKeysParse.Invalid("empty_body")
        var ttlSec = OrgKeysContract.DEFAULT_TTL_SEC
        var precedence: String? = null
        val array: JSONArray?
        try {
            if (text.startsWith("[")) {
                array = JSONArray(text)
            } else {
                val obj = JSONObject(text)
                // A ttl the client cannot use falls back to the default; it never costs the phone the keys.
                val raw = obj.opt("ttl_sec")
                if (raw is Number) {
                    val ttl = raw.toLong()
                    if (ttl in 1..OrgKeysContract.MAX_TTL_SEC) ttlSec = ttl
                }
                // iOS parity: `{}` (the route still being rolled out) is a valid "nothing published",
                // not an error; `keys` present but not an array is a shape defect (iOS `parse` -> nil).
                // `schema` is emitted by Android but never required, exactly as on iOS.
                precedence = obj.optString("precedence", "").ifBlank { null }
                val rawKeys = obj.optJSONArray("keys")
                if (rawKeys == null && obj.has("keys") && !obj.isNull("keys")) {
                    return OrgKeysParse.Invalid("keys_shape")
                }
                array = rawKeys
            }
        } catch (_: Exception) {
            return OrgKeysParse.Invalid("malformed_json")
        }

        if (array == null) return OrgKeysParse.Ok(emptyList(), ttlSec, skipped = 0, precedence = precedence)
        val byId = LinkedHashMap<Int, OrganizerKey>()
        var skipped = 0
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i)
            if (obj == null) { skipped += 1; continue }
            val rawId = obj.opt("key_id")
            if (rawId !is Number) { skipped += 1; continue }
            val id = rawId.toInt()
            // 1..8 (§7.2); 0 is the self-signed/install slot and is never an organizer identity.
            if (id < 1 || id > BleSpec.MAX_ORG_KEYS) { skipped += 1; continue }

            // The desk route spells it `pk_hex` (server/org/keys.mjs ORG_KEY_FIELDS, and what the iOS
            // DTO decodes); `pk` is the `org_keys.json` spelling a static file or bare array uses.
            val pkText = if (obj.has("pk_hex")) obj.optString("pk_hex", "") else obj.optString("pk", "")
            if (!HEX64.matches(pkText)) { skipped += 1; continue }
            val pk = pkText.hexToBytes()
            if (pk.size != 32) { skipped += 1; continue }

            if (obj.has("src_id")) {
                val srcText = obj.optString("src_id", "")
                if (!HEX16.matches(srcText)) { skipped += 1; continue }
                // The pin rotation cannot break: the server may publish any key, but not one whose
                // src_id its own pk does not own.
                if (!Ed25519Crypto.orgSrcId(pk).toHex().equals(srcText, ignoreCase = true)) {
                    skipped += 1
                    continue
                }
            }

            val label = obj.optString("label", "").ifBlank { "Organizer #$id (fetched)" }
            // Duplicate key_id: last row wins, the same rule the store applies (iOS `usableKeys`).
            byId[id] = OrganizerKey(keyId = id, publicKey = pk, label = label)
        }
        return OrgKeysParse.Ok(byId.values.toList(), ttlSec, skipped, precedence)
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
        /** The trusted set after this response (union of the previous set and what was served). */
        val keys: List<OrganizerKey>,
        val added: List<OrganizerKey>,
        val replaced: List<OrganizerKey>,
        val expiresAtSec: Long,
        val ttlSec: Long,
        /** Rows the desk published; 0 means "nothing published" and changed nothing. */
        val served: Int,
        /** Rows dropped for being unusable (bad hex, out-of-range id, src_id that does not match). */
        val skipped: Int,
        /** The server's stated precedence token (`server_wins` today). Logged, never obeyed. */
        val precedence: String? = null,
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
                    // iOS R6: a successful but shorter answer is not a revocation. Union, so an id the
                    // desk stopped publishing keeps the key it already gave us.
                    val merged = LinkedHashMap<Int, OrganizerKey>(previous)
                    for (key in parsed.keys) merged[key.keyId] = key
                    val mergedList = merged.values.toList()
                    cached = mergedList
                    fetchedAtSec = nowSec
                    expiresAtSec = nowSec + parsed.ttlSec
                    lastFailureReason = null
                    return OrgKeyFetchOutcome.Fetched(
                        keys = mergedList,
                        added = added,
                        replaced = replaced,
                        expiresAtSec = nowSec + parsed.ttlSec,
                        ttlSec = parsed.ttlSec,
                        served = parsed.keys.size,
                        skipped = parsed.skipped,
                        precedence = parsed.precedence,
                    )
                }
            }
        }
    }
}
