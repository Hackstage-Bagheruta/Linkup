package org.linkup.app.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.protocol.Bytes8
import org.linkup.app.signal.ProximityBucket
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * PARITY `d3f30d7b` — TalkBack coverage for the Radar canvas and the icon-only controls.
 *
 * Two layers, matching how the spec splits the acceptance:
 * - the **label table** (pure, `AccessibilityLabels` + `ReleaseWording`): every icon-only/glyph-only control
 *   maps to a plain-language label that matches the iOS source labels, and no label can be blank or leak an id;
 * - the **virtual tree** (Robolectric, real `RadarCanvasView`): a fixed set of [PeerSnapshot]s must produce one
 *   accessibility node per plotted friend, with "<name>, <distance>" text, the "Show card" hint, a working
 *   `ACTION_CLICK` (same handler as a finger tap) and an order that does not depend on the draw order.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RadarAccessibilityTest {

    // MARK: - Fixtures

    private fun peer(
        name: String,
        idHex: String,
        proximity: ProximityBucket = ProximityBucket.NEAR,
        distanceM: Double = 8.0,
        bearing: Double? = 90.0,
        reliable: Boolean = true,
        paired: Boolean = true,
    ) = PeerSnapshot(
        userId = Bytes8.fromHex(idHex),
        displayName = name,
        latestAddress = "AA:BB:CC:DD:EE:${idHex.takeLast(2)}",
        lastRssi = -70,
        filteredRssiDbm = -70.0,
        distanceM = distanceM,
        proximity = proximity,
        bearingDeg = bearing,
        directionReliable = reliable,
        lastSeenMs = 1_000L,
        isPaired = paired,
    )

    private fun radarView(width: Int = 600, height: Int = 600): RadarCanvasView {
        val view = RadarCanvasView(RuntimeEnvironment.getApplication())
        view.measure(
            View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY),
        )
        view.layout(0, 0, width, height)
        return view
    }

    private fun draw(view: RadarCanvasView) {
        val bitmap = Bitmap.createBitmap(view.width.coerceAtLeast(1), view.height.coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        view.draw(Canvas(bitmap))
        // Publish happens at the end of onDraw; run the posted event so no queued runnable leaks into the next test.
        org.robolectric.shadows.ShadowLooper.runUiThreadTasksIncludingDelayedTasks()
    }

    // MARK: - (a) the icon-only label table (acceptance 1 + 5a)

    @Test
    fun iconOnlyControlsHavePlainLanguageLabels() {
        // Radar toolbar (iOS RadarView.swift:35/:45 -> the spec's Android wording).
        assertEquals("Scan QR", ReleaseWording.A11Y_SCAN_QR)
        // The radar capsule reuses the settings-sheet title, so the two can never drift apart.
        assertEquals("Settings", ReleaseWording.SETTINGS_TITLE)
        // Conversation header/composer glyphs ("‹", "⋯", "↑").
        assertEquals("Back", ReleaseWording.A11Y_BACK)
        assertEquals("More", ReleaseWording.A11Y_MORE)
        assertEquals("Send message", ReleaseWording.A11Y_SEND_MESSAGE)
        // Map report pill (iOS FestivalMapView.swift:195).
        assertEquals("Report an issue", ReleaseWording.A11Y_REPORT_ISSUE)
        assertEquals("Report an issue at your current position", ReleaseWording.A11Y_REPORT_ISSUE_HINT)
        // Radar compass chip (iOS RadarView.swift:310-315).
        assertEquals("Radar orientation: Heading up", ReleaseWording.a11yOrientation(true))
        assertEquals("Radar orientation: North up", ReleaseWording.a11yOrientation(false))
        assertEquals("Switch between Heading up and North up", ReleaseWording.A11Y_ORIENTATION_HINT)

        // Nothing in the table may be blank, and no label may leak a hex id or a dBm reading.
        val labels = listOf(
            ReleaseWording.A11Y_SCAN_QR,
            ReleaseWording.SETTINGS_TITLE,
            ReleaseWording.A11Y_MAP_SUMMARY,
            ReleaseWording.A11Y_LIMITED_MODE_HINT,
            ReleaseWording.A11Y_RADAR_SUMMARY,
            ReleaseWording.A11Y_BACK,
            ReleaseWording.A11Y_MORE,
            ReleaseWording.A11Y_SEND_MESSAGE,
            ReleaseWording.A11Y_REPORT_ISSUE,
            ReleaseWording.A11Y_REPORT_ISSUE_HINT,
            ReleaseWording.a11yOrientation(true),
            ReleaseWording.a11yOrientation(false),
            ReleaseWording.A11Y_ORIENTATION_HINT,
            ReleaseWording.A11Y_FRIEND_HINT,
        )
        for (label in labels) {
            assertTrue("label must not be blank", label.isNotBlank())
            assertFalse("label must not leak a dBm reading: $label", label.contains("dBm", ignoreCase = true))
            assertFalse(
                "label must not leak a hex id: $label",
                Regex("[0-9a-fA-F]{8,}").containsMatchIn(label),
            )
        }
    }

    @Test
    fun crowdChipLabelMatchesIos() {
        // iOS RadarView.swift:125 -> "Crowd <place>: <label>, <level> of 4[ · from organizers]".
        assertEquals(
            "Crowd at Main Stage: Crowded, 3 of 4",
            ReleaseWording.a11yCrowdChip("at Main Stage", "Crowded", 3, fromOrganizers = false),
        )
        assertEquals(
            "Crowd near you: Quiet, 1 of 4 \u00B7 from organizers",
            ReleaseWording.a11yCrowdChip("near you", "Quiet", 1, fromOrganizers = true),
        )
    }

    @Test
    fun friendDotLabelMatchesIos() {
        // The distance word is the same CAL-2 release label the pill draws ("Nearby", "Very close · About 1 m"),
        // never a dBm value and never a false metre precision outside "Very close".
        assertEquals("Rares, Nearby", ReleaseWording.a11yFriendDot("Rares", "Nearby", directionUnknown = false))
        assertEquals(
            "Rares, Nearby, direction unknown",
            ReleaseWording.a11yFriendDot("Rares", "Nearby", directionUnknown = true),
        )
        assertEquals("Show card", ReleaseWording.A11Y_FRIEND_HINT)
    }

    @Test
    fun mapPinLabelsMatchIos() {
        // iOS FestivalMapView.swift:768 -> "Report: <category>, <n> confirmed[, Confirmed]".
        assertEquals(
            "Report: Fire / smoke, ~3/10 confirmed",
            ReleaseWording.a11yReportPin("Fire / smoke", "~3/10", confirmed = false),
        )
        assertEquals(
            "Report: Fire / smoke, 5/10 confirmed, Confirmed",
            ReleaseWording.a11yReportPin("Fire / smoke", "5/10", confirmed = true),
        )
        // iOS FestivalMapView.swift:684 -> "Meeting point: <title>"; no title must not read an id.
        assertEquals("Meeting point", ReleaseWording.a11yMeetingPoint(""))
        assertEquals("Meeting point: Main Stage", ReleaseWording.a11yMeetingPoint("Main Stage"))
    }

    @Test
    fun announcementLiveRegionOnlyForPriorityTwo() {
        // iOS posts priority-2 announcements as a banner; lower priorities stay silent for TalkBack.
        assertEquals("Fire alarm. Leave by the north exit", ReleaseWording.a11yAnnouncement(2, "Fire alarm", "Leave by the north exit"))
        assertEquals("Fire alarm", ReleaseWording.a11yAnnouncement(2, "Fire alarm", ""))
        assertEquals(null, ReleaseWording.a11yAnnouncement(1, "Water refill", "near stage 2"))
        assertEquals("Announcements, 3 unread", ReleaseWording.a11yAnnouncementsEntry(3))
        assertEquals("Announcements", ReleaseWording.a11yAnnouncementsEntry(0))
    }

    // MARK: - (b) the Radar virtual tree (acceptance 2 + 5b)

    @Test
    fun radarExposesOneNodePerPlottedFriend() {
        val view = radarView()
        view.updateRadar(
            headingDeg = 0.0,
            pairedFriends = listOf(
                peer("Rares", "b2b2b2b2b2b2b2b2"),
                peer("Ania", "a1a1a1a1a1a1a1a1", bearing = 200.0),
                // No reliable bearing: still plotted on its distance ring, still reachable by TalkBack.
                peer("Calin", "c3c3c3c3c3c3c3c3", bearing = null, reliable = false),
            ),
            headingAccuracy = 1,
            headingUp = true,
        )
        draw(view)

        val provider = view.accessibilityNodeProvider
        assertNotNull("the canvas must expose a virtual tree", provider)
        val host = provider!!.createAccessibilityNodeInfo(View.NO_ID)!!
        assertEquals("friend radar container node", 3, host.childCount)

        val texts = (0 until host.childCount).map { idx ->
            provider.createAccessibilityNodeInfo(idx)!!.text.toString()
        }
        // One node per friend, "<name>, <distance>", independent of the draw order.
        assertEquals(listOf("Ania, Nearby", "Calin, Nearby, direction unknown", "Rares, Nearby"), texts)

        // Labels never carry a protocol identifier.
        for (text in texts) {
            assertFalse("friend node must not leak an id: $text", Regex("[0-9a-fA-F]{8,}").containsMatchIn(text))
        }
        assertTrue(
            "the container summarises the count",
            host.contentDescription?.contains("3 friends") == true,
        )
    }

    @Test
    fun friendNodeHasHintAndClickOpensTheCard() {
        val view = radarView()
        var tapped: PeerSnapshot? = null
        view.onPeerTap = { tapped = it }
        view.updateRadar(
            headingDeg = 0.0,
            pairedFriends = listOf(peer("Rares", "b2b2b2b2b2b2b2b2")),
            headingAccuracy = 1,
            headingUp = true,
        )
        draw(view)

        val provider = view.accessibilityNodeProvider!!
        val node = provider.createAccessibilityNodeInfo(0)!!
        assertEquals("Rares, Nearby", node.text.toString())
        assertEquals("Show card", node.hintText?.toString())
        assertTrue(node.isClickable)

        // TalkBack "double-tap to activate" must do what a finger tap on the dot does.
        assertTrue(provider.performAction(0, AccessibilityNodeInfo.ACTION_CLICK, null))
        assertEquals("Rares", tapped?.displayName)
    }

    @Test
    fun noFriendsMeansNoNodesAndAnHonestSummary() {
        val view = radarView()
        view.updateRadar(headingDeg = 0.0, pairedFriends = emptyList(), headingAccuracy = 1, headingUp = true)
        draw(view)
        val provider = view.accessibilityNodeProvider!!
        val host = provider.createAccessibilityNodeInfo(View.NO_ID)!!
        assertEquals(0, host.childCount)
        assertEquals("Friend radar. No friends nearby yet.", host.contentDescription?.toString())
    }

    @Test
    fun unknownIndexDoesNotCrashTheProvider() {
        val view = radarView()
        view.updateRadar(
            headingDeg = 0.0,
            pairedFriends = listOf(peer("Rares", "b2b2b2b2b2b2b2b2")),
            headingAccuracy = 1,
            headingUp = true,
        )
        draw(view)
        val provider = view.accessibilityNodeProvider!!
        assertEquals(null, provider.createAccessibilityNodeInfo(7))
        assertFalse(provider.performAction(7, AccessibilityNodeInfo.ACTION_CLICK, null))
    }
}
