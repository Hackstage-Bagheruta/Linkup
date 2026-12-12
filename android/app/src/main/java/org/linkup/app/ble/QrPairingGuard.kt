package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8

/**
 * AUDIT-3 (f1759522): why a scanned LinkUp QR code may or may not become a friend.
 *
 * The pairing screens scan a friend's QR, which carries their `user_id` (and, for v2 codes, their
 * location keys). Before this guard, scanning your own code could add yourself as a friend, and a
 * v1 code from an old install could be accepted silently. The decisions and the exact user-facing
 * strings live here, in a pure class with no Android imports, so they are unit-tested on the JVM
 * ([QrPairingGuardTest]).
 */
enum class QrAdmission(val message: String?) {
    /** The QR belongs to a valid v2 peer that published location keys: pair with them. */
    OK(null),

    /** The scanned code is our own `user_id`: never pair with ourselves. */
    SELF("That's your own LinkUp QR code"),

    /**
     * The code is a pre-v2 code, or a v2 code that carried no location keys. A keyless v2 code must
     * not become a friend, because messages and location sharing would silently fail.
     */
    LEGACY_V1("Ask your friend to update LinkUp"),

    /** The code does not name a valid `user_id` (all zero or broadcast): not a person. */
    INVALID(null),
}

/**
 * Pure admission table for scanned LinkUp QR codes. No Android BLE types, so it is unit-tested on
 * the JVM ([QrPairingGuardTest]). The call sites in `MainActivity` (QR checkbox) and
 * `LinkUpBleService` (reject our own scan before `pairFriend`) are wired in RADAR-6c Phase 2.
 */
object QrPairingGuard {

    /**
     * Decides what one scanned QR code is allowed to do.
     *
     * Order matters: an invalid/zero id is rejected first, then a code that names our own
     * `user_id` is [QrAdmission.SELF] even if it is also v1 or keyless (we do not want a "update
     * your friend's app" hint for our own code), then any non-v2 code is [QrAdmission.LEGACY_V1],
     * then a v2 code that explicitly has no location keys is [QrAdmission.LEGACY_V1] too.
     *
     * @param scannedUserId the `user_id` read from the scanned QR
     * @param ownUserId our own `user_id`
     * @param isV2 whether the scanned QR uses the v2 (location-keys) payload
     * @param hasLocationKeys `null` when the payload does not say; only an explicit `false` is
     *   treated as keyless, so older callers keep working
     */
    fun admit(
        scannedUserId: Bytes8,
        ownUserId: Bytes8,
        isV2: Boolean,
        hasLocationKeys: Boolean? = null,
    ): QrAdmission {
        if (!scannedUserId.isValidUserId() || !ownUserId.isValidUserId()) return QrAdmission.INVALID
        if (scannedUserId == ownUserId) return QrAdmission.SELF
        if (!isV2) return QrAdmission.LEGACY_V1
        if (hasLocationKeys == false) return QrAdmission.LEGACY_V1
        return QrAdmission.OK
    }

    /**
     * Whether the "show a v1 QR code" option is offered when creating a code. Decision per AUDIT-3:
     * hide the v1 checkbox in release builds and keep it debug-only, so v1 codes can still be
     * exercised in development but are not handed out to users.
     */
    fun showLegacyV1QrOption(isDebug: Boolean): Boolean = isDebug
}
