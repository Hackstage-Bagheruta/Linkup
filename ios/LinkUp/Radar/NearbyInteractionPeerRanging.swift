import Foundation
import NearbyInteraction
import UIKit

@MainActor
final class NearbyInteractionPeerRanging: NSObject, NativePeerRanging {
    private enum SetupError: Error { case unavailable, invalidToken }
    private var session: NISession?
    private var target: NIDiscoveryToken?
    private var events: ((PrecisionRangingEvent) -> Void)?

    /// UWB-CAPS: the hardware answer, logged once per launch. Empty when Nearby Interaction is unavailable.
    static func capabilitySnapshot() -> [String: Bool] {
        guard #available(iOS 17.0, *) else { return [:] }
        let c = NISession.deviceCapabilities
        return [
            "precise_distance": c.supportsPreciseDistanceMeasurement,
            "direction": c.supportsDirectionMeasurement,
            "camera_assistance": c.supportsCameraAssistance,
            "extended_distance": c.supportsExtendedDistanceMeasurement,
        ]
    }

    var isAvailable: Bool {
        guard #available(iOS 17.0, *) else { return false }
        return UIApplication.shared.applicationState == .active
            && NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    }

    /// UWB-FIND-GATE-DIAG (task e97f4f81): the parts of `isAvailable`, answered separately and measured, so the
    /// refusal on the phone can say `ni_unavailable_state` (app backgrounded) instead of `ni_unavailable_hardware`
    /// on a phone that has the radio. `appActive` is the answer for THIS instant: the gate reads it at `start`.
    var capabilities: RangingCapabilities {
        let active = UIApplication.shared.applicationState == .active
        guard #available(iOS 17.0, *) else {
            return RangingCapabilities(
                osSupported: false, appActive: active,
                supportsPreciseDistance: false, supportsDirection: false
            )
        }
        let device = NISession.deviceCapabilities
        return RangingCapabilities(
            osSupported: true,
            appActive: active,
            supportsPreciseDistance: device.supportsPreciseDistanceMeasurement,
            supportsDirection: device.supportsDirectionMeasurement
        )
    }

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        guard isAvailable else { throw SetupError.unavailable }
        stop()
        let newSession = NISession()
        session = newSession
        newSession.delegateQueue = .main
        newSession.delegate = self
        self.events = events
        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        guard let discoveryToken = newSession.discoveryToken else { throw SetupError.unavailable }
        return try NSKeyedArchiver.archivedData(withRootObject: discoveryToken, requiringSecureCoding: true)
    }

    func run(peerToken: Data) throws {
        guard #available(iOS 17.0, *), isAvailable, let session else { throw SetupError.unavailable }
        guard let token = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: NIDiscoveryToken.self, from: peerToken
        ), token != session.discoveryToken, token.deviceCapabilities.supportsPreciseDistanceMeasurement else {
            throw SetupError.invalidToken
        }
        target = token
        // FIND-DISTANCE-TRUTH (task 727cf0a4): ONE helper for the accuracy-affecting configuration, the same one the
        // DEBUG spike calls (`UWBSpikeSession.start`), so the distance truth and the distance meter under test cannot
        // disagree. Before this, the Find path never set `isCameraAssistanceEnabled` and silently took the platform
        // default — a different session from the one the lead measured on the spike sheet.
        let config = NINearbyPeerConfiguration(peerToken: token)
        let local = NISession.deviceCapabilities
        let cameraAssistance = UWBSessionGate.cameraAssistanceEnabled(
            directionMeasured: local.supportsDirectionMeasurement
                && token.deviceCapabilities.supportsDirectionMeasurement,
            hardwareSupportsCamera: local.supportsCameraAssistance,
            // The v1 product ruling (`docs/SPEC.md` Appendix R Q2): camera assistance stays off. This is a constant
            // here on purpose — the Find path has no control run, and the spike's operator toggle is DEBUG-only.
            v1RulingAllowsCamera: false
        )
        config.isCameraAssistanceEnabled = cameraAssistance
        // Report the choice so the app can log it: an accuracy-affecting setting must never be silent.
        events?(.configured(cameraAssistance: cameraAssistance))
        // This call invokes the system's Nearby Interaction consent prompt when needed.
        session.run(config)
    }

    func stop() {
        NotificationCenter.default.removeObserver(
            self, name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        events = nil
        target = nil
        session?.delegate = nil
        session?.invalidate()
        session = nil
    }

    @objc private func enteredBackground() {
        events?(.lost)
    }
}

extension NearbyInteractionPeerRanging: NISessionDelegate {
    nonisolated func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        // The adapter explicitly configures this delegate queue as .main.
        MainActor.assumeIsolated {
            guard self.session === session,
                  let object = nearbyObjects.first(where: { $0.discoveryToken == target }) else { return }
            guard let distance = object.distance else {
                events?(.observation(nil))
                return
            }
            let direction = object.direction.flatMap { value in
                value.x.isFinite && value.y.isFinite && value.z.isFinite ? value : nil
            }
            // UWB-FIND-TOKEN: the OS reports no angular error, so the sigma is derived from the vector itself
            // (`UWBBearingSigma`): the sensitivity of the azimuth to the 45° pitch model this app assumes.
            let sigma = direction.flatMap { UWBBearingSigma.degrees(from: $0) }
            events?(.observation(PrecisionObservation(meters: distance, direction: direction,
                                                      bearingSigmaDeg: sigma)))
        }
    }

    nonisolated func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject],
                             reason: NINearbyObject.RemovalReason) {
        MainActor.assumeIsolated {
            guard self.session === session,
                  nearbyObjects.contains(where: { $0.discoveryToken == target }) else { return }
            events?(.lost)
        }
    }

    nonisolated func sessionWasSuspended(_ session: NISession) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            events?(.lost)
        }
    }

    nonisolated func session(_ session: NISession, didInvalidateWith error: Error) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            events?((error as? NIError)?.code == .userDidNotAllow ? .denied : .lost)
        }
    }
}
