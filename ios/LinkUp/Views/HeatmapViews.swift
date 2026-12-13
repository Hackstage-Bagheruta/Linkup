import CoreLocation
import MapLibre
import SwiftUI
import UIKit

// HEAT-2 (1212a965): crowd heatmap layer on the festival map: CrowdScale 0–4 per zone, gray for unknown,
// a legend with "Updated X min ago" and an on/off button (docs/spec/HEAT.md).

enum HeatmapStyle {
    /// Unknown zone (0x0F, expired snapshot or no data).
    static let unknownGray = Color(.sRGB, red: 0.56, green: 0.56, blue: 0.58, opacity: 1)
    static let fillOpacity: Double = 0.5
    static let unknownFillOpacity: Double = 0.15

    static func color(for level: UInt8?) -> Color {
        guard let level else { return unknownGray }
        return CrowdScale.color(forLevel: Int(level))
    }

    /// Feature attribute: 0…4, or −1 for unknown.
    static let levelAttribute = "level"

    /// MapLibre fill colour, matched on the `level` attribute.
    static var fillColorExpression: NSExpression {
        var stops: [NSExpression: NSExpression] = [:]
        for level in 0...4 {
            stops[NSExpression(forConstantValue: level)] = NSExpression(forConstantValue: UIColor(color(for: UInt8(level))))
        }
        return NSExpression(
            forMLNMatchingKey: NSExpression(forKeyPath: levelAttribute),
            in: stops,
            default: NSExpression(forConstantValue: UIColor(unknownGray))
        )
    }

    static var fillOpacityExpression: NSExpression {
        NSExpression(
            forMLNMatchingKey: NSExpression(forKeyPath: levelAttribute),
            in: [NSExpression(forConstantValue: -1): NSExpression(forConstantValue: unknownFillOpacity)],
            default: NSExpression(forConstantValue: fillOpacity)
        )
    }

    /// One polygon feature per zone that has a row, carrying its level.
    static func features(zones: [HeatZone], levels: [HeatmapZoneLevel]) -> [MLNPolygonFeature] {
        let byId = Dictionary(uniqueKeysWithValues: levels.map { ($0.id, $0) })
        return zones.compactMap { zone in
            guard let row = byId[zone.id], let outer = zone.polygon.first else { return nil }
            func coordinates(_ ring: [[Double]]) -> [CLLocationCoordinate2D] {
                ring.compactMap { $0.count == 2 ? CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) : nil }
            }
            let holes = zone.polygon.dropFirst().map { ring -> MLNPolygon in
                let coords = coordinates(ring)
                return MLNPolygon(coordinates: coords, count: UInt(coords.count))
            }
            let outerCoords = coordinates(outer)
            let feature = MLNPolygonFeature(coordinates: outerCoords, count: UInt(outerCoords.count), interiorPolygons: holes)
            feature.identifier = NSNumber(value: zone.id)
            feature.attributes = [levelAttribute: NSNumber(value: row.level.map(Int.init) ?? -1)]
            return feature
        }
    }

    /// HEAT-GRID v2: one square per cell (its half-open box), carrying its level (−1 for the reader's 0x0F).
    static func gridFeatures(cells: [HeatGrid.PayloadCell]) -> [MLNPolygonFeature] {
        cells.compactMap { cell in
            guard let box = try? HeatGrid.cellBbox(cell.cellId) else { return nil }
            let minLat = Double(box.minLatE6) / 1e6, maxLat = Double(box.maxLatE6) / 1e6
            let minLon = Double(box.minLonE6) / 1e6, maxLon = Double(box.maxLonE6) / 1e6
            var ring = [
                CLLocationCoordinate2D(latitude: minLat, longitude: minLon),
                CLLocationCoordinate2D(latitude: minLat, longitude: maxLon),
                CLLocationCoordinate2D(latitude: maxLat, longitude: maxLon),
                CLLocationCoordinate2D(latitude: maxLat, longitude: minLon),
                CLLocationCoordinate2D(latitude: minLat, longitude: minLon),
            ]
            let feature = MLNPolygonFeature(coordinates: &ring, count: UInt(ring.count))
            feature.identifier = NSNumber(value: cell.cellId)
            feature.attributes = [levelAttribute: NSNumber(value: cell.level ?? -1)]
            return feature
        }
    }

    /// "Updated just now" / "Updated 3 min ago".
    static func updatedText(_ updatedAt: Date?, now: Date) -> String {
        guard let updatedAt else { return "No crowd data yet" }
        let minutes = max(0, Int(now.timeIntervalSince(updatedAt) / 60))
        return minutes == 0 ? "Updated just now" : "Updated \(minutes) min ago"
    }
}

/// Compact legend: the five CrowdScale levels, "No data", and when the levels were last updated.
struct HeatmapLegend: View {
    let updatedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Crowd")
                .font(.caption.weight(.semibold))
            HStack(spacing: 6) {
                ForEach(0..<5, id: \.self) { level in
                    swatch(HeatmapStyle.color(for: UInt8(level)), label: CrowdScale.label(forLevel: level))
                }
            }
            HStack(spacing: 6) {
                swatch(HeatmapStyle.unknownGray, label: "No data")
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(HeatmapStyle.updatedText(updatedAt, now: context.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("heatmap.legend")
    }

    private func swatch(_ color: Color, label: String) -> some View {
        VStack(spacing: 2) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color)
                .frame(width: 22, height: 10)
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

/// Map control that shows / hides the heatmap layer.
struct HeatmapToggleButton: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Image(systemName: isOn ? "flame.fill" : "flame")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isOn ? CrowdScale.orange : Color(uiColor: .label))
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel(isOn ? "Hide crowd heatmap" : "Show crowd heatmap")
        .accessibilityIdentifier("heatmap.toggle")
    }
}
