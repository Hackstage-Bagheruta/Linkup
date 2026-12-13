package org.linkup.app.widget

import org.json.JSONObject
import org.linkup.app.ui.ReleaseWording
import org.linkup.app.ui.theme.CrowdScale

/**
 * PARITY `7ba130d0` (Android ← iOS): the attendee home-screen widget content model.
 *
 * Pure data + pure mapping: no `android.*` types, so the state → content rules unit-test on the JVM
 * exactly like the app's other protocol classes. The iOS reference is
 * `ios/LinkUpWidget/LinkUpWidget.swift:39-207`:
 *
 * - **small (2x2)** — primary stage + act, crowd word/colour, queue colour, people range in the corner
 *   (`LinkUpWidget.swift:58-100`), empty state `"Waiting for stage updates"` (`:100`).
 * - **medium (4x2)** — up to two stages, each with `ReleaseWording.queueWait` and the people range in the
 *   header (`:118-160`), empty state `"No stage updates yet. Open LinkUp to get them – no signal needed."`
 *   (`:127-131`).
 *
 * Colours come from the app's CROWD-COLORS tokens (`CrowdScale`) and words from the app's `ReleaseWording`,
 * so neither the palette nor the copy can drift from iOS or from the in-app stage cards.
 */
data class WidgetStageRow(
    val stage: String,
    val act: String,
    val queueMin: Int? = null,
    val crowdLevel: Int? = null,
    val peopleRange: String? = null,
) {
    /** `~12 min wait` — same helper the stage cards use. */
    val queueText: String? get() = queueMin?.let { ReleaseWording.queueWait(it) }

    /** Queue colour from the shared ramp (`<5` green … `>=30` red). */
    val queueColor: Int? get() = queueMin?.let { CrowdScale.colorForQueueMinutes(it) }

    /** `Quiet` / `Easy` / `Busy` / `Crowded` / `Packed` — same words as iOS `CrowdScale.label(forLevel:)`. */
    val crowdLabel: String? get() = crowdLevel?.let { CrowdScale.labelForLevel(it) }

    /** Crowd colour from the shared scale; `null` when the organizer published no level. */
    val crowdColor: Int? get() = crowdLevel?.let { CrowdScale.colorForLevel(it) }

    /** How many of the four meter dots are lit. */
    val litDots: Int get() = crowdLevel?.let { CrowdScale.clampedLevel(it) } ?: 0
}

/** What one widget instance renders, independent of layout and of `RemoteViews`. */
data class WidgetContent(
    val title: String,
    val peopleRange: String?,
    val rows: List<WidgetStageRow>,
    /** Non-null when there is nothing to list: the empty state copy for this family. */
    val message: String?,
)

object WidgetContentMapper {

    /** Small title — iOS uses the app mark here. */
    const val TITLE_SMALL = "LinkUp"

    /** Medium title — iOS `"LinkUp Stages"`. */
    const val TITLE_MEDIUM = "LinkUp Stages"

    /** Small (2x2) empty state — `LinkUpWidget.swift:100`. Verbatim. */
    const val WAITING = "Waiting for stage updates"

    /** Medium (4x2) empty state — `LinkUpWidget.swift:127-131`. Verbatim, en dash included. */
    const val NO_UPDATES = "No stage updates yet. Open LinkUp to get them \u2013 no signal needed."

    /** iOS renders `entry.stages.prefix(2)` on the medium family. */
    const val MAX_MEDIUM_ROWS = 2

    fun small(stages: List<WidgetStageRow>, peopleRange: String?): WidgetContent {
        val primary = stages.firstOrNull()
        return WidgetContent(
            title = TITLE_SMALL,
            peopleRange = ReleaseWording.widgetPeopleRange(peopleRange),
            rows = listOfNotNull(primary),
            message = if (primary == null) WAITING else null,
        )
    }

    fun medium(stages: List<WidgetStageRow>, peopleRange: String?): WidgetContent {
        val rows = stages.take(MAX_MEDIUM_ROWS)
        return WidgetContent(
            title = TITLE_MEDIUM,
            peopleRange = ReleaseWording.widgetPeopleRange(peopleRange),
            rows = rows,
            message = if (rows.isEmpty()) NO_UPDATES else null,
        )
    }

    /**
     * One line for `RemoteViews.setContentDescription` on the widget root, matching the visible text
     * (iOS uses `ReleaseWording.peopleRange` the same way, `LinkUpWidget.swift:67/:119`).
     */
    fun contentDescription(content: WidgetContent): String {
        val parts = ArrayList<String>(3)
        parts.add(content.title)
        content.peopleRange?.let { parts.add(it) }
        if (content.rows.isEmpty()) {
            content.message?.let { parts.add(it) }
        } else {
            for (row in content.rows) {
                val meta = listOfNotNull(row.queueText, row.crowdLabel).joinToString(", ")
                parts.add(if (meta.isEmpty()) "${row.stage}: ${row.act}" else "${row.stage}: ${row.act}, $meta")
            }
        }
        return parts.joinToString(". ")
    }

    /**
     * Parses the persisted widget snapshot (`StageWidgetStore.toWidgetSummaryJson`, written by
     * `LinkUpBleService`), i.e. the same JSON the app already caches — this is a reader, not a second cache.
     * Unknown/missing optional fields simply do not render.
     */
    fun parseStages(json: String?): List<WidgetStageRow> {
        if (json.isNullOrBlank()) return emptyList()
        return try {
            val root = JSONObject(json)
            val arr = root.optJSONArray("stages") ?: return emptyList()
            buildList {
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val stage = obj.optString("stage").trim()
                    if (stage.isEmpty()) continue
                    add(
                        WidgetStageRow(
                            stage = stage,
                            act = obj.optString("act").trim(),
                            queueMin = if (obj.has("queue_min")) obj.optInt("queue_min") else null,
                            crowdLevel = if (obj.has("crowd")) obj.optInt("crowd") else null,
                            peopleRange = obj.optString("people_range").ifBlank { null },
                        ),
                    )
                }
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    /** The people range of the first row that has one — the app writes it to at most one stage (iOS `:67`). */
    fun peopleRangeOf(stages: List<WidgetStageRow>): String? =
        stages.firstOrNull { !it.peopleRange.isNullOrBlank() }?.peopleRange
}
