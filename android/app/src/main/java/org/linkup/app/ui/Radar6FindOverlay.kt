package org.linkup.app.ui

import android.content.Context
import android.graphics.Typeface
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.linkup.app.protocol.CompassMode
import org.linkup.app.protocol.WarmthState
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * RADAR-6 §Find overlay: title (friend name), Exit, the big-arrow [Radar6FindView], the fused
 * source badge, the LOC-RSSI-EST C2 body-turn button/progress/cone and the
 * "2 s updates · high-accuracy GPS" note. Self-contained; MainActivity only calls
 * [show]/[update]/[hide] and assigns the callbacks.
 *
 * The Find traffic itself (REQ cadence, high-accuracy GPS, turn buffering) belongs to the service;
 * this view only displays the snapshot it is handed.
 */
class Radar6FindOverlay(context: Context) : FrameLayout(context) {
    /** LOC-RSSI-EST C2 display state, built by MainActivity from the bridge. */
    data class TurnUi(
        val active: Boolean = false,
        val relativeBearingDeg: Double? = null,
        val spreadDeg: Double? = null,
        val progressText: String? = null,
        val bearingText: String? = null,
    )

    private val nameView: TextView
    private val sourcesView: TextView
    private val impreciseView: TextView
    private val compassModeView: TextView
    private val warmthTitleView: TextView
    private val warmthTrendView: TextView
    private val findView: Radar6FindView
    private val turnResultView: TextView
    private val turnProgressView: TextView
    private val turnActionView: TextView
    private val turnCancelView: TextView

    /** Set by MainActivity: stops the bridge session and hides this overlay. */
    var onExit: (() -> Unit)? = null

    /** Set by MainActivity: hides the overlay to the Compass dial but KEEPS the Find session running. */
    var onMinimize: (() -> Unit)? = null

    /** Starts (or restarts) the body-turn capture. */
    var onStartTurn: (() -> Unit)? = null

    /** Cancels a running body turn without producing a cone. */
    var onCancelTurn: (() -> Unit)? = null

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
            ellipsize = TextUtils.TruncateAt.END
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
        // COMPASS parity: minimize back to the dial without ending the Find session.
        val minimizeButton = TextView(context).apply {
            text = "\u2304"
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 20f
            gravity = Gravity.CENTER
            background = LinkUpTheme.glassPill(context)
            setPadding(dp(10), dp(2), dp(10), dp(4))
            isClickable = true
            isFocusable = true
            contentDescription = "Back to Compass"
            setOnClickListener { onMinimize?.invoke() }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(8) }
        }
        header.addView(minimizeButton)
        header.addView(nameView)
        header.addView(exitButton)
        column.addView(header)

        sourcesView = TextView(context).apply {
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 11f
            visibility = View.GONE
            setPadding(0, dp(4), 0, 0)
        }
        column.addView(sourcesView)

        impreciseView = TextView(context).apply {
            setTextColor(LinkUpTheme.alert)
            textSize = 11f
            visibility = View.GONE
            setPadding(0, dp(2), 0, 0)
        }
        column.addView(impreciseView)

        // FIND-COMPASS: "Look around" / "No recent location" when the arrow is not allowed.
        compassModeView = TextView(context).apply {
            setTextColor(LinkUpTheme.accent)
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(0, dp(6), 0, 0)
        }
        column.addView(compassModeView)

        // FIND-WARMTH: the level by distance is the main Find state; the trend arrow is secondary.
        val warmthRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL or Gravity.CENTER_HORIZONTAL
            setPadding(0, dp(8), 0, 0)
        }
        warmthTitleView = TextView(context).apply {
            text = WarmthUi.LABEL_SEARCHING
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 34f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
            contentDescription = "Find warmth level"
        }
        warmthTrendView = TextView(context).apply {
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 22f
            setTypeface(null, Typeface.BOLD)
            visibility = View.GONE
            setPadding(dp(8), 0, 0, 0)
        }
        warmthRow.addView(warmthTitleView)
        warmthRow.addView(warmthTrendView)
        // COMPASS decision: Find shows the arrow + remaining distance, not the flame/"Very hot"
        // level. FIND-WARMTH still runs for its level-change haptic in MainActivity.
        warmthRow.visibility = View.GONE
        column.addView(warmthRow)

        findView = Radar6FindView(context).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        column.addView(findView)

        turnResultView = TextView(context).apply {
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 12f
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(0, dp(2), 0, dp(2))
        }
        column.addView(turnResultView)

        turnProgressView = TextView(context).apply {
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 12f
            gravity = Gravity.CENTER
            visibility = View.GONE
            setPadding(0, dp(2), 0, dp(2))
        }
        column.addView(turnProgressView)

        turnActionView = actionPill(context, "Turn 360\u00B0 to find the direction").apply {
            visibility = View.GONE
            setOnClickListener { onStartTurn?.invoke() }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = dp(4)
            }
        }
        column.addView(turnActionView)

        turnCancelView = TextView(context).apply {
            text = "Cancel"
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 11f
            gravity = Gravity.CENTER
            isClickable = true
            isFocusable = true
            visibility = View.GONE
            setOnClickListener { onCancelTurn?.invoke() }
            setPadding(0, dp(6), 0, dp(2))
        }
        column.addView(turnCancelView)

        column.addView(TextView(context).apply {
            text = "2 s updates \u00B7 high-accuracy GPS"
            setTextColor(LinkUpTheme.textSecondary)
            textSize = 11f
            gravity = Gravity.CENTER
            setPadding(0, dp(4), 0, dp(4))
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

    /**
     * Pushes one Find snapshot. [warmth] is the level-by-distance state (main headline); the
     * [sourceLabel] / [impreciseHint] LOC-FUSE decisions and the [turn] cone are unchanged.
     */
    fun update(
        relativeBearingDeg: Double?,
        distanceM: Double?,
        ageSec: Long?,
        accuracyM: Double?,
        label: String?,
        warmth: WarmthState?,
        sourceLabel: String? = null,
        impreciseHint: String? = null,
        turn: TurnUi? = null,
        compassMode: CompassMode = CompassMode.NO_DATA,
        compassHint: String? = null,
        compassWedgeDeg: Double? = null,
    ) {
        // The arrow exists only in CompassMode.ARROW; look_around/no_data render the honest text.
        val activeWedge = if (compassMode == CompassMode.ARROW) compassWedgeDeg?.takeIf { it.isFinite() && it > 0.0 } else null
        findView.setBearing(if (compassMode == CompassMode.ARROW) relativeBearingDeg else null)
        findView.setCompassWedge(activeWedge)
        findView.setDistance(distanceM, ageSec, accuracyM, label)
        applyWarmth(warmth)
        sourcesView.text = sourceLabel.orEmpty()
        sourcesView.visibility = if (sourceLabel.isNullOrBlank()) View.GONE else View.VISIBLE
        impreciseView.text = impreciseHint.orEmpty()
        impreciseView.visibility = if (impreciseHint.isNullOrBlank()) View.GONE else View.VISIBLE
        val modeNote = compassHint?.takeIf { it.isNotBlank() }
            ?: activeWedge?.let { "arrow \u00B1${Math.round(it)}\u00B0" }
        compassModeView.text = modeNote.orEmpty()
        compassModeView.visibility = if (modeNote.isNullOrBlank()) View.GONE else View.VISIBLE
        applyTurn(turn)
    }

    /** Level title (iOS copy, red -> blue) with the small, secondary closer/farther arrow. */
    private fun applyWarmth(warmth: WarmthState?) {
        val level = warmth?.level
        warmthTitleView.text = WarmthUi.label(level)
        warmthTitleView.setTextColor(WarmthUi.color(level) ?: LinkUpTheme.textSecondary)
        val arrow = WarmthUi.trendArrow(warmth?.trend)
        warmthTrendView.text = arrow.orEmpty()
        warmthTrendView.contentDescription = WarmthUi.trendDescription(warmth?.trend)
        warmthTrendView.visibility = if (arrow == null) View.GONE else View.VISIBLE
    }

    private fun applyTurn(turn: TurnUi?) {
        val bearingText = turn?.bearingText
        findView.setTurnCone(
            relativeBearingDeg = if (bearingText != null) turn?.relativeBearingDeg else null,
            spreadDeg = if (bearingText != null) turn?.spreadDeg else null,
        )
        when {
            bearingText != null -> {
                turnResultView.text = bearingText
                turnResultView.visibility = View.VISIBLE
                turnProgressView.visibility = View.GONE
                turnCancelView.visibility = View.VISIBLE
                turnActionView.text = "Turn again"
                turnActionView.visibility = View.VISIBLE
            }
            turn?.active == true -> {
                turnProgressView.text = turn.progressText ?: "Keep turning"
                turnProgressView.visibility = View.VISIBLE
                turnCancelView.visibility = View.VISIBLE
                turnResultView.visibility = View.GONE
                turnActionView.visibility = View.GONE
            }
            else -> {
                turnActionView.text = "Turn 360\u00B0 to find the direction"
                turnActionView.visibility = View.VISIBLE
                turnResultView.visibility = View.GONE
                turnProgressView.visibility = View.GONE
                turnCancelView.visibility = View.GONE
            }
        }
    }

    private fun actionPill(context: Context, text: String): TextView = TextView(context).apply {
        this.text = text
        setTextColor(LinkUpTheme.onAccent)
        textSize = 12f
        setTypeface(null, Typeface.BOLD)
        background = LinkUpTheme.accentPill(context)
        setPadding(dp(14), dp(8), dp(14), dp(8))
        isClickable = true
        isFocusable = true
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()
}
