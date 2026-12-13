package org.linkup.app

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.NotificationManager
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.DialogInterface
import android.content.Intent
import android.content.IntentFilter
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.text.Editable
import android.text.InputType
import android.text.TextUtils
import android.text.TextWatcher
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.PopupMenu
import android.widget.Toast
import org.linkup.app.ble.BlePermissions
import org.linkup.app.ble.BluetoothEnableRoute
import org.linkup.app.ble.BluetoothStatePolicy
import org.linkup.app.ble.ConversationDismissTarget
import org.linkup.app.ble.ConversationDismissal
import org.linkup.app.ble.ConversationSorter
import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.ble.LinkUpUiListener
import org.linkup.app.ble.QrImportOutcome
import org.linkup.app.ble.FieldPermissionModel
import org.linkup.app.ble.FieldReadinessReader
import org.linkup.app.ble.FirstRunSequencer
import org.linkup.app.ble.FirstRunStep
import org.linkup.app.ble.LocalIdentityStore
import org.linkup.app.ble.MessageDeliveryStatus
import org.linkup.app.ble.MessageStatusMachine
import org.linkup.app.ble.NotificationPolicy
import org.linkup.app.ble.OnboardingDecision
import org.linkup.app.ble.OnboardingFeature
import org.linkup.app.ble.OnboardingPermissionInput
import org.linkup.app.ble.OnboardingPermissionPolicy
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.ble.Radar6FindBridge
import org.linkup.app.ble.Radar6FindSnapshot
import org.linkup.app.ble.Radar6ListEntry
import org.linkup.app.ble.Radar6Point
import org.linkup.app.ble.StageCardState
import org.linkup.app.ble.radar6SourceHints
import org.linkup.app.ble.radar6TurnBearingText
import org.linkup.app.ble.radar6TurnProgressText
import org.linkup.app.ble.canvasPoints
import org.linkup.app.debug.DeveloperTools
import org.linkup.app.map.FestivalMapView
import org.linkup.app.map.MapPalette
import org.linkup.app.map.MapV1Feature
import org.linkup.app.map.MeetMapPreviewView
import org.linkup.app.map.MeetMapClickBinder
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.CompassMode
import org.linkup.app.protocol.CompassPlot
import org.linkup.app.protocol.FindCompass
import org.linkup.app.protocol.FindWarmth
import org.linkup.app.protocol.HeatmapSyncSettings
import org.linkup.app.protocol.PairingPromptState
import org.linkup.app.protocol.ParsedPin
import org.linkup.app.protocol.ParsedPinMessage
import org.linkup.app.protocol.PinFix
import org.linkup.app.protocol.PinGuidance
import org.linkup.app.protocol.PinLinkCodec
import org.linkup.app.protocol.PinLinkException
import org.linkup.app.protocol.PinStatus
import org.linkup.app.protocol.PinStrings
import org.linkup.app.protocol.GuidanceState
import org.linkup.app.protocol.Radar3
import org.linkup.app.protocol.WarmthLevel
import org.linkup.app.protocol.WarmthState
import org.linkup.app.protocol.ReportCategory
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportSnapshot
import org.linkup.app.protocol.ReportStatus
import org.linkup.app.protocol.UsernameValidationResult
import org.linkup.app.protocol.UsernameValidator
import org.linkup.app.signal.CompassAccuracy
import org.linkup.app.signal.CompassMath
import org.linkup.app.signal.RadarHeading
import org.linkup.app.ui.AnnouncementsNavController
import org.linkup.app.ui.AnnouncementsNavSnapshot
import org.linkup.app.widget.LinkUpAppWidgetProvider
import org.linkup.app.ui.CompassSensorTracker
import org.linkup.app.ui.ConversationNavController
import org.linkup.app.ui.ConversationPreviewFormatter
import org.linkup.app.ui.DestructiveConfirmDialog
import org.linkup.app.ui.FieldReadinessPanel
import org.linkup.app.ui.MeetLinkCodec
import org.linkup.app.ui.ParsedMeetLink
import org.linkup.app.ui.PoiMeetingDraftController
import org.linkup.app.ui.PoiMeetingStrings
import org.linkup.app.ui.OrganizerKeyConfirmDialog
import org.linkup.app.ui.PoiMeetingTarget
import org.linkup.app.ui.QrCodeRenderer
import org.linkup.app.ui.QrScanActivity
import org.linkup.app.ui.CompassDialView
import org.linkup.app.ui.RadarCanvasView
import org.linkup.app.ui.Radar6CanvasLayout
import org.linkup.app.ui.Radar6FindOverlay
import org.linkup.app.ui.ReleaseWording
import org.linkup.app.ui.theme.CrowdScale
import org.linkup.app.ui.theme.LinkUpTheme
import org.linkup.app.uplink.UplinkOptIn
import kotlin.math.roundToInt

/**
 * Three-tab LinkUp Android UI matching iOS visual parity (docs/ui-ref/ios/):
 * - Tab 0: Radar (status pills, 300dp concentric radar, Nearby Peers cards)
 * - Tab 1: Messages (Paired Friends list + iOS-style chat thread & composer sheet)
 * - Tab 2: Alerts (Announcements + map; Live Stages/Up Next/wait pills removed, parity with iOS main)
 * Debug logs & demo tools live strictly inside modal Event Log / Pair & Keys sheets.
 */
class MainActivity : Activity(), LinkUpUiListener {
    private var bleService: LinkUpBleService? = null
    private var bound = false
    private var activeTab = 0
    private var stagesMapMode = false
    private var currentHeadingDeg = 0.0
    private var notificationsAskedOnce = false
    private var notifExplainerShowing = false
    private var usernameOnboardingShowing = false
    /** P1 11a6cd45: Step 2 of the first run (the single Bluetooth explainer) is on screen. */
    private var bluetoothExplainerShowing = false
    private var reportConfirmDialogShowing = false
    private var bluetoothRequestedThisSession = false
    private var lastQrUriRendered: String? = null
    private var lastQrStatus: String = ""
    private var lastQrStatusIsError: Boolean = false
    /** QR-PAIR-FIX: a scan result that arrived before the service binding (see onActivityResult). */
    private var pendingScannedQrUri: String? = null
    private var activeSasDialog: AlertDialog? = null
    /** RADAR-3 §3: the one-time "share your position" prompt is showing. */
    private var locationPromptShowing = false
    /** RADAR-3 §3: Settings row label is computed from the persisted toggle in renderState. */
    private var sharePositionButton: Button? = null
    /** Runs after the user grants location for RADAR-3 (toggle/prompt "Share"). */
    private var pendingShareAfterLocationPermission = false
    private var activeSasDialogKey: String? = null
    private var bannerMessage: String? = null
    private var bannerIsError: Boolean = false

    // REDESIGN-1 dark theme tokens applied app-wide (ui/theme/LinkUpTheme.kt, docs/design/tokens.md).
    // `night` is pinned to the theme so dialogs / system bars match the dark-only scheme.
    private val night: Boolean
        get() = LinkUpTheme.IS_DARK
    private val canvasColor get() = LinkUpTheme.background
    // `surface` = tokens.md `surface1` (solid cards); `elevatedSurface` = `surface2` (pressed/nested).
    private val surface get() = LinkUpTheme.surface1
    private val elevatedSurface get() = LinkUpTheme.surface2
    private val dividerColor get() = LinkUpTheme.glassBorder
    private val textColor get() = LinkUpTheme.textPrimary
    private val secondary get() = LinkUpTheme.textSecondary
    private val accent get() = LinkUpTheme.accent
    private val green get() = LinkUpTheme.accent
    private val violet get() = LinkUpTheme.violet
    private val violetSoft get() = LinkUpTheme.violetSoft
    // REDESIGN-3: the only "warning" colours the palette allows are the CROWD-COLORS tokens
    // (tokens.md §1c) — no stray #FFD60A/#FF9F0A system yellows/oranges.
    private val yellow get() = CrowdScale.YELLOW
    private val orange get() = CrowdScale.ORANGE
    private val red get() = LinkUpTheme.alert

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()

    /** QR-PAIR-FIX: side of the white QR plate in the pairing sheet (fits the dialog on a 360 dp phone). */
    private fun qrPlateSidePx(): Int =
        minOf(dp(280), resources.displayMetrics.widthPixels - dp(110)).coerceAtLeast(dp(210))

    private fun withAlpha(color: Int, alphaFraction: Float): Int =
        LinkUpTheme.withAlpha(color, alphaFraction)

    private fun rounded(color: Int, radiusDp: Int = 14, strokeColor: Int? = null): GradientDrawable =
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
            if (strokeColor != null) setStroke(dp(1), strokeColor)
        }

    private fun dialogTheme(): Int = if (night) {
        android.R.style.Theme_DeviceDefault_Dialog_Alert
    } else {
        android.R.style.Theme_DeviceDefault_Light_Dialog_Alert
    }

    private lateinit var compassTracker: CompassSensorTracker

    // Top chrome & bottom navigation
    private lateinit var appTitle: TextView
    private lateinit var toolbarRow: LinearLayout
    private lateinit var radarToolPill: LinearLayout
    private lateinit var messagesToolPill: LinearLayout
    private lateinit var stagesToolPill: LinearLayout
    private lateinit var compassChipView: TextView
    private lateinit var inlineBannerView: TextView
    private lateinit var tabButtons: List<Button>
    private lateinit var tabContainers: List<View>

    // Tab 0: Radar
    private lateinit var bleStatusPill: TextView
    private lateinit var radarBluetoothOffBanner: LinearLayout
    /** P1 11a6cd45 Limited Read-Only Mode banner (Bluetooth declined/denied): Radar only, never blocking. */
    private lateinit var radarLimitedModeBanner: LinearLayout
    private lateinit var radarLimitedModeMessage: TextView
    private lateinit var radarLimitedModeAction: TextView
    private lateinit var radarLimitedModeSettings: TextView
    /**
     * FIELD-PERMISSION-AUDIT: the compact warning that names the **one** specific missing capability.
     * Distinct from [radarLimitedModeBanner] on purpose: that one is the mesh-wide "Limited Read-Only
     * Mode" (declined or denied Bluetooth as a whole), this one is per-capability
     * (scan / be findable / connect / Location) and is what makes a silently inert radar explain itself.
     */
    private lateinit var fieldWarningBanner: LinearLayout
    private lateinit var fieldWarningText: TextView
    private lateinit var fieldWarningAction: TextView
    /** FIELD-PERMISSION-AUDIT: live "Field readiness" diagnostic (state per capability + sample evidence). */
    private lateinit var fieldReadinessPanel: FieldReadinessPanel
    private lateinit var radarHeadingToggle: TextView
    private lateinit var radarCanvas: RadarCanvasView
    private lateinit var compassDial: CompassDialView
    private var currentHeadingAccuracy: Int = CompassAccuracy.MEDIUM
    private var radarHeadingUp: Boolean = true
    private lateinit var nearbyHeaderTitle: TextView
    private lateinit var nearbyHeadingLabel: TextView
    private lateinit var radarPeersContainer: LinearLayout

    // RADAR-6 Phase 2 UI: bridge-driven radar/Find. Null bridge = unchanged RADAR-3/RSSI path.
    private var radar6FindOverlay: Radar6FindOverlay? = null
    private var radar6FindPeerId: String? = null
    private var radar6FindPeerName: String? = null
    private var radar6FindPeerBytes: Bytes8? = null
    private var radar6TurnActive: Boolean = false
    private var radar6TurnRssiDbm: Int? = null

    // FIND-WARMTH: the headline is a level by best distance; RSSI only feeds the secondary arrow.
    private val radar6FindWarmth = FindWarmth()
    private var radar6FindWarmthState: WarmthState? = null
    private var radar6FindWarmthLastStepSec = 0.0
    /** FIND-COMPASS state for the selected friend; reset on every Find start/exit. */
    private var radar6CompassState = FindCompass.newState()

    // Tab 1: Conversations
    private lateinit var notificationsOffBanner: LinearLayout
    private lateinit var messagesBluetoothOffBanner: LinearLayout
    private lateinit var pairedFriendsCard: LinearLayout
    private lateinit var messagesEmptyCard: LinearLayout
    private lateinit var noConversationsCard: LinearLayout
    private lateinit var friendsSectionLabel: TextView
    private lateinit var friendsWithoutMsgsCard: LinearLayout
    private lateinit var unknownSectionLabel: TextView
    private lateinit var unknownSendersCard: LinearLayout
    private val conversationNav = ConversationNavController()

    // Dedicated full-page conversation screen (P1 2a70c643 — never a modal/popup)
    private lateinit var usernameOnboardingView: LinearLayout
    private lateinit var onboardingNameInput: EditText
    private lateinit var onboardingErrorView: TextView
    private lateinit var onboardingByteCounterView: TextView
    private lateinit var onboardingContinueBtn: Button
    private lateinit var topHeaderView: LinearLayout
    private lateinit var bottomNavWrapper: LinearLayout
    private lateinit var conversationPageView: LinearLayout
    private lateinit var conversationBackBtn: Button
    private lateinit var conversationTitleView: TextView
    private lateinit var conversationSubtitleView: TextView
    private lateinit var conversationThreadScroll: ScrollView
    private lateinit var conversationThreadBox: LinearLayout
    private lateinit var chatBluetoothOffBanner: LinearLayout
    private lateinit var conversationInput: EditText
    private lateinit var conversationSendBtn: Button
    private lateinit var conversationByteCounter: TextView
    private var lastRenderedConversationKey: String? = null
    private var lastRenderedConversationMsgCount: Int = -1
    private var backInvokedCallback: Any? = null

    // Tab 2: Alerts (List | Map segmented control)
    private lateinit var mainScrollView: ScrollView
    private lateinit var stagesSegmentBar: LinearLayout
    private lateinit var segListBtn: Button
    private lateinit var segMapBtn: Button
    private lateinit var mapHostContainer: FrameLayout
    private var festivalMapView: FestivalMapView? = null
    private var mapLifecycleStarted = false
    private var mapLifecycleResumed = false
    private lateinit var announcementsEntryCard: LinearLayout
    private lateinit var announcementsIconView: TextView
    private lateinit var announcementsSubtitleView: TextView
    private lateinit var announcementsBadgeView: TextView
    private lateinit var announcementsPageView: LinearLayout
    private lateinit var announcementsPageListBox: LinearLayout
    private lateinit var announcementsPageScroll: ScrollView
    private val announcementsNav = AnnouncementsNavController()
    private var pendingOpenAnnouncements = false
    private var pendingOpenStages = false

    // Modal sheet views (hidden by default)
    private lateinit var pairingSheetView: LinearLayout
    private lateinit var qrImageView: ImageView
    private lateinit var qrUriView: TextView
    private lateinit var displayNameInput: EditText
    private lateinit var pairInput: EditText
    private lateinit var qrStatusView: TextView

    // Conversation navigation & full-page view state managed by conversationNav
    private var activityStarted: Boolean = false
    private var bluetoothReceiverRegistered: Boolean = false

    private val bluetoothStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val state = BluetoothStateReceiverCompat.extractAdapterState(intent) ?: return
            runOnUiThread {
                if (state == BluetoothAdapter.STATE_ON) {
                    maybeResumeTransportWhenBluetoothReady()
                }
                renderState()
            }
        }
    }

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val svc = (service as LinkUpBleService.LocalBinder).service
            bleService = svc
            bound = true
            svc.addListener(this@MainActivity)
            svc.setAppForeground(activityStarted)
            festivalMapView?.bindSharedLocationSource(svc.sharedLocation)
            syncLocationUiState(svc)
            renderState()
            if (pendingOpenStages) {
                pendingOpenStages = false
                selectTab(AnnouncementsNavSnapshot.TAB_STAGES)
            }
            if (pendingOpenAnnouncements) {
                pendingOpenAnnouncements = false
                openAnnouncementsFromNotification()
            }
            svc.setActiveChatPeer(conversationNav.openPeerId())
            pendingScannedQrUri?.let { uri ->
                pendingScannedQrUri = null
                applyQrImportOutcome(svc.importQrUri(uri))
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            festivalMapView?.bindSharedLocationSource(null)
            bleService?.removeListener(this@MainActivity)
            bleService = null
            bound = false
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        actionBar?.hide()
        window.statusBarColor = canvasColor
        window.navigationBarColor = canvasColor

        val root = buildRootUi()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            root.setOnApplyWindowInsetsListener { view, insets ->
                val bars = insets.getInsets(
                    WindowInsets.Type.systemBars() or
                        WindowInsets.Type.displayCutout() or
                        WindowInsets.Type.ime(),
                )
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
            window.insetsController?.setSystemBarsAppearance(
                if (night) 0 else WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                    WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
                WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                    WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
            )
        }
        setContentView(root)
        restoreNavigationState(savedInstanceState, intent)
        registerBackNavigation()

        compassTracker = CompassSensorTracker(
            context = this,
            onHeadingChanged = { heading ->
                currentHeadingDeg = heading
                // LOC-RSSI-EST C2: one (heading, RSSI) pair per compass update while a turn runs.
                if (radar6TurnActive) {
                    val bridge = bleService as? Radar6FindBridge
                    val peerId = radar6FindPeerBytes
                    val rssi = radar6TurnRssiDbm
                    if (bridge != null && peerId != null && rssi != null) {
                        bridge.addRadar6TurnSample(peerId, heading, rssi)
                    }
                }
                runOnUiThread { updateRadarOnly() }
            },
            onSensorAccuracyChanged = { accuracy ->
                currentHeadingAccuracy = accuracy
                runOnUiThread { updateRadarOnly() }
            },
        )

        val intent = Intent(this, LinkUpBleService::class.java)
        bindService(intent, connection, Context.BIND_AUTO_CREATE)
        advanceFirstRun()
    }

    override fun onStart() {
        super.onStart()
        activityStarted = true
        registerBluetoothStateReceiver()
        bleService?.setAppForeground(true)
        syncLocationUiState()
        festivalMapView?.let {
            if (!mapLifecycleStarted) {
                it.onStart()
                mapLifecycleStarted = true
            }
        }
    }

    override fun onResume() {
        super.onResume()
        renderLimitedModeBanner()
        compassTracker.start()
        festivalMapView?.let {
            if (!mapLifecycleResumed) {
                it.onResume()
                mapLifecycleResumed = true
            }
        }
        maybeResumeTransportWhenBluetoothReady()
        renderState()
        // FIELD-PERMISSION-AUDIT: refreshed on resume so returning from App Settings clears the warning
        // without a restart — and so a capability the OS auto-revoked shows up immediately.
        renderFieldReadiness()
        bleService?.setActiveChatPeer(conversationNav.openPeerId())
    }

    override fun onPause() {
        bleService?.setActiveChatPeer(null)
        compassTracker.stop()
        festivalMapView?.let {
            if (mapLifecycleResumed) {
                it.onPause()
                mapLifecycleResumed = false
            }
        }
        super.onPause()
    }

    override fun onStop() {
        activityStarted = false
        syncLocationUiState()
        // RADAR-6 B2: never keep the 1 s Find GPS listener + 2 s FLAG_REQ running in the background.
        stopRadar6Find()
        unregisterBluetoothStateReceiver()
        bleService?.setActiveChatPeer(null)
        bleService?.setAppForeground(false)
        festivalMapView?.let {
            if (mapLifecycleStarted) {
                it.onStop()
                mapLifecycleStarted = false
            }
        }
        super.onStop()
    }

    override fun onLowMemory() {
        super.onLowMemory()
        festivalMapView?.onLowMemory()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        for ((k, v) in announcementsNav.toStateMap()) {
            outState.putString(k, v)
        }
        if (!conversationNav.isConversationOpen() && !announcementsNav.isOpen() &&
            activeTab == ConversationNavController.TAB_CONVERSATIONS
        ) {
            val snap = conversationNav.snapshot()
            conversationNav.restoreFromStateMap(
                conversationNav.toStateMap() + (ConversationNavController.KEY_LIST_SCROLL_Y to mainScrollView.scrollY.toString()),
            )
            if (snap.activeTab != activeTab) {
                conversationNav.selectTab(activeTab)
            }
        }
        for ((k, v) in conversationNav.toStateMap()) {
            outState.putString(k, v)
        }
        festivalMapView?.onSaveInstanceState(outState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES, false)) {
            // PARITY 7ba130d0: widget tap -> Stages tab (same tab for both widget sizes).
            intent.removeExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES)
            selectTab(AnnouncementsNavSnapshot.TAB_STAGES)
            return
        }
        if (intent.getBooleanExtra(EXTRA_OPEN_ANNOUNCEMENTS, false)) {
            if (bleService != null) {
                openAnnouncementsFromNotification()
            } else {
                pendingOpenAnnouncements = true
            }
            return
        }
        handleDirectConversationIntent(intent)
    }

    @Suppress("DEPRECATION")
    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (usernameOnboardingShowing) {
            finish()
            return
        }
        if (announcementsNav.isOpen()) {
            closeAnnouncementsPage()
            return
        }
        if (conversationNav.isConversationOpen()) {
            closeConversationPage()
            return
        }
        super.onBackPressed()
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            (backInvokedCallback as? OnBackInvokedCallback)?.let { cb ->
                runCatching { onBackInvokedDispatcher.unregisterOnBackInvokedCallback(cb) }
            }
            backInvokedCallback = null
        }
        festivalMapView?.onDestroy()
        festivalMapView = null
        mapLifecycleStarted = false
        mapLifecycleResumed = false
        if (bound) {
            bleService?.removeListener(this)
            unbindService(connection)
            bound = false
        }
        super.onDestroy()
    }

    private fun isPostNotificationsGranted(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun hasPromptedNotificationsOnce(): Boolean =
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_NOTIF_PROMPTED_ONCE, false)

    private fun markNotificationsPromptedOnce() {
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_NOTIF_PROMPTED_ONCE, true)
            .apply()
    }

    /** P1 `11a6cd45`: "Not now" on the Bluetooth explainer, or a denial, enters Limited Read-Only Mode. */
    private fun isLimitedModeChosen(): Boolean =
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_LIMITED_MODE, false)

    private fun setLimitedModeChosen(chosen: Boolean) {
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_LIMITED_MODE, chosen)
            .apply()
    }

    private fun hasPromptedBleOnce(): Boolean =
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_BLE_PROMPTED_ONCE, false)

    private fun markBlePromptedOnce() {
        getSharedPreferences(NOTIF_PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_BLE_PROMPTED_ONCE, true)
            .apply()
    }

    /**
     * P1 `11a6cd45`: the single source of truth for "what should happen with the mesh permission now".
     * Built from three cheap facts plus the two persisted user intents, then resolved by the pure matrix in
     * [OnboardingPermissionPolicy] (granted / limited / prompt-once / settings-required).
     */
    private fun bluetoothPermissionDecision(): OnboardingDecision {
        val missing = BlePermissions.missingBlePermissions(this)
        val askedBefore = hasPromptedBleOnce()
        return OnboardingPermissionPolicy.decide(
            OnboardingPermissionInput(
                feature = OnboardingFeature.BLUETOOTH,
                granted = missing.isEmpty(),
                askedBefore = askedBefore,
                canAskAgain = !askedBefore || missing.any { shouldShowRequestPermissionRationale(it) },
                optedOut = isLimitedModeChosen(),
            )
        )
    }

    /**
     * The **only** place a denied Bluetooth permission may be requested again: an explicit user tap
     * ("Allow again" on the Limited Mode banner or the status pill). The OS dialog never re-fires on its own,
     * and once the OS stops offering it the tap goes straight to App Settings instead of doing nothing.
     */
    private fun requestBlePermissionsFromUserAction() {
        val missing = BlePermissions.missingBlePermissions(this)
        if (missing.isEmpty()) {
            startBleService()
            return
        }
        val canAsk = missing.any { shouldShowRequestPermissionRationale(it) }
        if (!canAsk && hasPromptedBleOnce()) {
            setLimitedModeChosen(true)
            renderState()
            openAppDetailsSettings()
            return
        }
        setLimitedModeChosen(false)
        markBlePromptedOnce()
        requestPermissions(missing.toTypedArray(), REQ_BLE_PERMS)
    }

    /** LOW-8: username counts as chosen once the user picked a name (or migrated from a real saved name). */
    private fun hasStoredUsername(): Boolean =
        !LocalIdentityStore(this).needsUsernameOnboarding()

    private fun areAppNotificationsEnabled(): Boolean =
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).areNotificationsEnabled()

    /**
     * P1 `11a6cd45` two-step first run (audit §5): username (LOW-8) -> one Bluetooth explainer -> done.
     * Each step starts only after the previous one finished, so prompts never overlap, and nothing optional
     * (camera / map location / notifications) is asked here: those are requested just in time from their own
     * feature.
     */
    private fun advanceFirstRun() {
        if (notifExplainerShowing || bluetoothExplainerShowing || usernameOnboardingShowing) return
        // The Step 2 card is shown once ever, not once per launch: a returning user who already answered it
        // (Enable -> OS dialog, or "Not now" -> Limited Mode) has the persisted flag and is not nagged again.
        val step = FirstRunSequencer.nextStep(
            hasUsername = hasStoredUsername(),
            hasBluetoothPermissions = BlePermissions.hasAllBlePermissions(this),
            bluetoothRequestedThisSession = bluetoothRequestedThisSession ||
                hasPromptedBleOnce() || isLimitedModeChosen(),
        )
        when (step) {
            FirstRunStep.USERNAME -> showUsernameOnboarding()
            FirstRunStep.BLUETOOTH -> showBluetoothExplainer()
            FirstRunStep.DONE -> Unit
        }
    }

    /**
     * Step 2 of the first run: a single focused explainer instead of the old "up to five permissions at once"
     * dump. "Enable Bluetooth" is the only place the first run touches the OS; "Not now" is a first-class
     * choice that enters Limited Read-Only Mode and is never re-prompted automatically.
     */
    private fun showBluetoothExplainer() {
        if (bluetoothExplainerShowing) return
        bluetoothExplainerShowing = true
        val needsLegacyLocation = Build.VERSION.SDK_INT < Build.VERSION_CODES.S
        val message = buildString {
            append(ReleaseWording.BLUETOOTH_EXPLAINER_BODY)
            if (needsLegacyLocation) {
                append("\n\n")
                append(ReleaseWording.BLUETOOTH_EXPLAINER_LOCATION_LEGACY)
            }
        }
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(ReleaseWording.BLUETOOTH_EXPLAINER_TITLE)
            .setMessage(message)
            .setCancelable(false)
            .setPositiveButton(ReleaseWording.BLUETOOTH_EXPLAINER_ENABLE) { _, _ ->
                bluetoothExplainerShowing = false
                bluetoothRequestedThisSession = true
                setLimitedModeChosen(false)
                startBleService()
            }
            .setNegativeButton(ReleaseWording.BLUETOOTH_EXPLAINER_NOT_NOW) { _, _ ->
                bluetoothExplainerShowing = false
                bluetoothRequestedThisSession = true
                setLimitedModeChosen(true)
                renderLimitedModeBanner()
                renderState()
            }
            .show()
    }

    private fun showUsernameOnboarding() {
        if (usernameOnboardingShowing) return
        usernameOnboardingShowing = true
        onboardingNameInput.setText("")
        onboardingErrorView.visibility = View.GONE
        updateUsernameOnboardingState("")
        syncFullPageVisibility()
        onboardingNameInput.post {
            onboardingNameInput.requestFocus()
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showSoftInput(onboardingNameInput, InputMethodManager.SHOW_IMPLICIT)
        }
    }

    private fun updateUsernameOnboardingState(raw: String, explicitError: String? = null) {
        val bytes = UsernameValidator.byteCount(raw)
        val validation = UsernameValidator.validate(raw)
        val valid = validation is UsernameValidationResult.Valid
        onboardingContinueBtn.isEnabled = valid
        onboardingContinueBtn.background = LinkUpTheme.pill(
            this,
            if (valid) accent else withAlpha(accent, 0.35f),
        )
        onboardingContinueBtn.setTextColor(if (valid) LinkUpTheme.onAccent else withAlpha(textColor, 0.55f))

        if (DeveloperTools.IS_AVAILABLE) {
            onboardingByteCounterView.text = "$bytes/${UsernameValidator.MAX_BYTES} B"
            onboardingByteCounterView.setTextColor(if (bytes > UsernameValidator.MAX_BYTES) red else secondary)
            onboardingByteCounterView.visibility = View.VISIBLE
        } else {
            onboardingByteCounterView.visibility = View.GONE
        }

        val message = when {
            explicitError != null -> explicitError
            bytes > UsernameValidator.MAX_BYTES && validation is UsernameValidationResult.Valid ->
                ReleaseWording.shorterNamePreview(validation.value)
            else -> null
        }
        if (message != null) {
            onboardingErrorView.text = message
            onboardingErrorView.visibility = View.VISIBLE
        } else {
            onboardingErrorView.visibility = View.GONE
        }
    }

    private fun submitUsernameOnboarding() {
        val raw = onboardingNameInput.text.toString()
        val result = bleService?.completeUsernameOnboarding(raw)
            ?: LocalIdentityStore(this).completeUsernameOnboarding(raw)
        when (result) {
            is UsernameValidationResult.Valid -> {
                usernameOnboardingShowing = false
                val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.hideSoftInputFromWindow(onboardingNameInput.windowToken, 0)
                syncFullPageVisibility()
                renderState()
                advanceFirstRun()
            }
            is UsernameValidationResult.Invalid -> {
                updateUsernameOnboardingState(raw, explicitError = result.error.message)
            }
        }
    }

    private fun buildUsernameOnboardingPage(): LinearLayout {
        val page = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(20), dp(18), dp(20), dp(20))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
        }

        page.addView(TextView(this).apply {
            text = ReleaseWording.ONBOARDING_NAV_TITLE
            setTextColor(secondary)
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(24) }
        })

        page.addView(TextView(this).apply {
            text = "\u2726"
            textSize = 42f
            setTextColor(violet)
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(16) }
        })

        page.addView(TextView(this).apply {
            text = ReleaseWording.ONBOARDING_HEADING
            setTextColor(textColor)
            textSize = 26f
            LinkUpTheme.styleHeading(this)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(18) }
        })

        onboardingNameInput = styledEditText("Username", bgColor = surface).apply {
            inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_FLAG_CAP_WORDS or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            imeOptions = EditorInfo.IME_ACTION_DONE
            maxLines = 1
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_DONE) {
                    submitUsernameOnboarding()
                    true
                } else {
                    false
                }
            }
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                    updateUsernameOnboardingState(s?.toString().orEmpty())
                }
                override fun afterTextChanged(s: Editable?) = Unit
            })
        }
        page.addView(onboardingNameInput)

        val metaRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(14) }
        }
        onboardingErrorView = TextView(this).apply {
            setTextColor(red)
            textSize = 12f
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        onboardingByteCounterView = TextView(this).apply {
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
            visibility = if (DeveloperTools.IS_AVAILABLE) View.VISIBLE else View.GONE
        }
        metaRow.addView(onboardingErrorView)
        metaRow.addView(onboardingByteCounterView)
        page.addView(metaRow)

        page.addView(TextView(this).apply {
            text = "\u24D8  ${ReleaseWording.ONBOARDING_HINT}"
            setTextColor(secondary)
            textSize = 13f
            setLineSpacing(dp(2).toFloat(), 1f)
        })

        page.addView(View(this).apply {
            layoutParams = LinearLayout.LayoutParams(1, 0, 1f)
        })

        onboardingContinueBtn = pillButton(ReleaseWording.ONBOARDING_CONTINUE, primary = true) {
            submitUsernameOnboarding()
        }.apply {
            isEnabled = false
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        page.addView(onboardingContinueBtn)
        return page
    }

    /**
     * P1 `11a6cd45` (audit §5.1 + §6.4): notifications are optional and **never** part of the first run. The
     * single, non-looping offer happens just in time, the first time the user opens Announcements — that is the
     * feature whose offline alerts actually need it.
     */
    private fun maybeOfferNotificationOptIn() {
        val decision = OnboardingPermissionPolicy.notificationDecision(
            sdkInt = Build.VERSION.SDK_INT,
            granted = isPostNotificationsGranted(),
            askedBefore = hasPromptedNotificationsOnce(),
            canAskAgain = true,
        )
        if (OnboardingPermissionPolicy.shouldRequestNow(decision, requestedThisSession = false)) {
            showFirstLaunchNotificationExplainer()
        }
    }

    private fun showFirstLaunchNotificationExplainer() {
        if (notifExplainerShowing) return
        notifExplainerShowing = true
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(ReleaseWording.NOTIF_EXPLAINER_TITLE)
            .setMessage(
                ReleaseWording.NOTIF_EXPLAINER_BODY + "\n\n" +
                    ReleaseWording.NOTIF_EXPLAINER_FOOTER
            )
            .setCancelable(false)
            .setPositiveButton("Allow notifications") { _, _ ->
                notifExplainerShowing = false
                markNotificationsPromptedOnce()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF_PERM)
                } else {
                    advanceFirstRun()
                }
            }
            .setNegativeButton("Not now") { _, _ ->
                notifExplainerShowing = false
                markNotificationsPromptedOnce()
                renderState()
                advanceFirstRun()
            }
            .show()
    }

    private fun openAppNotificationSettings() {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        }
        runCatching { startActivity(intent) }
    }

    private fun openAppDetailsSettings() {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", packageName, null),
        )
        runCatching { startActivity(intent) }
    }

    private fun isBluetoothAdapterEnabled(): Boolean {
        val mgr = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        return mgr?.adapter?.isEnabled == true
    }

    private fun hasBluetoothConnectPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED

    private fun registerBluetoothStateReceiver() {
        if (bluetoothReceiverRegistered) return
        BluetoothStateReceiverCompat.register(this, bluetoothStateReceiver)
        bluetoothReceiverRegistered = true
    }

    private fun unregisterBluetoothStateReceiver() {
        if (!bluetoothReceiverRegistered) return
        runCatching { unregisterReceiver(bluetoothStateReceiver) }
        bluetoothReceiverRegistered = false
    }

    private fun maybeResumeTransportWhenBluetoothReady() {
        val svc = bleService ?: return
        if (BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = hasStoredUsername(),
                hasBlePermissions = BlePermissions.hasAllBlePermissions(this),
                isBluetoothEnabled = isBluetoothAdapterEnabled(),
                isTransportRunning = svc.isTransportRunning,
            )
        ) {
            startForegroundService(Intent(this, LinkUpBleService::class.java))
            svc.startBleTransport()
        }
    }

    private fun openBluetoothEnableFlow() {
        val route = BluetoothStatePolicy.enableRoute(
            sdkInt = Build.VERSION.SDK_INT,
            hasBluetoothConnectPermission = hasBluetoothConnectPermission(),
        )
        if (route == BluetoothEnableRoute.SYSTEM_ENABLE_PROMPT) {
            val launched = runCatching {
                startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE))
            }.isSuccess
            if (launched) return
        }
        runCatching { startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS)) }
    }

    /**
     * P1 `11a6cd45` Limited Read-Only Mode banner: what the Radar shows when the mesh permission was declined
     * ("Not now" or a denial). It never blocks a tab, never re-opens an OS dialog by itself, and swaps
     * "Allow again" for the App Settings shortcut once the OS stops offering the dialog.
     */
    private fun buildLimitedModeBanner(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = rounded(surface, 14, withAlpha(orange, 0.55f))
        setPadding(dp(12), dp(10), dp(12), dp(10))
        visibility = View.GONE
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = dp(10) }

        radarLimitedModeMessage = TextView(this@MainActivity).apply {
            text = ReleaseWording.LIMITED_MODE_BANNER
            setTextColor(textColor)
            textSize = 12.5f
            setLineSpacing(dp(2).toFloat(), 1f)
        }
        addView(radarLimitedModeMessage)

        val actions = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(8), 0, 0)
        }
        radarLimitedModeAction = TextView(this@MainActivity).apply {
            text = ReleaseWording.LIMITED_MODE_ALLOW_AGAIN
            setTextColor(LinkUpTheme.onAccent)
            textSize = 11.5f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.pill(this@MainActivity, accent)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            isClickable = true
            isFocusable = true
            contentDescription = ReleaseWording.LIMITED_MODE_ALLOW_AGAIN
            setOnClickListener { requestBlePermissionsFromUserAction() }
        }
        radarLimitedModeSettings = TextView(this@MainActivity).apply {
            text = ReleaseWording.LIMITED_MODE_OPEN_SETTINGS
            setTextColor(secondary)
            textSize = 11.5f
            setTypeface(null, Typeface.BOLD)
            setPadding(dp(12), dp(6), 0, dp(6))
            isClickable = true
            isFocusable = true
            contentDescription = ReleaseWording.LIMITED_MODE_OPEN_SETTINGS
            setOnClickListener { openAppDetailsSettings() }
        }
        actions.addView(radarLimitedModeAction)
        actions.addView(radarLimitedModeSettings)
        addView(actions)
    }

    private fun buildBluetoothOffBanner(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        background = rounded(surface, 14, withAlpha(red, 0.55f))
        setPadding(dp(12), dp(10), dp(12), dp(10))
        visibility = View.GONE
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = dp(10) }

        addView(TextView(this@MainActivity).apply {
            text = "\u26A0 ${ReleaseWording.BLUETOOTH_OFF_WARNING}"
            setTextColor(textColor)
            textSize = 12.5f
            setPadding(0, 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        addView(TextView(this@MainActivity).apply {
            text = ReleaseWording.BLUETOOTH_OFF_ACTION
            setTextColor(LinkUpTheme.onAccent)
            textSize = 11.5f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.pill(this@MainActivity, red)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            isClickable = true
            isFocusable = true
            setOnClickListener { openBluetoothEnableFlow() }
        })
    }

    /**
     * Starts the offline mesh, asking for the permissions it needs only when the user asked for it.
     *
     * P1 `11a6cd45`: the OS dialog fires **once** ([OnboardingDecision.PROMPT_ONCE]); a denial drops to Limited
     * Read-Only Mode with an inline banner instead of re-prompting; a permanent denial leaves the banner with
     * the App Settings shortcut; a device restriction explains itself and offers no action at all.
     * `startForegroundService` is only ever called with all BLE grants in place.
     */
    private fun startBleService() {
        val missingBle = BlePermissions.missingBlePermissions(this)
        if (missingBle.isNotEmpty()) {
            when (bluetoothPermissionDecision()) {
                OnboardingDecision.PROMPT_ONCE -> {
                    markBlePromptedOnce()
                    requestPermissions(missingBle.toTypedArray(), REQ_BLE_PERMS)
                }
                OnboardingDecision.SETTINGS_REQUIRED -> {
                    setLimitedModeChosen(true)
                    renderState()
                }
                OnboardingDecision.LIMITED -> {
                    // Already declined once: stay in Limited Mode, never re-fire the dialog on our own.
                    setLimitedModeChosen(true)
                    renderState()
                }
                OnboardingDecision.RESTRICTED -> {
                    // Equipment policy blocks it: no dialog, and the banner offers no Settings route.
                    setLimitedModeChosen(true)
                    renderState()
                }
                OnboardingDecision.ALLOWED -> Unit
            }
            return
        }
        setLimitedModeChosen(false)
        val intent = Intent(this, LinkUpBleService::class.java)
        startForegroundService(intent)
        bleService?.startBleTransport()
        renderState()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_BLE_PERMS) {
            markBlePromptedOnce()
            if (BlePermissions.hasAllBlePermissions(this)) {
                setLimitedModeChosen(false)
                val intent = Intent(this, LinkUpBleService::class.java)
                startForegroundService(intent)
                bleService?.startBleTransport()
            } else {
                // Granted partially or denied: Limited Read-Only Mode, no automatic re-request.
                setLimitedModeChosen(true)
            }
            renderLimitedModeBanner()
            renderState()
        } else if (requestCode == REQ_NOTIF_PERM) {
            // Notifications are optional and just-in-time: refresh the in-app state, prompt nothing else.
            FieldReadinessReader.markAsked(this, FieldPermissionModel.Capability.NOTIFICATIONS)
            renderFieldReadiness()
            renderState()
        } else if (requestCode == REQ_FIELD_PERMS) {
            // FIELD-PERMISSION-AUDIT: the user answered the one capability the compact warning named.
            // Refresh the warning and the panel, and start the mesh if that grant completed the set —
            // an "Allow" tap that changed nothing on screen would be the silent-inert bug again.
            renderFieldReadiness()
            renderLimitedModeBanner()
            if (BlePermissions.hasAllBlePermissions(this)) {
                setLimitedModeChosen(false)
                startBleService()
            }
            renderState()
        } else if (requestCode == FestivalMapView.REQ_CODE_MAP_LOCATION) {
            // MAP-LOC-PROMPT (49679ac1): a grant centres the map; a denial gets the one-time dismissible notice
            // that the offline map, stages and crowd levels still work (there was no in-app notice at all).
            FieldReadinessReader.markAsked(this, FieldPermissionModel.Capability.LOCATION)
            if (grantResults.any { it == PackageManager.PERMISSION_GRANTED }) {
                festivalMapView?.onLocationPermissionGranted()
                bleService?.refreshLocationUpdates()
            } else {
                festivalMapView?.onLocationPermissionDenied()
            }
        } else if (requestCode == REQ_RADAR_LOCATION) {
            val granted = grantResults.any { it == PackageManager.PERMISSION_GRANTED }
            FieldReadinessReader.markAsked(this, FieldPermissionModel.Capability.LOCATION)
            if (pendingShareAfterLocationPermission) {
                pendingShareAfterLocationPermission = false
                if (granted) {
                    bleService?.setLocationSharingEnabled(true)
                } else {
                    Toast.makeText(
                        this,
                        "Location permission is needed to show friends their distance on the radar",
                        Toast.LENGTH_LONG,
                    ).show()
                }
            }
        }
        renderState()
    }

    @Suppress("DEPRECATION")
    @Deprecated("Deprecated in Activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_QR_SCAN && resultCode == RESULT_OK) {
            val uri = data?.getStringExtra(QrScanActivity.EXTRA_QR_URI)?.trim()
            if (!uri.isNullOrEmpty()) {
                val svc = bleService
                if (svc == null) {
                    // QR-PAIR-FIX: if this activity was recreated while the camera was open, the service binding
                    // is not back yet when the result arrives; the scan was dropped as "not ready". Apply it
                    // as soon as the service connects instead.
                    pendingScannedQrUri = uri
                } else {
                    applyQrImportOutcome(svc.importQrUri(uri))
                }
            }
        }
    }

    override fun onStateChanged() {
        runOnUiThread { renderState() }
    }

    /**
     * AUDIT-2 (e9d18722): routes an imported LinkUp link. Organizer keys are never applied straight
     * away: the attendee first confirms the label + key fingerprint, and is warned when the import
     * replaces the organizer already saved on this phone.
     */
    private fun applyQrImportOutcome(outcome: QrImportOutcome) {
        val confirmation = outcome.orgKeyConfirmation
        if (confirmation != null) {
            OrganizerKeyConfirmDialog.show(
                context = this,
                themeResId = dialogTheme(),
                title = confirmation.title,
                message = confirmation.message,
                confirmLabel = confirmation.confirmLabel,
                isReplacement = confirmation.isReplacement,
                onConfirm = {
                    val confirmed = bleService?.confirmOrgKeyImport()
                        ?: QrImportOutcome(ReleaseWording.SERVICE_NOT_READY_ERROR, isError = true)
                    finishQrImport(confirmed)
                },
                onCancel = {
                    bleService?.cancelOrgKeyImport()
                    renderState()
                },
            )
            return
        }
        finishQrImport(outcome)
    }

    private fun finishQrImport(outcome: QrImportOutcome) {
        val display = ReleaseWording.stripErrorPrefix(outcome.message)
        lastQrStatus = display
        lastQrStatusIsError = outcome.isError
        if (!outcome.isError) pairInput.text.clear()
        showInlineBanner(display, outcome.isError)
        renderState()
    }

    private fun showInlineBanner(message: String, isError: Boolean) {
        bannerMessage = message
        bannerIsError = isError
        inlineBannerView.text = if (isError) "\u26A0 $message" else "\u2713 $message"
        inlineBannerView.setTextColor(if (isError) red else green)
        inlineBannerView.background = rounded(withAlpha(if (isError) red else green, 0.16f), 12)
        inlineBannerView.visibility = View.VISIBLE
        inlineBannerView.removeCallbacks(hideBannerRunnable)
        inlineBannerView.postDelayed(hideBannerRunnable, 4_000L)
    }

    private val hideBannerRunnable = Runnable {
        bannerMessage = null
        inlineBannerView.visibility = View.GONE
    }

    private fun selectTab(idx: Int) {
        activeTab = idx
        // RADAR-6 B2: leaving the Radar tab ends Find (overlay, 1 s GPS, 2 s FLAG_REQ).
        if (idx != 0) stopRadar6Find()
        if (conversationNav.isConversationOpen()) {
            conversationNav.selectTab(idx)
            syncConversationPageVisibility()
        } else {
            conversationNav.selectTab(idx)
        }
        appTitle.text = when (idx) {
            0 -> "Compass"
            1 -> ConversationNavController.TAB_LABEL_CONVERSATIONS
            else -> "Alerts"
        }
        compassChipView.visibility = if (idx == 0) View.VISIBLE else View.GONE
        radarToolPill.visibility = if (idx == 0) View.VISIBLE else View.GONE
        syncLocationUiState()
        messagesToolPill.visibility = if (idx == 1) View.VISIBLE else View.GONE
        stagesToolPill.visibility = if (idx == 2) View.VISIBLE else View.GONE
        stagesSegmentBar.visibility = if (idx == 2) View.VISIBLE else View.GONE
        updateStagesViewport()
        tabContainers.forEachIndexed { i, v ->
            v.visibility = if (i == idx) View.VISIBLE else View.GONE
        }
        tabButtons.forEachIndexed { i, btn ->
            val selected = i == idx
            // REDESIGN-3 (5c9b760d): every tab shares one active style — solid green pill with a
            // black icon/label (tokens.md §6). No per-tab colour any more.
            btn.isSelected = selected
            btn.background = if (selected) {
                LinkUpTheme.pill(this, LinkUpTheme.tabPillFill(i))
            } else {
                rounded(Color.TRANSPARENT, 22)
            }
            val tint = if (selected) LinkUpTheme.tabActiveInk(i) else secondary
            btn.setTextColor(tint)
            btn.compoundDrawables.filterNotNull().forEach { it.mutate().setTint(tint) }
        }
        renderState()
    }

    private fun isMapVisible(): Boolean = activityStarted && activeTab == 2 && stagesMapMode

    private fun syncLocationUiState(svc: LinkUpBleService? = bleService) {
        svc?.setRadarOpen(activityStarted && activeTab == 0)
        svc?.setMapOpen(isMapVisible())
    }

    private fun setStagesMapMode(showMap: Boolean) {
        stagesMapMode = showMap
        if (showMap) {
            ensureFestivalMapViewCreated()
        }
        updateStagesViewport()
        syncLocationUiState()
    }

    private fun updateStagesViewport() {
        val showingMap = activeTab == 2 && stagesMapMode
        appTitle.textSize = if (showingMap) 20f else 32f
        mainScrollView.visibility = if (showingMap) View.GONE else View.VISIBLE
        mapHostContainer.visibility = if (showingMap) View.VISIBLE else View.GONE

        segListBtn.background = rounded(if (!stagesMapMode) elevatedSurface else Color.TRANSPARENT, 10)
        segListBtn.setTextColor(if (!stagesMapMode) textColor else secondary)
        segMapBtn.background = rounded(if (stagesMapMode) elevatedSurface else Color.TRANSPARENT, 10)
        segMapBtn.setTextColor(if (stagesMapMode) textColor else secondary)
    }

    private fun ensureFestivalMapViewCreated() {
        if (festivalMapView != null) return
        val mv = FestivalMapView(this).apply {
            heatmapProvider = { bleService?.heatmapSnapshot() }
            gridHeatProvider = { bleService?.heatGridSnapshot() }
            onStageTap = { stageName -> showStageCardSheet(stageName) }
            onPoiFeatureTap = { feature -> showPoiSheet(feature.kind, feature.name, feature) }
            onPoiTap = { kind, name -> showPoiSheet(kind, name, null) }
            onReportButtonTap = { freshFix -> showReportCategoryPicker(freshFix) }
            onReportTap = { reportIdHex -> showReportDetailDialog(reportIdHex) }
            onGpsFixChanged = { lat, lon -> maybePromptNearbyReport(lat, lon) }
        }
        mapHostContainer.removeAllViews()
        mapHostContainer.addView(
            mv,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        festivalMapView = mv
        bleService?.let {
            mv.bindSharedLocationSource(it.sharedLocation)
            mv.setReports(it.activeMapReportsSnapshot())
        }
        mv.onStart()
        mapLifecycleStarted = true
        mv.onResume()
        mapLifecycleResumed = true
        syncLocationUiState()
    }

    private fun showReportCategoryPicker(freshFix: Pair<Double, Double>?) {
        val svc = bleService ?: return
        if (freshFix == null) {
            when (festivalMapView?.currentReportFixState()) {
                ReportProtocol.ReportFixState.NO_PERMISSION -> {
                    requestPermissions(
                        arrayOf(
                            android.Manifest.permission.ACCESS_FINE_LOCATION,
                            android.Manifest.permission.ACCESS_COARSE_LOCATION,
                        ),
                        FestivalMapView.REQ_CODE_MAP_LOCATION,
                    )
                }
                ReportProtocol.ReportFixState.OUTSIDE_VENUE -> {
                    Toast.makeText(
                        this,
                        "Outside the event area",
                        Toast.LENGTH_SHORT,
                    ).show()
                }
                ReportProtocol.ReportFixState.WAITING_FOR_GPS,
                ReportProtocol.ReportFixState.OK,
                null,
                -> {
                    Toast.makeText(
                        this,
                        "Waiting for GPS",
                        Toast.LENGTH_SHORT,
                    ).show()
                }
            }
            return
        }
        if (!svc.canSendMapReportNow()) {
            Toast.makeText(this, "Try again in a few minutes.", Toast.LENGTH_SHORT).show()
            return
        }
        val (lat, lon) = freshFix
        val labels = ReportCategory.entries.map { "${it.iconGlyph}  ${it.label}" }.toTypedArray()
        AlertDialog.Builder(this, dialogTheme())
            .setTitle("Report an issue here")
            .setItems(labels) { _, which ->
                val cat = ReportCategory.entries[which]
                when (val res = svc.sendMapReport(cat, lat, lon)) {
                    is LinkUpBleService.MapReportSendResult.Sent -> {
                        festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                        showInlineBanner("Reported: ${cat.label}", isError = false)
                    }
                    is LinkUpBleService.MapReportSendResult.RateLimited -> {
                        showInlineBanner(res.message, isError = true)
                    }
                    is LinkUpBleService.MapReportSendResult.InvalidLocation -> {
                        showInlineBanner(res.message, isError = true)
                    }
                }
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun showReportDetailDialog(reportIdHex: String) {
        val svc = bleService ?: return
        val report = svc.mapReportSnapshot(reportIdHex) ?: return
        if (report.status != ReportStatus.ACTIVE && report.status != ReportStatus.ESCALATED) {
            festivalMapView?.setReports(svc.activeMapReportsSnapshot())
            return
        }
        val remMin = ((report.expiresAt - System.currentTimeMillis() / 1000L) / 60L).coerceAtLeast(1L)
        val statusLine = if (report.status == ReportStatus.ESCALATED) {
            "Confirmed (${report.countLabel()} confirmations)"
        } else {
            "${report.countLabel()} confirmations"
        }
        val isOwn = svc.isOwnMapReport(report)
        val voted = svc.hasVotedOnMapReport(report.id)
        val msg = buildString {
            append(statusLine)
            append("\nExpires in ~$remMin min")
            if (isOwn) append("\nReported by you.")
            else if (voted) append("\nYou already voted.")
        }
        val builder = AlertDialog.Builder(this, dialogTheme())
            .setTitle("${report.category.iconGlyph} ${report.category.label}")
            .setMessage(msg)
        if (!isOwn && !voted) {
            builder.setPositiveButton("Yes, still valid") { _, _ ->
                if (svc.sendMapReportVote(report.id, yes = true)) {
                    festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                    Toast.makeText(this, "Confirmation sent.", Toast.LENGTH_SHORT).show()
                }
            }
            builder.setNegativeButton("No") { _, _ ->
                if (svc.sendMapReportVote(report.id, yes = false)) {
                    festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                    Toast.makeText(this, "Response sent.", Toast.LENGTH_SHORT).show()
                }
            }
        } else {
            builder.setPositiveButton("Close", null)
        }
        if (svc.hasOrganizerSigningKey()) {
            builder.setNeutralButton("Resolved") { _, _ ->
                if (svc.sendMapReportResolve(report.id)) {
                    festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                    showInlineBanner("Report marked resolved.", isError = false)
                }
            }
        }
        builder.show()
    }

    private fun maybePromptNearbyReport(lat: Double, lon: Double) {
        if (reportConfirmDialogShowing || usernameOnboardingShowing || notifExplainerShowing ||
            bluetoothExplainerShowing
        ) {
            return
        }
        val svc = bleService ?: return
        val report = svc.nextPromptableMapReport(lat, lon) ?: return
        reportConfirmDialogShowing = true
        svc.markMapReportPrompted(report)
        AlertDialog.Builder(this, dialogTheme())
            .setTitle("${report.category.iconGlyph} ${report.category.label}")
            .setMessage("Is this still valid?\n\n${report.statusBadgeText()}")
            .setPositiveButton("Yes") { _, _ ->
                reportConfirmDialogShowing = false
                if (svc.sendMapReportVote(report.id, yes = true)) {
                    festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                }
            }
            .setNegativeButton("No") { _, _ ->
                reportConfirmDialogShowing = false
                if (svc.sendMapReportVote(report.id, yes = false)) {
                    festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                }
            }
            .setOnDismissListener { reportConfirmDialogShowing = false }
            .show()
    }

    private fun showStageCardSheet(stageName: String) {
        val svc = bleService
        val card = svc?.stageCardsSnapshot()?.firstOrNull {
            it.stage.equals(stageName, ignoreCase = true)
        } ?: StageCardState(
            stage = stageName,
            act = "Schedule pending",
            next = null,
            queueMin = null,
            organizerCrowd = null,
            localHllCount = svc?.crowdTotalEstimate()?.estimatedCount ?: 0,
            createdAt = 0L,
        )
        val wrapper = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(10), dp(16), dp(12))
        }
        val cardContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 16)
        }
        cardContainer.addView(buildStageCardItemView(card, clickable = false))
        wrapper.addView(cardContainer)
        var sheetDialog: AlertDialog? = null
        wrapper.addView(pillButton(PoiMeetingStrings.ACTION_MEET_HERE, primary = true) {
            sheetDialog?.dismiss()
            val stageFeature = festivalMapView?.findStageFeature(card.stage)
            val target = stageFeature?.let {
                PoiMeetingTarget(it.id, card.stage, it.anchorLat, it.anchorLon)
            }
            showPoiMeetingComposerDialog(card.stage, target)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(12) }
        })
        sheetDialog = AlertDialog.Builder(this, dialogTheme())
            .setTitle(card.stage)
            .setView(wrapper)
            .setPositiveButton("Done", null)
            .show()
    }

    private fun showPoiSheet(kind: String, name: String?, feature: MapV1Feature? = null) {
        val displayTitle = name?.takeIf { it.isNotBlank() } ?: MapPalette.humanKindLabel(kind)
        val kindColor = MapPalette.colorOf(MapPalette.hexForKind(kind, night))
        val wrapper = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(10), dp(16), dp(12))
        }
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(surface, 16)
            setPadding(dp(16), dp(16), dp(16), dp(16))
        }
        val badge = TextView(this).apply {
            text = MapPalette.shortGlyphForKind(kind)
            gravity = Gravity.CENTER
            setTextColor(if (kind == "charging" || kind == "info") LinkUpTheme.onAccent else LinkUpTheme.textPrimary)
            textSize = 16f
            setTypeface(null, Typeface.BOLD)
            background = rounded(kindColor, 12)
            layoutParams = LinearLayout.LayoutParams(dp(46), dp(46)).apply { marginEnd = dp(14) }
        }
        val textCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        textCol.addView(TextView(this).apply {
            text = displayTitle
            setTextColor(textColor)
            textSize = 17f
            setTypeface(null, Typeface.BOLD)
        })
        textCol.addView(TextView(this).apply {
            text = MapPalette.humanKindLabel(kind)
            setTextColor(kindColor)
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            background = rounded(withAlpha(kindColor, 0.16f), 10)
            setPadding(dp(8), dp(3), dp(8), dp(3))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(6) }
        })
        card.addView(badge)
        card.addView(textCol)
        wrapper.addView(card)

        var poiDialog: AlertDialog? = null
        wrapper.addView(pillButton(PoiMeetingStrings.ACTION_MEET_HERE, primary = true) {
            poiDialog?.dismiss()
            val target = feature?.let {
                PoiMeetingTarget(it.id, displayTitle, it.anchorLat, it.anchorLon)
            }
            showPoiMeetingComposerDialog(displayTitle, target)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(12) }
        })

        poiDialog = AlertDialog.Builder(this, dialogTheme())
            .setTitle(displayTitle)
            .setView(wrapper)
            .setPositiveButton("Done", null)
            .show()
    }

    /**
     * e3fb4c89: Festival POI meeting-point message composer.
     * Uses existing paired friends and existing LinkUpBleService.sendMessage — zero GPS,
     * zero backend, zero wire changes, explicit recipient & confirmation gate.
     */
    private fun showPoiMeetingComposerDialog(poiName: String, target: PoiMeetingTarget? = null) {
        val svc = bleService
        val friends = svc?.getSortedPairedFriends().orEmpty()
        val controller = PoiMeetingDraftController(poiName, target)

        val scroll = ScrollView(this)
        val body = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(12), dp(16), dp(12))
        }
        scroll.addView(body)

        val errorView = TextView(this).apply {
            setTextColor(red)
            textSize = 12f
            setPadding(0, 0, 0, dp(8))
            visibility = View.GONE
        }
        body.addView(errorView)

        if (friends.isEmpty()) {
            val emptyBox = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = rounded(surface, 14)
                setPadding(dp(16), dp(16), dp(16), dp(16))
            }
            emptyBox.addView(TextView(this).apply {
                text = PoiMeetingStrings.NO_FRIENDS_TITLE
                setTextColor(textColor)
                textSize = 16f
                setTypeface(null, Typeface.BOLD)
            })
            emptyBox.addView(TextView(this).apply {
                text = PoiMeetingStrings.NO_FRIENDS_DETAIL
                setTextColor(secondary)
                textSize = 13f
                setPadding(0, dp(6), 0, 0)
            })
            body.addView(emptyBox)
            AlertDialog.Builder(this, dialogTheme())
                .setTitle(poiName)
                .setView(scroll)
                .setNegativeButton(PoiMeetingStrings.CANCEL) { _, _ -> controller.cancelDraft() }
                .show()
            return
        }

        body.addView(sectionLabel("Choose a friend"))
        val friendButtons = ArrayList<Pair<Bytes8, Button>>()
        val friendsList = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(8), dp(8), dp(8), dp(8))
        }
        fun refreshFriendSelection() {
            for ((uid, btn) in friendButtons) {
                val selected = controller.selectedFriendId == uid
                btn.background = rounded(if (selected) withAlpha(accent, 0.2f) else Color.TRANSPARENT, 10, if (selected) accent else null)
                btn.setTextColor(if (selected) accent else textColor)
            }
        }
        for (f in friends) {
            val btn = Button(this).apply {
                text = f.displayName
                isAllCaps = false
                gravity = Gravity.START or Gravity.CENTER_VERTICAL
                textSize = 14f
                setTypeface(null, Typeface.BOLD)
                setTextColor(textColor)
                background = rounded(Color.TRANSPARENT, 10)
                stateListAnimator = null
                setPadding(dp(12), dp(10), dp(12), dp(10))
                setOnClickListener {
                    controller.selectedFriendId = f.userId
                    errorView.visibility = View.GONE
                    refreshFriendSelection()
                }
            }
            friendButtons.add(f.userId to btn)
            friendsList.addView(btn)
        }
        body.addView(friendsList)

        body.addView(sectionLabel("Message"))
        val input = styledEditText("Meet at $poiName?").apply {
            setText(controller.messageText)
            setSelection(text.length)
        }
        val counter = TextView(this).apply {
            text = "${controller.trimmedUtf8ByteCount}/280"
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
            gravity = Gravity.END
            setPadding(0, 0, dp(4), dp(4))
        }
        input.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                controller.messageText = s?.toString().orEmpty()
                val bytes = controller.trimmedUtf8ByteCount
                counter.text = "$bytes/280"
                counter.setTextColor(if (bytes > 280) red else secondary)
            }
            override fun afterTextChanged(s: Editable?) = Unit
        })
        body.addView(input)
        body.addView(counter)

        val composerDialog = AlertDialog.Builder(this, dialogTheme())
            .setTitle(poiName)
            .setView(scroll)
            .setNegativeButton(PoiMeetingStrings.CANCEL) { _, _ -> controller.cancelDraft() }
            .setPositiveButton(PoiMeetingStrings.CONFIRM_SEND, null)
            .create()

        composerDialog.setOnShowListener {
            composerDialog.getButton(DialogInterface.BUTTON_POSITIVE)?.setOnClickListener {
                val liveFriends = bleService?.getSortedPairedFriends().orEmpty()
                if (!controller.requestConfirmation(liveFriends)) {
                    errorView.text = controller.errorMessage ?: PoiMeetingStrings.CHOOSE_FRIEND_ERROR
                    errorView.visibility = View.VISIBLE
                    return@setOnClickListener
                }
                errorView.visibility = View.GONE
                val target = controller.selectedFriend(liveFriends) ?: return@setOnClickListener
                AlertDialog.Builder(this, dialogTheme())
                    .setTitle(PoiMeetingStrings.CONFIRM_TITLE)
                    .setMessage("To ${target.displayName}:\n\n${controller.trimmedMessage}")
                    .setNegativeButton(PoiMeetingStrings.CANCEL) { _, _ ->
                        controller.cancelConfirmation()
                    }
                    .setPositiveButton(PoiMeetingStrings.CONFIRM_SEND) { _, _ ->
                        val ok = controller.confirmAndSend(liveFriends) { friend, text ->
                            val currentSvc = bleService ?: return@confirmAndSend false
                            runCatching {
                                currentSvc.sendMessage(friend.userId, text)
                                true
                            }.getOrDefault(false)
                        }
                        if (ok) {
                            composerDialog.dismiss()
                            renderState()
                            showInlineBanner("Sent to ${target.displayName}", isError = false)
                        } else {
                            errorView.text = controller.errorMessage ?: "Couldn't send message. Please try again."
                            errorView.visibility = View.VISIBLE
                        }
                    }
                    .show()
            }
        }
        composerDialog.show()
    }

    private fun cardinalDirection(deg: Double): String {
        val dirs = arrayOf("N", "NE", "E", "SE", "S", "SW", "W", "NW")
        val idx = ((((deg % 360.0) + 360.0) % 360.0) / 45.0).roundToInt() % 8
        return dirs[idx]
    }

    private fun updateRadarOnly() {
        val svc = bleService ?: return
        val pairedLive = svc.peerRegistry.snapshots().filter { it.isPaired }
        syncLocationUiState(svc)
        val radar6Bridge = svc as? Radar6FindBridge
        if (radar6Bridge != null) {
            renderRadar6Radar(radar6Bridge)
        } else {
            radarCanvas.updateRadar(currentHeadingDeg, withRadarPlots(pairedLive), currentHeadingAccuracy, radarHeadingUp)
        }
        val degInt = currentHeadingDeg.roundToInt()
        val card = cardinalDirection(currentHeadingDeg)
        compassChipView.text = "\u27A4 $card"
        nearbyHeadingLabel.text = "$degInt\u00B0 $card"
        updateRadar6FindOverlay()
    }

    /**
     * FIND-COMPASS (877f0fd0): the multi-friend radar canvas is gone from the tab. The same r6
     * data is rendered as a list of friends, each with exactly one Find button. The canvas stays
     * in the tree but GONE, so the old drawing path is deletable in a later step (task a72003be /
     * 31b604f0: "keep the code path deletable, deletion needs alex").
     */
    private fun renderRadar6Radar(bridge: Radar6FindBridge) {
        radarCanvas.visibility = View.GONE
        val data = bridge.radar6RadarData(System.currentTimeMillis() / 1000L)
        renderRadar6FriendList(data?.points.orEmpty(), data?.nearbyNoDirection.orEmpty())
    }

    /** One row per friend: name, the r6 label verbatim (F3) and a Find button. */
    private fun renderRadar6FriendList(points: List<Radar6Point>, listEntries: List<Radar6ListEntry>) {
        radarPeersContainer.removeAllViews()
        val total = points.size + listEntries.size
        if (total == 0) {
            val emptyCard = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                background = rounded(surface, 14)
                setPadding(dp(18), dp(22), dp(18), dp(22))
            }
            emptyCard.addView(TextView(this).apply {
                text = "No friends with a location yet"
                setTextColor(secondary)
                textSize = 14f
                gravity = Gravity.CENTER
            })
            emptyCard.addView(TextView(this).apply {
                text = "Nothing is pointed at until a friend shares a recent location."
                setTextColor(withAlpha(secondary, 0.75f))
                textSize = 12f
                gravity = Gravity.CENTER
                setPadding(0, dp(6), 0, 0)
            })
            radarPeersContainer.addView(emptyCard)
            return
        }
        radarPeersContainer.addView(sectionLabel("Friends ($total)"))
        for (point in points) {
            val label = if (point.bearingKnown) point.label else "${point.label} \u00B7 direction unknown"
            radarPeersContainer.addView(
                radar6FriendRow(point.peerIdHex, point.name, label, point.haloM),
            )
        }
        for (entry in listEntries) {
            radarPeersContainer.addView(
                radar6FriendRow(entry.peerIdHex, entry.name, entry.label, null),
            )
        }
    }

    private fun radar6FriendRow(
        peerIdHex: String,
        name: String,
        label: String,
        haloM: Double?,
    ): LinearLayout {
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(8) }
        }
        val leftCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        leftCol.addView(TextView(this).apply {
            text = name.ifBlank { "Friend" }
            setTextColor(textColor)
            textSize = 15f
            setTypeface(null, Typeface.BOLD)
        })
        leftCol.addView(TextView(this).apply {
            text = if (haloM != null) "$label \u00B7 \u00B1${haloM.roundToInt()} m" else label
            setTextColor(secondary)
            textSize = 11f
            setPadding(0, dp(3), 0, 0)
        })
        row.addView(leftCol)
        val findButton = TextView(this).apply {
            text = "Find"
            setTextColor(LinkUpTheme.onAccent)
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.accentPill(this@MainActivity)
            setPadding(dp(14), dp(6), dp(14), dp(6))
            isClickable = true
            isFocusable = true
            contentDescription = "Find ${name.ifBlank { "friend" }}"
            setOnClickListener { startRadar6Find(peerIdHex, name.ifBlank { "Friend" }) }
        }
        row.addView(findButton)
        row.isClickable = true
        row.isFocusable = true
        row.setOnClickListener { startRadar6Find(peerIdHex, name.ifBlank { "Friend" }) }
        return row
    }

    /** Compact "Nearby, no direction" list under the r6 radar; rows open the same friend card. */
    private fun renderRadar6NoDirection(entries: List<Radar6ListEntry>) {
        radarPeersContainer.removeAllViews()
        if (entries.isEmpty()) return
        radarPeersContainer.addView(sectionLabel("${Radar6CanvasLayout.listHeader()} (${entries.size})"))
        for (entry in entries) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                background = rounded(surface, 14)
                setPadding(dp(14), dp(12), dp(14), dp(12))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) }
                isClickable = true
                isFocusable = true
                setOnClickListener { showRadar6Card(entry.peerIdHex) }
            }
            val leftCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            leftCol.addView(TextView(this).apply {
                text = entry.name.ifBlank { "Friend" }
                setTextColor(textColor)
                textSize = 15f
                setTypeface(null, Typeface.BOLD)
            })
            leftCol.addView(TextView(this).apply {
                text = entry.label
                setTextColor(secondary)
                textSize = 11f
                setPadding(0, dp(3), 0, 0)
            })
            row.addView(leftCol)
            radarPeersContainer.addView(row)
        }
    }

    /** Friend card for an r6 point or no-direction row: name, distance, age, precision, Find/Close. */
    private fun showRadar6Card(peerIdHex: String) {
        val bridge = bleService as? Radar6FindBridge ?: return
        val data = bridge.radar6RadarData(System.currentTimeMillis() / 1000L)
        val point = data?.points?.firstOrNull { it.peerIdHex == peerIdHex }
        val listEntry = data?.nearbyNoDirection?.firstOrNull { it.peerIdHex == peerIdHex }
        val name = point?.name?.takeIf { it.isNotBlank() }
            ?: listEntry?.name?.takeIf { it.isNotBlank() }
            ?: "Friend"
        val snapshot = bridge.radar6FindSnapshot()?.takeIf { it.peerIdHex == peerIdHex }
        val distance = point?.let {
            it.label + if (it.clamped) " (beyond the current range)" else ""
        } ?: listEntry?.label ?: "Nearby, no direction"
        val precision = point?.let { "\u00B1${it.haloM.roundToInt()} m \u00B7 ${it.labelKind}" }
            ?: "No GPS fix yet"
        val age = snapshot?.ageSec?.let { "$it s ago" } ?: "just now"
        // LOC-FUSE §4: the fused method badge, the imprecise hint for points, and the honest
        // "RSSI only" wording for no-direction entries (they have no conflict flag).
        val hints = radar6SourceHints(
            sources = point?.sources ?: listEntry?.sources.orEmpty(),
            imprecise = snapshot?.imprecise == true,
            isListEntry = listEntry != null,
        )
        val message = buildString {
            append("$distance\nUpdated $age \u00B7 $precision")
            hints?.label?.takeIf { it.isNotBlank() }?.let { append("\n$it") }
            hints?.detail?.let { append("\n$it") }
        }
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(name)
            .setMessage(message)
            .setPositiveButton("Find") { _, _ -> startRadar6Find(peerIdHex, name) }
            .setNegativeButton("Close", null)
            .show()
    }

    private fun startRadar6Find(peerIdHex: String, name: String) {
        val bridge = bleService as? Radar6FindBridge ?: return
        val peerId = runCatching { Bytes8.fromHex(peerIdHex) }.getOrNull() ?: return
        bridge.startRadar6Find(peerId)
        radar6FindPeerId = peerIdHex
        radar6FindPeerName = name
        radar6FindPeerBytes = peerId
        radar6TurnActive = false
        radar6TurnRssiDbm = null
        // FIND-WARMTH: a new Find session starts a new median window and 6 s trend warm-up.
        radar6FindWarmth.reset()
        radar6FindWarmthState = null
        radar6FindWarmthLastStepSec = 0.0
        radar6CompassState = FindCompass.newState()
        radar6FindOverlay?.show(name)
        updateRadar6FindOverlay()
    }

    private fun stopRadar6Find() {
        // Guard: onStop and selectTab both call this; the service stop is idempotent, but repeated
        // calls should not hide/relog anything.
        if (radar6FindPeerId == null && radar6FindOverlay?.visibility != View.VISIBLE) return
        radar6TurnActive = false
        (bleService as? Radar6FindBridge)?.stopRadar6Turn()
        (bleService as? Radar6FindBridge)?.stopRadar6Find()
        radar6FindPeerId = null
        radar6FindPeerName = null
        radar6FindPeerBytes = null
        radar6TurnRssiDbm = null
        radar6FindWarmth.reset()
        radar6FindWarmthState = null
        radar6FindWarmthLastStepSec = 0.0
        radar6CompassState = FindCompass.newState()
        radar6FindOverlay?.hide()
    }

    /** LOC-RSSI-EST C2: body-turn capture started from the Find overlay. */
    private fun startRadar6TurnCapture() {
        val bridge = bleService as? Radar6FindBridge ?: return
        val peerId = radar6FindPeerBytes ?: return
        bridge.startRadar6Turn(peerId)
        radar6TurnActive = true
        updateRadar6FindOverlay()
    }

    /** Cancels the current turn (keeps no cone); leaving Find calls the service stop as well. */
    private fun stopRadar6TurnCapture() {
        radar6TurnActive = false
        (bleService as? Radar6FindBridge)?.stopRadar6Turn()
        updateRadar6FindOverlay()
    }

    /** Pushes the service's Find snapshot into the overlay on the existing 1 s render cadence. */
    private fun updateRadar6FindOverlay() {
        val overlay = radar6FindOverlay ?: return
        val peerIdHex = radar6FindPeerId
        if (peerIdHex == null) {
            compassDial.setState(currentHeadingDeg, null, null, "Tap Find on a friend")
            return
        }
        val bridge = bleService as? Radar6FindBridge ?: return
        val snapshot = bridge.radar6FindSnapshot()?.takeIf { it.peerIdHex == peerIdHex }
        val point = bridge.radar6RadarData(System.currentTimeMillis() / 1000L)
            ?.points?.firstOrNull { it.peerIdHex == peerIdHex }
        updateRadar6FindWarmth(snapshot)
        radar6TurnRssiDbm = snapshot?.rssiDbm?.roundToInt()
        // PIN-1 (static pin) wins when the friend has one: the compass points from OUR live
        // position toward the fixed pin and shows the remaining distance. Without a pin the
        // existing FIND-COMPASS r6 plot remains the source.
        val nowSec = System.currentTimeMillis() / 1000L
        var compassArrowDeg: Double? = null
        var compassMode = CompassMode.NO_DATA
        var compassLabel: String? = null
        var compassHint: String? = null
        var compassAccuracyM: Double? = null
        var compassWedgeDeg: Double? = null
        val pin = radar6FindPeerBytes?.let { latestPin(it, radar6FindPeerName ?: "") }
        if (pin != null) {
            val own = (bleService as? LinkUpBleService)?.ownRadarFix(nowSec)
            val guidance = PinLinkCodec.pinGuidance(
                ownLat = own?.lat,
                ownLon = own?.lon,
                ownAccM = own?.fix?.accuracyM,
                pin = pin,
                now = nowSec.toDouble(),
            )
            compassLabel = guidance.label
            // v1.1: accuracy is shown, never used to hide the arrow.
            compassAccuracyM = own?.fix?.accuracyM?.plus(pin.acc.toDouble())
            val bleNearby = guidance.bleCloseRange && point?.sources?.contains("ble") == true
            when (guidance.state) {
                GuidanceState.ARROW -> {
                    val bearing = guidance.bearingDeg
                    if (bearing != null) {
                        compassMode = CompassMode.ARROW
                        compassArrowDeg = CompassMath.normalizeAngleDeg(bearing - currentHeadingDeg)
                        compassHint = if (bleNearby) "Bluetooth nearby" else null
                    } else {
                        compassMode = CompassMode.LOOK_AROUND
                        compassHint = "Direction unknown here"
                    }
                }
                GuidanceState.ARRIVED -> {
                    compassMode = CompassMode.LOOK_AROUND
                    compassHint = if (bleNearby) "Bluetooth nearby" else null
                }
                GuidanceState.EXPIRED,
                GuidanceState.NO_FIX,
                -> {
                    compassMode = CompassMode.LOOK_AROUND
                    compassHint = guidance.label
                }
            }
        } else {
            // FIND-COMPASS: one arrow, and only when the bearing and the current heading are both
            // usable. `point` is the r6 point; a snapshot without a point is a list row.
            val compassPlot: CompassPlot? = point?.let {
                CompassPlot.Point(
                    bearingDeg = it.bearingDeg,
                    bearingKnown = it.bearingKnown,
                    haloM = it.haloM,
                    label = it.label,
                    trueDistanceM = it.trueDistanceM,
                )
            } ?: snapshot?.let {
                CompassPlot.ListRow(
                    distanceM = it.distanceM,
                    label = it.label ?: "Nearby, no direction",
                )
            }
            // F2 ruling (Radar6HeadingAccuracyTest): Android's SensorManager accuracy is a 0..3
            // LEVEL, not degrees, so it must not be fed to the degree gate. Unknown counts as usable;
            // the r6 plot already applied the F2/F1 gates to bearingKnown.
            val compass = FindCompass.tick(
                plot = compassPlot,
                headingDeg = currentHeadingDeg,
                headingAccuracyDeg = null,
                prevState = radar6CompassState,
                now = nowSec,
            )
            radar6CompassState = compass.state
            compassArrowDeg = compass.arrowDeg
            compassMode = compass.mode
            compassLabel = compass.distanceText ?: compass.label
            compassWedgeDeg = compass.wedgeDeg
            compassHint = when (compass.mode) {
                CompassMode.ARROW -> null
                CompassMode.LOOK_AROUND -> "Look around \u2014 direction unknown, follow the warmth"
                CompassMode.NO_DATA -> "No recent location for this friend"
            }
        }
        // LOC-RSSI-EST C2: once a cone exists it wins over the (possibly absent) GPS arrow.
        val turnEstimate = bridge.radar6TurnEstimate()
        if (turnEstimate != null && radar6TurnActive) {
            radar6TurnActive = false
            bridge.stopRadar6Turn()
        }
        val turnRelativeBearingDeg = turnEstimate?.let {
            RadarHeading.relativeBearingDeg(it.bearingDeg, currentHeadingDeg, radarHeadingUp)
        }
        val turnProgress = bridge.radar6TurnProgress()
        val isListEntry = snapshot != null && snapshot.haloM == null
        val hints = radar6SourceHints(
            sources = snapshot?.sources ?: point?.sources.orEmpty(),
            imprecise = snapshot?.imprecise == true,
            isListEntry = isListEntry,
        )
        overlay.update(
            relativeBearingDeg = compassArrowDeg,
            distanceM = snapshot?.distanceM ?: point?.distanceM,
            ageSec = snapshot?.ageSec,
            accuracyM = compassAccuracyM ?: snapshot?.accuracyM ?: point?.haloM,
            label = compassLabel ?: snapshot?.label ?: point?.label,
            warmth = radar6FindWarmthState,
            sourceLabel = hints?.label,
            impreciseHint = hints?.detail,
            compassMode = compassMode,
            compassHint = compassHint,
            compassWedgeDeg = compassWedgeDeg,
            turn = Radar6FindOverlay.TurnUi(
                active = radar6TurnActive,
                relativeBearingDeg = turnRelativeBearingDeg,
                spreadDeg = turnEstimate?.spreadDeg,
                progressText = turnProgress?.let { radar6TurnProgressText(it) },
                bearingText = turnEstimate?.let { radar6TurnBearingText(it) },
            ),
        )
        // COMPASS dial: same state as the Find screen; no arrow in look_around/no_data.
        val dialCaption = when {
            compassMode == CompassMode.ARROW -> compassLabel ?: ""
            compassHint != null && compassLabel != null && compassHint != compassLabel ->
                "$compassHint \u00B7 $compassLabel"
            compassHint != null -> compassHint!!
            else -> compassLabel ?: ""
        }
        compassDial.setState(
            headingDeg = currentHeadingDeg,
            arrowDeg = compassArrowDeg,
            friendName = radar6FindPeerName,
            caption = dialCaption,
        )
    }

    /**
     * FIND-WARMTH at roughly the 1 s render cadence: feed the best distance ([trueDistanceM]
     * first) plus the Kalman RSSI to the pure tracker. The tracker keeps the last level when a
     * tick has no distance, so the overlay always renders the last state (Searching before any
     * fix). One short vibration per actual level change, never on the first level.
     */
    private fun updateRadar6FindWarmth(snapshot: Radar6FindSnapshot?) {
        val nowSec = System.currentTimeMillis() / 1000.0
        if (radar6FindWarmthState != null && nowSec - radar6FindWarmthLastStepSec < 0.9) return
        radar6FindWarmthLastStepSec = nowSec
        val distanceM = snapshot?.trueDistanceM ?: snapshot?.distanceM
        val state = radar6FindWarmth.update(nowSec, distanceM, snapshot?.rssiDbm)
        radar6FindWarmthState = state
        if (state.changed) state.level?.let { vibrateFindWarmth(it) }
    }

    /** Per-level buzz guarded by the normal VIBRATE permission and device capability. */
    private fun vibrateFindWarmth(level: WarmthLevel) {
        val durationMs = FindWarmth.hapticFor(level)
        if (durationMs <= 0L) return
        if (checkSelfPermission(Manifest.permission.VIBRATE) != PackageManager.PERMISSION_GRANTED) return
        val vibrator = getSystemService(Vibrator::class.java) ?: return
        if (!vibrator.hasVibrator()) return
        try {
            vibrator.vibrate(VibrationEffect.createOneShot(durationMs, VibrationEffect.DEFAULT_AMPLITUDE))
        } catch (_: Exception) {
            // Vibrator can disappear (battery saver, OEM policy); Find continues silently.
        }
    }

    /**
     * RADAR-3 §6: GPS/NET bearing + distance from a paired friend's LOC fix, drawn with the r5
     * combined-accuracy rule (precise / approximate wedge "~" / distance ring). UWB (RADAR-1/2)
     * wins when the registry already has a reliable measured direction.
     */
    private fun withRadarPlots(friends: List<PeerSnapshot>): List<PeerSnapshot> {
        val svc = bleService ?: return friends
        val own = svc.ownRadarFix() ?: return friends
        val now = System.currentTimeMillis() / 1000L
        return friends.map { snap ->
            if (snap.directionReliable && snap.bearingDeg != null) return@map snap
            val plot = Radar3.radarPlot(
                now = now,
                headingDeg = currentHeadingDeg,
                ownFix = own.fix,
                ownLat = own.lat,
                ownLon = own.lon,
                entry = svc.locationSharingEntry(snap.userId),
                netFix = svc.netLocationFix(snap.userId, now),
                rssiDistanceM = snap.distanceM,
                uwb = null,
            )
            when {
                plot.kind == "bearing" && plot.absolute != null -> snap.copy(
                    bearingDeg = plot.absolute,
                    directionReliable = true,
                    radarDistanceM = plot.distance,
                    approximate = plot.precision == "approximate",
                    uncertaintyDeg = plot.uncertaintyDeg,
                )
                plot.kind == "ring" && plot.source != "rssi" -> snap.copy(
                    bearingDeg = null,
                    directionReliable = false,
                    radarDistanceM = plot.distance,
                    approximate = false,
                    uncertaintyDeg = null,
                )
                else -> snap
            }
        }
    }

    /** RADAR-3 §3.1: FINE_LOCATION is needed for proximity LOC; never requests "Always". */
    private fun enableLocationSharingWithPermission() {
        val hasFine = checkSelfPermission(android.Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        if (hasFine) {
            bleService?.setLocationSharingEnabled(true)
            renderState()
            return
        }
        pendingShareAfterLocationPermission = true
        requestPermissions(
            arrayOf(
                android.Manifest.permission.ACCESS_FINE_LOCATION,
                android.Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
            REQ_RADAR_LOCATION,
        )
    }

    /** RADAR-3 §3: one-time consent prompt the first time the radar opens with sharing OFF. */
    private fun maybeShowLocationSharingPrompt(svc: LinkUpBleService, pairedLive: List<PeerSnapshot>) {
        if (activeTab != 0 || !activityStarted || locationPromptShowing) return
        if (svc.isLocationSharingEnabled() || svc.wasLocationSharingPromptShown()) return
        val hasKeyedFriend = pairedLive.any { svc.peerRegistry.friendKeysFor(it.userId)?.x25519Pub != null }
        if (!hasKeyedFriend) return
        locationPromptShowing = true
        AlertDialog.Builder(this, dialogTheme())
            .setTitle("Show your direction to friends nearby?")
            .setMessage(
                "While a paired friend is close (Bluetooth range), your phones exchange encrypted " +
                    "positions so each of you sees the other's direction on the radar. " +
                    "Never on the map, never stored, never sent to anyone else.",
            )
            .setCancelable(false)
            .setPositiveButton("Share") { _, _ ->
                locationPromptShowing = false
                svc.markLocationSharingPromptShown()
                enableLocationSharingWithPermission()
            }
            .setNegativeButton("Not now") { _, _ ->
                locationPromptShowing = false
                svc.markLocationSharingPromptShown()
                renderState()
            }
            .show()
    }

    /**
     * P1 `11a6cd45`: the Limited Read-Only Mode notice on the Radar tab, driven purely by the permission matrix.
     * Kept independent of the bound service so it renders right after the Step 2 card or a permission result,
     * and refreshed on every `onResume` so returning from App Settings clears it without a restart.
     */
    private fun renderLimitedModeBanner() {
        if (!::radarLimitedModeBanner.isInitialized) return
        val decision = bluetoothPermissionDecision()
        val visible = OnboardingPermissionPolicy.showsLimitedNotice(decision)
        radarLimitedModeBanner.visibility = if (visible) View.VISIBLE else View.GONE
        if (!visible) return
        // A device restriction (Screen Time / work profile / no hardware) cannot be lifted from Settings, so it
        // gets an explanation and NO action: no "Allow again", no "Open settings" (task fix/perm-restricted-state).
        if (OnboardingPermissionPolicy.isRestricted(decision)) {
            radarLimitedModeMessage.text =
                ReleaseWording.restrictedTitle(OnboardingFeature.BLUETOOTH) + "\n\n" +
                ReleaseWording.restrictedBody(OnboardingFeature.BLUETOOTH)
            radarLimitedModeAction.visibility = View.GONE
            radarLimitedModeSettings.visibility = View.GONE
            return
        }
        radarLimitedModeMessage.text = ReleaseWording.LIMITED_MODE_BANNER
        // MAP-LOC-PROMPT (49679ac1): ONE action per state. Retry only while the OS can still ask; a permanent
        // denial offers Settings only (never both, never "Allow again" wired to Settings).
        when (OnboardingPermissionPolicy.primaryAction(decision)) {
            OnboardingPermissionPolicy.PermissionAction.RETRY -> {
                radarLimitedModeAction.text = ReleaseWording.LIMITED_MODE_ALLOW_AGAIN
                radarLimitedModeAction.contentDescription = ReleaseWording.LIMITED_MODE_ALLOW_AGAIN
                radarLimitedModeAction.setOnClickListener { requestBlePermissionsFromUserAction() }
                radarLimitedModeAction.visibility = View.VISIBLE
                radarLimitedModeSettings.visibility = View.GONE
            }
            OnboardingPermissionPolicy.PermissionAction.SETTINGS -> {
                radarLimitedModeAction.text = ReleaseWording.LIMITED_MODE_OPEN_SETTINGS
                radarLimitedModeAction.contentDescription = ReleaseWording.LIMITED_MODE_OPEN_SETTINGS
                radarLimitedModeAction.setOnClickListener { openAppDetailsSettings() }
                radarLimitedModeAction.visibility = View.VISIBLE
                radarLimitedModeSettings.visibility = View.GONE
            }
            OnboardingPermissionPolicy.PermissionAction.NONE -> {
                radarLimitedModeAction.visibility = View.GONE
                radarLimitedModeSettings.visibility = View.GONE
            }
        }
    }

    /**
     * FIELD-PERMISSION-AUDIT: the compact "one capability is missing" line, same shape as the
     * Bluetooth-off notice (message + exactly one action) so the radar reads as one family of notices
     * instead of a pile of unrelated alarms.
     */
    private fun buildFieldWarningBanner(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        background = rounded(surface, 14, withAlpha(orange, 0.55f))
        setPadding(dp(12), dp(10), dp(12), dp(10))
        visibility = View.GONE
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = dp(10) }

        fieldWarningText = TextView(this@MainActivity).apply {
            setTextColor(textColor)
            textSize = 12.5f
            setLineSpacing(dp(2).toFloat(), 1f)
            setPadding(0, 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        fieldWarningAction = TextView(this@MainActivity).apply {
            setTextColor(LinkUpTheme.onAccent)
            textSize = 11.5f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.pill(this@MainActivity, orange)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            isClickable = true
            isFocusable = true
            visibility = View.GONE
        }
        addView(fieldWarningText)
        addView(fieldWarningAction)
    }

    /**
     * FIELD-PERMISSION-AUDIT: refreshes the compact warning and the readiness panel from the pure model.
     *
     * Never prompts by itself: the OS dialog only opens from an explicit tap ([requestFieldCapability]),
     * which is the same rule the Limited Mode banner already follows.
     */
    private fun renderFieldReadiness() {
        val statuses = FieldReadinessReader.statuses(
            context = this,
            shouldShowRationale = { shouldShowRequestPermissionRationale(it) },
            askedBefore = { capability -> hasFieldAsked(capability) },
        )
        if (::fieldWarningBanner.isInitialized) {
            val warning = FieldPermissionModel.primaryWarning(statuses)
            if (warning == null) {
                fieldWarningBanner.visibility = View.GONE
            } else {
                fieldWarningBanner.visibility = View.VISIBLE
                fieldWarningText.text = "\u26A0 ${warning.message}"
                val action = warning.action
                fieldWarningAction.visibility =
                    if (action == FieldPermissionModel.Action.NONE) View.GONE else View.VISIBLE
                fieldWarningAction.text = warning.actionLabel
                fieldWarningAction.contentDescription = warning.actionLabel
                fieldWarningAction.setOnClickListener {
                    when (action) {
                        FieldPermissionModel.Action.SETTINGS -> openAppDetailsSettings()
                        FieldPermissionModel.Action.RETRY -> requestFieldCapability(warning.capability)
                        FieldPermissionModel.Action.NONE -> Unit
                    }
                }
            }
        }
        if (::fieldReadinessPanel.isInitialized) {
            fieldReadinessPanel.render(
                FieldPermissionModel.readinessRows(statuses, fieldSamples(bleService)),
            )
        }
    }

    /**
     * FIELD-PERMISSION-AUDIT: the sample evidence behind the readiness panel.
     *
     * Only capabilities the app can genuinely observe get numbers — mesh frames actually received and
     * the newest location fix — so the panel never reports a guessed count for something it cannot see
     * (`CONNECT`/`ADVERTISE` have no inbound sample of their own; their row reports the state only).
     */
    private fun fieldSamples(
        svc: LinkUpBleService?,
    ): Map<FieldPermissionModel.Capability, FieldPermissionModel.SensorSamples> {
        val now = System.currentTimeMillis()
        val out = mutableMapOf<FieldPermissionModel.Capability, FieldPermissionModel.SensorSamples>()
        if (svc != null) {
            val peers = svc.peerRegistry.snapshots()
            val newest = peers.maxOfOrNull { it.lastSeenMs }
            out[FieldPermissionModel.Capability.BLUETOOTH_SCAN] = FieldPermissionModel.SensorSamples(
                sampleCount = peers.size,
                lastSampleAgeMs = newest?.let { (now - it).coerceAtLeast(0L) },
            )
        }
        val fixAt = svc?.sharedLocation?.lastFixTimeMs
        out[FieldPermissionModel.Capability.LOCATION] = FieldPermissionModel.SensorSamples(
            sampleCount = if (fixAt != null) 1 else 0,
            lastSampleAgeMs = fixAt?.let { (now - it).coerceAtLeast(0L) },
        )
        return out
    }

    /**
     * FIELD-PERMISSION-AUDIT: "did we ever show this dialog". This is the fact Android does not expose
     * and the only thing that separates [FieldPermissionModel.State.DENIED] from
     * [FieldPermissionModel.State.NOT_DETERMINED] — without it the panel could not tell "the user said
     * no" from "we never asked", which is exactly the ambiguity the field reports were stuck on.
     */
    private fun hasFieldAsked(capability: FieldPermissionModel.Capability): Boolean {
        if (FieldReadinessReader.hasAsked(this, capability)) return true
        return when (capability) {
            FieldPermissionModel.Capability.BLUETOOTH_SCAN,
            FieldPermissionModel.Capability.BLUETOOTH_ADVERTISE,
            FieldPermissionModel.Capability.BLUETOOTH_CONNECT,
            -> hasPromptedBleOnce()
            FieldPermissionModel.Capability.NOTIFICATIONS -> hasPromptedNotificationsOnce()
            FieldPermissionModel.Capability.LOCATION,
            FieldPermissionModel.Capability.CAMERA,
            FieldPermissionModel.Capability.ACTIVITY_RECOGNITION,
            -> false
        }
    }

    /** FIELD-PERMISSION-AUDIT: the one legal re-ask — an explicit tap on the compact warning. */
    private fun requestFieldCapability(capability: FieldPermissionModel.Capability) {
        FieldReadinessReader.markAsked(this, capability)
        val names = FieldPermissionModel.permissionNames(capability, Build.VERSION.SDK_INT)
        if (names.isEmpty()) return
        requestPermissions(names.toTypedArray(), REQ_FIELD_PERMS)
    }

    private fun renderState() {
        val svc = bleService ?: return
        val running = svc.isTransportRunning
        // RADAR-3 §3: the toggle label always reflects the persisted state, never an optimistic one.
        sharePositionButton?.text =
            if (svc.isLocationSharingEnabled()) "Share My Position: ON" else "Share My Position: OFF"

        // Radar top status pills (single row matching iOS radar.png) + 8c81b5d5 BT-off warning
        val hasBlePerms = BlePermissions.hasAllBlePermissions(this)
        val btEnabled = isBluetoothAdapterEnabled()
        val blePermissionDecision = bluetoothPermissionDecision()
        val pillState = ReleaseWording.radarStatusState(running, hasBlePerms, btEnabled)
        // MAP-LOC-PROMPT (6ef35d4f): when only App Settings can help, the pill must not say "Tap to allow".
        bleStatusPill.text = ReleaseWording.radarStatusText(
            isTransportRunning = running,
            hasBlePermissions = hasBlePerms,
            isBluetoothEnabled = btEnabled,
            permissionSettingsRequired =
                OnboardingPermissionPolicy.primaryAction(blePermissionDecision) ==
                    OnboardingPermissionPolicy.PermissionAction.SETTINGS,
        )
        bleStatusPill.visibility = if (pillState == ReleaseWording.RadarPillState.ACTIVE) View.GONE else View.VISIBLE
        when (pillState) {
            ReleaseWording.RadarPillState.ACTIVE -> {
                bleStatusPill.setTextColor(green)
                bleStatusPill.background = rounded(withAlpha(green, 0.16f), 20)
            }
            ReleaseWording.RadarPillState.BLUETOOTH_OFF -> {
                bleStatusPill.setTextColor(red)
                bleStatusPill.background = rounded(LinkUpTheme.alertSoft, 20)
            }
            else -> {
                bleStatusPill.setTextColor(orange)
                bleStatusPill.background = rounded(withAlpha(orange, 0.16f), 20)
            }
        }
        val showBtOff = ReleaseWording.shouldShowBluetoothOffWarning(hasBlePerms, btEnabled)
        val btBannerVis = if (showBtOff) View.VISIBLE else View.GONE
        radarBluetoothOffBanner.visibility = btBannerVis
        messagesBluetoothOffBanner.visibility = btBannerVis
        chatBluetoothOffBanner.visibility = btBannerVis

        // P1 11a6cd45: Limited Read-Only Mode notice (see renderLimitedModeBanner).
        renderLimitedModeBanner()
        // FIELD-PERMISSION-AUDIT: the per-capability warning + readiness panel follow every state change.
        renderFieldReadiness()

        val allPeers = svc.peerRegistry.snapshots()
        val pairedLive = allPeers.filter { it.isPaired }

        // Tab 0: Radar (RADAR-4: only paired friends; unpaired LinkUp phones are not shown here).
        syncLocationUiState(svc)
        val radar6Bridge = svc as? Radar6FindBridge
        if (radar6Bridge != null) {
            renderRadar6Radar(radar6Bridge)
        } else {
            radarCanvas.updateRadar(currentHeadingDeg, withRadarPlots(pairedLive), currentHeadingAccuracy, radarHeadingUp)
            renderRadarPeers(pairedLive, emptyList())
        }
        maybeShowLocationSharingPrompt(svc, pairedLive)
        val degInt = currentHeadingDeg.roundToInt()
        val card = cardinalDirection(currentHeadingDeg)
        compassChipView.text = "\u27A4 $card"
        nearbyHeadingLabel.text = "$degInt\u00B0 $card"
        nearbyHeaderTitle.text = ReleaseWording.friendsNearbyHeader(pairedLive.size)
        updateRadar6FindOverlay()

        // Tab 1: Messages
        renderMessagesTab(svc, pairedLive)

        // Tab 2: Alerts + LOW-6 map report markers
        renderStagesTab(svc)
        festivalMapView?.let { mv ->
            mv.setReports(svc.activeMapReportsSnapshot())
            mv.setHeatmap(svc.heatmapSnapshot())
            mv.setHeatGrid(svc.heatGridSnapshot())
            mv.updateReportButtonState()
            mv.currentFreshFix()?.let { (lat, lon) -> maybePromptNearbyReport(lat, lon) }
        }


        val pairUri = svc.ownPairQrUri()
        qrUriView.text = pairUri
        qrUriView.visibility = if (DeveloperTools.IS_AVAILABLE) View.VISIBLE else View.GONE
        if (pairUri != lastQrUriRendered) {
            lastQrUriRendered = pairUri
            // QR-PAIR-FIX: render at the view's own pixel size (minus the plate padding) so modules are not
            // resampled (the old fixed 440 px bitmap was scaled into ~190 dp and blurred module edges).
            val qrPx = (qrPlateSidePx() - 2 * dp(10)).coerceAtLeast(dp(160))
            runCatching { QrCodeRenderer.renderQrBitmap(pairUri, qrPx) }.getOrNull()?.let {
                qrImageView.setImageBitmap(it)
            }
        }
        if (lastQrStatus.isNotEmpty()) {
            qrStatusView.text = lastQrStatus
            qrStatusView.setTextColor(if (lastQrStatusIsError) red else green)
            qrStatusView.visibility = View.VISIBLE
        } else {
            qrStatusView.visibility = View.GONE
        }

        // §7.4 Mutual pairing v1.3 SAS prompt & status notices
        svc.consumePairingNotice()?.let { notice ->
            showInlineBanner(notice.first, isError = notice.second)
        }
        syncPairingSasDialog(svc.activePairingPrompt())

        // Refresh dedicated full-page conversation view if open (auto-closes if friend removed)
        if (conversationNav.isConversationOpen()) {
            val openPeer = conversationNav.openPeerId()
            if (openPeer != null && !svc.peerRegistry.isPaired(openPeer)) {
                closeConversationPage()
            } else {
                renderOpenConversationPage(svc, pairedLive)
            }
        }
    }

    private fun renderRadarPeers(friends: List<PeerSnapshot>, others: List<PeerSnapshot>) {
        radarPeersContainer.removeAllViews()
        if (friends.isEmpty() && others.isEmpty()) {
            val emptyCard = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                background = rounded(surface, 14)
                setPadding(dp(18), dp(22), dp(18), dp(22))
            }
            emptyCard.addView(TextView(this).apply {
                text = "Scanning for friends over Bluetooth\u2026"
                setTextColor(secondary)
                textSize = 14f
                gravity = Gravity.CENTER
            })
            emptyCard.addView(TextView(this).apply {
                text = "Keep the app open. Works with Airplane Mode on and Bluetooth on."
                setTextColor(withAlpha(secondary, 0.75f))
                textSize = 12f
                gravity = Gravity.CENTER
                setPadding(0, dp(6), 0, 0)
            })
            radarPeersContainer.addView(emptyCard)
            return
        }

        fun addPeerRow(p: PeerSnapshot) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                background = rounded(surface, 14)
                setPadding(dp(14), dp(12), dp(14), dp(12))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) }
            }
            val dot = View(this).apply {
                background = rounded(if (p.isPaired) violet else secondary, 5)
                layoutParams = LinearLayout.LayoutParams(dp(10), dp(10)).apply { marginEnd = dp(10) }
            }
            val leftCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            val nameRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            nameRow.addView(TextView(this).apply {
                text = p.displayName
                setTextColor(if (p.isPaired) violet else textColor)
                textSize = 15f
                setTypeface(null, Typeface.BOLD)
            })
            if (p.isPaired) {
                nameRow.addView(TextView(this).apply {
                    text = "Friend"
                    setTextColor(violet)
                    textSize = 11f
                    setTypeface(null, Typeface.BOLD)
                    background = rounded(violetSoft, 10)
                    setPadding(dp(7), dp(2), dp(7), dp(2))
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply { marginStart = dp(8) }
                })
            }
            leftCol.addView(nameRow)
            leftCol.addView(TextView(this).apply {
                text = DeveloperTools.formatDebugPeerMeta(p)
                    ?: ReleaseWording.directionLabel(p.directionReliable)
                setTextColor(secondary)
                typeface = if (DeveloperTools.IS_AVAILABLE) Typeface.MONOSPACE else Typeface.DEFAULT
                textSize = 11f
                setPadding(0, dp(3), 0, 0)
            })

            val rightCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.END
            }
            rightCol.addView(TextView(this).apply {
                text = p.proximityLabel
                setTextColor(textColor)
                textSize = 14f
                setTypeface(null, Typeface.BOLD)
            })

            row.addView(dot)
            row.addView(leftCol)
            row.addView(rightCol)
            radarPeersContainer.addView(row)
        }

        for (p in friends) addPeerRow(p)
        if (others.isNotEmpty()) {
            if (friends.isNotEmpty()) {
                radarPeersContainer.addView(sectionLabel(ReleaseWording.phonesNearbyHeader(others.size)))
            }
            for (p in others) addPeerRow(p)
        }
    }

    private fun renderMessagesTab(svc: LinkUpBleService, pairedLive: List<PeerSnapshot>) {
        notificationsOffBanner.visibility = if (
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = Build.VERSION.SDK_INT,
                isPermissionGranted = isPostNotificationsGranted(),
                isMuted = svc.isNotificationsMuted(),
                areNotificationsEnabled = areAppNotificationsEnabled(),
            )
        ) {
            View.VISIBLE
        } else {
            View.GONE
        }
        pairedFriendsCard.removeAllViews()
        friendsWithoutMsgsCard.removeAllViews()
        val partitioned = svc.getPartitionedConversations()
        val conversations = partitioned.conversationRows
        val friendsOnly = partitioned.friendsWithoutMessages
        val pairedIds = svc.peerRegistry.pairedFriendRecords().map { it.userId }.toSet()
        val unknown = ConversationSorter.unknownSenders(svc.getAllMessagesSnapshot(), pairedIds, svc.ownUserId)
        val selectedPeerHex = conversationNav.snapshot().lastSelectedPeerHex

        if (conversations.isEmpty() && friendsOnly.isEmpty() && unknown.isEmpty()) {
            messagesEmptyCard.visibility = View.VISIBLE
            noConversationsCard.visibility = View.GONE
            pairedFriendsCard.visibility = View.GONE
            friendsSectionLabel.visibility = View.GONE
            friendsWithoutMsgsCard.visibility = View.GONE
            unknownSectionLabel.visibility = View.GONE
            unknownSendersCard.visibility = View.GONE
            return
        }

        messagesEmptyCard.visibility = View.GONE
        if (conversations.isEmpty()) {
            noConversationsCard.visibility = View.VISIBLE
            pairedFriendsCard.visibility = View.GONE
        } else {
            noConversationsCard.visibility = View.GONE
            pairedFriendsCard.visibility = View.VISIBLE
            conversations.forEachIndexed { idx, friend ->
                val uid = friend.userId
                val name = friend.displayName
                val nearby = pairedLive.firstOrNull { it.userId == uid }
                val latestMsg = svc.getMessagesForPeer(uid, name).lastOrNull()
                val isSelected = selectedPeerHex == uid.toHex()
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(dp(16), dp(14), dp(16), dp(14))
                    if (isSelected) {
                        background = rounded(withAlpha(violet, 0.14f), 10)
                    }
                    isClickable = true
                    isFocusable = true
                    isLongClickable = true
                    setOnClickListener { openConversationPage(uid, name) }
                    setOnLongClickListener {
                        showFriendRowActions(uid, name)
                        true
                    }
                }
                row.addView(friendAvatarView(name))
                val textCol = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                val topRow = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                topRow.addView(TextView(this).apply {
                    text = name
                    // REDESIGN-3: titles are white; pink stays on the avatar/badge, never a whole row.
                    setTextColor(textColor)
                    textSize = 16f
                    setTypeface(null, Typeface.BOLD)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                })
                if (latestMsg != null && !latestMsg.isOutgoing) {
                    topRow.addView(View(this).apply {
                        background = rounded(violet, 4)
                        layoutParams = LinearLayout.LayoutParams(dp(8), dp(8)).apply { marginStart = dp(6) }
                    })
                }
                if (nearby != null && nearby.proximity != org.linkup.app.signal.ProximityBucket.OUT_OF_RANGE) {
                    topRow.addView(TextView(this).apply {
                        text = nearby.proximityLabel
                        setTextColor(green)
                        textSize = 11f
                        setTypeface(null, Typeface.BOLD)
                        background = rounded(withAlpha(green, 0.16f), 10)
                        setPadding(dp(7), dp(2), dp(7), dp(2))
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.WRAP_CONTENT,
                            LinearLayout.LayoutParams.WRAP_CONTENT,
                        ).apply { marginStart = dp(8) }
                    })
                }
                textCol.addView(topRow)
                textCol.addView(TextView(this).apply {
                    text = ConversationPreviewFormatter.formatRowSubtitle(uid, latestMsg)
                    setTextColor(secondary)
                    typeface = if (latestMsg == null) Typeface.MONOSPACE else Typeface.DEFAULT
                    textSize = if (latestMsg == null) 12f else 13f
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setPadding(0, dp(3), dp(8), 0)
                })

                val chevron = TextView(this).apply {
                    text = "\u203A"
                    setTextColor(secondary)
                    textSize = 20f
                }
                row.addView(textCol)
                row.addView(chevron)
                pairedFriendsCard.addView(row)

                if (idx < conversations.lastIndex) {
                    pairedFriendsCard.addView(View(this).apply {
                        setBackgroundColor(dividerColor)
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            dp(1),
                        ).apply { marginStart = dp(16) }
                    })
                }
            }
        }

        if (friendsOnly.isEmpty()) {
            friendsSectionLabel.visibility = View.GONE
            friendsWithoutMsgsCard.visibility = View.GONE
        } else {
            friendsSectionLabel.visibility = View.VISIBLE
            friendsWithoutMsgsCard.visibility = View.VISIBLE
            friendsOnly.forEachIndexed { idx, friend ->
                val uid = friend.userId
                val name = friend.displayName
                val nearby = pairedLive.firstOrNull { it.userId == uid }
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(dp(16), dp(14), dp(16), dp(14))
                    isClickable = true
                    isFocusable = true
                    isLongClickable = true
                    setOnClickListener { openConversationPage(uid, name) }
                    setOnLongClickListener {
                        showFriendOnlyRowActions(uid, name)
                        true
                    }
                }
                row.addView(friendAvatarView(name))
                val textCol = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                val topRow = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                topRow.addView(TextView(this).apply {
                    text = name
                    // REDESIGN-3: titles are white; pink stays on the avatar/badge, never a whole row.
                    setTextColor(textColor)
                    textSize = 16f
                    setTypeface(null, Typeface.BOLD)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                })
                if (nearby != null) {
                    topRow.addView(TextView(this).apply {
                        text = ReleaseWording.proximitySummary(nearby.proximity, nearby.distanceM)
                        setTextColor(green)
                        textSize = 11f
                        setTypeface(null, Typeface.BOLD)
                        background = rounded(withAlpha(green, 0.16f), 10)
                        setPadding(dp(7), dp(2), dp(7), dp(2))
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.WRAP_CONTENT,
                            LinearLayout.LayoutParams.WRAP_CONTENT,
                        ).apply { marginStart = dp(8) }
                    })
                }
                textCol.addView(topRow)
                textCol.addView(TextView(this).apply {
                    text = if (DeveloperTools.IS_AVAILABLE) {
                        "ID: ${uid.shortHex()} \u00B7 ${ReleaseWording.TAP_TO_CHAT}"
                    } else {
                        ReleaseWording.TAP_TO_CHAT
                    }
                    setTextColor(secondary)
                    typeface = if (DeveloperTools.IS_AVAILABLE) Typeface.MONOSPACE else Typeface.DEFAULT
                    textSize = 13f
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setPadding(0, dp(3), dp(8), 0)
                })

                val chevron = TextView(this).apply {
                    text = "\u203A"
                    setTextColor(secondary)
                    textSize = 20f
                }
                row.addView(textCol)
                row.addView(chevron)
                friendsWithoutMsgsCard.addView(row)

                if (idx < friendsOnly.lastIndex) {
                    friendsWithoutMsgsCard.addView(View(this).apply {
                        setBackgroundColor(dividerColor)
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            dp(1),
                        ).apply { marginStart = dp(16) }
                    })
                }
            }
        }

        // F-02: one read-only row per unpaired inbound sender; no tap/send (MSG is only to friends).
        unknownSendersCard.removeAllViews()
        if (unknown.isEmpty()) {
            unknownSectionLabel.visibility = View.GONE
            unknownSendersCard.visibility = View.GONE
        } else {
            unknownSectionLabel.visibility = View.VISIBLE
            unknownSendersCard.visibility = View.VISIBLE
            unknown.forEachIndexed { idx, sender ->
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(dp(16), dp(12), dp(16), dp(12))
                }
                row.addView(TextView(this).apply {
                    text = sender.peerUserId.shortHex()
                    setTextColor(textColor)
                    textSize = 15f
                    setTypeface(null, Typeface.BOLD)
                })
                row.addView(TextView(this).apply {
                    text = sender.lastText
                    setTextColor(secondary)
                    textSize = 13f
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                    setPadding(0, dp(3), 0, 0)
                })
                row.addView(TextView(this).apply {
                    text = "Not a friend \u2014 pair to reply"
                    setTextColor(secondary)
                    textSize = 11f
                    setPadding(0, dp(3), 0, 0)
                })
                // STUCK-UNKNOWN-SENDER (b7636b55): the same delete a friend's conversation offers. Without
                // this the row could only be cleared by wiping every conversation.
                val dismiss = ConversationDismissal.targetForUnknownSender(
                    sender,
                    svc.peerRegistry.resolveDisplayName(sender.peerUserId) ?: sender.peerUserId.shortHex(),
                )
                row.addView(TextView(this).apply {
                    text = dismiss.confirmLabel
                    setTextColor(red)
                    textSize = 12f
                    setTypeface(null, Typeface.BOLD)
                    setPadding(0, dp(6), 0, 0)
                    isClickable = true
                    setOnClickListener { confirmDeleteConversation(dismiss.peerUserId, dismiss.displayName) }
                })
                row.isLongClickable = true
                row.setOnLongClickListener {
                    showUnknownSenderRowActions(dismiss)
                    true
                }
                unknownSendersCard.addView(row)
                if (idx < unknown.lastIndex) {
                    unknownSendersCard.addView(View(this).apply {
                        setBackgroundColor(dividerColor)
                        layoutParams = LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            dp(1),
                        ).apply { marginStart = dp(16) }
                    })
                }
            }
        }
    }

    private fun buildStageCardItemView(card: StageCardState, clickable: Boolean): LinearLayout {
        val item = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(14), dp(16), dp(14))
            if (clickable) {
                isClickable = true
                isFocusable = true
                setOnClickListener { bleService?.setActiveStage(card.stage) }
            }
        }

        // Row 1: Stage title
        val topRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        topRow.addView(TextView(this).apply {
            text = card.stage
            setTextColor(textColor)
            textSize = 17f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        item.addView(topRow)

        // Row 2: Now / Next
        item.addView(TextView(this).apply {
            text = "Now: ${card.act}"
            setTextColor(textColor)
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            setPadding(0, dp(4), 0, 0)
        })
        card.next?.let { nxt ->
            item.addView(TextView(this).apply {
                text = "Next: $nxt"
                setTextColor(secondary)
                textSize = 12f
                setPadding(0, dp(2), 0, 0)
            })
        }

        if (card.createdAt > 0) {
            item.addView(TextView(this).apply {
                text = ReleaseWording.OFFICIAL_STAGE_UPDATE
                setTextColor(green)
                textSize = 11f
                setTypeface(null, Typeface.BOLD)
                background = rounded(withAlpha(green, 0.16f), 10)
                setPadding(dp(8), dp(2), dp(8), dp(2))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = dp(8) }
            })
        }
        return item
    }

    private fun renderStagesTab(svc: LinkUpBleService) {
        // Announcements entry card at top of Stages (LOW-5)
        val announcements = svc.getAnnouncementsSnapshot()
        val unread = svc.unreadAnnouncementsCount()
        announcementsSubtitleView.text = announcements.firstOrNull()?.let { a ->
            "${ReleaseWording.FROM_ORGANIZERS}: ${a.body}"
        } ?: ReleaseWording.ANNOUNCEMENTS_CARD_SUBTITLE
        val hasUnreadAnn = unread > 0
        announcementsEntryCard.background = LinkUpTheme.announcementCard(this, hasUnread = hasUnreadAnn)
        announcementsIconView.setTextColor(if (hasUnreadAnn) red else accent)
        announcementsIconView.background = LinkUpTheme.pill(this, if (hasUnreadAnn) LinkUpTheme.alertSoft else LinkUpTheme.accentSoft)
        if (hasUnreadAnn) {
            announcementsBadgeView.text = unread.toString()
            announcementsBadgeView.visibility = View.VISIBLE
        } else {
            announcementsBadgeView.visibility = View.GONE
        }
        if (announcementsNav.isOpen()) {
            svc.markAnnouncementsRead()
            announcementsBadgeView.visibility = View.GONE
            renderAnnouncementsList(announcementsPageListBox, svc)
        }
    }

    private fun buildRootUi(): LinearLayout {
        val outer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
        }

        // Compact iOS-style top chrome (toolbar pills + large title, canvas background)
        topHeaderView = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(8), dp(16), dp(6))
        }

        pairingSheetView = buildPairAndKeysSheet()

        toolbarRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        radarToolPill = toolbarIconPill(
            R.drawable.ic_tb_qr_scan to "Scan QR" to { scanQr() },
            R.drawable.ic_tb_logs to ReleaseWording.SETTINGS_TITLE to { openSettingsSheet() },
        )
        messagesToolPill = toolbarIconPill(
            R.drawable.ic_tb_qr_scan to "Scan QR" to { scanQr() },
            R.drawable.ic_tb_qr_code to "My QR" to { openPairAndKeysSheet() },
        )
        // AUDIT-1: organizer signing is a debug-only tool; release has no organizer entry point.
        stagesToolPill = if (DeveloperTools.IS_AVAILABLE) {
            toolbarIconPill(
                R.drawable.ic_tb_qr_scan to "Scan QR" to { scanQr() },
                R.drawable.ic_tb_key to ReleaseWording.ORGANIZER_TOOLBAR_LABEL to { openPairAndKeysSheet() },
            )
        } else {
            toolbarIconPill(
                R.drawable.ic_tb_qr_scan to "Scan QR" to { scanQr() },
            )
        }

        val spacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(0, 1, 1f)
        }
        compassChipView = TextView(this).apply {
            text = "\u27A4 N"
            setTextColor(accent)
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.glassPill(this@MainActivity)
            setPadding(dp(10), dp(6), dp(10), dp(6))
        }
        toolbarRow.addView(radarToolPill)
        toolbarRow.addView(spacer)
        toolbarRow.addView(messagesToolPill)
        toolbarRow.addView(stagesToolPill)
        toolbarRow.addView(compassChipView)

        appTitle = TextView(this).apply {
            text = "Compass"
            setTextColor(textColor)
            textSize = LinkUpTheme.TITLE_SP
            LinkUpTheme.styleHeading(this)
            setPadding(0, dp(8), 0, dp(2))
        }

        inlineBannerView = TextView(this).apply {
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(6) }
        }

        topHeaderView.addView(toolbarRow)
        topHeaderView.addView(appTitle)
        topHeaderView.addView(inlineBannerView)
        outer.addView(topHeaderView)

        // Stages segmented control ("List | Map") matching iOS BroadcastsView — sits inside inset root above viewport
        stagesSegmentBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(2), dp(16), dp(8))
            visibility = View.GONE
        }
        val segmentPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = rounded(surface, 12)
            setPadding(dp(3), dp(3), dp(3), dp(3))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        segListBtn = Button(this).apply {
            text = "List"
            isAllCaps = false
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
            stateListAnimator = null
            minHeight = dp(34)
            minimumHeight = dp(34)
            setPadding(dp(8), dp(4), dp(8), dp(4))
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener { setStagesMapMode(false) }
        }
        segMapBtn = Button(this).apply {
            text = "Map"
            isAllCaps = false
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
            stateListAnimator = null
            minHeight = dp(34)
            minimumHeight = dp(34)
            setPadding(dp(8), dp(4), dp(8), dp(4))
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener { setStagesMapMode(true) }
        }
        segmentPill.addView(segListBtn)
        segmentPill.addView(segMapBtn)
        stagesSegmentBar.addView(segmentPill)
        outer.addView(stagesSegmentBar)

        // Scrollable tab content
        mainScrollView = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            isFillViewport = true
        }
        val bodyHost = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(6), dp(16), dp(20))
        }
        val t0 = buildRadarTab()
        val t1 = buildMessagesTab()
        val t2 = buildStagesTab()
        tabContainers = listOf(t0, t1, t2)
        tabContainers.forEach { bodyHost.addView(it) }
        mainScrollView.addView(bodyHost)
        outer.addView(mainScrollView)

        // Full-height Map host container inside WindowInsets root (above bottom 3-tab bar, below List|Map bar)
        mapHostContainer = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            visibility = View.GONE
        }
        outer.addView(mapHostContainer)

        // First-launch username onboarding (LOW-8 / a8b44212) — shown before tabs on fresh installs
        usernameOnboardingView = buildUsernameOnboardingPage()
        outer.addView(usernameOnboardingView)

        // Dedicated full-page Announcements destination (P1 574f3a66 — no AlertDialog/overlay)
        announcementsPageView = buildAnnouncementsPage()
        outer.addView(announcementsPageView)

        // Full-height dedicated Conversation page (P1 2a70c643 — never a modal/dialog)
        conversationPageView = buildConversationPage()
        outer.addView(conversationPageView)

        // Floating iOS-style 3-tab bottom bar (exact order: Radar / Conversations / Stages)
        bottomNavWrapper = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(8), dp(16), dp(10))
        }
        val tabPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = LinkUpTheme.pill(this@MainActivity, LinkUpTheme.surface0, LinkUpTheme.glassBorder)
            setPadding(dp(5), dp(4), dp(5), dp(4))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val labels = listOf("Compass", ConversationNavController.TAB_LABEL_CONVERSATIONS, "Alerts")
        val icons = listOf(R.drawable.ic_tab_radar, R.drawable.ic_tab_messages, R.drawable.ic_tab_stages)
        tabButtons = labels.mapIndexed { i, lbl ->
            Button(this).apply {
                text = lbl
                isAllCaps = false
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                setCompoundDrawablesWithIntrinsicBounds(0, icons[i], 0, 0)
                compoundDrawablePadding = dp(2)
                setPadding(dp(4), dp(6), dp(4), dp(5))
                minHeight = dp(48)
                minimumHeight = dp(48)
                textSize = 10.5f
                stateListAnimator = null
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                setOnClickListener { selectTab(i) }
            }.also { tabPill.addView(it) }
        }
        bottomNavWrapper.addView(tabPill)
        outer.addView(bottomNavWrapper)

        return outer
    }

    private fun buildRadarTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL

        // Row 1: BLE active pill + Passive HLL nearby pill (single row matching iOS radar.png)
        val statusRow = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(2), 0, dp(8))
        }
        bleStatusPill = TextView(this@MainActivity).apply {
            val initialPerms = BlePermissions.hasAllBlePermissions(this@MainActivity)
            val initialBtOn = isBluetoothAdapterEnabled()
            text = ReleaseWording.radarStatusText(
                isTransportRunning = false,
                hasBlePermissions = initialPerms,
                isBluetoothEnabled = initialBtOn,
            )
            setTextColor(if (initialPerms && !initialBtOn) red else orange)
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            background = rounded(if (initialPerms && !initialBtOn) LinkUpTheme.alertSoft else withAlpha(orange, 0.16f), 20)
            setPadding(dp(11), dp(6), dp(11), dp(6))
            isClickable = true
            isFocusable = true
            setOnClickListener {
                val hasPerms = BlePermissions.hasAllBlePermissions(this@MainActivity)
                val btOn = isBluetoothAdapterEnabled()
                when (ReleaseWording.radarStatusState(bleService?.isTransportRunning == true, hasPerms, btOn)) {
                    ReleaseWording.RadarPillState.ACTIVE -> bleService?.stopBleTransport()
                    ReleaseWording.RadarPillState.BLUETOOTH_OFF -> openBluetoothEnableFlow()
                    // P1 11a6cd45: the pill is an explicit tap, so this is the one legal re-ask point.
                    ReleaseWording.RadarPillState.PERMISSIONS_NEEDED -> requestBlePermissionsFromUserAction()
                    else -> startBleService()
                }
            }
        }
        statusRow.addView(bleStatusPill)
        addView(statusRow)

        radarBluetoothOffBanner = buildBluetoothOffBanner()
        addView(radarBluetoothOffBanner)
        radarLimitedModeBanner = buildLimitedModeBanner()
        addView(radarLimitedModeBanner)

        // FIELD-PERMISSION-AUDIT: one compact line naming the exact missing capability, then the live
        // readiness diagnostic. Both are non-blocking: the radar, the map and the chats stay usable.
        fieldWarningBanner = buildFieldWarningBanner()
        addView(fieldWarningBanner)
        fieldReadinessPanel = FieldReadinessPanel(this@MainActivity).apply {
            onRefresh = { renderFieldReadiness() }
        }
        addView(fieldReadinessPanel)

        val idRow = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            setPadding(dp(2), 0, dp(2), dp(12))
        }
        radarHeadingToggle = TextView(this@MainActivity).apply {
            text = "Heading up"
            setTextColor(accent)
            textSize = 11f
            setTypeface(null, Typeface.BOLD)
            background = rounded(withAlpha(accent, 0.16f), 12)
            setPadding(dp(8), dp(3), dp(8), dp(3))
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(8) }
            setOnClickListener {
                radarHeadingUp = !radarHeadingUp
                text = if (radarHeadingUp) "Heading up" else "North up"
                updateRadarOnly()
            }
        }
        idRow.addView(radarHeadingToggle)
        addView(idRow)

        // COMPASS tab: the dial sits in the main slot where the radar circle used to be.
        compassDial = CompassDialView(this@MainActivity).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(8) }
            onTap = {
                if (radar6FindPeerId != null) {
                    radar6FindOverlay?.show(radar6FindPeerName ?: "Friend")
                }
            }
        }
        addView(compassDial)

        // Radar scope card (300dp height, 20dp corner radius); FIND-COMPASS keeps it GONE.
        radarCanvas = RadarCanvasView(this@MainActivity).apply {
            background = LinkUpTheme.glassCard(this@MainActivity)
            isClickable = true
            onPeerTap = { peer -> openConversationPage(peer.userId, peer.displayName) }
            // RADAR-6 r6: trait/point taps open the friend card (Find lives behind the bridge).
            onR6PointTap = { peerIdHex -> showRadar6Card(peerIdHex) }
        }
        addView(radarCanvas)

        // RADAR-6 §Find overlay; hidden until a bridge session starts. It sits under the radar
        // card so it never covers the heading toggle or the no-direction list.
        radar6FindOverlay = Radar6FindOverlay(this@MainActivity).apply {
            onExit = { stopRadar6Find() }
            onMinimize = { radar6FindOverlay?.hide() }
            onStartTurn = { startRadar6TurnCapture() }
            onCancelTurn = { stopRadar6TurnCapture() }
        }
        addView(radar6FindOverlay)

        // Nearby Peers section header
        val peersHeader = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(2), dp(18), dp(2), dp(10))
        }
        nearbyHeaderTitle = TextView(this@MainActivity).apply {
            text = ReleaseWording.friendsNearbyHeader(0)
            setTextColor(textColor)
            textSize = 17f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        nearbyHeadingLabel = TextView(this@MainActivity).apply {
            text = "0\u00B0 N"
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 12f
        }
        peersHeader.addView(nearbyHeaderTitle)
        peersHeader.addView(nearbyHeadingLabel)
        addView(peersHeader)

        radarPeersContainer = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.VERTICAL }
        addView(radarPeersContainer)
    }

    private fun buildMessagesTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL

        addView(sectionLabel(ConversationNavController.SECTION_LABEL_RECENT_CONVERSATIONS))

        notificationsOffBanner = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(surface, 14, withAlpha(red, 0.45f))
            setPadding(dp(14), dp(10), dp(14), dp(10))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
            setOnClickListener {
                val svc = bleService
                if (svc != null && svc.isNotificationsMuted()) {
                    svc.setNotificationsMuted(false)
                }
                if (!isPostNotificationsGranted()) {
                    openAppNotificationSettings()
                }
                renderState()
            }
        }
        notificationsOffBanner.addView(TextView(this@MainActivity).apply {
            text = "Notifications are off \u00B7 Turn on"
            setTextColor(red)
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        notificationsOffBanner.addView(TextView(this@MainActivity).apply {
            text = "\u203A"
            setTextColor(red)
            textSize = 18f
        })
        addView(notificationsOffBanner)

        messagesBluetoothOffBanner = buildBluetoothOffBanner()
        addView(messagesBluetoothOffBanner)

        // Empty state card matching iOS MessagesView
        messagesEmptyCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = rounded(surface, 16)
            setPadding(dp(20), dp(26), dp(20), dp(26))
        }
        messagesEmptyCard.addView(TextView(this@MainActivity).apply {
            text = ReleaseWording.EMPTY_FRIENDS_TITLE
            setTextColor(textColor)
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
        })
        messagesEmptyCard.addView(TextView(this@MainActivity).apply {
            text = ReleaseWording.EMPTY_FRIENDS_DETAIL
            setTextColor(secondary)
            textSize = 13f
            gravity = Gravity.CENTER
            setPadding(0, dp(8), 0, dp(16))
        })
        val ctaRow = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        ctaRow.addView(pillButton("Scan QR", primary = true) { scanQr() }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(10) }
        })
        ctaRow.addView(pillButton("My QR", primary = false) { openPairAndKeysSheet() })
        messagesEmptyCard.addView(ctaRow)
        addView(messagesEmptyCard)

        // Empty conversations card when friends exist but all conversations are empty/deleted (BUG bed618ec)
        noConversationsCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = rounded(surface, 14)
            setPadding(dp(18), dp(20), dp(18), dp(20))
            visibility = View.GONE
        }
        noConversationsCard.addView(TextView(this@MainActivity).apply {
            text = "No conversations yet"
            setTextColor(textColor)
            textSize = 16f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
        })
        noConversationsCard.addView(TextView(this@MainActivity).apply {
            text = "Tap a friend below to start a chat."
            setTextColor(secondary)
            textSize = 13f
            gravity = Gravity.CENTER
            setPadding(0, dp(4), 0, 0)
        })
        addView(noConversationsCard)

        // Grouped recent conversations card ordered by latest sent/received message (>= 1 msg only)
        pairedFriendsCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
        }
        addView(pairedFriendsCard)

        // Paired friends with no messages yet (kept visible after deleting a conversation)
        friendsSectionLabel = sectionLabel("Friends").apply {
            visibility = View.GONE
            setPadding(dp(4), dp(18), dp(4), dp(8))
        }
        addView(friendsSectionLabel)

        friendsWithoutMsgsCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            visibility = View.GONE
        }
        addView(friendsWithoutMsgsCard)

        // F-02: inbound MSGs from phones we never paired with. Read-only; no composer/send.
        unknownSectionLabel = sectionLabel("Unknown senders").apply {
            visibility = View.GONE
            setPadding(dp(4), dp(18), dp(4), dp(8))
        }
        addView(unknownSectionLabel)
        unknownSendersCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            visibility = View.GONE
        }
        addView(unknownSendersCard)
    }

    private fun buildStagesTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL

        // Dedicated Announcements entry card at top of Stages (LOW-5, REDESIGN-2 coral accent)
        announcementsEntryCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = LinkUpTheme.announcementCard(this@MainActivity, hasUnread = false)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(6)
                bottomMargin = dp(10)
            }
            setOnClickListener { openAnnouncementsPage(fromNotification = false) }
        }
        announcementsIconView = TextView(this@MainActivity).apply {
            text = "\uD83D\uDCE2"
            textSize = 16f
            gravity = Gravity.CENTER
            setTextColor(accent)
            background = LinkUpTheme.pill(this@MainActivity, LinkUpTheme.accentSoft)
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(36)).apply { marginEnd = dp(12) }
        }
        announcementsEntryCard.addView(announcementsIconView)
        val annTextCol = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        annTextCol.addView(TextView(this@MainActivity).apply {
            text = "Announcements"
            setTextColor(textColor)
            textSize = 16f
            setTypeface(null, Typeface.BOLD)
        })
        announcementsSubtitleView = TextView(this@MainActivity).apply {
            text = ReleaseWording.ANNOUNCEMENTS_CARD_SUBTITLE
            setTextColor(secondary)
            textSize = 12f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            setPadding(0, dp(2), dp(8), 0)
        }
        annTextCol.addView(announcementsSubtitleView)
        announcementsEntryCard.addView(annTextCol)

        announcementsBadgeView = TextView(this@MainActivity).apply {
            text = "0"
            setTextColor(LinkUpTheme.onAccent)
            textSize = 11f
            setTypeface(null, Typeface.BOLD)
            background = LinkUpTheme.pill(this@MainActivity, red)
            setPadding(dp(8), dp(2), dp(8), dp(2))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(8) }
        }
        announcementsEntryCard.addView(announcementsBadgeView)
        announcementsEntryCard.addView(TextView(this@MainActivity).apply {
            text = "\u203A"
            setTextColor(secondary)
            textSize = 20f
        })
        addView(announcementsEntryCard)
    }


    private fun openAnnouncementsFromNotification() {
        selectTab(2)
        setStagesMapMode(showMap = false)
        openAnnouncementsPage(fromNotification = true)
    }

    private fun buildAnnouncementsPage(): LinearLayout {
        val page = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            visibility = View.GONE
        }

        // Dedicated full-page header: < Back | Announcements | Organizer key-gated compose
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(8), dp(8), dp(12), dp(8))
        }
        header.addView(Button(this).apply {
            text = "\u2039 Back"
            isAllCaps = false
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            setTextColor(red)
            background = rounded(surface, 18, withAlpha(red, 0.45f))
            stateListAnimator = null
            minHeight = dp(38)
            minimumHeight = dp(38)
            setPadding(dp(12), dp(6), dp(14), dp(6))
            setOnClickListener { closeAnnouncementsPage() }
        })

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(10), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        titleCol.addView(TextView(this).apply {
            text = "Announcements"
            setTextColor(textColor)
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        })
        titleCol.addView(TextView(this).apply {
            text = ReleaseWording.OFFICIAL_ANNOUNCEMENTS_SUBTITLE
            setTextColor(secondary)
            textSize = 11f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        })
        header.addView(titleCol)

        // AUDIT-1: no organizer compose entry point in release builds.
        if (DeveloperTools.IS_AVAILABLE) {
            header.addView(pillButton("\uD83D\uDD11 Organizer", primary = false) {
                showOrganizerComposeSheet()
            })
        }
        page.addView(header)

        page.addView(View(this).apply {
            setBackgroundColor(dividerColor)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1))
        })

        announcementsPageScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            isFillViewport = true
            setBackgroundColor(canvasColor)
        }
        announcementsPageListBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(12), dp(16), dp(20))
        }
        announcementsPageScroll.addView(announcementsPageListBox)
        page.addView(announcementsPageScroll)
        return page
    }

    private fun openAnnouncementsPage(fromNotification: Boolean) {
        maybeOfferNotificationOptIn()
        val svc = bleService ?: return
        if (conversationNav.isConversationOpen()) {
            conversationNav.closeConversation()
        }
        svc.markAnnouncementsRead()
        if (fromNotification) {
            announcementsNav.openFromNotification()
        } else {
            announcementsNav.openFromStages(currentScrollY = mainScrollView.scrollY)
        }
        syncFullPageVisibility()
        renderAnnouncementsList(announcementsPageListBox, svc)
        announcementsPageScroll.post { announcementsPageScroll.scrollTo(0, 0) }
        renderState()
    }

    private fun closeAnnouncementsPage() {
        val closed = announcementsNav.close()
        if (!closed.wasOpen) return
        syncFullPageVisibility()
        selectTab(closed.restoreTab)
        setStagesMapMode(showMap = false)
        mainScrollView.post { mainScrollView.scrollTo(0, closed.restoreScrollY.coerceAtLeast(0)) }
    }

    private fun syncAnnouncementsPageVisibility() = syncFullPageVisibility()

    private fun renderAnnouncementsList(container: LinearLayout, svc: LinkUpBleService) {
        container.removeAllViews()
        val items = svc.getAnnouncementsSnapshot()
        if (items.isEmpty()) {
            val emptyBox = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = rounded(surface, 14)
                setPadding(dp(16), dp(16), dp(16), dp(16))
            }
            emptyBox.addView(TextView(this).apply {
                text = ReleaseWording.NO_ANNOUNCEMENTS_TITLE
                setTextColor(secondary)
                textSize = 14f
            })
            emptyBox.addView(TextView(this).apply {
                text = ReleaseWording.NO_ANNOUNCEMENTS_DETAIL
                setTextColor(withAlpha(secondary, 0.75f))
                textSize = 12f
                setPadding(0, dp(4), 0, 0)
            })
            container.addView(emptyBox)
            return
        }
        val fmt = java.text.SimpleDateFormat("HH:mm", java.util.Locale.US)
        for (b in items) {
            val card = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = LinkUpTheme.announcementCard(this@MainActivity, hasUnread = true)
                setPadding(dp(14), dp(12), dp(14), dp(12))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) }
            }
            val head = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            head.addView(TextView(this).apply {
                text = ReleaseWording.OFFICIAL_BADGE
                setTextColor(red)
                textSize = 11f
                setTypeface(null, Typeface.BOLD)
                background = rounded(LinkUpTheme.alertSoft, 10)
                setPadding(dp(8), dp(3), dp(8), dp(3))
            })
            head.addView(TextView(this).apply {
                text = if (DeveloperTools.IS_AVAILABLE) b.organizerLabel else ReleaseWording.FROM_ORGANIZERS
                setTextColor(secondary)
                textSize = 11f
                setPadding(dp(8), 0, 0, 0)
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
            head.addView(TextView(this).apply {
                text = fmt.format(java.util.Date(b.timestampMs))
                setTextColor(secondary)
                textSize = 11f
            })
            card.addView(head)
            card.addView(TextView(this).apply {
                text = b.body
                setTextColor(textColor)
                textSize = 15f
                setPadding(0, dp(8), 0, dp(6))
            })
            DeveloperTools.formatDebugHopTrace(b.hopTraceDisplay)?.let { debugTrace ->
                card.addView(TextView(this).apply {
                    text = debugTrace
                    setTextColor(secondary)
                    typeface = Typeface.MONOSPACE
                    textSize = 11f
                })
            }
            container.addView(card)
        }
    }

    private fun showOrganizerComposeSheet() {
        if (!DeveloperTools.IS_AVAILABLE) return
        val svc = bleService ?: return
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(10), dp(16), dp(12))
        }

        val keyStatusView = TextView(this).apply {
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
            setPadding(dp(12), dp(10), dp(12), dp(10))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        }
        root.addView(keyStatusView)

        val seedInput = styledEditText(ReleaseWording.ORGANIZER_KEY_HINT).apply {
            inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_VARIATION_PASSWORD or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        }
        root.addView(seedInput)

        val keyBtnRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(12) }
        }
        val unlockBtn = pillButton("Unlock Key", primary = false) {}
        val lockBtn = pillButton("Lock Key", primary = false) {}
        unlockBtn.layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        lockBtn.layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        keyBtnRow.addView(unlockBtn)
        keyBtnRow.addView(lockBtn)
        root.addView(keyBtnRow)

        val keyFeedback = TextView(this).apply {
            textSize = 12f
            visibility = View.GONE
            setPadding(dp(4), 0, dp(4), dp(10))
        }
        root.addView(keyFeedback)

        root.addView(sectionLabel("New Announcement"))
        val msgInput = styledEditText("Announcement text for all attendees...")
        root.addView(msgInput)

        val counterView = TextView(this).apply {
            text = "0/200 characters"
            setTextColor(secondary)
            textSize = 11f
            setPadding(dp(4), 0, dp(4), dp(10))
        }
        root.addView(counterView)

        val sendBtn = pillButton("Send Announcement", primary = true) {}
        sendBtn.layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        )
        root.addView(sendBtn)

        // LOW-6 §5: Organizer-only active/confirmed reports list with one-tap Resolved
        val orgReportsHeader = sectionLabel("Active Map Reports").apply { visibility = View.GONE }
        val orgReportsBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        root.addView(orgReportsHeader)
        root.addView(orgReportsBox)

        fun refreshComposeState() {
            val unlocked = svc.hasOrganizerSigningKey()
            val label = svc.unlockedOrganizerKeyLabel()
            keyBtnRow.removeAllViews()
            if (unlocked) {
                keyStatusView.text = "\u2713 Unlocked: $label"
                keyStatusView.setTextColor(green)
                keyStatusView.background = rounded(withAlpha(green, 0.14f), 12)
                seedInput.visibility = View.GONE
                keyBtnRow.addView(lockBtn)
            } else {
                keyStatusView.text = "\uD83D\uDD12 Organizer Key Required"
                keyStatusView.setTextColor(orange)
                keyStatusView.background = rounded(withAlpha(orange, 0.14f), 12)
                seedInput.visibility = View.VISIBLE
                keyBtnRow.addView(unlockBtn)
                DeveloperTools.attachDemoKeyButton(this, svc, keyBtnRow) { res ->
                    keyFeedback.text = ReleaseWording.stripErrorPrefix(res)
                    keyFeedback.setTextColor(if (res.startsWith("Error", ignoreCase = true)) red else green)
                    keyFeedback.visibility = View.VISIBLE
                    refreshComposeState()
                }
            }
            orgReportsBox.removeAllViews()
            if (unlocked) {
                orgReportsHeader.visibility = View.VISIBLE
                orgReportsBox.visibility = View.VISIBLE
                val activeReports = svc.activeMapReportsSnapshot()
                if (activeReports.isEmpty()) {
                    orgReportsBox.addView(TextView(this).apply {
                        text = "No active map reports."
                        setTextColor(secondary)
                        textSize = 12f
                        setPadding(dp(4), dp(4), dp(4), dp(8))
                    })
                } else {
                    for (rep in activeReports) {
                        val row = LinearLayout(this).apply {
                            orientation = LinearLayout.HORIZONTAL
                            gravity = Gravity.CENTER_VERTICAL
                            background = rounded(surface, 12)
                            setPadding(dp(10), dp(8), dp(10), dp(8))
                            layoutParams = LinearLayout.LayoutParams(
                                LinearLayout.LayoutParams.MATCH_PARENT,
                                LinearLayout.LayoutParams.WRAP_CONTENT,
                            ).apply { bottomMargin = dp(6) }
                        }
                        val col = LinearLayout(this).apply {
                            orientation = LinearLayout.VERTICAL
                            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                        }
                        col.addView(TextView(this).apply {
                            text = "${rep.category.iconGlyph} ${rep.category.label}"
                            setTextColor(textColor)
                            textSize = 13f
                            setTypeface(null, Typeface.BOLD)
                        })
                        col.addView(TextView(this).apply {
                            text = rep.statusBadgeText()
                            setTextColor(if (rep.status == ReportStatus.ESCALATED) red else orange)
                            textSize = 11f
                            setTypeface(null, Typeface.BOLD)
                        })
                        row.addView(col)
                        row.addView(pillButton("Resolved", primary = false) {
                            if (svc.sendMapReportResolve(rep.id)) {
                                festivalMapView?.setReports(svc.activeMapReportsSnapshot())
                                refreshComposeState()
                            }
                        })
                        orgReportsBox.addView(row)
                    }
                }
            } else {
                orgReportsHeader.visibility = View.GONE
                orgReportsBox.visibility = View.GONE
            }
            val bytes = msgInput.text.toString().trim().toByteArray(Charsets.UTF_8).size
            counterView.text = "$bytes/200 characters"
            counterView.setTextColor(if (bytes > 200) red else secondary)
            val canSend = unlocked && bytes in 1..200
            msgInput.isEnabled = unlocked
            msgInput.alpha = if (unlocked) 1f else 0.45f
            sendBtn.isEnabled = canSend
            sendBtn.background = rounded(if (canSend) accent else withAlpha(accent, 0.35f), 20)
        }

        unlockBtn.setOnClickListener {
            val res = svc.unlockOrganizerSigningKey(seedInput.text.toString())
            keyFeedback.text = ReleaseWording.stripErrorPrefix(res)
            keyFeedback.setTextColor(if (res.startsWith("Error", ignoreCase = true)) red else green)
            keyFeedback.visibility = View.VISIBLE
            seedInput.text.clear()
            refreshComposeState()
        }
        lockBtn.setOnClickListener {
            svc.lockOrganizerSigningKey()
            keyFeedback.text = "Organizer key locked."
            keyFeedback.setTextColor(secondary)
            keyFeedback.visibility = View.VISIBLE
            refreshComposeState()
        }
        msgInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = refreshComposeState()
            override fun afterTextChanged(s: Editable?) = Unit
        })

        val scroll = ScrollView(this).apply {
            setBackgroundColor(canvasColor)
            addView(root)
        }
        val dialog = AlertDialog.Builder(this, dialogTheme())
            .setTitle("Organizer Compose")
            .setView(scroll)
            .setPositiveButton("Close", null)
            .create()

        sendBtn.setOnClickListener {
            val txt = msgInput.text.toString().trim()
            if (svc.hasOrganizerSigningKey() && txt.toByteArray(Charsets.UTF_8).size in 1..200) {
                svc.sendOrganizerAnnouncement(txt)
                msgInput.text.clear()
                showInlineBanner(ReleaseWording.ANNOUNCEMENT_SENT, isError = false)
                dialog.dismiss()
            }
        }
        refreshComposeState()
        dialog.show()
    }

    private fun syncPairingSasDialog(prompt: PairingPromptState?) {
        if (prompt == null) {
            activeSasDialog?.dismiss()
            activeSasDialog = null
            activeSasDialogKey = null
            return
        }
        val key = "${prompt.role}|${prompt.peerUserId.toHex()}|${prompt.sasCode}|${prompt.pendingRemoteConfirm}"
        if (key == activeSasDialogKey && activeSasDialog?.isShowing == true) return
        activeSasDialog?.dismiss()
        activeSasDialogKey = key

        val title = if (prompt.pendingRemoteConfirm) {
            "Waiting for ${prompt.peerDisplayName}\u2026"
        } else {
            "Confirm friend: ${prompt.peerDisplayName}"
        }
        val builder = AlertDialog.Builder(this, dialogTheme())
            .setTitle(title)
            .setMessage(prompt.displayPromptText())
            .setCancelable(false)
            .setNegativeButton("Decline") { _, _ ->
                activeSasDialog = null
                activeSasDialogKey = null
                bleService?.declineActivePairing()
            }
        if (!prompt.pendingRemoteConfirm) {
            builder.setPositiveButton("Confirm") { _, _ ->
                activeSasDialog = null
                activeSasDialogKey = null
                bleService?.confirmActivePairing()
            }
        }
        activeSasDialog = builder.show()
    }

    private fun openPairAndKeysSheet() {
        bleService?.let { svc ->
            svc.rotatePairQrToken()
            lastQrUriRendered = ""
            displayNameInput.setText(svc.identityStore.getDisplayName())
            displayNameInput.setSelection(displayNameInput.text.length)
        }
        renderState()
        val sheet = showSheet(ReleaseWording.PAIR_SHEET_TITLE, pairingSheetView)
        // QR-PAIR-FIX: at night (auto-brightness low, dark UI) the other phone's camera could not lock onto the
        // code. Window-scoped: the system brightness comes back by itself when the sheet closes.
        sheet.window?.let { w ->
            w.attributes = w.attributes.apply { screenBrightness = QR_SHEET_BRIGHTNESS }
        }
    }

    private fun openBatteryOptimizationSettings() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (!pm.isIgnoringBatteryOptimizations(packageName)) {
            val direct = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            val appDetails = Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", packageName, null),
            )
            val chosen = if (direct.resolveActivity(packageManager) != null) direct else appDetails
            runCatching { startActivity(chosen) }
        } else {
            Toast.makeText(
                this,
                "Battery optimization already unrestricted for LinkUp.",
                Toast.LENGTH_SHORT,
            ).show()
        }
    }

    private fun showSheet(title: String, panel: View): AlertDialog {
        (panel.parent as? ViewGroup)?.removeView(panel)
        val scroll = ScrollView(this).apply {
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(8), dp(16), dp(12))
            addView(panel)
        }
        return AlertDialog.Builder(this, dialogTheme())
            .setTitle(title)
            .setView(scroll)
            .setPositiveButton("Done", null)
            .show()
    }

    private fun buildConversationPage(): LinearLayout {
        val page = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            visibility = View.GONE
        }

        // Dedicated full-page header with clear Back navigation + friend title (narrow-screen safe)
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(8), dp(8), dp(14), dp(8))
        }
        conversationBackBtn = Button(this).apply {
            text = "\u2039 Back"
            isAllCaps = false
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            // REDESIGN-3: structural control, not a people accent (rule 2).
            setTextColor(textColor)
            background = rounded(surface, 18, dividerColor)
            stateListAnimator = null
            minHeight = dp(38)
            minimumHeight = dp(38)
            setPadding(dp(12), dp(6), dp(14), dp(6))
            setOnClickListener { closeConversationPage() }
        }
        header.addView(conversationBackBtn)

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), 0, dp(4), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        conversationTitleView = TextView(this).apply {
            text = ""
            setTextColor(textColor)
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        conversationSubtitleView = TextView(this).apply {
            text = ""
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleCol.addView(conversationTitleView)
        titleCol.addView(conversationSubtitleView)
        header.addView(titleCol)

        val moreConvBtn = Button(this).apply {
            text = "\u22EF"
            isAllCaps = false
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
            setTextColor(textColor)
            background = rounded(surface, 16, dividerColor)
            stateListAnimator = null
            minWidth = dp(38)
            minimumWidth = dp(38)
            minHeight = dp(34)
            minimumHeight = dp(34)
            setPadding(dp(10), dp(2), dp(10), dp(2))
            setOnClickListener {
                val peer = conversationNav.openPeerId() ?: return@setOnClickListener
                val name = conversationTitleView.text?.toString()?.takeIf { it.isNotBlank() } ?: peer.shortHex()
                val hasMsgs = bleService?.getMessagesForPeer(peer, name)?.isNotEmpty() == true
                if (hasMsgs) {
                    showFriendRowActions(peer, name)
                } else {
                    showFriendOnlyRowActions(peer, name)
                }
            }
        }
        header.addView(moreConvBtn)
        page.addView(header)

        page.addView(View(this).apply {
            setBackgroundColor(dividerColor)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1))
        })

        // Full-height scrollable message history
        conversationThreadScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            isFillViewport = true
        }
        conversationThreadBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        conversationThreadScroll.addView(conversationThreadBox)
        page.addView(conversationThreadScroll)

        page.addView(View(this).apply {
            setBackgroundColor(dividerColor)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1))
        })

        // Docked bottom composer bar (stays above keyboard via root IME WindowInsets)
        val composerWrap = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(12), dp(8), dp(12), dp(10))
        }
        chatBluetoothOffBanner = buildBluetoothOffBanner()
        composerWrap.addView(chatBluetoothOffBanner)
        val composerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        conversationInput = styledEditText("Message\u2026").apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        }
        conversationSendBtn = Button(this).apply {
            text = "\u2191"
            isAllCaps = false
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
            setTextColor(LinkUpTheme.textPrimary)
            // REDESIGN-3 (rule 2): a primary action is green, never pink.
            background = rounded(withAlpha(accent, 0.35f), 20)
            isEnabled = false
            stateListAnimator = null
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
        }
        // PIN-1: explicit "Send location" / "Request location"; every send is a user tap.
        val pinMenuBtn = TextView(this).apply {
            text = "\uD83D\uDCCD"
            textSize = 18f
            gravity = Gravity.CENTER
            setTextColor(textColor)
            background = rounded(surface, 20, dividerColor)
            isClickable = true
            isFocusable = true
            contentDescription = "Location actions"
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40)).apply { marginEnd = dp(8) }
            setOnClickListener { showPinActions(it) }
        }
        composerRow.addView(pinMenuBtn)
        composerRow.addView(conversationInput)
        composerRow.addView(conversationSendBtn)
        composerWrap.addView(composerRow)

        val metaRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(2), dp(6), dp(2), 0)
        }
        metaRow.addView(TextView(this).apply {
            text = ReleaseWording.DELIVERY_RECEIPT_HINT
            setTextColor(secondary)
            textSize = 11f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        conversationByteCounter = TextView(this).apply {
            text = "0/280 B"
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
            visibility = if (DeveloperTools.IS_AVAILABLE) View.VISIBLE else View.GONE
        }
        metaRow.addView(conversationByteCounter)
        composerWrap.addView(metaRow)
        page.addView(composerWrap)

        conversationInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                val raw = s?.toString().orEmpty()
                conversationNav.updateDraft(raw)
                updateConversationComposerState(raw)
            }
            override fun afterTextChanged(s: Editable?) = Unit
        })

        conversationSendBtn.setOnClickListener {
            val peer = conversationNav.openPeerId() ?: return@setOnClickListener
            val svc = bleService ?: return@setOnClickListener
            val txt = conversationInput.text.toString().trim()
            if (txt.toByteArray(Charsets.UTF_8).size in 1..280) {
                svc.sendMessage(peer, txt)
                conversationInput.text.clear()
                conversationNav.updateDraft("")
                renderOpenConversationPage(svc, svc.peerRegistry.snapshots().filter { it.isPaired }, forceScrollBottom = true)
            }
        }

        return page
    }

    private fun updateConversationComposerState(raw: String) {
        val trimmed = raw.trim()
        val bytes = trimmed.toByteArray(Charsets.UTF_8).size
        conversationByteCounter.text = "$bytes/280 B"
        conversationByteCounter.setTextColor(if (bytes > 280) red else secondary)
        val valid = bytes in 1..280
        conversationSendBtn.isEnabled = valid
        conversationSendBtn.background = rounded(if (valid) accent else withAlpha(accent, 0.35f), 20)
        conversationSendBtn.setTextColor(if (valid) LinkUpTheme.onAccent else LinkUpTheme.textPrimary)
    }

    private fun openConversationPage(recipient: Bytes8, friendName: String) {
        if (announcementsNav.isOpen()) {
            announcementsNav.close()
        }
        val currentScrollY = if (activeTab == ConversationNavController.TAB_CONVERSATIONS) mainScrollView.scrollY else 0
        conversationNav.openConversation(recipient, friendName, currentScrollY)
        bleService?.setActiveChatPeer(recipient)
        activeTab = ConversationNavController.TAB_CONVERSATIONS
        lastRenderedConversationKey = null
        lastRenderedConversationMsgCount = -1
        conversationInput.hint = "Message $friendName\u2026"
        val draft = conversationNav.snapshot().draftText
        if (conversationInput.text.toString() != draft) {
            conversationInput.setText(draft)
            conversationInput.setSelection(draft.length)
        }
        updateConversationComposerState(draft)
        syncFullPageVisibility()
        bleService?.let { svc ->
            renderOpenConversationPage(svc, svc.peerRegistry.snapshots().filter { it.isPaired }, forceScrollBottom = true)
        } ?: run {
            conversationTitleView.text = friendName
            conversationSubtitleView.text = "ID: ${recipient.shortHex()}"
        }
    }

    private fun closeConversationPage() {
        val closed = conversationNav.closeConversation()
        if (!closed.wasOpen) return
        bleService?.setActiveChatPeer(null)
        lastRenderedConversationKey = null
        lastRenderedConversationMsgCount = -1
        activeTab = ConversationNavController.TAB_CONVERSATIONS
        syncFullPageVisibility()
        selectTabPreservingScroll(ConversationNavController.TAB_CONVERSATIONS, closed.restoreScrollY)
    }

    private fun selectTabPreservingScroll(idx: Int, restoreScrollY: Int) {
        selectTab(idx)
        mainScrollView.post { mainScrollView.scrollTo(0, restoreScrollY.coerceAtLeast(0)) }
    }

    private fun syncConversationPageVisibility() = syncFullPageVisibility()

    private fun syncFullPageVisibility() {
        if (usernameOnboardingShowing) {
            topHeaderView.visibility = View.GONE
            stagesSegmentBar.visibility = View.GONE
            mainScrollView.visibility = View.GONE
            mapHostContainer.visibility = View.GONE
            bottomNavWrapper.visibility = View.GONE
            conversationPageView.visibility = View.GONE
            announcementsPageView.visibility = View.GONE
            usernameOnboardingView.visibility = View.VISIBLE
            return
        }
        usernameOnboardingView.visibility = View.GONE
        val annOpen = announcementsNav.isOpen()
        val convOpen = !annOpen && conversationNav.isConversationOpen()
        if (annOpen) {
            topHeaderView.visibility = View.GONE
            stagesSegmentBar.visibility = View.GONE
            mainScrollView.visibility = View.GONE
            mapHostContainer.visibility = View.GONE
            bottomNavWrapper.visibility = View.GONE
            conversationPageView.visibility = View.GONE
            announcementsPageView.visibility = View.VISIBLE
        } else if (convOpen) {
            topHeaderView.visibility = View.GONE
            stagesSegmentBar.visibility = View.GONE
            mainScrollView.visibility = View.GONE
            mapHostContainer.visibility = View.GONE
            bottomNavWrapper.visibility = View.GONE
            announcementsPageView.visibility = View.GONE
            conversationPageView.visibility = View.VISIBLE
        } else {
            announcementsPageView.visibility = View.GONE
            conversationPageView.visibility = View.GONE
            topHeaderView.visibility = View.VISIBLE
            bottomNavWrapper.visibility = View.VISIBLE
            stagesSegmentBar.visibility = if (activeTab == 2) View.VISIBLE else View.GONE
            updateStagesViewport()
        }
    }

    private fun renderOpenConversationPage(
        svc: LinkUpBleService,
        pairedLive: List<PeerSnapshot>,
        forceScrollBottom: Boolean = false,
    ) {
        val peer = conversationNav.openPeerId() ?: return
        val resolvedName = svc.peerRegistry.resolveDisplayName(peer)
            ?: conversationNav.snapshot().openPeerName
            ?: peer.shortHex()
        conversationNav.updateOpenPeerDisplayName(resolvedName)
        conversationTitleView.text = resolvedName
        conversationInput.hint = "Message $resolvedName\u2026"
        val nearby = pairedLive.firstOrNull { it.userId == peer }
        conversationSubtitleView.text = if (nearby != null) {
            "${"%.1f".format(nearby.distanceM)} m \u00B7 ID ${peer.shortHex()}"
        } else {
            "ID: ${peer.shortHex()}"
        }
        val all = svc.getMessagesForPeer(peer, resolvedName)
        renderChatThreadMessages(conversationThreadBox, all, resolvedName)
        val key = peer.toHex()
        val shouldScroll = forceScrollBottom || lastRenderedConversationKey != key || all.size > lastRenderedConversationMsgCount
        lastRenderedConversationKey = key
        lastRenderedConversationMsgCount = all.size
        if (shouldScroll) {
            conversationThreadScroll.post { conversationThreadScroll.fullScroll(View.FOCUS_DOWN) }
        }
    }

    private fun restoreNavigationState(savedInstanceState: Bundle?, launchIntent: Intent?) {
        if (savedInstanceState != null) {
            announcementsNav.restoreFromStateMap(
                mapOf(
                    AnnouncementsNavController.KEY_OPEN to savedInstanceState.getString(AnnouncementsNavController.KEY_OPEN),
                    AnnouncementsNavController.KEY_RETURN_TAB to savedInstanceState.getString(AnnouncementsNavController.KEY_RETURN_TAB),
                    AnnouncementsNavController.KEY_RETURN_SCROLL_Y to savedInstanceState.getString(AnnouncementsNavController.KEY_RETURN_SCROLL_Y),
                    AnnouncementsNavController.KEY_FROM_NOTIF to savedInstanceState.getString(AnnouncementsNavController.KEY_FROM_NOTIF),
                ),
            )
            val map = mapOf(
                ConversationNavController.KEY_ACTIVE_TAB to savedInstanceState.getString(ConversationNavController.KEY_ACTIVE_TAB),
                ConversationNavController.KEY_OPEN_PEER_HEX to savedInstanceState.getString(ConversationNavController.KEY_OPEN_PEER_HEX),
                ConversationNavController.KEY_OPEN_PEER_NAME to savedInstanceState.getString(ConversationNavController.KEY_OPEN_PEER_NAME),
                ConversationNavController.KEY_SELECTED_PEER_HEX to savedInstanceState.getString(ConversationNavController.KEY_SELECTED_PEER_HEX),
                ConversationNavController.KEY_LIST_SCROLL_Y to savedInstanceState.getString(ConversationNavController.KEY_LIST_SCROLL_Y),
                ConversationNavController.KEY_DRAFT_TEXT to savedInstanceState.getString(ConversationNavController.KEY_DRAFT_TEXT),
            )
            conversationNav.restoreFromStateMap(map)
        }
        if (launchIntent?.getBooleanExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES, false) == true) {
            pendingOpenStages = true
            launchIntent.removeExtra(LinkUpAppWidgetProvider.EXTRA_OPEN_STAGES)
        } else if (launchIntent?.getBooleanExtra(EXTRA_OPEN_ANNOUNCEMENTS, false) == true) {
            pendingOpenAnnouncements = true
        } else if (launchIntent != null) {
            handleDirectConversationIntent(launchIntent, applyUi = false)
        }
        if (announcementsNav.isOpen()) {
            activeTab = announcementsNav.snapshot().returnTab
            syncFullPageVisibility()
            return
        }
        val snap = conversationNav.snapshot()
        if (snap.isConversationOpen) {
            activeTab = ConversationNavController.TAB_CONVERSATIONS
            conversationTitleView.text = snap.openPeerName ?: ""
            conversationInput.hint = "Message ${snap.openPeerName ?: ""}\u2026"
            conversationInput.setText(snap.draftText)
            conversationInput.setSelection(snap.draftText.length)
            updateConversationComposerState(snap.draftText)
            syncFullPageVisibility()
        } else {
            selectTabPreservingScroll(snap.activeTab, snap.listScrollY)
        }
    }

    private fun handleDirectConversationIntent(intent: Intent, applyUi: Boolean = true) {
        val peerHex = intent.getStringExtra(EXTRA_OPEN_CONVERSATION_PEER_HEX) ?: return
        val peerName = intent.getStringExtra(EXTRA_OPEN_CONVERSATION_NAME)
        if (conversationNav.openDirect(peerHex, peerName) && applyUi) {
            val snap = conversationNav.snapshot()
            conversationNav.openPeerId()?.let { openConversationPage(it, snap.openPeerName ?: it.shortHex()) }
        }
    }

    private fun registerBackNavigation() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val cb = OnBackInvokedCallback {
                when {
                    usernameOnboardingShowing -> finish()
                    announcementsNav.isOpen() -> closeAnnouncementsPage()
                    conversationNav.isConversationOpen() -> closeConversationPage()
                    else -> finish()
                }
            }
            backInvokedCallback = cb
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                cb,
            )
        }
    }

    private fun showFriendRowActions(peerId: Bytes8, friendName: String) {
        DestructiveConfirmDialog.showRowActions(
            context = this,
            themeResId = dialogTheme(),
            title = friendName,
            actions = listOf(
                "Delete conversation" to { confirmDeleteConversation(peerId, friendName) },
                "Remove friend" to { confirmRemoveFriend(peerId, friendName) },
            ),
        )
    }

    /** STUCK-UNKNOWN-SENDER (b7636b55): the only row action an unpaired sender can have. */
    private fun showUnknownSenderRowActions(target: ConversationDismissTarget) {
        DestructiveConfirmDialog.showRowActions(
            context = this,
            themeResId = dialogTheme(),
            title = target.displayName,
            actions = listOf(
                target.confirmLabel to { confirmDeleteConversation(target.peerUserId, target.displayName) },
            ),
        )
    }

    private fun showFriendOnlyRowActions(peerId: Bytes8, friendName: String) {
        DestructiveConfirmDialog.showRowActions(
            context = this,
            themeResId = dialogTheme(),
            title = friendName,
            actions = listOf(
                "Remove friend" to { confirmRemoveFriend(peerId, friendName) },
            ),
        )
    }

    private fun confirmRemoveFriend(peerId: Bytes8, friendName: String) {
        DestructiveConfirmDialog.showRemoveFriendConfirm(
            context = this,
            themeResId = dialogTheme(),
            friendName = friendName,
            onRemoveAndDeleteMessages = {
                bleService?.removeFriend(peerId, deleteMessages = true)
                if (conversationNav.openPeerId() == peerId) {
                    closeConversationPage()
                }
                renderState()
                Toast.makeText(this, "Removed $friendName and deleted messages", Toast.LENGTH_SHORT).show()
            },
            onRemoveKeepMessages = {
                bleService?.removeFriend(peerId, deleteMessages = false)
                if (conversationNav.openPeerId() == peerId) {
                    closeConversationPage()
                }
                renderState()
                Toast.makeText(this, "Removed $friendName (messages kept)", Toast.LENGTH_SHORT).show()
            },
        )
    }

    private fun confirmDeleteConversation(
        peerId: Bytes8,
        friendName: String,
        onDeleted: (() -> Unit)? = null,
    ) {
        // STUCK-UNKNOWN-SENDER (b7636b55): identical semantics for a friend and for an unpaired sender.
        val target = ConversationDismissal.targetForFriend(peerId, friendName)
        DestructiveConfirmDialog.showConfirm(
            context = this,
            themeResId = dialogTheme(),
            title = target.title,
            message = target.message,
            confirmLabel = target.confirmLabel,
        ) { _ ->
            bleService?.deleteConversation(peerId)
            if (conversationNav.openPeerId() == peerId) {
                closeConversationPage()
            }
            onDeleted?.invoke()
            renderState()
            Toast.makeText(this, "Conversation with $friendName deleted", Toast.LENGTH_SHORT).show()
        }
    }

    private fun renderChatThreadMessages(
        container: LinearLayout,
        all: List<org.linkup.app.ble.DeliveredMessageItem>,
        friendName: String,
    ) {
        container.removeAllViews()
        if (all.isEmpty()) {
            container.addView(TextView(this).apply {
                text = "No messages with $friendName yet."
                setTextColor(secondary)
                textSize = 13f
                gravity = Gravity.CENTER
                setPadding(0, dp(36), 0, dp(12))
            })
            return
        }
        for (m in all) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = if (m.isOutgoing) Gravity.END else Gravity.START
                setPadding(
                    if (m.isOutgoing) dp(40) else 0,
                    dp(4),
                    if (m.isOutgoing) 0 else dp(40),
                    dp(6),
                )
            }
            val nowSec = System.currentTimeMillis() / 1000L
            val pinCard = PinLinkCodec.parsePinMessage(m.text)
            val meetCard = if (pinCard == null) MeetLinkCodec.parseMessage(m.text) else null
            if (pinCard is ParsedPinMessage.Pin &&
                PinLinkCodec.pinStatus(pinCard.value.t, nowSec.toDouble()) == PinStatus.FUTURE
            ) {
                // PIN-1 §4.3: a future pin is shown as plain text; the compass does not use it.
                row.addView(pinPlainText(m.text, m.isOutgoing))
            } else if (pinCard != null) {
                row.addView(buildPinMessageBubble(pinCard, m, friendName))
            } else if (meetCard != null) {
                row.addView(buildMeetMessageBubble(meetCard, m.isOutgoing))
            } else {
                row.addView(TextView(this).apply {
                    text = m.text
                    setTextColor(textColor)
                    textSize = 15f
                    background = if (m.isOutgoing) LinkUpTheme.ownBubble(this@MainActivity) else rounded(surface, 16)
                    setPadding(dp(12), dp(8), dp(12), dp(8))
                })
            }
            val status = if (m.isOutgoing) {
                MessageStatusMachine.effectiveStatus(m.deliveryStatus, m.timestampMs, m.ttlSec)
            } else {
                null
            }
            val caption = when (status) {
                MessageDeliveryStatus.DELIVERED ->
                    DeveloperTools.formatDebugHopTrace(MessageStatusMachine.bubbleLabel(status, m.deliveredTrace))
                        ?: ReleaseWording.deliveredCaption(m.deliveredTrace ?: "")
                null -> DeveloperTools.formatDebugHopTrace(m.hopTraceDisplay) ?: ""
                else -> MessageStatusMachine.bubbleLabel(status, m.deliveredTrace)
            }
            val captionColor = when (status) {
                MessageDeliveryStatus.SENDING -> secondary
                MessageDeliveryStatus.SENT -> secondary
                MessageDeliveryStatus.DELIVERED -> violet
                MessageDeliveryStatus.NOT_DELIVERED -> red
                null -> secondary
            }
            if (caption.isNotEmpty()) {
                row.addView(TextView(this).apply {
                    text = caption
                    setTextColor(captionColor)
                    typeface = if (DeveloperTools.IS_AVAILABLE) Typeface.MONOSPACE else Typeface.DEFAULT
                    textSize = 10f
                    setPadding(dp(4), dp(3), dp(4), 0)
                    if (status == MessageDeliveryStatus.NOT_DELIVERED) {
                        isClickable = true
                        isFocusable = true
                        setOnClickListener {
                            bleService?.retryMessage(m.msgId)
                            Toast.makeText(this@MainActivity, "Retrying message\u2026", Toast.LENGTH_SHORT).show()
                        }
                    }
                })
            }
            container.addView(row)
        }
    }

    private fun buildMeetMessageBubble(card: ParsedMeetLink, isOutgoing: Boolean): LinearLayout {
        val bubbleBg = if (isOutgoing) LinkUpTheme.ownBubble(this) else rounded(surface, 16)
        val buttonText = if (isOutgoing) textColor else accent
        val buttonBg = if (isOutgoing) withAlpha(violet, 0.28f) else withAlpha(accent, 0.14f)

        return LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = bubbleBg
            setPadding(dp(6), dp(6), dp(6), dp(8))
            layoutParams = LinearLayout.LayoutParams(
                dp(236),
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )

            val mapPreview = MeetMapPreviewView(
                    context = this@MainActivity,
                    targetLat = card.latValue,
                    targetLon = card.lonValue,
                    poiId = card.poiId,
                ).apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        dp(124),
                    )
                }
            addView(mapPreview)

            val openButton = TextView(this@MainActivity).apply {
                text = PoiMeetingStrings.OPEN_ON_MAP
                setTextColor(buttonText)
                textSize = 13f
                setTypeface(null, Typeface.BOLD)
                gravity = Gravity.CENTER
                background = rounded(buttonBg, 10)
                setPadding(dp(10), dp(7), dp(10), dp(7))
                isClickable = true
                isFocusable = true
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = dp(6) }
            }
            addView(openButton)

            if (card.sentence.isNotEmpty()) {
                addView(TextView(this@MainActivity).apply {
                    text = card.sentence
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                    setTextColor(textColor)
                    textSize = 15f
                    setPadding(dp(6), dp(8), dp(6), dp(2))
                })
            }
            MeetMapClickBinder.bind(this, mapPreview, openButton,
                listOf(card.sentence, PoiMeetingStrings.OPEN_ON_MAP).filter { it.isNotBlank() }.joinToString(". ")) {
                openMeetLocationOnMap(card)
            }
        }
    }

    private fun pinPlainText(text: String, isOutgoing: Boolean): TextView = TextView(this).apply {
        this.text = text
        setTextColor(textColor)
        textSize = 15f
        background = if (isOutgoing) LinkUpTheme.ownBubble(this@MainActivity) else rounded(surface, 16)
        setPadding(dp(12), dp(8), dp(12), dp(8))
    }

    /**
     * PIN-1 card (docs/spec/PIN-1.md §4): pin -> venue/age + Find when fresh; request -> Accept/Decline
     * (never an automatic reply); decline -> text only. A future pin is handled as plain text by the caller.
     */
    private fun buildPinMessageBubble(
        card: ParsedPinMessage,
        msg: org.linkup.app.ble.DeliveredMessageItem,
        friendName: String,
    ): LinearLayout {
        val nowSec = System.currentTimeMillis() / 1000L
        val peer = msg.peerUserId ?: conversationNav.openPeerId()
        val bubble = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = if (msg.isOutgoing) LinkUpTheme.ownBubble(this@MainActivity) else rounded(surface, 16)
            setPadding(dp(12), dp(9), dp(12), dp(10))
            layoutParams = LinearLayout.LayoutParams(dp(264), LinearLayout.LayoutParams.WRAP_CONTENT)
        }
        fun addLine(text: String, color: Int = textColor, bold: Boolean = false, size: Float = 14f) {
            if (text.isBlank()) return
            bubble.addView(TextView(this).apply {
                this.text = text
                setTextColor(color)
                textSize = size
                if (bold) setTypeface(null, Typeface.BOLD)
                setPadding(0, dp(2), 0, dp(2))
            })
        }
        fun addButton(label: String, primary: Boolean, onClick: () -> Unit) {
            val button = TextView(this).apply {
                text = label
                textSize = 13f
                setTypeface(null, Typeface.BOLD)
                gravity = Gravity.CENTER
                setTextColor(if (primary) LinkUpTheme.onAccent else accent)
                background = rounded(
                    if (primary) accent else withAlpha(accent, 0.14f),
                    10,
                )
                setPadding(dp(10), dp(8), dp(10), dp(8))
                isClickable = true
                isFocusable = true
                setOnClickListener { onClick() }
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                )
            }
            bubble.addView(button)
        }
        when (card) {
            is ParsedPinMessage.Pin -> {
                val pin = card.value
                val status = PinLinkCodec.pinStatus(pin.t, nowSec.toDouble())
                addLine(pin.sentence, textColor, size = 15f)
                addLine(
                    "Location pin \u00B7 ${PinStrings.venueName(pin.venueId)} \u00B7 ${pinAgeLabel(pin.t, nowSec)}",
                    secondary,
                    size = 11f,
                )
                if (status == PinStatus.EXPIRED) {
                    addLine(PinStrings.EXPIRED, red, bold = true, size = 12f)
                } else if (status == PinStatus.FRESH && !msg.isOutgoing && peer != null) {
                    addButton(PinStrings.FIND, primary = true) {
                        startRadar6Find(peer.toHex(), friendName)
                    }
                }
            }
            is ParsedPinMessage.Request -> {
                addLine(card.sentence, textColor, size = 15f)
                addLine("Location request", secondary, size = 11f)
                if (msg.isOutgoing) {
                    addLine("Request sent", secondary, size = 12f)
                } else if (peer != null) {
                    val fix = ownPinFix(nowSec)
                    if (fix == null) {
                        addLine(PinStrings.WAITING_FOR_FIX, secondary, size = 12f)
                    } else {
                        val row = LinearLayout(this).apply {
                            orientation = LinearLayout.HORIZONTAL
                            setPadding(0, dp(6), 0, 0)
                        }
                        val accept = TextView(this).apply {
                            text = PinStrings.ACCEPT
                            textSize = 13f
                            setTypeface(null, Typeface.BOLD)
                            gravity = Gravity.CENTER
                            setTextColor(LinkUpTheme.onAccent)
                            background = rounded(accent, 10)
                            setPadding(dp(10), dp(8), dp(10), dp(8))
                            isClickable = true
                            isFocusable = true
                            setOnClickListener { sendPinTo(peer, friendName) }
                            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                                marginEnd = dp(6)
                            }
                        }
                        val decline = TextView(this).apply {
                            text = PinStrings.DECLINE
                            textSize = 13f
                            setTypeface(null, Typeface.BOLD)
                            gravity = Gravity.CENTER
                            setTextColor(accent)
                            background = rounded(withAlpha(accent, 0.14f), 10)
                            setPadding(dp(10), dp(8), dp(10), dp(8))
                            isClickable = true
                            isFocusable = true
                            setOnClickListener { sendPinDecline(peer, friendName) }
                            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                        }
                        row.addView(accept)
                        row.addView(decline)
                        bubble.addView(row)
                    }
                }
            }
            is ParsedPinMessage.Decline -> {
                addLine(PinStrings.DECLINED, secondary, bold = true, size = 12f)
                addLine(card.sentence, textColor, size = 15f)
            }
        }
        return bubble
    }

    private fun pinAgeLabel(t: Long, nowSec: Long): String {
        val age = (nowSec - t).coerceAtLeast(0L)
        return when {
            age < 60 -> "just now"
            age < 3600 -> "${age / 60} min ago"
            else -> "${age / 3600} h ago"
        }
    }

    /** Latest pin (any status) in the conversation with [peer], for the compass. */
    private fun latestPin(peer: Bytes8, friendName: String): ParsedPin? {
        val svc = bleService ?: return null
        return svc.getMessagesForPeer(peer, friendName)
            .mapNotNull { (PinLinkCodec.parsePinMessage(it.text) as? ParsedPinMessage.Pin)?.value }
            .maxByOrNull { it.t }
    }

    /** The sender's own current fix, with the fix's own timestamp, or null when it cannot be shared. */
    private fun ownPinFix(nowSec: Long): PinFix? {
        val svc = bleService ?: return null
        val own = svc.ownRadarFix(nowSec) ?: return null
        return PinFix(
            lat = own.lat,
            lon = own.lon,
            accM = own.fix.accuracyM,
            t = (nowSec - own.fix.age).toDouble(),
        )
    }

    private fun sendPinTo(peer: Bytes8, friendName: String) {
        val svc = bleService ?: return
        val nowSec = System.currentTimeMillis() / 1000L
        val fix = ownPinFix(nowSec) ?: run {
            Toast.makeText(this, PinStrings.WAITING_FOR_FIX, Toast.LENGTH_SHORT).show()
            return
        }
        try {
            val text = PinLinkCodec.formatPinMessage(PinStrings.PIN_SENTENCE, fix, nowSec.toDouble()).message
            svc.sendMessage(peer, text)
            refreshConversationAfterPin(svc, friendName)
        } catch (e: PinLinkException) {
            val msg = when (e.code) {
                "out_of_bounds" -> "Your location is outside the venue."
                "invalid_accuracy", "accuracy_too_poor" -> "Your location accuracy is too poor to share."
                else -> PinStrings.WAITING_FOR_FIX
            }
            Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
        }
    }

    private fun sendPinDecline(peer: Bytes8, friendName: String) {
        val svc = bleService ?: return
        svc.sendMessage(peer, PinLinkCodec.formatDeclineMessage(PinStrings.DECLINE_SENTENCE).message)
        refreshConversationAfterPin(svc, friendName)
    }

    private fun showPinActions(anchor: android.view.View) {
        val peer = conversationNav.openPeerId() ?: return
        val name = conversationTitleView.text?.toString()?.takeIf { it.isNotBlank() } ?: peer.shortHex()
        val popup = PopupMenu(this, anchor)
        popup.menu.add(0, 1, 0, PinStrings.SEND_LOCATION)
        popup.menu.add(0, 2, 1, PinStrings.REQUEST_LOCATION)
        popup.setOnMenuItemClickListener { item ->
            when (item.itemId) {
                1 -> sendPinTo(peer, name)
                2 -> sendPinRequest(peer, name)
            }
            true
        }
        popup.show()
    }

    private fun sendPinRequest(peer: Bytes8, friendName: String) {
        val svc = bleService ?: return
        svc.sendMessage(peer, PinLinkCodec.formatRequestMessage(PinStrings.REQUEST_SENTENCE).message)
        refreshConversationAfterPin(svc, friendName)
    }

    private fun refreshConversationAfterPin(svc: org.linkup.app.ble.LinkUpBleService, friendName: String) {
        renderOpenConversationPage(svc, svc.peerRegistry.snapshots().filter { it.isPaired }, forceScrollBottom = true)
    }

    private fun openMeetLocationOnMap(card: ParsedMeetLink) {
        if (conversationNav.isConversationOpen()) {
            closeConversationPage()
        }
        selectTab(2)
        setStagesMapMode(true)
        festivalMapView?.focusMeetLocation(card.latValue, card.lonValue, card.poiId)
    }

    @Suppress("DEPRECATION")
    private fun scanQr() {
        startActivityForResult(Intent(this, QrScanActivity::class.java), REQ_QR_SCAN)
    }

    private fun openSettingsSheet() {
        val svc = bleService
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        // UPLINK-ANDROID (was AUDIT-7): the switch is shown only when this build carries a usable
        // HTTPS cloud origin (BuildConfig.UPLINK_BASE_URL -> UplinkConfig), and toggling it now really
        // turns HEAT `POST /crowd` + `GET /heatmap` on or off. No origin => no switch, because there
        // would be nothing honest to offer (same behaviour as before for such a build).
        if (HeatmapSyncSettings.ENABLED) {
            panel.addView(sectionLabel("Crowd data"))
            panel.addView(android.widget.Switch(this).apply {
                text = "Share crowd data"
                setTextColor(textColor)
                isChecked = svc?.isCrowdSharingEnabled() ?: UplinkOptIn.isCrowdSharingEnabled(this@MainActivity)
                setOnCheckedChangeListener { _, checked ->
                    val bound = svc
                    if (bound != null) bound.setCrowdSharingEnabled(checked)
                    else UplinkOptIn.setCrowdSharingEnabled(this@MainActivity, checked)
                }
            })
            panel.addView(TextView(this).apply {
                // Off by default; stays off in the background. Uploads the coarse level of your zone only.
                text = "Off by default. Sends a coarse crowd level for your zone (never your name, " +
                    "location or device IDs) while LinkUp is open."
                setTextColor(secondary)
                textSize = 12f
            })
            panel.addView(android.widget.Switch(this).apply {
                text = "Friend location over internet"
                setTextColor(textColor)
                isChecked = svc?.isNetLocationEnabled() ?: UplinkOptIn.isNetLocationEnabled(this@MainActivity)
                setOnCheckedChangeListener { _, checked ->
                    val bound = svc
                    if (bound != null) bound.setNetLocationEnabled(checked)
                    else UplinkOptIn.setNetLocationEnabled(this@MainActivity, checked)
                }
            })
            panel.addView(TextView(this).apply {
                // RADAR-3 §NET: the server is a blind mailbox; it never sees who or where.
                text = "Off by default. Lets friends outside Bluetooth range appear on the radar as " +
                    "encrypted blobs the server cannot read. Only while the app is open, and only " +
                    "when you share your position."
                setTextColor(secondary)
                textSize = 12f
            })
        }
        // DEVICE-API (LOW-6 §6): "Share my reports with organizers". Same shape as the crowd switch
        // above: offered only in a build that carries a usable HTTPS origin, OFF until the user says
        // yes, and it uploads only the report the user filed (category + this phone's own GPS fix +
        // the anonymous report key). No severity, no note, no photo, no name — the wire has no field
        // for them. Turning it off stops the sync and never deletes a queued report.
        if (svc?.isReportSharingOffered() ?: org.linkup.app.deviceapi.ReportSyncSettings.isOffered) {
            panel.addView(sectionLabel("Reports"))
            panel.addView(android.widget.Switch(this).apply {
                text = "Share my reports with organizers"
                setTextColor(textColor)
                isChecked = svc?.isReportSharingEnabled()
                    ?: org.linkup.app.deviceapi.ReportSyncSettings.isEnabled(this@MainActivity)
                setOnCheckedChangeListener { _, checked ->
                    val bound = svc
                    if (bound != null) bound.setReportSharingEnabled(checked)
                    else UplinkOptIn.setReportSyncEnabled(this@MainActivity, checked)
                }
            })
            panel.addView(TextView(this).apply {
                text = "Off by default. Sends the issue report you file (the category and your " +
                    "phone's position inside the venue) to organizers, so they can see it on the " +
                    "desk. Reports you file while offline are queued on this phone and sent when " +
                    "you are back online. Never your name or your chats."
                setTextColor(secondary)
                textSize = 12f
            })
        }
        // ANNOUNCE-SYNC-ANDROID: "Organizer announcements online". ON by default (unlike the switches
        // above) because it only governs *receiving*: a GET of rows that are already signed frames, each
        // refused unless the organizer key verifies it. Before this switch existed the fetch rode on
        // "Share my reports with organizers", so a default install never polled the feed at all.
        if (svc?.isAnnouncementsFetchOffered() ?: org.linkup.app.deviceapi.AnnouncementsSyncSettings.isOffered) {
            panel.addView(sectionLabel("Announcements"))
            panel.addView(android.widget.Switch(this).apply {
                text = "Organizer announcements online"
                setTextColor(textColor)
                isChecked = svc?.isAnnouncementsFetchEnabled()
                    ?: org.linkup.app.deviceapi.AnnouncementsSyncSettings.isEnabled(this@MainActivity)
                setOnCheckedChangeListener { _, checked ->
                    val bound = svc
                    if (bound != null) bound.setAnnouncementsFetchEnabled(checked)
                    else UplinkOptIn.setAnnouncementsFetchEnabled(this@MainActivity, checked)
                }
            })
            panel.addView(TextView(this).apply {
                text = "On by default. Pulls the organizer's announcements over the internet, so a " +
                    "supervisor alert reaches you even when nobody is in Bluetooth range. Every " +
                    "announcement is signature-checked against the organizer key this phone trusts, and " +
                    "one that arrives before that key is held (never shown) until the key arrives. " +
                    "Nothing about you is uploaded."
                setTextColor(secondary)
                textSize = 12f
            })
        }
        // FIELD-BUILD: the only way to tell one APK from another on the handset. `versionName`/`versionCode`
        // are the same in every build this project produces, so the stamp is what answers "is this the build
        // the lead just handed me?" — see `android/app/build.gradle.kts` BUILD_GIT_SHA / BUILD_STAMP_UTC.
        panel.addView(sectionLabel("Build"))
        panel.addView(TextView(this).apply {
            text = ReleaseWording.buildStampLine(
                versionName = BuildConfig.VERSION_NAME,
                versionCode = BuildConfig.VERSION_CODE,
                gitSha = BuildConfig.BUILD_GIT_SHA,
                builtUtc = BuildConfig.BUILD_STAMP_UTC,
            )
            setTextColor(secondary)
            textSize = 12f
        })
        panel.addView(sectionLabel("Connection & Permissions"))
        val statusCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
        }
        val btEnabled = isBluetoothAdapterEnabled()
        val btOn = svc?.isTransportRunning == true && btEnabled
        val btStatus = TextView(this).apply {
            text = when {
                !btEnabled -> ReleaseWording.BLUETOOTH_STATUS_OFF
                btOn -> ReleaseWording.BLUETOOTH_STATUS_ON
                else -> ReleaseWording.BLUETOOTH_STATUS_PAUSED
            }
            setTextColor(
                when {
                    !btEnabled -> red
                    btOn -> green
                    else -> orange
                }
            )
            textSize = 14f
        }
        val notifEnabled = (getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager)
            ?.areNotificationsEnabled() == true
        val notifStatus = TextView(this).apply {
            text = if (notifEnabled) "On" else "Off"
            setTextColor(if (notifEnabled) green else orange)
            textSize = 14f
        }
        statusCard.addView(kvRow("Bluetooth", btStatus, showDivider = true))
        statusCard.addView(kvRow("Notifications", notifStatus, showDivider = false))
        panel.addView(statusCard)

        panel.addView(pillButton("Open Bluetooth settings", primary = false) {
            startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(12) }
        })

        panel.addView(pillButton("Open notification settings", primary = false) {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
            startActivity(intent)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(8) }
        })

        panel.addView(TextView(this).apply {
            text = ReleaseWording.BLUETOOTH_RECOVERY_HINT
            setTextColor(secondary)
            textSize = 12f
            setPadding(dp(4), dp(10), dp(4), dp(8))
        })

        panel.addView(sectionLabel("Radar"))
        lateinit var sharePositionBtn: Button
        sharePositionBtn = pillButton(
            if (svc?.isLocationSharingEnabled() == true) {
                "Share My Position: ON"
            } else {
                "Share My Position: OFF"
            },
            primary = false,
        ) {
            val s = bleService ?: return@pillButton
            val next = !s.isLocationSharingEnabled()
            if (next) {
                enableLocationSharingWithPermission()
            } else {
                s.setLocationSharingEnabled(false)
            }
            renderState()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        sharePositionButton = sharePositionBtn
        panel.addView(sharePositionBtn)
        panel.addView(TextView(this).apply {
            text = "Share my position with friends nearby: while a paired friend is close " +
                "(Bluetooth range), your phones exchange encrypted positions so each of you sees " +
                "the other's direction on the radar. Never on the map, never stored, never sent to " +
                "anyone else."
            setTextColor(secondary)
            textSize = 12f
            setPadding(dp(4), dp(8), dp(4), dp(8))
        })

        panel.addView(sectionLabel("Messages"))
        panel.addView(pillButton("Delete all conversations", primary = false) {
            DestructiveConfirmDialog.showConfirm(
                context = this@MainActivity,
                themeResId = dialogTheme(),
                title = "Delete all conversations",
                message = "This deletes all local message histories from this phone only. Friends stay saved.",
                confirmLabel = "Delete all",
            ) { _ ->
                bleService?.deleteAllConversations()
                renderState()
                Toast.makeText(this@MainActivity, "All conversations deleted", Toast.LENGTH_SHORT).show()
            }
        }.apply {
            setTextColor(red)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        })

        // Debug-only Developer entry point (absent in release builds — compiled via src/release stub)
        if (DeveloperTools.IS_AVAILABLE) {
            panel.addView(sectionLabel("Developer"))
            panel.addView(pillButton("Open Developer Tools", primary = false) {
                DeveloperTools.openDeveloperScreen(this@MainActivity, bleService) { renderState() }
            }.apply {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                )
            })
        }

        // Offline Notifications & Background Battery Optimization (LOW-9)
        panel.addView(sectionLabel("Notifications & Background"))
        val notifRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(8) }
        }
        lateinit var hidePreviewBtn: Button
        hidePreviewBtn = pillButton(
            if (svc?.isHideNotificationPreview() == true) "Hide Previews: ON" else "Hide Previews: OFF",
            primary = false,
        ) {
            val s = bleService ?: return@pillButton
            val next = !s.isHideNotificationPreview()
            s.setHideNotificationPreview(next)
            hidePreviewBtn.text = if (next) "Hide Previews: ON" else "Hide Previews: OFF"
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        }
        lateinit var muteNotifBtn: Button
        muteNotifBtn = pillButton(
            if (svc?.isNotificationsMuted() == true) "Mute Alerts: ON" else "Mute Alerts: OFF",
            primary = false,
        ) {
            val s = bleService ?: return@pillButton
            val next = !s.isNotificationsMuted()
            s.setNotificationsMuted(next)
            muteNotifBtn.text = if (next) "Mute Alerts: ON" else "Mute Alerts: OFF"
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        notifRow.addView(hidePreviewBtn)
        notifRow.addView(muteNotifBtn)
        panel.addView(notifRow)

        panel.addView(pillButton("Disable Battery Optimization", primary = false) {
            openBatteryOptimizationSettings()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(4) }
        })
        panel.addView(TextView(this).apply {
            text = "Samsung/Android may sleep background apps; set LinkUp battery to Unrestricted so messages arrive when closed."
            setTextColor(secondary)
            textSize = 11f
            setPadding(dp(4), 0, dp(4), dp(12))
        })

        showSheet(ReleaseWording.SETTINGS_TITLE, panel)
    }

    private fun friendAvatarView(displayName: String): TextView {
        val initial = displayName.trim().firstOrNull()?.uppercaseChar()?.toString() ?: "?"
        return TextView(this).apply {
            text = initial
            setTextColor(violet)
            textSize = 15f
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
            background = LinkUpTheme.friendAvatar(this@MainActivity)
            layoutParams = LinearLayout.LayoutParams(dp(38), dp(38)).apply {
                marginEnd = dp(12)
            }
        }
    }

    private fun buildPairAndKeysSheet(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL

        addView(sectionLabel(ReleaseWording.MY_CODE_SECTION))
        val qrCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = LinkUpTheme.featuredVioletCard(this@MainActivity)
            setPadding(dp(16), dp(16), dp(16), dp(16))
        }
        // QR-PAIR-FIX: a v=2 code is ~53 modules; at 210 dp (190 dp of code) the iPhone had to come very close.
        // As large as the sheet allows, capped at 280 dp.
        val qrSide = qrPlateSidePx()
        qrImageView = ImageView(this@MainActivity).apply {
            background = LinkUpTheme.qrFrame(this@MainActivity)
            setPadding(dp(10), dp(10), dp(10), dp(10))
            layoutParams = LinearLayout.LayoutParams(qrSide, qrSide).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = dp(10)
            }
        }
        qrCard.addView(qrImageView)

        qrUriView = TextView(this@MainActivity).apply {
            textSize = 11f
            typeface = Typeface.MONOSPACE
            setTextIsSelectable(true)
            setTextColor(secondary)
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(10))
            visibility = if (DeveloperTools.IS_AVAILABLE) View.VISIBLE else View.GONE
        }
        qrCard.addView(qrUriView)
        qrCard.addView(pillButton(ReleaseWording.COPY_INVITE_LINK, primary = false) {
            val uri = bleService?.ownPairQrUri() ?: return@pillButton
            getSystemService(ClipboardManager::class.java)
                .setPrimaryClip(ClipData.newPlainText("LinkUp invite link", uri))
            lastQrStatus = ReleaseWording.INVITE_LINK_COPIED
            lastQrStatusIsError = false
            renderState()
        })
        addView(qrCard)

        addView(sectionLabel(ReleaseWording.MY_DISPLAY_NAME))
        val nameRow = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(10), dp(4), dp(10), dp(4))
        }
        displayNameInput = EditText(this@MainActivity).apply {
            hint = "Display name"
            setHintTextColor(secondary)
            setTextColor(textColor)
            background = null
            setPadding(dp(6), dp(10), dp(6), dp(10))
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val saveNameBtn = Button(this@MainActivity).apply {
            text = "Save"
            isAllCaps = false
            setTextColor(accent)
            background = rounded(Color.TRANSPARENT, 10)
            stateListAnimator = null
            setOnClickListener {
                val raw = displayNameInput.text.toString()
                val res = bleService?.updateDisplayName(raw)
                    ?: LocalIdentityStore(this@MainActivity).updateDisplayNameValidated(raw)
                when (res) {
                    is UsernameValidationResult.Valid -> {
                        displayNameInput.setText(res.value)
                        displayNameInput.setSelection(res.value.length)
                        lastQrStatus = "Updated display name to ${res.value}."
                        lastQrStatusIsError = false
                    }
                    is UsernameValidationResult.Invalid -> {
                        lastQrStatus = res.error.message
                        lastQrStatusIsError = true
                    }
                }
                renderState()
            }
        }
        nameRow.addView(displayNameInput)
        nameRow.addView(saveNameBtn)
        addView(nameRow)
        addView(TextView(this@MainActivity).apply {
            text = ReleaseWording.DISPLAY_NAME_SYNC_NOTE
            setTextColor(secondary)
            textSize = 11.5f
            setPadding(dp(4), dp(6), dp(4), dp(2))
        })

        addView(sectionLabel(ReleaseWording.IMPORT_LINK_SECTION))
        val importCard = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(12), dp(12), dp(12), dp(12))
        }
        importCard.addView(pillButton("Scan QR Code with Camera", primary = false) { scanQr() }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        })
        pairInput = styledEditText(ReleaseWording.PASTE_INVITE_HINT, bgColor = canvasColor)
        importCard.addView(pairInput)

        val importBtns = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(4) }
        }
        importBtns.addView(pillButton(ReleaseWording.PASTE_LINK, primary = false) {
            val clip = getSystemService(ClipboardManager::class.java)
                ?.primaryClip?.getItemAt(0)?.coerceToText(this@MainActivity)?.toString()?.trim()
            if (!clip.isNullOrEmpty()) {
                pairInput.setText(clip)
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        })
        importBtns.addView(pillButton(ReleaseWording.IMPORT_LINK, primary = true) {
            val uri = pairInput.text.toString().trim()
            if (uri.isNotEmpty()) {
                val res = bleService?.importQrUri(uri)
                    ?: QrImportOutcome(ReleaseWording.SERVICE_NOT_READY_ERROR, isError = true)
                applyQrImportOutcome(res)
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        importCard.addView(importBtns)
        addView(importCard)

        qrStatusView = TextView(this@MainActivity).apply {
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            setPadding(dp(4), dp(8), dp(4), 0)
            visibility = View.GONE
        }
        addView(qrStatusView)
    }

    private fun kvRow(label: String, valueView: TextView, showDivider: Boolean): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val row = LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(16), dp(12), dp(16), dp(12))
            }
            row.addView(TextView(this@MainActivity).apply {
                text = label
                setTextColor(textColor)
                textSize = 14f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
            row.addView(valueView)
            addView(row)
            if (showDivider) {
                addView(View(this@MainActivity).apply {
                    setBackgroundColor(dividerColor)
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        dp(1),
                    ).apply { marginStart = dp(16) }
                })
            }
        }

    /** Icon-only toolbar capsule; each item is (drawableRes to contentDescription) to onClick. */
    private fun toolbarIconPill(vararg items: Pair<Pair<Int, String>, () -> Unit>): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = LinkUpTheme.glassPill(this@MainActivity)
            setPadding(dp(4), dp(2), dp(4), dp(2))
            for ((iconAndLabel, onClick) in items) {
                val (iconRes, label) = iconAndLabel
                addView(ImageView(this@MainActivity).apply {
                    setImageResource(iconRes)
                    setColorFilter(accent)
                    contentDescription = label
                    scaleType = ImageView.ScaleType.CENTER
                    isClickable = true
                    isFocusable = true
                    layoutParams = LinearLayout.LayoutParams(dp(42), dp(36))
                    setOnClickListener { onClick() }
                })
            }
        }

    private fun pillButton(
        label: String,
        primary: Boolean,
        customBg: Int? = null,
        onClick: () -> Unit,
    ): Button = Button(this).apply {
        text = label
        isAllCaps = false
        textSize = 14f
        setTypeface(null, Typeface.BOLD)
        val bg = customBg ?: if (primary) accent else elevatedSurface
        val fg = when {
            customBg != null -> LinkUpTheme.textPrimary
            primary -> LinkUpTheme.onAccent
            else -> accent
        }
        background = LinkUpTheme.pill(this@MainActivity, bg, if (primary || customBg != null) null else LinkUpTheme.glassBorder)
        setTextColor(fg)
        stateListAnimator = null
        minHeight = dp(42)
        minimumHeight = dp(42)
        setPadding(dp(16), dp(8), dp(16), dp(8))
        setOnClickListener { onClick() }
    }

    private fun sectionLabel(title: String): TextView = TextView(this).apply {
        text = title
        setTextColor(secondary)
        textSize = LinkUpTheme.SECTION_SP
        LinkUpTheme.styleHeading(this)
        setPadding(dp(4), dp(14), dp(4), dp(6))
    }

    private fun styledEditText(hint: String, bgColor: Int = surface): EditText = EditText(this).apply {
        this.hint = hint
        setHintTextColor(secondary)
        setTextColor(textColor)
        textSize = 14f
        background = rounded(bgColor, 12, dividerColor)
        setPadding(dp(12), dp(10), dp(12), dp(10))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = dp(8) }
    }

    companion object {
        private const val REQ_BLE_PERMS = 101
        private const val REQ_QR_SCAN = 102
        /** QR-PAIR-FIX: window brightness while the own pairing code is on screen. */
        private const val QR_SHEET_BRIGHTNESS = 1f
        private const val REQ_NOTIF_PERM = 103
        private const val REQ_RADAR_LOCATION = 104
        /** FIELD-PERMISSION-AUDIT: one specific capability re-asked from the compact warning. */
        private const val REQ_FIELD_PERMS = 105
        private const val NOTIF_PREFS_NAME = "linkup_notification_prefs"
        private const val KEY_NOTIF_PROMPTED_ONCE = "notif_prompted_once"
        private const val KEY_BLE_PROMPTED_ONCE = "ble_prompted_once"
        /** P1 11a6cd45: the user chose "Not now" or denied the mesh permission (Limited Read-Only Mode). */
        private const val KEY_LIMITED_MODE = "limited_mode_chosen"
        const val EXTRA_OPEN_ANNOUNCEMENTS = "org.linkup.app.OPEN_ANNOUNCEMENTS"
        const val EXTRA_OPEN_CONVERSATION_PEER_HEX = "org.linkup.app.EXTRA_OPEN_CONVERSATION_PEER_HEX"
        const val EXTRA_OPEN_CONVERSATION_NAME = "org.linkup.app.EXTRA_OPEN_CONVERSATION_NAME"
    }
}

/**
 * Registers for [BluetoothAdapter.ACTION_STATE_CHANGED] with [Context.RECEIVER_NOT_EXPORTED] on
 * Android 13+ (protected system broadcasts are still delivered while blocking 3rd-party spoofing).
 */
internal object BluetoothStateReceiverCompat {
    fun register(
        context: Context,
        receiver: BroadcastReceiver,
        sdkInt: Int = Build.VERSION.SDK_INT,
    ) {
        val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
        if (sdkInt >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
    }

    fun extractAdapterState(intent: Intent?): Int? {
        if (intent?.action != BluetoothAdapter.ACTION_STATE_CHANGED) return null
        return intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
    }
}
