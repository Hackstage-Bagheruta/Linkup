package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BleSpec
import java.util.UUID

/**
 * cefc2ff4 regression test: reproduces the one-way radar from the human's physical test.
 *
 * Report: "iPhone sees Android on the radar, but Android does NOT see the iPhone". The iPhone (iOS
 * central) matches `SERVICE_LINKUP` in the primary advert *and* in Apple's overflow-UUID key, so it
 * saw the S24 in every app state. Android (central) matched only the primary service UUID, and a
 * backgrounded / screen-locked iPhone moves the UUID into Apple's overflow area and advertises Apple
 * manufacturer data instead, so the S24 never connected and never read IDENTITY.
 *
 * The fixtures are the adverts as the platforms actually report them; the rules under test are the
 * production decision table [ScanCandidateGate] plus the pre-fix rule it replaced.
 */
class RadarOneWayVisibilityTest {

    /** One BLE advert, limited to the fields the LinkUp scan path reads. */
    private data class Advert(
        val who: String,
        val advertisedServiceUuids: List<UUID>,
        val overflowServiceUuids: List<UUID> = emptyList(),
        val appleManufacturerPayload: ByteArray? = null,
    )

    private val s24 = Advert("S24 (LinkUp, LinkUpGattServer advert)", listOf(BleSpec.SERVICE_LINKUP))

    private val iPhoneForeground =
        Advert("iPhone (LinkUp open, screen on)", listOf(BleSpec.SERVICE_LINKUP))

    /** Locked / backgrounded iPhone: LINKUP is in the overflow area, Apple manufacturer data instead. */
    private val iPhoneLocked = Advert(
        who = "iPhone (locked, LinkUp backgrounded)",
        advertisedServiceUuids = emptyList(),
        appleManufacturerPayload = IosOverflowArea.payloadWithBits(69),
    )

    /** Another app's iOS overflow advert: shares Apple's hash space, carries some other bit. */
    private val bystanderIPhone = Advert(
        who = "bystander iPhone (other app)",
        advertisedServiceUuids = emptyList(),
        appleManufacturerPayload = IosOverflowArea.payloadWithBits(3),
    )

    /** iBeacon (`02 15 ...`) and Continuity (`10 ...`): Apple manufacturer data, not an overflow advert. */
    private val iBeacon = Advert(
        who = "iBeacon",
        advertisedServiceUuids = emptyList(),
        appleManufacturerPayload =
        byteArrayOf(0x02, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
    )

    private fun androidSees(advert: Advert, linkUpBit: Int? = IosOverflowArea.LINKUP_BIT): Boolean =
        ScanCandidateGate.isLinkUpCandidate(
            serviceUuids = advert.advertisedServiceUuids,
            appleManufacturerPayload = advert.appleManufacturerPayload,
            linkUpBit = linkUpBit,
        )

    private fun appleSees(advert: Advert): Boolean = ScanCandidateGate.iosCentralAccepts(
        advertisedServiceUuids = advert.advertisedServiceUuids,
        overflowServiceUuids = advert.overflowServiceUuids,
    )

    @Test
    fun preCefc2ff4RuleIsExactlyTheOneWayRadar() {
        // The half that worked: iOS accepts the S24 whatever app state Android is in.
        assertTrue(appleSees(s24))

        // The half that broke: the UUID-only Android rule matched the S24 and a foreground iPhone,
        // but never a locked iPhone -> "iPhone sees Android, Android does not see the iPhone".
        val legacy = { a: Advert ->
            ScanCandidateGate.legacyServiceUuidOnly(a.advertisedServiceUuids)
        }
        assertTrue(legacy(s24))
        assertTrue(legacy(iPhoneForeground))
        assertFalse("legacy UUID-only rule missed the locked iPhone", legacy(iPhoneLocked))

        // Same table, but with the shipped gate: the asymmetry is gone.
        assertTrue(androidSees(s24))
        assertTrue(androidSees(iPhoneForeground))
        assertTrue("locked iPhone must stay visible to Android", androidSees(iPhoneLocked))
        assertEquals(ScanCandidateKind.PRIMARY_SERVICE_UUID, ScanCandidateGate.classify(s24.advertisedServiceUuids, null))
        assertEquals(
            ScanCandidateKind.IOS_OVERFLOW,
            ScanCandidateGate.classify(iPhoneLocked.advertisedServiceUuids, iPhoneLocked.appleManufacturerPayload),
        )
    }

    @Test
    fun bothDirectionsAreVisibleInEveryAppState() {
        // Two-way visibility, one pair of phones: iOS accepts the S24 whatever app state Android is
        // in (Android always advertises the primary UUID), and Android accepts the iPhone in both of
        // the states the iPhone can advertise in.
        assertTrue("iOS misses ${s24.who}", appleSees(s24))
        assertTrue("Android misses ${iPhoneForeground.who}", androidSees(iPhoneForeground))
        assertTrue("Android misses ${iPhoneLocked.who}", androidSees(iPhoneLocked))

        // An iOS central reports a locked peer's UUID through CBAdvertisementDataOverflowServiceUUIDsKey,
        // which is why that side never had the asymmetry.
        val lockedAsAnIosCentralReportsIt = iPhoneLocked.copy(overflowServiceUuids = listOf(BleSpec.SERVICE_LINKUP))
        assertTrue(appleSees(lockedAsAnIosCentralReportsIt))
    }

    @Test
    fun overflowMatchIsOnlyAHintThatStillNeedsGattConfirmation() {
        // LINKUP_BIT is unmeasured, so every iOS overflow advert is a probe candidate: the identity
        // GATT discovery (not the advert) is what proves SERVICE_LINKUP, hence the AUDIT-6 probe cap.
        assertEquals(ScanCandidateKind.IOS_OVERFLOW, ScanCandidateGate.classify(emptyList(), iPhoneLocked.appleManufacturerPayload))
        assertTrue(ScanCandidateGate.classify(emptyList(), iPhoneLocked.appleManufacturerPayload).requiresGattConfirmation)
        assertFalse(ScanCandidateKind.PRIMARY_SERVICE_UUID.requiresGattConfirmation)
        assertFalse(ScanCandidateKind.NOT_LINKUP.requiresGattConfirmation)
    }

    @Test
    fun measuredBitStopsOtherAppsOverflowAdvertsFromBeingProbed() {
        // Once the LINKUP bit is measured (doc §4), a bystander app's advert is rejected without GATT.
        assertFalse(androidSees(bystanderIPhone, linkUpBit = 69))
        assertTrue(androidSees(iPhoneLocked, linkUpBit = 69))
        // A sharing advert (our bit plus someone else's) still matches.
        val shared = Advert(
            who = "iPhone with two overflow bits",
            advertisedServiceUuids = emptyList(),
            appleManufacturerPayload = IosOverflowArea.payloadWithBits(3, 69, 120),
        )
        assertTrue(androidSees(shared, linkUpBit = 69))
    }

    @Test
    fun appleAdvertsThatAreNotOverflowAreaAreNeverCandidates() {
        // iBeacon / Continuity frames must not burn an identity probe (CAL-3 crowd counting drops them too).
        assertFalse(androidSees(iBeacon))
        assertEquals(ScanCandidateKind.NOT_LINKUP, ScanCandidateGate.classify(emptyList(), iBeacon.appleManufacturerPayload))
        assertEquals(ScanCandidateKind.NOT_LINKUP, ScanCandidateGate.classify(emptyList(), null))
        assertFalse(ScanCandidateGate.classify(emptyList(), null).isLinkUp)
    }
}
