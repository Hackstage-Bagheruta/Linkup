package org.linkup.app.radar

import android.content.Context
import androidx.core.uwb.UwbManager

/**
 * DEBUG-ONLY (task 70c69146): reads this phone's own half of the spike token - both UWB local
 * addresses and the controller-scope complex channel - so the screen can show it before any session
 * exists. Lives in `src/debug/`, so `assembleRelease` cannot link it (proved by
 * `UwbSpikeEntryPointReleaseAbsentTest`).
 *
 * Nothing here is a wire change: the values never leave the phone except as the token text a person
 * copies or scans.
 */
internal object UwbSpikeLocalScope {
    /**
     * The stack hands out a separate local address per session scope and we only learn our role after
     * both tokens are known, so the token carries both. Throws when the radio cannot answer; the
     * screen turns that into a stated capability, never an arrow.
     */
    suspend fun read(context: Context): UwbSpikeToken {
        val manager = UwbManager.createInstance(context.applicationContext)
        check(manager.isAvailable()) { "UWB radio not available" }
        val controller = manager.controllerSessionScope()
        val controlee = manager.controleeSessionScope()
        val capabilities = controller.rangingCapabilities
        check(capabilities.isDistanceSupported) { "UWB distance not supported" }
        val channel = controller.uwbComplexChannel
        check(channel.channel in capabilities.supportedChannels) {
            "UWB channel ${channel.channel} not supported"
        }
        return UwbSpikeToken(
            platform = UwbSpikePlatform.Android,
            controllerAddress = controller.localAddress.address.copyOf(),
            controleeAddress = controlee.localAddress.address.copyOf(),
            channel = channel.channel,
            preambleIndex = channel.preambleIndex,
        )
    }
}
