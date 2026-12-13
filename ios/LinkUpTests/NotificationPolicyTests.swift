import XCTest
@testable import LinkUp

/// NOTIF-1 / LOW-9 (iOS): first-run order and the "notify or not" decision for incoming messages.
final class NotificationPolicyTests: XCTestCase {
    private let friendId = Data(repeating: 0xB2, count: 8)
    private let otherId = Data(repeating: 0xC3, count: 8)

    // MARK: First-run sequencer

    func testUsernameComesFirst() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: true, notificationStepDone: false, authStatus: .notDetermined), .username)
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: true, notificationStepDone: true, authStatus: .authorized), .username)
    }

    func testNotificationsStepAfterUsernameWhenNeverAsked() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: false, authStatus: .notDetermined), .notifications)
    }

    func testWaitsForStatusBeforeDecidingSoBluetoothDoesNotStartEarly() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: false, authStatus: nil), .waiting)
    }

    func testAskedOnlyOnce() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: true, authStatus: .notDetermined), .done,
                       "'Not now' was answered: don't ask again")
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: true, authStatus: nil), .done)
    }

    func testSkipsCardWhenSystemAlreadyDecided() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: false, authStatus: .authorized), .done)
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, notificationStepDone: false, authStatus: .denied), .done)
    }

    func testOffBannerOnlyWhenDenied() {
        XCTAssertTrue(FirstRunSequencer.showsNotificationsOffBanner(authStatus: .denied))
        XCTAssertFalse(FirstRunSequencer.showsNotificationsOffBanner(authStatus: .authorized))
        XCTAssertFalse(FirstRunSequencer.showsNotificationsOffBanner(authStatus: .notDetermined))
        XCTAssertFalse(FirstRunSequencer.showsNotificationsOffBanner(authStatus: nil))
    }

    // MARK: Message notification policy

    private func input(
        outgoing: Bool = false,
        isNew: Bool = true,
        friendName: String? = "Ana",
        openChat: Data? = nil,
        active: Bool = true,
        authorized: Bool = true,
        hidePreviews: Bool = false
    ) -> MessageNotificationPolicy.Input {
        .init(msgIdHex: "8e00000000000001", senderId: friendId, text: "At the main stage", isOutgoing: outgoing,
              isNewMessage: isNew, friendName: friendName, openChatFriendId: openChat, appIsActive: active,
              authorized: authorized, hidePreviews: hidePreviews)
    }

    func testNotifiesForNewMessageFromFriend() throws {
        let content = try XCTUnwrap(MessageNotificationPolicy.content(for: input()))
        XCTAssertEqual(content.title, "Ana")
        XCTAssertEqual(content.body, "At the main stage")
        XCTAssertEqual(content.threadIdentifier, "linkup.chat.b2b2b2b2b2b2b2b2", "grouped per friend")
        XCTAssertEqual(content.friendIdHex, "b2b2b2b2b2b2b2b2")
        XCTAssertEqual(content.identifier, "linkup.msg.8e00000000000001")
    }

    func testNoNotificationForDuplicateOwnOrNonFriend() {
        XCTAssertNil(MessageNotificationPolicy.content(for: input(isNew: false)), "duplicate msg_id")
        XCTAssertNil(MessageNotificationPolicy.content(for: input(outgoing: true)), "own message")
        XCTAssertNil(MessageNotificationPolicy.content(for: input(friendName: nil)), "not / no longer a friend")
        XCTAssertNil(MessageNotificationPolicy.content(for: input(authorized: false)), "permission off")
    }

    func testOpenChatSuppressesOnlyWhileAppIsActive() {
        XCTAssertNil(MessageNotificationPolicy.content(for: input(openChat: friendId, active: true)))
        XCTAssertNotNil(MessageNotificationPolicy.content(for: input(openChat: friendId, active: false)),
                        "chat left open in the background still notifies")
        XCTAssertNotNil(MessageNotificationPolicy.content(for: input(openChat: otherId, active: true)),
                        "another chat is open")
    }

    func testHidePreviews() {
        XCTAssertEqual(MessageNotificationPolicy.content(for: input(hidePreviews: true))?.body, "New message")
        XCTAssertEqual(MessageNotificationPolicy.content(for: input(hidePreviews: true))?.title, "Ana")
    }

    // MARK: Background delivery (LOW-9 part 2)

    func testBackgroundMessageNotifiesEvenIfItsChatWasLeftOpen() {
        let content = MessageNotificationPolicy.content(for: input(openChat: friendId, active: false))
        XCTAssertEqual(content?.title, "Ana")
        XCTAssertEqual(content?.body, "At the main stage")
    }

    func testRestoreIdentifiersAreStableAndDistinct() {
        // Changing these breaks state restoration for installed apps: iOS matches them across launches.
        XCTAssertEqual(LinkUpBLEManager.centralRestoreIdentifier, "org.linkup.app.central")
        XCTAssertEqual(LinkUpBLEManager.peripheralRestoreIdentifier, "org.linkup.app.peripheral")
    }

    func testBackgroundModesDeclared() throws {
        let modes = Bundle(for: AppState.self).object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        // RADAR-3 §3.1: `location` is used only inside the background location window (human-lead decision).
        XCTAssertEqual(Set(try XCTUnwrap(modes)), ["bluetooth-central", "bluetooth-peripheral", "location"])
        let always = Bundle(for: AppState.self).object(forInfoDictionaryKey: "NSLocationAlwaysAndWhenInUseUsageDescription") as? String
        XCTAssertTrue(try XCTUnwrap(always).contains("friends nearby can find you on the radar"))
    }

    // MARK: AppState wiring

    @MainActor
    func testNotificationStepIsPersistedAfterNotNow() {
        let name = "NotificationPolicyTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState(userDefaults: defaults)
        XCTAssertFalse(state.notificationStepDone)
        state.completeNotificationStep(allow: false)
        XCTAssertTrue(state.notificationStepDone)
        XCTAssertTrue(AppState(userDefaults: defaults).notificationStepDone, "asked once, across launches")
    }

    @MainActor
    func testNotificationTapOpensConversationsTabForPairedFriendOnly() {
        let name = "NotificationPolicyTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState(userDefaults: defaults)
        state.openChatFromNotification(friendId)
        XCTAssertNil(state.pendingOpenChatFriendId, "unknown friend: nothing to open")
        XCTAssertEqual(state.selectedTab, .radar)

        state.pairedFriends = [PairedFriend(id: friendId, displayName: "Ana", pairedAt: Date())]
        state.openChatFromNotification(friendId)
        XCTAssertEqual(state.selectedTab, .conversations)
        XCTAssertEqual(state.pendingOpenChatFriendId, friendId)
    }

    @MainActor
    func testOpenChatTracking() {
        let state = AppState(userDefaults: UserDefaults(suiteName: "NotificationPolicyTests-\(UUID().uuidString)")!)
        state.setOpenChat(friendId)
        state.clearOpenChat(otherId)
        XCTAssertEqual(state.openChatFriendId, friendId, "a late onDisappear of another chat keeps the open one")
        state.clearOpenChat(friendId)
        XCTAssertNil(state.openChatFriendId)
    }

    // MARK: Mute alerts (ea27f538 / b491a7dd, Android NotificationPolicy isMuted parity)

    private func mutedInput(muted: Bool, active: Bool = false) -> MessageNotificationPolicy.Input {
        .init(msgIdHex: "8e00000000000001", senderId: friendId, text: "At the main stage", isOutgoing: false,
              isNewMessage: true, friendName: "Ana", openChatFriendId: nil, appIsActive: active,
              authorized: true, hidePreviews: false, muted: muted)
    }

    func testMutedSuppressesMessageNotifications() {
        XCTAssertNotNil(MessageNotificationPolicy.content(for: mutedInput(muted: false)))
        XCTAssertNil(MessageNotificationPolicy.content(for: mutedInput(muted: true)), "muted: no notification")
        XCTAssertNil(MessageNotificationPolicy.content(for: mutedInput(muted: true, active: true)))
    }

    func testMutedDefaultsToFalseInTheInput() {
        let legacy = MessageNotificationPolicy.Input(
            msgIdHex: "8e00000000000002", senderId: friendId, text: "hi", isOutgoing: false, isNewMessage: true,
            friendName: "Ana", openChatFriendId: nil, appIsActive: false, authorized: true, hidePreviews: false
        )
        XCTAssertFalse(legacy.muted)
        XCTAssertNotNil(MessageNotificationPolicy.content(for: legacy))
    }

    func testAnnouncementNotificationRespectsMuteAndDedup() {
        XCTAssertTrue(MessageNotificationPolicy.shouldNotifyAnnouncement(muted: false, isDuplicate: false))
        XCTAssertFalse(MessageNotificationPolicy.shouldNotifyAnnouncement(muted: true, isDuplicate: false))
        XCTAssertFalse(MessageNotificationPolicy.shouldNotifyAnnouncement(muted: false, isDuplicate: true))
        XCTAssertFalse(MessageNotificationPolicy.shouldNotifyAnnouncement(muted: true, isDuplicate: true))
    }

    func testOffBannerWhenDeniedOrMuted() {
        XCTAssertFalse(MessageNotificationPolicy.showsOffBanner(systemDenied: false, muted: false))
        XCTAssertTrue(MessageNotificationPolicy.showsOffBanner(systemDenied: true, muted: false))
        XCTAssertTrue(MessageNotificationPolicy.showsOffBanner(systemDenied: false, muted: true))
        XCTAssertTrue(MessageNotificationPolicy.showsOffBanner(systemDenied: true, muted: true))
    }

    @MainActor
    func testAppStateMuteAlertsDefaultOffPersistsAndShowsBanner() throws {
        let suite = "org.linkup.tests.mutealerts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppState(userDefaults: defaults)
        XCTAssertFalse(app.muteAlerts, "off by default")
        let bannerBefore = app.showsNotificationsOffBanner
        app.muteAlerts = true
        XCTAssertTrue(app.showsNotificationsOffBanner, "muted → 'Notifications are off · Turn on' banner")
        XCTAssertTrue(AppState(userDefaults: defaults).muteAlerts, "survives a relaunch")
        app.muteAlerts = false
        XCTAssertEqual(app.showsNotificationsOffBanner, bannerBefore)
        XCTAssertFalse(AppState(userDefaults: defaults).muteAlerts)
    }
}
