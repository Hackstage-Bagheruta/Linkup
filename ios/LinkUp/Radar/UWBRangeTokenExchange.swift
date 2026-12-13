#if DEBUG
import Foundation

// MARK: - UWB-FIND-TOKEN: a real `AuthenticatedRangingExchange`, carried over the existing LinkUp BLE link

/// Why the exchange refused to hand a token to `PrecisionRanging`. Every one of these is a *refusal*, i.e. the
/// caller gets an error and no session runs; there is no degraded mode, because a token is either the peer's
/// live discovery token or it is nothing (`docs/spec/UWB-FINDING.md` REQ-C).
public enum UWBRangeTokenRefusal: String, Error, Equatable, Sendable, CaseIterable {
    /// The BLE side refused to queue the carrier (transport stopped, or no link and no way to open one).
    case noTransport
    /// Not a paired friend: the exchange only ever talks to a paired peer.
    case unpairedPeer
    /// A carrier arrived from (or a response named) a phone we can NAME and that is not the friend we asked.
    case wrongPeer
    /// The transport could not name the link that delivered the carrier, so it is not attributable to any friend.
    /// Deliberately distinct from `wrongPeer`: "we do not know who this is" is not "this is the wrong phone", and
    /// the field log used to print the second for the first (UWB-RANGE-STALE-TOKEN).
    case unknownPeer
    /// A carrier claimed a token but carried zero bytes (or the peer answered with nothing).
    case noToken
    /// The answer came too late (response window) or named a nonce that is no longer live; **or** a request we
    /// could not answer while it was current — our token appeared after its `requestWindowSec`, or the only token we
    /// hold was minted for another friend or is older than `localTokenMaxAgeSec`. One word for "asked, never
    /// answered in time", so it is never reported as `wrongPeer` (UWB-RANGE-STALE-TOKEN).
    case staleToken
    /// The same request nonce arrived twice with different token bytes.
    case replayedNonce
    /// The peer answered with **our own** token: NI cannot range against itself.
    case selfToken
    /// Carrier bytes that do not decode (`UWBRangeTokenFrameError` decides the detail).
    case malformed
    /// A request arrived before this phone had minted its own session token; the answer is deferred, and if no
    /// token appears inside the request window it stays a refusal.
    case noLocalTokenYet
    /// Nothing arrived inside `responseWindowSec`.
    case timedOut
}

/// What `accept(_:from:)` did with one inbound carrier. Reported to the debug log; never acted on twice.
public enum UWBRangeTokenAccept: Equatable, Sendable {
    /// Not a `0x08` carrier — an ordinary LinkUp frame that the normal path must handle.
    case notACarrier
    /// Reassembled, but refused. `peer` is the BLE link that delivered it when known.
    case refused(UWBRangeTokenRefusal, peer: Data?)
    /// A request we could not answer yet: no local token had been announced. `announce(localToken:for:)` answers.
    case deferred(peer: Data)
    /// A request we answered with our own token.
    case replied(peer: Data, bytes: Int)
    /// The peer's response was accepted for the pending `exchangeToken`.
    case accepted(peer: Data, bytes: Int)
}

/// **DEBUG only.** The in-band replacement for the out-of-band QR/typed-code handoff in `UWBSpikeSession`: the
/// two phones exchange their archived `NIDiscoveryToken` over the LinkUp BLE link they already share, so
/// `RadarUWBCoordinator` can be constructed with a real exchange and `startFind()` stops being inert
/// (`AppState.swift` used to pass `exchange: nil`).
///
/// # Ordering, and why a response can be deferred
///
/// Both phones run the same `PrecisionRanging.start(friendID:)`, so the exchange is symmetric: each side sends a
/// REQUEST carrying its own token and each side answers the other's REQUEST with its own. A peer's REQUEST can
/// land *before* this phone has minted its token (its own `start` has not reached `native.prepare` yet), which is
/// not an error — it is a race with a ~1 s window. Such a request is remembered and answered as soon as
/// `announce(localToken:for:)` reports the token; the asking side simply polls until
/// `responseWindowSec` expires. A request older than `requestWindowSec` is never answered.
///
/// # What it does not do
///
/// No AEAD. `UWB-FINDING` §3.2 specifies one under `K_rng` for a shipped `RANGE` frame; this DEBUG carrier is
/// unauthenticated beyond the paired BLE link and the human who pressed Find on both phones, which is exactly the
/// trust model the out-of-band QR handoff already had. Nothing here stores, relays, re-addresses or logs a token,
/// and no distance or bearing ever rides this path (§3.4).
@MainActor
final class UWBRangeTokenExchange: AuthenticatedRangingExchange {
    /// `(carrier, dstFriendId) -> queuedForDelivery`. The transport is the existing GATT `INBOX` path.
    typealias Sender = (Data, Data) -> Bool

    // MARK: - Tunables

    private let isPaired: (Data) -> Bool
    private let send: Sender
    private let clock: () -> TimeInterval
    private let pause: () async throws -> Void
    /// How long the asking side waits for the peer's response (covers the responder's mint-then-answer race).
    let responseWindowSec: TimeInterval
    /// How long an unanswered request stays answerable.
    let requestWindowSec: TimeInterval
    /// How old an announced local token may be and still be sent as an answer. Minted tokens live as long as the
    /// `NISession` that produced them, and a Find session is closed on exit, so this only bounds the case where a
    /// peer asks after this phone left Find.
    let localTokenMaxAgeSec: TimeInterval

    // MARK: - State

    private struct Job {
        let nonce: Data
        let friendID: Data
        let mode: String
        let requestedAt: TimeInterval
        let deadline: TimeInterval
    }

    private var awaiting: Job?
    private var readyReplies: [Data: AuthenticatedRangingReply] = [:]
    private var refusalByNonce: [Data: UWBRangeTokenRefusal] = [:]
    private var pendingRequests: [Data: (peer: Data, receivedAt: TimeInterval)] = [:]
    private var seenRequests: [Data: (token: Data, at: TimeInterval)] = [:]
    private var localToken: Data?
    private var localTokenFriend: Data?
    private var localTokenAt: TimeInterval = 0
    /// Review B (RB-3): the last few tokens this phone minted, retracted ones included. NI cannot range against
    /// itself, so none of them may ever be taken as the peer's token.
    private var ownTokens: [Data] = []
    private static let ownTokensKept = 8

    /// Debug-log sink: strings only. A token byte never reaches it (byte counts do).
    var onEvent: ((String) -> Void)?
    /// The last refusal, for the debug screen and for `relay_stats`-style diagnostics.
    private(set) var lastRefusal: UWBRangeTokenRefusal?
    /// UWB-FIND-GATE-DIAG: the same refusal as the protocol's Release-safe string, so `PrecisionRanging.diagnostics`
    /// can report both vocabularies ("session never started" and "peer token never arrived") from one read.
    var lastRefusalName: String? { lastRefusal?.rawValue }
    /// Counters a two-phone run can be read from without a debugger.
    private(set) var requestsSent = 0
    private(set) var requestsAnswered = 0
    private(set) var responsesAccepted = 0
    /// UWB-RANGE-STALE-TOKEN: how many peer requests we could not answer yet (`noLocalTokenYet`). Each one is a
    /// request that is only answered if `announce(localToken:for:)` lands inside `requestWindowSec`.
    private(set) var requestsDeferred = 0
    /// How many refusals were `staleToken`: a deferred request that lost the race, a request with a token we cannot
    /// use, or an answer that arrived after its window. This is the number that tells "nobody answered in time"
    /// apart from "the wrong peer answered" without pulling a log.
    private(set) var staleRequestsRefused = 0
    /// UWB-TOKEN-RACE: requests taken as the answer to our own pending request.
    private(set) var requestsAdopted = 0

    init(
        isPaired: @escaping (Data) -> Bool,
        send: @escaping Sender,
        responseWindowSec: TimeInterval = 8,
        requestWindowSec: TimeInterval = 10,
        localTokenMaxAgeSec: TimeInterval = 30,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 20_000_000) }
    ) {
        self.isPaired = isPaired
        self.send = send
        self.responseWindowSec = max(0.05, responseWindowSec)
        self.requestWindowSec = max(0.05, requestWindowSec)
        self.localTokenMaxAgeSec = max(0.05, localTokenMaxAgeSec)
        self.clock = clock
        self.pause = pause
    }

    // MARK: - AuthenticatedRangingExchange

    /// The carrier path exists whenever this object exists; whether a BLE link is up *right now* is the
    /// transport's business (it queues and asks for a connect), not a gate on starting a session.
    var isAvailable: Bool { true }

    /// Sends this phone's archived token to `request.friendID` and waits for the peer's token back.
    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        guard !request.localToken.isEmpty else { return try refuse(.noToken) }
        guard isPaired(request.friendID) else { return try refuse(.unpairedPeer) }

        // Answering a peer's request needs our own token; this is where it becomes known.
        announce(localToken: request.localToken, for: request.friendID)

        let nonce = Self.nonceData(from: request.nonce)
        let carriers: [Data]
        do {
            carriers = try UWBRangeTokenFrame.encode(kind: .request, nonce: nonce, token: request.localToken)
        } catch {
            return try refuse(.malformed)
        }

        // The job is registered **before** the first carrier leaves: a peer that already holds its token answers
        // inside `send`, and a response that arrives with no job to match would be refused as stale.
        let requestedAt = clock()
        awaiting = Job(nonce: nonce, friendID: request.friendID, mode: request.mode,
                       requestedAt: requestedAt, deadline: requestedAt + responseWindowSec)
        readyReplies[nonce] = nil
        refusalByNonce[nonce] = nil

        defer {
            if awaiting?.nonce == nonce { awaiting = nil }
            readyReplies[nonce] = nil
            refusalByNonce[nonce] = nil
        }

        for carrier in carriers where !send(carrier, request.friendID) {
            return try refuse(.noTransport)
        }
        requestsSent += 1
        onEvent?("range_token_request_sent friends=1 carriers=\(carriers.count) bytes=\(request.localToken.count)")

        // Poll rather than hold a continuation: a continuation resumed after cancellation is a crash, and a
        // cancelled Find (friend changed, radar closed) is the common case on a festival radar.
        while clock() <= requestedAt + responseWindowSec {
            if let reply = readyReplies[nonce] {
                awaiting = nil
                responsesAccepted += 1
                return reply
            }
            if let refusal = refusalByNonce[nonce] {
                throw refusal
            }
            try Task.checkCancellation()
            try await pause()
            try Task.checkCancellation()
        }
        return try refuse(.timedOut)
    }

    // MARK: - Inbound carrier

    /// Feeds one reassembled carrier from the BLE link. Returns what was done, so the caller can log it and so a
    /// non-carrier is handed back to the ordinary frame path untouched.
    @discardableResult
    func accept(_ carrier: Data, from peerID: Data?) -> UWBRangeTokenAccept {
        guard UWBRangeCarrier.looksLikeCarrier(carrier) else { return .notACarrier }
        let decoded: (kind: UWBRangeCarrier.Kind, nonce: Data, token: Data)
        do {
            decoded = try UWBRangeTokenFrame.decode([carrier])
        } catch {
            onEvent?("range_token_refused reason=malformed")
            lastRefusal = .malformed
            return .refused(.malformed, peer: peerID)
        }

        switch decoded.kind {
        case .request:
            return acceptRequest(nonce: decoded.nonce, token: decoded.token, from: peerID)
        case .response:
            return acceptResponse(nonce: decoded.nonce, token: decoded.token, from: peerID)
        }
    }

    private func acceptRequest(nonce: Data, token: Data, from peerID: Data?) -> UWBRangeTokenAccept {
        // UWB-RANGE-STALE-TOKEN: three different failures used to share one word. `wrongPeer` is now reserved for a
        // phone the transport could NAME and that is not a paired friend; an unattributable link says `unknownPeer`;
        // a request we cannot answer while it is current says `staleToken`. A field log that reads
        // `range_token_refused reason=wrong_peer` therefore no longer means "nobody answered".
        guard let peerID else {
            return refused(.unknownPeer, nonce: nonce, peer: nil)
        }
        guard isPaired(peerID) else {
            return refused(.wrongPeer, nonce: nonce, peer: peerID)
        }
        let now = clock()
        pruneExpired(now: now)
        // Same nonce with different token bytes is a replay; the same bytes are a retransmit we answer again.
        if let seen = seenRequests[nonce], seen.token != token {
            return refused(.replayedNonce, nonce: nonce, peer: peerID)
        }
        guard token.count <= UWBRangeCarrier.maxTokenBytes else {
            return refused(.malformed, nonce: nonce, peer: peerID)
        }
        seenRequests[nonce] = (token: token, at: now)

        // UWB-TOKEN-RACE (field b9bbdee 08:46): a REQUEST carries the peer's own token, so while we are waiting for
        // THIS peer's answer it is an answer. Without this, two phones that open Find a few seconds apart each wait for
        // a RESPONSE to their own nonce; the first one times out, and the second one ranges against a session the
        // first has already torn down.
        adoptRequestAsResponseIfAwaiting(token: token, from: peerID, now: now)

        // Nothing minted yet: this is the mint-then-answer race `announce` closes, not an error. Only this case is
        // deferred — waiting is what fixes it.
        guard let localToken, !localToken.isEmpty else {
            pendingRequests[nonce] = (peer: peerID, receivedAt: now)
            requestsDeferred += 1
            onEvent?("range_token_request_deferred reason=no_local_token_yet")
            lastRefusal = .noLocalTokenYet
            return .deferred(peer: peerID)
        }
        // We hold a token, but it cannot answer THIS request: it was minted for another friend, or it is older than
        // `localTokenMaxAgeSec` and no longer belongs to a live session. No amount of waiting fixes either, so say
        // the truth now instead of parking the request until the peer's own window expires with no line in the log.
        guard let localTokenFriend, localTokenFriend == peerID, now - localTokenAt <= localTokenMaxAgeSec else {
            return refused(.staleToken, nonce: nonce, peer: peerID)
        }
        return answer(nonce: nonce, to: peerID, with: localToken)
    }

    private func acceptResponse(nonce: Data, token: Data, from peerID: Data?) -> UWBRangeTokenAccept {
        guard let job = awaiting, job.nonce == nonce else {
            // We never asked, or we already gave up: a late answer is stale, never adopted.
            return refused(.staleToken, nonce: nonce, peer: peerID)
        }
        guard let peerID, peerID == job.friendID else {
            return refused(.wrongPeer, nonce: nonce, peer: peerID)
        }
        guard clock() <= job.deadline else {
            return refused(.staleToken, nonce: nonce, peer: peerID)
        }
        if isOwnToken(token) {
            return refused(.selfToken, nonce: nonce, peer: peerID)
        }
        guard token.count <= UWBRangeCarrier.maxTokenBytes else {
            return refused(.malformed, nonce: nonce, peer: peerID)
        }
        let reply = AuthenticatedRangingReply(
            friendID: job.friendID,
            mode: job.mode,
            nonce: Self.uuid(fromNonceData: job.nonce),
            peerToken: token,
            peerConsented: true
        )
        readyReplies[nonce] = reply
        onEvent?("range_token_response_accepted bytes=\(token.count)")
        return .accepted(peer: peerID, bytes: token.count)
    }

    /// The `awaiting` job is for `peerID` and still inside its window: take the request's token as its reply.
    private func adoptRequestAsResponseIfAwaiting(token: Data, from peerID: Data, now: TimeInterval) {
        guard let job = awaiting, job.friendID == peerID, now <= job.deadline, readyReplies[job.nonce] == nil,
              !token.isEmpty, !isOwnToken(token) else { return }
        readyReplies[job.nonce] = AuthenticatedRangingReply(
            friendID: job.friendID,
            mode: job.mode,
            nonce: Self.uuid(fromNonceData: job.nonce),
            peerToken: token,
            peerConsented: true
        )
        requestsAdopted += 1
        onEvent?("range_token_request_adopted_as_response bytes=\(token.count)")
    }

    private func isOwnToken(_ token: Data) -> Bool {
        token == localToken || ownTokens.contains(token)
    }

    /// UWB-TOKEN-RACE: the local `NISession` that minted the announced token is gone (Find closed, or the attempt
    /// gave up). A token of a dead session must never be sent as an answer: the peer would run NI against nothing.
    /// Requests that arrive now are deferred until the next `announce`, i.e. answered by the next live session.
    func retractLocalToken() {
        guard localToken != nil else { return }
        localToken = nil
        localTokenFriend = nil
        onEvent?("range_token_local_retracted")
    }

    // MARK: - Local token

    /// Reports this phone's own archived token (minted by `NISession.discoveryToken`) so a peer's pending request
    /// can be answered. Called from `PrecisionRanging`'s `onLocalToken` seam right after `native.prepare`.
    func announce(localToken token: Data, for friendID: Data) {
        guard !token.isEmpty else { return }
        if !ownTokens.contains(token) {
            ownTokens.append(token)
            if ownTokens.count > Self.ownTokensKept { ownTokens.removeFirst(ownTokens.count - Self.ownTokensKept) }
        }
        localToken = token
        localTokenFriend = friendID
        localTokenAt = clock()
        let now = localTokenAt
        // UWB-RANGE-STALE-TOKEN: every deferred request is now settled one way or the other. It is answered with the
        // token that is current *now* — never with a copy taken when the request arrived, which may belong to a
        // session that has since ended — or it is refused as `staleToken`, because the only other outcomes were
        // "silently dropped" (the field log's missing line) leaving the peer to time out.
        let pending = pendingRequests
        pendingRequests = [:]
        for (nonce, request) in pending {
            guard now - request.receivedAt <= requestWindowSec else {
                recordStaleToken()
                continue
            }
            guard request.peer == friendID else {
                // Our token was minted for another friend; it cannot answer this request and never will.
                recordStaleToken()
                continue
            }
            _ = answer(nonce: nonce, to: request.peer, with: token)
        }
    }

    private func answer(nonce: Data, to peer: Data, with token: Data) -> UWBRangeTokenAccept {
        let carriers: [Data]
        do {
            carriers = try UWBRangeTokenFrame.encode(kind: .response, nonce: nonce, token: token)
        } catch {
            return refused(.malformed, nonce: nonce, peer: peer)
        }
        for carrier in carriers where !send(carrier, peer) {
            return refused(.noTransport, nonce: nonce, peer: peer)
        }
        requestsAnswered += 1
        onEvent?("range_token_response_sent carriers=\(carriers.count) bytes=\(token.count)")
        return .replied(peer: peer, bytes: token.count)
    }

    // MARK: - Helpers

    private func refuse(_ refusal: UWBRangeTokenRefusal) throws -> AuthenticatedRangingReply {
        lastRefusal = refusal
        onEvent?("range_token_refused reason=\(refusal.rawValue)")
        throw refusal
    }

    private func refused(_ refusal: UWBRangeTokenRefusal, nonce: Data, peer: Data?) -> UWBRangeTokenAccept {
        lastRefusal = refusal
        if refusal == .staleToken { staleRequestsRefused += 1 }
        refusalByNonce[nonce] = refusal
        onEvent?("range_token_refused reason=\(refusal.rawValue)")
        return .refused(refusal, peer: peer)
    }

    private func pruneExpired(now: TimeInterval) {
        let expiredRequests = pendingRequests.filter { now - $0.value.receivedAt > requestWindowSec }
        pendingRequests = pendingRequests.filter { now - $0.value.receivedAt <= requestWindowSec }
        for _ in expiredRequests { recordStaleToken() }
        seenRequests = seenRequests.filter { now - $0.value.at <= requestWindowSec }
    }

    /// Books one `staleToken` refusal: a request that was asked and will never be answered in time.
    private func recordStaleToken() {
        staleRequestsRefused += 1
        lastRefusal = .staleToken
        onEvent?("range_token_refused reason=stale_token")
    }

    /// `UUID` → the 16 nonce bytes on the wire.
    nonisolated static func nonceData(from uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    /// The 16 nonce bytes back to the `UUID` that `PrecisionRanging` compares against `request.nonce`.
    nonisolated static func uuid(fromNonceData data: Data) -> UUID {
        var bytes = [UInt8](data)
        if bytes.count < 16 { bytes.append(contentsOf: repeatElement(0, count: 16 - bytes.count)) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
#endif
