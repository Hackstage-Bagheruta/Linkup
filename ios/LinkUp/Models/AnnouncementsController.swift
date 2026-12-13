import CryptoKit
import Foundation
import Security
import UserNotifications

// MARK: - Navigation Destination (LOW-5)

/// Navigation destinations pushed from the Stages tab while keeping the 3-tab layout intact.
public enum StagesDestination: Hashable, Sendable {
    case announcements
}

// MARK: - Local Notification Abstraction (LOW-5)

public enum AnnouncementNotificationAuthStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
}

public struct AnnouncementNotificationPayload: Equatable, Sendable {
    public let identifier: String
    public let title: String
    public let body: String
    public let announcementIdHex: String
    /// Tap route; only `announcements` navigates. Other routes (e.g. LOW-2 `pairing`) just open the app.
    public let route: String

    public init(
        identifier: String,
        title: String,
        body: String,
        announcementIdHex: String,
        route: String = "announcements"
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.announcementIdHex = announcementIdHex
        self.route = route
    }
}

public protocol AnnouncementNotificationClient: AnyObject {
    var onOpenAnnouncements: (() -> Void)? { get set }
    func fetchAuthorizationStatus(completion: @escaping @Sendable (AnnouncementNotificationAuthStatus) -> Void)
    func requestAuthorization(completion: @escaping @Sendable (Bool) -> Void)
    func schedule(_ payload: AnnouncementNotificationPayload, completion: (@Sendable (Error?) -> Void)?)
}

/// Safe no-op client used automatically under XCTest so tests never invoke system permission sheets.
public final class NoopAnnouncementNotificationClient: AnnouncementNotificationClient {
    public var onOpenAnnouncements: (() -> Void)?

    public init() {}

    public func fetchAuthorizationStatus(completion: @escaping @Sendable (AnnouncementNotificationAuthStatus) -> Void) {
        completion(.denied)
    }

    public func requestAuthorization(completion: @escaping @Sendable (Bool) -> Void) {
        completion(false)
    }

    public func schedule(_ payload: AnnouncementNotificationPayload, completion: (@Sendable (Error?) -> Void)?) {
        completion?(nil)
    }
}

/// Production `UNUserNotificationCenter` wrapper for offline verified organizer announcements.
public final class UserNotificationAnnouncementClient: NSObject, AnnouncementNotificationClient, UNUserNotificationCenterDelegate {
    public static let routeUserInfoKey = "linkup.route"
    public static let announcementsRouteValue = "announcements"
    public static let announcementIdUserInfoKey = "linkup.announcementId"

    public var onOpenAnnouncements: (() -> Void)?
    private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        super.init()
        self.center.delegate = self
    }

    public func fetchAuthorizationStatus(completion: @escaping @Sendable (AnnouncementNotificationAuthStatus) -> Void) {
        center.getNotificationSettings { settings in
            let mapped: AnnouncementNotificationAuthStatus
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                mapped = .authorized
            case .notDetermined:
                mapped = .notDetermined
            case .denied:
                mapped = .denied
            @unknown default:
                mapped = .denied
            }
            completion(mapped)
        }
    }

    public func requestAuthorization(completion: @escaping @Sendable (Bool) -> Void) {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            completion(granted)
        }
    }

    public func schedule(_ payload: AnnouncementNotificationPayload, completion: (@Sendable (Error?) -> Void)?) {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default
        content.userInfo = [
            Self.routeUserInfoKey: payload.route,
            Self.announcementIdUserInfoKey: payload.announcementIdHex,
        ]
        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        center.add(request) { error in
            completion?(error)
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if (userInfo[Self.routeUserInfoKey] as? String) == Self.announcementsRouteValue {
            DispatchQueue.main.async { [weak self] in
                self?.onOpenAnnouncements?()
            }
        }
        completionHandler()
    }
}

// MARK: - Key-Gated Organizer Signing (LOW-5, SPEC v1.2 §5.3 & §7)

public struct UnlockedOrganizerSigningKey: Equatable, Sendable {
    public let keyId: UInt8
    public let label: String
    public let publicKey: Data
    public let seed32: Data

    public init(keyId: UInt8, label: String, publicKey: Data, seed32: Data) {
        self.keyId = keyId
        self.label = label
        self.publicKey = publicKey
        self.seed32 = seed32
    }
}

public enum OrganizerComposeError: LocalizedError, Equatable, Sendable {
    case composeLocked
    case invalidSeedFormat
    case untrustedSigningKey
    case emptyMessage
    case messageTooLong(bytes: Int, maxBytes: Int)
    case invalidTTL(UInt16)
    case signingFailed

    public var errorDescription: String? {
        switch self {
        case .composeLocked:
            return "Organizer compose is locked. Unlock a trusted Ed25519 signing key first."
        case .invalidSeedFormat:
            return "Enter a 64-character hex Ed25519 seed (32 bytes)."
        case .untrustedSigningKey:
            return "Seed does not match any trusted public key in org_keys."
        case .emptyMessage:
            return "Announcement text cannot be empty."
        case let .messageTooLong(bytes, maxBytes):
            return "Announcement is \(bytes) UTF-8 bytes (max \(maxBytes))."
        case let .invalidTTL(ttl):
            return "TTL \(ttl)s must be between \(BLEConstants.minTTLSec)s and \(BLEConstants.maxTTLSec)s."
        case .signingFailed:
            return "Failed to sign and verify organizer broadcast frame."
        }
    }
}

public enum OrganizerAnnouncementSigner {
#if DEBUG
    /// RFC 8032 test vector #1 seed matching the debug-only bundled `org_keys.json` `key_id=1`
    /// (same as Android LOW-5). Compiled out of release builds by AUDIT-1.
    public static let demoTestKey1SeedHex = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
    public static let demoTestKey1PublicKeyHex = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
#endif

    /// Returns true only in debug builds when the loaded `keyStore` contains the RFC 8032 Demo
    /// Test Key #1. Release always returns false and ships neither the seed nor the public key.
    public static func hasDemoTestKey1(in keyStore: OrganizerKeyStore) -> Bool {
#if DEBUG
        guard let key1 = keyStore.key(for: 1),
              let expectedPk = Data(hexString: demoTestKey1PublicKeyHex) else {
            return false
        }
        return key1.publicKey == expectedPk
#else
        _ = keyStore
        return false
#endif
    }

    /// Unlocks organizer compose only if `seedHex` derives a public key present in `keyStore`.
    public static func unlockSigningKey(
        seedHex: String,
        in keyStore: OrganizerKeyStore
    ) -> Result<UnlockedOrganizerSigningKey, OrganizerComposeError> {
        let cleaned = seedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleaned.count == 64,
              let seed32 = Data(hexString: cleaned),
              seed32.count == 32,
              let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed32) else {
            return .failure(.invalidSeedFormat)
        }

        let derivedPublicKey = privateKey.publicKey.rawRepresentation
        guard let matched = keyStore.allKeys.first(where: { $0.publicKey == derivedPublicKey }) else {
            return .failure(.untrustedSigningKey)
        }

        return .success(
            UnlockedOrganizerSigningKey(
                keyId: matched.keyId,
                label: matched.label,
                publicKey: matched.publicKey,
                seed32: seed32
            )
        )
    }

    /// Builds, Ed25519-signs, and self-verifies a `SPEC v1.2 §5.3` `BCAST` `.alert` frame.
    public static func makeSignedAlertFrame(
        text: String,
        ttlSec: UInt16 = BLEConstants.defaultMsgTTLSec,
        now: UInt32,
        signingKey: UnlockedOrganizerSigningKey,
        keyStore: OrganizerKeyStore,
        msgId: Data? = nil
    ) -> Result<LinkUpFrame, OrganizerComposeError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyData = Data(trimmed.utf8)
        guard !bodyData.isEmpty else {
            return .failure(.emptyMessage)
        }
        guard bodyData.count <= BLEConstants.maxBcastAlertBodySize else {
            return .failure(.messageTooLong(bytes: bodyData.count, maxBytes: BLEConstants.maxBcastAlertBodySize))
        }
        guard BLEConstants.ttlRange.contains(ttlSec) else {
            return .failure(.invalidTTL(ttlSec))
        }
        guard let trustedKey = keyStore.key(for: signingKey.keyId),
              trustedKey.publicKey == signingKey.publicKey else {
            return .failure(.untrustedSigningKey)
        }

        let resolvedMsgId = msgId ?? generateRandomMsgId()
        let bcastPayload = BroadcastPayload(keyId: signingKey.keyId, kind: .alert, body: bodyData).encode()
        let unsigned = LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: BLEConstants.defaultMaxHops,
            msgId: resolvedMsgId,
            createdAt: now,
            ttlSec: ttlSec,
            srcId: trustedKey.expectedSourceId,
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: bcastPayload,
            signature: nil
        )

        do {
            let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: signingKey.seed32)
            let signature = try privateKey.signature(for: unsigned.signedBytes())
            let signed = LinkUpFrame(
                type: .bcast,
                flags: [],
                hopCount: 0,
                maxHops: BLEConstants.defaultMaxHops,
                msgId: resolvedMsgId,
                createdAt: now,
                ttlSec: ttlSec,
                srcId: trustedKey.expectedSourceId,
                dstId: BLEConstants.broadcastId,
                hopTrace: [],
                payload: bcastPayload,
                signature: signature
            )
            guard case .valid = keyStore.verify(frame: signed) else {
                return .failure(.signingFailed)
            }
            _ = try signed.encode()
            return .success(signed)
        } catch {
            return .failure(.signingFailed)
        }
    }

    private static func generateRandomMsgId() -> Data {
        var bytes = [UInt8](repeating: 0, count: BLEConstants.msgIdLength)
        repeat {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            if status != errSecSuccess {
                for idx in bytes.indices {
                    bytes[idx] = UInt8.random(in: 0...255)
                }
            }
        } while bytes.allSatisfy { $0 == 0 }
        return Data(bytes)
    }
}
