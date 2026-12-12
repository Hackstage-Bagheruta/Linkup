package org.linkup.app.uplink

import org.linkup.app.BuildConfig

/**
 * UPLINK-ANDROID: the single point where the LinkUp cloud backend base URL enters the app.
 *
 * The URL is a **build-config value**, never a Kotlin string literal: `UPLINK_BASE_URL` is declared
 * once in `android/app/build.gradle.kts` (`buildConfigField`, default `https://linkup.zuik.us.to`,
 * overridable per machine/CI from `gradle.properties` or `-PUPLINK_BASE_URL`). Debug and release
 * therefore always carry the same host, and there is exactly one place to audit.
 *
 * [resolve] is the only validator, so "HTTPS only" is decided once and shared by every cloud path:
 * the HEAT-3 crowd uplink ([HttpUplinkService]) and the NET-LOC blind mailbox ([NetLocClient]).
 */
object UplinkConfig {
    private const val HTTPS_PREFIX = "https://"

    /** Raw build-config value. May be blank or non-HTTPS if a build overrode it badly. */
    val rawBaseUrl: String get() = BuildConfig.UPLINK_BASE_URL

    /** Normalized `https://host[:port]` base URL, or `""` when this build's value is unusable. */
    val baseUrl: String get() = resolve(rawBaseUrl) ?: ""

    /** True when this build carries a usable HTTPS cloud backend (see [HeatmapSyncSettings]). */
    val isConfigured: Boolean get() = baseUrl.isNotEmpty()

    /**
     * Accepts only a bare HTTPS origin: `https://host` or `https://host:port`.
     *
     * Rejected (returns `null`): blank input, any non-HTTPS scheme (`http://`, `ftp://`, …), userinfo
     * (`https://user:pass@host`), a path / query / fragment, whitespace, or an invalid port. Plaintext
     * URLs can never leak crowd reports or mailbox metadata, and unsupported shapes cannot silently
     * change the request target, so they are refused instead of being "fixed up".
     *
     * A single trailing slash is tolerated and stripped, so `https://host/` from `gradle.properties`
     * normalizes to `https://host`. The result is lowercased (hosts are case-insensitive) and is what
     * every URL is built from, e.g. `"$baseUrl/crowd"`.
     */
    fun resolve(candidate: String?): String? {
        val trimmed = candidate?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        if (!trimmed.startsWith(HTTPS_PREFIX, ignoreCase = true)) return null
        val rest = trimmed.substring(HTTPS_PREFIX.length).trimEnd('/')
        if (rest.isEmpty()) return null
        if (rest.any { it.isWhitespace() }) return null
        if (rest.any { it == '/' || it == '?' || it == '#' || it == '@' || it == '\\' }) return null
        val host = rest.substringBefore(':')
        if (host.isEmpty() || host.startsWith('.') || host.endsWith('.')) return null
        if (rest.contains(':')) {
            val port = rest.substringAfter(':')
            if (port.isEmpty() || port.any { !it.isDigit() }) return null
            if (port.toIntOrNull() !in 1..65535) return null
        }
        return HTTPS_PREFIX + rest.lowercase()
    }

    /** Convenience predicate used by the transports: true only for a usable HTTPS base URL. */
    fun isHttpsBaseUrl(candidate: String?): Boolean = resolve(candidate) != null
}
