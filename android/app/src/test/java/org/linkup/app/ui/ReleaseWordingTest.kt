package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.signal.ProximityBucket

/**
 * 30f6662a Android release terminology & debug-gating tests (docs/design/terminology.md).
 */
class ReleaseWordingTest {

    private val bannedReleaseTerms = listOf(
        "HLL",
        "HyperLogLog",
        "dBm",
        "Ed25519",
        "LOG-v1",
        "STAGE_UPDATE",
        "URI",
        "UTF-8",
        "BLE",
        "peer",
        "RFC 8032",
        "org_keys",
        "linkup://",
    )

    @Test
    fun allReleaseStringsExcludeBannedEngineeringTerms() {
        val allStrings = listOf(
            ReleaseWording.BLE_ACTIVE,
            ReleaseWording.BLE_PAUSED,
            ReleaseWording.PERMISSIONS_NEEDED,
            ReleaseWording.BLUETOOTH_OFF_PILL,
            ReleaseWording.BLUETOOTH_OFF_WARNING,
            ReleaseWording.BLUETOOTH_OFF_ACTION,
            ReleaseWording.BLUETOOTH_STATUS_ON,
            ReleaseWording.BLUETOOTH_STATUS_OFF,
            ReleaseWording.BLUETOOTH_STATUS_PAUSED,
            ReleaseWording.CONNECTED_DIRECTLY,
            ReleaseWording.SETTINGS_TITLE,
            ReleaseWording.EMPTY_FRIENDS_TITLE,
            ReleaseWording.EMPTY_FRIENDS_DETAIL,
            ReleaseWording.EMPTY_CHATS_HINT,
            ReleaseWording.DELIVERY_RECEIPT_HINT,
            ReleaseWording.SENDING_STATUS,
            ReleaseWording.DELIVERED_STATUS,
            ReleaseWording.TAP_TO_CHAT,
            ReleaseWording.BLUETOOTH_RECOVERY_HINT,
            ReleaseWording.PAIR_SHEET_TITLE,
            ReleaseWording.MY_CODE_SECTION,
            ReleaseWording.COPY_INVITE_LINK,
            ReleaseWording.INVITE_LINK_COPIED,
            ReleaseWording.MY_DISPLAY_NAME,
            ReleaseWording.CHOOSE_SHORTER_NAME,
            ReleaseWording.DISPLAY_NAME_SYNC_NOTE,
            ReleaseWording.ONBOARDING_NAV_TITLE,
            ReleaseWording.ONBOARDING_HEADING,
            ReleaseWording.ONBOARDING_HINT,
            ReleaseWording.ONBOARDING_CONTINUE,
            ReleaseWording.shorterNamePreview("Ana"),
            ReleaseWording.IMPORT_LINK_SECTION,
            ReleaseWording.PASTE_INVITE_HINT,
            ReleaseWording.PASTE_LINK,
            ReleaseWording.IMPORT_LINK,
            ReleaseWording.INVALID_LINK_ERROR,
            ReleaseWording.SCAN_QR_HINT,
            ReleaseWording.SCAN_QR_CAMERA_DENIED,
            ReleaseWording.STAGES_FOOTER,
            ReleaseWording.WAITING_STAGE_UPDATES,
            ReleaseWording.OFFICIAL_BADGE,
            ReleaseWording.OFFICIAL_STAGE_UPDATE,
            ReleaseWording.OFFICIAL_ANNOUNCEMENTS_SUBTITLE,
            ReleaseWording.ANNOUNCEMENTS_CARD_SUBTITLE,
            ReleaseWording.NO_ANNOUNCEMENTS_TITLE,
            ReleaseWording.NO_ANNOUNCEMENTS_DETAIL,
            ReleaseWording.FROM_ORGANIZERS,
            ReleaseWording.ORGANIZER_TOOLBAR_LABEL,
            ReleaseWording.ORGANIZER_KEY_HINT,
            ReleaseWording.INVALID_ORGANIZER_KEY,
            ReleaseWording.ORGANIZER_KEY_NOT_RECOGNIZED,
            ReleaseWording.ANNOUNCEMENT_SENT,
            ReleaseWording.CROWD_UNAVAILABLE,
            ReleaseWording.FGS_TITLE,
            ReleaseWording.FGS_TEXT,
            ReleaseWording.FGS_CHANNEL_NAME,
            ReleaseWording.ANNOUNCEMENT_NOTIF_FOOTER,
            ReleaseWording.NOTIF_EXPLAINER_TITLE,
            ReleaseWording.NOTIF_EXPLAINER_BODY,
            ReleaseWording.friendsNearbyHeader(3),
            ReleaseWording.phonesNearbyHeader(5),
            ReleaseWording.addedFriend("Alice"),
            ReleaseWording.stageUpdateSent("Main Stage"),
            ReleaseWording.queueWait(12),
            ReleaseWording.peopleAround(0),
            ReleaseWording.peopleAround(605),
            ReleaseWording.crowdLabel(2),
            ReleaseWording.proximitySummary(ProximityBucket.IMMEDIATE, 1.2),
            ReleaseWording.proximitySummary(ProximityBucket.NEAR, 5.0),
            ReleaseWording.proximitySummary(ProximityBucket.FAR, 20.0),
            ReleaseWording.deliveredCaption("me \u2192 Bob \u2192 Alice"),
        )

        for (s in allStrings) {
            for (term in bannedReleaseTerms) {
                val matched = if (term.last().isLetterOrDigit()) {
                    Regex("\\b${Regex.escape(term)}\\b", RegexOption.IGNORE_CASE).containsMatchIn(s)
                } else {
                    s.contains(term, ignoreCase = true)
                }
                assertFalse(
                    "Release string '$s' must not contain banned term '$term'",
                    matched,
                )
            }
        }
    }

    /**
     * 547d9d67 COPY-PARITY: the three permission strings the parity checklist flagged as drifting must ship the
     * same words as iOS `PermissionCopy`, which is the reference. Pinned verbatim, so a re-word of any one of them
     * fails here instead of silently re-opening the cross-platform divergence.
     */
    @Test
    fun permissionCopyMatchesTheShippedIosStrings() {
        assertEquals(
            "LinkUp connects directly to nearby phones over Bluetooth so you can find friends, chat, and " +
                "receive official alerts with no cell signal or Wi-Fi.",
            ReleaseWording.BLUETOOTH_EXPLAINER_BODY,
        )
        assertEquals(
            "LinkUp uses the camera only to scan a friend's LinkUp code or an organizer key offline. " +
                "Nothing is recorded or uploaded.",
            ReleaseWording.SCAN_QR_CAMERA_RATIONALE,
        )
        assertEquals("Festival alerts and messages", ReleaseWording.NOTIF_EXPLAINER_TITLE)
        assertEquals(
            "Get notified offline when organizers send an official festival alert or when a friend's message " +
                "arrives.",
            ReleaseWording.NOTIF_EXPLAINER_BODY,
        )
    }

    @Test
    fun wordingHelpersMatchTerminologyDocExactly() {
        assertEquals("Friends nearby (2)", ReleaseWording.friendsNearbyHeader(2))
        assertEquals("Phones nearby (4)", ReleaseWording.phonesNearbyHeader(4))
        assertEquals("Crowd estimate unavailable", ReleaseWording.peopleAround(0))
        assertEquals("About 1,250 people around", ReleaseWording.peopleAround(1250))
        assertEquals("~12 min wait", ReleaseWording.queueWait(12))
        assertEquals("Crowd: Busy", ReleaseWording.crowdLabel(2))
        assertEquals("Crowd: \u2014", ReleaseWording.crowdLabel(null))
        assertEquals("Very close \u00B7 About 1 m", ReleaseWording.proximitySummary(ProximityBucket.IMMEDIATE, 1.1))
        assertEquals("Nearby", ReleaseWording.proximitySummary(ProximityBucket.NEAR, 5.4))
        assertEquals("Far", ReleaseWording.proximitySummary(ProximityBucket.FAR, 19.0))
        assertEquals("\u2713 Delivered", ReleaseWording.deliveredCaption("me \u2192 Alice"))
        assertEquals("\u2713 Delivered \u00B7 via 1 phone", ReleaseWording.deliveredCaption("me \u2192 Bob \u2192 Alice"))
        assertEquals("\u2713 Delivered \u00B7 via 2 phones", ReleaseWording.deliveredCaption("me \u2192 Bob \u2192 Carol \u2192 Alice"))
        assertTrue(ReleaseWording.BLE_ACTIVE.contains("Works offline"))
        assertTrue(ReleaseWording.FGS_TITLE.contains("active offline"))
        assertEquals("No friends added yet", ReleaseWording.EMPTY_FRIENDS_TITLE)
        assertEquals(
            ReleaseWording.INVALID_LINK_ERROR,
            ReleaseWording.stripErrorPrefix("Error: ${ReleaseWording.INVALID_LINK_ERROR}"),
        )
    }

    @Test
    fun radarStatusPillDistinguishesMissingPermissionsFromBluetoothPaused() {
        assertEquals(
            ReleaseWording.RadarPillState.ACTIVE,
            ReleaseWording.radarStatusState(isTransportRunning = true, hasBlePermissions = true),
        )
        assertEquals(
            ReleaseWording.BLE_ACTIVE,
            ReleaseWording.radarStatusText(isTransportRunning = true, hasBlePermissions = true),
        )

        assertEquals(
            ReleaseWording.RadarPillState.PERMISSIONS_NEEDED,
            ReleaseWording.radarStatusState(isTransportRunning = false, hasBlePermissions = false),
        )
        assertEquals(
            ReleaseWording.PERMISSIONS_NEEDED,
            ReleaseWording.radarStatusText(isTransportRunning = false, hasBlePermissions = false),
        )
        assertFalse(
            ReleaseWording.radarStatusText(isTransportRunning = false, hasBlePermissions = false)
                .contains("Bluetooth paused", ignoreCase = true),
        )

        assertEquals(
            ReleaseWording.RadarPillState.BLUETOOTH_PAUSED,
            ReleaseWording.radarStatusState(isTransportRunning = false, hasBlePermissions = true),
        )
        assertEquals(
            ReleaseWording.BLE_PAUSED,
            ReleaseWording.radarStatusText(isTransportRunning = false, hasBlePermissions = true),
        )
    }
}
