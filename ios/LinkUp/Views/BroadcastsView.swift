import SwiftUI

struct BroadcastsView: View {
    @EnvironmentObject private var appState: AppState
    /// FIELD-MAP (4e3dc1fd): landscape is `verticalSizeClass == .compact`, which is what picks the bottom padding
    /// from the pure policy (`StagesListInsets`, Android `map/StagesListInsets.kt`).
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showingKeySheet = false
    @State private var showingScannerSheet = false

    /// FIELD-MAP (4e3dc1fd): the List|Map sub-mode is owned by `AppState.stagesMapMode` (persisted as part of
    /// `MainTabState`) instead of a view-local `@State`, so it survives rotation, a scene discard and a cold
    /// relaunch — and List -> Map -> List no longer rebuilds the list at the top. This is its read-only view.
    private var viewMode: StagesViewMode {
        appState.stagesMapMode ? .map : .list
    }

    private var viewModeSelection: Binding<StagesViewMode> {
        Binding(
            get: { viewMode },
            set: { appState.setStagesMapMode($0.isMapMode) }
        )
    }

    private var isLandscape: Bool { verticalSizeClass == .compact }

    /// FIELD-MAP (4e3dc1fd): the Stages row to scroll back to, applied once the rows have been laid out (see
    /// `onPreferenceChange`) — a `scrollTo` fired straight from `onAppear` can run before the list has any rows.
    @State private var pendingScrollRestore: String?

    var body: some View {
        NavigationStack(path: $appState.stagesNavigationPath) {
            VStack(spacing: 0) {
                UpNextTicker(items: tickerItems)
                    .padding(.horizontal)
                    .padding(.top, LUSpacing.xs)
                    .padding(.bottom, LUSpacing.s)

                Picker("View", selection: viewModeSelection) {
                    ForEach(StagesViewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)

                switch viewMode {
                case .list:
                    listContent
                case .map:
                    FestivalMapView()
                        .environmentObject(appState)
                }
            }
            .background(LUColor.background.ignoresSafeArea())
            .navigationTitle("STAGES & ALERTS")
            .navigationBarTitleDisplayMode(viewMode == .map ? .inline : .large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: true, compact: true)
                    .accessibilityLabel("Scan code")

                    Button {
                        showingKeySheet = true
                    } label: {
                        Label("Organizer", systemImage: "key.fill")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: false, compact: true)
                    .accessibilityLabel("Organizer")
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingKeySheet) {
                QRPairingSheet()
                    .environmentObject(appState)
                    .luSheetChrome()
            }
            // MEET-1 "Open on map": show the map; FestivalMapView focuses the camera and clears the request.
            .onAppear {
                if appState.mapFocusRequest != nil { appState.setStagesMapMode(true) }
            }
            .onChange(of: appState.mapFocusRequest) { request in
                if request != nil { appState.setStagesMapMode(true) }
            }
            .navigationDestination(for: StagesDestination.self) { destination in
                switch destination {
                case .announcements:
                    AnnouncementsView()
                        .environmentObject(appState)
                }
            }
        }
    }

    /// Ticker copy comes from the live stage records (seeded from `widget-seed.json`),
    /// falling back to the bundled seed so the strip is never empty.
    private var tickerItems: [String] {
        let source = appState.stages.isEmpty ? SharedStageStore.fallbackSeedStages : appState.stages
        var items: [String] = []
        for stage in source {
            items.append("\(stage.stage) · \(stage.act)")
            if let next = stage.next, !next.isEmpty {
                items.append("\(stage.stage) next · \(next)")
            }
        }
        return items
    }

    private var listContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: LUSpacing.l) {
                    if let banner = appState.statusBanner {
                        Label(banner, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassCard(padding: 12)
                    }
                    if let error = appState.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.alert)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassCard(padding: 12)
                    }

                    announcementsEntryCard
                    stagesSection
                }
                .padding(.horizontal)
                .padding(.top, LUSpacing.s)
                // FIELD-MAP (4e3dc1fd): was a flat `.padding(.vertical, LUSpacing.s)`. The bottom is now the pure
                // orientation policy (portrait 20 pt, landscape 20 + 76 pt) so the last Stages card can be scrolled
                // clear of the bottom bar on a short landscape viewport — Android `StagesListInsets` (d01b03c).
                .padding(.bottom, StagesListInsets.scrollBottomPadding(landscape: isLandscape))
                .onPreferenceChange(StagesRowFramePreferenceKey.self) { frames in
                    // Restore first: while a restore is pending the recorded top row is the *pre-scroll* one, so
                    // persisting it would overwrite the anchor before we have scrolled to it. Rows are laid out by
                    // the time a frame arrives, so this is the first moment `scrollTo` can work.
                    if let target = pendingScrollRestore {
                        guard !frames.isEmpty else { return }
                        pendingScrollRestore = nil
                        if frames[target] != nil {
                            DispatchQueue.main.async {
                                proxy.scrollTo(target, anchor: .top)
                            }
                        }
                        return
                    }
                    appState.setStagesScrollAnchor(MainTabState.topVisibleRowId(frames))
                }
            }
            .coordinateSpace(name: StagesListInsets.scrollSpace)
            .onAppear { queueStagesScrollRestore() }
            // Coming back from the Stages map rebuilds the list, so put it back where it was.
            .onChange(of: appState.stagesMapMode) { isMap in
                if !isMap { queueStagesScrollRestore() }
            }
        }
    }

    /// FIELD-MAP (4e3dc1fd): ask for the Stages scroll position in `MainTabState` to be restored. The scroll itself
    /// happens in the `onPreferenceChange` handler above, as soon as the rows report their frames.
    private func queueStagesScrollRestore() {
        pendingScrollRestore = appState.mainTabState.scrollAnchorToRestore
    }

    // MARK: - Dedicated Announcements Entry Card (LOW-5)

    private var announcementsEntryCard: some View {
        NavigationLink(value: StagesDestination.announcements) {
            HStack(spacing: 12) {
                Image(systemName: "megaphone.fill")
                    .font(.title3.weight(.bold))
                    // REDESIGN-3: coral only while something is unread (urgency), green otherwise.
                    .foregroundStyle(appState.unreadAnnouncementsCount > 0 ? LUColor.alert : LUColor.accent)
                    .frame(width: 36, height: 36)
                    .background(
                        appState.unreadAnnouncementsCount > 0 ? LUColor.alertSoft : LUColor.accentSoft,
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Announcements")
                            .font(LUFont.cardTitle)
                            .textCase(.uppercase)
                            .foregroundStyle(LUColor.textPrimary)

                        if appState.unreadAnnouncementsCount > 0 {
                            Text("\(appState.unreadAnnouncementsCount) NEW")
                                .font(LUFont.chip)
                                .textCase(.uppercase)
                                .foregroundStyle(LUColor.onAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(LUColor.alert, in: Capsule())
                        } else if !appState.organizerAlerts.isEmpty {
                            Text("\(appState.organizerAlerts.count)")
                                .luChip()
                        }
                    }

                    if let latest = appState.organizerAlerts.first {
                        Text(latest.text)
                            .font(LUFont.secondary)
                            .foregroundStyle(LUColor.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        // 30f6662a: no key label / key id on release screens.
                        Text("\(ReleaseWording.fromOrganizers) · \(latest.createdAt.formatted(date: .omitted, time: .shortened))")
                            .font(LUFont.mono)
                            .foregroundStyle(LUColor.textTertiary)
                    } else {
                        Text("Official announcements")
                            .font(LUFont.secondary)
                            .foregroundStyle(LUColor.textSecondary)
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(LUColor.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(padding: 14)
            .overlay(alignment: .leading) {
                if appState.unreadAnnouncementsCount > 0 {
                    Capsule()
                        .fill(LUColor.alert)
                        .frame(width: 3)
                        .padding(.vertical, 16)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            appState.unreadAnnouncementsCount > 0
                ? "Announcements, \(appState.unreadAnnouncementsCount) unread"
                : "Announcements"
        )
    }

    // MARK: - Stages Section (§5.4)

    private var stagesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                LUHeading(lead: "", highlight: "Live", trail: "Stages")
                Spacer()
                // CAL-1: the same range as the Radar chip; never a single people number.
                Label(appState.crowdChipText, systemImage: "person.3.fill")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
                    .accessibilityLabel("\(ReleaseWording.crowdEstimateTitle): \(appState.crowdChipText)")
            }

            if appState.stages.isEmpty {
                Text("Waiting for stage updates from the organizers…")
                    .font(.subheadline)
                    .foregroundStyle(LUColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard()
            } else {
                ForEach(Array(appState.stages.enumerated()), id: \.element.id) { index, stage in
                    stageRow(stage: stage, index: index)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(ReleaseWording.stagesFooter)
                Text(ReleaseWording.crowdEstimateDisclaimer)
            }
            .font(.caption)
            .foregroundStyle(LUColor.textTertiary)
        }
    }

    /// FIELD-MAP (4e3dc1fd): one Stages row. `.id(stage.id)` makes it addressable by `ScrollViewReader.scrollTo`;
    /// the `GeometryReader` background reports its rectangle in the scroll view's space so the top visible row can be
    /// persisted (`MainTabState.topVisibleRowId`).
    private func stageRow(stage: StageUpdateRecord, index: Int) -> some View {
        let card = StageCardView(
            stage: stage,
            fallbackPeopleRange: appState.crowdDisplay.rangeText,
            showVerifiedBadge: stage.updatedAt != nil
        )
        .glassCard()

        return Group {
            // REDESIGN-3: the one featured card on Stages (first stage) gets the 7% pink tint.
            if index == 0 {
                card.luFeatured()
            } else {
                card
            }
        }
        .id(stage.id)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: StagesRowFramePreferenceKey.self,
                    value: [stage.id: geo.frame(in: .named(StagesListInsets.scrollSpace))]
                )
            }
        )
    }
}

/// FIELD-MAP (4e3dc1fd): Stages row rectangles in the scroll view's coordinate space (0 = top edge of the viewport).
private struct StagesRowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - UP NEXT ticker

/// Infinite horizontal marquee of stage/act names separated by green ▼.
/// Static (manually scrollable) when Reduce Motion is on.
struct UpNextTicker: View {
    let items: [String]
    var pointsPerSecond: Double = 36

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 10) {
            Text("Up next")
                .font(LUFont.chip)
                .textCase(.uppercase)
                .foregroundStyle(LUColor.onAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(LUColor.accent, in: Capsule())
                .fixedSize()

            // Hidden sizing line gives the strip its Dynamic-Type height; the marquee is overlaid.
            Text("Ag")
                .font(LUFont.label)
                .hidden()
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) { marquee }
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.04),
                            .init(color: .black, location: 0.92),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(LUColor.surface0, in: Capsule())
        .overlay(Capsule().strokeBorder(LUColor.glassStroke, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Up next: " + items.joined(separator: ", "))
    }

    @ViewBuilder
    private var marquee: some View {
        if reduceMotion || rowWidth <= 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                row
            }
        } else {
            TimelineView(.animation) { context in
                let elapsed = context.date.timeIntervalSinceReferenceDate
                let offset = CGFloat((elapsed * pointsPerSecond).truncatingRemainder(dividingBy: Double(rowWidth)))
                HStack(spacing: 0) {
                    row
                    row
                }
                .offset(x: -offset)
            }
        }
    }

    private var row: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(item)
                    .font(LUFont.label)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
                Text("  ▼  ")
                    .font(LUFont.label)
                    .foregroundStyle(LUColor.accent)
            }
        }
        .fixedSize()
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TickerRowWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(TickerRowWidthKey.self) { width in
            if abs(width - rowWidth) > 0.5 { rowWidth = width }
        }
    }
}

private struct TickerRowWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Reusable Stage Card View (Shared by Stages List & Offline 3D Map Sheet)

struct StageCardView: View {
    let stage: StageUpdateRecord
    /// CAL-1 range from the live app state, used when the stored stage record has none.
    let fallbackPeopleRange: String?
    var showVerifiedBadge: Bool = false

    private var displayedRange: String? {
        stage.peopleRange ?? fallbackPeopleRange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stage.stage)
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
                Spacer()
                if let queueMin = stage.queueMin {
                    // CROWD-COLORS: queue chip on the traffic-light scale (<5 / 5–14 / 15–29 / ≥30 min).
                    Label(ReleaseWording.queueWait(minutes: queueMin), systemImage: "clock")
                        .monospacedDigit()
                        .luChip(
                            tint: CrowdScale.color(forQueueMinutes: queueMin),
                            fill: CrowdScale.color(forQueueMinutes: queueMin).opacity(0.16)
                        )
                }
            }

            if showVerifiedBadge {
                Label("Official stage update", systemImage: "checkmark.seal.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    (Text("Now ").foregroundColor(LUColor.textSecondary)
                        + Text(stage.act).foregroundColor(LUColor.textPrimary))
                        .font(.subheadline.weight(.semibold))
                    if let nextAct = stage.next, !nextAct.isEmpty {
                        (Text("▼ ").foregroundColor(LUColor.accent)
                            + Text("Next: \(nextAct)").foregroundColor(LUColor.textSecondary))
                            .font(.caption)
                    }
                }
                Spacer()
            }

            HStack(spacing: 12) {
                if let crowd = stage.crowd {
                    crowdMeter(level: crowd)
                }

                Spacer()

                // Per-stage estimate only when there is one; the section chip covers "no data".
                if let range = displayedRange {
                    // Range only next to the people icon ("800–2,000"), as in the widget; the full sentence
                    // is in the header chip and the accessibility label.
                    Label(range, systemImage: "person.3")
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .luChip()
                        .accessibilityLabel("\(ReleaseWording.crowdEstimateTitle): \(ReleaseWording.peopleRange(range))")
                }
            }
        }
    }

    /// CROWD-COLORS: lit segments all take the current level's colour (green → yellow → orange → red);
    /// the level word uses it too, the rest of the label stays secondary white.
    private func crowdMeter(level: Int) -> some View {
        let clamped = CrowdScale.clampedLevel(level)
        let color = CrowdScale.color(forLevel: clamped)
        return HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { idx in
                Capsule()
                    .fill(idx < clamped ? color : LUColor.glassStroke)
                    .frame(width: 18, height: 8)
            }
            (Text("Crowd: ").foregroundColor(LUColor.textSecondary)
                + Text(CrowdScale.label(forLevel: clamped)).foregroundColor(color))
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ReleaseWording.crowdLevel(clamped))
    }
}
