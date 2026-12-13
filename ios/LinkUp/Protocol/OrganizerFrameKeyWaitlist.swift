import Foundation

/// ANNOUNCE-PEER-RELAY (iOS seam): a signed organizer BCAST frame whose `key_id` this phone does not have yet is
/// **held**, not shown and not forgotten, and is re-verified through the ordinary receive path the moment the key
/// arrives.
///
/// The reference behaviour is `core/announce/ingest.mjs` (`INGEST_OUTCOME.pending`), where the same rule is
/// expressed for both arrival paths at once: "an announcement that arrives before the keys are fetched must be
/// re-verified once keys arrive rather than shown optimistically". Before this type, `RelayEngine.receive`
/// returned `.drop(.unknownKey)` — correct, but final: the desk's alert was lost even though the phone only
/// lacked the key, and the announcement feed's row never even reached the receive path
/// (`AnnouncementDTO.verifiedAnnouncement` returned nil, §5.3).
///
/// Two rules this type exists to keep, neither of which needs a wire change:
///
/// 1. **Holding is not trusting.** A held frame is invisible: it is not in `organizerAlerts`, raises no
///    notification, and counts as nothing delivered. Waiting for a key can only ever end in *verification*, so a
///    peer that forwards a frame it cannot verify gains nothing by making this phone wait.
/// 2. **One receive path.** `drain(into:)` does not verify anything itself — it hands the original bytes back to
///    the caller's ordinary receive path (`AppState.handleIncomingRawFrame`), so a frame that spent time on the
///    waitlist is judged by exactly the same codec, organizer key table and dedup set as a radio copy.
///
/// The waitlist is RAM-only and bounded: an announcement held across an app restart is simply lost, which is the
/// honest outcome for a frame this phone could not verify at the time (and the desk re-serves it over HTTP).
public final class OrganizerFrameKeyWaitlist {
    /// Raw, unmodified frame bytes, oldest first. Bounded by `cap`.
    private var held: [Data] = []
    private let cap: Int
    private let lock = NSLock()

    /// - Parameter cap: how many frames may be held at once (defaults to the §6.2 outbound queue cap; an
    ///   announcement flood must not be able to grow this without limit).
    public init(cap: Int = BLEConstants.queueCap) {
        self.cap = max(1, cap)
    }

    /// The single placement rule: a frame is held only when the *only* thing missing is the organizer key.
    ///
    /// A bad signature, a wrong `src_id`, an expired frame or a non-broadcast destination are verdicts, not
    /// waits, and are never held — so nothing on this list can be "displayed later" by any other route.
    public static func shouldHold(outcome: ReceiveOutcome) -> Bool {
        outcome == .drop(.unknownKey)
    }

    /// Number of frames currently waiting. Diagnostics only; this is never a display count.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return held.count
    }

    /// A snapshot of the held frames, oldest first (for tests and the debug log).
    public var frames: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    /// Holds `rawFrame` for a later re-verification.
    ///
    /// Identical bytes are only held once: the same announcement relayed by three peers is one wait, not three,
    /// and re-verifying it three times would be three chances to deliver it more than once.
    ///
    /// - Returns: `true` when the frame was newly held, `false` when it was already waiting.
    @discardableResult
    public func hold(_ rawFrame: Data) -> Bool {
        guard !rawFrame.isEmpty, rawFrame.count <= BLEConstants.maxFrameSize else { return false }
        lock.lock()
        defer { lock.unlock() }
        if held.contains(rawFrame) { return false }
        if held.count >= cap {
            // Bounded: the oldest wait goes. Nothing is displayed either way.
            held.removeFirst()
        }
        held.append(rawFrame)
        return true
    }

    /// Hands every held frame to `receive`, which must answer `true` when the frame no longer needs holding (it
    /// was delivered, or it was refused for a reason a key can no longer fix).
    ///
    /// Frames the handler answers `false` for stay held, still oldest first.
    ///
    /// - Returns: how many frames left the waitlist.
    @discardableResult
    public func drain(into receive: (Data) -> Bool) -> Int {
        lock.lock()
        let snapshot = held
        held = []
        lock.unlock()

        var stillWaiting: [Data] = []
        var resolved = 0
        for rawFrame in snapshot {
            if receive(rawFrame) {
                resolved += 1
            } else {
                stillWaiting.append(rawFrame)
            }
        }

        lock.lock()
        // Anything held during the drain (a re-hold, or a new frame from the radio) is newer than the snapshot.
        held = stillWaiting + held
        lock.unlock()
        return resolved
    }
}
