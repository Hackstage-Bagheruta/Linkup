package org.linkup.app.widget

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ui.ReleaseWording
import org.linkup.app.ui.theme.CrowdScale

/**
 * PARITY `7ba130d0`: the state → content rules of the attendee widget, mirroring
 * `ios/LinkUpWidget/LinkUpWidget.swift:39-207`. Pure JVM: no Robolectric, no `RemoteViews`.
 *
 * Covered: 0 / 1 / 2+ stages, both fixed empty states (verbatim), queue + crowd + people range,
 * the CROWD-COLORS index mapping, and the JSON snapshot reader.
 */
class WidgetSummaryTest {

    private fun row(
        stage: String = "Main Stage",
        act: String = "Signal Coast",
        queueMin: Int? = 12,
        crowd: Int? = 3,
        people: String? = null,
    ) = WidgetStageRow(stage = stage, act = act, queueMin = queueMin, crowdLevel = crowd, peopleRange = people)

    // ---- empty states: the two strings the spec pins verbatim -------------------------------

    @Test
    fun `medium with no stages shows the iOS empty state verbatim`() {
        val content = WidgetContentMapper.medium(emptyList(), peopleRange = null)
        assertEquals("No stage updates yet. Open LinkUp to get them \u2013 no signal needed.", content.message)
        assertEquals(WidgetContentMapper.NO_UPDATES, content.message)
        assertTrue(content.rows.isEmpty())
        assertEquals("LinkUp Stages", content.title)
    }

    @Test
    fun `small with no stages shows the waiting state verbatim`() {
        val content = WidgetContentMapper.small(emptyList(), peopleRange = null)
        assertEquals("Waiting for stage updates", content.message)
        assertEquals(WidgetContentMapper.WAITING, content.message)
        assertTrue(content.rows.isEmpty())
        assertEquals("LinkUp", content.title)
    }

    @Test
    fun `the two empty states are different strings and carry no signal wording`() {
        assertTrue(WidgetContentMapper.WAITING != WidgetContentMapper.NO_UPDATES)
        assertTrue(WidgetContentMapper.NO_UPDATES.endsWith(" \u2013 no signal needed."))
        assertTrue(WidgetContentMapper.NO_UPDATES.contains("Open LinkUp"))
    }

    // ---- 0 / 1 / 2+ rows --------------------------------------------------------------------

    @Test
    fun `small renders only the primary stage`() {
        val content = WidgetContentMapper.small(
            listOf(row(), row(stage = "Garden Stage", act = "Night Bloom")),
            peopleRange = "About 25\u201399 people around",
        )
        assertEquals(1, content.rows.size)
        assertEquals("Main Stage", content.rows[0].stage)
        assertEquals("Signal Coast", content.rows[0].act)
        assertNull("small has a row, so no empty message", content.message)
        assertEquals("About 25\u201399 people around", content.peopleRange)
    }

    @Test
    fun `medium renders up to two stages and drops the third`() {
        val stages = listOf(
            row(stage = "Main Stage"),
            row(stage = "Garden Stage", act = "Night Bloom", queueMin = 3, crowd = 1),
            row(stage = "Beach Stage", act = "Third Act", queueMin = 40, crowd = 4),
        )
        val content = WidgetContentMapper.medium(stages, peopleRange = null)
        assertEquals(WidgetContentMapper.MAX_MEDIUM_ROWS, content.rows.size)
        assertEquals(listOf("Main Stage", "Garden Stage"), content.rows.map { it.stage })
        assertNull(content.message)
    }

    @Test
    fun `one stage is not an empty state`() {
        val content = WidgetContentMapper.medium(listOf(row()), peopleRange = null)
        assertEquals(1, content.rows.size)
        assertNull(content.message)
    }

    // ---- wording + palette through the shared helpers ---------------------------------------

    @Test
    fun `queue wait is formatted through ReleaseWording`() {
        val r = row(queueMin = 12)
        assertEquals(ReleaseWording.queueWait(12), r.queueText)
        assertEquals("~12 min wait", r.queueText)
        assertEquals(ReleaseWording.queueWait(0), row(queueMin = 0).queueText)
        assertNull("no queue published -> nothing rendered", row(queueMin = null).queueText)
    }

    @Test
    fun `crowd label and colour come from the CROWD-COLORS scale`() {
        assertEquals("Quiet", row(crowd = 0).crowdLabel)
        assertEquals("Easy", row(crowd = 1).crowdLabel)
        assertEquals("Busy", row(crowd = 2).crowdLabel)
        assertEquals("Crowded", row(crowd = 3).crowdLabel)
        assertEquals("Packed", row(crowd = 4).crowdLabel)
        for (level in 0..4) {
            assertEquals(CrowdScale.colorForLevel(level), row(crowd = level).crowdColor)
            assertEquals(CrowdScale.clampedLevel(level), row(crowd = level).litDots)
        }
        assertEquals("out-of-range level is clamped like iOS", "Packed", row(crowd = 9).crowdLabel)
        assertEquals(4, row(crowd = 9).litDots)
        assertNull("no organizer level -> no colour, no dots", row(crowd = null).crowdColor)
        assertEquals(0, row(crowd = null).litDots)
    }

    @Test
    fun `queue colour follows the shared ramp thresholds`() {
        assertEquals(CrowdScale.GREEN, row(queueMin = 4).queueColor)
        assertEquals(CrowdScale.YELLOW, row(queueMin = 5).queueColor)
        assertEquals(CrowdScale.YELLOW, row(queueMin = 14).queueColor)
        assertEquals(CrowdScale.ORANGE, row(queueMin = 15).queueColor)
        assertEquals(CrowdScale.ORANGE, row(queueMin = 29).queueColor)
        assertEquals(CrowdScale.RED, row(queueMin = 30).queueColor)
    }

    @Test
    fun `people range hides the no-estimate dash and is looked up across rows`() {
        assertNull(ReleaseWording.widgetPeopleRange(null))
        assertNull(ReleaseWording.widgetPeopleRange(""))
        assertNull(ReleaseWording.widgetPeopleRange("  "))
        assertNull(ReleaseWording.widgetPeopleRange("\u2014"))
        assertEquals("About 120 people around", ReleaseWording.widgetPeopleRange("About 120 people around"))

        val stages = listOf(row(stage = "A", people = null), row(stage = "B", people = "About 120 people around"))
        assertEquals("About 120 people around", WidgetContentMapper.peopleRangeOf(stages))
        assertEquals("About 120 people around", WidgetContentMapper.medium(stages, WidgetContentMapper.peopleRangeOf(stages)).peopleRange)
    }

    // ---- snapshot reader (StageWidgetStore.toWidgetSummaryJson) ------------------------------

    @Test
    fun `parseStages reads the persisted StageWidgetStore snapshot`() {
        val json = """
            {"stages":[
              {"stage":"Main Stage","act":"Signal Coast","queue_min":12,"crowd":3,
               "hll_count":42,"hll_level":"MEDIUM","people_range":"About 120 people around"},
              {"stage":"Garden Stage","act":"Night Bloom","queue_min":3,"crowd":1,
               "hll_count":2,"hll_level":"LOW","people_range":"\u2014"}
            ]}
        """.trimIndent()
        val stages = WidgetContentMapper.parseStages(json)
        assertEquals(2, stages.size)
        assertEquals("Main Stage", stages[0].stage)
        assertEquals(12, stages[0].queueMin)
        assertEquals(3, stages[0].crowdLevel)
        assertEquals("About 120 people around", stages[0].peopleRange)
        assertEquals("Garden Stage", stages[1].stage)
        assertEquals("About 120 people around", WidgetContentMapper.peopleRangeOf(stages))
    }

    @Test
    fun `parseStages tolerates missing optional keys, blank json and junk`() {
        assertTrue(WidgetContentMapper.parseStages(null).isEmpty())
        assertTrue(WidgetContentMapper.parseStages("").isEmpty())
        assertTrue(WidgetContentMapper.parseStages("not json").isEmpty())
        assertTrue(WidgetContentMapper.parseStages("{\"other\":1}").isEmpty())

        val stages = WidgetContentMapper.parseStages(
            "{\"stages\":[{\"stage\":\"Main Stage\",\"act\":\"Act Only\"},{\"act\":\"nameless\"}]}",
        )
        assertEquals(1, stages.size)
        assertEquals("Act Only", stages[0].act)
        assertNull(stages[0].queueMin)
        assertNull(stages[0].crowdLevel)
        assertNull(stages[0].peopleRange)
        assertNull(WidgetContentMapper.peopleRangeOf(stages))
    }

    // ---- accessibility description ----------------------------------------------------------

    @Test
    fun `content description matches the visible text and includes the empty state`() {
        val filled = WidgetContentMapper.medium(
            listOf(row(stage = "Main Stage", act = "Signal Coast", queueMin = 12, crowd = 3)),
            peopleRange = "About 120 people around",
        )
        val text = WidgetContentMapper.contentDescription(filled)
        assertTrue(text.contains("LinkUp Stages"))
        assertFalse(text.contains("About 120 people around"))
        assertTrue(text.contains("Main Stage: Signal Coast"))
        assertTrue(text.contains("~12 min wait"))
        assertFalse(text.contains("Crowded"))

        val empty = WidgetContentMapper.medium(emptyList(), null)
        assertEquals("LinkUp Stages. ${WidgetContentMapper.NO_UPDATES}", WidgetContentMapper.contentDescription(empty))
    }
}
