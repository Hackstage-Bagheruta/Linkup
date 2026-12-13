package org.linkup.app.radar

/**
 * RADAR-CAPABILITY-GATE (task `7043b388`): ONE capability probe, answering per device which ranging
 * sources exist, so the realtime friend radar and its Find arrow are never offered on a phone that
 * cannot point at anything.
 *
 * Vocabulary — reused, not reinvented:
 * - `docs/spec/UWB-CAPABILITY.md` §2 (the capability tuple: `mode`, `apiLevel`, `hardware`,
 *   `permission`, `distance`, `direction`, `securityApproved`) and §3 (measurements are the AND of
 *   both sides; "a device that can range but not find direction shows distance only").
 * - `core/uwb/uwb.mjs` (`UWB.modes`, `UWB.minAndroidApi = 31`, `UWB.minAccessoryApi = 36`,
 *   `UWB.permissions`). The wire strings below are those values; a JVM test reads the core module
 *   out of the repo and fails if they drift.
 * - `docs/research/RANGING-SOURCES.md` §0/§2 for the source ids and for the one rule that decides
 *   what may be drawn: "a source may only be used for the quantity it actually measures". UWB can
 *   measure distance and (with AoA) direction; Wi-Fi NAN-RTT and BLE Channel Sounding measure
 *   distance only.
 *
 * Nothing here talks to a radio, reads a location, logs a device identifier, or changes the wire:
 * the BLE protocol (LOW-6 reports included) is untouched.
 */

/** `docs/spec/UWB-CAPABILITY.md` §2 `mode`, values from `UWB.modes` in `core/uwb/uwb.mjs`. */
internal enum class UwbMode(val wire: String) {
    AndroidJetpack("android-jetpack"),
    AppleNiPeer("apple-ni-peer"),
    NiAccessoryCompatible("ni-accessory-compatible"),
    None("none"),
}

/** `docs/spec/UWB-CAPABILITY.md` §2 `permission`, values from `UWB.permissions`. */
internal enum class RangingPermission(val wire: String) {
    Granted("granted"),
    Denied("denied"),
    Unknown("unknown"),
}

/**
 * A ranging source this phone's radios can run. [measuresDirection] is the whole point of the gate:
 * only a source that measures an angle may point an arrow (`RANGING-SOURCES.md` §0.1).
 */
internal enum class RangingSource(
    val id: String,
    val measuresDistance: Boolean,
    val measuresDirection: Boolean,
) {
    /** `android.hardware.uwb` + API 31 (the contract's `android-jetpack` mode). */
    Uwb("uwb", measuresDistance = true, measuresDirection = true),

    /** Wi-Fi Aware/NAN peer ranging (`wifi.aware` + an available RTT service, API 29+). */
    WifiNanRtt("wifi-nan-rtt", measuresDistance = true, measuresDirection = false),

    /** BLE Channel Sounding (`android.ranging.ble.cs`, API 36+). */
    BleChannelSounding("ble-cs", measuresDistance = true, measuresDirection = false),
}

/**
 * The probe's answer for THIS device. [tuple] is the contract's capability tuple, so the app and the
 * reference module describe a device with the same seven fields instead of a second model.
 */
internal data class RangingCapability(
    val sources: Set<RangingSource> = emptySet(),
    val apiLevel: Int? = null,
    val permission: RangingPermission = RangingPermission.Unknown,
    val securityApproved: Boolean = false,
) {
    /** The contract's `hardware` field is the UWB runtime check; `core/uwb/uwb.mjs` §2. */
    val uwbHardware: Boolean get() = RangingSource.Uwb in sources

    /** Any source at all — otherwise the radar/Find surface is not offered. */
    val hasAnySource: Boolean get() = sources.isNotEmpty()

    /** At least one source measures distance. */
    val distanceAvailable: Boolean get() = sources.any { it.measuresDistance }

    /** Only UWB measures a bearing on Android today (AoA); NAN-RTT and BLE CS are distance only. */
    val directionAvailable: Boolean get() = sources.any { it.measuresDirection }

    /** `UwbMode.None` unless the phone itself can run the Jetpack UWB mode. */
    val mode: UwbMode get() = if (uwbHardware) UwbMode.AndroidJetpack else UwbMode.None

    /** The tuple from `docs/spec/UWB-CAPABILITY.md` §2, wire values only. */
    fun tuple(): UwbCapabilityTuple = UwbCapabilityTuple(
        mode = mode.wire,
        apiLevel = apiLevel,
        hardware = uwbHardware,
        permission = permission.wire,
        distance = distanceAvailable,
        direction = directionAvailable,
        securityApproved = securityApproved,
    )

    companion object {
        /** The phone reports nothing that can range: the A36 in the field (aware, but no rtt, no UWB). */
        val NONE = RangingCapability()
    }
}

/** `docs/spec/UWB-CAPABILITY.md` §2, field for field (all values are wire strings/booleans). */
internal data class UwbCapabilityTuple(
    val mode: String,
    val apiLevel: Int?,
    val hardware: Boolean,
    val permission: String,
    val distance: Boolean,
    val direction: Boolean,
    val securityApproved: Boolean,
)

/**
 * The probe. Every input is injected, so the four field combinations are plain JVM tests and the
 * platform layer ([androidRangingCapability]) is the only code that touches `PackageManager`.
 *
 * @param apiLevel `Build.VERSION.SDK_INT`.
 * @param hasSystemFeature `PackageManager.hasSystemFeature`, e.g. `android.hardware.uwb`.
 * @param wifiRttAvailable `getSystemService(WIFI_RTT_RANGING_SERVICE)?.isAvailable() == true`: a ROM
 *   can advertise the feature and still hand back no working ranging service, which is not a source.
 */
internal class RangingCapabilityProbe(
    private val apiLevel: Int,
    private val hasSystemFeature: (String) -> Boolean,
    private val wifiRttAvailable: () -> Boolean,
    private val uwbPermission: () -> RangingPermission = { RangingPermission.Unknown },
) {
    fun probe(): RangingCapability {
        val sources = linkedSetOf<RangingSource>()
        // UWB: the contract's own floor (`UWB.minAndroidApi`, androidx.core.uwb). The app's adapter
        // (JetpackPrecisionRadio) keeps its stricter API 34 provisioned-mode gate; that is a
        // per-session decision, not a "does this phone have the radio" answer.
        if (hasSystemFeature(FEATURE_UWB) && apiLevel >= MIN_ANDROID_API) {
            sources += RangingSource.Uwb
        }
        // Wi-Fi NAN peer ranging: Wi-Fi Aware + a live RTT service. The A36 reports the first and not
        // the second, which is exactly why it must not be offered a radar.
        if (apiLevel >= MIN_NAN_RTT_API &&
            hasSystemFeature(FEATURE_WIFI_AWARE) &&
            hasSystemFeature(FEATURE_WIFI_RTT) &&
            wifiRttAvailable()
        ) {
            sources += RangingSource.WifiNanRtt
        }
        // BLE Channel Sounding (`android.ranging.ble.cs`) starts at API 36.
        if (apiLevel >= MIN_BLE_CS_API) {
            sources += RangingSource.BleChannelSounding
        }
        return RangingCapability(
            sources = sources,
            apiLevel = apiLevel,
            // The tuple carries the *state*; the OS dialog is only ever raised from an explicit tap
            // (`PrecisionRanging.canRequestPermission`), never from a probe.
            permission = if (RangingSource.Uwb in sources) uwbPermission() else RangingPermission.Unknown,
            // `securityApproved` stays false until the static-STS review approves the accessory mode
            // (`docs/spec/UWB-CAPABILITY.md` §3 check 9 / §5).
            securityApproved = false,
        )
    }

    companion object {
        /** `PackageManager.FEATURE_UWB` (`android.hardware.uwb`). */
        const val FEATURE_UWB = "android.hardware.uwb"

        /** `PackageManager.FEATURE_WIFI_AWARE` (`android.hardware.wifi.aware`). */
        const val FEATURE_WIFI_AWARE = "android.hardware.wifi.aware"

        /** `PackageManager.FEATURE_WIFI_RTT` (`android.hardware.wifi.rtt`). */
        const val FEATURE_WIFI_RTT = "android.hardware.wifi.rtt"

        /** `UWB.minAndroidApi` in `core/uwb/uwb.mjs` (androidx.core.uwb). */
        const val MIN_ANDROID_API = 31

        /** `RANGING-SOURCES.md` §3: NAN-RTT peer ranging needs API 29+. */
        const val MIN_NAN_RTT_API = 29

        /** `android.ranging.ble.cs` (Bluetooth 6.0), API 36+. */
        const val MIN_BLE_CS_API = 36
    }
}

/**
 * What the radar tab and the Find entry may render. Two separate answers, because the sources answer
 * two different questions:
 *
 * - [showRadarSurface] — "can this phone range at all?" No source ⇒ no radar entry and no Find button,
 *   with the plain-language reason in its place (the spec's item 2, hidden and not merely disabled).
 * - [showDirectionArrow] — "can this phone measure an angle?" No ⇒ the surface may show distance but
 *   never an arrow (`UWB-CAPABILITY.md` §3: "a device that can range but not find direction shows
 *   distance only").
 *
 * SCOPE OF [showDirectionArrow] — read this before reusing it: it gates the LIVE r6 radar/Find arrow
 * only, the one fed by another phone's fixes. The fresh-PIN arrow (PIN-1 v1.1, task `#9028`) is this
 * phone's own GPS position → the pin's published coordinates, which needs no ranging radio at all, so
 * a pin surface must stay EXEMPT from this flag rather than inherit it. `DirectionGateScopeGuardTest`
 * fails if anything other than the live r6 overlay consults it, and names that exemption in the
 * failure message so a reviewer can see why the line is out of scope.
 */
internal data class RadarSurface(
    val showRadarSurface: Boolean,
    val showDirectionArrow: Boolean,
) {
    /** Kept for the existing BLE/RSSI paths, which this gate never touches. */
    val hidesRadar: Boolean get() = !showRadarSurface
}

internal object RadarSurfacePolicy {
    fun evaluate(capability: RangingCapability): RadarSurface = RadarSurface(
        showRadarSurface = capability.hasAnySource,
        showDirectionArrow = capability.directionAvailable,
    )
}
