package org.linkup.app.radar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * RADAR-CAPABILITY-GATE (`7043b388`): the probe answers, per device, which ranging sources exist.
 *
 * The four combinations the field produces are covered explicitly, including the A36 that started this
 * task — `android.hardware.wifi.aware` present, `android.hardware.wifi.rtt` absent, no UWB — which must
 * report NO source at all (`docs/research/RANGING-SOURCES.md` §3.1, `docs/spec/UWB-CAPABILITY.md` §2).
 */
class RangingCapabilityProbeTest {

    private fun probe(
        apiLevel: Int,
        features: Set<String>,
        rttAvailable: Boolean = false,
        uwbPermission: RangingPermission = RangingPermission.Unknown,
    ) = RangingCapabilityProbe(
        apiLevel = apiLevel,
        hasSystemFeature = { feature -> feature in features },
        wifiRttAvailable = { rttAvailable },
        uwbPermission = { uwbPermission },
    ).probe()

    // MARK: - The four combinations from the spec

    @Test
    fun uwbOnlyReportsUwbWithDistanceAndDirection() {
        val capability = probe(apiLevel = 34, features = setOf(RangingCapabilityProbe.FEATURE_UWB))
        assertEquals(setOf(RangingSource.Uwb), capability.sources)
        assertTrue(capability.hasAnySource)
        assertTrue(capability.distanceAvailable)
        assertTrue(capability.directionAvailable)
        // The contract tuple (UWB-CAPABILITY.md §2), field for field.
        assertEquals(
            UwbCapabilityTuple(
                mode = "android-jetpack",
                apiLevel = 34,
                hardware = true,
                permission = "unknown",
                distance = true,
                direction = true,
                securityApproved = false,
            ),
            capability.tuple(),
        )
    }

    @Test
    fun wifiAwareWithRttReportsDistanceOnly() {
        val capability = probe(
            apiLevel = 33,
            features = setOf(
                RangingCapabilityProbe.FEATURE_WIFI_AWARE,
                RangingCapabilityProbe.FEATURE_WIFI_RTT,
            ),
            rttAvailable = true,
        )
        assertEquals(setOf(RangingSource.WifiNanRtt), capability.sources)
        assertTrue(capability.hasAnySource)
        assertTrue(capability.distanceAvailable)
        // NAN-RTT measures a distance, never an angle (RANGING-SOURCES.md §0.1).
        assertFalse(capability.directionAvailable)
        assertEquals(UwbMode.None.wire, capability.tuple().mode)
        assertFalse(capability.tuple().hardware)
        assertTrue(capability.tuple().distance)
        assertFalse(capability.tuple().direction)
    }

    @Test
    fun wifiAwareWithoutRttReportsNoSourceTheA36InTheField() {
        val capability = probe(
            apiLevel = 34,
            features = setOf(RangingCapabilityProbe.FEATURE_WIFI_AWARE),
            rttAvailable = false,
        )
        assertEquals(emptySet<RangingSource>(), capability.sources)
        assertFalse(capability.hasAnySource)
        assertFalse(capability.distanceAvailable)
        assertFalse(capability.directionAvailable)
        // No source, no UWB mode: the A36 is the "none" row of the contract (§2).
        assertEquals(RangingCapability.NONE.sources, capability.sources)
        assertEquals(RangingCapability.NONE.tuple().copy(apiLevel = 34), capability.tuple())
        assertEquals("none", capability.tuple().mode)
        assertFalse(capability.tuple().hardware)
    }

    @Test
    fun noFeatureReportsNoSource() {
        val capability = probe(apiLevel = 30, features = emptySet())
        assertEquals(RangingCapability.NONE.sources, capability.sources)
        assertFalse(capability.hasAnySource)
        assertEquals("none", capability.tuple().mode)
        assertFalse(capability.tuple().hardware)
    }

    // MARK: - The edges the probe must not over-report

    @Test
    fun uwbFeatureBelowTheContractApiFloorIsNotASource() {
        // core/uwb/uwb.mjs UWB.minAndroidApi = 31 (androidx.core.uwb).
        val capability = probe(apiLevel = 30, features = setOf(RangingCapabilityProbe.FEATURE_UWB))
        assertEquals(emptySet<RangingSource>(), capability.sources)
        assertEquals("none", capability.tuple().mode)
    }

    @Test
    fun advertisedRttFeatureWithoutAWorkingServiceIsNotASource() {
        // A ROM can list android.hardware.wifi.rtt and hand back an unavailable WifiRttManager.
        val capability = probe(
            apiLevel = 33,
            features = setOf(
                RangingCapabilityProbe.FEATURE_WIFI_AWARE,
                RangingCapabilityProbe.FEATURE_WIFI_RTT,
            ),
            rttAvailable = false,
        )
        assertEquals(emptySet<RangingSource>(), capability.sources)
    }

    @Test
    fun nanRttNeedsTheApi29Floor() {
        val below = probe(
            apiLevel = 28,
            features = setOf(
                RangingCapabilityProbe.FEATURE_WIFI_AWARE,
                RangingCapabilityProbe.FEATURE_WIFI_RTT,
            ),
            rttAvailable = true,
        )
        assertEquals(emptySet<RangingSource>(), below.sources)

        val at = probe(
            apiLevel = 29,
            features = setOf(
                RangingCapabilityProbe.FEATURE_WIFI_AWARE,
                RangingCapabilityProbe.FEATURE_WIFI_RTT,
            ),
            rttAvailable = true,
        )
        assertEquals(setOf(RangingSource.WifiNanRtt), at.sources)
    }

    @Test
    fun bleChannelSoundingStartsAtApi36AndMeasuresDistanceOnly() {
        val below = probe(apiLevel = 35, features = emptySet())
        assertEquals(emptySet<RangingSource>(), below.sources)

        val at = probe(apiLevel = 36, features = emptySet())
        assertEquals(setOf(RangingSource.BleChannelSounding), at.sources)
        assertTrue(at.distanceAvailable)
        assertFalse(at.directionAvailable)
    }

    @Test
    fun everySourceOnOnePhoneIsReportedTogether() {
        val capability = probe(
            apiLevel = 36,
            features = setOf(
                RangingCapabilityProbe.FEATURE_UWB,
                RangingCapabilityProbe.FEATURE_WIFI_AWARE,
                RangingCapabilityProbe.FEATURE_WIFI_RTT,
            ),
            rttAvailable = true,
        )
        assertEquals(
            setOf(RangingSource.Uwb, RangingSource.WifiNanRtt, RangingSource.BleChannelSounding),
            capability.sources,
        )
        assertTrue(capability.directionAvailable)
        assertEquals("android-jetpack", capability.tuple().mode)
    }

    @Test
    fun theTupleCarriesThePermissionStateAndNeverApprovesSecurity() {
        val granted = probe(
            apiLevel = 34,
            features = setOf(RangingCapabilityProbe.FEATURE_UWB),
            uwbPermission = RangingPermission.Granted,
        )
        assertEquals("granted", granted.tuple().permission)
        // Static-STS accessory mode stays unapproved until the security review sets it
        // (UWB-CAPABILITY.md §3 check 9 / §5).
        assertFalse(granted.tuple().securityApproved)

        // No UWB radio: the probe never claims a permission state it cannot know.
        val none = probe(apiLevel = 34, features = emptySet(), uwbPermission = RangingPermission.Granted)
        assertEquals("unknown", none.tuple().permission)
    }

    // MARK: - Vocabulary parity with the merged core module

    @Test
    fun theVocabularyIsTheMergedCoreUwbContractNotANewModel() {
        val source = coreUwbModule()
        // Values copied from UWB.modes / UWB.permissions / the two API floors in core/uwb/uwb.mjs.
        assertEquals("android-jetpack", UwbMode.AndroidJetpack.wire)
        assertEquals("apple-ni-peer", UwbMode.AppleNiPeer.wire)
        assertEquals("ni-accessory-compatible", UwbMode.NiAccessoryCompatible.wire)
        assertEquals("none", UwbMode.None.wire)
        assertEquals("granted", RangingPermission.Granted.wire)
        assertEquals("denied", RangingPermission.Denied.wire)
        assertEquals("unknown", RangingPermission.Unknown.wire)

        for (mode in UwbMode.entries) {
            assertTrue(
                "core/uwb/uwb.mjs must still declare mode '${mode.wire}'",
                source.contains("'${mode.wire}'"),
            )
        }
        for (permission in RangingPermission.entries) {
            assertTrue(
                "core/uwb/uwb.mjs must still declare permission '${permission.wire}'",
                source.contains("'${permission.wire}'"),
            )
        }
        assertTrue("minAndroidApi floor moved in core/uwb", source.contains("minAndroidApi: ${RangingCapabilityProbe.MIN_ANDROID_API}"))
        assertTrue("maxFixAgeSec/fallback window is the contract's", source.contains("maxFixAgeSec:"))
    }

    /** Reads the merged reference module out of the repo; fails loudly if it moved. */
    private fun coreUwbModule(): String {
        val candidates = listOf(
            File("../../core/uwb/uwb.mjs"),
            File("../core/uwb/uwb.mjs"),
            File("core/uwb/uwb.mjs"),
        )
        val file = candidates.firstOrNull { it.isFile }
            ?: throw AssertionError(
                "core/uwb/uwb.mjs not found; looked in: " + candidates.joinToString { it.absolutePath },
            )
        return file.readText()
    }
}
