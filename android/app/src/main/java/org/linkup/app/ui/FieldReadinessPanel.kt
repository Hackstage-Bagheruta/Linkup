package org.linkup.app.ui

import android.content.Context
import android.graphics.Typeface
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.TextView
import org.linkup.app.ble.FieldPermissionModel
import org.linkup.app.ui.theme.CrowdScale
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.roundToInt

/**
 * FIELD-PERMISSION-AUDIT (Android half): the "Field readiness" panel.
 *
 * Answers the two questions a person standing in a festival crowd actually has, without a log file:
 *
 *  1. **Is the capability allowed?** — one row per permission, three states
 *     (allowed / denied / not asked yet), plus precise-vs-approximate for Location.
 *  2. **Is it actually producing samples?** — a granted permission that yields nothing is the failure
 *     mode this exists to expose ("granted but silent": the radar draws no friends and nothing says
 *     why). The right-hand column shows live sample evidence, never an invented number.
 *
 * Deliberately self-contained like [Radar6FindView]: no Activity wiring, the caller pushes
 * [FieldPermissionModel.ReadinessRow]s and the panel renders them. Collapsed by default because it
 * must never take over the screen — it is a diagnostic, not a gate. While it is attached and expanded
 * it re-renders on its own tick so "live" really is live ([onRefresh]).
 *
 * Colours come from the token files only (`tokens.md` / `DesignTokenSourceGuardTest`).
 */
class FieldReadinessPanel(context: Context) : LinearLayout(context) {

    /** Set by the host screen: recompute the rows (permissions + sample evidence) and call [render]. */
    var onRefresh: (() -> Unit)? = null

    private val header: TextView
    private val chevron: TextView
    private val rowContainer: LinearLayout

    /** Collapsed by default: an always-open diagnostic panel would be exactly the blocker we forbid. */
    var expanded: Boolean = false
        private set

    private val density = resources.displayMetrics.density

    private val ticker = object : Runnable {
        override fun run() {
            if (expanded) onRefresh?.invoke()
            postDelayed(this, REFRESH_MS)
        }
    }

    init {
        orientation = VERTICAL
        background = LinkUpTheme.glassCard(context)
        setPadding(dp(12), dp(10), dp(12), dp(10))
        visibility = View.GONE

        val headerRow = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            isFocusable = true
        }

        header = TextView(context).apply {
            text = TITLE
            setTextColor(LinkUpTheme.textPrimary)
            textSize = 12.5f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f)
        }
        chevron = TextView(context).apply {
            text = CHEVRON_COLLAPSED
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 12f
            setPadding(dp(6), 0, 0, 0)
        }
        headerRow.addView(header)
        headerRow.addView(chevron)
        headerRow.setOnClickListener { setExpanded(!expanded) }
        addView(headerRow)

        rowContainer = LinearLayout(context).apply {
            orientation = VERTICAL
            visibility = View.GONE
            setPadding(0, dp(8), 0, 0)
        }
        addView(rowContainer)
    }

    /** Expands or collapses the row list. Never changes what the host screen shows. */
    fun setExpanded(value: Boolean) {
        expanded = value
        chevron.text = if (value) CHEVRON_EXPANDED else CHEVRON_COLLAPSED
        chevron.contentDescription = if (value) COLLAPSE_LABEL else EXPAND_LABEL
        rowContainer.visibility = if (value) View.VISIBLE else View.GONE
        if (value) onRefresh?.invoke()
    }

    /**
     * Renders one frame. The header always shows the issue count so the collapsed state is still
     * informative; the rows carry the detail.
     */
    fun render(rows: List<FieldPermissionModel.ReadinessRow>) {
        visibility = View.VISIBLE
        val issues = rows.count { it.state != FieldPermissionModel.State.GRANTED }
        header.text = if (issues == 0) "$TITLE \u00B7 ready" else "$TITLE \u00B7 $issues to fix"
        header.setTextColor(if (issues == 0) LinkUpTheme.accent else CrowdScale.ORANGE)

        rowContainer.removeAllViews()
        for (row in rows) rowContainer.addView(buildRow(row))
    }

    private fun buildRow(row: FieldPermissionModel.ReadinessRow): View {
        val line = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(3), 0, dp(3))
        }
        val color = colorFor(row)
        line.addView(TextView(context).apply {
            text = DOT
            setTextColor(color)
            textSize = 11f
            setPadding(0, 0, dp(7), 0)
        })
        line.addView(TextView(context).apply {
            text = row.label
            setTextColor(LinkUpTheme.textPrimary)
            textSize = 12f
            layoutParams = LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f)
        })
        line.addView(TextView(context).apply {
            text = row.detail
            setTextColor(color)
            textSize = 11.5f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.END
        })
        line.contentDescription = "${row.label}: ${row.detail}"
        return line
    }

    private fun colorFor(row: FieldPermissionModel.ReadinessRow): Int = when {
        row.state != FieldPermissionModel.State.GRANTED -> LinkUpTheme.alert
        row.liveness == FieldPermissionModel.Liveness.LIVE -> LinkUpTheme.accent
        row.liveness == FieldPermissionModel.Liveness.NO_SAMPLES -> LinkUpTheme.textSecondary
        row.liveness == FieldPermissionModel.Liveness.STALE -> CrowdScale.ORANGE
        else -> LinkUpTheme.textSecondary
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        postDelayed(ticker, REFRESH_MS)
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(ticker)
        super.onDetachedFromWindow()
    }

    private fun dp(value: Int): Int = (value * density).roundToInt()

    companion object {
        const val TITLE = "Field readiness"

        /** Live re-render cadence while expanded: fast enough to see a dead sensor, cheap enough. */
        private const val REFRESH_MS = 2_000L

        private const val DOT = "\u25CF"
        private const val CHEVRON_COLLAPSED = "\u25B8"
        private const val CHEVRON_EXPANDED = "\u25BE"
        private const val EXPAND_LABEL = "Show field readiness"
        private const val COLLAPSE_LABEL = "Hide field readiness"
    }
}
