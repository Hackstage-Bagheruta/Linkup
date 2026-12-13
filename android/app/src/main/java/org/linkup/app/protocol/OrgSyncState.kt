package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * ORG-ANDROID (task `4971d189`): the resumable state of LOW-6 §6 frame sync.
 *
 * Everything the sync needs in order to behave the same after Android kills the service is in this
 * one small document:
 *
 * - `report_since` — the `?since=` cursor of `GET /device/v1/reports/active` (newest `created_at`
 *   the server showed us), so a restart does not re-download the whole venue;
 * - `announcement_since` — the `?since=` cursor of `GET /device/v1/announcements`;
 * - `seen_announcement_ids` — the msg_ids already rendered, so a re-poll cannot re-announce or
 *   re-banner an announcement the user has already seen (bounded by the caller);
 * - `enrolled` — whether `POST /device/v1/enroll` succeeded for this install (§5.0: once per
 *   install, before the first frame post). The bearer is the install pubkey, so this flag only
 *   avoids repeating a signature the server already accepted.
 *
 * The outbox has its own document ([OrgOutboxPersistence]); both are JSON written through a temp
 * file + rename so a kill mid-write cannot truncate them.
 */
data class OrgSyncState(
    val reportSinceSec: Long = 0L,
    val announcementSinceSec: Long = 0L,
    val seenAnnouncementIds: List<String> = emptyList(),
    val enrolled: Boolean = false,
)

object OrgSyncStateCodec {
    fun encode(state: OrgSyncState): String {
        val seen = JSONArray()
        for (id in state.seenAnnouncementIds) seen.put(id)
        return JSONObject()
            .put("v", 1)
            .put("report_since", state.reportSinceSec)
            .put("announcement_since", state.announcementSinceSec)
            .put("seen_announcement_ids", seen)
            .put("enrolled", state.enrolled)
            .toString()
    }

    /** Never throws: a corrupt document degrades to a fresh state rather than a crash. */
    fun decode(text: String?): OrgSyncState {
        if (text.isNullOrBlank()) return OrgSyncState()
        val obj = runCatching { JSONObject(text) }.getOrNull() ?: return OrgSyncState()
        val seen = ArrayList<String>()
        val arr = obj.optJSONArray("seen_announcement_ids") ?: JSONArray()
        for (i in 0 until arr.length()) {
            val id = arr.optString(i, "")
            if (id.isNotEmpty()) seen.add(id)
        }
        return OrgSyncState(
            reportSinceSec = obj.optLong("report_since", 0L).coerceAtLeast(0L),
            announcementSinceSec = obj.optLong("announcement_since", 0L).coerceAtLeast(0L),
            seenAnnouncementIds = seen,
            enrolled = obj.optBoolean("enrolled", false),
        )
    }
}

/** Restart-safety hook of the sync state (file in production, in-memory map in the unit tests). */
interface OrgSyncStatePersistence {
    fun load(): OrgSyncState
    fun save(state: OrgSyncState)
}

/** JSON document in `filesDir` (`org/sync_state_v1.json`), written atomically. */
class FileOrgSyncStatePersistence(private val file: File) : OrgSyncStatePersistence {

    override fun load(): OrgSyncState {
        if (!file.exists()) return OrgSyncState()
        return OrgSyncStateCodec.decode(runCatching { file.readText(Charsets.UTF_8) }.getOrNull())
    }

    override fun save(state: OrgSyncState) {
        runCatching {
            file.parentFile?.mkdirs()
            val text = OrgSyncStateCodec.encode(state)
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(text, Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(text, Charsets.UTF_8)
                tmp.delete()
            }
        }
    }
}
