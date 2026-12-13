package org.linkup.app.ble

/**
 * P1 `11a6cd45` — pure permission-decision matrix for the first-run onboarding and for every
 * just-in-time prompt (docs/research/permission-onboarding-audit.md §3 and §5).
 *
 * The whole point is that **no feature ever decides by itself when to fire an OS dialog**. Every call site
 * builds an [OnboardingPermissionInput] from three cheap facts (is it granted, have we asked before, can we
 * ask again) plus the two persisted user intents ("Not now" = opted out, managed-device restriction), and
 * this object returns one of four decisions:
 *
 * | granted | restricted | "Not now" | asked before | can ask again | decision            |
 * |---------|------------|-----------|--------------|---------------|---------------------|
 * | yes     | –          | –         | –            | –             | [ALLOWED]           |
 * | no      | yes        | –         | –            | –             | [SETTINGS_REQUIRED] |
 * | no      | no         | yes       | –            | –             | [LIMITED]           |
 * | no      | no         | no        | no           | –             | [PROMPT_ONCE]       |
 * | no      | no         | no        | yes          | yes           | [LIMITED]           |
 * | no      | no         | no        | yes          | no            | [SETTINGS_REQUIRED] |
 *
 * Reading of the two "no" rows, which is what the field bugs were about:
 * - after a single denial the OS dialog must **never re-fire on its own** (the `QrScanActivity.onResume()`
 *   loop): the feature enters its limited state, explains itself, and offers an explicit "Try again" that the
 *   *user* triggers;
 * - once the OS stops offering the dialog ("Don't ask again"), the only path back is App Settings, so the
 *   UI must show that path instead of a dead button.
 *
 * [ALLOWED] / [LIMITED] / [PROMPT_ONCE] / [SETTINGS_REQUIRED] are the only outcomes the UI needs, which keeps
 * the matrix testable without an Android `Context` (`OnboardingPermissionPolicyTest`).
 */
enum class OnboardingFeature {
    /** Nearby devices (API 31+) or Location (API 26-30): the offline mesh itself. */
    BLUETOOTH,

    /** Optional: QR pairing / organizer key scan; "Show my QR" and pasted links always work. */
    CAMERA,

    /** Optional: own-position dot on the offline festival map. */
    MAP_LOCATION,

    /** Optional (API 33+): organizer announcements and friend-message banners. */
    NOTIFICATIONS,
}

enum class OnboardingDecision {
    /** Nothing to ask or explain: the feature is fully available. */
    ALLOWED,

    /** Stay usable without the permission; explain it inline, retry only on an explicit user tap. */
    LIMITED,

    /** The OS dialog may fire exactly once (first-run Step 2 or the first in-context use). */
    PROMPT_ONCE,

    /** The OS will not show the dialog any more: the only path is App Settings. */
    SETTINGS_REQUIRED,
}

data class OnboardingPermissionInput(
    val feature: OnboardingFeature,
    val granted: Boolean,
    /** We have already shown the OS dialog (or the explainer that leads to it) at least once. */
    val askedBefore: Boolean,
    /** `shouldShowRequestPermissionRationale` (or "never asked", for the pre-prompt case). */
    val canAskAgain: Boolean,
    /** The user pressed "Not now" on the explainer: limited mode until they ask again. */
    val optedOut: Boolean = false,
    /** Managed device / policy-managed state where the OS dialog cannot be shown at all. */
    val restricted: Boolean = false,
)

object OnboardingPermissionPolicy {

    const val ANDROID_TIRAMISU_API = 33

    fun decide(input: OnboardingPermissionInput): OnboardingDecision = when {
        input.granted -> OnboardingDecision.ALLOWED
        input.restricted -> OnboardingDecision.SETTINGS_REQUIRED
        input.optedOut -> OnboardingDecision.LIMITED
        !input.askedBefore -> OnboardingDecision.PROMPT_ONCE
        input.canAskAgain -> OnboardingDecision.LIMITED
        else -> OnboardingDecision.SETTINGS_REQUIRED
    }

    /**
     * True when the caller may fire the OS dialog **now**: only [OnboardingDecision.PROMPT_ONCE] and only once
     * per flow/session. This is the rule that kills the `QrScanActivity.onResume()` prompt loop.
     */
    fun shouldRequestNow(decision: OnboardingDecision, requestedThisSession: Boolean): Boolean =
        decision == OnboardingDecision.PROMPT_ONCE && !requestedThisSession

    /** The feature is usable but reduced: show the inline explanation, not a dialog. */
    fun showsLimitedNotice(decision: OnboardingDecision): Boolean =
        decision == OnboardingDecision.LIMITED || decision == OnboardingDecision.SETTINGS_REQUIRED

    /** Only a permanent denial (or a restriction) needs the App Settings shortcut. */
    fun needsSettingsShortcut(decision: OnboardingDecision): Boolean =
        decision == OnboardingDecision.SETTINGS_REQUIRED

    /**
     * Notifications are install-time before API 33, so there is nothing to ask: the feature is either
     * available (and `areNotificationsEnabled()` decides the banner) or the OS switch handles it.
     */
    fun notificationDecision(
        sdkInt: Int,
        granted: Boolean,
        askedBefore: Boolean,
        canAskAgain: Boolean,
        optedOut: Boolean = false,
    ): OnboardingDecision {
        if (sdkInt < ANDROID_TIRAMISU_API) return OnboardingDecision.ALLOWED
        return decide(
            OnboardingPermissionInput(
                feature = OnboardingFeature.NOTIFICATIONS,
                granted = granted,
                askedBefore = askedBefore,
                canAskAgain = canAskAgain,
                optedOut = optedOut,
            )
        )
    }
}
