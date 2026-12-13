package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.OnboardingFeature
import java.io.File

/**
 * ANDROID-RESTRICTED-COPY (`4be288d6`).
 *
 * PHONE-QA could not find the string "Nothing in the app can change this" in the Android sources even though
 * `74437ea` added the iOS copy verified at `edb63fa`. Investigation of the merged tree:
 *
 * - the string **does** ship, at `android/app/src/main/java/org/linkup/app/ui/ReleaseWording.kt`
 *   (`restrictedBody`), **composed from fragments**: `"... blocks " + feature.lowercase() +
 *   " for LinkUp. Nothing in the app can change this; " + "the rest of the app keeps working."`;
 * - so a single-phrase grep over the sources misses it, which is exactly why the parity claim was an assumption.
 *
 * This test removes the assumption two ways:
 * 1. it pins the **fully reconstructed** sentence, character for character, for every feature;
 * 2. it reads the iOS source of truth (`ios/LinkUp/Models/PermissionCopy.swift`, `restrictedHint`) straight out of
 *    the repo, substitutes the feature the same way Swift does (`\(feature.lowercased())`) and compares.
 */
class RestrictedCopyParityTest {

    /** The body fragments, kept next to the test so a change in ReleaseWording is a test failure. */
    private val expectedPrefix =
        "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks "
    private val expectedSuffix =
        " for LinkUp. Nothing in the app can change this; the rest of the app keeps working."

    private val featureNames = mapOf(
        OnboardingFeature.BLUETOOTH to "Bluetooth",
        OnboardingFeature.CAMERA to "Camera",
        OnboardingFeature.MAP_LOCATION to "Location",
        OnboardingFeature.NOTIFICATIONS to "Notifications",
    )

    // MARK: - 1. The reconstructed sentence is pinned, per feature

    @Test
    fun everyFeatureComposesTheFullVerbatimSentence() {
        for ((feature, name) in featureNames) {
            val body = ReleaseWording.restrictedBody(feature)
            assertEquals(name, ReleaseWording.restrictedFeatureName(feature))
            assertEquals("$name is blocked on this phone", ReleaseWording.restrictedTitle(feature))
            // Whole sentence, in one comparison: no grep can miss it after this.
            assertEquals(
                expectedPrefix + name.lowercase() + expectedSuffix,
                body,
            )
            // The phrase PHONE-QA searched for is really in the shipped string.
            assertTrue(
                "the shipped body must contain the exact phrase: $body",
                body.contains("Nothing in the app can change this; the rest of the app keeps working."),
            )
        }
    }

    @Test
    fun theSentenceIsExactlyTheOneAndroidShips() {
        // Literal, grep-able, single-string equality for the only feature the device exercised (Bluetooth).
        assertEquals(
            "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks bluetooth " +
                "for LinkUp. Nothing in the app can change this; the rest of the app keeps working.",
            ReleaseWording.restrictedBody(OnboardingFeature.BLUETOOTH),
        )
        assertEquals(
            "Bluetooth is blocked on this phone",
            ReleaseWording.restrictedTitle(OnboardingFeature.BLUETOOTH),
        )
        // And it never points at a route that cannot work (Settings cannot lift a restriction).
        assertFalse(ReleaseWording.restrictedBody(OnboardingFeature.BLUETOOTH).contains("Settings"))
        assertFalse(ReleaseWording.restrictedTitle(OnboardingFeature.BLUETOOTH).contains("Settings"))
    }

    // MARK: - 2. Parity against the iOS source of truth, read from the repo

    @Test
    fun androidCopyMatchesTheIosPermissionCopySource() {
        val swift = swiftRestrictedHint()
        for ((feature, name) in featureNames) {
            // Swift: Hint(title: "\(feature) is blocked on this phone",
            //             body: "A device restriction (...) blocks \(feature.lowercased()) for LinkUp. ...")
            val expectedTitle = swift.title.replace(SWIFT_FEATURE_TOKEN, name)
            val expectedBody = swift.body.replace(SWIFT_FEATURE_LOWER_TOKEN, name.lowercase())
            assertFalse(
                "the iOS template must still carry the feature tokens (got: ${swift.body})",
                expectedBody == swift.body,
            )
            assertEquals("title parity for $name", expectedTitle, ReleaseWording.restrictedTitle(feature))
            assertEquals("body parity for $name", expectedBody, ReleaseWording.restrictedBody(feature))
        }
    }

    private data class SwiftHint(val title: String, val body: String)

    /**
     * Reads `restrictedHint` out of the iOS model and returns its two string templates. Fails loudly (rather than
     * silently passing) if the file or the markers move, so the parity check cannot rot into a no-op.
     */
    private fun swiftRestrictedHint(): SwiftHint {
        val candidates = listOf(
            File("../../ios/LinkUp/Models/PermissionCopy.swift"),
            File("../ios/LinkUp/Models/PermissionCopy.swift"),
            File("ios/LinkUp/Models/PermissionCopy.swift"),
        )
        val file = candidates.firstOrNull { it.isFile }
            ?: throw AssertionError(
                "iOS source of truth not found; looked in: " +
                    candidates.joinToString { it.absolutePath },
            )
        val text = file.readText()
        val block = text.substringAfter("static func restrictedHint(for kind: PermissionKind) -> Hint {")
            .substringBefore("\n    }")
        val title = block.substringAfter("title: \"", missingDelimiterValue = "")
            .substringBefore("\",")
        val body = block.substringAfter("body: \"", missingDelimiterValue = "")
            .substringBefore("\")")
        assertTrue("could not parse the iOS title template", title.contains("is blocked on this phone"))
        assertTrue("could not parse the iOS body template", body.contains("device restriction"))
        return SwiftHint(title = title, body = body)
    }

    private companion object {
        /** Interpolation as it appears in the Swift source. */
        const val SWIFT_FEATURE_TOKEN = "\\(feature)"
        const val SWIFT_FEATURE_LOWER_TOKEN = "\\(feature.lowercased())"
    }
}
