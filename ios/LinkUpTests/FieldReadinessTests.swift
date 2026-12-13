import XCTest
@testable import LinkUp

/// FIELD-AUDIT (feat/field-permission-audit): the field-readiness matrix.
///
/// Everything here runs on the REAL model (`ios/LinkUp/Models/FieldReadiness.swift`), which imports only
/// Foundation, so this file is a Linux harness as well as an Xcode test suite:
///
///     tools/ios/field_permission_pure_tests.sh
///
/// The point of the suite is the failure it prevents: Motion & Fitness never granted ⇒ own velocity is a constant
/// zero ⇒ the estimator has nothing to solve with, and nothing in the app said so. So:
///   · every capability × every status has a documented banner state AND documented copy, asserted exactly;
///   · `notDetermined` and `denied` never share an action (one can still be asked, the other needs Settings);
///   · the banner clears the moment the capability appears, and a `precise=false` location warns without ever
///     claiming a failure;
///   · the own-velocity line distinguishes "standing still" from "no samples at all", which is the distinction
///     that would have ended this week's guessing in five seconds.
final class FieldReadinessTests: XCTestCase {

    // MARK: - Helpers

    /// Everything granted, with one capability perturbed.
    private func obs(
        motion: FieldPermissionStatus = .granted,
        bluetooth: FieldPermissionStatus = .granted,
        radio: FieldBluetoothRadio = .on,
        location: FieldPermissionStatus = .granted,
        accuracy: FieldLocationAccuracy = .full,
        camera: FieldPermissionStatus = .granted,
        notifications: FieldPermissionStatus = .granted
    ) -> FieldReadinessObservation {
        FieldReadinessObservation(
            motion: motion,
            bluetoothPermission: bluetooth,
            bluetoothRadio: radio,
            location: location,
            locationAccuracy: accuracy,
            camera: camera,
            notifications: notifications
        )
    }

    /// The documented problem for one capability in isolation.
    private func problem(_ observation: FieldReadinessObservation, _ capability: FieldCapability) -> FieldReadinessProblem? {
        FieldReadiness.evaluate(observation).problem(for: capability)
    }

    // MARK: - §1 Nothing missing → nothing shown

    func testAllGrantedIsReadyAndShowsNoBanner() {
        let report = FieldReadiness.evaluate(.allGranted)

        XCTAssertTrue(report.problems.isEmpty)
        XCTAssertEqual(report.overall, .ok)
        XCTAssertNil(report.banner, "a ready phone must not render a banner at all")
        XCTAssertTrue(report.isReady)
        XCTAssertEqual(report.overallLabel, "Ready")
        XCTAssertEqual(report.overallDetail, "Every capability the radar, Find and the UWB test need is granted.")
    }

    // MARK: - §2 Every capability × every status has documented copy

    /// The whole matrix, asserted on the copy. `nil` means "this state is fine, show nothing".
    ///
    /// This is deliberately a table rather than a loop of weak assertions: the copy IS the feature, so a changelog
    /// of wording is a test failure, not a comment.
    func testEveryCapabilityAndStatusProducesDocumentedCopy() {
        // (headline, severity, actionTitle, isTransient)
        typealias Expected = (String, FieldReadinessSeverity, String?, Bool)
        let motion: [FieldPermissionStatus: Expected] = [
            .notDetermined: ("Motion & Fitness has not been asked", .blocked, "Allow Motion & Fitness", false),
            .denied: ("Motion & Fitness is off", .blocked, "Enable Motion & Fitness in Settings", false),
            .restricted: ("Motion & Fitness is blocked on this phone", .blocked, nil, false),
        ]
        let bluetooth: [FieldPermissionStatus: Expected] = [
            .notDetermined: ("Bluetooth has not started", .degraded, "Allow Bluetooth", true),
            .denied: ("Bluetooth permission is off", .blocked, "Enable Bluetooth in Settings", false),
            .restricted: ("Bluetooth is blocked on this phone", .blocked, nil, false),
        ]
        let location: [FieldPermissionStatus: Expected] = [
            .notDetermined: ("Location has not been asked", .blocked, "Allow Location", false),
            .denied: ("Location is off for LinkUp", .blocked, "Enable Location in Settings", false),
            .restricted: ("Location is blocked on this phone", .blocked, nil, false),
        ]
        let camera: [FieldPermissionStatus: Expected] = [
            .notDetermined: ("Camera has not been asked", .degraded, "Allow Camera", false),
            .denied: ("Camera is off for LinkUp", .degraded, "Enable Camera in Settings", false),
            .restricted: ("Camera is blocked on this phone", .degraded, nil, false),
        ]
        let notifications: [FieldPermissionStatus: Expected] = [
            .notDetermined: ("Notifications have not been asked", .degraded, "Turn on alerts", false),
            .denied: ("Notifications are off", .degraded, "Enable Notifications in Settings", false),
            .restricted: ("Notifications are blocked on this phone", .degraded, nil, false),
        ]
        let tables: [(FieldCapability, [FieldPermissionStatus: Expected])] = [
            (.motionFitness, motion), (.bluetooth, bluetooth), (.location, location),
            (.camera, camera), (.notifications, notifications),
        ]

        for (capability, table) in tables {
            for status in FieldPermissionStatus.allCases {
                let observation = observationFor(capability, status)
                let actual = problem(observation, capability)

                if status == .granted {
                    // Granted is documented too: it must say nothing at all.
                    XCTAssertNil(actual, "\(capability.rawValue)/granted must produce no problem")
                    continue
                }
                guard let expected = table[status] else {
                    XCTFail("no documented copy for \(capability.rawValue)/\(status.rawValue)")
                    continue
                }
                guard let actual else {
                    XCTFail("\(capability.rawValue)/\(status.rawValue) produced no problem; expected \(expected.0)")
                    continue
                }
                XCTAssertEqual(actual.headline, expected.0,
                               "headline for \(capability.rawValue)/\(status.rawValue)")
                XCTAssertEqual(actual.severity, expected.1,
                               "severity for \(capability.rawValue)/\(status.rawValue)")
                XCTAssertEqual(actual.actionTitle, expected.2,
                               "action title for \(capability.rawValue)/\(status.rawValue)")
                XCTAssertEqual(actual.isTransient, expected.3,
                               "transience for \(capability.rawValue)/\(status.rawValue)")
                XCTAssertFalse(actual.detail.isEmpty)
                XCTAssertTrue(actual.detail.hasSuffix("."), "a sentence, not a fragment")
            }
        }
    }

    /// One capability perturbed, everything else granted. Allocation-free enough for a unit test and identical to
    /// what the app sees on a phone with exactly one missing grant.
    private func observationFor(_ capability: FieldCapability, _ status: FieldPermissionStatus) -> FieldReadinessObservation {
        var o = FieldReadinessObservation.allGranted
        switch capability {
        case .motionFitness: o.motion = status
        case .bluetooth: o.bluetoothPermission = status
        case .location: o.location = status
        case .camera: o.camera = status
        case .notifications: o.notifications = status
        }
        return o
    }

    // MARK: - §3 The granted state of every capability is silent

    func testAGrantedCapabilityNeverProducesAProblem() {
        for capability in FieldCapability.allCases {
            let report = FieldReadiness.evaluate(.allGranted)
            XCTAssertNil(report.problem(for: capability),
                         "\(capability.rawValue) is granted and precise, so it must say nothing")
        }
    }

    // MARK: - §4 Bluetooth: permission first, radio second

    func testBluetoothRadioOffIsReportedAsARadioProblemNotAPermissionProblem() {
        let off = problem(obs(radio: .off), .bluetooth)
        XCTAssertEqual(off?.headline, "Bluetooth is off")
        XCTAssertEqual(off?.severity, .blocked)
        XCTAssertEqual(off?.action, .openSettings(.bluetooth))
        XCTAssertEqual(off?.actionTitle, "Turn on Bluetooth in Settings")
        // LinkUp can never switch iOS Bluetooth on by itself: the action title must not promise that.
        XCTAssertFalse(off?.actionTitle?.lowercased().contains("linkup") ?? true)
        XCTAssertFalse(off?.detail.contains("LinkUp can switch") ?? true)
    }

    func testBluetoothNotReportingIsTransientAndDoesNotRaiseTheBanner() {
        let starting = problem(obs(radio: .notReporting), .bluetooth)
        XCTAssertEqual(starting?.headline, "Bluetooth is starting")
        XCTAssertEqual(starting?.severity, .degraded)
        XCTAssertEqual(starting?.isTransient, true)
        XCTAssertEqual(starting?.raisesBanner, false, "a cold launch must not flash a false warning")
        XCTAssertNil(FieldReadiness.evaluate(obs(radio: .notReporting)).banner)
    }

    func testBluetoothDeniedOutranksTheRadioState() {
        // Permission denied and radio not reporting: only the permission is worth reporting — the radio state is
        // meaningless until the app is allowed to touch it.
        let denied = problem(obs(bluetooth: .denied, radio: .off), .bluetooth)
        XCTAssertEqual(denied?.headline, "Bluetooth permission is off")
        XCTAssertEqual(denied?.severity, .blocked)
    }

    // MARK: - §5 notDetermined vs denied: different actions, different words

    func testNotDeterminedAndDeniedNeverShareAnAction() {
        for capability in FieldCapability.allCases {
            let ask = problem(observationFor(capability, .notDetermined), capability)
            let settings = problem(observationFor(capability, .denied), capability)

            XCTAssertEqual(ask?.action, .ask(capability),
                           "\(capability.rawValue): not-asked is still askable in-app")
            XCTAssertEqual(settings?.action, .openSettings(capability),
                           "\(capability.rawValue): denied needs Settings")
            XCTAssertNotEqual(ask?.actionTitle, settings?.actionTitle,
                              "\(capability.rawValue): the two states must not share a button label")
            XCTAssertNotEqual(ask?.headline, settings?.headline,
                              "\(capability.rawValue): the two states must not share a headline")
        }
    }

    func testRestrictedOffersNoActionAndNeverPromisesSettings() {
        for capability in FieldCapability.allCases {
            let restricted = problem(observationFor(capability, .restricted), capability)
            // `FieldReadinessAction.none` is spelled out: a bare `.none` here would parse as `Optional.none`.
            XCTAssertEqual(restricted?.action, FieldReadinessAction.none,
                           "\(capability.rawValue): a device restriction cannot be lifted by Settings")
            XCTAssertNil(restricted?.actionTitle, "no dead button")
            XCTAssertEqual(restricted?.headline.contains("blocked on this phone"), true)
            let detail = restricted?.detail ?? ""
            XCTAssertTrue(detail.contains("Nothing in the app"),
                          "\(capability.rawValue): must not promise a fix where none exists")
        }
    }

    func testActionTitleIsNilExactlyWhenThereIsNoAction() {
        for capability in FieldCapability.allCases {
            for status in FieldPermissionStatus.allCases {
                for radio in FieldBluetoothRadio.allCases {
                    var observation = observationFor(capability, status)
                    if capability == .bluetooth { observation.bluetoothRadio = radio }
                    guard let problem = problem(observation, capability) else { continue }
                    XCTAssertEqual(
                        problem.actionTitle == nil, problem.action == .none,
                        "\(capability.rawValue)/\(status.rawValue)/\(radio.rawValue): the button and the action must agree"
                    )
                }
            }
        }
    }

    // MARK: - §6 Banner: policy, priority, exact copy

    func testMotionFitnessAloneRaisesTheBannerWithTheOneAction() {
        let report = FieldReadiness.evaluate(obs(motion: .denied))
        let banner = report.banner

        XCTAssertEqual(banner?.capability, .motionFitness)
        XCTAssertEqual(banner?.headline, "Motion & Fitness is off")
        XCTAssertEqual(banner?.actionTitle, "Enable Motion & Fitness in Settings")
        XCTAssertEqual(banner?.action, .openSettings(.motionFitness))
        XCTAssertEqual(banner?.isWarningOnly, false)
        XCTAssertEqual(banner?.otherProblemCount, 0)
        XCTAssertNil(banner?.otherSummary)
        XCTAssertEqual(banner?.accessibilityLabel,
                       "Motion & Fitness is off. Enable Motion & Fitness in Settings.")
        XCTAssertEqual(report.overall, .blocked)
        XCTAssertEqual(report.overallLabel, "Not ready")
    }

    func testMotionFitnessOutranksBluetoothAndLocation() {
        // All three missing: the banner names the one that leaves no other trace anywhere in the app.
        let report = FieldReadiness.evaluate(
            obs(motion: .notDetermined, bluetooth: .denied, radio: .off, location: .denied)
        )
        XCTAssertEqual(report.banner?.headline, "Motion & Fitness has not been asked")
        XCTAssertEqual(report.banner?.actionTitle, "Allow Motion & Fitness")
        XCTAssertEqual(report.banner?.otherProblemCount, 2)
        XCTAssertEqual(report.banner?.otherSummary, "and 2 more")
        XCTAssertEqual(report.banner?.accessibilityLabel,
                       "Motion & Fitness has not been asked. Allow Motion & Fitness. and 2 more.")
    }

    func testBluetoothIsNamedWhenMotionIsFine() {
        let report = FieldReadiness.evaluate(obs(bluetooth: .denied, radio: .off))
        XCTAssertEqual(report.banner?.headline, "Bluetooth permission is off")
        XCTAssertEqual(report.banner?.otherSummary, nil)
    }

    func testLocationIsNamedWhenMotionAndBluetoothAreFine() {
        let report = FieldReadiness.evaluate(obs(location: .denied))
        XCTAssertEqual(report.banner?.headline, "Location is off for LinkUp")
        XCTAssertEqual(report.banner?.actionTitle, "Enable Location in Settings")
    }

    func testSupportingCapabilitiesNeverTakeOverTheBanner() {
        // Camera and notifications are supporting: they are listed, with an action, but never at the top of the
        // radar — the radar works without them.
        let report = FieldReadiness.evaluate(obs(camera: .denied, notifications: .denied))
        XCTAssertNil(report.banner)
        XCTAssertEqual(report.problems.count, 2)
        XCTAssertEqual(report.overall, .degraded,
                       "the audit still says something is wrong, even though no banner is warranted")
        XCTAssertEqual(report.overallLabel, "Degraded")
        XCTAssertEqual(report.problem(for: .camera)?.actionTitle, "Enable Camera in Settings")
        XCTAssertEqual(report.problem(for: .notifications)?.actionTitle, "Enable Notifications in Settings")
    }

    func testOneBannerOnlyEvenWhenEverythingIsMissing() {
        let report = FieldReadiness.evaluate(
            obs(motion: .denied, bluetooth: .denied, radio: .off, location: .denied,
                accuracy: .reduced, camera: .denied, notifications: .denied)
        )
        XCTAssertNotNil(report.banner)
        XCTAssertEqual(report.problems.count, 5)
        XCTAssertEqual(report.banner?.otherSummary, "and 4 more")
        // Exactly one banner: the type holds one problem, so a screen cannot stack five warnings.
        XCTAssertEqual(report.banner?.capability, .motionFitness)
    }

    // MARK: - §7 Degraded is a warning, never a claim of failure

    func testReducedLocationAccuracyWarnsWithoutClaimingFailure() {
        let report = FieldReadiness.evaluate(obs(accuracy: .reduced))
        let problem = report.problem(for: .location)

        XCTAssertEqual(problem?.headline, "Location is approximate")
        XCTAssertEqual(problem?.severity, .degraded)
        XCTAssertEqual(problem?.actionTitle, "Turn on Precise Location in Settings")
        XCTAssertEqual(report.banner?.isWarningOnly, true)
        XCTAssertEqual(report.overall, .degraded)
        XCTAssertEqual(report.overallLabel, "Degraded")

        // The copy says what is coarse and says the feature still works. It must not read like a denial.
        let detail = problem?.detail ?? ""
        XCTAssertTrue(detail.contains("Location still works"))
        XCTAssertFalse(detail.lowercased().contains("denied"))
        XCTAssertFalse(detail.lowercased().contains("failed"))
        XCTAssertFalse(detail.lowercased().contains("cannot"))
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .location, observation: obs(accuracy: .reduced)),
                       "Approximate")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .location, observation: obs(accuracy: .full)),
                       "Precise")
    }

    func testMotionFitnessCopyNamesTheConsequenceNotTheAPI() {
        // The whole reason this feature exists: the copy has to say what a missing grant costs the measurement.
        for status in [FieldPermissionStatus.notDetermined, .denied] {
            let detail = problem(observationFor(.motionFitness, status), .motionFitness)?.detail ?? ""
            XCTAssertTrue(detail.contains("0 m/s"),
                          "\(status.rawValue): must state that own velocity is a constant zero")
            XCTAssertTrue(detail.contains("direction solver"),
                          "\(status.rawValue): must name what cannot work")
        }
    }

    // MARK: - §8 Status labels (the panel's live column)

    func testStatusLabelsCoverEveryState() {
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .motionFitness, observation: obs()), "On")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .motionFitness, observation: obs(motion: .notDetermined)),
                       "Not asked")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .motionFitness, observation: obs(motion: .denied)), "Denied")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .motionFitness, observation: obs(motion: .restricted)),
                       "Blocked")

        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs()), "On")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs(radio: .off)), "Radio off")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs(radio: .notReporting)),
                       "Starting")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs(bluetooth: .notDetermined)),
                       "Not asked")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs(bluetooth: .denied)), "Denied")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .bluetooth, observation: obs(bluetooth: .restricted)),
                       "Blocked")

        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .camera, observation: obs(camera: .denied)), "Denied")
        XCTAssertEqual(FieldReadinessCopy.statusLabel(for: .notifications, observation: obs(notifications: .notDetermined)),
                       "Not asked")
    }

    // MARK: - §9 Refresh re-observes; the banner clears when the capability appears

    /// A probe whose answer can be changed between refreshes — the seam that stands in for CoreMotion on Linux.
    private final class ScriptedProbe: FieldReadinessProbing {
        var observation: FieldReadinessObservation
        private(set) var reads = 0
        init(_ observation: FieldReadinessObservation) { self.observation = observation }
        func observe() -> FieldReadinessObservation {
            reads += 1
            return observation
        }
    }

    func testBannerClearsWhenTheCapabilityAppears() {
        let probe = ScriptedProbe(obs(motion: .denied))
        var session = FieldReadinessSession(probe: probe)

        XCTAssertEqual(session.report.banner?.headline, "Motion & Fitness is off")
        XCTAssertEqual(session.observationCount, 1)
        XCTAssertEqual(probe.reads, 1, "constructing the session observes once")

        // The user goes to Settings and grants it. NOTE: six refused refresh calls in between must not change the
        // answer — the session must never answer from a cache of an OLDER observation either.
        session.refresh()
        session.refresh()
        XCTAssertEqual(session.report.banner?.headline, "Motion & Fitness is off")
        XCTAssertEqual(probe.reads, 3, "every refresh is a real re-read")

        probe.observation = .allGranted
        session.refresh()

        XCTAssertNil(session.report.banner, "the banner clears by itself once the capability appears")
        XCTAssertEqual(session.report.overall, .ok)
        XCTAssertEqual(session.observationCount, 4)
        XCTAssertEqual(probe.reads, 4)
    }

    func testRefreshFollowsADegradeAndARegrantInBothDirections() {
        let probe = ScriptedProbe(obs(accuracy: .full))
        var session = FieldReadinessSession(probe: probe)
        XCTAssertNil(session.report.banner)

        probe.observation = obs(accuracy: .reduced)
        session.refresh()
        XCTAssertEqual(session.report.banner?.headline, "Location is approximate")
        XCTAssertEqual(session.report.banner?.isWarningOnly, true)

        probe.observation = obs(accuracy: .full)
        session.refresh()
        XCTAssertNil(session.report.banner)
    }

    // MARK: - §10 Own velocity: current m/s AND whether samples arrive

    private func velocityLine(
        motion: FieldPermissionStatus = .granted,
        isFindOpen: Bool = true,
        lastSampleAtMs: Int64? = nil,
        estimate: OwnVelocity? = nil,
        nowMs: Int64 = 1_000_000
    ) -> OwnVelocityReadiness {
        OwnVelocityReadiness.evaluate(
            motion: motion,
            input: OwnVelocityProbeInput(
                isFindOpen: isFindOpen,
                lastMotionSampleAtMs: lastSampleAtMs,
                estimate: estimate,
                nowMs: nowMs
            )
        )
    }

    func testOwnVelocityLineWithSamplesArriving() {
        let estimate = OwnVelocity(eastMps: 1.24, northMps: 0, sigmaMps: 0.2, source: .pdr,
                                   isStationary: false, tsMs: 999_600)
        let readiness = velocityLine(lastSampleAtMs: 999_600, estimate: estimate)

        XCTAssertEqual(readiness.line, "Own velocity: 1.24 m/s · samples arriving (last 0.4 s ago) · pdr")
        XCTAssertEqual(readiness.speedMps, 1.24, accuracy: 1e-9)
        XCTAssertTrue(readiness.samplesArriving)
        XCTAssertEqual(readiness.lastSampleAgeMs, 400)
        XCTAssertEqual(readiness.source, .pdr)
    }

    func testOwnVelocityLineWithSamplesButNoEstimateYet() {
        let readiness = velocityLine(lastSampleAtMs: 999_600)
        XCTAssertEqual(readiness.line, "Own velocity: no estimate yet · samples arriving (last 0.4 s ago)")
        XCTAssertTrue(readiness.samplesArriving)
        XCTAssertNil(readiness.source)
    }

    /// THE test. A still phone (0.00 m/s, samples flowing) and a phone with Motion & Fitness denied (0.00 m/s, no
    /// samples) used to render identically. They must never do so again.
    func testStandingStillAndNoSamplesNeverRenderTheSameLine() {
        let stationary = OwnVelocity(eastMps: 0, northMps: 0, sigmaMps: 0.15, source: .stationary,
                                    isStationary: true, tsMs: 999_800)
        let stillAndAlive = velocityLine(lastSampleAtMs: 999_800, estimate: stationary)
        let deniedAndDead = velocityLine(motion: .denied, lastSampleAtMs: nil, estimate: nil)

        XCTAssertEqual(stillAndAlive.line, "Own velocity: 0.00 m/s · samples arriving (last 0.2 s ago) · stationary")
        XCTAssertEqual(deniedAndDead.line, "Own velocity: 0.00 m/s · no samples · Motion & Fitness denied in Settings")
        XCTAssertNotEqual(stillAndAlive.line, deniedAndDead.line)
        XCTAssertTrue(stillAndAlive.samplesArriving)
        XCTAssertFalse(deniedAndDead.samplesArriving)
    }

    func testOwnVelocityLineNamesWhyNoSampleArrives() {
        let expected: [FieldPermissionStatus: String] = [
            .denied: "Own velocity: 0.00 m/s · no samples · Motion & Fitness denied in Settings",
            .notDetermined: "Own velocity: 0.00 m/s · no samples · Motion & Fitness never asked",
            .restricted: "Own velocity: 0.00 m/s · no samples · Motion & Fitness blocked on this phone",
            .granted: "Own velocity: 0.00 m/s · no samples · Motion & Fitness granted, sensors silent",
        ]
        for (status, line) in expected {
            XCTAssertEqual(velocityLine(motion: status, lastSampleAtMs: nil).line, line)
        }
    }

    func testOwnVelocityLineTreatsAStaleSampleAsNoSamples() {
        // A sample older than the estimator's own liveness window is not "arriving", so the estimator and the
        // panel agree on what that word means.
        let stale = velocityLine(lastSampleAtMs: 1_000_000 - OwnVelocityEstimator.motionAliveMs - 1)
        XCTAssertFalse(stale.samplesArriving)
        XCTAssertTrue(stale.line.contains("no samples"))

        let fresh = velocityLine(lastSampleAtMs: 1_000_000 - OwnVelocityEstimator.motionAliveMs)
        XCTAssertTrue(fresh.samplesArriving, "exactly on the window edge still counts")
    }

    func testOwnVelocityLineIsIdleWhenFindIsClosed() {
        let readiness = velocityLine(isFindOpen: false, lastSampleAtMs: 999_900)
        XCTAssertEqual(readiness.line, "Own velocity: idle · Find is closed")
        XCTAssertFalse(readiness.samplesArriving,
                       "Find closed means nothing is being observed, so it must not claim samples")
    }

    // MARK: - §11 UWB flags: effective value AND provenance

    func testFlagUnsetInADebugBuildIsMarkedAsADebugDefault() {
        let flag = FieldFlagAudit.evaluate(
            key: "linkup.uwbRangeRateBearing.v1",
            title: "Range-rate bearing",
            stored: nil,
            unsetDefault: true,
            unsetDefaultIsDebugOnly: true,
            isDebugBuild: true
        )
        XCTAssertTrue(flag.isEnabled)
        XCTAssertEqual(flag.source, .debugDefault)
        XCTAssertEqual(flag.sourceLabel, "DEBUG default (key unset)")
        XCTAssertEqual(flag.summary, "ON · DEBUG default (key unset)")
    }

    func testFlagUnsetInAReleaseBuildFallsBackToTheShippedDefault() {
        let flag = FieldFlagAudit.evaluate(
            key: "linkup.uwbRangeRateBearing.v1",
            title: "Range-rate bearing",
            stored: nil,
            unsetDefault: false,
            unsetDefaultIsDebugOnly: true,
            isDebugBuild: false
        )
        XCTAssertFalse(flag.isEnabled)
        XCTAssertEqual(flag.source, .releaseDefault)
        XCTAssertEqual(flag.summary, "OFF · shipped default (key unset)")
    }

    func testExplicitNoWinsOverTheDebugDefaultAndIsLabelledAsSetByHand() {
        let flag = FieldFlagAudit.evaluate(
            key: "linkup.uwbRangeRateBearing.v1",
            title: "Range-rate bearing",
            stored: false,
            unsetDefault: true,
            unsetDefaultIsDebugOnly: true,
            isDebugBuild: true
        )
        XCTAssertFalse(flag.isEnabled)
        XCTAssertEqual(flag.source, .setExplicitly)
        XCTAssertEqual(flag.summary, "OFF · set by hand",
                       "an explicit NO is not a default, and the panel must say so")
    }

    func testUWBFlagIsOffWhenTheKeyIsUnsetInAnyBuild() {
        // `linkup.radar2Uwb.v1` has no DEBUG default: unset means OFF, and calling it a "DEBUG default" would be
        // a lie on the panel.
        for isDebug in [true, false] {
            let flag = FieldFlagAudit.evaluate(
                key: "linkup.radar2Uwb.v1",
                title: "UWB on the radar",
                stored: nil,
                unsetDefault: false,
                unsetDefaultIsDebugOnly: false,
                isDebugBuild: isDebug
            )
            XCTAssertFalse(flag.isEnabled)
            XCTAssertEqual(flag.source, .releaseDefault)
        }
    }

    // MARK: - §12 The banner cannot be silenced by the UI

    /// The banner type has no dismiss state at all, and `raisesBanner` is a pure function of the observation. This
    /// test exists to make that a contract rather than an implementation detail: while the capability is missing,
    /// a fresh evaluation always produces the banner again.
    func testBannerComesBackOnEveryEvaluationWhileTheCapabilityIsMissing() {
        for _ in 0..<5 {
            let report = FieldReadiness.evaluate(obs(motion: .denied))
            XCTAssertEqual(report.banner?.headline, "Motion & Fitness is off")
        }
    }
}
