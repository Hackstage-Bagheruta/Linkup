package org.linkup.app.ble

import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.StageUpdateParser
import org.linkup.app.signal.CrowdLevel
import org.linkup.app.signal.StageCrowdAggregator

/**
 * Offline Attendee Widget & Stage Card store:
 * - Cold-starts from bundled assets/widget-seed.json (TEST_MATRIX F5-01)
 * - Merges signed STAGE_UPDATE BCASTs using newest created_at per stage (F5-02)
 * - Isolates stages & preserves optional fields gracefully (F5-03)
 * - Keeps on-device HyperLogLog passive count NEXT TO organizer crowd 0..4 (F3-05, never overwrites)
 */
data class StageCardState(
    val stage: String,
    val act: String,
    val next: String? = null,
    val queueMin: Int? = null,
    val organizerCrowd: Int? = null,
    val createdAt: Long = 0L,
    val localHllCount: Int = 0,
    val localHllLevel: CrowdLevel = CrowdLevel.LOW,
)

class StageWidgetStore(
    val crowdAggregator: StageCrowdAggregator = StageCrowdAggregator(),
) {
    private val stages = LinkedHashMap<String, StageCardState>()

    @Synchronized
    fun loadSeedJson(seedJson: String) {
        val root = JSONObject(seedJson)
        val arr = root.optJSONArray("stages") ?: return
        for (i in 0 until arr.length()) {
            val obj = arr.getJSONObject(i)
            val parsed = StageUpdateParser.parse(obj.toString(), createdAt = 0L) ?: continue
            if (!stages.containsKey(parsed.stage)) {
                stages[parsed.stage] = StageCardState(
                    stage = parsed.stage,
                    act = parsed.act,
                    next = parsed.next,
                    queueMin = parsed.queueMin,
                    organizerCrowd = parsed.crowd,
                    createdAt = 0L,
                )
            }
        }
    }

    /**
     * Applies a verified §5.4 STAGE_UPDATE BCAST.
     * Newer created_at per stage wins (F5-02); older out-of-order updates are ignored.
     * Omitted optional fields retain prior values gracefully (F5-03).
     */
    @Synchronized
    fun applySignedStageUpdate(update: StageUpdate): Boolean {
        val existing = stages[update.stage]
        if (existing != null && update.createdAt < existing.createdAt) {
            return false
        }
        stages[update.stage] = StageCardState(
            stage = update.stage,
            act = update.act,
            next = update.next ?: existing?.next,
            queueMin = update.queueMin ?: existing?.queueMin,
            organizerCrowd = update.crowd ?: existing?.organizerCrowd,
            createdAt = update.createdAt,
        )
        return true
    }

    @Synchronized
    fun observePassiveDevice(stageName: String, bleAddress: String) {
        crowdAggregator.observe(stageName, bleAddress)
    }

    @Synchronized
    fun resetPassiveCrowd() {
        crowdAggregator.resetAll()
    }

    @Synchronized
    fun snapshot(): List<StageCardState> {
        return stages.values.map { card ->
            val est = crowdAggregator.estimateStage(card.stage)
            card.copy(
                localHllCount = est.estimatedCount,
                localHllLevel = est.crowdLevel,
            )
        }
    }

    @Synchronized
    fun stageNames(): List<String> = stages.keys.toList()

    @Synchronized
    fun toWidgetSummaryJson(): String {
        val arr = JSONArray()
        for (card in snapshot()) {
            val o = JSONObject()
            o.put("stage", card.stage)
            o.put("act", card.act)
            if (card.next != null) o.put("next", card.next)
            if (card.queueMin != null) o.put("queue_min", card.queueMin)
            if (card.organizerCrowd != null) o.put("crowd", card.organizerCrowd)
            o.put("hll_count", card.localHllCount)
            o.put("hll_level", card.localHllLevel.name)
            arr.put(o)
        }
        return JSONObject().put("stages", arr).toString()
    }
}
