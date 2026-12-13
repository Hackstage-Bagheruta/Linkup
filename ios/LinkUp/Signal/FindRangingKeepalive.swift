import Foundation

/// FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6): whether a Find surface may (re)attempt the session's
/// Nearby Interaction start — the decision, separated from the call so a Linux host can prove it.
///
/// # The field trace this answers
///
/// 09:03–09:06 on the test build (deab131): the *opener's* token retry worked — `request → timedOut → a new
/// request every ~9 s, 20+ attempts, no dead token sent` — but there was **no ranging on either phone**, and the
/// responder had **0 `find_gate` records** while still writing `prompt_state_changed`. The responder's Find session
/// was open (that is what `prompt_state_changed` means; see below), so its NI session had either been refused once at
/// open or had died since — and **nothing ever asked for it again**:
///
/// * `AppState.startFind` (`AppState.swift:4795`) is the only caller of `RadarUWBCoordinator.startFind`, and it runs
///   exactly once per Find session;
/// * a session that dies calls `PrecisionRanging.stop()` (`PrecisionRanging.swift:511`), which leaves the state at
///   `.bluetooth` and no retry;
/// * the 1 s tick (`AppState.radar6CountTick`) runs while Find is open but never touches the ranging start;
/// * the Compass dial's tap (`CompassDialView.swift:63` → `RadarView.swift:19`) only *reveals* the Find screen
///   (`findMinimized = false`), and `FindFriendView.onAppear` sets the idle timer — neither re-attempts the start.
///
/// So a Find session can sit open, with guidance ticking and the other phone's token requests going unanswered
/// (a phone with no `NISession` has no local token to answer with — `noLocalTokenYet` → `stale_token`), for as long
/// as the user keeps the screen open. To the other phone that reads as "UWB does nothing"; on this phone it reads as
/// a distance and an arrow-shaped prompt with no radio behind either.
///
/// # Why `prompt_state_changed` implies the session was open
///
/// `logFindTurn` (`AppState.swift:4628`) and `noteFindTurnSample` (`:4616`) both start with
/// `guard findFriendId != nil else { return }`, and `findFriendId` is written only by `startFind`
/// (`AppState.swift:4840`). So turn guidance **cannot** exist without a Find session — see
/// `docs/ops/FIND-COMPASS-TAB-STARTFIND.md` §1 for the full call-path refutation of the "guidance without
/// startFind" reading of the trace.
///
/// # The rule
///
/// One attempt per `retryIntervalSec` while the session has **no** NI session behind it, whatever surface asks
/// (the 1 s tick, the Compass dial's tap, the Find screen appearing). A live or negotiating session never asks; a
/// peer **denial** is never retried automatically (the peer said no — a fresh Find, i.e. a user action, may ask
/// again); an unpaired friend or a closed Find never asks, and the surfaces that *leave* Find call `stopFind()`
/// unchanged.
///
/// Every attempt goes through the same consent + gate path as `RadarView.openFind`
/// (`AppState.startFind` → `RadarUWBCoordinator.startFind` → `ranging.setConsent(true)` +
/// `ranging.start(ignoringFlag: true)`), so each one writes exactly one `find_gate` record
/// (`PrecisionRanging.record`, `PrecisionRanging.swift:368-380`) — the field trace's own evidence.
///
/// Pure and deterministic: no clocks, no I/O, no platform types — the caller passes `now`.
public enum FindRangingKeepalive {
    /// What the ranging layer is doing right now, in the keepalive's own vocabulary so this file depends on nothing.
    public enum Session: Equatable, Sendable, CaseIterable {
        /// No NI session: never started, refused at the gate, or stopped since. The only state that may re-attempt.
        case none
        /// Preparing/negotiating a session (token exchange in flight).
        case negotiating
        /// A session exists but no fresh observation yet.
        case waiting
        /// A session exists and is ranging.
        case precision
        /// The peer denied this session. Never retried automatically.
        case denied
    }

    /// How often a surface may re-attempt the start while the Find session has no NI session, seconds.
    ///
    /// The opener's own token retry cycle is ~9 s (`responseWindowSec` 8 s + a beat), so 5 s guarantees the responder
    /// re-attempts *inside* one of the opener's retry windows instead of landing between them, and bounds a phone
    /// that can never start (no U1/U2 hardware, NI off) to one `find_gate` record every 5 s — a rate a field log can
    /// read, not a rate that hammers the radio.
    public static let retryIntervalSec: Double = 5

    /// May this surface attempt a (re)start of the Find session's ranging now?
    ///
    /// - Find closed or friend unpaired → `false` (and leaving a Find surface still means `stopFind()`).
    /// - A session exists, is being negotiated, or the peer denied → `false`.
    /// - No session: `true` on the first ask, then at most once per `retryIntervalSec`.
    public static func shouldAttempt(findOpen: Bool, paired: Bool, session: Session,
                                     lastAttemptAt: Double?, now: Double) -> Bool {
        guard findOpen, paired else { return false }
        guard session == .none else { return false }
        guard now.isFinite else { return false }
        guard let lastAttemptAt, lastAttemptAt.isFinite else { return true }
        return now - lastAttemptAt >= retryIntervalSec
    }
}
