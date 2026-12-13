package org.linkup.app.protocol

/**
 * ORG-ANDROID (task `4971d189`): device enroll, frozen by
 * `docs/ops/ORGANIZER-PLATFORM.md` §5.0 @ d67ef9d.
 *
 * `POST /device/v1/enroll` proves the phone holds the private key for the pubkey it will use as its
 * bearer token, **once per install, before the first frame post**:
 *
 * ```
 * signed_bytes = "linkup-device-enroll-v1" || install_pubkey(32)      = 55 bytes
 * ```
 *
 * Ed25519 pure (RFC 8032, no prehash, no context), exactly like every other signature in the
 * product. The ASCII domain string keeps enroll **domain-separated**: LOW-6 frames sign
 * `header || payload` with no ASCII domain and the HEAT uplink signs `"linkup-heat-up-v1" || …`, so
 * an enroll signature can never be replayed as a frame and a frame signature can never be replayed
 * as an enroll. No timestamp, no nonce and no frame header take part in the preimage.
 *
 * The key is the LOW-6 §5 anonymous per-install reporting key ([ReportProtocol] /
 * `AnonymousReportKeyStore`): one install identity, no new secret, no account.
 */
object OrgEnroll {
    /** ASCII domain string (`linkup-device-enroll-v1`, 23 bytes). */
    const val DOMAIN = "linkup-device-enroll-v1"

    /** `"linkup-device-enroll-v1"(23) + pubkey(32)` = 55 bytes — the only thing signed. */
    const val PREIMAGE_LEN = 23 + 32

    const val SIGNATURE_LEN = BleSpec.SIGNATURE_SIZE

    /** `POST /device/v1/enroll` — the only enroll route the platform serves (§5.0). */
    const val PATH_ENROLL = "/device/v1/enroll"

    /** JSON keys of the enroll body (§5.0). Nothing else is sent. */
    const val KEY_INSTALL_PUBKEY = "install_pubkey"
    const val KEY_SIG = "sig"

    /** Exact signed bytes for an install public key. */
    fun preimage(publicKey32: ByteArray): ByteArray {
        require(publicKey32.size == 32) { "install pubkey must be 32 bytes, got ${publicKey32.size}" }
        val domain = DOMAIN.toByteArray(Charsets.US_ASCII)
        check(domain.size == 23) { "domain string must be 23 bytes" }
        val out = ByteArray(PREIMAGE_LEN)
        System.arraycopy(domain, 0, out, 0, domain.size)
        System.arraycopy(publicKey32, 0, out, domain.size, 32)
        return out
    }

    /** 64-byte Ed25519 signature over [preimage] with the install seed. */
    fun sign(seed32: ByteArray): ByteArray =
        Ed25519Crypto.sign(seed32, preimage(Ed25519Crypto.publicKeyFromSeed(seed32)))

    /** 64 lowercase hex chars: the install pubkey, which **is** the bearer token (§3, §5.0). */
    fun publicKeyHex(seed32: ByteArray): String = Ed25519Crypto.publicKeyFromSeed(seed32).toLowerHex()

    /** Signature over [publicKey32] — used by the server-side vectors and by the unit tests. */
    fun verify(publicKey32: ByteArray, signature64: ByteArray): Boolean =
        Ed25519Crypto.verify(publicKey32, preimage(publicKey32), signature64)
}
