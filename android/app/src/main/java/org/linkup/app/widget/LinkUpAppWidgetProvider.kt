package org.linkup.app.widget

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.widget.RemoteViews
import org.json.JSONObject
import org.linkup.app.R
import org.linkup.app.ui.ReleaseWording

/**
 * Offline Android Home Screen Attendee Widget (TEST_MATRIX F5-01..F5-04, F3-05).
 * Displays stage name, current act, queue_min, organizer crowd level (0..4), and
 * local HyperLogLog passive count side-by-side with zero network calls.
 */
class LinkUpAppWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        val text = formatWidgetSummary(context)
        for (id in appWidgetIds) {
            val views = RemoteViews(context.packageName, R.layout.widget_linkup)
            views.setTextViewText(R.id.widget_body, text)
            appWidgetManager.updateAppWidget(id, views)
        }
    }

    companion object {
        const val PREFS_NAME = "linkup_widget_prefs"
        const val KEY_STAGES_JSON = "stages_json"

        fun requestUpdate(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val ids = mgr.getAppWidgetIds(ComponentName(context, LinkUpAppWidgetProvider::class.java))
            if (ids.isEmpty()) return
            val text = formatWidgetSummary(context)
            for (id in ids) {
                val views = RemoteViews(context.packageName, R.layout.widget_linkup)
                views.setTextViewText(R.id.widget_body, text)
                mgr.updateAppWidget(id, views)
            }
        }

        fun formatWidgetSummary(context: Context): String {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_STAGES_JSON, null)
                ?: loadSeedFallback(context)
                ?: return "Offline festival schedule ready"
            return try {
                val stages = JSONObject(raw).optJSONArray("stages") ?: return "No stages"
                val lines = ArrayList<String>(stages.length())
                for (i in 0 until minOf(stages.length(), 3)) {
                    val s = stages.getJSONObject(i)
                    val name = s.optString("stage", "Stage")
                    val act = s.optString("act", "-")
                    val q = if (s.has("queue_min")) ReleaseWording.queueWait(s.optInt("queue_min")) else ""
                    val orgCrowd = if (s.has("crowd")) ReleaseWording.crowdLabel(s.optInt("crowd")) else ""
                    val people = if (s.has("hll_count")) ReleaseWording.peopleAround(s.optInt("hll_count")) else ""
                    val meta = listOf(q, orgCrowd, people).filter { it.isNotEmpty() }.joinToString(" \u00B7 ")
                    lines.add("$name: $act ($meta)")
                }
                lines.joinToString("\n")
            } catch (_: Exception) {
                "Offline festival schedule ready"
            }
        }

        private fun loadSeedFallback(context: Context): String? = try {
            context.assets.open("widget-seed.json").bufferedReader(Charsets.UTF_8).use { it.readText() }
        } catch (_: Exception) {
            null
        }
    }
}
