package org.linkup.app.uplink

import android.os.Build
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.ble.NetLocClient
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * UPLINK-ANDROID: both cloud opt-ins must be **OFF on a fresh install** and only change when the
 * user actually flips the switch — that is what keeps "LinkUp works 100 % offline" true even though
 * this build now knows its backend host.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.UPSIDE_DOWN_CAKE])
class UplinkOptInTest {

    private val context = RuntimeEnvironment.getApplication()

    @Test
    fun bothOptInsAreOffByDefault() {
        assertFalse(UplinkOptIn.isCrowdSharingEnabled(context))
        assertFalse(UplinkOptIn.isNetLocationEnabled(context))
        // ... and knowing the build host alone never enables the mailbox transport.
        assertFalse(NetLocClient.forBuild(UplinkOptIn.isNetLocationEnabled(context)).isEnabled())
    }

    @Test
    fun switchingOnPersistsAndSwitchingOffReverts() {
        UplinkOptIn.setCrowdSharingEnabled(context, true)
        UplinkOptIn.setNetLocationEnabled(context, true)
        assertTrue(UplinkOptIn.isCrowdSharingEnabled(context))
        assertTrue(UplinkOptIn.isNetLocationEnabled(context))

        // With the opt-in on, the real service path yields an enabled HTTPS client for this build.
        assertTrue(NetLocClient.forBuild(UplinkOptIn.isNetLocationEnabled(context)).isEnabled())

        UplinkOptIn.setCrowdSharingEnabled(context, false)
        UplinkOptIn.setNetLocationEnabled(context, false)
        assertFalse(UplinkOptIn.isCrowdSharingEnabled(context))
        assertFalse(UplinkOptIn.isNetLocationEnabled(context))
    }
}
