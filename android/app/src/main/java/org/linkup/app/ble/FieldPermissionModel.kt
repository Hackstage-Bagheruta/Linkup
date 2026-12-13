package org.linkup.app.ble

/**
 * FIELD-PERMISSION-AUDIT (Android half): the three-state capability model behind the field-readiness
 * surface.
 *
 * The field bug this closes is the same one iOS sees: a permission that is missing makes a capability
 * **silently inert** — the radar just shows nothing, Find never gets a bearing, the QR button does
 * nothing — and nothing in the UI says why. The fix is a model that can tell three situations apart
 * per capability, because they need three different answers:
 *
 * | OS answer                          | [State]           | What the UI may do                        |
 * |------------------------------------|-------------------|-------------------------------------------|
 * | the grant exists                   | [State.GRANTED]   | nothing; the capability is live           |
 * | never asked (no decision recorded) | [State.NOT_DETERMINED] | the OS dialog may fire once (RETRY)  |
 * | asked and refused                  | [State.DENIED]    | explain inline; RETRY only if the OS can still ask, otherwise SETTINGS |
 *
 * Android stores only `PERMISSION_GRANTED` / `PERMISSION_DENIED`: there is **no** `notDetermined`
 * constant in `PackageManager`. "Not determined" is derived, exactly like iOS derives it from
 * `authorizationStatus == .notDetermined`: a permission we have **never shown the dialog for** is not
 * determined, whatever `checkSelfPermission` says. That derivation is [state] — pure, so the whole
 * model is JVM-testable without a device (`FieldPermissionModelTest`).
 *
 * Deliberately Android-free: no `android.Manifest`, no `Context`, no `Build`. Permission names are
 * plain strings ([permissionNames]) so a unit test can compare them against `AndroidManifest.xml`
 * (`FieldReadinessManifestGuardTest`) instead of trusting a comment.
 *
 * Not modelled, with the evidence:
 *  - `NEARBY_WIFI_DEVICES`: this build never uses Wi-Fi Aware / `WifiManager` scanning — there is no
 *    declaration in `AndroidManifest.xml` and no call site, so there is no capability to gate. The
 *    manifest guard test pins that absence so a later change cannot add it silently.
 *  - `ACTIVITY_RECOGNITION`: declared and modelled here because the requirement names it, but Android
 *    has **no own-velocity estimator** (the iOS `OwnVelocityEstimator` has no Android counterpart), so
 *    today the capability has no consumer: it is reported as [State.NOT_DETERMINED] and it never blocks
 *    anything. When Android grows the own-velocity path, [Capability.ACTIVITY_RECOGNITION] is already
 *    carried through the model, the warning picker and the panel.
 */
object FieldPermissionModel {

    /** API 29 (Q): `ACTIVITY_RECOGNITION` becomes a runtime permission. */
    const val API_ACTIVITY_RECOGNITION = 29

    /** API 31 (S): `BLUETOOTH_*` splits into runtime permissions; below that it is install-time. */
    const val API_BLUETOOTH_RUNTIME = 31

    /** API 33 (Tiramisu): `POST_NOTIFICATIONS` becomes a runtime permission. */
    const val API_NOTIFICATIONS = 33

    /** A sensor sample this fresh means the capability is actually producing data. */
    const val LIVE_WITHIN_MS = 15_000L

    /** After this age a capability that used to produce samples is reported as stale. */
    const val STALE_WITHIN_MS = 120_000L

    /**
     * One gateable capability. The granularity is the one the OS dialog actually uses:
     * `BLUETOOTH_SCAN` / `BLUETOOTH_CONNECT` / `BLUETOOTH_ADVERTISE` are three separate runtime
     * permissions (a user can grant scan and refuse advertise), so they are three rows, never one
     * "Bluetooth" blob.
     */
    enum class Capability {
        BLUETOOTH_SCAN,
        BLUETOOTH_CONNECT,
        BLUETOOTH_ADVERTISE,

        /** `ACCESS_FINE_LOCATION` with the precise/approximate distinction of [Precision]. */
        LOCATION,

        /** The own-velocity equivalent; carried but not yet consumed on Android (see the class KDoc). */
        ACTIVITY_RECOGNITION,

        /** QR pairing / organizer key scan. */
        CAMERA,

        /** API 33+ organizer broadcasts and friend-message banners. */
        NOTIFICATIONS,
    }

    /** The three states a capability can be in. */
    enum class State {
        GRANTED,

        /** Asked before and refused (the OS still may or may not offer the dialog again). */
        DENIED,

        /** Never asked: no decision recorded on this device yet. */
        NOT_DETERMINED,
    }

    /** `ACCESS_FINE_LOCATION` precise vs approximate (Android 12+ lets the user pick "Approximate"). */
    enum class Precision { PRECISE, APPROXIMATE, NONE }

    /** The single action a warning offers — one state, one action, one label. */
    enum class Action { RETRY, SETTINGS, NONE }

    /** Whether a capability actually receives samples, or is genuinely blocked / unproductive. */
    enum class Liveness {
        /** Samples arrived within [LIVE_WITHIN_MS]. */
        LIVE,

        /** Samples arrived, but none within [STALE_WITHIN_MS]. */
        STALE,

        /** Permission is in place but no sample has ever arrived. */
        NO_SAMPLES,

        /** The permission itself is missing: no sample can arrive. */
        BLOCKED,
    }

    /**
     * The manifest permissions a capability needs. On API 26-30 the BLE capabilities are install-time
     * and the OS gates scan results on Location instead, which is why [permissionNames] takes the
     * API level — this is the `BlePermissions.requiredBlePermissions` split, expressed as data.
     */
    fun permissionNames(capability: Capability, sdkInt: Int): List<String> = when (capability) {
        Capability.BLUETOOTH_SCAN,
        Capability.BLUETOOTH_CONNECT,
        Capability.BLUETOOTH_ADVERTISE,
        -> if (sdkInt >= API_BLUETOOTH_RUNTIME) {
            listOf(
                when (capability) {
                    Capability.BLUETOOTH_SCAN -> "android.permission.BLUETOOTH_SCAN"
                    Capability.BLUETOOTH_CONNECT -> "android.permission.BLUETOOTH_CONNECT"
                    else -> "android.permission.BLUETOOTH_ADVERTISE"
                },
            )
        } else {
            // API 26-30: legacy install-time permission, and Location is what gates scan results.
            listOf("android.permission.ACCESS_FINE_LOCATION", "android.permission.ACCESS_COARSE_LOCATION")
        }

        Capability.LOCATION ->
            listOf("android.permission.ACCESS_FINE_LOCATION", "android.permission.ACCESS_COARSE_LOCATION")

        Capability.ACTIVITY_RECOGNITION -> listOf("android.permission.ACTIVITY_RECOGNITION")
        Capability.CAMERA -> listOf("android.permission.CAMERA")
        Capability.NOTIFICATIONS -> listOf("android.permission.POST_NOTIFICATIONS")
    }

    /** True when the capability is a runtime grant on [sdkInt]; otherwise the OS grants it at install. */
    fun isRuntimeOn(capability: Capability, sdkInt: Int): Boolean = when (capability) {
        Capability.BLUETOOTH_SCAN,
        Capability.BLUETOOTH_CONNECT,
        Capability.BLUETOOTH_ADVERTISE,
        -> sdkInt >= API_BLUETOOTH_RUNTIME

        Capability.ACTIVITY_RECOGNITION -> sdkInt >= API_ACTIVITY_RECOGNITION
        Capability.NOTIFICATIONS -> sdkInt >= API_NOTIFICATIONS
        Capability.LOCATION, Capability.CAMERA -> true
    }

    /**
     * True when this build actually asks the OS for the capability. Only
     * [Capability.ACTIVITY_RECOGNITION] is modelled without being requested: Android has no
     * own-velocity consumer yet, so declaring the permission would be an unused dangerous grant. The
     * panel says "not used yet" instead of pretending the user could switch it on; the manifest guard
     * test pins that this stays deliberate.
     */
    fun isRequestedByBuild(capability: Capability): Boolean =
        capability != Capability.ACTIVITY_RECOGNITION

    /** The three-state derivation. [askedBefore] is "we have shown (or the OS recorded) a decision":
     * the caller passes `shouldShowRequestPermissionRationale(...) || already-prompted-flag`, the same
     * two facts `OnboardingPermissionInput` already uses.
     */
    fun state(granted: Boolean, askedBefore: Boolean): State = when {
        granted -> State.GRANTED
        askedBefore -> State.DENIED
        else -> State.NOT_DETERMINED
    }

    /** Convenience: [state] plus the API-level gate (install-time grants read as [State.GRANTED]). */
    fun stateFor(
        capability: Capability,
        sdkInt: Int,
        granted: Boolean,
        askedBefore: Boolean,
    ): State = if (isRuntimeOn(capability, sdkInt)) state(granted, askedBefore) else State.GRANTED

    /** Precise vs approximate from the two location grants the app already checks. */
    fun precision(fineGranted: Boolean, coarseGranted: Boolean): Precision = when {
        fineGranted -> Precision.PRECISE
        coarseGranted -> Precision.APPROXIMATE
        else -> Precision.NONE
    }

    /**
     * Exactly one action per state. [Action.RETRY] only while the OS can still show the dialog,
     * [Action.SETTINGS] once only App Settings can help — the same rule `OnboardingPermissionPolicy`
     * already enforces for the mesh, kept consistent here so the compact warning and the panel agree.
     */
    fun actionFor(state: State, canAskAgain: Boolean): Action = when (state) {
        State.GRANTED -> Action.NONE
        State.NOT_DETERMINED -> Action.RETRY
        State.DENIED -> if (canAskAgain) Action.RETRY else Action.SETTINGS
    }

    /** One capability's status, as the UI and the tests see it. */
    data class CapabilityStatus(
        val capability: Capability,
        val state: State,
        val action: Action,
        val precision: Precision = Precision.NONE,
        /**
         * False for the optional extras (camera, notifications) and for
         * [Capability.ACTIVITY_RECOGNITION] while it has no consumer: an unrequired status is still
         * *shown*, but it never raises the compact warning.
         */
        val required: Boolean = true,
    )

    /** The compact, non-blocking warning for one specific missing capability. */
    data class Warning(
        val capability: Capability,
        val message: String,
        val action: Action,
        val actionLabel: String,
    )

    /**
     * Which capability gets the one compact warning when several are missing. The mesh comes first
     * (nothing works without it), then the sensors Find depends on, then the optional extras.
     */
    val WARNING_PRIORITY: List<Capability> = listOf(
        Capability.BLUETOOTH_SCAN,
        Capability.BLUETOOTH_ADVERTISE,
        Capability.BLUETOOTH_CONNECT,
        Capability.LOCATION,
        Capability.ACTIVITY_RECOGNITION,
        Capability.CAMERA,
        Capability.NOTIFICATIONS,
    )

    /** User-facing capability name; release-safe (no protocol names, no radio units). */
    fun label(capability: Capability): String = when (capability) {
        // The OS groups the three BLE grants under "Nearby devices"; the parenthetical is what keeps
        // the row *specific* instead of collapsing back into one blurry "Bluetooth" message.
        Capability.BLUETOOTH_SCAN -> "Nearby devices (find friends)"
        Capability.BLUETOOTH_ADVERTISE -> "Nearby devices (be findable)"
        Capability.BLUETOOTH_CONNECT -> "Nearby devices (connect)"
        Capability.LOCATION -> "Location"
        Capability.ACTIVITY_RECOGNITION -> "Motion & fitness"
        Capability.CAMERA -> "Camera"
        Capability.NOTIFICATIONS -> "Notifications"
    }

    /** Short label for the readiness panel, where width is tight. */
    fun shortLabel(capability: Capability): String = when (capability) {
        Capability.BLUETOOTH_SCAN -> "Find friends"
        Capability.BLUETOOTH_ADVERTISE -> "Be findable"
        Capability.BLUETOOTH_CONNECT -> "Connect"
        Capability.LOCATION -> "Location"
        Capability.ACTIVITY_RECOGNITION -> "Motion"
        Capability.CAMERA -> "Camera"
        Capability.NOTIFICATIONS -> "Alerts"
    }

    /**
     * The warning sentence. It names the specific capability and what stops working — never a generic
     * "permissions needed", which is what made the field reports impossible to act on.
     */
    fun warningMessage(capability: Capability, action: Action): String = when (capability) {
        Capability.BLUETOOTH_SCAN ->
            "LinkUp cannot look for nearby friends until you allow Nearby devices. Friends will not appear on the radar."
        Capability.BLUETOOTH_ADVERTISE ->
            "Friends cannot find you until you allow Nearby devices. Your radar works, but nobody sees you."
        Capability.BLUETOOTH_CONNECT ->
            "LinkUp cannot open a direct connection until you allow Nearby devices, so messages will not send."
        Capability.LOCATION ->
            if (action == Action.NONE) {
                "Location is on. Keep it precise to place friends accurately on the radar."
            } else {
                "Distance and direction need Location. Allow it to see how far away a friend is."
            }
        Capability.ACTIVITY_RECOGNITION ->
            "Motion & fitness is off. LinkUp does not need it yet, so everything keeps working."
        Capability.CAMERA ->
            "Scanning a friend's QR code needs Camera. You can still show your own code and paste a link."
        Capability.NOTIFICATIONS ->
            "Alerts are off for LinkUp. You will only see new messages while the app is open."
    }

    /** The one action label that goes with [action]. */
    fun actionLabel(action: Action): String = when (action) {
        Action.RETRY -> "Allow"
        Action.SETTINGS -> "Open settings"
        Action.NONE -> ""
    }

    /**
     * The single compact warning the radar/find surface shows, or `null` when nothing required is
     * missing. Required + non-granted only: an optional capability never raises it.
     */
    fun primaryWarning(statuses: List<CapabilityStatus>): Warning? {
        val missing = statuses.filter { it.required && it.state != State.GRANTED }
        if (missing.isEmpty()) return null
        val capability = missing.minByOrNull { rank(it.capability) }?.capability ?: return null
        val status = missing.first { it.capability == capability }
        return Warning(
            capability = capability,
            message = warningMessage(capability, status.action),
            action = status.action,
            actionLabel = actionLabel(status.action),
        )
    }

    /** 0-based position in [WARNING_PRIORITY]; unknown capabilities sort last instead of throwing. */
    fun rank(capability: Capability): Int =
        WARNING_PRIORITY.indexOf(capability).let { if (it < 0) WARNING_PRIORITY.size else it }

    // MARK: - Readiness

    /** Sample evidence for one capability: how many arrived, how old the newest one is. */
    data class SensorSamples(
        val sampleCount: Int,
        val lastSampleAgeMs: Long?,
    ) {
        companion object {
            val NONE = SensorSamples(sampleCount = 0, lastSampleAgeMs = null)
        }
    }

    /**
     * Is the capability *actually producing samples*? A granted permission that yields nothing is the
     * failure mode the field readiness panel exists to expose (granted but silent).
     */
    fun liveness(
        state: State,
        samples: SensorSamples?,
        liveWithinMs: Long = LIVE_WITHIN_MS,
        staleWithinMs: Long = STALE_WITHIN_MS,
    ): Liveness {
        if (state != State.GRANTED) return Liveness.BLOCKED
        val s = samples ?: return Liveness.NO_SAMPLES
        if (s.sampleCount <= 0) return Liveness.NO_SAMPLES
        val age = s.lastSampleAgeMs ?: return Liveness.STALE
        return when {
            age <= liveWithinMs -> Liveness.LIVE
            age <= staleWithinMs -> Liveness.STALE
            else -> Liveness.STALE
        }
    }

    /** One row of the field readiness panel. */
    data class ReadinessRow(
        val capability: Capability,
        val label: String,
        val state: State,
        val liveness: Liveness,
        /** Right-hand detail: "Precise", "Approximate only", "3 samples · now", or the state text. */
        val detail: String,
    )

    /**
     * Builds the panel rows in a stable order (mesh, sensors, extras) so the panel does not reshuffle
     * while the user is reading it.
     */
    fun readinessRows(
        statuses: List<CapabilityStatus>,
        samples: Map<Capability, SensorSamples> = emptyMap(),
        liveWithinMs: Long = LIVE_WITHIN_MS,
        staleWithinMs: Long = STALE_WITHIN_MS,
    ): List<ReadinessRow> {
        val ordered = statuses.sortedBy { rank(it.capability) }
        return ordered.map { status ->
            val liveness = liveness(
                state = status.state,
                samples = samples[status.capability],
                liveWithinMs = liveWithinMs,
                staleWithinMs = staleWithinMs,
            )
            ReadinessRow(
                capability = status.capability,
                label = shortLabel(status.capability),
                state = status.state,
                liveness = liveness,
                detail = detailText(status, liveness, samples[status.capability]),
            )
        }
    }

    /**
     * True when the app can actually **observe** samples for the capability, so "is it producing
     * samples?" is a question with an answer.
     *
     * Only the inbound mesh ([Capability.BLUETOOTH_SCAN]) and [Capability.LOCATION] have one: frames
     * arriving from nearby phones, and location fixes. `CONNECT`/`ADVERTISE` have no inbound sample of
     * their own, `CAMERA` and `NOTIFICATIONS` produce nothing until the user acts, and
     * `ACTIVITY_RECOGNITION` has no consumer at all. Reporting a sample count for those would invent a
     * fault that does not exist — a granted Notifications row must read "Allowed", not "No samples yet".
     */
    fun hasSampleStream(capability: Capability): Boolean =
        capability == Capability.BLUETOOTH_SCAN || capability == Capability.LOCATION

    /** The right-hand detail column: precision and sample evidence, never a made-up number. */
    fun detailText(
        status: CapabilityStatus,
        liveness: Liveness,
        samples: SensorSamples?,
        liveWithinMs: Long = LIVE_WITHIN_MS,
    ): String {
        // A capability this build does not ask for must not read as "the user has not allowed it".
        if (!isRequestedByBuild(status.capability)) return "Not used yet"
        if (status.capability == Capability.LOCATION && status.state == State.GRANTED) {
            return when (status.precision) {
                Precision.PRECISE -> "Precise"
                Precision.APPROXIMATE -> "Approximate only"
                Precision.NONE -> stateText(status.state)
            }
        }
        // No observable stream: report the permission state and nothing else.
        if (!hasSampleStream(status.capability)) return stateText(status.state)
        return when (liveness) {
            Liveness.BLOCKED -> stateText(status.state)
            Liveness.NO_SAMPLES -> "No samples yet"
            Liveness.STALE -> "Stale \u00B7 ${ageText(samples?.lastSampleAgeMs)}"
            Liveness.LIVE -> "${samples?.sampleCount ?: 0} samples \u00B7 now"
        }
    }

    /** Three-state text for the panel. */
    fun stateText(state: State): String = when (state) {
        State.GRANTED -> "Allowed"
        State.DENIED -> "Denied"
        State.NOT_DETERMINED -> "Not asked yet"
    }

    /** Compact sample age: a panel column, so it stays short. */
    fun ageText(ageMs: Long?): String = when {
        ageMs == null -> "no samples"
        ageMs <= 2_000L -> "now"
        ageMs < 60_000L -> "${ageMs / 1_000L} s ago"
        else -> "${ageMs / 60_000L} min ago"
    }
}
