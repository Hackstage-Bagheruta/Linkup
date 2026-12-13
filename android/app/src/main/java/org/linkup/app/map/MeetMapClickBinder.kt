package org.linkup.app.map

import android.view.View
import android.view.ViewGroup

/** Makes the card one accessibility action while retaining the visible button's touch target. */
object MeetMapClickBinder {
    fun bind(card: ViewGroup, preview: View, button: View, description: String, openMap: () -> Unit) {
        card.isClickable = true
        card.isFocusable = true
        card.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
        card.contentDescription = description
        card.setOnClickListener { openMap() }
        preview.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        button.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        button.isClickable = true
        button.isFocusable = false
        button.setOnClickListener { openMap() }
    }
}
