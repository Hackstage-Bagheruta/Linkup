package org.linkup.app.map

import android.view.View
import android.view.MotionEvent
import android.widget.LinearLayout
import android.widget.TextView
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class MeetMapClickBinderTest {
    @Test fun cardAndButtonEachOpenOnceAndExposeOneAccessibleAction() {
        val context = RuntimeEnvironment.getApplication()
        val card = LinearLayout(context)
        val preview = View(context)
        val button = TextView(context)
        card.addView(preview); card.addView(button)
        var opens = 0
        MeetMapClickBinder.bind(card, preview, button, "Meet here. Open on map") { opens++ }
        assertTrue(card.performClick())
        assertEquals(1, opens)
        assertTrue(button.performClick())
        assertEquals(2, opens)
        assertEquals("Meet here. Open on map", card.contentDescription)
        assertEquals(View.IMPORTANT_FOR_ACCESSIBILITY_NO, preview.importantForAccessibility)
        assertEquals(View.IMPORTANT_FOR_ACCESSIBILITY_NO, button.importantForAccessibility)
    }

    @Test fun tappingPreviewDispatchesOnceToCard() {
        val context = org.robolectric.Robolectric.buildActivity(android.app.Activity::class.java).setup().get()
        val card = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val preview = View(context)
        val button = TextView(context)
        card.addView(preview, LinearLayout.LayoutParams(200, 100))
        card.addView(button, LinearLayout.LayoutParams(200, 50))
        context.setContentView(card)
        var opens = 0
        MeetMapClickBinder.bind(card, preview, button, "Open on map") { opens++ }
        card.measure(View.MeasureSpec.makeMeasureSpec(200, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(150, View.MeasureSpec.EXACTLY))
        card.layout(0, 0, 200, 150)
        val down = MotionEvent.obtain(0, 0, MotionEvent.ACTION_DOWN, 50f, 50f, 0)
        val up = MotionEvent.obtain(0, 50, MotionEvent.ACTION_UP, 50f, 50f, 0)
        try { card.dispatchTouchEvent(down); card.dispatchTouchEvent(up) } finally { down.recycle(); up.recycle() }
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        assertEquals(1, opens)
        val buttonDown = MotionEvent.obtain(100, 100, MotionEvent.ACTION_DOWN, 50f, 125f, 0)
        val buttonUp = MotionEvent.obtain(100, 150, MotionEvent.ACTION_UP, 50f, 125f, 0)
        try { card.dispatchTouchEvent(buttonDown); card.dispatchTouchEvent(buttonUp) } finally { buttonDown.recycle(); buttonUp.recycle() }
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        assertEquals(2, opens)
    }
}
