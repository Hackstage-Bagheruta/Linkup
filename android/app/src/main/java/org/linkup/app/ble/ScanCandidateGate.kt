package org.linkup.app.ble

import org.linkup.app.protocol.BleSpec
import java.util.UUID

/**
 * cefc2ff4: what one BLE scan result proves about a peer, before any GATT connection.
 *
 * The human radar test was asymmetric — the iPhone (iOS central) saw the Android phone, the S24
 * (Android central) did not see the iPhone. Root cause on the Android side: Android matched only
 * the primary `SERVICE_LINKUP` UUID, and a backgrounded / screen-locked iPhone moves that UUID into
 * Apple's overflow area ([IosOverflowArea]) and advertises Apple manufacturer data instead.
 */
enum class ScanCandidateKind {
    /** Primary advert carries `SERVICE_LINKUP`: Android phones, and iPhones while LinkUp is in the foreground. */
    PRIMARY_SERVICE_UUID,

    /**
     * Apple overflow area ([IosOverflowArea]). This is a *hint* until Apple's UUID-to-bit hash is
     * measured, so a GATT discovery still has to find `SERVICE_LINKUP` before the peer is trusted.
     */
    IOS_OVERFLOW,

    /** Another companion app, an iBeacon, a bystander phone: never connect. */
    NOT_LINKUP;

    val isLinkUp: Boolean get() = this != NOT_LINKUP

    /** Only the overflow case needs GATT confirmation of `SERVICE_LINKUP` before the peer counts. */
    val requiresGattConfirmation: Boolean get() = this == IOS_OVERFLOW
}

/**
 * Pure decision table for [LinkUpGattClient]'s scan path: given the fields of one `ScanRecord`,
 * is this a LinkUp peer and does the answer need GATT confirmation? No Android BLE types, so it is
 * unit-tested on the JVM ([org.linkup.app.ble.RadarOneWayVisibilityTest]).
 */
object ScanCandidateGate {
    fun classify(
        serviceUuids: Collection<UUID>,
        appleManufacturerPayload: ByteArray?,
        linkUpService: UUID = BleSpec.SERVICE_LINKUP,
        linkUpBit: Int? = IosOverflowArea.LINKUP_BIT,
    ): ScanCandidateKind {
        if (serviceUuids.any { it == linkUpService }) return ScanCandidateKind.PRIMARY_SERVICE_UUID
        if (!IosOverflowArea.isOverflowAdvert(appleManufacturerPayload)) return ScanCandidateKind.NOT_LINKUP
        // LINKUP_BIT is null until measured on a real iPhone (docs/notes/ios-overflow-android.md §4):
        // any overflow advert is a candidate then, and GATT decides. A measured bit narrows it.
        if (linkUpBit == null) return ScanCandidateKind.IOS_OVERFLOW
        return if (IosOverflowArea.isBitSet(appleManufacturerPayload, linkUpBit)) {
            ScanCandidateKind.IOS_OVERFLOW
        } else {
            ScanCandidateKind.NOT_LINKUP
        }
    }

    fun isLinkUpCandidate(
        serviceUuids: Collection<UUID>,
        appleManufacturerPayload: ByteArray?,
        linkUpService: UUID = BleSpec.SERVICE_LINKUP,
        linkUpBit: Int? = IosOverflowArea.LINKUP_BIT,
    ): Boolean = classify(serviceUuids, appleManufacturerPayload, linkUpService, linkUpBit).isLinkUp

    /**
     * The rule Android used before cefc2ff4: match the primary service UUID only. This is exactly
     * what made the radar one-way (an iPhone locked/backgrounded advertises no service UUID), so it
     * is kept for the regression test and must never be used to decide production scan results.
     */
    fun legacyServiceUuidOnly(
        serviceUuids: Collection<UUID>,
        linkUpService: UUID = BleSpec.SERVICE_LINKUP,
    ): Boolean = serviceUuids.any { it == linkUpService }

    /**
     * The iOS central rule (`LinkUpBLEManager.didDiscover`): the peer is a LinkUp peer when
     * `SERVICE_LINKUP` appears in `CBAdvertisementDataServiceUUIDsKey` *or* in
     * `CBAdvertisementDataOverflowServiceUUIDsKey`. Android never uses the overflow area, so iOS
     * sees the S24 in every app state; that half of the pair was never broken.
     */
    fun iosCentralAccepts(
        advertisedServiceUuids: Collection<UUID>,
        overflowServiceUuids: Collection<UUID>,
        linkUpService: UUID = BleSpec.SERVICE_LINKUP,
    ): Boolean = advertisedServiceUuids.any { it == linkUpService } ||
        overflowServiceUuids.any { it == linkUpService }
}
