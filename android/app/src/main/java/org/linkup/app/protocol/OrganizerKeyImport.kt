package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * AUDIT-2 (e9d18722): importing an organizer Ed25519 key from a QR code is a security decision, so it
 * is never silent:
 *  - the attendee sees the organizer label + key fingerprint and has to confirm;
 *  - an existing key_id is never replaced by a different pk without an explicit "replaces X" warning
 *    (a QR printed on a poster used to be able to hijack key_id 1);
 *  - confirmed imports are persisted, so they survive a restart (iOS parity:
 *    `AppState.persistScannedOrganizerKey`).
 */
sealed class OrgKeyImportPlan {
    abstract val key: OrganizerKey

    /** Nothing is stored under this key_id yet. */
    data class Add(override val key: OrganizerKey) : OrgKeyImportPlan()

    /** The same key_id maps to the same pk already, so importing again would change nothing. */
    data class Unchanged(override val key: OrganizerKey) : OrgKeyImportPlan()

    /** The key_id is already taken by a DIFFERENT pk: importing replaces that organizer identity. */
    data class Replace(override val key: OrganizerKey, val existing: OrganizerKey) : OrgKeyImportPlan()

    /** §7.2 cap of [BleSpec.MAX_ORG_KEYS] reached and this key_id is new. */
    data class StoreFull(override val key: OrganizerKey) : OrgKeyImportPlan()

    /** True for every plan that changes the key table and therefore needs a user decision. */
    val requiresConfirmation: Boolean
        get() = this is Add || this is Replace
}

/** Human-verifiable organizer key fingerprint: the first 8 hex characters of the Ed25519 public key. */
object OrgKeyFingerprint {
    const val LENGTH = 8

    fun of(publicKey: ByteArray): String = publicKey.toLowerHex().take(LENGTH)
}

/** Everything the confirmation dialog shows, so the wording is unit-tested outside the Activity. */
data class OrgKeyImportPrompt(
    val title: String,
    val message: String,
    val confirmLabel: String,
    val isReplacement: Boolean,
)

/**
 * Result of asking the import coordinator about a scanned `linkup://org` payload.
 * [NeedsConfirmation] MUST be answered with [OrganizerKeyImportCoordinator.confirmPending] or
 * [OrganizerKeyImportCoordinator.cancelPending]; the key table is not touched until then.
 */
sealed class OrgKeyImportEvent {
    data class NeedsConfirmation(val prompt: OrgKeyImportPrompt) : OrgKeyImportEvent()
    data class Applied(val message: String, val isError: Boolean = false) : OrgKeyImportEvent()
}

/** Persistence seam for QR-imported organizer keys (bundle keys are re-read from assets). */
interface OrgKeyPersistence {
    fun loadImported(): List<OrganizerKey>
    fun saveImported(keys: List<OrganizerKey>)
}

/**
 * Stores QR-imported organizer keys as `[{"key_id":1,"pk":"…","label":"…"}]`, the same shape as the
 * bundled `org_keys.json`, so [OrgKeyStore.fromJson] can read it back. Writes atomically (`.tmp` + rename).
 */
class FileOrgKeyPersistence(private val file: File) : OrgKeyPersistence {

    override fun loadImported(): List<OrganizerKey> {
        if (!file.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(file.readText(Charsets.UTF_8))
            val out = ArrayList<OrganizerKey>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.getJSONObject(i)
                val keyId = obj.getInt("key_id")
                val pk = obj.getString("pk").hexToBytes()
                if (pk.size != 32) continue
                val label = obj.optString("label", "Organizer #$keyId")
                out.add(OrganizerKey(keyId, pk, label))
            }
            out
        }.getOrDefault(emptyList())
    }

    override fun saveImported(keys: List<OrganizerKey>) {
        runCatching {
            file.parentFile?.mkdirs()
            val arr = JSONArray()
            for (key in keys) {
                arr.put(
                    JSONObject()
                        .put("key_id", key.keyId)
                        .put("pk", key.publicKey.toLowerHex())
                        .put("label", key.label)
                )
            }
            val text = arr.toString()
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(text, Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(text, Charsets.UTF_8)
                tmp.delete()
            }
        }
    }
}

/**
 * Single entry point for organizer-key QR imports on Android.
 *
 * Flow: [requestImport] -> UI shows [OrgKeyImportPrompt] -> [confirmPending] or [cancelPending].
 * Keys confirmed here are written through [OrgKeyPersistence] and restored by [restoreImported].
 */
class OrganizerKeyImportCoordinator(
    private val store: OrgKeyStore,
    private val persistence: OrgKeyPersistence,
) {
    private var pendingPlan: OrgKeyImportPlan? = null
    private val imported = LinkedHashMap<Int, OrganizerKey>()

    /** The plan waiting for a user decision, or null when no dialog should be showing. */
    val pending: OrgKeyImportPlan? get() = pendingPlan

    /** Re-adds persisted imports on service start (restart persistence). */
    fun restoreImported() {
        for (key in persistence.loadImported()) {
            if (store.addOrReplace(key)) {
                imported[key.keyId] = key
            }
        }
    }

    fun requestImport(keyId: Int, publicKey: ByteArray, label: String): OrgKeyImportEvent {
        require(publicKey.size == 32) { "Ed25519 public key must be 32 bytes" }
        val key = OrganizerKey(keyId, publicKey, label.trim().ifBlank { "Organizer #$keyId" })
        return when (val plan = planFor(key)) {
            is OrgKeyImportPlan.Unchanged -> {
                pendingPlan = null
                OrgKeyImportEvent.Applied("Organizer \"${key.label}\" is already added.")
            }
            is OrgKeyImportPlan.StoreFull -> {
                pendingPlan = null
                OrgKeyImportEvent.Applied("Too many organizers saved on this phone.", isError = true)
            }
            is OrgKeyImportPlan.Add -> {
                pendingPlan = plan
                OrgKeyImportEvent.NeedsConfirmation(addPrompt(plan.key))
            }
            is OrgKeyImportPlan.Replace -> {
                pendingPlan = plan
                OrgKeyImportEvent.NeedsConfirmation(replacePrompt(plan.key, plan.existing))
            }
        }
    }

    /** Applies the pending plan after the attendee tapped the confirm button. */
    fun confirmPending(): OrgKeyImportEvent.Applied {
        val plan = pendingPlan ?: return OrgKeyImportEvent.Applied("Nothing to add.", isError = true)
        pendingPlan = null
        if (!store.addOrReplace(plan.key)) {
            return OrgKeyImportEvent.Applied("Too many organizers saved on this phone.", isError = true)
        }
        imported[plan.key.keyId] = plan.key
        persistence.saveImported(imported.values.toList())
        return OrgKeyImportEvent.Applied("Added organizer: ${plan.key.label}.")
    }

    /** Drops the pending plan; the key table and the persisted set stay untouched. */
    fun cancelPending(): Boolean {
        val had = pendingPlan != null
        pendingPlan = null
        return had
    }

    /** Keys this phone has imported through QR (excludes the bundled preload table). */
    fun importedKeys(): List<OrganizerKey> = imported.values.toList()

    private fun planFor(key: OrganizerKey): OrgKeyImportPlan {
        val existing = store.get(key.keyId)
        return when {
            existing == null && store.all().size >= BleSpec.MAX_ORG_KEYS -> OrgKeyImportPlan.StoreFull(key)
            existing == null -> OrgKeyImportPlan.Add(key)
            existing.publicKey.contentEquals(key.publicKey) -> OrgKeyImportPlan.Unchanged(key)
            else -> OrgKeyImportPlan.Replace(key, existing)
        }
    }

    private fun addPrompt(key: OrganizerKey): OrgKeyImportPrompt = OrgKeyImportPrompt(
        title = "Add this organizer?",
        message = "\"${key.label}\"\nKey fingerprint ${OrgKeyFingerprint.of(key.publicKey)}\n\n" +
            "Announcements and stage updates signed with this key will be shown as official. " +
            "Only add a code when you trust where it came from.",
        confirmLabel = "Add",
        isReplacement = false,
    )

    private fun replacePrompt(key: OrganizerKey, existing: OrganizerKey): OrgKeyImportPrompt = OrgKeyImportPrompt(
        title = "Replace this organizer?",
        message = "\"${key.label}\" (fingerprint ${OrgKeyFingerprint.of(key.publicKey)}) " +
            "replaces \"${existing.label}\" " +
            "(fingerprint ${OrgKeyFingerprint.of(existing.publicKey)}).\n\n" +
            "This phone will stop trusting the organizer already saved. " +
            "Only continue if the organizers asked you to.",
        confirmLabel = "Replace",
        isReplacement = true,
    )
}
