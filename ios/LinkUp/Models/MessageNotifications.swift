import Foundation
import UserNotifications

// NOTIF-1 / LOW-9 (iOS): first-launch order and local message notifications. No wire or protocol change:
// notifications are posted by the app when a MSG arrives over BLE.

// MARK: - First-run order

/// First-launch steps, same order as Android `FirstRunSequencer`: username → notifications → Bluetooth.
/// Bluetooth has no step of its own here: the system prompt appears when the BLE manager starts, which
/// happens only once the sequencer reaches `.done`.
enum FirstRunStep: Equatable, Sendable {
    case username
    case notifications
    /// The notification permission status is still being read; show nothing yet (no BLE prompt either).
    case waiting
    case done
}

enum FirstRunSequencer {
    /// - Parameters:
    ///   - needsUsername: username onboarding (LOW-8) is still pending.
    ///   - notificationStepDone: the explainer card was answered once ("Allow" or "Not now").
    ///   - authStatus: system notification status, `nil` while unknown.
    static func step(
        needsUsername: Bool,
        notificationStepDone: Bool,
        authStatus: AnnouncementNotificationAuthStatus?
    ) -> FirstRunStep {
        if needsUsername { return .username }
        if notificationStepDone { return .done }
        guard let authStatus else { return .waiting }
        // Asked once: only when the system has never asked. Already allowed or denied → straight on.
        return authStatus == .notDetermined ? .notifications : .done
    }

    /// "Notifications are off · Turn on" banner (Settings and Conversations).
    static func showsNotificationsOffBanner(authStatus: AnnouncementNotificationAuthStatus?) -> Bool {
        authStatus == .denied
    }
}

// MARK: - Message notification policy

struct MessageNotificationContent: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
    /// Groups notifications per friend.
    let threadIdentifier: String
    let friendIdHex: String
}

enum MessageNotificationPolicy {
    static let hiddenPreviewBody = "New message"

    struct Input: Equatable, Sendable {
        var msgIdHex: String
        var senderId: Data
        var text: String
        var isOutgoing: Bool
        /// False when the msg_id was already known (dedup, §6.1).
        var isNewMessage: Bool
        /// Display name of the paired friend who sent it, `nil` if the sender is not (or no longer) a friend.
        var friendName: String?
        /// Friend whose chat is on screen, if any.
        var openChatFriendId: Data?
        var appIsActive: Bool
        var authorized: Bool
        var hidePreviews: Bool
        /// "Mute alerts" (Android parity, NotificationPolicy `isMuted`): no message notification at all.
        var muted: Bool = false
    }

    /// The notification to post, or `nil` when none should be shown.
    static func content(for input: Input) -> MessageNotificationContent? {
        guard input.authorized,
              !input.muted,
              input.isNewMessage,
              !input.isOutgoing,
              let friendName = input.friendName else { return nil }
        if input.appIsActive, input.openChatFriendId == input.senderId { return nil }
        let friendHex = input.senderId.hexString
        return MessageNotificationContent(
            identifier: "linkup.msg.\(input.msgIdHex)",
            title: friendName,
            body: input.hidePreviews ? hiddenPreviewBody : input.text,
            threadIdentifier: "linkup.chat.\(friendHex)",
            friendIdHex: friendHex
        )
    }

    /// Organizer announcement (LOW-5) notification: Android `NotificationPolicy.shouldNotifyBroadcast`. The
    /// announcement itself still shows in the app; only the system notification is suppressed when muted.
    static func shouldNotifyAnnouncement(muted: Bool, isDuplicate: Bool) -> Bool {
        !muted && !isDuplicate
    }

    /// "Notifications are off · Turn on" banner: system permission denied (NOTIF-1) or alerts muted in LinkUp
    /// (Android `shouldShowNotificationsOffBanner`: `isMuted` → banner; tapping it unmutes).
    static func showsOffBanner(systemDenied: Bool, muted: Bool) -> Bool {
        systemDenied || muted
    }
}

// MARK: - Posting

protocol MessageNotificationPosting: AnyObject {
    func post(_ content: MessageNotificationContent)
}

final class NoopMessageNotificationPoster: MessageNotificationPosting {
    private(set) var posted: [MessageNotificationContent] = []
    func post(_ content: MessageNotificationContent) {
        posted.append(content)
    }
}

final class UserNotificationMessagePoster: MessageNotificationPosting {
    static let chatRouteValue = "chat"
    static let friendIdUserInfoKey = "linkup.friendId"

    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func post(_ content: MessageNotificationContent) {
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.sound = .default
        note.threadIdentifier = content.threadIdentifier
        note.userInfo = [
            UserNotificationAnnouncementClient.routeUserInfoKey: Self.chatRouteValue,
            Self.friendIdUserInfoKey: content.friendIdHex,
        ]
        center.add(UNNotificationRequest(identifier: content.identifier, content: note, trigger: nil))
    }
}

/// Becomes the notification-center delegate: opens a chat for message notifications and hands everything
/// else (announcements) to the existing announcement client unchanged.
final class LinkUpNotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    private let announcements: UNUserNotificationCenterDelegate?
    var onOpenChat: ((Data) -> Void)?

    init(center: UNUserNotificationCenter = .current(), forwardingTo announcements: UNUserNotificationCenterDelegate?) {
        self.announcements = announcements
        super.init()
        center.delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if (userInfo[UserNotificationAnnouncementClient.routeUserInfoKey] as? String)
            == UserNotificationMessagePoster.chatRouteValue {
            if let hex = userInfo[UserNotificationMessagePoster.friendIdUserInfoKey] as? String,
               let friendId = Data(hexString: hex) {
                DispatchQueue.main.async { [weak self] in
                    self?.onOpenChat?(friendId)
                }
            }
            completionHandler()
            return
        }
        if let announcements,
           announcements.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
            announcements.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }
}
