import Foundation

/// Reasons a user-entered username cannot be used as the display name.
enum UsernameValidationError: Error, Equatable {
    case empty
    case controlCharacters

    var message: String {
        switch self {
        case .empty:
            return "Enter a name."
        case .controlCharacters:
            return "Names can't contain line breaks or other control characters."
        }
    }
}

/// Pure validation for the user-chosen display name carried in IDENTITY / pairing QR (SPEC §2: 1–32 bytes UTF-8).
///
/// Rules: trim whitespace/newlines, reject empty, reject control characters, and truncate to
/// at most 32 UTF-8 bytes on a code-point boundary via `PeerIdentity.truncateDisplayName`.
enum UsernameValidator {
    static let maxBytes = BLEConstants.maxDisplayNameBytes

    /// Number of UTF-8 bytes `raw` will occupy after trimming (before truncation), for a live counter.
    static func byteCount(_ raw: String) -> Int {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }

    static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                return true
            default:
                return false
            }
        }
    }

    /// Returns the sanitized, wire-safe name, or the reason it was rejected.
    static func validate(_ raw: String) -> Result<String, UsernameValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard !containsControlCharacters(trimmed) else { return .failure(.controlCharacters) }
        // Truncation can leave trailing whitespace (e.g. a space at byte 32); trim again.
        let bounded = PeerIdentity.truncateDisplayName(trimmed, maxBytes: maxBytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bounded.isEmpty else { return .failure(.empty) }
        return .success(bounded)
    }
}

/// Decides whether the first-launch "choose a username" screen must be shown.
enum UsernameOnboardingPolicy {
    /// Name silently assigned by older builds when nothing else was available.
    static let legacyFallbackName = "FestivalGoer"

    /// - Parameters:
    ///   - usernameChosen: persisted flag set once the user picked a name (or was migrated).
    ///   - savedName: the raw stored display name, `nil` on a fresh install.
    ///   - deviceName: `UIDevice.current.name`, which older builds used as the silent default.
    static func shouldShowOnboarding(usernameChosen: Bool, savedName: String?, deviceName: String) -> Bool {
        if usernameChosen { return false }
        guard let savedName else { return true }
        let trimmed = savedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed == legacyFallbackName { return true }
        let silentDeviceDefault = PeerIdentity.truncateDisplayName(deviceName)
        if !silentDeviceDefault.isEmpty, trimmed == silentDeviceDefault { return true }
        return false
    }
}
