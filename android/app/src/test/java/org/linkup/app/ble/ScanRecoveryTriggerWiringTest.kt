package org.linkup.app.ble

import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233) source guard: **the receiver must actually be registered.**
 *
 * `LinkUpBleService` cannot be exercised on the JVM, so the wiring that makes the feature exist at all —
 * registering `ACTION_STATE_CHANGED`, dispatching it to the client, and unregistering on destroy — is asserted
 * against the source text, the same way `DesignTokenSourceGuardTest` guards the colour tokens. Removing the
 * registration (or the dispatch) has to fail a test, or the trigger only exists in a commit message.
 *
 * What this deliberately does NOT assert: that the receiver works. `BleAdapterEventsTest` owns the meaning of a
 * broadcast and `ScanDesiredStateGuardTest` owns what an adapter event is allowed to do; this test only proves
 * the service is wired to them.
 */
class ScanRecoveryTriggerWiringTest {

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        return dir
    }

    private fun source(relPath: String): String {
        val file = File(moduleDir(), "src/main/java/org/linkup/app/$relPath")
        assertTrue("source file not found: $file", file.isFile)
        return file.readText()
    }

    @Test
    fun theServiceRegistersTheBluetoothStateReceiver() {
        val text = source("ble/LinkUpBleService.kt")
        assertTrue(
            "LinkUpBleService must register adapterStateReceiver via BluetoothStateReceiverCompat " +
                "(passes Context.RECEIVER_NOT_EXPORTED on API 33+ so targetSdk 34+ does not throw)",
            text.contains("BluetoothStateReceiverCompat.register(this, adapterStateReceiver)"),
        )
        assertTrue(
            "LinkUpBleService must not use the unprotected 2-arg registerReceiver overload",
            !text.contains("registerReceiver(adapterStateReceiver,"),
        )
        assertTrue("the receiver must be created", text.contains("object : BroadcastReceiver()"))
        assertTrue(
            "registration must have a call site in the service lifecycle",
            text.contains("registerAdapterStateReceiver()"),
        )
    }

    @Test
    fun theServiceDispatchesBothAdapterStatesToTheClient() {
        val text = source("ble/LinkUpBleService.kt")
        assertTrue("off must reach the client", text.contains("gattClient?.onAdapterTurnedOff()"))
        assertTrue("on must reach the client", text.contains("gattClient?.onAdapterTurnedOn()"))
        assertTrue(
            "the decision of what a broadcast means must come from BleAdapterEvents, not be re-derived inline",
            text.contains("BleAdapterEvents.isAdapterOff(action, state)") &&
                text.contains("BleAdapterEvents.isAdapterOn(action, state)"),
        )
    }

    @Test
    fun theReceiverIsUnregisteredOnDestroy() {
        val text = source("ble/LinkUpBleService.kt")
        val onDestroy = text.substringAfter("override fun onDestroy()").substringBefore("super.onDestroy()")
        if (!onDestroy.contains("unregisterReceiver(adapterStateReceiver)")) {
            fail("a registered BroadcastReceiver must not outlive the service (no unregister in onDestroy)")
        }
        assertTrue("the registration flag must be cleared too", onDestroy.contains("adapterStateReceiverRegistered = false"))
    }

    @Test
    fun theAdapterTriggerGoesThroughTheGuardedPathNotStraightToStartScanning() {
        val text = source("ble/LinkUpGattClient.kt")
        assertTrue(
            "an external trigger must consult mayRunAdapterRecovery (desired state, permissions, streak cap)",
            text.contains("scanDesired.mayRunAdapterRecovery("),
        )
        assertTrue(
            "an external trigger must arm the existing recovery runnable, so generation checks still apply",
            text.contains("handler.post(scanRecoveryRunnable)"),
        )
        // The one thing that must NOT appear: a trigger calling startScanning() directly, bypassing every guard.
        val onTurnedOn = text.substringAfter("fun onAdapterTurnedOn()").substringBefore("fun onAdapterTurnedOff()")
        assertTrue(
            "onAdapterTurnedOn must not call startScanning() directly; it goes through the guarded recovery path",
            !onTurnedOn.contains("startScanning()"),
        )
    }
}
