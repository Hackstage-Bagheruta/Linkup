package org.linkup.app.protocol

import org.junit.Assert.*
import org.junit.Test

class HeatmapProtocolTest {
    private fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun canonicalFrameDecodesAndRoundTrips() {
        val raw = bytes("010300000200a1a2a3a4a5a6a7a86b1d91e0012c21fe31dfa154a261ffffffffffffffff00180106016b1d91e02042fffff1ffffffffffffffffffffffffc768078529b41f8a2ee0272e788c1cc1852d85ba4aa88320acb8ce457bc0e0685b2f5b4647d5babd6bd0d6835516f320941d8f8f4729fec7df2184767fb08c07")
        val result = FrameCodec.decode(raw)
        assertTrue(result is FrameDecodeResult.Ok)
        val frame = (result as FrameDecodeResult.Ok).frame
        assertArrayEquals(raw, FrameCodec.encode(frame))
        val snapshot = HeatmapProtocol.decodePayload(frame.payload, frame.createdAt)!!
        assertEquals(32, snapshot.levels.size)
        assertEquals(listOf(4, 2, null, null, null, null, null, 1), snapshot.levels.take(8))
    }

    @Test fun rejectsInvalidNibblesPaddingTimestampAndKey() {
        val valid = bytes("0106016b1d91e003420f")
        val timestamp = 1797100000L
        assertNotNull(HeatmapProtocol.decodePayload(valid, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid, timestamp + 1))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[0] = 0 }, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[8] = 0x52 }, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[9] = 0x00 }, timestamp))
    }
}
