package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * FIELD-PERMISSION-AUDIT (Android half): keeps the modelled capability set and the shipped
 * `AndroidManifest.xml` from drifting apart.
 *
 * The requirement has one conditional item — `NEARBY_WIFI_DEVICES` "if the code uses it" — and one
 * item Android cannot consume yet (`ACTIVITY_RECOGNITION`, the own-velocity equivalent). Both are
 * easy to get wrong by assumption, so they are pinned here against the actual manifest instead of a
 * comment:
 *
 *  - every permission the model can ask the OS for is **declared**;
 *  - `NEARBY_WIFI_DEVICES` is **not** declared, because nothing in the app uses Wi-Fi Aware/scanning —
 *    so there is no capability to gate and no row to show;
 *  - `ACTIVITY_RECOGNITION` is **not** declared either, because the own-velocity estimator does not
 *    exist on Android; declaring it would be an unused dangerous grant. The model still carries the
 *    capability (and the panel says "Not used yet"), so adding the consumer later is a one-line change
 *    plus this test flipping.
 */
class FieldReadinessManifestGuardTest {

    private fun findManifest(): File? = listOf(
        "src/main/AndroidManifest.xml",
        "app/src/main/AndroidManifest.xml",
        "android/app/src/main/AndroidManifest.xml",
    ).map(::File).firstOrNull { it.exists() }

    private fun declaredPermissions(manifestFile: File): Set<String> {
        val factory = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        val doc = factory.newDocumentBuilder().parse(manifestFile)
        val nodes = doc.getElementsByTagName("uses-permission")
        val perms = LinkedHashSet<String>()
        for (i in 0 until nodes.length) {
            val attrs = nodes.item(i).attributes ?: continue
            val nameAttr = attrs.getNamedItemNS("http://schemas.android.com/apk/res/android", "name")
                ?: attrs.getNamedItem("android:name")
            if (nameAttr != null) perms.add(nameAttr.nodeValue)
        }
        return perms
    }

    private fun manifestPermissions(): Set<String> {
        val manifest = findManifest()
        assertTrue(
            "Could not locate src/main/AndroidManifest.xml from ${File(".").absolutePath}",
            manifest != null,
        )
        return declaredPermissions(manifest!!)
    }

    @Test
    fun everyModelledPermissionThisBuildRequestsIsDeclared() {
        val declared = manifestPermissions()
        val modelled = FieldPermissionModel.Capability.values()
            .filter { FieldPermissionModel.isRequestedByBuild(it) }
            .flatMap { FieldPermissionModel.permissionNames(it, sdkInt = 35) }
            .toSet()
        val missing = modelled - declared
        assertTrue(
            "Capabilities the model can ask for must be declared in AndroidManifest.xml; missing=$missing " +
                "(declared=$declared)",
            missing.isEmpty(),
        )
    }

    @Test
    fun nearbyWifiDevicesIsDeliberatelyNotPartOfTheModel() {
        // The requirement gates this one on "if the code uses it". Nothing does: no Wi-Fi Aware, no
        // WifiManager scan, so there is no runtime capability to model — pinned so a future change has
        // to come here and say so out loud.
        val declared = manifestPermissions()
        assertFalse(
            "NEARBY_WIFI_DEVICES must not be declared while no code path uses it (declared=$declared)",
            declared.contains("android.permission.NEARBY_WIFI_DEVICES"),
        )
        val modelled = FieldPermissionModel.Capability.values()
            .flatMap { FieldPermissionModel.permissionNames(it, sdkInt = 35) }
        assertFalse(
            "The capability model must not carry a NEARBY_WIFI_DEVICES permission while it is unused",
            modelled.contains("android.permission.NEARBY_WIFI_DEVICES"),
        )
    }

    @Test
    fun activityRecognitionIsModelledButNotRequested() {
        val declared = manifestPermissions()
        // Modelled: the requirement names it as the own-velocity equivalent.
        val modelled = FieldPermissionModel.Capability.values()
            .flatMap { FieldPermissionModel.permissionNames(it, sdkInt = 35) }
        assertTrue(modelled.contains("android.permission.ACTIVITY_RECOGNITION"))
        // Not requested: Android has no own-velocity estimator, so there is no consumer to gate.
        assertFalse(FieldPermissionModel.isRequestedByBuild(FieldPermissionModel.Capability.ACTIVITY_RECOGNITION))
        assertFalse(
            "ACTIVITY_RECOGNITION must stay undeclared until Android grows an own-velocity consumer " +
                "(declared=$declared)",
            declared.contains("android.permission.ACTIVITY_RECOGNITION"),
        )
    }

    @Test
    fun theBluetoothRuntimeTripleIsDeclared() {
        // A partial BLE declaration is the classic silent-inert manifest bug: the dialog never asks for
        // the missing half and the capability can never be granted.
        val declared = manifestPermissions()
        for (permission in listOf(
            "android.permission.BLUETOOTH_SCAN",
            "android.permission.BLUETOOTH_CONNECT",
            "android.permission.BLUETOOTH_ADVERTISE",
        )) {
            assertTrue("$permission must be declared (declared=$declared)", declared.contains(permission))
        }
    }
}
