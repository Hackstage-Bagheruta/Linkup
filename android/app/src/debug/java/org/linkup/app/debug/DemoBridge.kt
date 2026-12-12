package org.linkup.app.debug

import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes

/**
 * AUDIT-7 item (2): the demo/test broadcasters used to live inside `LinkUpBleService` in
 * `src/main`, so `assembleRelease` compiled them even though only the debug Developer tools ever
 * called them. They are extensions here, compiled ONLY in `src/debug/`; the service exposes the
 * seams they need (`originateAndRecordAlert`, `persistAndRefreshWidget`, `appendLog`, `notifyUi`)
 * as `internal`.
 *
 * Behaviour is unchanged: same frames, same order of side effects, same log lines.
 */

/** Signs and injects a test organizer alert using a caller-supplied seed (key_id=1). */
internal fun LinkUpBleService.sendTestOrganizerAlert(alertText: String, seedHex: String): LinkUpFrame {
    val seed32 = seedHex.hexToBytes()
    require(seed32.size == 32) { "organizer seed must be 32 bytes" }
    return originateAndRecordAlert(keyId = 1, seed32 = seed32, alertText = alertText)
}

/** True when Demo Key #1 is preloaded, i.e. the "Demo test Key #1" shortcut can unlock it. */
internal fun LinkUpBleService.hasDemoTestKey1(): Boolean = orgKeyStore.get(1) != null

/** Simulates a blocked peer so the obstacle filter can be demoed on stage. */
internal fun LinkUpBleService.setDemoBlockedPeer(userId: Bytes8, blocked: Boolean) {
    peerRegistry.setBlocked(userId, blocked)
    appendLog("Demo obstacle ${if (blocked) "ENABLED" else "DISABLED"} for peer ${userId.shortHex()}")
    notifyUi()
}

/** Signs and injects a §5.4 STAGE_UPDATE BCAST using a caller-supplied seed (key_id=1). */
internal fun LinkUpBleService.sendTestStageUpdate(
    stage: String,
    act: String,
    queueMin: Int,
    crowd: Int,
    seedHex: String,
): LinkUpFrame {
    val seed32 = seedHex.hexToBytes()
    require(seed32.size == 32) { "organizer seed must be 32 bytes" }
    val json = """{"stage":"${escapeJson(stage)}","act":"${escapeJson(act)}","queue_min":$queueMin,"crowd":$crowd}"""
    val frame = relayEngine.originateSignedBroadcast(
        keyId = 1,
        seed32 = seed32,
        kind = BcastKind.STAGE_UPDATE,
        bodyUtf8 = json,
    )
    stageWidgetStore.applySignedStageUpdate(
        StageUpdate(stage = stage, act = act, queueMin = queueMin, crowd = crowd, createdAt = frame.createdAt)
    )
    persistAndRefreshWidget()
    notifyUi()
    return frame
}

private fun escapeJson(s: String): String =
    s.replace("\\", "\\\\").replace("\"", "\\\"")
