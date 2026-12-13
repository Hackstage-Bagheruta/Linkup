package org.linkup.app.protocol

import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * PRIV-KEYLINK (task 4087ee3d, docs/spec/HEAT.md §3.1): the crowd uplink key is derived one-way
 * from the LOW-6 anonymous report seed so the server cannot correlate crowd uplinks (`POST /crowd`,
 * `POST /grid`) with issue reports (`REPORT`/`VOTE`) by public key.
 *
 * Derivation (RFC 5869 HKDF-SHA256):
 *   PRK        = HMAC-SHA256(key = 32 * 0x00, data = report_seed (32 B))
 *   crowd_seed = HMAC-SHA256(key = PRK, data = ASCII("linkup-crowd-key-v1") || 0x01)
 *   crowd_key  = RFC 8032 Ed25519 key pair from crowd_seed
 */
object CrowdKey {
    const val HKDF_HASH: String = "sha256"
    const val HKDF_INFO: String = "linkup-crowd-key-v1"
    const val SEED_BYTES: Int = 32

    private val HKDF_SALT: ByteArray = ByteArray(SEED_BYTES)
    private val HKDF_INFO_BYTES: ByteArray = HKDF_INFO.toByteArray(Charsets.US_ASCII)
    private val LOWERCASE_HEX_64 = Regex("^[0-9a-f]{64}$")

    data class KeyPair(val seed: ByteArray, val publicKey: ByteArray)

    /** Derives the 32-byte crowd Ed25519 seed from a 32-byte anonymous report seed. */
    fun deriveCrowdSeed(reportSeed: ByteArray): ByteArray {
        require(reportSeed.size == SEED_BYTES) {
            "report seed must be $SEED_BYTES bytes, got ${reportSeed.size}"
        }
        val prk = hmacSha256(HKDF_SALT, reportSeed)
        val expandInput = ByteArray(HKDF_INFO_BYTES.size + 1)
        System.arraycopy(HKDF_INFO_BYTES, 0, expandInput, 0, HKDF_INFO_BYTES.size)
        expandInput[HKDF_INFO_BYTES.size] = 0x01
        return hmacSha256(prk, expandInput)
    }

    /** Derives the 64-char lowercase hex crowd seed from a 64-char lowercase hex report seed. */
    fun deriveCrowdSeedHex(reportSeedHex: String): String {
        require(LOWERCASE_HEX_64.matches(reportSeedHex)) {
            "report seed must be 64 lowercase hex chars"
        }
        return toLowerHex(deriveCrowdSeed(fromHex(reportSeedHex)))
    }

    /** Derives the Ed25519 crowd key pair (seed + 32-byte public key) from a 32-byte report seed. */
    fun crowdKeyFromReportSeed(reportSeed: ByteArray): KeyPair {
        val seed = deriveCrowdSeed(reportSeed)
        val pk = Ed25519Crypto.publicKeyFromSeed(seed)
        return KeyPair(seed = seed, publicKey = pk)
    }

    /** HEAT.md §3.1: SHA-256(install_pubkey)[0..8] must not be all-00 or all-ff. */
    fun isUsableInstallPubkey(publicKey: ByteArray): Boolean {
        require(publicKey.size == SEED_BYTES) {
            "public key must be $SEED_BYTES bytes, got ${publicKey.size}"
        }
        return Ed25519Crypto.orgSrcId(publicKey).isValidUserId()
    }

    private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    private fun fromHex(hex: String): ByteArray {
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
        return out
    }

    private fun toLowerHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
}
