import XCTest

@testable import LinkUp

/// SPIKE-COPY-RESULTS (task `b3f7d823`): the one-tap field sheet of `docs/ops/IOS-UWB-SPIKE.md` §4.1.
///
/// These are the honesty rules the pasted document depends on, held where they can be checked with no radio:
/// a distance the OS never gave is `no sample` and not `0.00`, a bearing it never measured is `nil` and not `0`,
/// the arrow column is the arrow the screen drew, and a missing mark stays visible as a gap.
final class UWBSpikeResultsTests: XCTestCase {
    // MARK: - Fixtures

    private func reading(mode: UWBSpikeReading.Mode,
                         reason: UWBSpikeReading.Reason = .ok,
                         label: String = "~1.9 m",
                         arrowDeg: Double? = nil,
                         distanceMeters: Float? = 1.87) -> UWBSpikeReading {
        UWBSpikeReading(mode: mode, reason: reason, label: label, arrowDeg: arrowDeg, distanceMeters: distanceMeters)
    }

    /// A row as the screen would have it at 1 m with a live, measured bearing.
    private func arrowObservation(label: String = "~1.9 m") -> UWBSpikeObservation {
        UWBSpikeObservation(
            reading: reading(mode: .arrow, label: label, arrowDeg: 12),
            distanceMeters: 1.87,
            azimuthDegrees: 12.4,
            ageSeconds: 0.06,
            directionSamples: 31,
            samples: 38,
            phase: "running · direction expected: true",
            cameraAssistance: false
        )
    }

    private func distanceOnlyObservation(label: String = "~0.6 m · direction unknown",
                                         distanceMeters: Float? = 0.61) -> UWBSpikeObservation {
        UWBSpikeObservation(
            reading: reading(mode: .lookAround,
                             reason: .uwbDirectionMissing,
                             label: label,
                             distanceMeters: distanceMeters),
            distanceMeters: distanceMeters,
            azimuthDegrees: nil,
            ageSeconds: nil,
            directionSamples: 0,
            samples: 38,
            phase: "running · direction expected: true",
            cameraAssistance: false
        )
    }

    private func emptyObservation() -> UWBSpikeObservation {
        UWBSpikeObservation(
            reading: reading(mode: .noData,
                             reason: .uwbDistanceUnavailable,
                             label: "Nearby, no direction",
                             distanceMeters: nil),
            distanceMeters: nil,
            azimuthDegrees: nil,
            ageSeconds: nil,
            directionSamples: 0,
            samples: 0,
            phase: "running · direction expected: true",
            cameraAssistance: false
        )
    }

    private func sheet(rows: [UWBSpikeObservation] = [],
                       marks: [UWBSpikeMark] = UWBSpikeMark.fieldKit) -> UWBSpikeResultsSheet {
        var sheet = UWBSpikeResultsSheet(
            device: "iPhone · iOS 17.4",
            localCapabilities: UWBPeerCapabilities(supportsPreciseDistance: true,
                                                   supportsDirection: true,
                                                   supportsExtendedDistance: false),
            peerCapabilities: UWBPeerCapabilities(supportsPreciseDistance: true,
                                                  supportsDirection: true,
                                                  supportsExtendedDistance: false),
            tokenBytes: 463,
            tokenFitsRangeCap: false,
            codeFingerprint: "1a2b3c4d",
            marks: marks
        )
        for observation in rows { sheet.capture(observation) }
        return sheet
    }

    // MARK: - Marks

    func testTheMarksAreTheFieldKitMarksAndTheOptionalOneIsMarked() {
        let marks = UWBSpikeMark.fieldKit
        XCTAssertEqual(marks.map(\.text), ["0.5", "1", "3", "5", "8"])
        XCTAssertEqual(marks.filter(\.isOptional).map(\.text), ["8"])
        XCTAssertEqual(marks.last?.labelledText, "8 (optional)")
        XCTAssertEqual(marks.first?.labelledText, "0.5")
    }

    func testMarkTextDropsTrailingZerosAndKeepsHalfMetres() {
        XCTAssertEqual(UWBSpikeMark(meters: 0.5).text, "0.5")
        XCTAssertEqual(UWBSpikeMark(meters: 1).text, "1")
        XCTAssertEqual(UWBSpikeMark(meters: 3).text, "3")
        XCTAssertEqual(UWBSpikeMark(meters: 5).text, "5")
        XCTAssertEqual(UWBSpikeMark(meters: 12.25).text, "12.25")
    }

    // MARK: - One tap per mark

    func testTheFirstTapRecordsTheHalfMetreMarkAndTheNextTapAdvances() {
        var sheet = sheet()
        XCTAssertEqual(sheet.nextMark?.text, "0.5")

        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.rows.map(\.mark.text), ["0.5"])
        XCTAssertEqual(sheet.nextMark?.text, "1")

        sheet.capture(arrowObservation())
        XCTAssertEqual(sheet.rows.map(\.mark.text), ["0.5", "1"])
        XCTAssertEqual(sheet.nextMark?.text, "3")
    }

    func testTheOptionalEightMetreMarkIsOfferedLastAndOnlyAfterTheFour() {
        var sheet = sheet()
        for _ in 0..<3 { sheet.capture(distanceOnlyObservation()) }
        XCTAssertEqual(sheet.rows.map(\.mark.text), ["0.5", "1", "3"])
        XCTAssertEqual(sheet.nextMark?.text, "5")

        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.rows.map(\.mark.text), ["0.5", "1", "3", "5"])
        XCTAssertEqual(sheet.nextMark?.text, "8")
        XCTAssertEqual(sheet.nextMark?.isOptional, true)

        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.rows.map(\.mark.text), ["0.5", "1", "3", "5", "8"])
        XCTAssertNil(sheet.nextMark)
    }

    func testASecondTapAtTheSameMarkIsARepeatRowAndNeverAnOverwrite() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation(), at: UWBSpikeMark(meters: 1))
        sheet.capture(distanceOnlyObservation(distanceMeters: 1.94), at: UWBSpikeMark(meters: 1))

        XCTAssertEqual(sheet.rows.count, 2)
        XCTAssertEqual(sheet.rows.map(\.markCell), ["1", "1 (repeat 2)"])
        XCTAssertEqual(sheet.rows.map(\.distanceCell), ["0.61", "1.94"])
    }

    func testRemovingARowOpensItsMarkAgain() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation())
        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.nextMark?.text, "3")

        sheet.remove(at: 0)
        XCTAssertEqual(sheet.rows.count, 1)
        XCTAssertEqual(sheet.nextMark?.text, "0.5")

        sheet.remove(at: 99)
        XCTAssertEqual(sheet.rows.count, 1, "an out-of-range delete must not remove anything")

        sheet.removeAll()
        XCTAssertTrue(sheet.rows.isEmpty)
        XCTAssertEqual(sheet.missingMarks.count, UWBSpikeMark.fieldKit.count)
    }

    // MARK: - The six rows, one column each

    func testAMeasuredBearingFillsAllSixColumns() {
        var sheet = sheet()
        sheet.capture(arrowObservation())
        let row = sheet.rows[0]

        XCTAssertEqual(row.distanceCell, "1.87")
        XCTAssertEqual(row.azimuthCell, "12.4")
        XCTAssertEqual(row.ageCell, "0.06")
        XCTAssertEqual(row.arrowCell, "yes (12°)")
        XCTAssertEqual(row.directionSamplesCell, "31/38")
        XCTAssertEqual(row.label, "~1.9 m")
    }

    func testNoSampleIsNoSampleAndNeverZeroMetres() {
        var sheet = sheet()
        sheet.capture(emptyObservation())
        let row = sheet.rows[0]

        XCTAssertEqual(row.distanceCell, "no sample")
        XCTAssertNotEqual(row.distanceCell, "0.00")
        XCTAssertEqual(row.azimuthCell, "nil")
        XCTAssertEqual(row.ageCell, "nil")
        XCTAssertEqual(row.arrowCell, "no")
        XCTAssertEqual(row.directionSamplesCell, "0/0")
    }

    func testNoMeasuredBearingIsNilAndNeverZeroDegrees() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation())
        let row = sheet.rows[0]

        XCTAssertEqual(row.azimuthCell, "nil")
        XCTAssertNotEqual(row.azimuthCell, "0.0")
        XCTAssertEqual(row.arrowCell, "no")
        XCTAssertEqual(row.distanceCell, "0.61")
    }

    func testTheArrowColumnIsTheArrowTheScreenDrew() {
        // A stale bearing: the OS measured an azimuth, the 5 s hold expired, so `UWBSpikeFinding` refuses the arrow
        // and the screen shows `look_around`. The sheet must say `no` even though the azimuth is still known.
        let stale = UWBSpikeObservation(
            reading: reading(mode: .lookAround, reason: .directionStale, label: "~3.2 m · direction unknown"),
            distanceMeters: 3.21,
            azimuthDegrees: 88.0,
            ageSeconds: 7.3,
            directionSamples: 12,
            samples: 40,
            phase: "running · direction expected: true",
            cameraAssistance: false
        )
        var sheet = sheet()
        sheet.capture(stale)
        let row = sheet.rows[0]

        XCTAssertNil(row.arrowDegrees)
        XCTAssertEqual(row.arrowCell, "no")
        XCTAssertEqual(row.azimuthCell, "88.0", "the raw angle and its age stay visible: they are the measurement")
        XCTAssertEqual(row.ageCell, "7.30")
    }

    func testANonFiniteDistanceIsTreatedAsNoSample() {
        var sheet = sheet()
        sheet.capture(UWBSpikeObservation(reading: reading(mode: .noData,
                                                           reason: .uwbDistanceUnavailable,
                                                           label: "Nearby, no direction",
                                                           distanceMeters: nil),
                                          distanceMeters: .nan,
                                          phase: "running · direction expected: true"))
        XCTAssertEqual(sheet.rows[0].distanceCell, "no sample")
    }

    func testALabelWithAPipeOrBacktickCannotBreakTheTable() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation(label: "~1.9 m | `direction unknown`"))
        let markdown = sheet.markdown(capturedAt: "2026-12-13T07:40:12Z")
        let tableRow = markdown.split(separator: "\n").first { $0.hasPrefix("| 0.5 |") }

        XCTAssertNotNil(tableRow)
        // Seven cells: the mark plus the six measured columns. A stray `|` inside the label would add a cell.
        XCTAssertEqual(tableRow!.components(separatedBy: " | ").count, 7)
        XCTAssertTrue(tableRow!.contains("\\|"), "the pipe inside the label must be escaped")
        XCTAssertTrue(tableRow!.contains("'direction unknown'"),
                      "a backtick inside the label is normalised, so it cannot close the code span early")
    }

    // MARK: - The pasted document

    func testThePastedSheetCarriesTheContextAndEveryMarkRowInFieldKitOrder() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation())
        sheet.capture(arrowObservation())
        let markdown = sheet.markdown(capturedAt: "2026-12-13T07:40:12Z")

        XCTAssertTrue(markdown.contains("## UWB spike run — iPhone · iOS 17.4 — 2026-12-13T07:40:12Z"))
        XCTAssertTrue(markdown.contains("- local precise/direction/extended: yes/yes/no"))
        XCTAssertTrue(markdown.contains("- peer precise/direction/extended: yes/yes/no"))
        XCTAssertTrue(markdown.contains("- archived token: 463 B (fits the parked 420 B RANGE cap: no)"))
        XCTAssertTrue(markdown.contains("- code fingerprint: 1a2b3c4d"))
        XCTAssertTrue(markdown.contains("- camera assistance: off"))
        XCTAssertTrue(markdown.contains("| mark_m | distance_raw_m | azimuth_deg | age_s | arrow | direction_samples | label |"))
        XCTAssertTrue(markdown.contains("| 0.5 | 0.61 | nil | nil | no | 0/38 | `~0.6 m · direction unknown` |"))
        XCTAssertTrue(markdown.contains("| 1 | 1.87 | 12.4 | 0.06 | yes (12°) | 31/38 | `~1.9 m` |"))
        // Marks that were never tapped stay visible, and the optional one says so.
        XCTAssertTrue(markdown.contains("| 3 | not captured |"))
        XCTAssertTrue(markdown.contains("| 5 | not captured |"))
        XCTAssertTrue(markdown.contains("| 8 | not captured (optional) |"))
    }

    func testAnUnknownPeerIsUnknownAndNotEmpty() {
        var sheet = UWBSpikeResultsSheet(device: "iPhone · iOS 16.4")
        sheet.localCapabilities = UWBPeerCapabilities(supportsPreciseDistance: true)
        sheet.capture(distanceOnlyObservation())
        let markdown = sheet.markdown(capturedAt: "2026-12-13T07:40:12Z")

        XCTAssertTrue(markdown.contains("- peer precise/direction/extended: unknown (no peer code read)"))
        XCTAssertTrue(markdown.contains("- local precise/direction/extended: yes/no/no"))
        XCTAssertFalse(markdown.contains("archived token"), "no token measured yet, so no token line")
        XCTAssertFalse(markdown.contains("code fingerprint"))
    }

    func testTheSheetIsDeterministic() {
        var sheet = sheet()
        sheet.capture(arrowObservation())
        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.markdown(capturedAt: "2026-12-13T07:40:12Z"),
                       sheet.markdown(capturedAt: "2026-12-13T07:40:12Z"))
    }

    func testTheSheetNeverCarriesATokenUriOrATypedCode() {
        // Both are on this screen, and neither may ever be pasted into a document: a discovery token handed out is a
        // live session on that phone (`UWB-FINDING` §3.3). The sheet is allowed the byte count and the fingerprint.
        var sheet = sheet()
        sheet.capture(arrowObservation())
        let markdown = sheet.markdown(capturedAt: "2026-12-13T07:40:12Z")

        XCTAssertFalse(markdown.contains("linkup://uwb-spike"))
        XCTAssertFalse(markdown.contains("UWB1-"))
        XCTAssertFalse(markdown.contains("base64"))
    }

    func testAnEmptySheetSaysSoInsteadOfPrintingAnEmptyTable() {
        let markdown = sheet().markdown(capturedAt: "2026-12-13T07:40:12Z")
        XCTAssertTrue(markdown.contains("No rows: nothing was tapped, so this sheet has no measurement in it at all."))
        for mark in UWBSpikeMark.fieldKit {
            XCTAssertTrue(markdown.contains("| \(mark.text) | not captured"))
        }
    }

    // MARK: - Warnings a reviewer needs

    func testRowsFromDifferentCameraAssistanceRunsAreFlagged() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation())
        var cameraOn = arrowObservation()
        cameraOn.cameraAssistance = true
        sheet.capture(cameraOn)

        XCTAssertEqual(sheet.cameraAssistanceText, "mixed")
        XCTAssertTrue(sheet.warnings.contains { $0.contains("disagree on camera assistance") })
        XCTAssertTrue(sheet.markdown(capturedAt: "2026-12-13T07:40:12Z").contains("Warnings"))
    }

    func testARowCapturedOutsideRunningIsFlagged() {
        var stopped = arrowObservation()
        stopped.phase = "stopped · app backgrounded"
        var sheet = sheet()
        sheet.capture(stopped)

        XCTAssertTrue(sheet.warnings.contains { $0.contains("not running (0.5)") })
    }

    func testARowWithNoSampleIsAWarningNotADistance() {
        var sheet = sheet()
        sheet.capture(emptyObservation())
        XCTAssertTrue(sheet.warnings.contains { $0.contains("no sample at 0.5") })
    }

    func testMissingMarksAreListedWithTheOptionalOneMarked() {
        var sheet = sheet()
        sheet.capture(distanceOnlyObservation())
        XCTAssertEqual(sheet.missingMarks.map(\.labelledText), ["1", "3", "5", "8 (optional)"])
        XCTAssertTrue(sheet.warnings.contains { $0.contains("marks with no tap: 1, 3, 5, 8 (optional).") })
    }

    func testACleanFullRunOfTheFourMarksCarriesNoWarningsAtAll() {
        var sheet = sheet(marks: [UWBSpikeMark(meters: 0.5), UWBSpikeMark(meters: 1),
                                  UWBSpikeMark(meters: 3), UWBSpikeMark(meters: 5)])
        for _ in 0..<4 { sheet.capture(arrowObservation()) }
        XCTAssertEqual(sheet.cameraAssistanceText, "off")
        XCTAssertEqual(sheet.warnings, [])
        XCTAssertFalse(sheet.markdown(capturedAt: "2026-12-13T07:40:12Z").contains("Warnings"))
    }

    func testTheOptionalMarkLeftEmptyIsTheOneWarningInAnOtherwiseCleanRun() {
        var sheet = sheet()
        for _ in 0..<4 { sheet.capture(arrowObservation()) }
        XCTAssertEqual(sheet.warnings, ["marks with no tap: 8 (optional)."])
        XCTAssertTrue(sheet.markdown(capturedAt: "2026-12-13T07:40:12Z").contains("Warnings"))
    }
}
