package org.linkup.app.radar

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import androidx.core.uwb.RangingParameters
import androidx.core.uwb.RangingResult
import androidx.core.uwb.UwbComplexChannel
import androidx.core.uwb.UwbControllerSessionScope
import androidx.core.uwb.UwbDevice
import androidx.core.uwb.UwbManager
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.takeWhile
import kotlinx.coroutines.flow.transform

/** Platform-local factory. Default construction cannot prompt or start ranging. */
internal fun androidPrecisionRanging(
    context: Context,
    deviceValidationApproved: Boolean = false,
    exchange: AuthenticatedUwbExchange? = null,
) = PrecisionRanging(
    JetpackPrecisionRadio(context.applicationContext),
    SystemClock::elapsedRealtimeNanos,
    deviceValidationApproved,
    exchange,
)

private class JetpackPrecisionRadio(private val context: Context) : AndroidPrecisionRadio {
    override fun supportsProvisionedUwb(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_UWB)

    override fun hasPermission(): Boolean =
        context.checkSelfPermission(android.Manifest.permission.UWB_RANGING) ==
            PackageManager.PERMISSION_GRANTED

    override suspend fun open(role: UwbRole): OpenPrecisionRadio? {
        val manager = UwbManager.createInstance(context)
        if (!manager.isAvailable()) return null
        val scope = when (role) {
            UwbRole.Controller -> manager.controllerSessionScope()
            UwbRole.Controlee -> manager.controleeSessionScope()
        }
        val capabilities = scope.rangingCapabilities
        val config = RangingParameters.CONFIG_PROVISIONED_UNICAST_DS_TWR
        if (!capabilities.isDistanceSupported || config !in capabilities.supportedConfigIds) return null
        val complexChannel = (scope as? UwbControllerSessionScope)?.uwbComplexChannel
        val channel = complexChannel?.let { UwbChannel(it.channel, it.preambleIndex) }

        return object : OpenPrecisionRadio {
            override val offer = UwbOffer(scope.localAddress.address.copyOf(), channel)

            override fun range(session: AuthorizedUwbSession): Flow<PrecisionSample> {
                require(session.peerAddress.size == offer.address.size &&
                    !session.peerAddress.contentEquals(offer.address))
                require(session.channel.channel in capabilities.supportedChannels)
                require(channel == null || session.channel == channel)
                val peer = UwbDevice.createForAddress(session.peerAddress.copyOf())
                val parameters = RangingParameters(
                    uwbConfigType = config,
                    sessionId = session.sessionId,
                    subSessionId = 0,
                    sessionKeyInfo = session.sessionKey,
                    subSessionKeyInfo = null,
                    complexChannel = UwbComplexChannel(session.channel.channel, session.channel.preambleIndex),
                    peerDevices = listOf(peer),
                    updateRateType = RangingParameters.RANGING_UPDATE_RATE_AUTOMATIC,
                    isAoaDisabled = !capabilities.isAzimuthalAngleSupported,
                )
                return scope.prepareSession(parameters)
                    .takeWhile { it !is RangingResult.RangingResultPeerDisconnected || it.device != peer }
                    .transform { result ->
                        if (result is RangingResult.RangingResultPosition && result.device == peer) {
                            val position = result.position
                            emit(PrecisionSample(
                                position.distance?.value,
                                position.azimuth?.value?.takeIf { capabilities.isAzimuthalAngleSupported },
                                position.elapsedRealtimeNanos,
                            ))
                        }
                    }
            }
        }
    }
}
