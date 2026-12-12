package org.linkup.app.protocol

import org.json.JSONException
import org.json.JSONObject

/**
 * §5.4 Stage update JSON (BCAST kind 0x02).
 * {"stage":"Main","act":"Band Name","next":"Other Band","queue_min":12,"crowd":3}
 */
data class StageUpdate(
    val stage: String,
    val act: String,
    val next: String? = null,
    val queueMin: Int? = null,
    val crowd: Int? = null,
    val createdAt: Long = 0L,
)

object StageUpdateParser {
    fun parse(jsonText: String, createdAt: Long = 0L): StageUpdate? {
        return try {
            val obj = JSONObject(jsonText)
            val stage = obj.opt("stage") as? String ?: return null
            val act = obj.opt("act") as? String ?: return null
            if (stage.isBlank() || act.isBlank()) return null

            val next = if (obj.has("next") && !obj.isNull("next")) {
                obj.opt("next") as? String ?: return null
            } else null

            val queueMin = if (obj.has("queue_min") && !obj.isNull("queue_min")) {
                val raw = obj.opt("queue_min")
                val v = when (raw) {
                    is Int -> raw
                    is Long -> if (raw in 0..Int.MAX_VALUE) raw.toInt() else return null
                    else -> return null
                }
                if (v < 0) return null
                v
            } else null

            val crowd = if (obj.has("crowd") && !obj.isNull("crowd")) {
                val raw = obj.opt("crowd")
                val v = when (raw) {
                    is Int -> raw
                    is Long -> if (raw in 0..4) raw.toInt() else return null
                    else -> return null
                }
                if (v !in 0..4) return null
                v
            } else null

            StageUpdate(
                stage = stage,
                act = act,
                next = next,
                queueMin = queueMin,
                crowd = crowd,
                createdAt = createdAt,
            )
        } catch (_: JSONException) {
            null
        }
    }
}
