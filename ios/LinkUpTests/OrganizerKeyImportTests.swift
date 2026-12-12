import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// AUDIT-2 (e9d18722) iOS: an organizer key scanned from a QR code must never be imported silently.
///
/// Covers:
///  - a new key needs confirmation and shows the organizer label + key fingerprint;
///  - a different key under an existing `key_id` is an explicit replacement (never a silent overwrite);
///  - re-scanning the same key is a harmless no-op;
///  - `key_id` at the §7.2 cap is rejected instead of dropping a trusted organizer;
///  - AppState stages the import, applies it only on confirm, and persists it for a restart.
final class OrganizerKeyImportTests: XCTestCase {

    private let pkA = Data(repeating: 0xA1, count: 32)
    private let pkB = Data(repeating: 0xB2, count: 32)

    // MARK: - Planner

    func testNewKeyNeedsConfirmationWithLabelAndFingerprint() throws {
        let decision = OrganizerKeyImportPlanner.decide(
            keyId: 2,
            publicKey: pkA,
            label: "Main Org",
            existing: nil,
            storedCount: 0
        )

        guard case let .needsConfirmation(pending) = decision else {
            return XCTFail("expected a confirmation, got \(decision)")
        }
        XCTAssertEqual(pending.title, "Add this organizer?")
        XCTAssertEqual(pending.confirmLabel, "Add")
        XCTAssertFalse(pending.isReplacement)
        XCTAssertEqual(pending.fingerprint, "a1a1a1a1")
        XCTAssertEqual(OrganizerKeyFingerprint.of(pkA), "a1a1a1a1")
        XCTAssertTrue(pending.message.contains("\"Main Org\""))
        XCTAssertTrue(
            pending.message.contains(pending.fingerprint),
            "the attendee must be able to compare the key fingerprint"
        )
        XCTAssertNotNil(try? pending.makeKey())
    }

    func testDifferentKeyUnderAnExistingKeyIdIsAnExplicitReplacement() throws {
        let existing = try OrganizerKey(keyId: 1, publicKey: pkA, label: "Festival Team")

        let decision = OrganizerKeyImportPlanner.decide(
            keyId: 1,
            publicKey: pkB,
            label: "Unknown Poster",
            existing: existing,
            storedCount: 1
        )

        guard case let .needsConfirmation(pending) = decision else {
            return XCTFail("expected a confirmation, got \(decision)")
        }
        XCTAssertTrue(pending.isReplacement)
        XCTAssertEqual(pending.title, "Replace this organizer?")
        XCTAssertEqual(pending.confirmLabel, "Replace")
        XCTAssertEqual(pending.existingLabel, "Festival Team")
        XCTAssertEqual(pending.existingFingerprint, "a1a1a1a1")
        XCTAssertTrue(
            pending.message.contains("\"Festival Team\""),
            "a replacement must name the organizer that is being replaced"
        )
        XCTAssertTrue(pending.message.contains(pending.fingerprint))
        XCTAssertTrue(pending.message.contains("a1a1a1a1"))
    }

    func testRescanningTheSameKeyIsANoOp() throws {
        let existing = try OrganizerKey(keyId: 2, publicKey: pkA, label: "Main Org")

        XCTAssertEqual(
            OrganizerKeyImportPlanner.decide(
                keyId: 2,
                publicKey: pkA,
                label: "Main Org",
                existing: existing,
                storedCount: 1
            ),
            .alreadyImported(label: "Main Org")
        )
    }

    func testStoreFullRejectsANewKeyId() {
        XCTAssertEqual(
            OrganizerKeyImportPlanner.decide(
                keyId: 9,
                publicKey: pkA,
                label: "One Too Many",
                existing: nil,
                storedCount: BLEConstants.maxOrganizerKeys
            ),
            .storeFull
        )
    }

    func testBlankLabelFallsBackToTheKeyId() throws {
        let decision = OrganizerKeyImportPlanner.decide(
            keyId: 4,
            publicKey: pkA,
            label: "   ",
            existing: nil,
            storedCount: 0
        )
        guard case let .needsConfirmation(pending) = decision else {
            return XCTFail("expected a confirmation, got \(decision)")
        }
        XCTAssertEqual(pending.label, "Organizer #4")
    }

    // MARK: - AppState wiring

    @MainActor
    private func makeAppState() throws -> (AppState, UserDefaults, String) {
        let suiteName = "org.linkup.tests.orgkeyimport.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return (AppState(userDefaults: defaults), defaults, suiteName)
    }

    @MainActor
    func testScannedOrgCodeIsStagedUntilConfirmed() throws {
        let (appState, defaults, suiteName) = try makeAppState()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pk = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let uri = "linkup://org?v=1&kid=2&pk=\(pk.hexString)&l=Main%20Org"

        let first = appState.handleScannedQRURI(uri)
        XCTAssertNotNil(appState.pendingOrganizerKeyImport)
        XCTAssertNil(
            appState.keyStore.key(for: 2),
            "an organizer key must not be trusted before the attendee confirms"
        )
        if case .success = first {} else {
            XCTFail("staging an organizer import is not a scan failure: \(first)")
        }

        let message = appState.confirmPendingOrganizerKeyImport()
        XCTAssertTrue(message.contains("Main Org"))
        XCTAssertNil(appState.pendingOrganizerKeyImport)
        XCTAssertEqual(appState.keyStore.label(for: 2), "Main Org")
    }

    @MainActor
    func testCancellingScannedOrgCodeStoresNothing() throws {
        let (appState, defaults, suiteName) = try makeAppState()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pk = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        _ = appState.handleScannedQRURI("linkup://org?v=1&kid=3&pk=\(pk.hexString)&l=Stage%20Crew")

        XCTAssertNotNil(appState.pendingOrganizerKeyImport)
        appState.cancelPendingOrganizerKeyImport()

        XCTAssertNil(appState.pendingOrganizerKeyImport)
        XCTAssertNil(appState.keyStore.key(for: 3))
        // Nothing was persisted either: a restarted app still has no key 3.
        let restarted = AppState(userDefaults: defaults)
        XCTAssertNil(restarted.keyStore.key(for: 3))
    }

    @MainActor
    func testConfirmedScannedOrgCodeSurvivesRestart() throws {
        let (appState, defaults, suiteName) = try makeAppState()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pk = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        _ = appState.handleScannedQRURI("linkup://org?v=1&kid=5&pk=\(pk.hexString)&l=Camping")
        appState.confirmPendingOrganizerKeyImport()
        XCTAssertEqual(appState.keyStore.label(for: 5), "Camping")

        let restarted = AppState(userDefaults: defaults)
        XCTAssertEqual(restarted.keyStore.label(for: 5), "Camping")
        XCTAssertEqual(restarted.keyStore.key(for: 5)?.publicKey, pk)
    }

    @MainActor
    func testScanningADifferentKeyForTheSameKeyIdAsksToReplace() throws {
        let (appState, defaults, suiteName) = try makeAppState()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstPk = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        _ = appState.handleScannedQRURI("linkup://org?v=1&kid=1&pk=\(firstPk.hexString)&l=Official")
        appState.confirmPendingOrganizerKeyImport()

        let posterPk = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        _ = appState.handleScannedQRURI("linkup://org?v=1&kid=1&pk=\(posterPk.hexString)&l=Poster")

        let pending = try XCTUnwrap(appState.pendingOrganizerKeyImport)
        XCTAssertTrue(pending.isReplacement)
        XCTAssertEqual(pending.existingLabel, "Official")
        XCTAssertEqual(appState.keyStore.key(for: 1)?.publicKey, firstPk, "still the trusted key")

        appState.confirmPendingOrganizerKeyImport()
        XCTAssertEqual(appState.keyStore.key(for: 1)?.publicKey, posterPk)
        XCTAssertEqual(appState.keyStore.label(for: 1), "Poster")
    }
}
