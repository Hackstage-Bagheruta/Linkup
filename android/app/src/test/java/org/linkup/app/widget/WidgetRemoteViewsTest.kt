package org.linkup.app.widget

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.RemoteViews
import android.widget.TextView
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.MainActivity
import org.linkup.app.R
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * PARITY `7ba130d0` — **real** inflation test for both widget families (review item 2).
 *
 * Every assertion below runs against views produced by `RemoteViews.apply(...)`, i.e. the exact path the
 * launcher uses: layout inflation + the recorded setText/setVisibility/setInt/setOnClickPendingIntent actions.
 * That requires `unitTests.isIncludeAndroidResources = true` in `android/app/build.gradle.kts`.
 *
 * Also covers review item 1 (only RemoteViews-safe view classes are inflated) and item 3 (a missing,
 * malformed or wrongly-typed `StageWidgetStore` value renders the empty state instead of crashing).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class WidgetRemoteViewsTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun prefs() = context.getSharedPreferences(LinkUpAppWidgetProvider.PREFS_NAME, Context.MODE_PRIVATE)

    private val snapshotJson = """
        {"stages":[
          {"stage":"Main Stage","act":"Signal Coast","queue_min":12,"crowd":3,
           "hll_count":42,"hll_level":"MEDIUM","people_range":"About 120 people around"},
          {"stage":"Garden Stage","act":"Night Bloom","queue_min":3,"crowd":1,
           "hll_count":2,"hll_level":"LOW","people_range":"\u2014"}
        ]}
    """.trimIndent()

    @After
    fun tearDown() {
        prefs().edit().clear().commit()
    }

    private fun seedSnapshot(json: String) {
        prefs().edit().putString(LinkUpAppWidgetProvider.KEY_STAGES_JSON, json).commit()
    }

    /** Inflates one family exactly like the launcher: RemoteViews.apply into a host parent. */
    private fun inflate(small: Boolean): View {
        val views = LinkUpAppWidgetProvider.buildViews(context, small)
        val host = FrameLayout(context)
        return views.apply(context, host)
    }

    private fun assertRemoteViewsSafeTypes(root: View) {
        val allowed = setOf(
            LinearLayout::class.java,
            FrameLayout::class.java,
            TextView::class.java,
            ImageView::class.java,
        )
        fun walk(view: View) {
            assertTrue(
                "unsafe RemoteViews type inflated: ${view.javaClass.name}",
                allowed.any { it.isInstance(view) },
            )
            if (view is ViewGroup) {
                for (i in 0 until view.childCount) walk(view.getChildAt(i))
            }
        }
        walk(root)
    }

    // ---- item 1: both layouts inflate and use only RemoteViews-safe classes ------------------

    @Test
    fun `small layout inflates with only RemoteViews-safe view types`() {
        seedSnapshot(snapshotJson)
        val root = inflate(small = true)
        assertNotNull(root.findViewById<View>(R.id.widget_root))
        assertRemoteViewsSafeTypes(root)
        // the two former <Space> spacers are now FrameLayouts inside the root LinearLayout
        assertTrue(root is LinearLayout)
    }

    @Test
    fun `medium layout inflates with only RemoteViews-safe view types`() {
        seedSnapshot(snapshotJson)
        val root = inflate(small = false)
        assertRemoteViewsSafeTypes(root)
        assertNotNull(root.findViewById<View>(R.id.widget_row_1))
        assertNotNull(root.findViewById<View>(R.id.widget_row_2))
        assertNotNull(root.findViewById<View>(R.id.widget_divider))
    }

    // ---- content through the real inflation path -------------------------------------------

    @Test
    fun `small renders the primary stage, its act, queue and crowd word`() {
        seedSnapshot(snapshotJson)
        val root = inflate(small = true)

        assertEquals("LinkUp", root.findViewById<TextView>(R.id.widget_title).text.toString())
        assertEquals("About 120 people around", root.findViewById<TextView>(R.id.widget_people).text.toString())
        assertEquals("Main Stage", root.findViewById<TextView>(R.id.widget_stage).text.toString())
        assertEquals("Signal Coast", root.findViewById<TextView>(R.id.widget_act).text.toString())
        assertEquals("~12 min wait", root.findViewById<TextView>(R.id.widget_queue).text.toString())
        assertEquals("Crowded", root.findViewById<TextView>(R.id.widget_crowd_label).text.toString())
        assertEquals(View.GONE, root.findViewById<View>(R.id.widget_message).visibility)

        // CROWD-COLORS: level 3 = orange, three lit dots, the fourth unlit.
        val litColor = (root.findViewById<View>(R.id.widget_dot_0).background as android.graphics.drawable.ColorDrawable).color
        val unlitColor = (root.findViewById<View>(R.id.widget_dot_3).background as android.graphics.drawable.ColorDrawable).color
        assertEquals(org.linkup.app.ui.theme.CrowdScale.colorForLevel(3), litColor)
        assertFalse("fourth dot is unlit for level 3", litColor == unlitColor)
    }

    @Test
    fun `medium renders two stages with queue wait and hides the empty state`() {
        seedSnapshot(snapshotJson)
        val root = inflate(small = false)

        assertEquals("LinkUp Stages", root.findViewById<TextView>(R.id.widget_title).text.toString())
        assertEquals("Main Stage", root.findViewById<TextView>(R.id.widget_stage_1).text.toString())
        assertEquals("~12 min wait", root.findViewById<TextView>(R.id.widget_queue_1).text.toString())
        assertEquals("Crowded", root.findViewById<TextView>(R.id.widget_crowd_label_1).text.toString())
        assertEquals("Garden Stage", root.findViewById<TextView>(R.id.widget_stage_2).text.toString())
        assertEquals("~3 min wait", root.findViewById<TextView>(R.id.widget_queue_2).text.toString())
        assertEquals("Easy", root.findViewById<TextView>(R.id.widget_crowd_label_2).text.toString())
        assertEquals(View.GONE, root.findViewById<View>(R.id.widget_message).visibility)
        assertEquals(View.VISIBLE, root.findViewById<View>(R.id.widget_divider).visibility)
    }

    @Test
    fun `the widget root is tappable and its description mirrors the visible text`() {
        seedSnapshot(snapshotJson)
        val root = inflate(small = false)
        assertTrue("RemoteViews click action must be applied", root.hasOnClickListeners())
        val description = root.contentDescription?.toString().orEmpty()
        assertTrue(description.contains("LinkUp Stages"))
        assertTrue(description.contains("Main Stage: Signal Coast"))
    }

    // ---- item 3: every broken store value renders the frozen empty state --------------------

    @Test
    fun `empty snapshot list renders the frozen medium empty state`() {
        seedSnapshot("""{"stages":[]}""")
        val root = inflate(small = false)
        val message = root.findViewById<TextView>(R.id.widget_message)
        assertEquals(View.VISIBLE, message.visibility)
        assertEquals("No stage updates yet. Open LinkUp to get them \u2013 no signal needed.", message.text.toString())
        assertEquals(View.GONE, root.findViewById<View>(R.id.widget_row_1).visibility)
        assertEquals(View.GONE, root.findViewById<View>(R.id.widget_row_2).visibility)
    }

    @Test
    fun `empty snapshot list renders the frozen small waiting state`() {
        seedSnapshot("""{"stages":[]}""")
        val root = inflate(small = true)
        val message = root.findViewById<TextView>(R.id.widget_message)
        assertEquals(View.VISIBLE, message.visibility)
        assertEquals("Waiting for stage updates", message.text.toString())
        assertEquals(View.GONE, root.findViewById<View>(R.id.widget_stage).visibility)
    }

    @Test
    fun `a wrongly typed store value degrades to the empty state instead of throwing`() {
        // A future/older writer storing an Int here makes SharedPreferences.getString throw ClassCastException.
        prefs().edit().putInt(LinkUpAppWidgetProvider.KEY_STAGES_JSON, 42).commit()
        val root = inflate(small = false)
        assertEquals(
            "No stage updates yet. Open LinkUp to get them \u2013 no signal needed.",
            root.findViewById<TextView>(R.id.widget_message).text.toString(),
        )
        assertTrue(LinkUpAppWidgetProvider.content(context, small = false).rows.isEmpty())
    }

    @Test
    fun `malformed and empty json degrade to the empty state`() {
        for (broken in listOf("not json at all", "{", "{\"stages\":null}", "{}", "")) {
            seedSnapshot(broken)
            val root = inflate(small = false)
            assertEquals(
                "broken snapshot must render the empty state: $broken",
                "No stage updates yet. Open LinkUp to get them \u2013 no signal needed.",
                root.findViewById<TextView>(R.id.widget_message).text.toString(),
            )
        }
    }

    // ---- tap contract ----------------------------------------------------------------------

    @Test
    fun `tap intent opens MainActivity on the stages tab`() {
        val pending: PendingIntent = LinkUpAppWidgetProvider.openAppIntent(context)
        val intent: Intent? = shadowOf(pending).savedIntent
        assertNotNull(intent)
        assertEquals(MainActivity::class.java.name, intent!!.component?.className)
        assertTrue(intent.getBooleanExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES, false))
        assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK, intent.flags and Intent.FLAG_ACTIVITY_NEW_TASK)
        assertEquals(Intent.FLAG_ACTIVITY_CLEAR_TOP, intent.flags and Intent.FLAG_ACTIVITY_CLEAR_TOP)
        assertNotNull(LinkUpAppWidgetProvider.openAppIntentOrNull(context))
    }

    @Test
    fun `bundled seed is readable and renders stages when no snapshot was written`() {
        prefs().edit().clear().commit()
        // With android resources enabled the packaged assets are visible, so the cold-start fallback renders.
        val content = LinkUpAppWidgetProvider.content(context, small = false)
        assertNull(content.message)
        assertEquals(2, content.rows.size)
        assertEquals("Main Stage", content.rows[0].stage)
    }
}
