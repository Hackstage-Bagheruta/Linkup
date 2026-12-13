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

    /**
     * ORG-ANDROID (`4971d189`, review F1): the organizer sync is a third, independent consent and it
     * too is OFF on a fresh install — nothing under `/device/v1` may be called until the user flips
     * this switch, and no other switch can turn it on by proxy.
     */
    @Test
    fun shareIssueReportsOnlineIsOffByDefaultAndIndependent() {
        assertFalse(UplinkOptIn.isIssueReportsOnlineEnabled(context))

        // Turning the other two on does not grant the organizer-sync consent.
        UplinkOptIn.setCrowdSharingEnabled(context, true)
        UplinkOptIn.setNetLocationEnabled(context, true)
        assertFalse(UplinkOptIn.isIssueReportsOnlineEnabled(context))

        UplinkOptIn.setIssueReportsOnlineEnabled(context, true)
        assertTrue(UplinkOptIn.isIssueReportsOnlineEnabled(context))

        UplinkOptIn.setIssueReportsOnlineEnabled(context, false)
        assertFalse(UplinkOptIn.isIssueReportsOnlineEnabled(context))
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
