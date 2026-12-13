import Foundation

// LOW-6 (1837bea6): map issue reports, iOS port of core/reports/report.mjs (docs/spec/LOW-6.md).

// MARK: - Categories (§3) — the only category / threshold / TTL table on iOS

/// LOW-6 §3. `code` is the wire value and is never reordered. The TTLs are provisional (the human lead may
/// change them): change them here only, together with core/reports and Android.
public struct IssueReportCategory: Equatable, Hashable, Sendable, Identifiable {
    public let code: UInt8
    /// Stable id, as in the vectors (`medical`, `long_queue`, …).
    public let id: String
    /// Release wording (LOW-6 §3).
    public let label: String
    /// Yes votes at which the report is Confirmed (escalated) for organizers.
    public let threshold: Int
    /// REPORT `ttl_sec` must be exactly this.
    public let ttlSec: UInt16
    /// SF Symbol shown on the map dot and in the picker (iOS 16 symbols only).
    public let symbol: String

    public static let all: [IssueReportCategory] = [
        IssueReportCategory(code: 0, id: "overcrowding", label: "Overcrowding / dangerous crowd",
                            threshold: 10, ttlSec: 1_800, symbol: "person.3.fill"),
        IssueReportCategory(code: 1, id: "medical", label: "Medical emergency nearby",
                            threshold: 3, ttlSec: 1_800, symbol: "cross.case.fill"),
        IssueReportCategory(code: 2, id: "fight", label: "Fight / aggressive behavior",
                            threshold: 3, ttlSec: 1_200, symbol: "hand.raised.fill"),
        IssueReportCategory(code: 3, id: "lost_person", label: "Lost child / lost person",
                            threshold: 3, ttlSec: 3_600, symbol: "person.fill.questionmark"),
        IssueReportCategory(code: 4, id: "fire_smoke", label: "Fire / smoke",
                            threshold: 3, ttlSec: 1_800, symbol: "flame.fill"),
        IssueReportCategory(code: 5, id: "blocked_exit", label: "Blocked exit / path",
                            threshold: 10, ttlSec: 3_600, symbol: "xmark.octagon.fill"),
        IssueReportCategory(code: 6, id: "toilets_unusable", label: "Toilets unusable / out of service",
                            threshold: 25, ttlSec: 10_800, symbol: "toilet.fill"),
        IssueReportCategory(code: 7, id: "no_water", label: "Out of water / water point not working",
                            threshold: 25, ttlSec: 10_800, symbol: "drop.fill"),
        IssueReportCategory(code: 8, id: "spill_flooding", label: "Spill / flooding / slippery ground",
                            threshold: 25, ttlSec: 7_200, symbol: "water.waves"),
        IssueReportCategory(code: 9, id: "long_queue", label: "Long queue (bar / food / entrance)",
                            threshold: 25, ttlSec: 1_800, symbol: "hourglass"),
    ]

    public static func category(code: UInt8) -> IssueReportCategory? {
        all.first { $0.code == code }
    }
}

// MARK: - Constants & pure rules (§2, §4, §5)

public enum IssueReportRules {
    public static let payloadVersion: UInt8 = 0x01
    public static let selfSignedKeyId: UInt8 = 0x00
    public static let reportPayloadLen = 44
    public static let votePayloadLen = 44
    public static let resolvePayloadLen = 11
    public static let resolveTtlSec: UInt16 = 21_600
    /// Votes travel at most until the report expires, and never longer than 1 h.
    public static let maxVoteTtlSec: UInt16 = 3_600
    /// The default venue's bounds (MEET-1 §1 parity, inclusive) — derived from `venues.json`, not a literal.
    /// Admission is checked against every venue by `inBounds` below (task 850023c5: Nibiru or Sala Halo).
    public static let bounds = MeetLink.festivalBounds
    /// Every venue's `selection_bbox`, in `venues.json` order (Nibiru, Sala Halo) — mirrors core `VENUE_BOUNDS`.
    public static var venueBounds: [VenueBounds.Box] { VenueBounds.bundled }
    public static let rateLimitReports = 3
    public static let rateLimitWindowSec: UInt32 = 600
    public static let promptRadiusM: Double = 50
    public static let earthRadiusM: Double = 6_371_008.8
    public static let maxPendingVotes = 1_024
    /// §5: the Report button needs a GPS fix at most this old.
    public static let maxFixAgeSec: TimeInterval = 120

    /// Integer microdegrees, half away from zero (MEET-1). `nil` for non-finite input.
    public static func toMicro(_ deg: Double) -> Int32? {
        guard deg.isFinite, abs(deg) <= 180 else { return nil }
        let m = Int32((abs(deg) * 1e6 + 0.5).rounded(.down))
        return deg < 0 ? -m : m
    }

    /// True when the fix is inside ANY venue we accept reports for (task 850023c5). Same rule as core
    /// `inBounds` (multi-venue) and Android `ReportConstants.VENUE_BOUNDS.any { it.contains(...) }`.
    public static func inBounds(latE6: Int32, lonE6: Int32) -> Bool {
        VenueBounds.contains(latE6: latE6, lonE6: lonE6)
    }

    /// VOTE `ttl_sec`: `min(3600, report expires_at − now)`, at least 1.
    public static func voteTtlSec(reportExpiresAt: UInt32, now: UInt32) -> UInt16 {
        let remaining = reportExpiresAt > now ? reportExpiresAt - now : 0
        return UInt16(max(1, min(UInt32(maxVoteTtlSec), remaining)))
    }

    /// Symmetric rate-limit window: |a − b| < 600 s.
    static func withinRateWindow(_ a: UInt32, _ b: UInt32) -> Bool {
        (a > b ? a - b : b - a) < rateLimitWindowSec
    }

    /// Sender side (§4.1): may this device originate another REPORT at `now`?
    public static func canSendReport(ownReportTimes: [UInt32], now: UInt32) -> Bool {
        ownReportTimes.filter { withinRateWindow(now, $0) }.count < rateLimitReports
    }

    /// Haversine distance in metres (spherical Earth, mean radius 6371008.8 m).
    public static func distanceM(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rad = Double.pi / 180
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = pow(sin(dLat / 2), 2) + cos(lat1 * rad) * cos(lat2 * rad) * pow(sin(dLon / 2), 2)
        return 2 * earthRadiusM * asin(min(1, a.squareRoot()))
    }

    /// §5: "Is this still valid?" once per report, within 50 m, never for own reports or after voting.
    public static func shouldPrompt(
        status: IssueReportStatus,
        distance: Double,
        isOwnReport: Bool,
        alreadyVoted: Bool,
        alreadyPrompted: Bool
    ) -> Bool {
        status.isVisible && distance <= promptRadiusM && !isOwnReport && !alreadyVoted && !alreadyPrompted
    }
}

// MARK: - Status (§4.4)

public enum IssueReportStatus: String, Equatable, Hashable, Sendable {
    case active
    case escalated
    case expired
    case resolved

    /// Active and escalated (Confirmed) reports show on the map.
    public var isVisible: Bool { self == .active || self == .escalated }
}

public struct IssueReportState: Equatable, Sendable {
    public let yes: Int
    public let no: Int
    public let status: IssueReportStatus
}

// MARK: - ReportStore (§4), deterministic, events applied in arrival order

public struct IssueReportStore: Equatable {
    public struct Report: Equatable, Sendable {
        public let id: Data
        public let category: UInt8
        public let latE6: Int32
        public let lonE6: Int32
        public let createdAt: UInt32
        public let expiresAt: UInt32
        public let reporter: Data
        public fileprivate(set) var votes: [Data: Bool]
        public fileprivate(set) var resolved: Bool

        public var latitude: Double { Double(latE6) / 1e6 }
        public var longitude: Double { Double(lonE6) / 1e6 }
    }

    public enum ApplyResult: String, Equatable, Sendable {
        case accepted
        case duplicate
        case rateLimited = "rate_limited"
        case pending
        case ownReport = "own_report"
        case duplicateVoter = "duplicate_voter"
        case counted
        case resolved
        case resolvedUnknown = "resolved_unknown"
        case ignored
    }

    public private(set) var reports: [Data: Report] = [:]
    private var acceptedByReporter: [Data: [UInt32]] = [:]
    private var pendingVotes: [IssueReportEvent] = []
    private var resolvedIds: Set<Data> = []

    public init() {}

    public var pendingVoteCount: Int { pendingVotes.count }

    @discardableResult
    public mutating func apply(_ event: IssueReportEvent) -> ApplyResult {
        switch event.body {
        case .report: return applyReport(event)
        case .vote: return applyVote(event)
        case let .resolve(_, reportId): return applyResolve(reportId: reportId)
        }
    }

    private mutating func applyReport(_ e: IssueReportEvent) -> ApplyResult {
        guard case let .report(code, latE6, lonE6) = e.body,
              let category = IssueReportCategory.category(code: code) else { return .ignored }
        if reports[e.msgId] != nil { return .duplicate }
        let times = acceptedByReporter[e.srcId, default: []]
        if times.filter({ IssueReportRules.withinRateWindow(e.createdAt, $0) }).count >= IssueReportRules.rateLimitReports {
            return .rateLimited
        }
        acceptedByReporter[e.srcId, default: []].append(e.createdAt)
        reports[e.msgId] = Report(
            id: e.msgId,
            category: code,
            latE6: latE6,
            lonE6: lonE6,
            createdAt: e.createdAt,
            expiresAt: e.createdAt &+ UInt32(category.ttlSec),
            reporter: e.srcId,
            votes: [:],
            resolved: resolvedIds.contains(e.msgId)
        )
        let waiting = pendingVotes.filter { $0.reportIdForVote == e.msgId }
        pendingVotes.removeAll { $0.reportIdForVote == e.msgId }
        for vote in waiting {
            applyVote(vote)
        }
        return .accepted
    }

    @discardableResult
    private mutating func applyVote(_ e: IssueReportEvent) -> ApplyResult {
        guard case let .vote(yes, reportId) = e.body else { return .ignored }
        guard var report = reports[reportId] else {
            if pendingVotes.count >= IssueReportRules.maxPendingVotes {
                pendingVotes.removeFirst()
            }
            pendingVotes.append(e)
            return .pending
        }
        if e.srcId == report.reporter { return .ownReport }
        if report.votes[e.srcId] != nil { return .duplicateVoter }
        report.votes[e.srcId] = yes
        reports[reportId] = report
        return .counted
    }

    private mutating func applyResolve(reportId: Data) -> ApplyResult {
        resolvedIds.insert(reportId)
        guard var report = reports[reportId] else { return .resolvedUnknown }
        report.resolved = true
        reports[reportId] = report
        return .resolved
    }

    /// resolved > expired (TTL, or No > Yes + 1: the reporter counts as one Yes) > escalated > active.
    public func state(id: Data, now: UInt32) -> IssueReportState? {
        guard let report = reports[id] else { return nil }
        let yes = report.votes.values.filter { $0 }.count
        let no = report.votes.count - yes
        let threshold = IssueReportCategory.category(code: report.category)?.threshold ?? Int.max
        let status: IssueReportStatus
        if report.resolved {
            status = .resolved
        } else if now >= report.expiresAt || no > yes + 1 {
            status = .expired
        } else if yes >= threshold {
            status = .escalated
        } else {
            status = .active
        }
        return IssueReportState(yes: yes, no: no, status: status)
    }

    /// Forgets reports (and rate-limit times) well past their expiry. A late copy of a pruned REPORT is
    /// already dropped as expired by the relay pipeline (§6.1 step 2), so this does not change outcomes.
    public mutating func prune(now: UInt32) {
        let slack: UInt32 = 600
        reports = reports.filter { $0.value.expiresAt &+ slack > now }
        acceptedByReporter = acceptedByReporter.compactMapValues { times in
            let kept = times.filter { $0 &+ 2 * IssueReportRules.rateLimitWindowSec > now }
            return kept.isEmpty ? nil : kept
        }
    }
}

private extension IssueReportEvent {
    var reportIdForVote: Data? {
        if case let .vote(_, reportId) = body { return reportId }
        return nil
    }
}

// MARK: - UI model

/// One report as the app shows it (map dot, detail sheet, organizer list).
public struct IssueReportPin: Identifiable, Equatable, Sendable {
    public let id: Data
    public let category: IssueReportCategory
    public let latitude: Double
    public let longitude: Double
    public let createdAt: UInt32
    public let expiresAt: UInt32
    public let yes: Int
    public let no: Int
    public let status: IssueReportStatus
    /// Reported by this phone's anonymous key.
    public let isOwn: Bool
    /// This phone already answered Yes/No.
    public let hasVoted: Bool
    /// BLE-only counts are a subset of all votes (§4.5): shown with "~".
    public let countsAreApproximate: Bool

    public var isConfirmed: Bool { status == .escalated }

    /// "~2/3": Yes votes over the category threshold.
    public var confirmationsText: String {
        "\(countsAreApproximate ? "~" : "")\(yes)/\(category.threshold)"
    }

    public var canVote: Bool { status.isVisible && !isOwn && !hasVoted }
}

/// Whether the Report button can be used now (§5).
public enum IssueReportAvailability: Equatable, Sendable {
    case ready
    case noFix
    case outsideFestival
    case rateLimited

    /// Attendee wording shown under a disabled Report button.
    public var message: String? {
        switch self {
        case .ready: return nil
        case .noFix: return "Waiting for your GPS position."
        case .outsideFestival: return "Reports work only inside the festival area."
        case .rateLimited: return "Try again in a few minutes."
        }
    }
}
