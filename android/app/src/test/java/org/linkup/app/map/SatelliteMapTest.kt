package org.linkup.app.map

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.security.MessageDigest

class SatelliteMapTest {
    @Test fun bundledImageMatchesGeoreferencedMetadataAndIsLocal() {
        val directory = File("../../fixtures/map/satellite")
        val json = directory.resolve("nibiru_sentinel2.json").readText()
        val metadata = SatelliteMap.parse(json)!!
        val manifest = JSONObject(json)
        val image = directory.resolve(metadata.image).readBytes()
        assertTrue(image.size > 2 && image[0] == 0xff.toByte() && image[1] == 0xd8.toByte())
        assertEquals(manifest.getString("sha256"), MessageDigest.getInstance("SHA-256").digest(image).joinToString("") { "%02x".format(it.toInt() and 0xff) })
        assertEquals(4, metadata.corners.size)
        assertTrue(metadata.corners[0].first > metadata.corners[3].first)
        assertTrue(metadata.corners[0].second < metadata.corners[1].second)
        assertTrue(metadata.attribution.contains("Copernicus Sentinel"))
        assertFalse(metadata.image.contains("://"))
        assertFalse(MapStyleBuilder.buildOfflineBaseStyleJson(true).contains("http://"))
        assertFalse(MapStyleBuilder.buildOfflineBaseStyleJson(true).contains("https://"))
    }

    @Test fun rejectsRemoteOrInvalidMetadata() {
        val json = File("../../fixtures/map/satellite/nibiru_sentinel2.json").readText()
        assertNull(SatelliteMap.parse(JSONObject(json).put("image", "https://example.com/image.jpg").toString()))
        assertNull(SatelliteMap.parse(JSONObject(json).put("projection", "EPSG:4326").toString()))
    }
}
