package org.linkup.app.protocol

import android.os.Build
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.LinkUpApplication
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * 4a5e5911 (B1/B3): Robolectric test verifying that multi-venue report bounds are loaded directly
 * from the REAL merged Android asset `map/venues.json` via `LinkUpApplication` / `ensureLoaded(context)`
 * WITHOUT starting `LinkUpBleService` and WITHOUT using the JVM fixture fallback.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.UPSIDE_DOWN_CAKE], application = LinkUpApplication::class)
class FieldReportAssetBoundsTest {

    @After
    fun tearDown() {
        ReportConstants.resetVenueBounds()
    }

    @Test
    fun mergedAssetVenuesJsonLoadsAtProcessStartWithoutBleService() {
        val app = RuntimeEnvironment.getApplication()
        assertTrue("Expected LinkUpApplication", app is LinkUpApplication)

        // Reset and disable JVM fallback to prove bounds come strictly from merged Android asset map/venues.json
        ReportConstants.resetVenueBounds()
        ReportConstants.disableUnitTestFallbackForTest = true
        assertFalse("Before ensureLoaded, inBounds must fail closed", ReportProtocol.inBounds(44.4752, 26.069))

        val loaded = ReportConstants.ensureLoaded(app)
        assertTrue("Merged asset map/venues.json must contain >= 3 venues", loaded.size >= 3)
        val ids = loaded.map { it.id }.toSet()
        assertTrue("Expected nibiru in merged asset", ids.contains("nibiru"))
        assertTrue("Expected halo in merged asset", ids.contains("halo"))
        assertTrue("Expected beach_please in merged asset", ids.contains("beach_please"))

        // Every venue present in merged map/venues.json is accepted
        for (b in loaded) {
            val midLatE6 = b.minLatE6 + (b.maxLatE6 - b.minLatE6) / 2
            val midLonE6 = b.minLonE6 + (b.maxLonE6 - b.minLonE6) / 2
            assertTrue("Venue ${b.id} midpoint must be inBounds", ReportProtocol.inBounds(midLatE6, midLonE6))
        }
        assertTrue("Nibiru center accepted", ReportProtocol.inBounds(43.964269, 28.642998))
        assertTrue("Sala Halo center accepted", ReportProtocol.inBounds(44.4752, 26.069))
        assertTrue("Beach Please center accepted", ReportProtocol.inBounds(43.961921, 28.647915))
        assertFalse("Outside all venues rejected", ReportProtocol.inBounds(44.4268, 26.1025))
    }
}
