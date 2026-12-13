package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ui.ReleaseWording

/**
 * P1 `11a6cd45`: the permission decision matrix (`docs/research/permission-onboarding-audit.md` §3/§5).
 *
 * Four outcomes only — allowed / limited / prompt-once / settings-required — so every screen decides the same
 * way and no feature can invent its own prompt rule (which is how the `QrScanActivity.onResume()` prompt loop
 * and the five-permissions-at-once BLE chip happened).
 */
class OnboardingPermissionPolicyTest {

    private fun input(
        feature: OnboardingFeature = OnboardingFeature.BLUETOOTH,
        granted: Boolean = false,
        askedBefore: Boolean = false,
        canAskAgain: Boolean = false,
        optedOut: Boolean = false,
        restricted: Boolean = false,
    ) = OnboardingPermissionInput(
        feature = feature,
        granted = granted,
        askedBefore = askedBefore,
        canAskAgain = canAskAgain,
        optedOut = optedOut,
        restricted = restricted,
    )

    // MARK: - The four-state matrix

    @Test
    fun grantedIsAlwaysAllowed() {
        assertEquals(
            OnboardingDecision.ALLOWED,
            OnboardingPermissionPolicy.decide(input(granted = true, askedBefore = true, canAskAgain = false)),
        )
        // A grant wins over every other flag: no banner, no Settings shortcut.
        assertEquals(
            OnboardingDecision.ALLOWED,
            OnboardingPermissionPolicy.decide(input(granted = true, optedOut = true, restricted = true)),
        )
        // …and a restriction outranks "Not now" and the ask counters.
        assertEquals(
            OnboardingDecision.RESTRICTED,
            OnboardingPermissionPolicy.decide(
                input(askedBefore = true, canAskAgain = true, optedOut = true, restricted = true),
            ),
        )
    }

    @Test
    fun neverAskedPromptsExactlyOnce() {
        assertEquals(
            OnboardingDecision.PROMPT_ONCE,
            OnboardingPermissionPolicy.decide(input(askedBefore = false, canAskAgain = false)),
        )
    }

    @Test
    fun deniedButStillAskableIsLimitedNotALoop() {
        // One denial, the OS would still show the dialog: we do NOT auto-ask again.
        assertEquals(
            OnboardingDecision.LIMITED,
            OnboardingPermissionPolicy.decide(input(askedBefore = true, canAskAgain = true)),
        )
    }

    @Test
    fun permanentDenialNeedsSettings() {
        // "Don't ask again": the OS will not show the dialog, so the only recovery is App Settings.
        assertEquals(
            OnboardingDecision.SETTINGS_REQUIRED,
            OnboardingPermissionPolicy.decide(input(askedBefore = true, canAskAgain = false)),
        )
    }

    @Test
    fun notNowIsLimitedAndNeverAutoPrompts() {
        assertEquals(
            OnboardingDecision.LIMITED,
            OnboardingPermissionPolicy.decide(input(askedBefore = false, canAskAgain = true, optedOut = true)),
        )
    }

    @Test
    fun restrictedDeviceHasItsOwnStateEvenBeforeAnyAsk() {
        assertEquals(
            OnboardingDecision.RESTRICTED,
            OnboardingPermissionPolicy.decide(input(askedBefore = false, restricted = true)),
        )
    }

    // MARK: - The request rule that kills the prompt loops

    @Test
    fun onlyPromptOnceMayFireTheOsDialogAndOnlyOncePerSession() {
        assertTrue(
            OnboardingPermissionPolicy.shouldRequestNow(OnboardingDecision.PROMPT_ONCE, requestedThisSession = false),
        )
        assertFalse(
            "a second automatic request in the same session is the QrScanActivity bug",
            OnboardingPermissionPolicy.shouldRequestNow(OnboardingDecision.PROMPT_ONCE, requestedThisSession = true),
        )
        assertFalse(
            OnboardingPermissionPolicy.shouldRequestNow(OnboardingDecision.LIMITED, requestedThisSession = false),
        )
        assertFalse(
            OnboardingPermissionPolicy.shouldRequestNow(
                OnboardingDecision.SETTINGS_REQUIRED,
                requestedThisSession = false,
            ),
        )
        assertFalse(
            OnboardingPermissionPolicy.shouldRequestNow(OnboardingDecision.ALLOWED, requestedThisSession = false),
        )
    }

    @Test
    fun limitedNoticeAndSettingsShortcutOnlyWhereTheyBelong() {
        assertFalse(OnboardingPermissionPolicy.showsLimitedNotice(OnboardingDecision.ALLOWED))
        assertFalse(OnboardingPermissionPolicy.showsLimitedNotice(OnboardingDecision.PROMPT_ONCE))
        assertTrue(OnboardingPermissionPolicy.showsLimitedNotice(OnboardingDecision.LIMITED))
        assertTrue(OnboardingPermissionPolicy.showsLimitedNotice(OnboardingDecision.SETTINGS_REQUIRED))
        assertTrue(OnboardingPermissionPolicy.showsLimitedNotice(OnboardingDecision.RESTRICTED))

        assertFalse(OnboardingPermissionPolicy.needsSettingsShortcut(OnboardingDecision.LIMITED))
        // Denied with "don't ask again": App Settings is the real way back.
        assertTrue(OnboardingPermissionPolicy.needsSettingsShortcut(OnboardingDecision.SETTINGS_REQUIRED))
        // Restricted: Settings cannot lift Screen Time / a managed profile / missing hardware, so no route.
        assertFalse(
            "a device restriction must NOT offer a Settings route",
            OnboardingPermissionPolicy.needsSettingsShortcut(OnboardingDecision.RESTRICTED),
        )
        assertFalse(OnboardingPermissionPolicy.allowsRetry(OnboardingDecision.RESTRICTED))
        assertTrue(OnboardingPermissionPolicy.isRestricted(OnboardingDecision.RESTRICTED))
        assertFalse(OnboardingPermissionPolicy.isRestricted(OnboardingDecision.SETTINGS_REQUIRED))
    }

    // MARK: - Per-feature: the matrix is shared, no feature has its own rules

    @Test
    fun everyFeatureUsesTheSameMatrix() {
        for (feature in OnboardingFeature.entries) {
            assertEquals(
                "$feature fresh install",
                OnboardingDecision.PROMPT_ONCE,
                OnboardingPermissionPolicy.decide(input(feature = feature)),
            )
            assertEquals(
                "$feature denied once",
                OnboardingDecision.LIMITED,
                OnboardingPermissionPolicy.decide(input(feature = feature, askedBefore = true, canAskAgain = true)),
            )
            assertEquals(
                "$feature permanently denied",
                OnboardingDecision.SETTINGS_REQUIRED,
                OnboardingPermissionPolicy.decide(input(feature = feature, askedBefore = true, canAskAgain = false)),
            )
            assertEquals(
                "$feature granted",
                OnboardingDecision.ALLOWED,
                OnboardingPermissionPolicy.decide(input(feature = feature, granted = true)),
            )
        }
    }

    @Test
    fun notificationsAreInstallTimeBeforeApi33() {
        // Nothing to ask on API 26-32: the OS owns notifications entirely.
        assertEquals(
            OnboardingDecision.ALLOWED,
            OnboardingPermissionPolicy.notificationDecision(
                sdkInt = 32,
                granted = false,
                askedBefore = false,
                canAskAgain = false,
            ),
        )
        // API 33+: the one just-in-time offer on the Announcements page.
        assertEquals(
            OnboardingDecision.PROMPT_ONCE,
            OnboardingPermissionPolicy.notificationDecision(
                sdkInt = 33,
                granted = false,
                askedBefore = false,
                canAskAgain = true,
            ),
        )
        // Asked once, denied: keep showing the in-app feed, never prompt in a loop.
        assertEquals(
            OnboardingDecision.LIMITED,
            OnboardingPermissionPolicy.notificationDecision(
                sdkInt = 34,
                granted = false,
                askedBefore = true,
                canAskAgain = true,
            ),
        )
        assertEquals(
            OnboardingDecision.SETTINGS_REQUIRED,
            OnboardingPermissionPolicy.notificationDecision(
                sdkInt = 35,
                granted = false,
                askedBefore = true,
                canAskAgain = false,
            ),
        )
    }

    // MARK: - One action per state (device FAIL 49679ac1: "Allow again" + "Open settings" at once)

    @Test
    fun everyStateOffersExactlyOneAction() {
        assertEquals(
            OnboardingPermissionPolicy.PermissionAction.RETRY,
            OnboardingPermissionPolicy.primaryAction(OnboardingDecision.LIMITED),
        )
        assertEquals(
            "permanent denial routes to Settings, and the action says so",
            OnboardingPermissionPolicy.PermissionAction.SETTINGS,
            OnboardingPermissionPolicy.primaryAction(OnboardingDecision.SETTINGS_REQUIRED),
        )
        assertEquals(
            "a device restriction offers no action at all",
            OnboardingPermissionPolicy.PermissionAction.NONE,
            OnboardingPermissionPolicy.primaryAction(OnboardingDecision.RESTRICTED),
        )
        assertEquals(
            OnboardingPermissionPolicy.PermissionAction.NONE,
            OnboardingPermissionPolicy.primaryAction(OnboardingDecision.ALLOWED),
        )
        assertEquals(
            OnboardingPermissionPolicy.PermissionAction.NONE,
            OnboardingPermissionPolicy.primaryAction(OnboardingDecision.PROMPT_ONCE),
        )

        // No state may ask for two actions, and RETRY/SETTINGS are mutually exclusive by construction.
        for (decision in OnboardingDecision.entries) {
            val retry = OnboardingPermissionPolicy.primaryAction(decision) ==
                OnboardingPermissionPolicy.PermissionAction.RETRY
            val settings = OnboardingPermissionPolicy.primaryAction(decision) ==
                OnboardingPermissionPolicy.PermissionAction.SETTINGS
            assertFalse("$decision must not offer retry AND settings", retry && settings)
        }
    }

    @Test
    fun pillLabelFollowsTheSingleAction() {
        // The pill used to promise "Tap to allow" even when the tap opened App Settings.
        assertEquals(
            ReleaseWording.PERMISSIONS_NEEDED,
            ReleaseWording.radarStatusText(false, hasBlePermissions = false),
        )
        assertEquals(
            ReleaseWording.PERMISSIONS_SETTINGS_NEEDED,
            ReleaseWording.radarStatusText(
                isTransportRunning = false,
                hasBlePermissions = false,
                permissionSettingsRequired = true,
            ),
        )
        assertTrue(ReleaseWording.PERMISSIONS_SETTINGS_NEEDED.contains("Open settings"))
        assertFalse(ReleaseWording.PERMISSIONS_SETTINGS_NEEDED.contains("Tap to allow"))
    }

    // MARK: - Restricted copy: exactly the iOS wording, and it must never offer Settings

    @Test
    fun restrictedCopyMatchesIosAndNeverOffersSettings() {
        // Verified iOS copy at edb63fa (`ios/LinkUp/Models/PermissionCopy.swift` -> restrictedHint).
        assertEquals(
            "Bluetooth is blocked on this phone",
            ReleaseWording.restrictedTitle(OnboardingFeature.BLUETOOTH),
        )
        assertEquals(
            "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks bluetooth " +
                "for LinkUp. Nothing in the app can change this; the rest of the app keeps working.",
            ReleaseWording.restrictedBody(OnboardingFeature.BLUETOOTH),
        )
        assertEquals("Camera is blocked on this phone", ReleaseWording.restrictedTitle(OnboardingFeature.CAMERA))
        assertEquals("Location is blocked on this phone", ReleaseWording.restrictedTitle(OnboardingFeature.MAP_LOCATION))
        assertEquals(
            "Notifications is blocked on this phone",
            ReleaseWording.restrictedTitle(OnboardingFeature.NOTIFICATIONS),
        )

        val prefix = "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks "
        val suffix = " for LinkUp. Nothing in the app can change this; the rest of the app keeps working."
        for (feature in OnboardingFeature.entries) {
            val title = ReleaseWording.restrictedTitle(feature)
            val body = ReleaseWording.restrictedBody(feature)
            assertTrue("$feature title shape", title.endsWith(" is blocked on this phone"))
            assertTrue("$feature body prefix", body.startsWith(prefix))
            assertTrue("$feature body suffix", body.endsWith(suffix))
            // The whole point of this state: it must not promise a Settings route.
            assertFalse("$feature title must not mention Settings", title.contains("settings", ignoreCase = true))
            assertFalse("$feature body must not mention Settings", body.contains("settings", ignoreCase = true))
            assertFalse("$feature body must not promise a fix", body.contains("Allow", ignoreCase = true))
        }
    }

    // MARK: - Bluetooth permission sets per API level (audit §1.2 / §4.1.2)

    @Test
    fun api31PlusBleSetHasNoLocationPermission() {
        for (sdk in listOf(31, 32, 33, 34, 35)) {
            val perms = BlePermissions.requiredBlePermissions(sdk).toSet()
            assertTrue("API $sdk must ask BLUETOOTH_SCAN", perms.contains("android.permission.BLUETOOTH_SCAN"))
            assertTrue(perms.contains("android.permission.BLUETOOTH_ADVERTISE"))
            assertTrue(perms.contains("android.permission.BLUETOOTH_CONNECT"))
            assertFalse(
                "API $sdk: BLE needs no Location, and FINE alone is silently ignored by Android 12+",
                perms.contains("android.permission.ACCESS_FINE_LOCATION"),
            )
            assertFalse(perms.contains("android.permission.ACCESS_COARSE_LOCATION"))
            assertFalse(
                "POST_NOTIFICATIONS stays out of the core BLE set (no denial loop)",
                perms.contains("android.permission.POST_NOTIFICATIONS"),
            )
        }
    }

    @Test
    fun api26To30BleSetAsksLocationTogetherWithCoarse() {
        for (sdk in listOf(26, 28, 29, 30)) {
            val perms = BlePermissions.requiredBlePermissions(sdk).toSet()
            assertTrue("API $sdk: scan results are gated on Location", perms.contains("android.permission.ACCESS_FINE_LOCATION"))
            assertTrue(
                "API $sdk: FINE must be requested together with COARSE",
                perms.contains("android.permission.ACCESS_COARSE_LOCATION"),
            )
            assertFalse(perms.contains("android.permission.BLUETOOTH_SCAN"))
        }
    }

    @Test
    fun optionalNotificationsAreOnlyAddedOnApi33Plus() {
        assertFalse(BlePermissions.requiredPermissions(32).contains("android.permission.POST_NOTIFICATIONS"))
        assertTrue(BlePermissions.requiredPermissions(33).contains("android.permission.POST_NOTIFICATIONS"))
    }

    // MARK: - Limited Read-Only Mode content (audit §3, "Limited-Mode Behavior")

    @Test
    fun theDecisionDistinguishesRetryFromSettings() {
        // The UI contract used by MainActivity's banner: LIMITED keeps an explicit "Allow again" retry, while
        // SETTINGS_REQUIRED hides it (the OS refused to show the dialog) and shows App Settings instead.
        val retryAvailable = { d: OnboardingDecision -> !OnboardingPermissionPolicy.needsSettingsShortcut(d) }
        assertTrue(retryAvailable(OnboardingDecision.LIMITED))
        assertFalse(retryAvailable(OnboardingDecision.SETTINGS_REQUIRED))
    }
}
