package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`) item 3: exact counts and resolved states render differently from
 * the offline approximation.
 *
 * LOW-6 §4.5: counts learned over BLE are a subset (each phone sees some votes) so they show "~N";
 * counts from the server («GET /device/v1/reports/active») are exact and must render without "~".
 * Nothing about categories, thresholds, TTLs or the BLE path changes here — the server view is
 * merged on top of the same [ReportStore].
 */
class ReportStoreServerViewTest {

    private val reportId = "a1b2c3d4e5f60718"
    private val now = 1_797_100_000L

    private fun serverItem(
        yes: Int,
        no: Int = 0,
        status: String = "active",
        createdAt: Long = now,
    ) = ServerReportItem(
        reportId = reportId,
        category = ReportCategory.OVERCROWDING.code,
        lat = "43.965850",
        lon = "28.643050",
        createdAt = createdAt,
        expiresAt = createdAt + ReportCategory.OVERCROWDING.ttlSec,
        yes = yes,
        no = no,
        status = status,
    )

    private fun bleReport(): DecodedReportEvent.Report = DecodedReportEvent.Report(
        msgId = reportId,
        createdAt = now,
        ttlSec = ReportCategory.OVERCROWDING.ttlSec,
        srcId = "0102030405060708",
        hopCount = 0,
        category = ReportCategory.OVERCROWDING,
        latE6 = 43_965_850,
        lonE6 = 28_643_050,
    )

    @Test
    fun offlineCountsKeepTheApproximation() {
        val store = ReportStore()
        store.apply(bleReport())
        val snap = store.snapshot(reportId, now)!!
        assertFalse(snap.isServerExact)
        // 0 confirmations locally, and the UI must say "~".
        assertTrue(snap.countLabel().startsWith("~"))
        assertEquals("~0/${ReportCategory.OVERCROWDING.threshold}", snap.countLabel())
        assertFalse(store.isServerExact(reportId))
    }

    @Test
    fun serverCountsAreExactAndLoseTheTilde() {
        val store = ReportStore()
        store.apply(bleReport())
        assertEquals(1, store.applyServerReports(listOf(serverItem(yes = 6))))

        val snap = store.snapshot(reportId, now)!!
        assertTrue(snap.isServerExact)
        assertEquals(6, snap.yes)
        assertEquals("6/${ReportCategory.OVERCROWDING.threshold}", snap.countLabel())
        assertFalse("exact counts never carry the tilde", snap.countLabel().startsWith("~"))
        assertTrue(store.isServerExact(reportId))
    }

    @Test
    fun resolvedStateFromTheServerRendersAsResolvedAndLeavesTheMap() {
        val store = ReportStore()
        store.apply(bleReport())
        assertTrue(store.visibleReports(now).any { it.id == reportId })

        store.applyServerReports(listOf(serverItem(yes = 12, status = "resolved")))

        val snap = store.snapshot(reportId, now)!!
        assertEquals(ReportStatus.RESOLVED, snap.status)
        assertEquals("Resolved", snap.statusBadgeText())
        // §4.5: resolved reports disappear from the map list.
        assertTrue(store.visibleReports(now).none { it.id == reportId })
    }

    @Test
    fun serverEscalationShowsTheConfirmedBadgeWithExactCounts() {
        val store = ReportStore()
        store.apply(bleReport())
        store.applyServerReports(listOf(serverItem(yes = 10, status = "escalated")))
        val snap = store.snapshot(reportId, now)!!
        assertEquals(ReportStatus.ESCALATED, snap.status)
        assertEquals("Confirmed \u00B7 10/${ReportCategory.OVERCROWDING.threshold}", snap.statusBadgeText())
        assertTrue(store.visibleReports(now).any { it.id == reportId })
    }

    @Test
    fun aReportKnownOnlyToTheServerAppearsWithExactCountsAndNoIdentity() {
        val store = ReportStore()
        assertEquals(1, store.applyServerReports(listOf(serverItem(yes = 3, status = "active"))))
        val snap = store.snapshot(reportId, now)!!
        assertEquals(3, snap.yes)
        assertTrue(snap.isServerExact)
        // The server never exposes a reporter identity on this path.
        assertEquals("", snap.reporterSrcId)
        assertTrue(store.visibleReports(now).any { it.id == reportId })
    }

    @Test
    fun malformedServerRowsAreIgnoredAndNeverCrash() {
        val store = ReportStore()
        val junk = listOf(
            serverItem(yes = 1).copy(reportId = "too-short"),
            serverItem(yes = 1).copy(category = 99),
            serverItem(yes = 1).copy(lat = "not-a-number"),
            serverItem(yes = 1).copy(lon = ""),
            serverItem(yes = 1).copy(createdAt = 0L),
        )
        assertEquals(0, store.applyServerReports(junk))
        assertNull(store.snapshot(reportId, now))
    }

    @Test
    fun forgettingTheServerViewReturnsToTheOfflineApproximation() {
        val store = ReportStore()
        store.apply(bleReport())
        store.applyServerReports(listOf(serverItem(yes = 6)))
        assertTrue(store.snapshot(reportId, now)!!.isServerExact)

        store.forgetServerViews()
        val snap = store.snapshot(reportId, now)!!
        assertFalse(snap.isServerExact)
        assertTrue(snap.countLabel().startsWith("~"))
    }
}
