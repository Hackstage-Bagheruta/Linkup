package org.linkup.app.uwbspike

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.uwb.RangingParameters
import androidx.core.uwb.RangingResult
import androidx.core.uwb.UwbClientSessionScope
import androidx.core.uwb.UwbDevice
import androidx.core.uwb.UwbManager
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): the debug-only `androidx.core.uwb` driver.
 *
 * This is **not** the product adapter. `org.linkup.app.radar.PrecisionRanging` is parked behind
 * `deviceValidationApproved = false` and a required `AuthenticatedUwbExchange`, and RADAR-UWB-1
 * (`d57b47c1`) is BLOCKED; nothing here changes it, and nothing here is reachable from it. This
 * driver exists so two debuggable phones can range **today**, over the unprovisioned unicast DS-TWR
 * config (`CONFIG_UNICAST_DS_TWR`), and hand the field pass a distance and — on the phones that
 * actually report it — a direction.
 *
 * No dependency was added: `androidx.core.uwb:uwb:1.0.0-alpha10` is already an `implementation` in
 * `android/app/build.gradle.kts`. Note for the field log: alpha10 is backed by
 * `com.google.android.gms.nearby.uwb.UwbClient`, so it needs Play Services present as well as the
 * `android.hardware.uwb` feature.
 */
internal class UwbSpikeRanging(private val context: Context) {

    /**
     * Everything the screen states before a session exists: the raw platform answers, then the
     * `core/uwb` tuple they add up to. Every field is *observed*, never assumed — a phone without UWB
     * hardware must read `hardware = false`, not "probably fine".
     */
    data class AvailabilityProbe(
        val sdkInt: Int,
        val minAndroidApi: Int,
        val hardwareFeature: Boolean,
        val permission: String,
        val managerAvailable: Boolean?,
        val distanceSupported: Boolean,
        val azimuthSupported: Boolean,
        val elevationSupported: Boolean,
        val unicastSupported: Boolean,
        val supportedChannels: List<Int>,
        val capability: UwbCapability,
        val notes: List<String>,
    )

    suspend fun probe(): AvailabilityProbe {
        val notes = mutableListOf<String>()
        val packageManager = context.packageManager
        val hardwareFeature = packageManager.hasSystemFeature(PackageManager.FEATURE_UWB)
        val permission = when {
            Build.VERSION.SDK_INT < UwbSpikeContract.MIN_ANDROID_API -> "unknown"
            context.checkSelfPermission(android.Manifest.permission.UWB_RANGING) ==
                PackageManager.PERMISSION_GRANTED -> "granted"
            else -> "denied"
        }

        var managerAvailable: Boolean? = null
        var distanceSupported = false
        var azimuthSupported = false
        var elevationSupported = false
        var unicastSupported = false
        var channels: List<Int> = emptyList()

        if (Build.VERSION.SDK_INT < UwbSpikeContract.MIN_ANDROID_API) {
            notes.add("API ${Build.VERSION.SDK_INT} < ${UwbSpikeContract.MIN_ANDROID_API}: androidx.core.uwb is not available")
        } else {
            try {
                val manager = UwbManager.createInstance(context)
                managerAvailable = manager.isAvailable()
                notes.add("UwbManager.isAvailable() = $managerAvailable")
                if (managerAvailable == true) {
                    val scope = manager.clientSessionScope()
                    val capabilities = scope.rangingCapabilities
                    distanceSupported = capabilities.isDistanceSupported
                    azimuthSupported = capabilities.isAzimuthalAngleSupported
                    elevationSupported = capabilities.isElevationAngleSupported
                    unicastSupported = RangingParameters.CONFIG_UNICAST_DS_TWR in capabilities.supportedConfigIds
                    channels = capabilities.supportedChannels.sorted()
                    notes.add("local UWB address ${scope.localAddress.address.toHex()}")
                    notes.add("supported config ids ${capabilities.supportedConfigIds.sorted()}")
                }
            } catch (error: Throwable) {
                // A debug rig reports the exception instead of dying on it: Play Services missing,
                // the ranging service absent, or a device that advertises the feature and cannot run.
                notes.add("UwbManager: ${error.javaClass.simpleName}: ${error.message}")
            }
        }

        val mode = if (hardwareFeature && managerAvailable == true &&
            Build.VERSION.SDK_INT >= UwbSpikeContract.MIN_ANDROID_API
        ) {
            UwbMode.ANDROID_JETPACK
        } else {
            UwbMode.NONE
        }

        return AvailabilityProbe(
            sdkInt = Build.VERSION.SDK_INT,
            minAndroidApi = UwbSpikeContract.MIN_ANDROID_API,
            hardwareFeature = hardwareFeature,
            permission = permission,
            managerAvailable = managerAvailable,
            distanceSupported = distanceSupported,
            azimuthSupported = azimuthSupported,
            elevationSupported = elevationSupported,
            unicastSupported = unicastSupported,
            supportedChannels = channels,
            capability = UwbCapability(
                mode = mode,
                apiLevel = Build.VERSION.SDK_INT,
                hardware = hardwareFeature && managerAvailable == true,
                permission = permission,
                distance = distanceSupported,
                direction = azimuthSupported,
                securityApproved = false,
            ),
            notes = notes,
        )
    }

    /**
     * One peer-to-peer unicast DS-TWR session from an out-of-band [plan]. The flow never invents a
     * measurement: a `RangingResultPosition` that carries only a distance emits `directionDeg = null`,
     * which is what keeps the arrow off the screen and the counter honest.
     */
    fun range(plan: UwbSpikeSessionPlan): Flow<SpikeSample> = flow {
        val manager = UwbManager.createInstance(context)
        check(manager.isAvailable()) { "UwbManager unavailable" }

        val scope: UwbClientSessionScope = when (plan.role) {
            UwbSpikeSessionPlan.SpikeRole.CONTROLLER -> manager.controllerSessionScope()
            UwbSpikeSessionPlan.SpikeRole.CONTROLEE -> manager.controleeSessionScope()
        }
        val capabilities = scope.rangingCapabilities
        check(capabilities.isDistanceSupported) { "device reports no precise distance" }
        check(RangingParameters.CONFIG_UNICAST_DS_TWR in capabilities.supportedConfigIds) {
            "CONFIG_UNICAST_DS_TWR unsupported"
        }

        val peer = UwbDevice.createForAddress(plan.peerAddress.copyOf())
        val parameters = RangingParameters(
            uwbConfigType = RangingParameters.CONFIG_UNICAST_DS_TWR,
            sessionId = plan.sessionId,
            subSessionId = 0,
            sessionKeyInfo = plan.sessionKey.copyOf(),
            subSessionKeyInfo = null,
            // Only a controller is told the complex channel by the OS; a controlee passes null and
            // takes the controller's, which is why the field steps say "press Start on both".
            complexChannel = (scope as? androidx.core.uwb.UwbControllerSessionScope)?.uwbComplexChannel,
            peerDevices = listOf(peer),
            updateRateType = RangingParameters.RANGING_UPDATE_RATE_AUTOMATIC,
            isAoaDisabled = !capabilities.isAzimuthalAngleSupported,
        )

        scope.prepareSession(parameters).collect { result ->
            when (result) {
                is RangingResult.RangingResultPosition -> {
                    if (result.device != peer) return@collect
                    val position = result.position
                    emit(
                        SpikeSample(
                            distanceMeters = position.distance?.value,
                            directionDeg = position.azimuth?.value
                                ?.takeIf { capabilities.isAzimuthalAngleSupported },
                            measuredAtNanos = position.elapsedRealtimeNanos,
                        ),
                    )
                }

                is RangingResult.RangingResultPeerDisconnected -> {
                    if (result.device == peer) throw IllegalStateException("peer disconnected")
                }

                else -> Unit
            }
        }
    }

    /** One raw session measurement: whatever the OS said, including "no direction". */
    data class SpikeSample(
        val distanceMeters: Float?,
        val directionDeg: Float?,
        val measuredAtNanos: Long,
    )

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}
