package org.linkup.app.widget

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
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
 * PARITY `7ba130d0` — RemoteViews smoke test for the two widget families.
 *
 * Deliberately non-inflating: this module runs unit tests **without** `unitTests.isIncludeAndroidResources`
 * (that flag is not part of this task and flips behaviour for the whole suite), so the test asserts what the
 * launcher receives — the layout id per family, the tap intent, and that both families build from a snapshot
 * without throwing. Pixels are covered by the on-device screenshot in the task thread (Airplane Mode).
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

    @Test
    fun `each family builds its own layout`() {
        prefs().edit().putString(LinkUpAppWidgetProvider.KEY_STAGES_JSON, snapshotJson).commit()
        val small = LinkUpAppWidgetProvider.buildViews(context, small = true)
        val medium = LinkUpAppWidgetProvider.buildViews(context, small = false)
        assertEquals(R.layout.widget_linkup_small, small.layoutId)
        assertEquals(R.layout.widget_linkup_medium, medium.layoutId)
    }

    @Test
    fun `content from the persisted StageWidgetStore snapshot`() {
        prefs().edit().putString(LinkUpAppWidgetProvider.KEY_STAGES_JSON, snapshotJson).commit()

        val medium = LinkUpAppWidgetProvider.content(context, small = false)
        assertEquals(WidgetContentMapper.TITLE_MEDIUM, medium.title)
        assertEquals(2, medium.rows.size)
        assertEquals("Main Stage", medium.rows[0].stage)
        assertEquals("~12 min wait", medium.rows[0].queueText)
        assertEquals("Crowded", medium.rows[0].crowdLabel)
        assertEquals("About 120 people around", medium.peopleRange)
        assertEquals(null, medium.message)

        val small = LinkUpAppWidgetProvider.content(context, small = true)
        assertEquals(WidgetContentMapper.TITLE_SMALL, small.title)
        assertEquals(listOf("Main Stage"), small.rows.map { it.stage })
        assertEquals("About 120 people around", small.peopleRange)
    }

    @Test
    fun `no snapshot and no bundled assets still yields the fixed empty state`() {
        prefs().edit().clear().commit()
        // Robolectric unit tests do not merge app assets, so the seed fallback is absent here: the widget
        // must degrade to the frozen empty copy rather than to a crash or a blank card.
        val medium = LinkUpAppWidgetProvider.content(context, small = false)
        assertEquals(WidgetContentMapper.NO_UPDATES, medium.message)
        assertEquals("No stage updates yet. Open LinkUp to get them \u2013 no signal needed.", medium.message)

        val small = LinkUpAppWidgetProvider.content(context, small = true)
        assertEquals(WidgetContentMapper.WAITING, small.message)
        assertEquals("Waiting for stage updates", small.message)

        // Both families must still build (and stay tappable) in the empty state.
        assertEquals(R.layout.widget_linkup_small, LinkUpAppWidgetProvider.buildViews(context, small = true).layoutId)
        assertEquals(R.layout.widget_linkup_medium, LinkUpAppWidgetProvider.buildViews(context, small = false).layoutId)
    }

    @Test
    fun `tap intent opens MainActivity on the stages tab`() {
        val pending: PendingIntent = LinkUpAppWidgetProvider.openAppIntent(context)
        assertNotNull(pending)
        val intent: Intent? = shadowOf(pending).savedIntent
        assertNotNull(intent)
        assertEquals(MainActivity::class.java.name, intent!!.component?.className)
        assertTrue(intent.getBooleanExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES, false))
        assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK, intent.flags and Intent.FLAG_ACTIVITY_NEW_TASK)
        assertEquals(Intent.FLAG_ACTIVITY_CLEAR_TOP, intent.flags and Intent.FLAG_ACTIVITY_CLEAR_TOP)
    }
}
