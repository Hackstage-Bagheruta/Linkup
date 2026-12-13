package org.linkup.app.radar

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.transformLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

internal enum class UwbRole { Controller, Controlee }
internal enum class PrecisionMode { AndroidJetpackProvisioned }

internal data class UwbChannel(val channel: Int, val preambleIndex: Int)
internal data class UwbOffer(val address: ByteArray, val channel: UwbChannel?)
internal data class PrecisionPeer(val pairedIdentity: String, val mode: PrecisionMode)

/** The exchange authenticates the paired identity, confirms mutual consent, and
 * returns fresh, single-use settings over an authenticated confidential channel.
 * A local monotonic deadline bounds the time between verification and use.
 */
internal interface AuthenticatedUwbExchange {
    suspend fun exchange(peer: PrecisionPeer, role: UwbRole, offer: UwbOffer): AuthorizedUwbSession?
}

internal class AuthorizedUwbSession(
    val peer: PrecisionPeer,
    val role: UwbRole,
    val peerAddress: ByteArray,
    val channel: UwbChannel,
    val sessionId: Int,
    val sessionKey: ByteArray,
    val expiresAtNanos: Long,
)

internal data class PrecisionSample(
    val distanceMeters: Float?,
    val deviceAzimuthDegrees: Float?,
    val measuredAtNanos: Long,
)

internal interface AndroidPrecisionRadio {
    fun supportsProvisionedUwb(): Boolean
    fun hasPermission(): Boolean
    suspend fun open(role: UwbRole): OpenPrecisionRadio?
}

internal interface OpenPrecisionRadio {
    val offer: UwbOffer
    fun range(session: AuthorizedUwbSession): Flow<PrecisionSample>
}

internal class PrecisionRanging(
    private val radio: AndroidPrecisionRadio,
    private val nowNanos: () -> Long,
    // Both stay unset in the app until the exchange and device validation are approved.
    private val deviceValidationApproved: Boolean = false,
    private val exchange: AuthenticatedUwbExchange? = null,
) {
    /** Use only after the user explicitly selects precision for this paired friend. */
    fun canRequestPermission(peer: PrecisionPeer): Boolean =
        deviceValidationApproved && exchange != null && peer.pairedIdentity.isNotBlank() &&
            radio.supportsProvisionedUwb() && !radio.hasPermission()

    /**
     * Collect in the Radar lifecycle while the selected friend is still paired.
     * Each new explicit request gets one session; backgrounding cancels it.
     * The presentation callback receives null whenever BLE should supply proximity.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    suspend fun run(
        peer: PrecisionPeer,
        role: UwbRole,
        foreground: Flow<Boolean>,
        publish: (PrecisionSample?) -> Unit,
    ) {
        publish(null)
        val authenticatedExchange = exchange ?: return
        if (!deviceValidationApproved || peer.pairedIdentity.isBlank() ||
            !radio.supportsProvisionedUwb() || !radio.hasPermission()
        ) return

        foreground.distinctUntilChanged().transformLatest { visible ->
            if (visible) runSession(peer, role, authenticatedExchange, publish)
            emit(Unit)
        }.firstOrNull()
    }

    private suspend fun runSession(
        peer: PrecisionPeer,
        role: UwbRole,
        authenticatedExchange: AuthenticatedUwbExchange,
        publish: (PrecisionSample?) -> Unit,
    ) = coroutineScope {
        var expiry: Job? = null
        try {
            val opened = radio.open(role) ?: return@coroutineScope
            val session = withTimeoutOrNull(SETUP_TIMEOUT_MILLIS) {
                authenticatedExchange.exchange(peer, role, opened.offer)
            } ?: return@coroutineScope
            try {
                if (session.peer != peer || session.role != role || session.sessionId == 0 ||
                    session.expiresAtNanos <= nowNanos() || session.sessionKey.size != 16 ||
                    !radio.hasPermission()
                ) return@coroutineScope

                var latest = -1L
                withTimeoutOrNull(SESSION_TIMEOUT_MILLIS) {
                    opened.range(session).collect { sample ->
                        val now = nowNanos()
                        val measuredAt = sample.measuredAtNanos
                        if (measuredAt < 0 || measuredAt > now ||
                            measuredAt <= latest || now - measuredAt >= FRESH_NANOS
                        ) return@collect

                        latest = measuredAt
                        expiry?.cancel()
                        val distance = sample.distanceMeters?.takeIf { it.isFinite() && it >= 0f }
                        val azimuth = sample.deviceAzimuthDegrees?.takeIf { it.isFinite() && it in -180f..180f }
                        if (distance == null && azimuth == null) {
                            publish(null)
                            return@collect
                        }
                        publish(PrecisionSample(distance, azimuth, measuredAt))
                        expiry = launch {
                            val remaining = FRESH_NANOS - (nowNanos() - measuredAt)
                            if (remaining > 0) delay((remaining + 999_999L) / 1_000_000L)
                            publish(null)
                        }
                    }
                }
            } finally {
                session.sessionKey.fill(0)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // Hardware/service loss and permission revocation return Radar to BLE.
        } finally {
            expiry?.cancel()
            publish(null)
        }
    }

    private companion object {
        const val SETUP_TIMEOUT_MILLIS = 5_000L
        const val SESSION_TIMEOUT_MILLIS = 30_000L
        const val FRESH_NANOS = 2_000_000_000L
    }
}
