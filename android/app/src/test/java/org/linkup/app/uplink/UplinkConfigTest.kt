package org.linkup.app.uplink

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.BuildConfig
import org.linkup.app.protocol.HeatmapSyncSettings

/**
 * UPLINK-ANDROID: the cloud origin is a build-config value, so these assertions run against a real
 * generated `BuildConfig` in **both** variants (`testDebugUnitTest` and `testReleaseUnitTest`).
 */
class UplinkConfigTest {

    @Test
    fun buildConfigCarriesOneHttpsOriginForThisVariant() {
        val raw = BuildConfig.UPLINK_BASE_URL
        assertTrue("BuildConfig.UPLINK_BASE_URL must not be blank", raw.isNotBlank())
        assertTrue("must be https://, was '$raw'", raw.startsWith("https://"))

        // The only place a host may be spelled out is build.gradle.kts; this assertion is the test
        // that guards that value, not a runtime source of truth.
        assertEquals("https://linkup.zuik.us.to", raw.lowercase())
        assertEquals("https://linkup.zuik.us.to", UplinkConfig.rawBaseUrl.lowercase())
        assertEquals("https://linkup.zuik.us.to", UplinkConfig.baseUrl)
        assertEquals("https://linkup.zuik.us.to", UplinkConfig.resolve(raw))

        // Normalized origin only: no trailing slash, no path, so callers can append "/crowd".
        assertFalse(UplinkConfig.baseUrl.endsWith("/"))
        assertTrue(UplinkConfig.isConfigured)
        assertTrue(HeatmapSyncSettings.ENABLED)
    }

    @Test
    fun resolveKeepsOnlyBareHttpsOrigins() {
        assertEquals("https://linkup.zuik.us.to", UplinkConfig.resolve("https://linkup.zuik.us.to"))
        assertEquals("https://linkup.zuik.us.to", UplinkConfig.resolve("  HTTPS://LinkUp.ZUIK.us.to/ "))
        assertEquals("https://127.0.0.1:8443", UplinkConfig.resolve("https://127.0.0.1:8443"))
        assertTrue(UplinkConfig.isHttpsBaseUrl("https://localhost:8443"))
    }

    @Test
    fun resolveRejectsHttpAndNonOriginShapes() {
        // Plaintext is never allowed: the crowd uplink and mailbox metadata must stay on TLS.
        assertNull(UplinkConfig.resolve("http://linkup.zuik.us.to"))
        assertNull(UplinkConfig.resolve("http://127.0.0.1:8080"))
        assertNull(UplinkConfig.resolve("HTTP://linkup.zuik.us.to"))
        assertNull(UplinkConfig.resolve("ftp://linkup.zuik.us.to"))
        assertNull(UplinkConfig.resolve("linkup.zuik.us.to"))
        assertNull(UplinkConfig.resolve("//linkup.zuik.us.to"))
        assertFalse(UplinkConfig.isHttpsBaseUrl("http://linkup.zuik.us.to"))

        // Unusable shapes: blank, scheme only, userinfo, path/query/fragment, bad port, whitespace.
        assertNull(UplinkConfig.resolve(null))
        assertNull(UplinkConfig.resolve(""))
        assertNull(UplinkConfig.resolve("   "))
        assertNull(UplinkConfig.resolve("https://"))
        assertNull(UplinkConfig.resolve("https:///crowd"))
        assertNull(UplinkConfig.resolve("https://user:pass@linkup.zuik.us.to"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to/crowd"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to?x=1"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to#frag"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to:0"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to:99999"))
        assertNull(UplinkConfig.resolve("https://linkup.zuik.us.to:84a"))
        assertNull(UplinkConfig.resolve("https://linkup zuik.us.to"))
        assertNull(UplinkConfig.resolve("https://.zuik.us.to"))
        assertTrue("this build must be configured", UplinkConfig.isConfigured)
    }

    @Test
    fun resolvedUrlDiffersFromRawOnlyByNormalization() {
        val normalized = requireNotNull(UplinkConfig.resolve("https://example.invalid:9443/"))
        assertEquals("https://example.invalid:9443", normalized)
        assertEquals("$normalized/crowd", "$normalized/crowd")
        assertNotEquals("https://example.invalid:9443/", normalized)
    }
}
