package org.linkup.app.ui

import android.view.View
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider
import org.linkup.app.ble.PeerSnapshot

/**
 * PARITY `d3f30d7b` — the Android equivalent of the iOS SwiftUI accessibility layer for the two
 * **custom-drawn** surfaces (the Radar canvas and the MapLibre pins).
 *
 * iOS gets this for free: every friend dot is a `Button` with `.accessibilityLabel("\(name), \(distance)")`
 * and `.accessibilityHint("Show card")` (`ios/LinkUp/Views/RadarView.swift:251-252`), and every map pin is an
 * `MKAnnotationView` with `isAccessibilityElement = true` (`FestivalMapView.swift:768`). On Android the radar
 * is one `View` that paints everything in `onDraw()`, so without an explicit virtual tree TalkBack announces
 * nothing at all.
 *
 * This file holds the two pieces that make it testable:
 * - [AccessibilityLabels.nodeText] / [AccessibilityLabels.friendNodes]: pure label + ordering logic (no
 *   Android framework types beyond [PeerSnapshot]), unit tested in `RadarAccessibilityTest`.
 * - [VirtualNodeAccessibilityProvider]: a framework [AccessibilityNodeProvider] (there is no AndroidX in this
 *   app — no `ExploreByTouchHelper`, so this is the idiomatic platform API for a virtual tree) that turns
 *   [AccessibilityLabels.A11yNode]s into real `AccessibilityNodeInfo` nodes and routes clicks back to the
 *   view's existing touch target.
 *
 * Visual output is untouched: nodes carry bounds but draw nothing.
 */
object AccessibilityLabels {

    /** One virtual accessibility node in view coordinates (dp-independent pixels, like `onDraw`). */
    data class A11yNode(
        /** Stable identity (user id hex / report id) used for click routing and change detection. */
        val key: String,
        val text: String,
        val hint: String? = null,
        val left: Float,
        val top: Float,
        val right: Float,
        val bottom: Float,
        val clickable: Boolean = true,
    )

    /**
     * Radar friend-dot text, mirroring iOS `RadarView.swift:251`. [distance] is the same plain-language
     * proximity label the canvas pill draws ("~ 8 m", "Near"…), never a dBm value.
     */
    fun friendNodeText(peer: PeerSnapshot, directionKnown: Boolean): String =
        ReleaseWording.a11yFriendDot(
            name = peer.displayName,
            distance = peer.proximityLabel,
            directionUnknown = !directionKnown,
        )

    /**
     * Node list for a set of plotted friends, in a **stable order that does not depend on the draw order**
     * (acceptance §2: "3D-drawn order must not matter"). Sorted by name, then by key.
     */
    fun friendNodes(entries: List<Triple<PeerSnapshot, Boolean, Pair<Float, Float>>>): List<A11yNode> =
        entries
            .map { (peer, directionKnown, pos) ->
                A11yNode(
                    key = peer.userId.toHex(),
                    text = friendNodeText(peer, directionKnown),
                    hint = ReleaseWording.A11Y_FRIEND_HINT,
                    left = pos.first - TOUCH_RADIUS_PX,
                    top = pos.second - TOUCH_RADIUS_PX,
                    right = pos.first + TOUCH_RADIUS_PX,
                    bottom = pos.second + TOUCH_RADIUS_PX,
                )
            }
            .sortedWith(compareBy({ it.text.lowercase() }, { it.key }))

    /**
     * Radar surface summary used for the container node: how many friends are plotted, so TalkBack on the
     * canvas itself says something useful before the user swipes into the dots.
     */
    fun radarSummary(nodeCount: Int): String = ReleaseWording.a11yRadarSummary(nodeCount)

    /** "<name>, <distance>" for a plotted GPS friend (r6); distance is the plain "60 m" / "~30 m" label. */
    fun friendDotText(name: String, distance: String?): String =
        if (distance.isNullOrBlank()) name else "$name, $distance"

    /** Touch radius (24 dp, the same as `findHit`) in pixels for [density]. */
    fun touchRadiusPx(density: Float): Float = 24f * density

    private const val TOUCH_RADIUS_PX = 24f

    /** Map report-pin label, mirroring iOS `FestivalMapView.swift:768`. */
    fun reportPinText(category: String, confirmations: String, confirmed: Boolean): String =
        ReleaseWording.a11yReportPin(category, confirmations, confirmed)
}

/**
 * Minimal framework [AccessibilityNodeProvider] for a view that paints its own children.
 *
 * `getAccessibilityNodeProvider()` is the platform's documented way to expose a virtual tree (AndroidX
 * `ExploreByTouchHelper` is only a wrapper around it); the app has no AndroidX dependency, so this class is the
 * idiomatic equivalent. Nodes are supplied lazily by [nodes] (already computed in `onDraw`, where the real
 * positions are known) and clicks are routed by [onNodeClick] into the same handler `onTouchEvent` uses, so
 * TalkBack "double-tap to activate" does what a finger tap does.
 */
class VirtualNodeAccessibilityProvider(
    private val host: View,
    private val nodes: () -> List<AccessibilityLabels.A11yNode>,
    private val onNodeClick: (String) -> Boolean,
) : AccessibilityNodeProvider() {

    override fun createAccessibilityNodeInfo(virtualViewId: Int): AccessibilityNodeInfo? {
        val current = nodes()
        if (virtualViewId == HOST_ID) {
            val info = AccessibilityNodeInfo.obtain(host)
            host.onInitializeAccessibilityNodeInfo(info)
            // Set explicitly: the summary lives on the view, and TalkBack must get it even where the platform
            // does not copy it over for us (and under Robolectric, which does not).
            info.contentDescription = host.contentDescription
            info.className = host.javaClass.name
            info.packageName = host.context.packageName
            // The container itself carries the summary; the children carry the friend/report labels.
            for (index in current.indices) {
                info.addChild(host, index)
            }
            return info
        }
        val node = current.getOrNull(virtualViewId) ?: return null
        val info = AccessibilityNodeInfo.obtain()
        info.packageName = host.context.packageName
        info.className = TextViewClassName
        info.setSource(host, virtualViewId)
        info.setParent(host)
        info.text = node.text
        info.contentDescription = node.text
        node.hint?.let { info.hintText = it }
        info.isVisibleToUser = true
        info.isEnabled = true
        info.isFocusable = true
        info.isClickable = node.clickable
        // AccessibilityNodeInfo#setScreenReaderFocusable is API 28; minSdk is 26, so gate it.
        if (android.os.Build.VERSION.SDK_INT >= 28) info.isScreenReaderFocusable = true
        if (node.clickable) {
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK)
        }
        // Bounds in view coordinates; the framework maps them to screen coordinates for TalkBack.
        info.setBoundsInParent(
            android.graphics.Rect(
                node.left.toInt(),
                node.top.toInt(),
                node.right.toInt(),
                node.bottom.toInt(),
            )
        )
        val screenRect = android.graphics.Rect(
            node.left.toInt(),
            node.top.toInt(),
            node.right.toInt(),
            node.bottom.toInt(),
        )
        host.getLocationOnScreen(screenOffsets)
        screenRect.offset(screenOffsets[0], screenOffsets[1])
        info.setBoundsInScreen(screenRect)
        return info
    }

    override fun performAction(virtualViewId: Int, action: Int, arguments: android.os.Bundle?): Boolean {
        if (virtualViewId == HOST_ID) return host.performAccessibilityAction(action, arguments)
        val node = nodes().getOrNull(virtualViewId) ?: return false
        return when (action) {
            AccessibilityNodeInfo.ACTION_CLICK ->
                if (node.clickable) {
                    noteFocused(node.key)
                    onNodeClick(node.key)
                } else {
                    false
                }
            else -> false
        }
    }

    override fun findFocus(focus: Int): AccessibilityNodeInfo? {
        if (focus != AccessibilityNodeInfo.FOCUS_ACCESSIBILITY) return null
        val current = nodes()
        val index = current.indexOfFirst { it.key == lastFocusedKey }
        if (index < 0) return null
        return createAccessibilityNodeInfo(index)
    }

    /** Remembers the last clicked/focused node so [findFocus] can answer TalkBack. */
    private var lastFocusedKey: String? = null

    fun noteFocused(key: String) {
        lastFocusedKey = key
    }

    /**
     * Rebuilds the virtual tree after the painted state changed (friends moved, a report expired) and tells
     * TalkBack. Only fires when the node **set** changed, so a moving dot does not spam announcements.
     */
    fun notifyIfChanged(previousKeys: List<String>) {
        val keys = nodes().map { it.key }
        if (keys == previousKeys) return
        host.sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)
    }

    private val screenOffsets = IntArray(2)

    companion object {
        /** [AccessibilityNodeProvider.HOST_VIEW_ID] under a stable name for call sites/tests. */
        const val HOST_ID = AccessibilityNodeProvider.HOST_VIEW_ID

        /** Text semantics without pulling in androidx; TalkBack reads `text` + `contentDescription`. */
        const val TextViewClassName = "android.widget.TextView"
    }
}
