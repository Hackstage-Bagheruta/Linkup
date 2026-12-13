import Foundation

// FIELD-AUDIT (feat/field-permission-audit).
//
// WHY THIS FILE EXISTS. The UWB "turn a corner and stop" field test produced no usable result, and one of the
// three plausible causes is that Motion & Fitness was never granted. In that state `OwnVelocitySource` gets no
// CMDeviceMotion and no CMPedometer samples, so `OwnVelocityEstimator` has no input and own velocity is a
// CONSTANT ZERO — and the estimator, the range-rate solver and the Find arrow all behave exactly as they do when
// you are standing still. The phone installs, launches and looks healthy while the feature is silently inert.
//
// That is the bug class this file removes: **a required capability that the app never names.** Everything here is
// pure — no CoreBluetooth, CoreMotion, CoreLocation, AVFoundation or UIKit import — so the whole matrix
// (capability × status → banner, reason, action, copy) runs on Linux, and the one file that does talk to the OS
// (`FieldReadinessProbe.swift`) is a thin adapter over this model.
//
// The model has three consumers, and they must never disagree:
//   1. `FieldReadinessBannerView` — the compact banner at the top of Radar and Find (never blocking, never
//      permanently dismissable).
//   2. `FieldReadinessView` — the DEBUG "Field readiness" panel next to the Developer screen: every capability
//      with its live status, the two UWB flags with their EFFECTIVE values and where those values came from, and
//      the live own-velocity line ("1.24 m/s · samples arriving" vs "0.00 m/s · no samples").
//   3. `FieldReadinessTests` — the copy is asserted string-for-string, because here the copy IS the feature.

// MARK: - Vocabulary

/// The capabilities this audit cares about, in **banner priority order**.
///
/// Motion & Fitness is first on purpose: it is the one that just cost a field test, and it is the only one whose
/// absence leaves no trace anywhere else in the app (Bluetooth missing kills discovery loudly, Location missing
/// leaves an empty map, Camera missing leaves a QR screen that says so).
public enum FieldCapability: String, CaseIterable, Equatable, Sendable {
    /// Motion & Fitness — own-velocity (step detection + pace), PDR and heading fusion.
    case motionFitness
    /// Bluetooth — permission AND the radio actually being on.
    case bluetooth
    /// Location — when-in-use AND precise. `precise == false` is a distinct, honest state, not a failure.
    case location
    /// Camera — QR pairing only.
    case camera
    /// Notifications — announcements and messages arrive, but silently.
    case notifications

    /// The name used in copy. Never the API name.
    public var displayName: String {
        switch self {
        case .motionFitness: return "Motion & Fitness"
        case .bluetooth: return "Bluetooth"
        case .location: return "Location"
        case .camera: return "Camera"
        case .notifications: return "Notifications"
        }
    }

    /// `required` means the radar/Find/UWB loop is inert or wrong without it, and therefore a missing answer
    /// raises the banner. `supporting` means a distinct feature degrades (with a documented fallback), so the
    /// problem is listed in the Field readiness panel but never takes over the top of the radar.
    public enum Requirement: String, Equatable, Sendable {
        case required
        case supporting
    }

    public var requirement: Requirement {
        switch self {
        case .motionFitness, .bluetooth, .location:
            return .required
        case .camera, .notifications:
            return .supporting
        }
    }
}

/// The OS's answer for one permission.
///
/// `notDetermined` and `denied` are deliberately different states, not two spellings of "missing": iOS can still
/// show the system prompt in `notDetermined`, and **only Settings** can undo `denied`. The action follows the
/// state, so the two never share copy.
public enum FieldPermissionStatus: String, CaseIterable, Equatable, Sendable {
    /// Never asked. The system prompt is still available.
    case notDetermined
    /// The feature works.
    case granted
    /// The user said no. Only Settings can undo it.
    case denied
    /// Screen Time / MDM / no hardware. Nothing in the app, and nothing in Settings, can change it.
    case restricted
}

/// CoreBluetooth's radio state, once permission is granted. Permission first, radio second — a denied permission
/// makes the radio state meaningless, and the model reports only the permission in that case.
public enum FieldBluetoothRadio: String, CaseIterable, Equatable, Sendable {
    case on
    /// `CBManagerState.poweredOff`: iOS reports this only when the app is allowed to use the radio.
    case off
    /// `.unknown` / `.resetting` / manager not started yet. Not an answer, so not a warning.
    case notReporting
}

/// `CLAccuracyAuthorization`. `reduced` is the "precise location off" state: the radar still works, it is just
/// coarse. It must warn without ever claiming the feature failed.
public enum FieldLocationAccuracy: String, CaseIterable, Equatable, Sendable {
    case full
    case reduced
}

/// One full observation of the phone's capabilities — the only input the model needs.
///
/// Produced on a device by `SystemFieldReadinessProbe` (the sole SDK-touching file) and in tests by a scripted
/// stub, so `FieldReadiness.evaluate` is exercised on the real model rather than on a copy of it.
public struct FieldReadinessObservation: Equatable, Sendable {
    public var motion: FieldPermissionStatus
    public var bluetoothPermission: FieldPermissionStatus
    public var bluetoothRadio: FieldBluetoothRadio
    public var location: FieldPermissionStatus
    public var locationAccuracy: FieldLocationAccuracy
    public var camera: FieldPermissionStatus
    public var notifications: FieldPermissionStatus

    public init(
        motion: FieldPermissionStatus = .notDetermined,
        bluetoothPermission: FieldPermissionStatus = .notDetermined,
        bluetoothRadio: FieldBluetoothRadio = .notReporting,
        location: FieldPermissionStatus = .notDetermined,
        locationAccuracy: FieldLocationAccuracy = .full,
        camera: FieldPermissionStatus = .notDetermined,
        notifications: FieldPermissionStatus = .notDetermined
    ) {
        self.motion = motion
        self.bluetoothPermission = bluetoothPermission
        self.bluetoothRadio = bluetoothRadio
        self.location = location
        self.locationAccuracy = locationAccuracy
        self.camera = camera
        self.notifications = notifications
    }

    /// Everything granted, precise and powered: the only observation for which no banner exists.
    public static let allGranted = FieldReadinessObservation(
        motion: .granted,
        bluetoothPermission: .granted,
        bluetoothRadio: .on,
        location: .granted,
        locationAccuracy: .full,
        camera: .granted,
        notifications: .granted
    )

    /// The answer for one capability, ignoring modifiers (radio, accuracy).
    public func status(for capability: FieldCapability) -> FieldPermissionStatus {
        switch capability {
        case .motionFitness: return motion
        case .bluetooth: return bluetoothPermission
        case .location: return location
        case .camera: return camera
        case .notifications: return notifications
        }
    }
}

// MARK: - Severity

/// How bad a capability's state is. `Comparable` so "overall" is just the maximum.
public enum FieldReadinessSeverity: Int, Comparable, Equatable, Sendable {
    /// Nothing to say.
    case ok = 0
    /// The feature works, but worse than it should (precise location off, notifications silent). Warn, never
    /// claim a failure.
    case degraded = 1
    /// The feature does not work at all.
    case blocked = 2

    public static func < (lhs: FieldReadinessSeverity, rhs: FieldReadinessSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Action

/// The ONE thing the user can do about a problem.
///
/// `ask` and `openSettings` are never interchangeable: `ask` triggers the system prompt (only possible in
/// `notDetermined`), `openSettings` sends the user to iOS Settings (the only route out of `denied`). `none` is the
/// `restricted` case, where no Settings toggle exists — copy there never promises a fix.
public enum FieldReadinessAction: Equatable, Sendable {
    /// Show the system prompt for this capability now.
    case ask(FieldCapability)
    /// Send the user to this capability's page in iOS Settings.
    case openSettings(FieldCapability)
    /// Nothing actionable: a device restriction, or a transient state that resolves itself.
    case none

    public var capability: FieldCapability? {
        switch self {
        case .ask(let capability), .openSettings(let capability): return capability
        case .none: return nil
        }
    }

    public var isActionable: Bool { self != .none }
}

// MARK: - Problem

/// One capability that is missing or degraded, with the copy that names it.
///
/// `headline` is the compact banner line ("Motion & Fitness is off"). `detail` is the panel/inline explanation.
/// `actionTitle` is the button label ("Enable Motion & Fitness in Settings") and is `nil` exactly when there is
/// no action, so the UI cannot render a dead button.
public struct FieldReadinessProblem: Equatable, Sendable {
    public let capability: FieldCapability
    public let severity: FieldReadinessSeverity
    public let headline: String
    public let detail: String
    public let action: FieldReadinessAction
    public let actionTitle: String?
    /// A state that reports itself and resolves without the user: CoreBluetooth before it has answered. Reported
    /// in the panel, but it must not raise the banner, or every cold launch would flash a false warning.
    public let isTransient: Bool

    public init(
        capability: FieldCapability,
        severity: FieldReadinessSeverity,
        headline: String,
        detail: String,
        action: FieldReadinessAction,
        actionTitle: String?,
        isTransient: Bool = false
    ) {
        self.capability = capability
        self.severity = severity
        self.headline = headline
        self.detail = detail
        self.action = action
        self.actionTitle = actionTitle
        self.isTransient = isTransient
    }

    /// Whether this problem takes over the compact banner at the top of Radar and Find.
    public var raisesBanner: Bool {
        capability.requirement == .required && severity != .ok && !isTransient
    }

    /// Spoken by VoiceOver in place of the two visual lines. The action is part of the sentence, because the
    /// action is the point.
    public var accessibilityLabel: String {
        guard let actionTitle else { return headline }
        return "\(headline). \(actionTitle)."
    }
}

// MARK: - Banner

/// The one compact banner the radar and Find show. Never blocking, never permanently dismissable, and `nil`
/// whenever nothing required is wrong — which is also how it clears by itself once the capability appears.
public struct FieldReadinessBanner: Equatable, Sendable {
    /// The problem being named — the highest-priority required one.
    public let problem: FieldReadinessProblem
    /// How many OTHER problems exist (required and supporting), for the "and 2 more" tail.
    public let otherProblemCount: Int

    public init(problem: FieldReadinessProblem, otherProblemCount: Int) {
        self.problem = problem
        self.otherProblemCount = otherProblemCount
    }

    public var headline: String { problem.headline }
    public var actionTitle: String? { problem.actionTitle }
    public var action: FieldReadinessAction { problem.action }
    /// Amber (degraded) vs coral (blocked) so a coarse fix never looks like a dead feature.
    public var isWarningOnly: Bool { problem.severity == .degraded }
    public var capability: FieldCapability { problem.capability }

    /// "and 2 more" / "and 1 more" / nil when this is the only problem.
    public var otherSummary: String? {
        guard otherProblemCount > 0 else { return nil }
        return otherProblemCount == 1 ? "and 1 more" : "and \(otherProblemCount) more"
    }

    public var accessibilityLabel: String {
        let base = problem.accessibilityLabel
        guard let otherSummary else { return base }
        return "\(base) \(otherSummary)."
    }
}

// MARK: - Report

/// The audit's verdict: one overall severity, the ordered problem list, and the banner (or nil).
public struct FieldReadinessReport: Equatable, Sendable {
    public let observation: FieldReadinessObservation
    public let problems: [FieldReadinessProblem]
    public let overall: FieldReadinessSeverity
    public let banner: FieldReadinessBanner?

    public init(
        observation: FieldReadinessObservation,
        problems: [FieldReadinessProblem],
        overall: FieldReadinessSeverity,
        banner: FieldReadinessBanner?
    ) {
        self.observation = observation
        self.problems = problems
        self.overall = overall
        self.banner = banner
    }

    public var isReady: Bool { overall == .ok }

    public func problem(for capability: FieldCapability) -> FieldReadinessProblem? {
        problems.first { $0.capability == capability }
    }

    /// Panel header wording for the overall verdict.
    public var overallLabel: String {
        switch overall {
        case .ok: return "Ready"
        case .degraded: return "Degraded"
        case .blocked: return "Not ready"
        }
    }

    /// One line for the panel header: what the overall verdict means for the field test.
    public var overallDetail: String {
        switch overall {
        case .ok:
            return "Every capability the radar, Find and the UWB test need is granted."
        case .degraded:
            return "Everything works, but at least one capability is doing less than it should."
        case .blocked:
            return "At least one required capability is missing, so part of the test cannot produce a result."
        }
    }
}

// MARK: - Copy (the feature)

/// Every user-visible string of this feature, in one place, keyed by (capability, status).
///
/// The copy follows the same rules the P1 permission audit set for the rest of the app (`PermissionCopy`):
/// name the benefit, never the API; never promise Settings can lift a restriction; never claim LinkUp can switch
/// Bluetooth on by itself; and never call a degraded state a failure. What it adds is the part that was missing:
/// **say which capability is missing, and what it costs the measurement.**
public enum FieldReadinessCopy {

    // MARK: Banner / panel chrome

    /// Accessibility identifier of the compact banner, so a UI test can find it on Radar and Find.
    public static let bannerIdentifier = "field.readinessBanner"
    /// Accessibility identifier of the DEBUG panel's refresh button.
    public static let refreshIdentifier = "field.readinessRefresh"
    public static let refreshTitle = "Refresh"
    public static let panelTitle = "Field readiness"
    public static let panelFooter = "Re-reads every capability and the own-velocity line. Nothing here is cached: a permission changed in Settings shows up on the next Refresh, or as soon as the app comes back to the foreground."

    // MARK: Per-capability status labels (the panel's live status column)

    /// The status column: short, jargon-free, and honest about the two "granted but degraded" states.
    public static func statusLabel(for capability: FieldCapability, observation: FieldReadinessObservation) -> String {
        switch capability {
        case .bluetooth:
            switch observation.bluetoothPermission {
            case .granted:
                switch observation.bluetoothRadio {
                case .on: return "On"
                case .off: return "Radio off"
                case .notReporting: return "Starting"
                }
            case .notDetermined: return "Not asked"
            case .denied: return "Denied"
            case .restricted: return "Blocked"
            }
        case .location:
            switch observation.location {
            case .granted:
                return observation.locationAccuracy == .full ? "Precise" : "Approximate"
            case .notDetermined: return "Not asked"
            case .denied: return "Denied"
            case .restricted: return "Blocked"
            }
        default:
            switch observation.status(for: capability) {
            case .granted: return "On"
            case .notDetermined: return "Not asked"
            case .denied: return "Denied"
            case .restricted: return "Blocked"
            }
        }
    }

    // MARK: The problem table

    /// The documented problem for one capability, or `nil` when it is fine.
    public static func problem(
        for capability: FieldCapability,
        observation: FieldReadinessObservation
    ) -> FieldReadinessProblem? {
        switch capability {
        case .motionFitness: return motionProblem(observation.motion)
        case .bluetooth: return bluetoothProblem(observation)
        case .location: return locationProblem(observation)
        case .camera: return cameraProblem(observation.camera)
        case .notifications: return notificationsProblem(observation.notifications)
        }
    }

    /// Motion & Fitness. The capability that just cost a field test: without it own velocity is a constant zero
    /// and the estimator has nothing to solve with, so the copy names that consequence, not the API.
    static func motionProblem(_ status: FieldPermissionStatus) -> FieldReadinessProblem? {
        switch status {
        case .granted:
            return nil
        case .notDetermined:
            return FieldReadinessProblem(
                capability: .motionFitness,
                severity: .blocked,
                headline: "Motion & Fitness has not been asked",
                detail: "Your own walking speed is a constant 0 m/s until this is allowed, so the UWB direction solver has nothing to solve with.",
                action: .ask(.motionFitness),
                actionTitle: "Allow Motion & Fitness"
            )
        case .denied:
            return FieldReadinessProblem(
                capability: .motionFitness,
                severity: .blocked,
                headline: "Motion & Fitness is off",
                detail: "Your own walking speed is a constant 0 m/s, so the UWB direction solver has nothing to solve with. iOS only allows this again in Settings.",
                action: .openSettings(.motionFitness),
                actionTitle: "Enable Motion & Fitness in Settings"
            )
        case .restricted:
            return FieldReadinessProblem(
                capability: .motionFitness,
                severity: .blocked,
                headline: "Motion & Fitness is blocked on this phone",
                detail: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks it. Nothing in the app or in Settings can change this, so the UWB test cannot produce a direction here.",
                action: .none,
                actionTitle: nil
            )
        }
    }

    /// Bluetooth: permission first, radio second.
    static func bluetoothProblem(_ observation: FieldReadinessObservation) -> FieldReadinessProblem? {
        switch observation.bluetoothPermission {
        case .granted:
            switch observation.bluetoothRadio {
            case .on:
                return nil
            case .off:
                return FieldReadinessProblem(
                    capability: .bluetooth,
                    severity: .blocked,
                    headline: "Bluetooth is off",
                    detail: "The radio is switched off, so no nearby phone can be found, messaged or ranged. LinkUp cannot switch it on for you.",
                    action: .openSettings(.bluetooth),
                    actionTitle: "Turn on Bluetooth in Settings"
                )
            case .notReporting:
                return FieldReadinessProblem(
                    capability: .bluetooth,
                    severity: .degraded,
                    headline: "Bluetooth is starting",
                    detail: "iOS has not reported the radio yet. This clears by itself.",
                    action: .none,
                    actionTitle: nil,
                    isTransient: true
                )
            }
        case .notDetermined:
            return FieldReadinessProblem(
                capability: .bluetooth,
                severity: .degraded,
                headline: "Bluetooth has not started",
                detail: "Until it is allowed, no nearby phone can be found, messaged or ranged. The prompt can still be shown.",
                action: .ask(.bluetooth),
                actionTitle: "Allow Bluetooth",
                // CoreBluetooth reports `.unknown` while it initialises, and the app only creates it after the
                // user asks: no false warning at launch, but the row and its action stay in the panel.
                isTransient: true
            )
        case .denied:
            return FieldReadinessProblem(
                capability: .bluetooth,
                severity: .blocked,
                headline: "Bluetooth permission is off",
                detail: "Finding friends, nearby messages and UWB ranges all need it. Only Settings can re-allow it.",
                action: .openSettings(.bluetooth),
                actionTitle: "Enable Bluetooth in Settings"
            )
        case .restricted:
            return FieldReadinessProblem(
                capability: .bluetooth,
                severity: .blocked,
                headline: "Bluetooth is blocked on this phone",
                detail: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks it. Nothing in the app or in Settings can change this.",
                action: .none,
                actionTitle: nil
            )
        }
    }

    /// Location: when-in-use AND precise. `reduced` is degraded and says so without ever claiming a failure.
    static func locationProblem(_ observation: FieldReadinessObservation) -> FieldReadinessProblem? {
        switch observation.location {
        case .granted:
            switch observation.locationAccuracy {
            case .full:
                return nil
            case .reduced:
                return FieldReadinessProblem(
                    capability: .location,
                    severity: .degraded,
                    headline: "Location is approximate",
                    detail: "Precise Location is off for LinkUp, so your dot and every distance on the radar are coarse. Location still works; it is only less exact.",
                    action: .openSettings(.location),
                    actionTitle: "Turn on Precise Location in Settings"
                )
            }
        case .notDetermined:
            return FieldReadinessProblem(
                capability: .location,
                severity: .blocked,
                headline: "Location has not been asked",
                detail: "The radar needs your own position to place you on the map and to fuse a direction. The prompt can still be shown.",
                action: .ask(.location),
                actionTitle: "Allow Location"
            )
        case .denied:
            return FieldReadinessProblem(
                capability: .location,
                severity: .blocked,
                headline: "Location is off for LinkUp",
                detail: "The radar cannot place you on the map or fuse a direction without it. Only Settings can re-allow it.",
                action: .openSettings(.location),
                actionTitle: "Enable Location in Settings"
            )
        case .restricted:
            return FieldReadinessProblem(
                capability: .location,
                severity: .blocked,
                headline: "Location is blocked on this phone",
                detail: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks it. Nothing in the app or in Settings can change this.",
                action: .none,
                actionTitle: nil
            )
        }
    }

    /// Camera: QR pairing only, and there is always a fallback, so this is never `blocked`.
    static func cameraProblem(_ status: FieldPermissionStatus) -> FieldReadinessProblem? {
        switch status {
        case .granted:
            return nil
        case .notDetermined:
            return FieldReadinessProblem(
                capability: .camera,
                severity: .degraded,
                headline: "Camera has not been asked",
                detail: "Scanning a friend's code or an organizer key needs it. You can paste an invite link instead.",
                action: .ask(.camera),
                actionTitle: "Allow Camera"
            )
        case .denied:
            return FieldReadinessProblem(
                capability: .camera,
                severity: .degraded,
                headline: "Camera is off for LinkUp",
                detail: "Scanning a code is unavailable. You can still pair by pasting an invite link, or show your own QR for a friend to scan.",
                action: .openSettings(.camera),
                actionTitle: "Enable Camera in Settings"
            )
        case .restricted:
            return FieldReadinessProblem(
                capability: .camera,
                severity: .degraded,
                headline: "Camera is blocked on this phone",
                detail: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks it. Nothing in the app can change this, so scanning is unavailable; pairing by invite link still works.",
                action: .none,
                actionTitle: nil
            )
        }
    }

    /// Notifications: announcements arrive either way, so this is degraded, never `blocked`.
    static func notificationsProblem(_ status: FieldPermissionStatus) -> FieldReadinessProblem? {
        switch status {
        case .granted:
            return nil
        case .notDetermined:
            return FieldReadinessProblem(
                capability: .notifications,
                severity: .degraded,
                headline: "Notifications have not been asked",
                detail: "Announcements and messages arrive in the app but stay silent. The prompt can still be shown.",
                action: .ask(.notifications),
                actionTitle: "Turn on alerts"
            )
        case .denied:
            return FieldReadinessProblem(
                capability: .notifications,
                severity: .degraded,
                headline: "Notifications are off",
                detail: "Announcements and messages still arrive in the app, with unread badges, but silently.",
                action: .openSettings(.notifications),
                actionTitle: "Enable Notifications in Settings"
            )
        case .restricted:
            return FieldReadinessProblem(
                capability: .notifications,
                severity: .degraded,
                headline: "Notifications are blocked on this phone",
                detail: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks them. Nothing in the app can change this, so alerts stay silent; messages still arrive in the app.",
                action: .none,
                actionTitle: nil
            )
        }
    }

    // MARK: The banner

    /// The single compact banner for Radar and Find: the highest-priority required problem (Motion & Fitness
    /// outranks Bluetooth outranks Location — see `FieldCapability.allCases`), or `nil`.
    public static func banner(for problems: [FieldReadinessProblem]) -> FieldReadinessBanner? {
        let ordered = FieldCapability.allCases.compactMap { capability in
            problems.first { $0.capability == capability }
        }
        guard let primary = ordered.first(where: \.raisesBanner) else { return nil }
        return FieldReadinessBanner(problem: primary, otherProblemCount: problems.count - 1)
    }
}

// MARK: - The model

public enum FieldReadiness {
    /// Evaluate one observation. Pure: same observation in, same report out — no clock, no I/O, no OS call.
    ///
    /// `overall` is the worst severity across ALL capabilities (a silent-notifications phone is not "ready"),
    /// while `banner` is driven only by the `required` ones, so a supporting capability can never take over the
    /// top of the radar.
    public static func evaluate(_ observation: FieldReadinessObservation) -> FieldReadinessReport {
        let problems = FieldCapability.allCases.compactMap {
            FieldReadinessCopy.problem(for: $0, observation: observation)
        }
        let overall = problems.reduce(FieldReadinessSeverity.ok) { max($0, $1.severity) }
        return FieldReadinessReport(
            observation: observation,
            problems: problems,
            overall: overall,
            banner: FieldReadinessCopy.banner(for: problems)
        )
    }
}

// MARK: - The seam

/// The one thing the model needs from the OS: a fresh observation.
///
/// Everything else here is pure, so the layer that imports CoreMotion/CoreLocation/AVFoundation/CoreBluetooth is
/// exactly one implementation of this protocol (`SystemFieldReadinessProbe`), and the tests drive the model
/// through a scripted stub instead of weakening it.
public protocol FieldReadinessProbing {
    /// Read every capability now. Must never prompt and must never cache: a "Refresh" is a real re-read.
    func observe() -> FieldReadinessObservation
}

/// A re-observing session: the report is recomputed from the probe on every `refresh()`.
///
/// There is deliberately no stored status anywhere in this type. A permission changed in Settings while LinkUp
/// was backgrounded must show up on the next refresh, not on the next launch — a cached answer is exactly the
/// failure mode this feature exists to remove.
public struct FieldReadinessSession {
    private let probe: FieldReadinessProbing
    public private(set) var report: FieldReadinessReport
    /// How many times the OS has actually been re-read. Diagnostics only, and it makes "refresh re-observes"
    /// assertable instead of merely claimed.
    public private(set) var observationCount: Int

    public init(probe: FieldReadinessProbing) {
        self.probe = probe
        self.report = FieldReadiness.evaluate(probe.observe())
        self.observationCount = 1
    }

    @discardableResult
    public mutating func refresh() -> FieldReadinessReport {
        report = FieldReadiness.evaluate(probe.observe())
        observationCount += 1
        return report
    }
}

// MARK: - UWB flags (the panel's third row group)

/// The EFFECTIVE value of one field-test flag, and — the part that was guesswork — whether that value came from a
/// person setting it or from the build's default.
///
/// `unsetDefaultIsDebugOnly` is what makes "came from the DEBUG default" distinguishable from "shipped default":
/// both are "key is unset", but only one of them is a field-test convenience that Release does not have.
public struct FieldFlagAudit: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        /// The key holds an explicit value: someone (a launch argument or a settings toggle) set it.
        case setExplicitly
        /// The key is unset and the build's DEBUG-only field-test default supplied the value.
        case debugDefault
        /// The key is unset and the shipped (Release) default supplied the value.
        case releaseDefault
    }

    public let key: String
    public let title: String
    public let isEnabled: Bool
    public let source: Source

    public init(key: String, title: String, isEnabled: Bool, source: Source) {
        self.key = key
        self.title = title
        self.isEnabled = isEnabled
        self.source = source
    }

    public var valueLabel: String { isEnabled ? "ON" : "OFF" }

    public var sourceLabel: String {
        switch source {
        case .setExplicitly: return "set by hand"
        case .debugDefault: return "DEBUG default (key unset)"
        case .releaseDefault: return "shipped default (key unset)"
        }
    }

    /// "ON · DEBUG default (key unset)" — one line, effective value first.
    public var summary: String { "\(valueLabel) · \(sourceLabel)" }

    /// Evaluate one flag from what the defaults store actually holds.
    ///
    /// - Parameters:
    ///   - stored: `UserDefaults.object(forKey:) as? Bool` — `nil` when the key is absent. Deliberately not
    ///     `bool(forKey:)`, which cannot tell "absent" from "explicitly NO", and that distinction is the whole
    ///     point of this row.
    ///   - unsetDefault: the value the build uses when the key is absent.
    ///   - unsetDefaultIsDebugOnly: true when `unsetDefault` is a DEBUG-only field-test value.
    ///   - isDebugBuild: whether this build is DEBUG.
    public static func evaluate(
        key: String,
        title: String,
        stored: Bool?,
        unsetDefault: Bool,
        unsetDefaultIsDebugOnly: Bool,
        isDebugBuild: Bool
    ) -> FieldFlagAudit {
        if let stored {
            return FieldFlagAudit(key: key, title: title, isEnabled: stored, source: .setExplicitly)
        }
        let source: Source = (unsetDefaultIsDebugOnly && isDebugBuild) ? .debugDefault : .releaseDefault
        return FieldFlagAudit(key: key, title: title, isEnabled: unsetDefault, source: source)
    }
}

// MARK: - Own velocity (the line that would have ended the guessing)

/// One snapshot of the own-velocity path, for the panel. Pure input; the live values come from `AppState`.
public struct OwnVelocityProbeInput: Equatable, Sendable {
    /// Find is open (the only state in which `OwnVelocitySource` runs at all).
    public let isFindOpen: Bool
    /// Arrival time of the last CMDeviceMotion sample, or `nil` if there has never been one.
    public let lastMotionSampleAtMs: Int64?
    /// The estimator's latest published vector, if it has one.
    public let estimate: OwnVelocity?
    public let nowMs: Int64

    public init(isFindOpen: Bool, lastMotionSampleAtMs: Int64?, estimate: OwnVelocity?, nowMs: Int64) {
        self.isFindOpen = isFindOpen
        self.lastMotionSampleAtMs = lastMotionSampleAtMs
        self.estimate = estimate
        self.nowMs = nowMs
    }
}

/// The own-velocity line: **the current m/s AND whether samples are arriving at all**, in one string.
///
/// Both halves are load-bearing. A still phone honestly reports 0.00 m/s; a phone with Motion & Fitness denied
/// also reports 0.00 m/s, because the estimator's only input is missing. Printing the number without the sample
/// state is what made this week's field failure a guessing game, so the two states never render the same string.
public struct OwnVelocityReadiness: Equatable, Sendable {
    public let line: String
    /// The speed actually on the wire to the solver (0 when the estimator has no input — that IS the value).
    public let speedMps: Double
    public let samplesArriving: Bool
    public let lastSampleAgeMs: Int64?
    /// Raw `OwnVelocity.Source`, or nil when there is no estimate.
    public let source: OwnVelocity.Source?

    /// A motion sample older than this no longer counts as arriving: the estimator's own liveness window, so the
    /// panel and the estimator agree on what "arriving" means.
    public static let arrivingWindowMs = OwnVelocityEstimator.motionAliveMs

    /// - Parameters:
    ///   - motion: the Motion & Fitness answer, so a dead sensor can be attributed to a permission instead of
    ///     being reported as a mysterious silence.
    ///   - input: the live snapshot from `AppState`.
    public static func evaluate(
        motion: FieldPermissionStatus,
        input: OwnVelocityProbeInput
    ) -> OwnVelocityReadiness {
        let ageMs = input.lastMotionSampleAtMs.map { input.nowMs - $0 }
        let samplesArriving = ageMs.map { $0 <= arrivingWindowMs } ?? false
        let speed = input.estimate?.speedMps ?? 0

        guard input.isFindOpen else {
            return OwnVelocityReadiness(
                line: "Own velocity: idle · Find is closed",
                speedMps: speed,
                // Find closed means the source is stopped: a timestamp left over from an earlier Find is not a
                // sample "arriving" now, and saying otherwise is the same class of quiet lie this feature removes.
                samplesArriving: false,
                lastSampleAgeMs: ageMs,
                source: input.estimate?.source
            )
        }

        if samplesArriving, let estimate = input.estimate {
            let age = Double(ageMs ?? 0) / 1000
            return OwnVelocityReadiness(
                line: String(
                    format: "Own velocity: %.2f m/s · samples arriving (last %.1f s ago) · %@",
                    speed, age, estimate.source.rawValue
                ),
                speedMps: speed,
                samplesArriving: true,
                lastSampleAgeMs: ageMs,
                source: estimate.source
            )
        }

        if samplesArriving {
            let age = Double(ageMs ?? 0) / 1000
            return OwnVelocityReadiness(
                line: String(format: "Own velocity: no estimate yet · samples arriving (last %.1f s ago)", age),
                speedMps: speed,
                samplesArriving: true,
                lastSampleAgeMs: ageMs,
                source: nil
            )
        }

        return OwnVelocityReadiness(
            line: String(format: "Own velocity: %.2f m/s · no samples · %@", speed, silenceCause(motion)),
            speedMps: speed,
            samplesArriving: false,
            lastSampleAgeMs: ageMs,
            source: input.estimate?.source
        )
    }

    /// Why no motion sample is arriving. Never "unknown": the permission is always nameable.
    static func silenceCause(_ motion: FieldPermissionStatus) -> String {
        switch motion {
        case .denied: return "Motion & Fitness denied in Settings"
        case .notDetermined: return "Motion & Fitness never asked"
        case .restricted: return "Motion & Fitness blocked on this phone"
        case .granted: return "Motion & Fitness granted, sensors silent"
        }
    }
}
