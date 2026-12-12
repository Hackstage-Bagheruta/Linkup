package org.linkup.app.ui

import android.content.Context
import android.graphics.Typeface
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.linkup.app.protocol.Radar6FindController
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * RADAR-6 §Find overlay: title (friend name), Exit, the big-arrow [Radar6FindView] and the
 * "2 s updates · high-accuracy GPS" note. Self-contained; MainActivity only calls
 * [show]/[update]/[hide] and assigns [onExit].
 *
 * The Find traffic itself (REQ cadence, high-accuracy GPS) belongs to the service; this view
 * only displays the snapshot it is handed.
 */
class Radar6FindOverlay(context: Context) : FrameLayout(context) {
    private val nameView: TextView
    private val findView: Radar6FindView

    /** Set by MainActivity: stops the bridge session and hides this overlay. */
    var onExit: (() -> Unit)? = null

    init {
        visibility = View.GONE
        background = LinkUpTheme.glassCard(context)
        setPadding(dp(16), dp(12), dp(16), dp(10))

        val column = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        nameView = TextView(context).apply {
            text = "Finding friend"
            setTextColor(LinkUpTheme.textPrimary)
            textSize = 16f
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val exitButton = TextView(context).apply {
            text = "Exit"
            setTextColor(LinkUpTheme.onAccent)
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.accentPill(context)
            setPadding(dp(14), dp(6), dp(14), dp(6))
            isClickable = true
            isFocusable = true
            contentDescription = "Exit Find mode"
            setOnClickListener { onExit?.invoke() }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(10) }
        }
        header.addView(nameView)
        header.addView(exitButton)
        column.addView(header)

        findView = Radar6FindView(context).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        column.addView(findView)

        column.addView(TextView(context).apply {
            text = "2 s updates \u00B7 high-accuracy GPS"
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 11f
            gravity = Gravity.CENTER
            setPadding(0, dp(2), 0, dp(4))
        })

        addView(column)
    }

    /** Shows the overlay for [name]; the caller pushes data with [update]. */
    fun show(name: String) {
        nameView.text = if (name.isBlank()) "Finding friend" else name
        visibility = View.VISIBLE
    }

    fun hide() {
        visibility = View.GONE
    }

    /** Pushes one Find snapshot. [warmerColder] is the pure controller state. */
    fun update(
        relativeBearingDeg: Double?,
        distanceM: Double?,
        ageSec: Long?,
        accuracyM: Double?,
        label: String?,
        warmerColder: Radar6FindController.WarmerColder,
    ) {
        findView.setBearing(relativeBearingDeg)
        findView.setDistance(distanceM, ageSec, accuracyM, label)
        findView.setWarmerColder(
            when (warmerColder) {
                Radar6FindController.WarmerColder.NONE -> null
                Radar6FindController.WarmerColder.WARMER -> Radar6FindView.WarmerColder.WARMER
                Radar6FindController.WarmerColder.COLDER -> Radar6FindView.WarmerColder.COLDER
                Radar6FindController.WarmerColder.ARRIVED -> Radar6FindView.WarmerColder.ARRIVED
            },
        )
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()
}
