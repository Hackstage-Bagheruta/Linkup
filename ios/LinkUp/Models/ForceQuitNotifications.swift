import Foundation
import UserNotifications

// NOTIF-2 (iOS): force-quit mitigation. iOS does not relaunch a user-force-quit app for
// Core Bluetooth events, and offline there is no APNs. The best local mitigation is a
// one-per-session local notification scheduled from applicationWillTerminate, plus a
// plain-language tip that tells people not to swipe LinkUp away. See
// docs/research/ios-force-quit.md for the platform facts and the online (APNs) path.

struct ForceQuitNotificationContent: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
}

struct ScheduledForceQuitNotification: Equatable, Sendable {
    let content: ForceQuitNotificationContent
    let triggerInterval: TimeInterval
}

enum ForceQuitNotificationPolicy {
    static let identifier = "linkup.forceQuitReminder"
    /// The process dies quickly after `applicationWillTerminate`; a short trigger lets iOS
    /// deliver the reminder even if the app is gone before `center.add` returns.
    static let triggerInterval: TimeInterval = 1.0

    static func content() -> ForceQuitNotificationContent {
        ForceQuitNotificationContent(
            identifier: identifier,
            title: ReleaseWording.forceQuitNotificationTitle,
            body: ReleaseWording.forceQuitNotificationBody
        )
    }

    static func shouldSchedule(alreadyScheduled: Bool) -> Bool {
        !alreadyScheduled
    }
}

protocol ForceQuitNotificationScheduling: AnyObject {
    func schedule(_ content: ForceQuitNotificationContent, triggerInterval: TimeInterval)
}

/// Test double: records what would be posted and never touches the system notification center.
final class NoopForceQuitNotificationScheduler: ForceQuitNotificationScheduling {
    private(set) var scheduled: [ScheduledForceQuitNotification] = []

    func schedule(_ content: ForceQuitNotificationContent, triggerInterval: TimeInterval) {
        scheduled.append(ScheduledForceQuitNotification(content: content, triggerInterval: triggerInterval))
    }
}

/// Production scheduler. The tap only opens the app (route "reopen"); there is nothing to navigate to.
final class UserNotificationForceQuitScheduler: ForceQuitNotificationScheduling {
    static let reopenRouteValue = "reopen"

    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func schedule(_ content: ForceQuitNotificationContent, triggerInterval: TimeInterval) {
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.sound = .default
        note.userInfo = [
            UserNotificationAnnouncementClient.routeUserInfoKey: Self.reopenRouteValue,
        ]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: triggerInterval, repeats: false)
        // No completion wait: the process is terminating and may die before it runs.
        center.add(UNNotificationRequest(identifier: content.identifier, content: note, trigger: trigger))
    }
}

/// Thread-safe "once per app session" gate. `applicationWillTerminate` runs on the main
/// thread, but the flag is lock-protected so the policy stays testable without an actor hop.
final class ForceQuitNotificationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var didSchedule = false
    private let scheduler: ForceQuitNotificationScheduling

    init(scheduler: ForceQuitNotificationScheduling) {
        self.scheduler = scheduler
    }

    /// Only armed once onboarding is complete (BLE is actually running).
    func enable() {
        lock.lock()
        enabled = true
        lock.unlock()
    }

    var hasScheduled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didSchedule
    }

    func scheduleIfNeeded() {
        lock.lock()
        let shouldSchedule = enabled && ForceQuitNotificationPolicy.shouldSchedule(alreadyScheduled: didSchedule)
        if shouldSchedule {
            didSchedule = true
        }
        lock.unlock()

        guard shouldSchedule else { return }
        scheduler.schedule(
            ForceQuitNotificationPolicy.content(),
            triggerInterval: ForceQuitNotificationPolicy.triggerInterval
        )
    }
}
