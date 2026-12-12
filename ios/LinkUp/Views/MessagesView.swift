import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct MessagesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingPairingSheet = false
    @State private var showingScannerSheet = false
    @State private var friendPendingDeletion: PairedFriend?
    @State private var friendPendingRemoval: PairedFriend?
    @State private var openFriendIds: [Data] = []

    var body: some View {
        NavigationStack(path: $openFriendIds) {
            Group {
                if appState.pairedFriends.isEmpty {
                    emptyState
                } else {
                    List {
                        if appState.showsNotificationsOffBanner {
                            Section {
                                NotificationsOffBanner()
                            }
                            .listRowBackground(LUColor.surface1)
                        }

                        if let banner = appState.statusBanner {
                            Section {
                                Label(banner, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(LUColor.accent)
                            }
                            .listRowBackground(LUColor.surface1)
                        }

                        if let pairingBanner = appState.pairingStatusBanner,
                           pairingBanner != appState.statusBanner {
                            Section {
                                Label(pairingBanner, systemImage: "person.2.wave.2.fill")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                            }
                        }

                        if let responder = appState.activeResponderPrompt, responder.userConfirmed {
                            Section {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Waiting for \(responder.peerDisplayName) to confirm…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        if appState.hasStaleBondWarning {
                            Section {
                                Label(
                                    "Bluetooth pairing reset needed — forget this device in Settings → Bluetooth so replies can send.",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(LUColor.alert)
                            }
                            .listRowBackground(LUColor.surface1)
                        }

                        if let pairingBanner = appState.pairingStatusBanner {
                Label(pairingBanner, systemImage: "person.2.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(.blue)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            if let error = appState.errorMessage {
                            Section {
                                Label(error, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(LUColor.alert)
                            }
                            .listRowBackground(LUColor.surface1)
                        }

                        // bed618ec: only friends with messages; "Delete conversation" removes the row.
                        Section {
                            if appState.conversationRows.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("No conversations yet")
                                        .font(.headline)
                                        .foregroundStyle(LUColor.textPrimary)
                                    Text("Pick a friend below to start chatting.")
                                        .font(.subheadline)
                                        .foregroundStyle(LUColor.textSecondary)
                                }
                                .padding(.vertical, 2)
                                .listRowBackground(LUColor.surface1)
                            }
                            ForEach(appState.conversationRows) { friend in
                                NavigationLink(value: friend.id) {
                                    friendRow(friend)
                                }
                                .listRowBackground(LUColor.surface1)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    // Not `role: .destructive`: the row only goes away after confirmation.
                                    Button {
                                        friendPendingDeletion = friend
                                    } label: {
                                        Label("Delete conversation", systemImage: "trash")
                                    }
                                    .tint(LUColor.alert)
                                    // LOW-3: no `role: .destructive` either, so the row is only removed after confirmation.
                                    Button {
                                        friendPendingRemoval = friend
                                    } label: {
                                        Label("Remove friend", systemImage: "person.badge.minus")
                                    }
                                    .tint(LUColor.alert)
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        friendPendingDeletion = friend
                                    } label: {
                                        Label("Delete conversation", systemImage: "trash")
                                    }
                                    Button(role: .destructive) {
                                        friendPendingRemoval = friend
                                    } label: {
                                        Label("Remove friend", systemImage: "person.badge.minus")
                                    }
                                }
                            }
                        } header: {
                            // REDESIGN-3: white heading + one green word, same as every screen.
                            LUHeading(lead: "Recent", highlight: "Conversations")
                            .textCase(nil)
                            .padding(.bottom, LUSpacing.xs)
                        }

                        // Paired friends without messages, so a chat can be started (again).
                        if !appState.friendsWithoutConversation.isEmpty {
                            Section {
                                ForEach(appState.friendsWithoutConversation) { friend in
                                    NavigationLink(value: friend.id) {
                                        friendRow(friend)
                                    }
                                    .listRowBackground(LUColor.surface1)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button {
                                            friendPendingRemoval = friend
                                        } label: {
                                            Label("Remove friend", systemImage: "person.badge.minus")
                                        }
                                        .tint(LUColor.alert)
                                    }
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            friendPendingRemoval = friend
                                        } label: {
                                            Label("Remove friend", systemImage: "person.badge.minus")
                                        }
                                    }
                                }
                            } header: {
                                LUHeading(lead: "", highlight: "Friends")
                                .textCase(nil)
                                .padding(.bottom, LUSpacing.xs)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .deleteConversationConfirmation(friend: $friendPendingDeletion) { friend in
                        appState.deleteConversation(with: friend.id)
                    }
                    .removeFriendConfirmation(friend: $friendPendingRemoval) { friend, deleteMessages in
                        appState.removeFriend(friend.id, deleteMessages: deleteMessages)
                    }
                }
            }
            .background(LUColor.background.ignoresSafeArea())
            .luGlow() // the one glow on this screen: pink (people)
            .navigationTitle("CONVERSATIONS")
            // LOW-3: close any open chat whose friend was removed (from the list, the chat menu or
            // anywhere else) by dropping that id from the value-based navigation path.
            .onChange(of: appState.pairedFriends.map(\.id)) { pairedIds in
                openFriendIds = Self.prunedPath(openFriendIds, pairedIds: pairedIds)
            }
            // NOTIF-1: a message-notification tap opens that chat.
            .onChange(of: appState.pendingOpenChatFriendId) { friendId in
                guard let friendId else { return }
                openFriendIds = [friendId]
                appState.pendingOpenChatFriendId = nil
            }
            .onAppear {
                if let friendId = appState.pendingOpenChatFriendId {
                    openFriendIds = [friendId]
                    appState.pendingOpenChatFriendId = nil
                }
            }
            .navigationDestination(for: Data.self) { friendId in
                if let friend = appState.pairedFriends.first(where: { $0.id == friendId }) {
                    FriendChatView(friend: friend)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        showingPairingSheet = true
                    } label: {
                        Label("My code", systemImage: "qrcode")
                    }
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingPairingSheet) {
                QRPairingSheet()
                    .environmentObject(appState)
            }
            .sheet(
                isPresented: Binding(
                    get: { appState.activeInitiatorPairing != nil },
                    set: { if !$0 { appState.cancelInitiatorPairing() } }
                )
            ) {
                if let session = appState.activeInitiatorPairing {
                    InitiatorPairingSheet(session: session)
                        .environmentObject(appState)
                        .presentationDetents([.medium])
                        .presentationDragIndicator(.visible)
                }
            }
            .responderPairingPromptAlert(appState: appState)
        }
    }

    /// Keeps only the path entries whose friend is still paired (LOW-3), preserving order.
    static func prunedPath(_ path: [Data], pairedIds: [Data]) -> [Data] {
        let paired = Set(pairedIds)
        return path.filter { paired.contains($0) }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 48))
                .foregroundStyle(LUColor.violet)
            LUHeading(lead: "No", highlight: "Friends", trail: "yet")
            Text("Scan a friend's LinkUp code to start chatting – no signal needed. Chats work without signal: messages hop through phones nearby.")
                .font(.subheadline)
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            if let pairingBanner = appState.pairingStatusBanner {
                Label(pairingBanner, systemImage: "person.2.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(.blue)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            if let error = appState.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(LUColor.alert)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            HStack(spacing: 12) {
                Button {
                    showingScannerSheet = true
                } label: {
                    Label("Scan code", systemImage: "qrcode.viewfinder")
                }
                .pillButton(primary: true)

                Button {
                    showingPairingSheet = true
                } label: {
                    Label("My code", systemImage: "qrcode")
                }
                .pillButton(primary: false)
            }
        }
        .padding()
    }

    private func friendRow(_ friend: PairedFriend) -> some View {
        let thread = appState.messages(for: friend)
        let lastMessage = thread.last
        let nearbyPeer = appState.discoveredPeers.first { $0.userId == friend.id }

        return HStack(spacing: 12) {
            FriendAvatar(name: friend.displayName)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(friend.displayName)
                        .font(.headline)
                        .foregroundStyle(LUColor.textPrimary)
                    if let peer = nearbyPeer {
                        // Live distance stays green (tokens.md rule 2). CAL-2 band words; meters only inside Very close.
                        Text(peer.proximityText)
                            .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
                    }
                    Spacer()
                    if let last = lastMessage {
                        Text(last.createdAt, style: .time)
                            .font(.caption2)
                            .foregroundStyle(LUColor.textSecondary)
                    }
                }

                if let last = lastMessage {
                    HStack(spacing: 4) {
                        if let state = appState.deliveryState(of: last) {
                            DeliveryStatusIcon(state: state)
                                .font(.caption)
                                .foregroundStyle(FriendChatView.statusColor(state))
                                .accessibilityLabel(state.title)
                        }
                        Text(last.text)
                            .font(.subheadline)
                            .foregroundStyle(LUColor.textSecondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("Tap to start a chat")
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Friend Chat Thread

private struct FriendChatView: View {
    @EnvironmentObject private var appState: AppState
    let friend: PairedFriend
    @State private var draftText: String = ""
    @State private var friendPendingDeletion: PairedFriend?
    @State private var friendPendingRemoval: PairedFriend?

    private var byteCount: Int {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }

    private var canSend: Bool {
        byteCount >= 1 && byteCount <= 280
    }

    var body: some View {
        VStack(spacing: 0) {
            if appState.hasStaleBondWarning || appState.staleBondPeerIds.contains(friend.id) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(LUColor.alert)
                    Text("Messages stuck on Sending? Open Settings → Bluetooth, forget this phone, then try again.")
                        .font(.caption)
                        .foregroundStyle(LUColor.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(LUColor.alertSoft)
                Divider()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(appState.messages(for: friend)) { message in
                            messageBubble(message)
                                .id(message.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: appState.messages(for: friend).count) { _ in
                    if let lastId = appState.messages(for: friend).last?.id {
                        withAnimation {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()
            composeBar
        }
        .background(LUColor.background.ignoresSafeArea())
        .navigationTitle(friend.displayName)
        .onAppear { appState.setOpenChat(friend.id) }
        .onDisappear { appState.clearOpenChat(friend.id) }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // REDESIGN-3: the friend's pink avatar ring keeps a small pink dose on every chat.
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    FriendAvatar(name: friend.displayName, size: 28)
                    Text(friend.displayName)
                        .font(LUFont.cardTitle)
                        .foregroundStyle(LUColor.textPrimary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        friendPendingDeletion = friend
                    } label: {
                        Label("Delete conversation", systemImage: "trash")
                    }
                    Button(role: .destructive) {
                        friendPendingRemoval = friend
                    } label: {
                        Label("Remove friend", systemImage: "person.badge.minus")
                    }
                } label: {
                    Label("Conversation options", systemImage: "ellipsis.circle")
                }
            }
        }
        .deleteConversationConfirmation(friend: $friendPendingDeletion) { friend in
            appState.deleteConversation(with: friend.id)
        }
        .removeFriendConfirmation(friend: $friendPendingRemoval) { friend, deleteMessages in
            appState.removeFriend(friend.id, deleteMessages: deleteMessages)
        }
    }

    private func messageBubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.isOutgoing { Spacer(minLength: 40) }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                Text(message.text)
                    .font(.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    // REDESIGN-3: own bubble = surface2 + 1pt green hairline; incoming = surface1.
                    // (Green, not pink: pink on this screen is reserved for the avatar and Delivered ✓✓.)
                    .background(
                        message.isOutgoing ? LUColor.surface2 : LUColor.surface1,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(message.isOutgoing ? LUColor.accent.opacity(0.55) : LUColor.glassStroke, lineWidth: 1)
                    )
                    .foregroundStyle(LUColor.textPrimary)

                if message.isOutgoing {
                    // MSG-STATUS: re-evaluated every 30 s so "Not delivered" appears when the TTL runs out.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        deliveryStatusLine(message, now: context.date)
                    }
                } else {
                    // 30f6662a: release shows how it arrived in plain words; the id-level hop trace is debug-only.
                    Label(incomingPathText(message), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                }
            }

            if !message.isOutgoing { Spacer(minLength: 40) }
        }
    }

    private func incomingPathText(_ message: ChatMessage) -> String {
        #if DEBUG
        return appState.formatHopTrace(srcId: message.senderId, hopTrace: message.hopTrace)
        #else
        return ReleaseWording.relayPath(relays: message.hopTrace.count)
        #endif
    }

    /// Secondary text after "Delivered": "via 2 phones" in release, the id-level receipt trace in debug.
    private func deliveredDetail(_ message: ChatMessage) -> String? {
        let trace = message.receiptTrace ?? []
        #if DEBUG
        return appState.formatHopTrace(srcId: friend.id, hopTrace: trace)
        #else
        return trace.isEmpty ? nil : ReleaseWording.relayPath(relays: trace.count).lowercased()
        #endif
    }

    @ViewBuilder
    private func deliveryStatusLine(_ message: ChatMessage, now: Date) -> some View {
        let state = appState.deliveryState(of: message, now: now) ?? .sending
        HStack(spacing: 4) {
            DeliveryStatusIcon(state: state)
            switch state {
            case .delivered:
                // How the receipt came back stays as secondary detail ("via 2 phones").
                Text(state.title).foregroundColor(LUColor.violet)
                    + Text(deliveredDetail(message).map { " · " + $0 } ?? "")
                    .foregroundColor(LUColor.textSecondary)
            case .notDelivered:
                Text(state.title)
                Button("Retry") {
                    appState.retryMessage(message)
                }
                .font(.caption2.weight(.bold))
                .buttonStyle(.borderless)
                .accessibilityHint("Sends this message again")
            case .sending, .sent:
                Text(state.title)
            }
        }
        .font(.caption2)
        .foregroundStyle(Self.statusColor(state))
        .accessibilityElement(children: .combine)
    }

    static func statusColor(_ state: MessageDeliveryState) -> Color {
        switch state {
        case .sending, .sent: return LUColor.textSecondary
        case .delivered: return LUColor.violet // REDESIGN-3: pink ✓✓
        case .notDelivered: return LUColor.alert
        }
    }

    private var composeBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                TextField("Message \(friend.displayName)…", text: $draftText, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)

                Button {
                    if appState.sendMessage(to: friend, text: draftText) {
                        draftText = ""
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(LUColor.accent)
                }
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.4)
            }

            HStack {
                Text(byteCount > 280 ? "Message is too long." : "You'll see when your message is delivered")
                    .font(.caption2)
                    .foregroundStyle(byteCount > 280 ? LUColor.alert : LUColor.textSecondary)
                Spacer()
                #if DEBUG
                Text("\(byteCount)/280 B")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(byteCount > 280 ? LUColor.alert : LUColor.textSecondary)
                #endif
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(LUColor.surface0)
    }
}

// MARK: - Delete Conversation Confirmation (LOW-7)

private struct DeleteConversationConfirmation: ViewModifier {
    @Binding var friend: PairedFriend?
    let onConfirm: (PairedFriend) -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Delete conversation with \(friend?.displayName ?? "")?",
            isPresented: Binding(
                get: { friend != nil },
                set: { if !$0 { friend = nil } }
            ),
            presenting: friend
        ) { target in
            Button("Delete", role: .destructive) {
                onConfirm(target)
                friend = nil
            }
            Button("Cancel", role: .cancel) {
                friend = nil
            }
        } message: { target in
            Text("This deletes all messages with \(target.displayName) from this phone only.")
        }
    }
}

private extension View {
    func deleteConversationConfirmation(
        friend: Binding<PairedFriend?>,
        onConfirm: @escaping (PairedFriend) -> Void
    ) -> some View {
        modifier(DeleteConversationConfirmation(friend: friend, onConfirm: onConfirm))
    }
}

// MARK: - Remove Friend Confirmation (LOW-3)

private struct RemoveFriendConfirmation: ViewModifier {
    @Binding var friend: PairedFriend?
    /// Called with the friend and whether their local messages should be deleted too.
    let onConfirm: (PairedFriend, Bool) -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Remove \(friend?.displayName ?? "")?",
            isPresented: Binding(
                get: { friend != nil },
                set: { if !$0 { friend = nil } }
            ),
            presenting: friend
        ) { target in
            Button("Remove and delete messages", role: .destructive) {
                onConfirm(target, true)
                friend = nil
            }
            Button("Remove, keep messages") {
                onConfirm(target, false)
                friend = nil
            }
            Button("Cancel", role: .cancel) {
                friend = nil
            }
        } message: { _ in
            Text("They will no longer be your friend on this phone. You can add them again by scanning their QR code.")
        }
    }
}

private extension View {
    func removeFriendConfirmation(
        friend: Binding<PairedFriend?>,
        onConfirm: @escaping (PairedFriend, Bool) -> Void
    ) -> some View {
        modifier(RemoveFriendConfirmation(friend: friend, onConfirm: onConfirm))
    }
}

// MARK: - Delivery status icon (MSG-STATUS + REDESIGN-3)

/// Status glyph; "Delivered" is a double check (✓✓) drawn from two SF Symbol checkmarks.
private struct DeliveryStatusIcon: View {
    let state: MessageDeliveryState

    var body: some View {
        if state == .delivered {
            HStack(spacing: -5) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
            .fontWeight(.bold)
        } else {
            Image(systemName: state.symbolName)
        }
    }
}

// MARK: - Friend Avatar (REDESIGN-2)

/// Initial-letter avatar for a friend: violet letter on `violetSoft` with a thin violet ring.
private struct FriendAvatar: View {
    let name: String
    var size: CGFloat = 40

    private var initial: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
    }

    var body: some View {
        Text(initial)
            .font(size < 36 ? .footnote.weight(.heavy) : LUFont.cardTitle)
            .foregroundStyle(LUColor.violet)
            .frame(width: size, height: size)
            .background(LUColor.violetSoft, in: Circle())
            .overlay(Circle().strokeBorder(LUColor.violet.opacity(0.45), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

// MARK: - LOW-2 v1.3 Mutual Pairing SAS Views

private struct ResponderPairingPromptModifier: ViewModifier {
    @ObservedObject var appState: AppState

    func body(content: Content) -> some View {
        let pendingPrompt: InboundPairingPrompt? = {
            guard let prompt = appState.activeResponderPrompt, !prompt.userConfirmed else {
                return nil
            }
            return prompt
        }()

        content.alert(
            "Add Friend?",
            isPresented: Binding(
                get: { pendingPrompt != nil },
                set: { if !$0 { appState.declineResponderSAS() } }
            ),
            presenting: pendingPrompt
        ) { _ in
            Button("Codes Match") {
                appState.confirmResponderSAS()
            }
            Button("Decline", role: .cancel) {
                appState.declineResponderSAS()
            }
        } message: { prompt in
            Text(
                "\(prompt.peerDisplayName) (fp \(prompt.peerFingerprint8)) wants to add you.\nCompare the code with the phone of the person in front of you:\n\n\(prompt.sasCode)"
            )
        }
    }
}

private extension View {
    func responderPairingPromptAlert(appState: AppState) -> some View {
        modifier(ResponderPairingPromptModifier(appState: appState))
    }
}

private struct InitiatorPairingSheet: View {
    @EnvironmentObject private var appState: AppState
    let session: OutboundPairingSession

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let sasCode = session.sasCode {
                    if session.userConfirmed {
                        ProgressView()
                            .scaleEffect(1.2)
                        Text("Pending — waiting for \(session.peerDisplayName) to confirm…")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(sasCode)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "person.2.badge.key.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.tint)
                        Text("Compare the code with the phone of the person in front of you:")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Text(sasCode)
                            .font(.system(size: 40, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                        Text("\(session.peerDisplayName) · fp \(session.peerFingerprint8)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            Button("Cancel", role: .cancel) {
                                appState.cancelInitiatorPairing()
                            }
                            .buttonStyle(.bordered)

                            Button {
                                appState.confirmInitiatorSAS()
                            } label: {
                                Label("Codes Match", systemImage: "checkmark.circle.fill")
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text("Connecting to \(session.peerDisplayName)…")
                        .font(.headline)
                    Text("Waiting for \(session.peerDisplayName)'s phone to respond over Bluetooth.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if session.sasCode == nil || session.userConfirmed {
                    Button("Cancel", role: .cancel) {
                        appState.cancelInitiatorPairing()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .navigationTitle("Add \(session.peerDisplayName)")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - QR Pairing & URI Import Sheet

struct QRPairingSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var nameInput: String = ""
    @State private var uriInput: String = ""
    @State private var feedbackMessage: String?
    @State private var isFeedbackError: Bool = false
    @State private var showingScanner: Bool = false
    @State private var useLegacyV1QR: Bool = false

    private var activeQRURI: String {
        useLegacyV1QR ? appState.ownPairingURI : appState.ownPairingV2URI
    }

    private var nameByteCount: Int { UsernameValidator.byteCount(nameInput) }

    private var isNameInputValid: Bool {
        if case .success = UsernameValidator.validate(nameInput) { return true }
        return false
    }

    /// Inline error for non-empty invalid input (empty just disables Save).
    private var nameError: String? {
        guard case .failure(let error) = UsernameValidator.validate(nameInput), error != .empty else { return nil }
        return error.message
    }

    private let ciContext = CIContext()

    var body: some View {
        NavigationStack {
            Form {
                Section("Show this code to a friend") {
                    VStack(spacing: 12) {
                        if let qrImage = generateQRCode(from: activeQRURI) {
                            // Quiet zone stays white for scanners; pink corner brackets mark the QR (REDESIGN-3).
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 210, height: 210)
                                .padding(10)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                                .padding(8)
                                .overlay(
                                    LUCornerBrackets(length: 30, radius: 14)
                                        .stroke(LUColor.violet, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                )
                        }

                        #if DEBUG
                        // 30f6662a: the raw pairing URI is a developer detail; release shows only the QR + copy button.
                        Text(activeQRURI)
                            .font(.caption2.monospaced())
                            .foregroundStyle(LUColor.textSecondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                        #endif

                        Button {
                            UIPasteboard.general.string = activeQRURI
                            feedbackMessage = "Invite link copied."
                            isFeedbackError = false
                        } label: {
                            Label("Copy invite link", systemImage: "doc.on.doc")
                        }
                        .pillButton(primary: false)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)

                    Toggle("Older version (v1 QR)", isOn: $useLegacyV1QR)
                        .font(.subheadline)
                }

                Section {
                    HStack {
                        TextField("Display name", text: $nameInput)
                        Button("Save") {
                            switch appState.updateDisplayName(nameInput) {
                            case .success:
                                nameInput = appState.displayName
                                feedbackMessage = "Updated display name to \(appState.displayName)."
                                isFeedbackError = false
                            case .failure(let error):
                                feedbackMessage = error.message
                                isFeedbackError = true
                            }
                        }
                        .disabled(!isNameInputValid)
                    }
                    #if DEBUG
                    let showNameStatusRow = true
                    #else
                    let showNameStatusRow = nameError != nil || nameByteCount > UsernameValidator.maxBytes
                    #endif
                    if showNameStatusRow {
                    HStack {
                        if let nameError {
                            Text(nameError)
                                .font(.caption)
                                .foregroundStyle(LUColor.alert)
                        } else if nameByteCount > UsernameValidator.maxBytes {
                            Text("Choose a shorter name")
                                .font(.caption)
                                .foregroundStyle(LUColor.alert)
                        }
                        Spacer()
                        #if DEBUG
                        Text("\(nameByteCount)/\(UsernameValidator.maxBytes) B")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(nameByteCount > UsernameValidator.maxBytes ? LUColor.alert : LUColor.textSecondary)
                        #endif
                    }
                    }
                } header: {
                    Text("My display name")
                } footer: {
                    Text("Friends who already scanned your code will see the new name the next time you're nearby.")
                }

                Section("Import link") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("Scan a LinkUp code", systemImage: "qrcode.viewfinder")
                            .fontWeight(.semibold)
                    }

                    TextField("Paste an invite link", text: $uriInput, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)

                    HStack {
                        Button("Paste link") {
                            if let clip = UIPasteboard.general.string {
                                uriInput = clip
                            }
                        }
                        .pillButton(primary: false, compact: true)

                        Spacer()

                        Button("Import link") {
                            let result = appState.handleURIString(uriInput)
                            switch result {
                            case .success(let message):
                                feedbackMessage = message
                                isFeedbackError = false
                                uriInput = ""
                            case .failure:
                                feedbackMessage = appState.errorMessage
                                    ?? "That link didn't work. Ask your friend to show their LinkUp code again."
                                isFeedbackError = true
                            }
                        }
                        .pillButton(primary: true, compact: true)
                        .disabled(uriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let feedbackMessage {
                        Label(
                            feedbackMessage,
                            systemImage: isFeedbackError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(isFeedbackError ? LUColor.alert : LUColor.accent)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(LUColor.background.ignoresSafeArea())
            .luGlow() // the one glow on this sheet: pink behind the QR
            .tint(LUColor.accent)
            .navigationTitle("My LinkUp code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                nameInput = appState.displayName
                appState.refreshPairingV2Token()
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .responderPairingPromptAlert(appState: appState)
        }
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
