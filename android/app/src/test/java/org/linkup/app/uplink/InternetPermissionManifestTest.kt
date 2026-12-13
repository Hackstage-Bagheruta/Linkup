package org.linkup.app.uplink

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * ANDROID-INTERNET (`817c5db3`): pins the explicit `android.permission.INTERNET` declaration in
 * `src/main/AndroidManifest.xml` (and verifies merged manifests when generated) so opt-in HTTPS
 * uplink (`/crowd`, `/heatmap`, `/loc`) never relies implicitly on MapLibre's manifest merger.
 */
class InternetPermissionManifestTest {

    private fun findManifest(relativePaths: List<String>): File? =
        relativePaths.map(::File).firstOrNull { it.exists() }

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

    @Test
    fun sourceManifestExplicitlyDeclaresInternetPermission() {
        val sourceManifest = findManifest(
            listOf(
                "src/main/AndroidManifest.xml",
                "app/src/main/AndroidManifest.xml",
                "android/app/src/main/AndroidManifest.xml",
            )
        )
        assertTrue(
            "Could not locate src/main/AndroidManifest.xml from ${File(".").absolutePath}",
            sourceManifest != null,
        )
        val perms = declaredPermissions(sourceManifest!!)
        assertTrue(
            "src/main/AndroidManifest.xml must explicitly declare android.permission.INTERNET (817c5db3); found=$perms",
            perms.contains("android.permission.INTERNET"),
        )
    }

    @Test
    fun mergedManifestsContainInternetPermissionWhenBuilt() {
        val mergedDebug = findManifest(
            listOf(
                "build/intermediates/merged_manifest/debug/processDebugMainManifest/AndroidManifest.xml",
                "app/build/intermediates/merged_manifest/debug/processDebugMainManifest/AndroidManifest.xml",
            )
        )
        if (mergedDebug != null) {
            val perms = declaredPermissions(mergedDebug)
            assertTrue(
                "Merged debug manifest must contain android.permission.INTERNET",
                perms.contains("android.permission.INTERNET"),
            )
        }
        val mergedRelease = findManifest(
            listOf(
                "build/intermediates/merged_manifest/release/processReleaseMainManifest/AndroidManifest.xml",
                "app/build/intermediates/merged_manifest/release/processReleaseMainManifest/AndroidManifest.xml",
            )
        )
        if (mergedRelease != null) {
            val perms = declaredPermissions(mergedRelease)
            assertTrue(
                "Merged release manifest must contain android.permission.INTERNET",
                perms.contains("android.permission.INTERNET"),
            )
        }
    }
}
