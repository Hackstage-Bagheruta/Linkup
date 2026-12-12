import SwiftUI
import WidgetKit

struct StageTimelineEntry: TimelineEntry {
    let date: Date
    let stages: [StageUpdateRecord]
    /// CAL-1 precomputed people range ("800–2,000"), written by the app; nil = not enough data.
    let peopleRange: String?
}

struct StageTimelineProvider: TimelineProvider {
    private let store = SharedStageStore()

    func placeholder(in context: Context) -> StageTimelineEntry {
        StageTimelineEntry(
            date: Date(),
            stages: SharedStageStore.fallbackSeedStages,
            peopleRange: "800–2,000"
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (StageTimelineEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StageTimelineEntry>) -> Void) {
        let entry = loadEntry()
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private func loadEntry() -> StageTimelineEntry {
        let stages = store.loadStages()
        let range = stages.compactMap(\.peopleRange).first
        return StageTimelineEntry(date: Date(), stages: stages, peopleRange: range)
    }
}

struct LinkUpWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StageTimelineEntry

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            default:
                mediumView
            }
        }
        .modifier(WidgetBackgroundModifier())
    }

    // MARK: - System Small

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("LinkUp", systemImage: "dot.radiowaves.left.and.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.tint)
                Spacer()
                // The app writes the range to at most one stage, which need not be the first one.
                if let range = entry.peopleRange {
                    Label(range, systemImage: "person.3.fill")
                        .accessibilityLabel(ReleaseWording.peopleRange(range))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(.blue)
                }
            }

            if let primary = entry.stages.first {
                Text(primary.stage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(primary.act)
                    .font(.headline)
                    .lineLimit(2)

                Spacer(minLength: 2)

                HStack(spacing: 6) {
                    if let queue = primary.queueMin {
                        Label("~\(queue) min", systemImage: "clock")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(CrowdScale.color(forQueueMinutes: queue))
                    }
                    Spacer()
                    if let crowd = primary.crowd {
                        crowdDots(level: crowd)
                    }
                }
            } else {
                Spacer()
                Text("Waiting for stage updates")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(12)
    }

    // MARK: - System Medium

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("LinkUp Stages", systemImage: "megaphone.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tint)
                Spacer()
                if let range = entry.peopleRange {
                    Label(ReleaseWording.peopleRange(range), systemImage: "person.3.fill")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(.blue)
                }
            }

            if entry.stages.isEmpty {
                Spacer()
                Text("No stage updates yet. Open LinkUp to get them – no signal needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ForEach(entry.stages.prefix(2)) { stage in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stage.stage)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(stage.act)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 3) {
                            if let queue = stage.queueMin {
                                Text(ReleaseWording.queueWait(minutes: queue))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(CrowdScale.color(forQueueMinutes: queue))
                            }
                            if let crowd = stage.crowd {
                                crowdDots(level: crowd)
                            }
                        }
                    }
                    if stage.id != entry.stages.prefix(2).last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(12)
    }

    private func crowdDots(level: Int) -> some View {
        // CROWD-COLORS: same scale as the app's stage cards (CrowdScale, tokens crowd0..4).
        let clamped = CrowdScale.clampedLevel(level)
        let color = CrowdScale.color(forLevel: clamped)
        return HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { idx in
                Circle()
                    .fill(idx < clamped ? color : Color.secondary.opacity(0.25))
                    .frame(width: 6, height: 6)
            }
            Text(CrowdScale.label(forLevel: clamped))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct WidgetBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(.fill.tertiary, for: .widget)
        } else {
            content.background(Color(.systemBackground))
        }
    }
}

@main
struct LinkUpWidget: Widget {
    let kind: String = "LinkUpStagesWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StageTimelineProvider()) { entry in
            LinkUpWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("LinkUp Stages")
        .description("Live stages and how crowded they are.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
