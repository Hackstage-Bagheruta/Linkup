package org.linkup.app.debug

import android.app.Activity
import android.widget.LinearLayout
import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.protocol.Bytes8

/**
 * Release no-op stub (compiled ONLY in `src/release/`).
 * Ensures zero Developer screen code, Event Log UI, obstacle filter, HLL reset,
 * RFC 8032 test keys, raw dBm, or hex IDs ever ship in release APKs (task 30f6662a).
 */
object DeveloperTools {
    const val IS_AVAILABLE: Boolean = false

    fun formatDebugOwnId(ownId: Bytes8): String? = null

    fun formatDebugPeerMeta(peer: PeerSnapshot): String? = null

    fun formatDebugHopTrace(trace: String?): String? = null

    fun attachDemoKeyButton(
        activity: Activity,
        svc: LinkUpBleService,
        row: LinearLayout,
        onUnlocked: (String) -> Unit,
    ) = Unit

    fun openDeveloperScreen(
        activity: Activity,
        svc: LinkUpBleService?,
        onRefresh: () -> Unit,
    ) = Unit

    /**
     * UWB-SPIKE-ANDROID (`e05cecdc`): release no-op. The screen itself is compiled only from
     * `src/debug/`, so in this variant the class does not exist and there is nothing to start.
     */
    fun openUwbSpikeScreen(activity: Activity?) = Unit
}
