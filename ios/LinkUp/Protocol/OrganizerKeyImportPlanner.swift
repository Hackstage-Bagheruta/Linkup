import Foundation

// MARK: - AUDIT-2 (e9d18722): organizer keys from QR are never trusted silently

/// Human-verifiable organizer key fingerprint: the first 8 hex characters of the Ed25519 public key.
public enum OrganizerKeyFingerprint {
    public static let length = 8

    public static func of(_ publicKey: Data) -> String {
        String(publicKey.hexString.prefix(length))
    }
}

/// An organizer key that came from a scanned `linkup://org` code and still needs an explicit decision.
///
/// `existingPublicKey` is set when the code wants a `key_id` this phone already trusts with a
/// DIFFERENT public key: that is a replacement of a trusted organizer identity, and the attendee has
/// to be told which organizer is being replaced before anything is written.
public struct PendingOrganizerKeyImport: Equatable, Sendable {
    public let keyId: UInt8
    public let publicKey: Data
    public let label: String
    public let existingLabel: String?
    public let existingPublicKey: Data?

    public init(
        keyId: UInt8,
        publicKey: Data,
        label: String,
        existingLabel: String? = nil,
        existingPublicKey: Data? = nil
    ) {
        self.keyId = keyId
        self.publicKey = publicKey
        self.label = label
        self.existingLabel = existingLabel
        self.existingPublicKey = existingPublicKey
    }

    /// True when confirming would replace an organizer this phone already trusts.
    public var isReplacement: Bool {
        guard let existingPublicKey else { return false }
        return existingPublicKey != publicKey
    }

    public var fingerprint: String { OrganizerKeyFingerprint.of(publicKey) }

    public var existingFingerprint: String? {
        existingPublicKey.map(OrganizerKeyFingerprint.of)
    }

    public var title: String {
        isReplacement ? "Replace this organizer?" : "Add this organizer?"
    }

    public var confirmLabel: String {
        isReplacement ? "Replace" : "Add"
    }

    public var message: String {
        if isReplacement, let existingLabel, let existingFingerprint {
            return """
            "\(label)" (fingerprint \(fingerprint)) replaces "\(existingLabel)" (fingerprint \(existingFingerprint)).

            This phone will stop trusting the organizer already saved. Only continue if the organizers asked you to.
            """
        }
        return """
        "\(label)"
        Key fingerprint \(fingerprint)

        Announcements and stage updates signed with this key will be shown as official. Only add a code when you trust where it came from.
        """
    }

    /// The key that gets stored once the attendee confirms.
    public func makeKey() throws -> OrganizerKey {
        try OrganizerKey(keyId: keyId, publicKey: publicKey, label: label)
    }
}

/// What a scanned organizer code would do, decided before anything is stored.
public enum OrganizerKeyImportDecision: Equatable, Sendable {
    /// Ask the attendee first; nothing is written until the import is confirmed.
    case needsConfirmation(PendingOrganizerKeyImport)
    /// This exact key is already trusted, so there is nothing to ask.
    case alreadyImported(label: String)
    /// `key_id` is new and the §7.2 table already holds `maxOrganizerKeys` keys.
    case storeFull
}

/// Pure, unit-testable planner for organizer-key QR imports (`OrganizerKeyStore` holds no policy).
public enum OrganizerKeyImportPlanner {

    public static func decide(
        keyId: UInt8,
        publicKey: Data,
        label: String,
        store: OrganizerKeyStore
    ) -> OrganizerKeyImportDecision {
        decide(
            keyId: keyId,
            publicKey: publicKey,
            label: label,
            existing: store.key(for: keyId),
            storedCount: store.allKeys.count
        )
    }

    /// Seam used by the unit tests: no store, just the two facts the decision depends on.
    public static func decide(
        keyId: UInt8,
        publicKey: Data,
        label: String,
        existing: OrganizerKey?,
        storedCount: Int
    ) -> OrganizerKeyImportDecision {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmed.isEmpty ? "Organizer #\(keyId)" : trimmed

        if let existing {
            if existing.publicKey == publicKey {
                return .alreadyImported(label: existing.label)
            }
            return .needsConfirmation(
                PendingOrganizerKeyImport(
                    keyId: keyId,
                    publicKey: publicKey,
                    label: resolvedLabel,
                    existingLabel: existing.label,
                    existingPublicKey: existing.publicKey
                )
            )
        }

        if storedCount >= BLEConstants.maxOrganizerKeys {
            return .storeFull
        }

        return .needsConfirmation(
            PendingOrganizerKeyImport(keyId: keyId, publicKey: publicKey, label: resolvedLabel)
        )
    }
}
