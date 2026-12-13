package org.linkup.app.ble

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IosOverflowAreaTest {
    private fun hex(s: String): ByteArray =
        s.split(" ").filter { it.isNotEmpty() }.map { it.toInt(16).toByte() }.toByteArray()

    @Test
    fun bitNumberingIsLsbFirstPerByte() {
        // Position p -> byte p / 8, mask 1 << (p % 8) (docs/notes/ios-overflow-android.md §2).
        assertArrayEquals(hex("01 01 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"), IosOverflowArea.payloadWithBits(0))
        assertArrayEquals(hex("01 80 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"), IosOverflowArea.payloadWithBits(7))
        assertArrayEquals(hex("01 00 01 00 00 00 00 00 00 00 00 00 00 00 00 00 00"), IosOverflowArea.payloadWithBits(8))
        // Bit 69 (Apple Watch setup bit in Young's table) -> byte 8, mask 0x20.
        assertArrayEquals(hex("01 00 00 00 00 00 00 00 00 20 00 00 00 00 00 00 00"), IosOverflowArea.payloadWithBits(69))
        // Young's write-up: a final byte of 0x80 is "the very last bit" = position 127.
        assertArrayEquals(hex("01 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 80"), IosOverflowArea.payloadWithBits(127))
    }

    @Test
    fun bitsRoundTrip() {
        val bits = listOf(0, 5, 63, 64, 69, 100, 127)
        val payload = IosOverflowArea.payloadWithBits(*bits.toIntArray())
        assertEquals(bits, IosOverflowArea.bitsOf(payload))
        for (b in 0 until IosOverflowArea.BIT_COUNT) {
            assertEquals("bit $b", b in bits, IosOverflowArea.isBitSet(payload, b))
        }
    }

    @Test
    fun recognisesOnlyOverflowAdverts() {
        assertTrue(IosOverflowArea.isOverflowAdvert(IosOverflowArea.payloadWithBits(3)))
        // iBeacon (02 15 ...), Nearby/Handoff-style types, short or missing payloads are not overflow adverts.
        assertFalse(IosOverflowArea.isOverflowAdvert(hex("02 15 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        assertFalse(IosOverflowArea.isOverflowAdvert(hex("10 05 01 18 00 00 00")))
        assertFalse(IosOverflowArea.isOverflowAdvert(hex("01 00 00")))
        assertFalse(IosOverflowArea.isOverflowAdvert(null))
        assertFalse(IosOverflowArea.isBitSet(hex("02 15 ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff"), 0))
        assertEquals(emptyList<Int>(), IosOverflowArea.bitsOf(hex("01 00")))
    }

    @Test
    fun linkUpBitIsUnmeasuredSoFilterMatchesAnyOverflowAdvert() {
        // Apple's UUID -> bit hash is unpublished: the bit must be measured on a real iPhone (doc §4).
        assertNull(IosOverflowArea.LINKUP_BIT)
        val f = IosOverflowArea.scanFilter()
        assertArrayEquals(byteArrayOf(0x01), f.data)
        assertArrayEquals(byteArrayOf(0xFF.toByte()), f.mask)
        assertEquals(0x004C, IosOverflowArea.APPLE_COMPANY_ID)
    }

    @Test
    fun filterForAMeasuredBitMasksTypeAndThatBitOnly() {
        val f = IosOverflowArea.scanFilter(69)
        assertEquals(IosOverflowArea.PAYLOAD_BYTES, f.data.size)
        assertEquals(f.data.size, f.mask.size)
        assertArrayEquals(hex("ff 00 00 00 00 00 00 00 00 20 00 00 00 00 00 00 00"), f.mask)
        assertArrayEquals(hex("01 00 00 00 00 00 00 00 00 20 00 00 00 00 00 00 00"), f.data)
        // Other apps' bits must not stop the match: (advert AND mask) == (data AND mask).
        val advert = IosOverflowArea.payloadWithBits(3, 69, 120)
        for (i in f.data.indices) {
            assertEquals((f.data[i].toInt() and f.mask[i].toInt()), (advert[i].toInt() and f.mask[i].toInt()))
        }
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsOutOfRangeBits() {
        IosOverflowArea.payloadWithBits(128)
    }
}
