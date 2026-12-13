package org.linkup.app.protocol

import kotlin.math.PI
import kotlin.math.cos

/**
 * HEAT-GRID v2 (b14b6cd9): the heatmap is a global ~50 m grid instead of the 32 fixed Nibiru zones.
 *
 * Exact Kotlin port of `core/heatmap/grid.mjs` for the CLIENT surface: cell geometry/ids, the v2 payload
 * encoder/decoder and `lookupCell`. `aggregateCells` stays server-side (the phone never aggregates reports);
 * the v2 vectors for it are replayed by the core/server suites, not here.
 *
 * Cell ids are pure integer arithmetic on the wire's own micro-degree integers — no projection, no
 * trigonometric round trip — so every platform produces bit-identical ids.
 *
 *   latCell = floor(latE6 / 450)
 *   lonCell = floor(lonE6 / 450)
 *   cellId  = (latCell + 200_000) * 800_000 + (lonCell + 400_000)
 *
 * The domain is HALF-OPEN (`[-90e6, +90e6)` × `[-180e6, +180e6)`), so a fix exactly on a shared edge belongs
 * to the north/east cell and the last cell box ends exactly at the excluded edge of the world.
 */
object HeatGrid {
    /** v2 payload version byte; v1 frames keep 0x01 and are rejected by a v2 reader. */
    const val PAYLOAD_VERSION = 2

    /** BCAST payload kind for HEATMAP (same as v1). */
    const val KIND_HEATMAP = 0x06

    /** Cell edge in micro-degrees: 450 µ° = 0.00045° ≈ 50.09 m of latitude. */
    const val MICRO_DEG_PER_CELL = 450L

    const val LAT_CELL_MIN = -200_000L
    const val LAT_CELL_MAX = 199_999L
    const val LON_CELL_MIN = -400_000L
    const val LON_CELL_MAX = 399_999L

    /** Packing radix: exactly the number of longitude cells, so ids are dense and order-stable. */
    const val LON_SPAN = 800_000L

    /** Bumped if the packing ever changes; carried in the vectors, never on the wire. */
    const val CELL_ID_SCHEME = 1

    /** Privacy floor, shared with v1 so there is one number, not two. */
    const val MIN_REPORTERS = 3

    const val WINDOW_SEC = 180L
    const val ORGANIZER_FRESH_SEC = 900L
    const val ORGANIZER_FUTURE_SKEW_SEC = 60L

    /** 8-byte header + 6 bytes per cell, at most 16 cells per frame. */
    const val MAX_CELLS_PER_PAYLOAD = 16
    const val PAYLOAD_HEADER_LEN = 8
    const val CELL_RECORD_LEN = 6

    const val MAX_LEVEL = 4

    /** Reader-only "no level" sentinel; a v2 encoder never writes it (0..4 only). */
    const val NO_LEVEL = 0x0F

    /** Reporter-count buckets for the low nibble: 3,4,5,6,7,8,9,10+. */
    val REPORTER_BUCKETS = listOf(3, 4, 5, 6, 7, 8, 9, 10)

    data class Cell(val latCell: Long, val lonCell: Long, val cellId: Long)

    data class Bbox(
        val latCell: Long,
        val lonCell: Long,
        val minLatE6: Long,
        val maxLatE6: Long,
        val minLonE6: Long,
        val maxLonE6: Long,
        val centerLat: Double,
        val centerLon: Double,
    )

    data class CellSize(val latM: Double, val lonM: Double)

    /** One cell record as it appears on the wire. [level] is null only for the reader's 0x0F sentinel. */
    data class PayloadCell(val cellId: Long, val level: Int?, val reporterBucket: Int)

    sealed class DecodeResult {
        data class Ok(val keyId: Int, val snapshotAt: Long, val cells: List<PayloadCell>) : DecodeResult()
        data class Error(val reason: String) : DecodeResult()
    }

    /** What the UI should draw for one cell: `no_data`, `insufficient`, or `ok` with a level. */
    data class AggregatedCell(
        val cellId: Long,
        val status: String,
        val level: Int?,
        val reporters: Int,
        val reporterBucket: Int?,
        val inlierCount: Int = 0,
        val rejectedCount: Int = 0,
        val organizer: Boolean = false,
    )

    data class Aggregation(val cells: List<AggregatedCell>)

    data class CellLookup(
        val status: String,
        val level: Int?,
        val reporters: Int,
        val reporterBucket: Int?,
    )

    /** JS `Math.floor(a / b)` for the negative half of the planet. */
    private fun floorDiv(a: Long, b: Long): Long {
        val q = a / b
        return if (a % b != 0L && ((a < 0) != (b < 0))) q - 1 else q
    }

    private fun isValidE6(value: Long, limit: Long): Boolean = value in -limit until limit

    fun cellOf(latE6: Long, lonE6: Long): Cell {
        require(isValidE6(latE6, 90_000_000L)) {
            "cellOf: latitude $latE6 is not an integer µ° in [-90e6, 90e6)"
        }
        require(isValidE6(lonE6, 180_000_000L)) {
            "cellOf: longitude $lonE6 is not an integer µ° in [-180e6, 180e6)"
        }
        val latCell = floorDiv(latE6, MICRO_DEG_PER_CELL)
        val lonCell = floorDiv(lonE6, MICRO_DEG_PER_CELL)
        return Cell(latCell, lonCell, packCell(latCell, lonCell))
    }

    fun cellIdOf(latE6: Long, lonE6: Long): Long = cellOf(latE6, lonE6).cellId

    fun packCell(latCell: Long, lonCell: Long): Long {
        require(latCell in LAT_CELL_MIN..LAT_CELL_MAX) { "packCell: latCell $latCell out of range" }
        require(lonCell in LON_CELL_MIN..LON_CELL_MAX) { "packCell: lonCell $lonCell out of range" }
        return (latCell - LAT_CELL_MIN) * LON_SPAN + (lonCell - LON_CELL_MIN)
    }

    fun unpackCell(cellId: Long): Cell {
        require(cellId >= 0L) { "unpackCell: $cellId is not a cell id" }
        val lonOffset = cellId % LON_SPAN
        val latOffset = (cellId - lonOffset) / LON_SPAN
        val latCell = latOffset + LAT_CELL_MIN
        val lonCell = lonOffset + LON_CELL_MIN
        require(latCell <= LAT_CELL_MAX && lonCell <= LON_CELL_MAX) { "unpackCell: $cellId is out of range" }
        return Cell(latCell, lonCell, cellId)
    }

    /** Half-open cell box: a fix at [Bbox.maxLatE6] is NOT in this cell. */
    fun cellBbox(cellId: Long): Bbox {
        val cell = unpackCell(cellId)
        val minLatE6 = cell.latCell * MICRO_DEG_PER_CELL
        val minLonE6 = cell.lonCell * MICRO_DEG_PER_CELL
        return Bbox(
            latCell = cell.latCell,
            lonCell = cell.lonCell,
            minLatE6 = minLatE6,
            maxLatE6 = minLatE6 + MICRO_DEG_PER_CELL,
            minLonE6 = minLonE6,
            maxLonE6 = minLonE6 + MICRO_DEG_PER_CELL,
            centerLat = (minLatE6 + MICRO_DEG_PER_CELL / 2.0) / 1_000_000.0,
            centerLon = (minLonE6 + MICRO_DEG_PER_CELL / 2.0) / 1_000_000.0,
        )
    }

    /** Rough metric size of a cell at a latitude, for the UI's honesty about resolution. */
    fun cellSizeMetersAt(latDeg: Double): CellSize {
        val sizeDeg = MICRO_DEG_PER_CELL / 1_000_000.0
        val latM = sizeDeg * 111_320.0
        val lonM = sizeDeg * 111_320.0 * cos(latDeg * PI / 180.0)
        return CellSize(latM = latM, lonM = lonM)
    }

    /**
     * Encodes a v2 payload. Refuses every state that is not a cleared aggregate: no cells, >16 cells, a null
     * level (0x0F is the reader's sentinel, never written), a bucket outside 0..7, unsorted/duplicate ids.
     */
    fun encodeGridPayload(
        cells: List<PayloadCell>,
        keyId: Int = 1,
        snapshotAt: Long = 0L,
    ): ByteArray {
        require(cells.isNotEmpty()) { "encodeGridPayload: needs at least one cell" }
        require(cells.size <= MAX_CELLS_PER_PAYLOAD) {
            "encodeGridPayload: ${cells.size} cells, max $MAX_CELLS_PER_PAYLOAD"
        }
        require(keyId in 1..8) { "encodeGridPayload: key_id $keyId not in 1..8" }
        require(snapshotAt in 0L..0xffffffffL) { "encodeGridPayload: snapshot_at $snapshotAt not a u32" }
        for (i in 1 until cells.size) {
            require(cells[i].cellId > cells[i - 1].cellId) {
                "encodeGridPayload: cells must be unique and sorted by cell id"
            }
        }
        for (cell in cells) {
            require(cell.level != null && cell.level in 0..MAX_LEVEL) {
                "encodeGridPayload: cell ${cell.cellId} level ${cell.level} not an integer in 0..$MAX_LEVEL"
            }
            require(cell.reporterBucket in 0 until REPORTER_BUCKETS.size) {
                "encodeGridPayload: cell ${cell.cellId} reporterBucket ${cell.reporterBucket} " +
                    "not an integer in 0..${REPORTER_BUCKETS.size - 1}"
            }
        }

        val out = ByteArray(PAYLOAD_HEADER_LEN + CELL_RECORD_LEN * cells.size)
        out[0] = keyId.toByte()
        out[1] = KIND_HEATMAP.toByte()
        out[2] = PAYLOAD_VERSION.toByte()
        out[3] = ((snapshotAt ushr 24) and 0xff).toByte()
        out[4] = ((snapshotAt ushr 16) and 0xff).toByte()
        out[5] = ((snapshotAt ushr 8) and 0xff).toByte()
        out[6] = (snapshotAt and 0xff).toByte()
        out[7] = cells.size.toByte()
        cells.forEachIndexed { index, cell ->
            val at = PAYLOAD_HEADER_LEN + index * CELL_RECORD_LEN
            val id = cell.cellId
            out[at] = ((id ushr 32) and 0xff).toByte()
            out[at + 1] = ((id ushr 24) and 0xff).toByte()
            out[at + 2] = ((id ushr 16) and 0xff).toByte()
            out[at + 3] = ((id ushr 8) and 0xff).toByte()
            out[at + 4] = (id and 0xff).toByte()
            val level = cell.level ?: error("validated above")
            out[at + 5] = (((level and 0x0f) shl 4) or (cell.reporterBucket and 0x0f)).toByte()
        }
        return out
    }

    /** Decodes a v2 payload; every malformed field is a named rejection, never a guess. */
    fun decodeGridPayload(bytes: ByteArray): DecodeResult {
        if (bytes.size < PAYLOAD_HEADER_LEN) return DecodeResult.Error("too_short")
        val keyId = bytes[0].toInt() and 0xff
        if (keyId == 0) return DecodeResult.Error("key_id_zero")
        if (keyId > 8) return DecodeResult.Error("key_id_range")
        if ((bytes[1].toInt() and 0xff) != KIND_HEATMAP) return DecodeResult.Error("wrong_kind")
        if ((bytes[2].toInt() and 0xff) != PAYLOAD_VERSION) return DecodeResult.Error("wrong_version")
        val snapshotAt = ((bytes[3].toLong() and 0xff) shl 24) or
            ((bytes[4].toLong() and 0xff) shl 16) or
            ((bytes[5].toLong() and 0xff) shl 8) or
            (bytes[6].toLong() and 0xff)
        val count = bytes[7].toInt() and 0xff
        if (count == 0 || count > MAX_CELLS_PER_PAYLOAD) return DecodeResult.Error("cell_count_range")
        if (bytes.size != PAYLOAD_HEADER_LEN + CELL_RECORD_LEN * count) {
            return DecodeResult.Error("payload_len_mismatch")
        }

        val cells = ArrayList<PayloadCell>(count)
        for (i in 0 until count) {
            val at = PAYLOAD_HEADER_LEN + i * CELL_RECORD_LEN
            val b0 = bytes[at].toInt() and 0xff
            if (b0 and 0x80 != 0) return DecodeResult.Error("reserved_bit_set")
            val id = ((b0.toLong() and 0x7f) shl 32) or
                ((bytes[at + 1].toLong() and 0xff) shl 24) or
                ((bytes[at + 2].toLong() and 0xff) shl 16) or
                ((bytes[at + 3].toLong() and 0xff) shl 8) or
                (bytes[at + 4].toLong() and 0xff)
            val packed = bytes[at + 5].toInt() and 0xff
            val level = (packed shr 4) and 0x0f
            val bucket = packed and 0x0f
            if (level > MAX_LEVEL && level != NO_LEVEL) return DecodeResult.Error("bad_level")
            if (bucket >= REPORTER_BUCKETS.size) return DecodeResult.Error("bad_reporter_bucket")
            if (cells.isNotEmpty() && id <= cells.last().cellId) {
                return DecodeResult.Error("cells_not_ascending")
            }
            cells.add(PayloadCell(cellId = id, level = if (level == NO_LEVEL) null else level, reporterBucket = bucket))
        }
        return DecodeResult.Ok(keyId = keyId, snapshotAt = snapshotAt, cells = cells)
    }

    /** The three-way UI answer; a missing cell must never render as a cold one. */
    fun lookupCell(aggregation: Aggregation?, cellId: Long): CellLookup {
        val hit = aggregation?.cells?.firstOrNull { it.cellId == cellId }
            ?: return CellLookup(status = "no_data", level = null, reporters = 0, reporterBucket = null)
        return CellLookup(
            status = hit.status,
            level = hit.level,
            reporters = hit.reporters,
            reporterBucket = hit.reporterBucket,
        )
    }
}
