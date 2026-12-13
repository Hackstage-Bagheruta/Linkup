package org.linkup.app.ble

import android.content.SharedPreferences
import org.linkup.app.protocol.LocationSharingEngine

/**
 * RADAR-3 §4/§5: persists the per-key-fingerprint LOC tx/rx sequence numbers.
 * The tx sequence is written BEFORE the frame is sent, so a crash never reuses a seq.
 * Coordinates never go here — only monotonically increasing counters.
 */
class SharedPrefsLocSequenceStore(
    private val prefs: SharedPreferences,
) : LocationSharingEngine.SequenceStore {
    override fun loadTx(keyFingerprintHex: String): Long = prefs.getLong("tx_$keyFingerprintHex", 0L)

    override fun saveTx(keyFingerprintHex: String, seq: Long) {
        prefs.edit().putLong("tx_$keyFingerprintHex", seq).apply()
    }

    override fun loadRx(keyFingerprintHex: String): Long = prefs.getLong("rx_$keyFingerprintHex", 0L)

    override fun saveRx(keyFingerprintHex: String, seq: Long) {
        prefs.edit().putLong("rx_$keyFingerprintHex", seq).apply()
    }
}
