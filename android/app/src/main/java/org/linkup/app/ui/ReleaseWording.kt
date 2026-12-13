package org.linkup.app.ui

import org.linkup.app.ble.OnboardingFeature
import org.linkup.app.radar.RangingCapability
import org.linkup.app.signal.ProximityBucket
import java.text.NumberFormat
import java.util.Locale
import kotlin.math.floor
import kotlin.math.max

/**
 * Shared cross-platform release-facing English wording (task 30f6662a, docs/design/terminology.md).
 * Exact parity with iOS `ReleaseWording.swift`: zero protocol names, key types, hex IDs,
 * radio units, or algorithm names in release builds.
 */
object ReleaseWording {
    // Radar & Bluetooth status
    const val BLE_ACTIVE = "\u2708 Works offline \u00B7 Bluetooth on"
    const val BLE_PAUSED = "\u26A0 Bluetooth paused \u00B7 Tap to turn on"
    const val PERMISSIONS_NEEDED = "\u26A0 Allow nearby devices \u00B7 Tap to allow"
    const val BLUETOOTH_OFF_PILL = "\u26A0 Bluetooth is off \u00B7 Turn on"
    const val BLUETOOTH_OFF_WARNING =
        "Bluetooth is off. Turn it on to find friends and send nearby messages."
    const val BLUETOOTH_OFF_ACTION = "Turn on Bluetooth"

    // P1 11a6cd45 first-run Step 2: the single Bluetooth explainer (docs/research/permission-onboarding-audit.md §3/§5)
    const val BLUETOOTH_EXPLAINER_TITLE = "Find friends without signal"
    const val BLUETOOTH_EXPLAINER_BODY =
        "LinkUp connects directly to nearby phones over Bluetooth so you can find friends, chat, and " +
            "receive official alerts with no cell signal or Wi-Fi."
    const val BLUETOOTH_EXPLAINER_LOCATION_LEGACY =
        "On this Android version the system also requires Location access to scan for nearby Bluetooth " +
            "devices. LinkUp never tracks or shares your location."
    const val BLUETOOTH_EXPLAINER_ENABLE = "Enable Bluetooth"
    const val BLUETOOTH_EXPLAINER_NOT_NOW = "Not now"

    // Limited Read-Only Mode (declined or denied): the app stays fully browsable, the mesh is paused.
    const val LIMITED_MODE_BANNER =
        "Bluetooth is off for LinkUp. You can still browse stages, the offline map, saved chats and your QR " +
            "code."
    const val LIMITED_MODE_ALLOW_AGAIN = "Allow again"
    const val LIMITED_MODE_OPEN_SETTINGS = "Open settings"

    // MAP-LOC-PROMPT (49679ac1): the one-time, dismissible notice after the map's location request is denied.
    // Title matches the iOS deniedHint title (PermissionCopy.deniedHint(.location)); the body states what still
    // works, and it never promises Settings can fix a device restriction.
    const val MAP_LOCATION_NOTICE_TITLE = "Location is off for LinkUp"
    const val MAP_LOCATION_NOTICE_BODY =
        "The offline map, stages and crowd levels still work without your dot."
    const val MAP_LOCATION_SHOW_MY_LOCATION = "Show my location"
    const val MAP_LOCATION_DISMISS = "Dismiss"
    /** Pill copy when the OS will not ask again: the tap opens Settings, so the label must say so. */
    const val PERMISSIONS_SETTINGS_NEEDED = "\u26A0 Allow nearby devices \u00B7 Open settings"

    // Restricted (Screen Time / school-or-work profile / no hardware): copy verified on iOS at edb63fa
    // (`ios/LinkUp/Models/PermissionCopy.swift` -> restrictedHint). Settings cannot lift a device restriction,
    // so this state shows NO action at all.
    fun restrictedTitle(feature: OnboardingFeature): String =
        "${restrictedFeatureName(feature)} is blocked on this phone"

    fun restrictedBody(feature: OnboardingFeature): String =
        "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks " +
            "${restrictedFeatureName(feature).lowercase()} for LinkUp. Nothing in the app can change this; " +
            "the rest of the app keeps working."

    fun restrictedFeatureName(feature: OnboardingFeature): String = when (feature) {
        OnboardingFeature.BLUETOOTH -> "Bluetooth"
        OnboardingFeature.CAMERA -> "Camera"
        OnboardingFeature.MAP_LOCATION -> "Location"
        OnboardingFeature.NOTIFICATIONS -> "Notifications"
    }

    enum class RadarPillState {
        ACTIVE,
        PERMISSIONS_NEEDED,
        BLUETOOTH_OFF,
        BLUETOOTH_PAUSED,
    }

    fun radarStatusState(
        isTransportRunning: Boolean,
        hasBlePermissions: Boolean,
        isBluetoothEnabled: Boolean = true,
    ): RadarPillState = when {
        !hasBlePermissions -> RadarPillState.PERMISSIONS_NEEDED
        !isBluetoothEnabled -> RadarPillState.BLUETOOTH_OFF
        isTransportRunning -> RadarPillState.ACTIVE
        else -> RadarPillState.BLUETOOTH_PAUSED
    }

    fun radarStatusText(
        isTransportRunning: Boolean,
        hasBlePermissions: Boolean,
        isBluetoothEnabled: Boolean = true,
        /**
         * MAP-LOC-PROMPT (`49679ac1`): the OS will not show the permission dialog any more, so the tap opens App
         * Settings - the pill must say that instead of promising "Tap to allow".
         */
        permissionSettingsRequired: Boolean = false,
    ): String = when (radarStatusState(isTransportRunning, hasBlePermissions, isBluetoothEnabled)) {
        RadarPillState.ACTIVE -> BLE_ACTIVE
        RadarPillState.PERMISSIONS_NEEDED ->
            if (permissionSettingsRequired) PERMISSIONS_SETTINGS_NEEDED else PERMISSIONS_NEEDED
        RadarPillState.BLUETOOTH_OFF -> BLUETOOTH_OFF_PILL
        RadarPillState.BLUETOOTH_PAUSED -> BLE_PAUSED
    }

    /** Persistent unobtrusive warning shown only when permissions are granted and Bluetooth radio is off. */
    fun shouldShowBluetoothOffWarning(hasBlePermissions: Boolean, isBluetoothEnabled: Boolean): Boolean =
        hasBlePermissions && !isBluetoothEnabled

    const val BLUETOOTH_STATUS_ON = "Bluetooth on"
    const val BLUETOOTH_STATUS_OFF = "Bluetooth off"
    const val BLUETOOTH_STATUS_PAUSED = "Bluetooth paused"
    const val CONNECTED_DIRECTLY = "Connected directly"
    const val SETTINGS_TITLE = "Settings"

    // RADAR-1: honest direction wording (parity with iOS ReleaseWording).
    const val DIRECTION_UNKNOWN = "Direction unknown \u2014 move apart or go outdoors"
    const val DIRECTION_UNKNOWN_SHORT = "Direction unknown"

    fun directionLabel(reliable: Boolean): String =
        if (reliable) CONNECTED_DIRECTLY else DIRECTION_UNKNOWN_SHORT

    // RADAR-CAPABILITY-GATE (`7043b388`): the Settings row under "Radar & Find" that says what THIS
    // phone can actually do, so a missing radar is explained instead of silently degrading. Plain
    // language only: no model names, no ids, no units beyond "distances are estimates" — the same
    // sentences ship on every phone of a capability class. Parity with iOS
    // `ios/LinkUp/Models/ReleaseWording.swift` (`RadarRangingCopy`, same four strings).
    const val RADAR_RANGING_SECTION = "Radar & Find"
    const val RADAR_RANGING_ROW = "Friend direction"
    const val RADAR_RANGING_NONE =
        "This phone has no UWB or Wi-Fi ranging: friend direction is unavailable. Distances are estimates."
    const val RADAR_RANGING_DISTANCE_ONLY =
        "This phone can measure distance to a friend over Wi-Fi, but not direction: the radar shows who " +
            "is nearby and never draws an arrow. Distances are estimates."
    const val RADAR_RANGING_DIRECTION =
        "This phone supports UWB ranging: the radar can show distance and direction for a friend whose " +
            "phone supports it too. Distances are estimates."
    /** Shown where the Find entry would be when the radar cannot run at all. */
    const val RADAR_RANGING_NONE_HINT = "The list below still shows which friends are nearby."

    /** One sentence per capability class; the reason the radar/Find entry is missing is in the sentence. */
    internal fun radarRangingDetail(capability: RangingCapability): String = when {
        !capability.hasAnySource -> RADAR_RANGING_NONE
        capability.directionAvailable -> RADAR_RANGING_DIRECTION
        else -> RADAR_RANGING_DISTANCE_ONLY
    }

    // Conversations & Messaging
    const val EMPTY_FRIENDS_TITLE = "No friends added yet"
    const val EMPTY_FRIENDS_DETAIL = "Scan a friend's LinkUp code to start chatting \u2013 no signal needed."
    const val EMPTY_CHATS_HINT = "Chats work without signal \u2013 messages hop through phones nearby."
    const val DELIVERY_RECEIPT_HINT = "You'll see when your message is delivered"
    const val SENDING_STATUS = "Sending\u2026"
    const val DELIVERED_STATUS = "\u2713 Delivered"
    const val TAP_TO_CHAT = "Tap to chat"
    const val BLUETOOTH_RECOVERY_HINT =
        "Messages stuck on Sending? Open Settings \u2192 Bluetooth, forget this phone, then try again."

    // Pairing & Links
    const val PAIR_SHEET_TITLE = "My Code & Invite"
    const val MY_CODE_SECTION = "My LinkUp Code"
    const val COPY_INVITE_LINK = "Copy invite link"
    const val INVITE_LINK_COPIED = "Invite link copied."
    const val MY_DISPLAY_NAME = "My display name"
    const val CHOOSE_SHORTER_NAME = "Choose a shorter name."
    const val DISPLAY_NAME_SYNC_NOTE =
        "Friends who already scanned your code will see the new name the next time you're nearby."
    const val ONBOARDING_NAV_TITLE = "Welcome to LinkUp"
    const val ONBOARDING_HEADING = "Choose a username others will see"
    const val ONBOARDING_HINT =
        "Names aren't unique or checked. Friends are added by scanning their LinkUp code."
    const val ONBOARDING_CONTINUE = "Continue"

    fun shorterNamePreview(shortened: String): String =
        "Choose a shorter name. It would show as \u201C$shortened\u201D."

    const val IMPORT_LINK_SECTION = "Import link"
    const val PASTE_INVITE_HINT = "Paste an invite link"
    const val PASTE_LINK = "Paste link"
    const val IMPORT_LINK = "Import link"
    const val INVALID_LINK_ERROR = "That link didn't work. Ask your friend to show their LinkUp code again."
    const val SCAN_QR_HINT = "Point camera at a friend's LinkUp code or organizer code"
    const val SCAN_QR_CAMERA_DENIED = "Camera permission denied \u2013 paste an invite link on the previous screen."

    // P1 11a6cd45: camera is optional, asked once, with a rationale and a Settings path (never a prompt loop).
    const val SCAN_QR_CAMERA_RATIONALE =
        "LinkUp uses the camera only to scan a friend's LinkUp code or an organizer key offline. " +
            "Nothing is recorded or uploaded."
    const val SCAN_QR_CAMERA_DENIED_SETTINGS =
        "Camera is off for LinkUp \u2013 allow it in Settings, or paste an invite link on the previous screen."
    const val SCAN_QR_TRY_AGAIN = "Try again"
    const val SCAN_QR_OPEN_SETTINGS = "Open settings"
    // AUDIT-3: v1 QR and own-QR import policy (QrScanPolicy).
    const val OWN_QR_CODE = "That's your own LinkUp QR code."
    const val UPDATE_LINKUP_FRIEND = "Ask your friend to update LinkUp."

    // Stages, Announcements & Organizer
    const val STAGES_FOOTER = "Crowd level from the organizers and nearby phones."
    const val WAITING_STAGE_UPDATES = "Waiting for stage updates from the organizers\u2026"
    const val OFFICIAL_BADGE = "\u2713 Official"
    const val OFFICIAL_STAGE_UPDATE = "\u2713 Official stage update"
    const val OFFICIAL_ANNOUNCEMENTS_SUBTITLE = "Official announcements"
    const val ANNOUNCEMENTS_CARD_SUBTITLE = "Official updates \u00B7 no signal needed"
    const val NO_ANNOUNCEMENTS_TITLE = "No announcements yet."
    const val NO_ANNOUNCEMENTS_DETAIL = "Official festival announcements will appear here, even without signal."
    const val FROM_ORGANIZERS = "From the organizers"
    const val ORGANIZER_TOOLBAR_LABEL = "Organizer"
    const val ORGANIZER_KEY_HINT = "Organizer key"
    const val INVALID_ORGANIZER_KEY = "Invalid organizer key."
    const val SERVICE_NOT_READY_ERROR = "Service not ready."
    const val ORGANIZER_KEY_NOT_RECOGNIZED = "Organizer key not recognized."
    const val ANNOUNCEMENT_SENT = "Announcement sent."
    const val CROWD_UNAVAILABLE = "Crowd estimate unavailable"

    // Notifications (release-facing)
    const val FGS_TITLE = "LinkUp is active offline"
    const val FGS_TEXT = "Bluetooth on \u00B7 no signal needed"
    const val FGS_CHANNEL_NAME = "Offline connection"
    const val ANNOUNCEMENT_NOTIF_FOOTER = "Official \u00B7 no signal needed"

    // P1 11a6cd45 just-in-time notification explainer. Copy is a transcript of the iOS reference
    // (ios/LinkUp/Models/PermissionCopy.swift -> rationale(for: .notifications)); see
    // docs/ops/PERMISSION-PARITY.md 0.2, which diffs these sentences against the doc verbatim.
    const val NOTIF_EXPLAINER_TITLE = "Festival alerts and messages"
    const val NOTIF_EXPLAINER_BODY =
        "Get notified offline when organizers send an official festival alert or when a friend's message arrives."
    const val NOTIF_EXPLAINER_FOOTER =
        "Works while the app is closed as long as Bluetooth is active (not after Force stop)."

    fun stripErrorPrefix(message: String): String =
        message.replaceFirst(Regex("^error:\\s*", RegexOption.IGNORE_CASE), "")

    fun friendsNearbyHeader(count: Int): String = "Friends nearby ($count)"

    fun phonesNearbyHeader(count: Int): String = "Phones nearby ($count)"

    fun addedFriend(name: String): String = "Added $name as a friend."

    fun stageUpdateSent(stage: String): String = "Stage update sent for $stage."

    fun queueWait(minutes: Int): String = "~${max(0, minutes)} min wait"

    /**
     * Widget people-range caption. The CAL-1/CAL-3 formatter (`WindowedHll.formatPeopleAround`) already
     * produces the release sentence ("About 120 people around"), the same shape as iOS
     * `ReleaseWording.peopleRange`; this helper only decides whether there is anything to show, so the
     * widget can hide the caption instead of printing the "no estimate" dash.
     */
    fun widgetPeopleRange(range: String?): String? {
        val value = range?.trim().orEmpty()
        if (value.isEmpty() || value == "\u2014") return null
        return value
    }

    fun peopleAround(count: Int): String {
        if (count <= 0) return CROWD_UNAVAILABLE
        val fmt = NumberFormat.getIntegerInstance(Locale.US)
        return "About ${fmt.format(count)} people around"
    }

    fun crowdLevelWord(level: Int): String = when (level.coerceIn(0, 4)) {
        0 -> "Quiet"
        1 -> "Easy"
        2 -> "Busy"
        3 -> "Crowded"
        else -> "Packed"
    }

    fun crowdLabel(level: Int?): String =
        if (level != null) "Crowd: ${crowdLevelWord(level)}" else "Crowd: \u2014"

    fun proximitySummary(bucket: ProximityBucket, distanceM: Double): String = when (bucket) {
        ProximityBucket.IMMEDIATE -> {
            val rounded = max(0.5, floor(distanceM * 2.0 + 0.5) / 2.0)
            val num = if (rounded % 1.0 == 0.0) rounded.toInt().toString() else String.format(Locale.US, "%.1f", rounded)
            "Very close \u00B7 About $num m"
        }
        ProximityBucket.NEAR -> "Nearby"
        ProximityBucket.FAR -> "Far"
        ProximityBucket.OUT_OF_RANGE -> "Not nearby"
    }

    fun deliveredCaption(hopTraceDisplay: String?): String {
        if (hopTraceDisplay.isNullOrBlank()) return DELIVERED_STATUS
        val arrows = hopTraceDisplay.count { it == '\u2192' }
        val relays = (arrows - 1).coerceAtLeast(0)
        return if (relays == 0) {
            DELIVERED_STATUS
        } else if (relays == 1) {
            "$DELIVERED_STATUS \u00B7 via 1 phone"
        } else {
            "$DELIVERED_STATUS \u00B7 via $relays phones"
        }
    }
}
