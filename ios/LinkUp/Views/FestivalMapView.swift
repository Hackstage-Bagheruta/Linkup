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
    @State private var satelliteAsset: FestivalSatelliteAsset?
    @State private var loadError: String?
    @State private var mapMode: FestivalMapMode = FestivalMapMode.defaultMode
    @State private var is3D: Bool = true
    @State private var showUserLocation: Bool = false
    @State private var recenterToken: Int = 0
    @State private var userCenterToken: Int = 0
    @State private var selectedFeature: FestivalMapFeature?

    var body: some View {
        ZStack {
            if let document {
                MapLibreCanvasRepresentable(
                    document: document,
                    satelliteAsset: satelliteAsset,
                    mapMode: mapMode,
                    isDarkMode: colorScheme == .dark,
                    is3D: is3D,
                    showsUserLocation: showUserLocation && locationController.isAuthorized,
                    recenterToken: recenterToken,
                    userCenterToken: userCenterToken,
                    userCoordinate: locationController.lastCoordinate,
                    focusRequest: appState.mapFocusRequest,
                    onSelectFeature: { feature in
                        selectedFeature = feature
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
                loadMapDocument()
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
    }

    // MARK: - Floating Controls & Attribution

    private func floatingControlsOverlay(for document: FestivalMapDocument) -> some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(document.metadata.venue, systemImage: "map.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)

                    if satelliteAsset != nil {
                        mapModeTogglePill
                    }
                }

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
                        }
                    } label: {
                        Image(systemName: (showUserLocation && locationController.isAuthorized) ? "location.fill" : "location")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Show my location")
                }
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            Spacer()

            HStack {
                Text(
                    FestivalSatelliteOverlay.attributionText(
                        mapAttribution: document.metadata.attribution,
                        satelliteAttribution: satelliteAsset?.overlay.attribution,
                        mode: mapMode
                    )
                )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .accessibilityIdentifier("map.attribution")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
    }

    private var mapModeTogglePill: some View {
        HStack(spacing: 2) {
            ForEach(FestivalMapMode.allCases, id: \.self) { mode in
                let selected = (mapMode == mode)
                Button {
                    mapMode = mode
                } label: {
                    Text(mode.displayTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            selected ? AnyShapeStyle(LUColor.accent) : AnyShapeStyle(Color.clear),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("map.mode.\(mode.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }

    private func loadMapDocument() {
        do {
            let loaded = try FestivalMapDocument.loadBundled()
            try loaded.validate()
            document = loaded
            satelliteAsset = FestivalSatelliteAsset.loadBundled()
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

enum FestivalMapOfflineStyle {
    static let backgroundLayerId = "festival-bg"
    static let satelliteSourceId = "festival-satellite"
    static let satelliteLayerId = "satellite-raster"

    /// 100%-offline MapLibre v8 style JSON (empty sources, zero http/https, zero glyphs/sprites).
    static func styleJSONString(isDarkMode: Bool) -> String {
        let bgHex = isDarkMode ? FestivalMapPalette.darkBackgroundHex : FestivalMapPalette.lightBackgroundHex
        return """
        {
          "version": 8,
          "name": "LinkUp Offline Festival Style",
          "sources": {},
          "layers": [
            {
              "id": "\(backgroundLayerId)",
              "type": "background",
              "paint": {
                "background-color": "\(bgHex)"
              }
            }
          ]
        }
        """
    }
}

private struct MapLibreCanvasRepresentable: UIViewRepresentable {
    let document: FestivalMapDocument
    let satelliteAsset: FestivalSatelliteAsset?
    let mapMode: FestivalMapMode
    let isDarkMode: Bool
    let is3D: Bool
    let showsUserLocation: Bool
    let recenterToken: Int
    let userCenterToken: Int
    let userCoordinate: CLLocationCoordinate2D?
    let focusRequest: MapFocusRequest?
    let onSelectFeature: (FestivalMapFeature) -> Void
    let onFocusApplied: (UUID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(document: document, satelliteAsset: satelliteAsset, onSelectFeature: onSelectFeature)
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
        context.coordinator.currentMapMode = mapMode
        context.coordinator.lastRecenterToken = recenterToken
        context.coordinator.lastUserCenterToken = userCenterToken
        return mapView
    }

    func updateUIView(_ mapView: MLNMapView, context: Context) {
        let coordinator = context.coordinator
        mapView.showsUserLocation = showsUserLocation

        if coordinator.currentIsDarkMode != isDarkMode {
            coordinator.currentIsDarkMode = isDarkMode
            coordinator.updateBackgroundColor(on: mapView, isDarkMode: isDarkMode)
        }

        if coordinator.currentMapMode != mapMode {
            coordinator.currentMapMode = mapMode
            coordinator.updateMapMode(on: mapView, mode: mapMode)
        }

        if coordinator.currentIs3D != is3D {
            coordinator.currentIs3D = is3D
            coordinator.updatePitch(on: mapView, is3D: is3D, animated: true)
        }

        if coordinator.lastRecenterToken != recenterToken {
            coordinator.lastRecenterToken = recenterToken
            coordinator.recenterToVenue(on: mapView, is3D: is3D, animated: true)
        }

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
        let styleJSON = FestivalMapOfflineStyle.styleJSONString(isDarkMode: isDarkMode)
        let filename = isDarkMode ? "linkup-offline-style-dark.json" : "linkup-offline-style-light.json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try? Data(styleJSON.utf8).write(to: url, options: .atomic)
        return url
    }

    final class Coordinator: NSObject, MLNMapViewDelegate {
        let document: FestivalMapDocument
        let satelliteAsset: FestivalSatelliteAsset?
        let onSelectFeature: (FestivalMapFeature) -> Void
        weak var mapView: MLNMapView?
        var currentIs3D: Bool = true
        var currentIsDarkMode: Bool = false
        var currentMapMode: FestivalMapMode = FestivalMapMode.defaultMode
        var lastRecenterToken: Int = 0
        var lastUserCenterToken: Int = 0
        var lastFocusToken: UUID?
        var pendingFocus: MapFocusRequest?
        var onFocusApplied: ((UUID) -> Void)?
        private var focusAnnotation: MeetFocusAnnotation?
        private var interactiveLayerIds: Set<String> = []
        private var didConfigureLayers: Bool = false

        init(
            document: FestivalMapDocument,
            satelliteAsset: FestivalSatelliteAsset?,
            onSelectFeature: @escaping (FestivalMapFeature) -> Void
        ) {
            self.document = document
            self.satelliteAsset = satelliteAsset
            self.onSelectFeature = onSelectFeature
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            guard !didConfigureLayers else { return }
            didConfigureLayers = true

            do {
                // 0. SAT-2b: Offline Copernicus Sentinel-2 georeferenced raster under all 3D extrusions (0 http).
                if let satelliteAsset,
                   let corners = satelliteAsset.overlay.corners,
                   let uiImage = UIImage(contentsOfFile: satelliteAsset.imageURL.path) {
                    let quad = MLNCoordinateQuad(
                        topLeft: corners.topLeft,
                        bottomLeft: corners.bottomLeft,
                        bottomRight: corners.bottomRight,
                        topRight: corners.topRight
                    )
                    let satSource = MLNImageSource(
                        identifier: FestivalMapOfflineStyle.satelliteSourceId,
                        coordinateQuad: quad,
                        image: uiImage
                    )
                    style.addSource(satSource)

                    let rasterLayer = MLNRasterStyleLayer(
                        identifier: FestivalMapOfflineStyle.satelliteLayerId,
                        source: satSource
                    )
                    rasterLayer.rasterOpacity = NSExpression(forConstantValue: 1.0)
                    rasterLayer.isVisible = (currentMapMode == .satellite)
                    style.addLayer(rasterLayer)
                }

                let sanitized = try document.sanitizedFeatureCollectionData()
                let shape = try MLNShape(data: sanitized, encoding: String.Encoding.utf8.rawValue)
                let source = MLNShapeSource(identifier: "festival-map", shape: shape, options: nil)
                style.addSource(source)

                // 1. Extruded 3D polygons per kind (semi-transparent in Satellite mode so imagery shows through)
                for kind in FestivalFeatureKind.polygonExtrusionKinds {
                    let layerId = "extrusion-\(kind.rawValue)"
                    let layer = MLNFillExtrusionStyleLayer(identifier: layerId, source: source)
                    layer.predicate = NSPredicate(format: "kind == %@", kind.rawValue)
                    layer.fillExtrusionColor = NSExpression(forConstantValue: UIColor(hexString: kind.hexColor))
                    layer.fillExtrusionHeight = NSExpression(forKeyPath: "height_m")
                    layer.fillExtrusionBase = NSExpression(forConstantValue: 0)
                    let opacity = FestivalMapPalette.extrusionOpacity(for: kind, mode: currentMapMode)
                    layer.fillExtrusionOpacity = NSExpression(forConstantValue: opacity)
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
                    mapView.addAnnotations(annotations)
                }
            } catch {
                // Keep empty offline canvas cleanly if GeoJSON parsing fails.
            }

            recenterToVenue(on: mapView, is3D: currentIs3D, animated: false)
            applyPendingFocusIfReady(on: mapView, is3D: currentIs3D)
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
            guard let bgLayer = mapView.style?.layer(withIdentifier: FestivalMapOfflineStyle.backgroundLayerId) as? MLNBackgroundStyleLayer else {
                return
            }
            let hex = isDarkMode ? FestivalMapPalette.darkBackgroundHex : FestivalMapPalette.lightBackgroundHex
            bgLayer.backgroundColor = NSExpression(forConstantValue: UIColor(hexString: hex))
        }

        func updateMapMode(on mapView: MLNMapView, mode: FestivalMapMode) {
            guard let style = mapView.style else { return }
            if let rasterLayer = style.layer(withIdentifier: FestivalMapOfflineStyle.satelliteLayerId) {
                rasterLayer.isVisible = (mode == .satellite)
            }
            for kind in FestivalFeatureKind.polygonExtrusionKinds {
                let layerId = "extrusion-\(kind.rawValue)"
                if let extrusion = style.layer(withIdentifier: layerId) as? MLNFillExtrusionStyleLayer {
                    let opacity = FestivalMapPalette.extrusionOpacity(for: kind, mode: mode)
                    extrusion.fillExtrusionOpacity = NSExpression(forConstantValue: opacity)
                }
            }
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let mapView else { return }
            let point = recognizer.location(in: mapView)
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
