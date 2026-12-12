import SwiftUI
import UIKit

// MARK: - MEET-1 map preview card (584a9bee)

/// Card at the top of a "Meet here" bubble: an offline preview of the bundled festival map centred on the
/// place, with a pin, and an "Open on map" text button under it.
struct MeetMapCard: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    let messageId: Data
    let place: MeetLink.Place

    static let previewSize = CGSize(width: 232, height: 116)

    @State private var image: UIImage?
    /// Resolved off the main thread (the first lookup decodes the bundled GeoJSON).
    @State private var placeName: String?

    private var cacheKey: MeetMapSnapshotter.Key {
        MeetMapSnapshotter.Key(messageId: messageId, isDark: colorScheme == .dark, scale: displayScale)
    }

    /// MEET-2: one tap = one "Open on map", whether on the preview or on the text button.
    @State private var trigger = OpenOnMapTrigger()

    var body: some View {
        // MEET-2 (fd099427): the whole card (preview + "Open on map") is one button and one accessibility
        // element, so a tap anywhere on it opens the map, and only once.
        Button {
            if trigger.fire(now: Date()) {
                appState.openOnMap(place)
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    if let image = image ?? MeetMapSnapshotter.shared.cached(cacheKey) {
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(.high)
                    } else {
                        Rectangle()
                            .fill(LUColor.surface2)
                            .overlay(ProgressView().controlSize(.small))
                    }
                }
                .frame(width: Self.previewSize.width, height: Self.previewSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(LUColor.glassStroke, lineWidth: 1)
                )

                Label("Open on map", systemImage: "map")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LUColor.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Map preview: \(placeName ?? "Meeting point")")
        .accessibilityHint("Open on map")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("meet.openOnMap")
        .task(id: place) {
            placeName = await MeetMapSnapshotter.shared.placeName(for: place)
        }
        .task(id: cacheKey) {
            if let cached = MeetMapSnapshotter.shared.cached(cacheKey) {
                image = cached
                return
            }
            image = await MeetMapSnapshotter.shared.snapshot(
                key: cacheKey,
                place: place,
                size: Self.previewSize,
                scale: displayScale
            )
        }
    }
}

// MARK: - Single-fire guard

/// MEET-2: a tap fires "Open on map" once; a second fire within `minInterval` (a double tap, or a tap that
/// reaches both the card and an inner control) is ignored.
struct OpenOnMapTrigger: Equatable {
    static let minInterval: TimeInterval = 0.6

    private(set) var lastFired: Date?

    /// Returns true when the action should run now.
    mutating func fire(now: Date) -> Bool {
        // abs(): a backwards clock jump must not block taps until the clock catches up.
        if let lastFired, abs(now.timeIntervalSince(lastFired)) < Self.minInterval {
            return false
        }
        lastFired = now
        return true
    }
}

// MARK: - Snapshot renderer

/// Draws the preview with Core Graphics from the bundled GeoJSON (no tiles, no network) on a background
/// queue, and caches one image per message and appearance.
final class MeetMapSnapshotter: @unchecked Sendable {
    static let shared = MeetMapSnapshotter()

    struct Key: Hashable, Sendable {
        let messageId: Data
        let isDark: Bool
        /// Display scale the image was rendered at (pixel size differs per screen).
        let scale: CGFloat
    }

    /// Metres shown across the preview width.
    static let spanMeters: Double = 220

    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "org.linkup.meet-snapshot", qos: .userInitiated)
    private lazy var document: FestivalMapDocument? = try? FestivalMapDocument.loadBundled()
    private let documentLock = NSLock()

    init() {
        cache.countLimit = 200
    }

    private func nsKey(_ key: Key) -> NSString {
        "\(key.messageId.hexString)|\(key.isDark ? "dark" : "light")|\(key.scale)" as NSString
    }

    /// Test hook: whether the last render ran on the main thread (must stay false).
    private(set) var lastRenderWasOnMainThread: Bool?

    func cached(_ key: Key) -> UIImage? {
        cache.object(forKey: nsKey(key))
    }

    private func loadedDocument() -> FestivalMapDocument? {
        documentLock.lock()
        defer { documentLock.unlock() }
        return document
    }

    /// Feature name for a known POI id, "Meeting point" otherwise. Resolved on the background queue.
    func placeName(for place: MeetLink.Place) async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                let name = self.loadedDocument()?.feature(withId: place.poiId)?.displayName ?? "Meeting point"
                continuation.resume(returning: name)
            }
        }
    }

    func snapshot(key: Key, place: MeetLink.Place, size: CGSize, scale: CGFloat) async -> UIImage? {
        await withCheckedContinuation { continuation in
            queue.async {
                if let hit = self.cached(key) {
                    continuation.resume(returning: hit)
                    return
                }
                guard let doc = self.loadedDocument() else {
                    continuation.resume(returning: nil)
                    return
                }
                self.lastRenderWasOnMainThread = Thread.isMainThread
                let image = Self.render(document: doc, place: place, size: size, scale: scale, isDark: key.isDark)
                self.cache.setObject(image, forKey: self.nsKey(key))
                continuation.resume(returning: image)
            }
        }
    }

    /// Pure drawing; safe off the main thread (UIGraphicsImageRenderer + Core Graphics only).
    static func render(document: FestivalMapDocument, place: MeetLink.Place, size: CGSize, scale: CGFloat, isDark: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let lat0 = place.latitude
        let lon0 = place.longitude
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0 * cos(lat0 * .pi / 180)
        let pointsPerMeter = Double(size.width) / spanMeters
        func project(_ pos: [Double]) -> CGPoint? {
            guard pos.count >= 2 else { return nil }
            let x = (pos[0] - lon0) * metersPerDegLon * pointsPerMeter + Double(size.width) / 2
            let y = -(pos[1] - lat0) * metersPerDegLat * pointsPerMeter + Double(size.height) / 2
            return CGPoint(x: x, y: y)
        }

        let focused = document.feature(withId: place.poiId)
        let order: [FestivalFeatureKind] = [.area, .camping, .path, .fence, .stage, .tent, .bar, .food,
                                            .wc, .medical, .info, .charging, .water, .entrance, .exit]

        return renderer.image { ctx in
            let cg = ctx.cgContext
            let bg = isDark ? FestivalMapPalette.darkBackgroundHex : FestivalMapPalette.lightBackgroundHex
            cg.setFillColor(color(hex: bg).cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            cg.setLineJoin(.round)
            cg.setLineCap(.round)

            for kind in order {
                for feature in document.features where feature.properties.kind == kind {
                    let tint = color(hex: kind.hexColor)
                    let isFocused = feature.id == focused?.id
                    switch feature.geometry {
                    case .polygon(let rings):
                        let path = CGMutablePath()
                        for ring in rings {
                            let pts = ring.compactMap(project)
                            guard pts.count >= 3 else { continue }
                            path.addLines(between: pts)
                            path.closeSubpath()
                        }
                        cg.addPath(path)
                        cg.setFillColor(tint.withAlphaComponent(kind == .area ? 0.35 : 0.8).cgColor)
                        cg.fillPath(using: .evenOdd)
                        if isFocused {
                            cg.addPath(path)
                            cg.setStrokeColor(UIColor.white.cgColor)
                            cg.setLineWidth(2.5)
                            cg.strokePath()
                        }
                    case .lineString(let line):
                        let pts = line.compactMap(project)
                        guard pts.count >= 2 else { continue }
                        cg.addLines(between: pts)
                        cg.setStrokeColor(tint.cgColor)
                        if kind == .fence {
                            cg.setLineWidth(1.5)
                            cg.setLineDash(phase: 0, lengths: [4, 3])
                        } else {
                            cg.setLineWidth(3)
                            cg.setLineDash(phase: 0, lengths: [])
                        }
                        cg.strokePath()
                        cg.setLineDash(phase: 0, lengths: [])
                    case .point(let pos):
                        guard let p = project(pos) else { continue }
                        let r: CGFloat = 4
                        cg.setFillColor(tint.cgColor)
                        cg.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                    }
                }
            }

            drawPin(in: cg, at: CGPoint(x: size.width / 2, y: size.height / 2))
        }
    }

    /// Teardrop pin with its tip on the place.
    private static func drawPin(in cg: CGContext, at tip: CGPoint) {
        let pink = UIColor(red: 1.0, green: 0.22, blue: 0.53, alpha: 1)
        let r: CGFloat = 9
        let center = CGPoint(x: tip.x, y: tip.y - 2.2 * r)
        let path = CGMutablePath()
        path.move(to: tip)
        path.addArc(center: center, radius: r, startAngle: .pi * 0.75, endAngle: .pi * 0.25, clockwise: false)
        path.closeSubpath()
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: UIColor.black.withAlphaComponent(0.4).cgColor)
        cg.addPath(path)
        cg.setFillColor(pink.cgColor)
        cg.fillPath()
        cg.restoreGState()
        cg.addPath(path)
        cg.setStrokeColor(UIColor.white.cgColor)
        cg.setLineWidth(1.5)
        cg.strokePath()
        cg.setFillColor(UIColor.white.cgColor)
        cg.fillEllipse(in: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
    }

    private static func color(hex: String) -> UIColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        return UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
