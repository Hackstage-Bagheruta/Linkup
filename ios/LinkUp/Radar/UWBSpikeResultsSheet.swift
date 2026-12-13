#if DEBUG
import Foundation

/// IOS-UWB-SPIKE / SPIKE-COPY-RESULTS (task `b3f7d823`): **the one-tap field sheet**, Foundation-only so the
/// arithmetic and the text can be tested with no radio, no screen and no Xcode.
///
/// # The problem this closes
///
/// `docs/ops/IOS-UWB-SPIKE.md` §4.1 asks a person standing at a tape mark to read **six rows** off the screen —
/// `Distance (raw)`, `Relative azimuth`, `Age`, the arrow, `Samples with a direction` and the `label` verbatim —
/// and write them into a sheet, at four marks (0.5 / 1 / 3 / 5 m), on two phones, twice (camera A/B). That is
/// transcription under field conditions: the number that gets mistyped is the number the whole check exists to
/// produce (`UWB-FINDING` §5.1 field check A, open item 1 of §6).
///
/// So the screen hands the tap to a value type instead:
///
/// | # | screen row (`Live` section) | column here |
/// |---|---|---|
/// | 1 | `Distance (raw)` (`spike.latest.distanceMeters`, `%.2f m`) | `distance_raw_m` |
/// | 2 | `Relative azimuth` (`%.1f°`) | `azimuth_deg` |
/// | 3 | `Age` (`%.2f s`) | `age_s` |
/// | 4 | the arrow (`uwbSpike.arrow` / `uwbSpike.noArrow`) | `arrow` |
/// | 5 | `Samples with a direction` / `Samples` | `direction_samples` as `d/total` |
/// | 6 | `label` (verbatim, `UWB-FINDING` §6.5/FIND-COMPASS F3) | `label` |
///
/// One tap = one row + the whole sheet on the pasteboard. **Four taps for a four-mark run**, and there is no
/// paste-switch-paste loop in between. It cannot be fewer: the app cannot measure the tape, so it cannot know
/// which mark the phone is standing at — the operator's one tap is what asserts `mark_m`.
///
/// # What is refused here, and why that matters
///
/// These are the same honesty rules the screen already follows, moved where a test can hold them:
///
/// - **No distance that the OS never gave.** `distanceMeters == nil` renders `no sample`, never `0.00 m`. A `0.00`
///   in a pasted sheet is indistinguishable from a real measurement of zero.
/// - **No invented bearing.** `azimuth_deg` is `nil` when the OS measured none; the arrow column is `no`, and the
///   cell is `nil`, never `0`.
/// - **The arrow column is the arrow on the screen.** It is rendered from `UWBSpikeReading.arrowDeg` — the one
///   value the view rotates an arrow by — so the sheet cannot claim an arrow the tester did not see
///   (`UWB-FINDING` REQ-C).
/// - **Gaps stay visible.** A mark with no tap is printed as `not captured`; a mark that was tapped twice is
///   printed twice with `(repeat N)` rather than silently overwriting the first.
/// - **No token, no coordinates.** The sheet carries the token *byte count* and the *fingerprint* (both already on
///   screen and both non-identifying), never the URI or the typed code: pasting a discovery token into a document
///   would hand out a live session (`UWB-FINDING` §3.3, and why `UWBSpikeTokenCodec` sits behind `#if DEBUG`).
public struct UWBSpikeMark: Equatable, Hashable, Sendable {
    /// The tape mark, in metres, exactly as an operator measured it. Not a measurement made here.
    public let meters: Double
    /// `docs/ops/IOS-UWB-SPIKE.md` §4.1: 0.5 / 1 / 3 / 5 m are the pass; 8 m is "an optional".
    public let isOptional: Bool

    public init(meters: Double, isOptional: Bool = false) {
        self.meters = meters
        self.isOptional = isOptional
    }

    /// The four tape marks of `docs/ops/UWB-FIELD-TEST.md` §1.3 step 7 plus the optional 8 m.
    public static let fieldKit: [UWBSpikeMark] = [
        UWBSpikeMark(meters: 0.5),
        UWBSpikeMark(meters: 1),
        UWBSpikeMark(meters: 3),
        UWBSpikeMark(meters: 5),
        UWBSpikeMark(meters: 8, isOptional: true),
    ]

    /// `0.5`, `1`, `3`, `5`, `8` — trailing zeros dropped so a mark reads like the tape, not like a float.
    public var text: String {
        guard meters.isFinite else { return "nan" }
        var rendered = String(format: "%.2f", meters)
        while rendered.hasSuffix("0") { rendered.removeLast() }
        if rendered.hasSuffix(".") { rendered.removeLast() }
        return rendered
    }

    /// `8 (optional)` for the mark that §4.1 calls optional, plain `text` otherwise.
    public var labelledText: String {
        isOptional ? text + " (optional)" : text
    }
}

/// Everything the screen knows at the instant the operator taps, copied by value so a later sample cannot
/// retroactively change a row that was already pasted.
public struct UWBSpikeObservation: Equatable, Sendable {
    /// `UWBSpikeFinding.declare(…)` output: `mode`, `reason`, `label` and the arrow angle that is actually drawn.
    public var reading: UWBSpikeReading
    /// `spike.latest?.distanceMeters` — the raw two-decimal figure on the screen. `nil` when no sample exists.
    public var distanceMeters: Float?
    /// `spike.latest?.relativeAzimuthDegrees` — the OS-measured bearing, `nil` when the OS gave none.
    public var azimuthDegrees: Double?
    /// `now - spike.latest.sampledAt`, the screen's `Age` row. `nil` when nothing has been sampled.
    public var ageSeconds: Double?
    public var directionSamples: Int
    public var samples: Int
    /// The screen's `Phase` text, verbatim, because a row captured while the session is not running is suspect.
    public var phase: String
    public var cameraAssistance: Bool

    public init(
        reading: UWBSpikeReading,
        distanceMeters: Float? = nil,
        azimuthDegrees: Double? = nil,
        ageSeconds: Double? = nil,
        directionSamples: Int = 0,
        samples: Int = 0,
        phase: String = "",
        cameraAssistance: Bool = false
    ) {
        self.reading = reading
        self.distanceMeters = distanceMeters
        self.azimuthDegrees = azimuthDegrees
        self.ageSeconds = ageSeconds
        self.directionSamples = directionSamples
        self.samples = samples
        self.phase = phase
        self.cameraAssistance = cameraAssistance
    }
}

/// One frozen row: a mark, the six screen rows, and the diagnostics that explain them.
public struct UWBSpikeCapturedRow: Equatable, Sendable {
    public var mark: UWBSpikeMark
    /// 1 for the first tap at this mark, 2 for a retake. A retake never overwrites the earlier row.
    public var repeatIndex: Int
    public var distanceMeters: Float?
    public var azimuthDegrees: Double?
    public var ageSeconds: Double?
    public var directionSamples: Int
    public var samples: Int
    /// The angle the screen was rotating an arrow by (`UWBSpikeReading.arrowDeg`), `nil` when no arrow was drawn.
    public var arrowDegrees: Double?
    public var mode: UWBSpikeReading.Mode
    public var reason: UWBSpikeReading.Reason
    public var label: String
    public var phase: String
    public var cameraAssistance: Bool

    /// A distance the OS never reported is `no sample`, never `0.00` — see the type's refusal list.
    public var distanceCell: String {
        guard let meters = distanceMeters, meters.isFinite, meters >= 0 else { return "no sample" }
        return String(format: "%.2f", Double(meters))
    }

    public var azimuthCell: String {
        guard let azimuth = azimuthDegrees, azimuth.isFinite else { return "nil" }
        return String(format: "%.1f", azimuth)
    }

    public var ageCell: String {
        guard let age = ageSeconds, age.isFinite, age >= 0 else { return "nil" }
        return String(format: "%.2f", age)
    }

    public var arrowCell: String {
        guard let degrees = arrowDegrees, degrees.isFinite else { return "no" }
        return String(format: "yes (%.0f°)", degrees)
    }

    public var directionSamplesCell: String {
        "\(directionSamples)/\(samples)"
    }

    /// The mark column, with the retake marker so a double tap is never mistaken for a second mark.
    public var markCell: String {
        repeatIndex <= 1 ? mark.text : mark.text + " (repeat \(repeatIndex))"
    }
}

/// The sheet: the run's context, the tap-ordered rows, and the paste-ready Markdown.
///
/// Everything time-dependent is passed in (`capturedAt`), so two renders of the same sheet are the same string —
/// a property the tests rely on and the reason a pasted sheet can be diffed against a re-pasted one.
public struct UWBSpikeResultsSheet: Equatable, Sendable {
    public var device: String
    public var localCapabilities: UWBPeerCapabilities
    /// `nil` = no peer token read yet, which is printed as `unknown` rather than `no`.
    public var peerCapabilities: UWBPeerCapabilities?
    public var tokenBytes: Int?
    public var tokenFitsRangeCap: Bool?
    public var codeFingerprint: String?
    public var marks: [UWBSpikeMark]
    public private(set) var rows: [UWBSpikeCapturedRow]

    public init(
        device: String = "",
        localCapabilities: UWBPeerCapabilities = UWBPeerCapabilities(),
        peerCapabilities: UWBPeerCapabilities? = nil,
        tokenBytes: Int? = nil,
        tokenFitsRangeCap: Bool? = nil,
        codeFingerprint: String? = nil,
        marks: [UWBSpikeMark] = UWBSpikeMark.fieldKit,
        rows: [UWBSpikeCapturedRow] = []
    ) {
        self.device = device
        self.localCapabilities = localCapabilities
        self.peerCapabilities = peerCapabilities
        self.tokenBytes = tokenBytes
        self.tokenFitsRangeCap = tokenFitsRangeCap
        self.codeFingerprint = codeFingerprint
        self.marks = marks.isEmpty ? UWBSpikeMark.fieldKit : marks
        self.rows = rows
    }

    /// The mark the next tap will record: the first untapped required mark, then the first untapped optional one,
    /// then `nil` (every mark is in). The button is labelled with this, so the operator never has to guess.
    public var nextMark: UWBSpikeMark? {
        if let required = marks.first(where: { !$0.isOptional && !hasRow(for: $0) }) { return required }
        return marks.first(where: { $0.isOptional && !hasRow(for: $0) })
    }

    public func hasRow(for mark: UWBSpikeMark) -> Bool {
        rows.contains { $0.mark == mark }
    }

    public func rowIndex(for mark: UWBSpikeMark) -> Int? {
        rows.firstIndex { $0.mark == mark }
    }

    public var capturedMarks: [UWBSpikeMark] {
        rows.map(\.mark)
    }

    /// Marks from `marks` with no tap, in field-kit order — the gaps the paste must not hide.
    public var missingMarks: [UWBSpikeMark] {
        marks.filter { !hasRow(for: $0) }
    }

    /// One tap: freeze the observation under a mark and append it. The mark defaults to `nextMark`, then to the
    /// last mark already tapped (so a retake lands on the mark it repeats rather than on the last mark in the list).
    @discardableResult
    public mutating func capture(_ observation: UWBSpikeObservation, at mark: UWBSpikeMark? = nil) -> UWBSpikeCapturedRow {
        let target = mark
            ?? nextMark
            ?? rows.last?.mark
            ?? marks.first
            ?? UWBSpikeMark(meters: 0)
        let repeatIndex = rows.filter { $0.mark == target }.count + 1
        let row = UWBSpikeCapturedRow(
            mark: target,
            repeatIndex: repeatIndex,
            distanceMeters: observation.distanceMeters,
            azimuthDegrees: observation.azimuthDegrees,
            ageSeconds: observation.ageSeconds,
            directionSamples: observation.directionSamples,
            samples: observation.samples,
            arrowDegrees: observation.reading.arrowDeg,
            mode: observation.reading.mode,
            reason: observation.reading.reason,
            label: observation.reading.label,
            phase: observation.phase,
            cameraAssistance: observation.cameraAssistance
        )
        rows.append(row)
        return row
    }

    public mutating func remove(at index: Int) {
        guard rows.indices.contains(index) else { return }
        rows.remove(at: index)
    }

    public mutating func removeAll() {
        rows.removeAll()
    }

    // MARK: - The pasted text

    /// The paste-ready sheet. Deterministic: same inputs, same bytes.
    public func markdown(capturedAt: String) -> String {
        var lines: [String] = []
        let deviceText = device.isEmpty ? "unknown device" : device
        lines.append("## UWB spike run — \(deviceText) — \(capturedAt)")
        lines.append("")
        lines.append("- local precise/direction/extended: \(Self.capabilitiesText(localCapabilities))")
        lines.append("- peer precise/direction/extended: \(peerCapabilities.map(Self.capabilitiesText) ?? "unknown (no peer code read)")")
        if let tokenBytes {
            let capText = tokenFitsRangeCap.map { $0 ? "yes" : "no" } ?? "unknown"
            lines.append("- archived token: \(tokenBytes) B (fits the parked \(Self.rangeCapBytes) B RANGE cap: \(capText))")
        }
        if let codeFingerprint {
            lines.append("- code fingerprint: \(codeFingerprint)")
        }
        if let camera = cameraAssistanceText {
            lines.append("- camera assistance: \(camera)")
        }
        lines.append("")
        lines.append("Every row below was one tap at a tape mark. `mark_m` is the operator's tape mark, not a "
                     + "measurement; the six measured columns are the six rows "
                     + "`docs/ops/IOS-UWB-SPIKE.md` §4.1 asks a person to read off the screen.")
        lines.append("")
        lines.append("| mark_m | distance_raw_m | azimuth_deg | age_s | arrow | direction_samples | label |")
        lines.append("|---|---|---|---|---|---|---|")
        for mark in marks {
            let markRows = rows.filter { $0.mark == mark }
            if markRows.isEmpty {
                let note = mark.isOptional ? "not captured (optional)" : "not captured"
                lines.append("| \(mark.text) | \(note) | — | — | — | — | — |")
                continue
            }
            for row in markRows {
                lines.append("| \(row.markCell) | \(row.distanceCell) | \(row.azimuthCell) | \(row.ageCell) "
                             + "| \(row.arrowCell) | \(row.directionSamplesCell) | \(Self.inlineCode(row.label)) |")
            }
        }
        // A mark that is not in `marks` (an operator-chosen extra) must still appear: dropping it would lose a row.
        for row in rows where !marks.contains(row.mark) {
            lines.append("| \(row.markCell) | \(row.distanceCell) | \(row.azimuthCell) | \(row.ageCell) "
                         + "| \(row.arrowCell) | \(row.directionSamplesCell) | \(Self.inlineCode(row.label)) |")
        }

        lines.append("")
        if rows.isEmpty {
            lines.append("No rows: nothing was tapped, so this sheet has no measurement in it at all.")
        } else {
            lines.append("Per-row detail (`mode` · `reason` · `phase` · camera assist):")
            for mark in marks {
                for row in rows where row.mark == mark {
                    lines.append("- \(row.markCell) m: \(row.mode.rawValue) · \(row.reason.rawValue) · "
                                 + "\(row.phase.isEmpty ? "phase unknown" : row.phase) · camera assist "
                                 + (row.cameraAssistance ? "on" : "off"))
                }
            }
            for row in rows where !marks.contains(row.mark) {
                lines.append("- \(row.markCell) m: \(row.mode.rawValue) · \(row.reason.rawValue) · "
                             + "\(row.phase.isEmpty ? "phase unknown" : row.phase) · camera assist "
                             + (row.cameraAssistance ? "on" : "off"))
            }
        }

        let warnings = self.warnings
        if !warnings.isEmpty {
            lines.append("")
            lines.append("Warnings — these rows are not one clean run:")
            for warning in warnings { lines.append("- \(warning)") }
        }

        lines.append("")
        lines.append("Not in this block, because the app cannot measure them: the obstruction pass, the overhead "
                     + "pass and the background pass (`docs/ops/IOS-UWB-SPIKE.md` §4.1) — record those by hand.")
        return lines.joined(separator: "\n")
    }

    /// Things a reviewer must see before trusting the table. Empty when the sheet is one clean run.
    public var warnings: [String] {
        var warnings: [String] = []
        if let first = rows.first {
            let mixed = rows.contains { $0.cameraAssistance != first.cameraAssistance }
            if mixed {
                warnings.append("rows disagree on camera assistance — a camera-assisted angle is not a radio "
                                + "measurement (`UWB-FINDING` §5.1); split them into two sheets.")
            }
        }
        let notRunning = rows.filter { !$0.phase.hasPrefix("running") }
        if !notRunning.isEmpty {
            let marks = notRunning.map(\.markCell).joined(separator: ", ")
            warnings.append("captured while the session was not running (\(marks)) — a distance from a stopped "
                            + "session is not a tape measurement.")
        }
        let noSamples = rows.filter { $0.samples == 0 }
        if !noSamples.isEmpty {
            let marks = noSamples.map(\.markCell).joined(separator: ", ")
            warnings.append("no sample at \(marks) — the session produced nothing there; this is a finding, not "
                            + "a distance.")
        }
        if !missingMarks.isEmpty {
            let gaps = missingMarks.map(\.labelledText).joined(separator: ", ")
            warnings.append("marks with no tap: \(gaps).")
        }
        return warnings
    }

    /// `on` / `off` when every row agrees (or there are no rows), `mixed` when they do not.
    public var cameraAssistanceText: String? {
        guard let first = rows.first else { return nil }
        return rows.allSatisfy { $0.cameraAssistance == first.cameraAssistance }
            ? (first.cameraAssistance ? "on" : "off")
            : "mixed"
    }

    /// `UWB-FINDING` §3.1's parked cap, quoted so the pasted sheet explains itself without the doc at hand.
    public static let rangeCapBytes = 420

    static func capabilitiesText(_ capabilities: UWBPeerCapabilities) -> String {
        "\(yesNo(capabilities.supportsPreciseDistance))/\(yesNo(capabilities.supportsDirection))/"
            + "\(yesNo(capabilities.supportsExtendedDistance))"
    }

    static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

    /// A code span that cannot break the table: no newline, no stray backtick, and `|` escaped.
    static func inlineCode(_ text: String) -> String {
        let flattened = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "`", with: "'")
            .replacingOccurrences(of: "|", with: "\\|")
        return "`" + flattened + "`"
    }
}
#endif
