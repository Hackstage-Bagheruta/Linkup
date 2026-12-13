import CoreLocation
import MapLibre
import SwiftUI
import UIKit

// MARK: - Location Permission Helper (My Location Only — No Friends on Map)

private final class MapLocationController: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    @Published var authorizationStatus: CLAuthorizationStatus
    @Published var lastCoordinate: CLLocationCoordinate2D?

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    func requestLocationAccessAndUpdate() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            break
        }
    }

    func stopUpdating() {
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        DispatchQueue.main.async { [weak self] in
            self?.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                manager.startUpdatingLocation()
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let coord = locations.last?.coordinate else { return }
        DispatchQueue.main.async { [weak self] in
            self?.lastCoordinate = coord
        }
    }
}

// MARK: - FestivalMapView (Offline 3D MapLibre View)

struct FestivalMapView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var locationController = MapLocationController()
    @State private var document: FestivalMapDocument?
    @State private var loadError: String?
    @State private var is3D: Bool = true
    @State private var showUserLocation: Bool = false
    /// P1 (11a6cd45, audit be1b09e0 §4.2 item 5): the map used to `break` silently after a Location denial.
    /// Now the tap raises this notice, which carries the shared Settings card and a fallback line.
    @State private var showsLocationDeniedNotice = false
    @State private var recenterToken: Int = 0
    @State private var userCenterToken: Int = 0
    @State private var selectedFeature: FestivalMapFeature?
    /// LOW-6: Report picker, tapped report, organizer list.
    @State private var showingReportPicker = false
    @State private var selectedIssueReport: IssueReportSelection?
    @State private var showingOrganizerReports = false

    /// HEAT-2: the v1 zone heatmap exists for Nibiru only (VENUE-HALO: hidden when the venue has no heatmap).
    private var venueHasZoneHeatmap: Bool {
        appState.heatZones != nil && appState.activeVenueHasHeatmap
    }

    private var showsHeatmap: Bool {
        appState.showsHeatmapLayer && venueHasZoneHeatmap
    }

    /// HEAT-GRID v2: the ~50 m cell layer is drawn at ANY venue with a fresh grid snapshot (Android parity).
    private var hasHeatGrid: Bool { appState.heatGridSnapshot != nil }

    private var showsHeatGrid: Bool {
        appState.showsHeatmapLayer && hasHeatGrid
    }

    var body: some View {
        ZStack {
            if let document {
                MapLibreCanvasRepresentable(
                    document: document,
                    isDarkMode: colorScheme == .dark,
                    is3D: is3D,
                    showsUserLocation: showUserLocation && locationController.isAuthorized,
                    recenterToken: recenterToken,
                    userCenterToken: userCenterToken,
                    userCoordinate: locationController.lastCoordinate,
                    focusRequest: appState.mapFocusRequest,
                    issueReports: appState.issueReportPins,
                    heatZones: appState.heatZones?.zones ?? [],
                    heatmapLevels: showsHeatmap ? appState.heatmapZoneLevels : [],
                    heatGridCells: showsHeatGrid ? (appState.heatGridSnapshot?.cells ?? []) : [],
                    assistedPosition: appState.assistedOwnPosition,
                    onSelectFeature: { feature in
                        selectedFeature = feature
                    },
                    onSelectIssueReport: { id in
                        selectedIssueReport = IssueReportSelection(id: id)
                    },
                    onFocusApplied: { token in
                        if appState.mapFocusRequest?.token == token {
                            appState.mapFocusRequest = nil
                        }
                    }
                )
                .ignoresSafeArea(edges: .bottom)

                floatingControlsOverlay(for: document)
            } else if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "map.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("Offline Map Unavailable")
                        .font(.headline)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))
            } else {
                ProgressView("Loading offline festival map…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if document == nil && loadError == nil {
                loadMapDocument(for: appState.activeVenue)
            }
        }
        .onChange(of: appState.activeVenue.id) { _ in
            selectedFeature = nil
            loadMapDocument(for: appState.activeVenue)
        }
        .onChange(of: locationController.authorizationStatus) { status in
            // P1 (audit be1b09e0 §5.2/§5.4): the answer activates the feature immediately (no restart), and a
            // denial raises the shared card instead of leaving the button dead.
            switch PermissionOutcome.from(location: status) {
            case .granted:
                showsLocationDeniedNotice = false
                showUserLocation = true
                userCenterToken += 1
            case .denied, .restricted:
                showsLocationDeniedNotice = true
            case .notDetermined:
                break
            }
        }
        .onDisappear {
            locationController.stopUpdating()
        }
        .sheet(item: $selectedFeature) { feature in
            MapFeatureDetailSheet(feature: feature)
                .environmentObject(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingReportPicker) {
            IssueReportPickerSheet()
                .environmentObject(appState)
                .presentationDetents([.large])
        }
        .sheet(item: $selectedIssueReport) { selection in
            IssueReportDetailSheet(reportId: selection.id)
                .environmentObject(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingOrganizerReports) {
            IssueReportOrganizerListSheet()
                .environmentObject(appState)
        }
    }

    // MARK: - LOW-6 Report controls

    private var issueReportControls: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if appState.canResolveIssueReports {
                Button {
                    showingOrganizerReports = true
                } label: {
                    Label("Reports (\(appState.issueReportPins.count))", systemImage: "list.bullet.rectangle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .accessibilityIdentifier("report.organizerList")
            }

            Button {
                showingReportPicker = true
            } label: {
                Label("Report", systemImage: "exclamationmark.bubble.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(IssueReportStyle.orange, in: Capsule())
            }
            .disabled(appState.issueReportAvailability != .ready)
            .opacity(appState.issueReportAvailability == .ready ? 1 : 0.5)
            .accessibilityHint("Report an issue at your current position")
            .accessibilityIdentifier("report.open")

            if let message = appState.issueReportAvailability.message {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
    }

    // MARK: - Floating Controls & Attribution

    private func floatingControlsOverlay(for document: FestivalMapDocument) -> some View {
        VStack {
            HStack(alignment: .top) {
                Menu {
                    Button {
                        appState.selectManualVenue(nil)
                    } label: {
                        if appState.manualVenueId == nil {
                            Label("Auto (GPS)", systemImage: "checkmark")
                        } else {
                            Label("Auto (GPS)", systemImage: "location")
                        }
                    }
                    Divider()
                    ForEach(appState.venueCatalog.venues) { venue in
                        Button {
                            appState.selectManualVenue(venue.id)
                        } label: {
                            if appState.manualVenueId == venue.id {
                                Label(venue.name, systemImage: "checkmark")
                            } else {
                                Text(venue.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "map.fill")
                        Text(appState.activeVenue.name)
                        if appState.activeVenueSelection.mode == .autoGPS {
                            Image(systemName: "location.fill")
                                .font(.caption2)
                        }
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                }
                .accessibilityIdentifier("map.venuePicker")

                Spacer()

                VStack(spacing: 10) {
                    Button {
                        is3D.toggle()
                    } label: {
                        Text(is3D ? "3D" : "2D")
                            .font(.caption.weight(.bold))
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel(is3D ? "Switch to 2D map" : "Switch to 3D map")

                    Button {
                        recenterToken += 1
                    } label: {
                        Image(systemName: "scope")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Recenter venue")

                    Button {
                        showUserLocation = true
                        locationController.requestLocationAccessAndUpdate()
                        if locationController.isAuthorized {
                            userCenterToken += 1
                        } else if PermissionGuidance.uiState(
                            for: PermissionOutcome.from(location: locationController.authorizationStatus)
                        ) != .ask {
                            // Already denied or restricted: say so instead of doing nothing (the not-determined
                            // case is the OS prompt itself; `.onChange` below handles the answer).
                            showsLocationDeniedNotice = true
                        }
                    } label: {
                        Image(systemName: (showUserLocation && locationController.isAuthorized) ? "location.fill" : "location")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Show my location")

                    if venueHasZoneHeatmap || hasHeatGrid {
                        HeatmapToggleButton(isOn: $appState.showsHeatmapLayer)
                    }
                }
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            Spacer()

            HStack(alignment: .bottom) {
                if showsHeatmap || showsHeatGrid {
                    // Grid timestamp first, then the zone snapshot (Android `refreshHeatChrome`).
                    HeatmapLegend(updatedAt: appState.heatGridSnapshot.map {
                        Date(timeIntervalSince1970: TimeInterval($0.snapshotAt))
                    } ?? appState.heatmapUpdatedAt)
                        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                }
                Spacer()
                issueReportControls
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            // P1: the Location denial notice (dismissible, keeps the 3D map fully usable).
            locationDeniedNotice
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            HStack {
                Text(document.metadata.attribution)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
    }

    /// P1 (11a6cd45): the "Show my location" denial state. The map, stages, crowd levels and reports keep
    /// working; only the own-position dot needs Location, and Settings is the only way back (never offered for
    /// a restriction, which Settings cannot lift).
    @ViewBuilder
    private var locationDeniedNotice: some View {
        let outcome = PermissionOutcome.from(location: locationController.authorizationStatus)
        let state = PermissionGuidance.uiState(for: outcome)
        if showsLocationDeniedNotice, state == .needsSettings || state == .blocked {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    PermissionSettingsCard(kind: .location, outcome: outcome, compact: true)
                    Button {
                        showsLocationDeniedNotice = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(LUColor.textSecondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss location notice")
                    .accessibilityIdentifier("map.locationNotice.dismiss")
                }
                if let fallback = PermissionCopy.fallbackHint(for: .location) {
                    Text(fallback)
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                }
            }
            .accessibilityIdentifier("map.locationNotice")
        }
    }

    private func loadMapDocument(for venue: VenueEntry) {
        do {
            let loaded = try FestivalMapDocument.loadBundled(geojsonFilename: venue.geojson)
            try loaded.validate()
            loadError = nil
            document = loaded
        } catch {
            loadError = error.localizedDescription
        }
    }
}

// MARK: - Feature / Stage Tap Detail Sheet

private struct MapFeatureDetailSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let feature: FestivalMapFeature
    @State private var showingMeetingComposer = false

    private var matchedStage: StageUpdateRecord? {
        guard let stageName = feature.matchedStageName else { return nil }
        return appState.stages.first {
            $0.stage.caseInsensitiveCompare(stageName) == .orderedSame
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if feature.properties.kind == .stage {
                    if let stage = matchedStage {
                        StageCardView(
                            stage: stage,
                            fallbackPeopleRange: appState.crowdDisplay.rangeText,
                            showVerifiedBadge: stage.updatedAt != nil
                        )
                        .padding()
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    } else {
                        StageCardView(
                            stage: StageUpdateRecord(
                                stage: feature.matchedStageName ?? feature.displayName,
                                act: "Schedule pending",
                                next: nil,
                                queueMin: nil,
                                crowd: nil
                            ),
                            fallbackPeopleRange: appState.crowdDisplay.rangeText,
                            showVerifiedBadge: false
                        )
                        .padding()
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    }
                } else {
                    poiDetailCard
                }

                meetingPointActionSection

                Spacer()
            }
            .padding()
            .navigationTitle(feature.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showingMeetingComposer) {
                POIMeetingSheet(poiName: feature.displayName, place: MeetLink.Target(feature: feature)) {
                    dismiss()
                }
                .environmentObject(appState)
                .luSheetChrome()
            }
        }
    }

    private var meetingPointActionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showingMeetingComposer = true
            } label: {
                Label("Meet here · Send to a friend", systemImage: "paperplane.fill")
                    .frame(maxWidth: .infinity)
            }
            .pillButton(primary: true)
            .accessibilityLabel("Send meeting point for \(feature.displayName)")

            Text("Sends an offline message with this place on the festival map. Your own location is never shared.")
                .font(.caption)
                .foregroundStyle(LUColor.textSecondary)
        }
    }

    private var poiDetailCard: some View {
        let kind = feature.properties.kind
        let tintColor = Color(uiColor: UIColor(hexString: kind.hexColor))

        return HStack(spacing: 14) {
            Image(systemName: kind.sfSymbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(tintColor, in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 6) {
                Text(feature.displayName)
                    .font(.headline)

                HStack(spacing: 8) {
                    Text(kind.displayTitle)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(tintColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(tintColor)

                    if feature.resolvedHeightMeters > 0 {
                        Text(String(format: "%.1f m", feature.resolvedHeightMeters))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - POI Meeting Message Composer Sheet (task 10e71343)

private struct POIMeetingSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller: POIMeetingDraftController
    let onSent: () -> Void

    init(poiName: String, place: MeetLink.Target?, onSent: @escaping () -> Void) {
        _controller = StateObject(wrappedValue: POIMeetingDraftController(poiName: poiName, place: place))
        self.onSent = onSent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LUSpacing.l) {
                    if let error = controller.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.alert)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassCard(padding: 12)
                    }

                    if appState.pairedFriends.isEmpty {
                        noFriendsCard
                    } else {
                        recipientSection
                        messageSection
                        actionButtons
                    }
                }
                .padding()
            }
            .background(LUColor.background.ignoresSafeArea())
            .navigationTitle("MEETING POINT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        controller.cancelDraft()
                        dismiss()
                    }
                    .foregroundStyle(LUColor.textSecondary)
                }
            }
            .confirmationDialog(
                "Send this message?",
                isPresented: $controller.isConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button("Send message") {
                    let sent = controller.confirmAndSend(pairedFriends: appState.pairedFriends) { friend, text in
                        appState.sendMessage(to: friend, text: text)
                    }
                    if sent {
                        appState.statusBanner = "Meeting message sent to \(controller.lastSentRecipientName ?? "friend")."
                        dismiss()
                        onSent()
                    }
                }
                Button("Cancel", role: .cancel) {
                    controller.cancelConfirmation()
                }
            } message: {
                if let friend = controller.selectedFriend(in: appState.pairedFriends) {
                    Text("To \(friend.displayName): \"\(controller.trimmedMessage)\"")
                }
            }
        }
    }

    private var noFriendsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("No friends added yet", systemImage: "person.2.slash")
                .font(LUFont.cardTitle)
                .foregroundStyle(LUColor.textPrimary)

            Text("Scan a friend's LinkUp code in Conversations, then come back here to send \"\(controller.poiName)\" as a meeting point.")
                .font(LUFont.secondary)
                .foregroundStyle(LUColor.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    private var recipientSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CHOOSE A FRIEND")
                .font(LUFont.chip)
                .foregroundStyle(LUColor.textSecondary)

            ForEach(appState.sortedPairedFriends) { friend in
                let isSelected = controller.selectedFriendId == friend.id
                Button {
                    controller.selectedFriendId = friend.id
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? LUColor.accent : LUColor.textTertiary)
                        Text(friend.displayName)
                            .font(LUFont.bodyEmphasis)
                            .foregroundStyle(LUColor.textPrimary)
                        Spacer()
                    }
                    .padding(12)
                    .background(
                        isSelected ? LUColor.accentSoft : LUColor.surface1,
                        in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                            .stroke(isSelected ? LUColor.accent : LUColor.glassStroke, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .glassCard()
    }

    private var messageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MESSAGE (EDITABLE)")
                    .font(LUFont.chip)
                    .foregroundStyle(LUColor.textSecondary)
                Spacer()
                Text("\(controller.trimmedUTF8ByteCount)/\(BLEConstants.maxMsgPayloadSize)")
                    .font(LUFont.mono)
                    .foregroundStyle(
                        controller.trimmedUTF8ByteCount > BLEConstants.maxMsgPayloadSize
                            ? LUColor.alert
                            : LUColor.textSecondary
                    )
            }

            TextField("Write your message…", text: $controller.messageText, axis: .vertical)
                .lineLimit(2...5)
                .foregroundStyle(LUColor.textPrimary)
                .padding(12)
                .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                        .stroke(LUColor.glassStroke, lineWidth: 1)
                )

            Text("Selected place: \(controller.poiName) · Your own location is never shared.")
                .font(.caption2)
                .foregroundStyle(LUColor.textTertiary)
        }
        .glassCard()
    }

    private var actionButtons: some View {
        Button {
            controller.requestConfirmation(pairedFriends: appState.pairedFriends)
        } label: {
            Label("Send message", systemImage: "paperplane.fill")
                .frame(maxWidth: .infinity)
        }
        .pillButton(primary: true)
        .disabled(!controller.canRequestConfirmation(pairedFriends: appState.pairedFriends))
    }
}

// MARK: - MEET-1 focus pin

private final class MeetFocusAnnotation: MLNPointAnnotation {
    init(title: String, coordinate: CLLocationCoordinate2D) {
        super.init()
        self.title = title
        self.coordinate = coordinate
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }
}

/// Pink pin with the place name above it; drawn above the POI labels.
private final class MeetFocusAnnotationView: MLNAnnotationView {
    init(annotation: MeetFocusAnnotation, reuseIdentifier: String) {
        super.init(reuseIdentifier: reuseIdentifier)
        self.annotation = annotation
        frame = CGRect(x: 0, y: 0, width: 160, height: 74)
        centerOffset = CGVector(dx: 0, dy: -37)
        layer.zPosition = 1000

        let label = PaddedLabel()
        label.text = annotation.title ?? "Meeting point"
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        label.backgroundColor = UIColor(red: 1.0, green: 0.22, blue: 0.53, alpha: 1)
        label.layer.cornerRadius = 9
        label.layer.masksToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false

        let pin = UIImageView(image: UIImage(systemName: "mappin.circle.fill"))
        pin.tintColor = UIColor(red: 1.0, green: 0.22, blue: 0.53, alpha: 1)
        pin.preferredSymbolConfiguration = .init(pointSize: 30, weight: .bold)
        pin.backgroundColor = .white
        pin.layer.cornerRadius = 17
        pin.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(pin)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
            label.heightAnchor.constraint(equalToConstant: 26),
            pin.bottomAnchor.constraint(equalTo: bottomAnchor),
            pin.centerXAnchor.constraint(equalTo: centerXAnchor),
            pin.widthAnchor.constraint(equalToConstant: 34),
            pin.heightAnchor.constraint(equalToConstant: 34),
        ])
        accessibilityLabel = "Meeting point: \(annotation.title ?? "")"
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    private final class PaddedLabel: UILabel {
        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.insetBy(dx: 8, dy: 0))
        }

        override var intrinsicContentSize: CGSize {
            let size = super.intrinsicContentSize
            return CGSize(width: size.width + 16, height: size.height)
        }
    }
}

// MARK: - LOW-6 report dots

struct IssueReportSelection: Identifiable, Equatable {
    let id: Data
}

private final class IssueReportAnnotation: MLNPointAnnotation {
    let pin: IssueReportPin

    init(pin: IssueReportPin) {
        self.pin = pin
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude)
        title = pin.category.label
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Orange dot with the category icon; red with a "!" badge once Confirmed.
private final class IssueReportAnnotationView: MLNAnnotationView {
    init(annotation: IssueReportAnnotation) {
        super.init(reuseIdentifier: nil)
        self.annotation = annotation
        let pin = annotation.pin
        let size: CGFloat = 34
        frame = CGRect(x: 0, y: 0, width: size + 8, height: size + 8)
        layer.zPosition = 900

        let dot = UIView(frame: CGRect(x: 4, y: 4, width: size, height: size))
        dot.backgroundColor = pin.isConfirmed
            ? UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1)
            : UIColor(red: 1.0, green: 0.52, blue: 0.0, alpha: 1)
        dot.layer.cornerRadius = size / 2
        dot.layer.borderWidth = 2
        dot.layer.borderColor = UIColor.white.cgColor
        dot.layer.shadowColor = UIColor.black.cgColor
        dot.layer.shadowOpacity = 0.3
        dot.layer.shadowRadius = 3
        dot.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(dot)

        let icon = UIImageView(image: UIImage(systemName: pin.category.symbol))
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.frame = dot.bounds.insetBy(dx: 8, dy: 8)
        dot.addSubview(icon)

        if pin.isConfirmed {
            let badge = UILabel(frame: CGRect(x: size - 8, y: 0, width: 16, height: 16))
            badge.text = "!"
            badge.textAlignment = .center
            badge.font = .systemFont(ofSize: 12, weight: .heavy)
            badge.textColor = UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1)
            badge.backgroundColor = .white
            badge.layer.cornerRadius = 8
            badge.layer.masksToBounds = true
            addSubview(badge)
        }

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "Report: \(pin.category.label), \(pin.confirmationsText) confirmed\(pin.isConfirmed ? ", Confirmed" : "")"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - LOC-ASSIST "approximate, via nearby friends"

private final class AssistedPositionAnnotation: MLNPointAnnotation {
    let estimate: LocAssist.Estimate

    init(estimate: LocAssist.Estimate) {
        self.estimate = estimate
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: estimate.latitude, longitude: estimate.longitude)
        title = LocAssistWording.label
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

enum LocAssistWording {
    /// Spec text (LOC-ASSIST.md): caption, annotation title and accessibility label are all this one string.
    static let label = "Approximate position, via nearby friends"

    /// Accessibility value: how wide the circle is.
    static func accuracyValue(_ e: LocAssist.Estimate) -> String {
        "within about \(Int(e.accuracyM.rounded())) m"
    }
}

/// Hollow grey-violet dot with a caption: visibly NOT the precise GPS blue dot.
private final class AssistedPositionAnnotationView: MLNAnnotationView {
    static let tint = UIColor(red: 0.55, green: 0.45, blue: 0.85, alpha: 1)

    init(annotation: AssistedPositionAnnotation) {
        super.init(reuseIdentifier: nil)
        self.annotation = annotation
        frame = CGRect(x: 0, y: 0, width: 200, height: 46)
        centerOffset = CGVector(dx: 0, dy: 12)
        layer.zPosition = 950

        let dot = UIView(frame: CGRect(x: 92, y: 0, width: 16, height: 16))
        dot.backgroundColor = .white
        dot.layer.cornerRadius = 8
        dot.layer.borderWidth = 3
        dot.layer.borderColor = Self.tint.cgColor
        addSubview(dot)

        let label = UILabel(frame: CGRect(x: 0, y: 20, width: 200, height: 22))
        label.text = LocAssistWording.label
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        label.backgroundColor = Self.tint.withAlphaComponent(0.9)
        label.layer.cornerRadius = 8
        label.layer.masksToBounds = true
        addSubview(label)

        isAccessibilityElement = true
        accessibilityLabel = LocAssistWording.label
        accessibilityValue = LocAssistWording.accuracyValue(annotation.estimate)
        accessibilityIdentifier = "map.assistedPosition"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - MapLibre UIViewRepresentable

private final class FestivalPointAnnotation: MLNPointAnnotation {
    let feature: FestivalMapFeature

    init(feature: FestivalMapFeature, coordinate: CLLocationCoordinate2D) {
        self.feature = feature
        super.init()
        self.coordinate = coordinate
        self.title = feature.displayName
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class FestivalAnnotationView: MLNAnnotationView {
    private let containerView = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()

    init(reuseIdentifier: String?, feature: FestivalMapFeature) {
        super.init(reuseIdentifier: reuseIdentifier)
        setupViews()
        configure(with: feature)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        containerView.layer.cornerRadius = 11
        containerView.layer.borderWidth = 1
        containerView.layer.borderColor = UIColor.white.withAlphaComponent(0.75).cgColor
        containerView.layer.shadowColor = UIColor.black.cgColor
        containerView.layer.shadowOpacity = 0.25
        containerView.layer.shadowRadius = 3
        containerView.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(containerView)

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        containerView.addSubview(iconView)

        titleLabel.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        containerView.addSubview(titleLabel)
    }

    func configure(with feature: FestivalMapFeature) {
        let kind = feature.properties.kind
        let tint = UIColor(hexString: kind.hexColor)
        containerView.backgroundColor = tint.withAlphaComponent(0.92)
        iconView.image = UIImage(systemName: kind.sfSymbol)
        titleLabel.text = feature.displayName

        let iconSize: CGFloat = 13
        let hPad: CGFloat = 7
        let vPad: CGFloat = 4
        let spacing: CGFloat = 4

        titleLabel.sizeToFit()
        let labelWidth = min(titleLabel.bounds.width, 130)
        let totalWidth = hPad + iconSize + spacing + labelWidth + hPad
        let totalHeight = max(iconSize, titleLabel.bounds.height) + vPad * 2

        bounds = CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
        containerView.frame = bounds
        iconView.frame = CGRect(x: hPad, y: (totalHeight - iconSize) / 2, width: iconSize, height: iconSize)
        titleLabel.frame = CGRect(
            x: hPad + iconSize + spacing,
            y: (totalHeight - titleLabel.bounds.height) / 2,
            width: labelWidth,
            height: titleLabel.bounds.height
        )
    }
}

private struct MapLibreCanvasRepresentable: UIViewRepresentable {
    let document: FestivalMapDocument
    let isDarkMode: Bool
    let is3D: Bool
    let showsUserLocation: Bool
    let recenterToken: Int
    let userCenterToken: Int
    let userCoordinate: CLLocationCoordinate2D?
    let focusRequest: MapFocusRequest?
    let issueReports: [IssueReportPin]
    /// HEAT-2: zone polygons and their levels; an empty `heatmapLevels` hides the layer.
    let heatZones: [HeatZone]
    let heatmapLevels: [HeatmapZoneLevel]
    /// HEAT-GRID v2: verified ~50 m cells to draw; empty hides the grid layer.
    var heatGridCells: [HeatGrid.PayloadCell] = []
    /// LOC-ASSIST (0fff0301): my approximate position from nearby friends (no usable GPS), local only.
    var assistedPosition: LocAssist.Estimate? = nil
    let onSelectFeature: (FestivalMapFeature) -> Void
    let onSelectIssueReport: (Data) -> Void
    let onFocusApplied: (UUID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(document: document, onSelectFeature: onSelectFeature)
    }

    func makeUIView(context: Context) -> MLNMapView {
        let styleURL = Self.writeOfflineStyleJSON(isDarkMode: isDarkMode)
        let mapView = MLNMapView(frame: .zero, styleURL: styleURL)
        mapView.delegate = context.coordinator
        mapView.allowsTilting = true
        mapView.allowsRotating = true
        mapView.allowsZooming = true
        mapView.allowsScrolling = true
        mapView.logoView.isHidden = true
        mapView.attributionButton.isHidden = true
        mapView.showsUserLocation = showsUserLocation

        let tapRecognizer = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleMapTap(_:))
        )
        tapRecognizer.cancelsTouchesInView = false
        mapView.addGestureRecognizer(tapRecognizer)

        context.coordinator.mapView = mapView
        context.coordinator.currentIs3D = is3D
        context.coordinator.currentIsDarkMode = isDarkMode
        context.coordinator.lastRecenterToken = recenterToken
        context.coordinator.lastUserCenterToken = userCenterToken
        return mapView
    }

    func updateUIView(_ mapView: MLNMapView, context: Context) {
        let coordinator = context.coordinator
        mapView.showsUserLocation = showsUserLocation

        if coordinator.document != document {
            coordinator.updateDocument(document, on: mapView, is3D: is3D)
        }

        if coordinator.currentIsDarkMode != isDarkMode {
            coordinator.currentIsDarkMode = isDarkMode
            coordinator.updateBackgroundColor(on: mapView, isDarkMode: isDarkMode)
        }

        if coordinator.currentIs3D != is3D {
            coordinator.currentIs3D = is3D
            coordinator.updatePitch(on: mapView, is3D: is3D, animated: true)
        }

        if coordinator.lastRecenterToken != recenterToken {
            coordinator.lastRecenterToken = recenterToken
            coordinator.recenterToVenue(on: mapView, is3D: is3D, animated: true)
        }

        // LOW-6: orange report dots.
        coordinator.onSelectIssueReport = onSelectIssueReport
        coordinator.syncIssueReports(issueReports, on: mapView)

        // HEAT-2: crowd heatmap fill (applied now, or once the style finished loading).
        coordinator.syncHeatmap(zones: heatZones, levels: heatmapLevels, on: mapView)
        coordinator.syncHeatGrid(heatGridCells, on: mapView)

        // LOC-ASSIST: "approximate, via nearby friends" dot + accuracy circle (never the GPS blue dot).
        coordinator.syncAssistedPosition(assistedPosition, on: mapView)

        // MEET-1: "Open on map" focus (applied now, or once the style finished loading).
        coordinator.onFocusApplied = onFocusApplied
        if let focusRequest, coordinator.lastFocusToken != focusRequest.token {
            coordinator.lastFocusToken = focusRequest.token
            coordinator.pendingFocus = focusRequest
            coordinator.applyPendingFocusIfReady(on: mapView, is3D: is3D)
        }

        if coordinator.lastUserCenterToken != userCenterToken {
            coordinator.lastUserCenterToken = userCenterToken
            if let coord = userCoordinate {
                let cam = mapView.camera
                cam.centerCoordinate = coord
                cam.pitch = CGFloat(is3D ? FestivalMapPalette.defaultPitchDegrees : FestivalMapPalette.flatPitchDegrees)
                mapView.setCamera(cam, animated: true)
            }
        }
    }

    /// Writes a 100%-offline MapLibre v8 style JSON (empty sources, zero glyphs/sprites/tile URLs).
    private static func writeOfflineStyleJSON(isDarkMode: Bool) -> URL {
        let bgHex = isDarkMode ? FestivalMapPalette.darkBackgroundHex : FestivalMapPalette.lightBackgroundHex
        let styleJSON = """
        {
          "version": 8,
          "name": "LinkUp Offline Festival Style",
          "sources": {},
          "layers": [
            {
              "id": "festival-bg",
              "type": "background",
              "paint": {
                "background-color": "\(bgHex)"
              }
            }
          ]
        }
        """
        let filename = isDarkMode ? "linkup-offline-style-dark.json" : "linkup-offline-style-light.json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try? Data(styleJSON.utf8).write(to: url, options: .atomic)
        return url
    }

    final class Coordinator: NSObject, MLNMapViewDelegate {
        var document: FestivalMapDocument
        let onSelectFeature: (FestivalMapFeature) -> Void
        weak var mapView: MLNMapView?
        var currentIs3D: Bool = true
        var currentIsDarkMode: Bool = false
        var lastRecenterToken: Int = 0
        var lastUserCenterToken: Int = 0
        var lastFocusToken: UUID?
        var pendingFocus: MapFocusRequest?
        var onFocusApplied: ((UUID) -> Void)?
        var onSelectIssueReport: ((Data) -> Void)?
        private var issueReportAnnotations: [Data: IssueReportAnnotation] = [:]
        private var venueAnnotations: [FestivalPointAnnotation] = []
        private var focusAnnotation: MeetFocusAnnotation?
        private var interactiveLayerIds: Set<String> = []
        private var didConfigureLayers: Bool = false
        private var heatmapZones: [HeatZone] = []
        private var heatmapLevels: [HeatmapZoneLevel] = []
        private var appliedHeatmapLevels: [HeatmapZoneLevel]?
        private var heatGridCells: [HeatGrid.PayloadCell] = []
        private var appliedHeatGridCells: [HeatGrid.PayloadCell]?

        init(document: FestivalMapDocument, onSelectFeature: @escaping (FestivalMapFeature) -> Void) {
            self.document = document
            self.onSelectFeature = onSelectFeature
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            guard !didConfigureLayers else { return }
            didConfigureLayers = true

            do {
                let sanitized = try document.sanitizedFeatureCollectionData()
                let shape = try MLNShape(data: sanitized, encoding: String.Encoding.utf8.rawValue)
                let source = MLNShapeSource(identifier: "festival-map", shape: shape, options: nil)
                style.addSource(source)

                // 1. Extruded 3D polygons per kind
                for kind in FestivalFeatureKind.polygonExtrusionKinds {
                    let layerId = "extrusion-\(kind.rawValue)"
                    let layer = MLNFillExtrusionStyleLayer(identifier: layerId, source: source)
                    layer.predicate = NSPredicate(format: "kind == %@", kind.rawValue)
                    layer.fillExtrusionColor = NSExpression(forConstantValue: UIColor(hexString: kind.hexColor))
                    layer.fillExtrusionHeight = NSExpression(forKeyPath: "height_m")
                    layer.fillExtrusionBase = NSExpression(forConstantValue: 0)
                    layer.fillExtrusionOpacity = NSExpression(forConstantValue: FestivalMapPalette.fillExtrusionOpacity)
                    style.addLayer(layer)
                    if kind != .area {
                        interactiveLayerIds.insert(layerId)
                    }
                }

                // 2. Solid walkways (`path`)
                let pathLayer = MLNLineStyleLayer(identifier: "line-path", source: source)
                pathLayer.predicate = NSPredicate(format: "kind == %@", FestivalFeatureKind.path.rawValue)
                pathLayer.lineColor = NSExpression(forConstantValue: UIColor(hexString: FestivalFeatureKind.path.hexColor))
                pathLayer.lineWidth = NSExpression(forConstantValue: 4.0)
                pathLayer.lineCap = NSExpression(forConstantValue: "round")
                pathLayer.lineJoin = NSExpression(forConstantValue: "round")
                style.addLayer(pathLayer)

                // 3. Dashed perimeter fence (`fence`)
                let fenceLayer = MLNLineStyleLayer(identifier: "line-fence", source: source)
                fenceLayer.predicate = NSPredicate(format: "kind == %@", FestivalFeatureKind.fence.rawValue)
                fenceLayer.lineColor = NSExpression(forConstantValue: UIColor(hexString: FestivalFeatureKind.fence.hexColor))
                fenceLayer.lineWidth = NSExpression(forConstantValue: 2.0)
                fenceLayer.lineDashPattern = NSExpression(forConstantValue: [4, 3])
                style.addLayer(fenceLayer)

                // 4. Point circles (`wc`, `medical`, `info`, `entrance`, `exit`, `charging`, `water`)
                for kind in FestivalFeatureKind.pointCircleKinds {
                    let layerId = "point-\(kind.rawValue)"
                    let layer = MLNCircleStyleLayer(identifier: layerId, source: source)
                    layer.predicate = NSPredicate(format: "kind == %@", kind.rawValue)
                    layer.circleColor = NSExpression(forConstantValue: UIColor(hexString: kind.hexColor))
                    layer.circleRadius = NSExpression(forConstantValue: 7.0)
                    layer.circleStrokeColor = NSExpression(forConstantValue: UIColor.white)
                    layer.circleStrokeWidth = NSExpression(forConstantValue: 1.5)
                    style.addLayer(layer)
                    interactiveLayerIds.insert(layerId)
                }

                // 5. Native SF Symbol + UILabel point annotations (zero network font glyph PBFs)
                let annotations: [FestivalPointAnnotation] = document.features.compactMap { feature in
                    guard feature.shouldDisplayLabelAnnotation,
                          let coord = feature.geometry.centroidCoordinate else {
                        return nil
                    }
                    return FestivalPointAnnotation(feature: feature, coordinate: coord)
                }
                if !annotations.isEmpty {
                    venueAnnotations = annotations
                    mapView.addAnnotations(annotations)
                }
            } catch {
                // Keep empty offline canvas cleanly if GeoJSON parsing fails.
            }

            recenterToVenue(on: mapView, is3D: currentIs3D, animated: false)
            applyPendingFocusIfReady(on: mapView, is3D: currentIs3D)
            applyHeatmap(on: mapView)
            applyHeatGrid(on: mapView)
            applyAssistedCircle(on: mapView)
        }

        // MARK: LOC-ASSIST approximate own position

        static let assistSourceId = "loc-assist-circle"
        static let assistFillLayerId = "loc-assist-fill"
        private var assistedPosition: LocAssist.Estimate?
        private var assistAnnotation: AssistedPositionAnnotation?

        func syncAssistedPosition(_ estimate: LocAssist.Estimate?, on mapView: MLNMapView) {
            guard estimate != assistedPosition else { return }
            assistedPosition = estimate
            if let old = assistAnnotation {
                mapView.removeAnnotation(old)
                assistAnnotation = nil
            }
            if let estimate {
                let a = AssistedPositionAnnotation(estimate: estimate)
                assistAnnotation = a
                mapView.addAnnotation(a)
            }
            applyAssistedCircle(on: mapView)
        }

        /// Accuracy circle as a 48-gon fill (metres → degrees on the local tangent plane).
        private func applyAssistedCircle(on mapView: MLNMapView) {
            guard didConfigureLayers, let style = mapView.style else { return }
            var shapes: [MLNShape] = []
            if let e = assistedPosition {
                let n = 48
                let dLat = e.accuracyM / 111_320.0
                let dLon = e.accuracyM / (111_320.0 * max(0.01, cos(e.latitude * .pi / 180)))
                var coords = (0...n).map { i -> CLLocationCoordinate2D in
                    let a = Double(i) / Double(n) * 2 * .pi
                    return CLLocationCoordinate2D(latitude: e.latitude + dLat * sin(a), longitude: e.longitude + dLon * cos(a))
                }
                shapes.append(MLNPolygonFeature(coordinates: &coords, count: UInt(coords.count)))
            }
            let shape = MLNShapeCollectionFeature(shapes: shapes)
            if let source = style.source(withIdentifier: Self.assistSourceId) as? MLNShapeSource {
                source.shape = shape
            } else {
                let source = MLNShapeSource(identifier: Self.assistSourceId, shape: shape, options: nil)
                style.addSource(source)
                let fill = MLNFillStyleLayer(identifier: Self.assistFillLayerId, source: source)
                fill.fillColor = NSExpression(forConstantValue: AssistedPositionAnnotationView.tint)
                fill.fillOpacity = NSExpression(forConstantValue: 0.18)
                fill.fillOutlineColor = NSExpression(forConstantValue: AssistedPositionAnnotationView.tint)
                style.addLayer(fill)
            }
        }

        static let heatmapSourceId = "heatmap-zones"
        static let heatmapFillLayerId = "heatmap-fill"

        /// HEAT-2: keeps the requested zones/levels and applies them when the style is ready.
        func syncHeatmap(zones: [HeatZone], levels: [HeatmapZoneLevel], on mapView: MLNMapView) {
            heatmapZones = zones
            heatmapLevels = levels
            applyHeatmap(on: mapView)
        }

        /// One semi-transparent fill layer above the map layers (annotations stay on top).
        private func applyHeatmap(on mapView: MLNMapView) {
            guard didConfigureLayers, let style = mapView.style, appliedHeatmapLevels != heatmapLevels else { return }
            appliedHeatmapLevels = heatmapLevels
            let shape = MLNShapeCollectionFeature(shapes: HeatmapStyle.features(zones: heatmapZones, levels: heatmapLevels))
            if let source = style.source(withIdentifier: Self.heatmapSourceId) as? MLNShapeSource {
                source.shape = shape
            } else {
                let source = MLNShapeSource(identifier: Self.heatmapSourceId, shape: shape, options: nil)
                style.addSource(source)
                let fill = MLNFillStyleLayer(identifier: Self.heatmapFillLayerId, source: source)
                fill.fillColor = HeatmapStyle.fillColorExpression
                fill.fillOpacity = HeatmapStyle.fillOpacityExpression
                fill.fillOutlineColor = HeatmapStyle.fillColorExpression
                // On top of the extrusions: below them the "area" blocks hide most zones. Semi-transparent,
                // so buildings and paths stay readable.
                style.addLayer(fill)
            }
            style.layer(withIdentifier: Self.heatmapFillLayerId)?.isVisible = !heatmapLevels.isEmpty
        }

        static let heatGridSourceId = "heat-grid-cells"
        static let heatGridFillLayerId = "heat-grid-fill"

        /// HEAT-GRID v2: keeps the requested cells and applies them when the style is ready.
        func syncHeatGrid(_ cells: [HeatGrid.PayloadCell], on mapView: MLNMapView) {
            heatGridCells = cells
            applyHeatGrid(on: mapView)
        }

        /// One fill layer of half-open cell boxes, same colours as the zone layer, at any venue.
        private func applyHeatGrid(on mapView: MLNMapView) {
            guard didConfigureLayers, let style = mapView.style, appliedHeatGridCells != heatGridCells else { return }
            appliedHeatGridCells = heatGridCells
            let shape = MLNShapeCollectionFeature(shapes: HeatmapStyle.gridFeatures(cells: heatGridCells))
            if let source = style.source(withIdentifier: Self.heatGridSourceId) as? MLNShapeSource {
                source.shape = shape
            } else {
                let source = MLNShapeSource(identifier: Self.heatGridSourceId, shape: shape, options: nil)
                style.addSource(source)
                let fill = MLNFillStyleLayer(identifier: Self.heatGridFillLayerId, source: source)
                fill.fillColor = HeatmapStyle.fillColorExpression
                fill.fillOpacity = HeatmapStyle.fillOpacityExpression
                fill.fillOutlineColor = HeatmapStyle.fillColorExpression
                style.addLayer(fill)
            }
            style.layer(withIdentifier: Self.heatGridFillLayerId)?.isVisible = !heatGridCells.isEmpty
        }

        /// VENUE-HALO: reload GeoJSON shape source, POI label annotations, and camera when switching venues.
        func updateDocument(_ newDocument: FestivalMapDocument, on mapView: MLNMapView, is3D: Bool) {
            document = newDocument
            guard didConfigureLayers, let style = mapView.style else { return }

            do {
                let sanitized = try newDocument.sanitizedFeatureCollectionData()
                let shape = try MLNShape(data: sanitized, encoding: String.Encoding.utf8.rawValue)
                if let source = style.source(withIdentifier: "festival-map") as? MLNShapeSource {
                    source.shape = shape
                }
            } catch {
                // Keep existing source cleanly if GeoJSON serialization fails.
            }

            if !venueAnnotations.isEmpty {
                mapView.removeAnnotations(venueAnnotations)
                venueAnnotations.removeAll()
            }
            let annotations: [FestivalPointAnnotation] = newDocument.features.compactMap { feature in
                guard feature.shouldDisplayLabelAnnotation,
                      let coord = feature.geometry.centroidCoordinate else {
                    return nil
                }
                return FestivalPointAnnotation(feature: feature, coordinate: coord)
            }
            if !annotations.isEmpty {
                venueAnnotations = annotations
                mapView.addAnnotations(annotations)
            }

            recenterToVenue(on: mapView, is3D: is3D, animated: true)
        }

        /// MEET-1: fly to the place, zoomed in, with a pin (named after the POI when it is on the map).
        func applyPendingFocusIfReady(on mapView: MLNMapView, is3D: Bool) {
            guard didConfigureLayers, let request = pendingFocus else { return }
            pendingFocus = nil
            let place = request.place
            let coordinate = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
            let feature = document.feature(withId: place.poiId)

            if let focusAnnotation {
                mapView.removeAnnotation(focusAnnotation)
            }
            let pin = MeetFocusAnnotation(title: feature?.displayName ?? "Meeting point", coordinate: coordinate)
            focusAnnotation = pin
            mapView.addAnnotation(pin)

            let pitch = CGFloat(is3D ? FestivalMapPalette.defaultPitchDegrees : FestivalMapPalette.flatPitchDegrees)
            let size = mapView.bounds.size == .zero ? CGSize(width: 390, height: 600) : mapView.bounds.size
            let altitude = MLNAltitudeForZoomLevel(Self.focusZoom, pitch, coordinate.latitude, size)
            let camera = MLNMapCamera(
                lookingAtCenter: coordinate,
                altitude: altitude,
                pitch: pitch,
                heading: document.metadata.bearingDeg
            )
            mapView.fly(to: camera, withDuration: 1.2, completionHandler: nil)
            onFocusApplied?(request.token)
        }

        static let focusZoom: Double = 18.3

        /// LOW-6: adds, updates (status / counts) and removes report dots to match `pins`.
        func syncIssueReports(_ pins: [IssueReportPin], on mapView: MLNMapView) {
            let wanted = Dictionary(uniqueKeysWithValues: pins.map { ($0.id, $0) })
            for (id, annotation) in issueReportAnnotations where wanted[id] != annotation.pin {
                mapView.removeAnnotation(annotation)
                issueReportAnnotations[id] = nil
            }
            for pin in pins where issueReportAnnotations[pin.id] == nil {
                let annotation = IssueReportAnnotation(pin: pin)
                issueReportAnnotations[pin.id] = annotation
                mapView.addAnnotation(annotation)
            }
        }

        func recenterToVenue(on mapView: MLNMapView, is3D: Bool, animated: Bool) {
            let center = document.metadata.centerCoordinate
            let zoom = document.metadata.defaultZoom
            let bearing = document.metadata.bearingDeg
            mapView.setCenter(center, zoomLevel: zoom, direction: bearing, animated: false)
            let cam = mapView.camera
            cam.pitch = CGFloat(is3D ? FestivalMapPalette.defaultPitchDegrees : FestivalMapPalette.flatPitchDegrees)
            cam.heading = bearing
            cam.centerCoordinate = center
            mapView.setCamera(cam, animated: animated)
        }

        func updatePitch(on mapView: MLNMapView, is3D: Bool, animated: Bool) {
            let cam = mapView.camera
            cam.pitch = CGFloat(is3D ? FestivalMapPalette.defaultPitchDegrees : FestivalMapPalette.flatPitchDegrees)
            mapView.setCamera(cam, animated: animated)
        }

        func updateBackgroundColor(on mapView: MLNMapView, isDarkMode: Bool) {
            guard let bgLayer = mapView.style?.layer(withIdentifier: "festival-bg") as? MLNBackgroundStyleLayer else {
                return
            }
            let hex = isDarkMode ? FestivalMapPalette.darkBackgroundHex : FestivalMapPalette.lightBackgroundHex
            bgLayer.backgroundColor = NSExpression(forConstantValue: UIColor(hexString: hex))
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let mapView else { return }
            let point = recognizer.location(in: mapView)
            // LOW-6: a report dot sits above the stage/POI layers, so it wins the tap.
            for annotation in issueReportAnnotations.values {
                if let view = mapView.view(for: annotation), !view.isHidden,
                   view.convert(view.bounds, to: mapView).insetBy(dx: -6, dy: -6).contains(point) {
                    onSelectIssueReport?(annotation.pin.id)
                    return
                }
            }
            let hitFeatures = mapView.visibleFeatures(at: point, styleLayerIdentifiers: interactiveLayerIds)
            for hit in hitFeatures {
                if let featureId = hit.attribute(forKey: "id") as? String,
                   let matched = document.feature(withId: featureId) {
                    onSelectFeature(matched)
                    return
                }
            }
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            if let focus = annotation as? MeetFocusAnnotation {
                return MeetFocusAnnotationView(annotation: focus, reuseIdentifier: "meet-focus-pin")
            }
            if let report = annotation as? IssueReportAnnotation {
                return IssueReportAnnotationView(annotation: report)
            }
            if let assisted = annotation as? AssistedPositionAnnotation {
                return AssistedPositionAnnotationView(annotation: assisted)
            }
            guard let festivalAnnotation = annotation as? FestivalPointAnnotation else {
                return nil
            }
            let reuseId = "festival-pin-\(festivalAnnotation.feature.id)"
            if let existing = mapView.dequeueReusableAnnotationView(withIdentifier: reuseId) as? FestivalAnnotationView {
                existing.configure(with: festivalAnnotation.feature)
                return existing
            }
            return FestivalAnnotationView(reuseIdentifier: reuseId, feature: festivalAnnotation.feature)
        }

        func mapView(_ mapView: MLNMapView, annotationCanShowCallout annotation: MLNAnnotation) -> Bool {
            false
        }

        func mapView(_ mapView: MLNMapView, didSelect annotation: MLNAnnotation) {
            if let report = annotation as? IssueReportAnnotation {
                onSelectIssueReport?(report.pin.id)
                mapView.deselectAnnotation(annotation, animated: false)
                return
            }
            guard let festivalAnnotation = annotation as? FestivalPointAnnotation else { return }
            onSelectFeature(festivalAnnotation.feature)
            mapView.deselectAnnotation(annotation, animated: false)
        }
    }
}

// MARK: - Hex UIColor Helper

private extension UIColor {
    convenience init(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var rgb: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&rgb)
        let r = CGFloat((rgb & 0xFF0000) >> 16) / 255.0
        let g = CGFloat((rgb & 0x00FF00) >> 8) / 255.0
        let b = CGFloat(rgb & 0x0000FF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
