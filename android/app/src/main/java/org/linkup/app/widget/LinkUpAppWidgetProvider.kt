package org.linkup.app.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews
import org.linkup.app.MainActivity
import org.linkup.app.R
import org.linkup.app.ui.theme.CrowdScale
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * PARITY `7ba130d0` (Android ← iOS) — offline attendee home-screen widget.
 *
 * **Families.** iOS ships `.systemSmall` + `.systemMedium` (`LinkUpWidget.swift:200-207`). Android has no
 * family concept, so this provider renders two `RemoteViews` layouts (`widget_linkup_small.xml` 2x2,
 * `widget_linkup_medium.xml` 4x2) and picks between them by size:
 * - API 31+: a size → `RemoteViews` map handed to `updateAppWidget`, so the launcher can re-render on resize
 *   without waking the app (the modern idiom);
 * - API 26–30: `OPTION_APPWIDGET_MIN_WIDTH` in `onUpdate`/`onAppWidgetOptionsChanged` (no size map exists there).
 * Both are driven by the same [WidgetContentMapper], so the two sizes cannot disagree on copy.
 *
 * **Data.** The snapshot is the one the app already writes —
 * `StageWidgetStore.toWidgetSummaryJson()` from `LinkUpBleService` into [KEY_STAGES_JSON], with
 * `assets/widget-seed.json` as the cold-start fallback. There is no second cache and no new JSON key.
 *
 * **Palette.** Every colour comes from [LinkUpTheme] (dark surfaces/text/accent) and [CrowdScale]
 * (CROWD-COLORS: crowd level + queue ramp); the layouts declare no hex values.
 */
class LinkUpAppWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (id in appWidgetIds) render(context, appWidgetManager, id)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: android.os.Bundle,
    ) {
        // Resize: re-render so the small/medium layout follows the new cell size.
        render(context, appWidgetManager, appWidgetId)
    }

    companion object {
        const val PREFS_NAME = "linkup_widget_prefs"
        const val KEY_STAGES_JSON = "stages_json"

        /** Intent extra handled by [MainActivity]: open the app on the Stages tab. */
        const val EXTRA_OPEN_STAGES = "org.linkup.app.OPEN_STAGES"

        /** Below this width the 2x2 layout fits better (iOS `.systemSmall`); at/above it, the 4x2. */
        private const val SMALL_MAX_WIDTH_DP = 220

        private const val DOT_COUNT = 4

        fun requestUpdate(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val ids = mgr.getAppWidgetIds(ComponentName(context, LinkUpAppWidgetProvider::class.java))
            for (id in ids) render(context, mgr, id)
        }

        /** The persisted snapshot written by `StageWidgetStore.toWidgetSummaryJson`, else the bundled seed. */
        fun snapshot(context: Context): List<WidgetStageRow> {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_STAGES_JSON, null) ?: loadSeedFallback(context)
            return WidgetContentMapper.parseStages(raw)
        }

        /** Small/large content for one render, from the same snapshot. */
        fun content(context: Context, small: Boolean): WidgetContent {
            val stages = snapshot(context)
            val people = WidgetContentMapper.peopleRangeOf(stages)
            return if (small) WidgetContentMapper.small(stages, people) else WidgetContentMapper.medium(stages, people)
        }

        /**
         * Builds the view tree for one family. Public so the Robolectric smoke test can assert layout ids,
         * the two fixed empty-state strings and the palette without an `AppWidgetManager`.
         */
        fun buildViews(context: Context, small: Boolean): RemoteViews {
            val content = content(context, small)
            val layout = if (small) R.layout.widget_linkup_small else R.layout.widget_linkup_medium
            val views = RemoteViews(context.packageName, layout)

            views.setInt(R.id.widget_root, "setBackgroundColor", LinkUpTheme.surface2)
            views.setTextViewText(R.id.widget_title, content.title)
            views.setTextColor(R.id.widget_title, LinkUpTheme.accent)

            if (content.peopleRange != null) {
                views.setTextViewText(R.id.widget_people, content.peopleRange)
                views.setTextColor(R.id.widget_people, LinkUpTheme.violet)
                views.setViewVisibility(R.id.widget_people, View.VISIBLE)
            } else {
                views.setViewVisibility(R.id.widget_people, View.GONE)
            }

            if (small) {
                bindSmall(views, content)
            } else {
                bindMedium(views, content)
            }

            views.setContentDescription(R.id.widget_root, WidgetContentMapper.contentDescription(content))
            views.setOnClickPendingIntent(R.id.widget_root, openAppIntent(context))
            return views
        }

        /** 2x2: the primary stage, its act, the queue colour and the crowd meter (iOS `:58-100`). */
        private fun bindSmall(views: RemoteViews, content: WidgetContent) {
            val row = content.rows.firstOrNull()
            val hasRow = row != null
            viewIds(views, listOf(R.id.widget_stage, R.id.widget_act, R.id.widget_queue, R.id.widget_crowd_label, R.id.widget_crowd_dots),
                if (hasRow) View.VISIBLE else View.GONE)

            if (row == null) {
                bindMessage(views, content.message)
                return
            }
            views.setViewVisibility(R.id.widget_message, View.GONE)
            views.setTextViewText(R.id.widget_stage, row.stage)
            views.setTextColor(R.id.widget_stage, LinkUpTheme.textSecondary)
            views.setTextViewText(R.id.widget_act, row.act)
            views.setTextColor(R.id.widget_act, LinkUpTheme.textPrimary)

            if (row.queueText != null) {
                views.setTextViewText(R.id.widget_queue, row.queueText)
                views.setTextColor(R.id.widget_queue, row.queueColor ?: LinkUpTheme.textSecondary)
                views.setViewVisibility(R.id.widget_queue, View.VISIBLE)
            } else {
                views.setViewVisibility(R.id.widget_queue, View.GONE)
            }

            val dots = intArrayOf(R.id.widget_dot_0, R.id.widget_dot_1, R.id.widget_dot_2, R.id.widget_dot_3)
            bindCrowd(views, row, R.id.widget_crowd_label, dots)
        }

        /** 4x2: up to two stages with queue wait + crowd word (iOS `:118-160`). */
        private fun bindMedium(views: RemoteViews, content: WidgetContent) {
            val rows = content.rows
            if (rows.isEmpty()) {
                viewIds(views, listOf(R.id.widget_row_1, R.id.widget_row_2, R.id.widget_divider), View.GONE)
                bindMessage(views, content.message)
                return
            }
            views.setViewVisibility(R.id.widget_message, View.GONE)

            val rowIds = listOf(
                MediumRow(
                    container = R.id.widget_row_1,
                    stage = R.id.widget_stage_1,
                    act = R.id.widget_act_1,
                    queue = R.id.widget_queue_1,
                    crowdLabel = R.id.widget_crowd_label_1,
                    dots = intArrayOf(R.id.widget_dot_1_0, R.id.widget_dot_1_1, R.id.widget_dot_1_2, R.id.widget_dot_1_3),
                ),
                MediumRow(
                    container = R.id.widget_row_2,
                    stage = R.id.widget_stage_2,
                    act = R.id.widget_act_2,
                    queue = R.id.widget_queue_2,
                    crowdLabel = R.id.widget_crowd_label_2,
                    dots = intArrayOf(R.id.widget_dot_2_0, R.id.widget_dot_2_1, R.id.widget_dot_2_2, R.id.widget_dot_2_3),
                ),
            )

            for ((index, ids) in rowIds.withIndex()) {
                val row = rows.getOrNull(index)
                if (row == null) {
                    views.setViewVisibility(ids.container, View.GONE)
                    continue
                }
                views.setViewVisibility(ids.container, View.VISIBLE)
                views.setTextViewText(ids.stage, row.stage)
                views.setTextColor(ids.stage, LinkUpTheme.textSecondary)
                views.setTextViewText(ids.act, row.act)
                views.setTextColor(ids.act, LinkUpTheme.textPrimary)
                if (row.queueText != null) {
                    views.setTextViewText(ids.queue, row.queueText)
                    views.setTextColor(ids.queue, row.queueColor ?: LinkUpTheme.textSecondary)
                    views.setViewVisibility(ids.queue, View.VISIBLE)
                } else {
                    views.setViewVisibility(ids.queue, View.GONE)
                }
                bindCrowd(views, row, ids.crowdLabel, ids.dots)
            }

            // The divider only exists between two rendered rows (iOS draws it between `prefix(2)` rows).
            views.setViewVisibility(R.id.widget_divider, if (rows.size >= 2) View.VISIBLE else View.GONE)
            views.setInt(R.id.widget_divider, "setBackgroundColor", LinkUpTheme.withAlpha(LinkUpTheme.textPrimary, 0.09f))
        }

        /** Crowd word + 4-dot meter in the CROWD-COLORS scale; hidden when the organizer published no level. */
        private fun bindCrowd(views: RemoteViews, row: WidgetStageRow, labelId: Int, dots: IntArray) {
            val color = row.crowdColor
            if (color == null) {
                views.setViewVisibility(labelId, View.GONE)
                for (id in dots) views.setViewVisibility(id, View.GONE)
                return
            }
            views.setViewVisibility(labelId, View.VISIBLE)
            views.setTextViewText(labelId, row.crowdLabel ?: "")
            views.setTextColor(labelId, LinkUpTheme.textSecondary)
            val unlit = LinkUpTheme.withAlpha(LinkUpTheme.textPrimary, 0.25f)
            for ((index, id) in dots.withIndex()) {
                views.setViewVisibility(id, View.VISIBLE)
                views.setInt(id, "setBackgroundColor", if (index < row.litDots) color else unlit)
            }
        }

        private fun bindMessage(views: RemoteViews, message: String?) {
            val text = message ?: WidgetContentMapper.WAITING
            views.setTextViewText(R.id.widget_message, text)
            views.setTextColor(R.id.widget_message, LinkUpTheme.textSecondary)
            views.setViewVisibility(R.id.widget_message, View.VISIBLE)
        }

        private fun viewIds(views: RemoteViews, ids: List<Int>, visibility: Int) {
            for (id in ids) views.setViewVisibility(id, visibility)
        }

        private data class MediumRow(
            val container: Int,
            val stage: Int,
            val act: Int,
            val queue: Int,
            val crowdLabel: Int,
            val dots: IntArray,
        )

        /** Tapping the widget opens the app on the Stages tab (iOS widgets are tap-to-open too). */
        fun openAppIntent(context: Context): PendingIntent {
            val intent = Intent(context, MainActivity::class.java).apply {
                putExtra(EXTRA_OPEN_STAGES, true)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            return PendingIntent.getActivity(context, 0, intent, flags)
        }

        /** Renders one instance, choosing the family the way the launcher sized it. */
        private fun render(context: Context, mgr: AppWidgetManager, appWidgetId: Int) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val small = buildViews(context, small = true)
                val medium = buildViews(context, small = false)
                val bySize = mapOf(
                    SizeF(110f, 110f) to small,
                    SizeF(250f, 110f) to medium,
                    SizeF(250f, 250f) to medium,
                    SizeF(320f, 320f) to medium,
                )
                mgr.updateAppWidget(appWidgetId, RemoteViews(bySize))
            } else {
                val widthDp = mgr.getAppWidgetOptions(appWidgetId)
                    .getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 250)
                mgr.updateAppWidget(appWidgetId, buildViews(context, small = widthDp < SMALL_MAX_WIDTH_DP))
            }
        }

        private fun loadSeedFallback(context: Context): String? = try {
            context.assets.open("widget-seed.json").bufferedReader(Charsets.UTF_8).use { it.readText() }
        } catch (_: Exception) {
            null
        }

        /**
         * Plain-text summary of the same content, kept for logs/tests that used the pre-PARITY formatter.
         * It is no longer what the widget draws.
         */
        fun formatWidgetSummary(context: Context): String {
            val content = content(context, small = false)
            return WidgetContentMapper.contentDescription(content)
        }
    }
}
