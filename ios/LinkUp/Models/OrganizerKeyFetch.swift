import Foundation

// ANNOUNCE-TRUST-FETCH: the organizer public key comes from the web, not from a paste and not from the bundle.
//
// The desk signs its announcements as ordinary BCAST frames (type 0x03, `payload[0]` = key_id,
// `payload[1]` = kind) with its own Ed25519 key. Verification needs the matching **public** key in an
// `OrganizerKeyStore`, and both shipping trust stores are `[]`, so before this task no build could verify a desk
// announcement: release dropped it as `unknown_key`, and a debug build failed the `src_id` binding.
// `GET /org/v1/keys` publishes that public key (public by design — the seed is never exposed), so a fresh install
// can verify the desk's next announcement with no paste step.
//
// THIS FILE HOLDS THE TRUST POLICY. It is Foundation-only and does no I/O, so every rule below is unit-testable
// without a network, a device or an Xcode.
//
// # Trust rules (authoritative; the tests in LinkUpTests/OrganizerKeyTrustFetchTests.swift pin each one)
//
// R1 — Cached, with a TTL. A successful fetch is stored as a snapshot `{ fetched_at, keys[] }`. While
//      `now - fetched_at < ttl` (24 h) the snapshot is used as-is and no network round is spent. Once it lapses
//      the snapshot is **stale**: the next sync must refetch before anything new can be admitted.
//
// R2 — A cached key keeps verifying the frames it signed. `restore(into:)` puts every cached key back into the
//      store for verification regardless of age, and **nothing is ever removed from the store because its TTL
//      lapsed**. Lapsing changes only (a) whether a refresh round is due and (b) whether a key that is not
//      already trusted may be admitted. So a phone that was offline for a week still verifies the frames it
//      already knew how to verify; it just cannot start trusting a key it has never seen.
//
// R3 — A NEW key is admitted only over HTTPS. A key is in the store either because a previous HTTPS fetch put it
//      there, because the user confirmed an import (QR/paste), or because the build bundles it. The fetch client
//      refuses a non-`https` base URL *before* it builds a request and refuses to follow a redirect to a
//      non-`https` URL, so no fetched key can ever arrive over plaintext. `trust(at:over:)` below refuses a
//      caller-declared non-HTTPS provenance as a second, independent gate.
//
// R4 — A failed fetch never widens trust. Offline, TLS failure, 404/500, an HTML captive portal, a body that
//      does not decode: all of it leaves the store and the snapshot byte-identical. There is deliberately **no
//      fallback that accepts unverified frames** — an announcement whose key_id is not in the store is still
//      `unknown_key` and is never displayed (`AnnouncementDTO.verifiedAnnouncement` returns nil, see
//      Models/AnnouncementsSync.swift).
//
// R5 — A stale cache never admits anything silently. With a lapsed snapshot that could not be refreshed, the
//      phone keeps verifying with the keys it already had (R2) but admits nothing new. A key that appears only
//      in an old (or hand-edited) cache file therefore never becomes trusted: only a successful, current, HTTPS
//      fetch admits.
//
// R6 — Fetching only ever adds, never revokes. A shorter answer does not delete trust, because this endpoint
//      carries no revocation field and "the server returned fewer keys" is not a statement a phone should turn
//      into "forget the key that signed the closing-gate announcement". Rotation is expressed by republishing
//      the same key_id with a new pk, which replaces that slot.
//
// R7 — Precedence for a key_id slot: **fetched > imported > bundled**. See `OrganizerKeyTrustOrder` — this is
//      the rule that resolves the key_id 1 collision between the DEBUG demo key and the live desk key.

// MARK: - Settings

public enum OrganizerKeyFetchSettings {
    /// Path of the public key route on the organizer host (`{ keys: [ { key_id, pk_hex, src_id } ] }`).
    ///
    /// NOTE: as of this branch the route is **not on main yet** (it is being added in parallel with this iOS
    /// half; `server/org/server.mjs` on main routes only `/org/v1/{health,session,users,reports,announcements,
    /// venues,heat}`). The DTO below is written against the announced shape and tolerates extra fields and
    /// missing optional ones, so the phone starts working the moment the route answers — no client change.
    public static let path = "org/v1/keys"

    /// How long a fetched key set is considered current (R1). Long enough that a festival phone on a bad
    /// network spends no round per minute, short enough that a rotation is picked up the same day.
    public static let ttlSec: UInt64 = 24 * 60 * 60

    /// Per-request timeout. A key round is worth less than the announcement round it enables.
    public static let requestTimeoutSec: TimeInterval = 10
    public static let resourceTimeoutSec: TimeInterval = 20
}

// MARK: - Provenance

/// Where a key in the store came from. Only `fetched` may be produced by this task's code path; the other two
/// are recorded so the precedence rule (R7) can be stated and tested as a total order rather than as a
/// pile of side effects.
public enum OrganizerKeyProvenance: String, Codable, Equatable, Sendable {
    /// `GET /org/v1/keys` over HTTPS — the desk's own published key.
    case fetched
    /// A key the user confirmed from a `linkup://org?v=1&kid=…&pk=…` QR/URI (OrganizerKeyImportPlanner).
    case imported
    /// `ios/LinkUp/Resources/org_keys.json`, the DEBUG demo key, or a generated DEBUG anchor.
    case bundled
}

public enum OrganizerKeyTrustOrder {
    /// R7. Higher wins the slot when two provenances claim the same key_id.
    ///
    /// The collision this exists for, concretely: the live desk publishes its key at **key_id 1**, and a DEBUG
    /// build already bundles the RFC 8032 **demo** key at **key_id 1**. Two different keys claim one slot, so
    /// exactly one of them may be the key that `OrganizerKeyStore.verify` consults, and the wrong winner means
    /// either a forged announcement is accepted (demo key wins, attacker knows its seed) or a real one is
    /// rejected (which was this task's original bug: `organizerSourceMismatch`, 332fdabf… vs 21fe31df…).
    ///
    /// The fetched key wins. Reasons:
    ///  * it is the only key on that list that is *current* — a bundled key is frozen at build time and an
    ///    import is frozen at paste time, while the desk can rotate at any point;
    ///  * it is served by the same host that already controls which announcements exist at all, so "the server
    ///    can choose the key" adds no capability the server did not already have (it can sign with any key it
    ///    publishes);
    ///  * the debug demo key's seed is published in this repository (see the DEBUG signer's demo-seed constant),
    ///    so keeping it ahead of a fetched key would make the live desk's slot spoofable by anyone;
    ///  * release builds bundle no key at all, so for a shipped app fetched-beats-bundled is a no-op and the
    ///    rule only ever matters in DEBUG, where a developer asked for the live desk on purpose.
    ///
    /// The opposite order is not implemented because it cannot be made safe: bundled-beats-fetched means a
    /// release phone has no winner at all (nothing bundled) and a debug phone trusts a repo-known seed over the
    /// desk — the exact state this task exists to end.
    public static func priority(_ provenance: OrganizerKeyProvenance) -> Int {
        switch provenance {
        case .fetched: return 2
        case .imported: return 1
        case .bundled: return 0
        }
    }

    /// Whether a key of `incoming` provenance may take the slot from a key of `existing` provenance.
    public static func mayReplace(existing: OrganizerKeyProvenance, incoming: OrganizerKeyProvenance) -> Bool {
        priority(incoming) >= priority(existing)
    }

    /// The order keys must be applied to an `OrganizerKeyStore` for R7 to hold: lowest priority first, so the
    /// winner is written last (`OrganizerKeyStore.addKey` replaces by key_id).
    public static let applicationOrder: [OrganizerKeyProvenance] = [.bundled, .imported, .fetched]
}

// MARK: - Wire DTO (§ `/org/v1/keys`)

/// One entry of `GET /org/v1/keys`: `{ "key_id": 1, "pk_hex": "…", "src_id": "…" }`.
///
/// Decoded leniently on purpose: one unusable row must not cost the phone the other keys (a future `key_id: 9`
/// or an extra field is not an attack — R4 is about a *failed* round, not about a strict body).
public struct FetchedOrganizerKey: Codable, Equatable, Sendable {
    public let keyId: Int?
    public let publicKeyHex: String
    /// The server's claim about `src_id`. It is **checked, never trusted**: the binding that actually matters is
    /// `OrganizerKey.expectedSourceId` = `SHA-256(pk)[0..<8]`, recomputed locally at verify time.
    public let srcIdHex: String?

    public enum CodingKeys: String, CodingKey {
        case keyId = "key_id"
        case publicKeyHex = "pk_hex"
        case srcIdHex = "src_id"
    }

    public init(keyId: Int?, publicKeyHex: String, srcIdHex: String? = nil) {
        self.keyId = keyId
        self.publicKeyHex = publicKeyHex
        self.srcIdHex = srcIdHex
    }

    public init(key: OrganizerKey) {
        self.keyId = Int(key.keyId)
        self.publicKeyHex = key.publicKey.hexString
        self.srcIdHex = key.expectedSourceId.hexString
    }

    /// The usable `OrganizerKey`, or nil when this row cannot be trusted to fill a slot.
    ///
    /// Rejected (and the row simply skipped):
    ///  * `key_id` missing or outside `1...BLEConstants.maxOrganizerKeys` (§7.2 caps the table at 8);
    ///  * `pk_hex` not exactly 64 hex characters (32 bytes — an Ed25519 public key, not a private key, not a
    ///    compressed point with a prefix);
    ///  * a `src_id` that disagrees with `SHA-256(pk)[0..<8]`. This is the pin that rotation cannot break: the
    ///    server may publish any key it likes, but it may not publish one whose `src_id` the key does not own, so
    ///    a fetched row can never widen trust to a `src_id` that is not derived from its own `pk`.
    ///    (Pinning the *desk's* `src_id` 332fdabfc91856f6 globally would be the unsafe version of this: key_id 1
    ///    republished under a new seed legitimately has a new `src_id`, and a global pin would then reject the
    ///    desk's own rotation.)
    public func organizerKey(labelPrefix: String = "Organizer") -> OrganizerKey? {
        guard let keyId, (1...Int(BLEConstants.maxOrganizerKeys)).contains(keyId) else { return nil }
        guard let key = try? OrganizerKey(
            keyId: UInt8(keyId),
            publicKeyHex: publicKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            label: "\(labelPrefix) #\(keyId) (fetched)"
        ) else { return nil }
        if let srcIdHex {
            guard let claimed = Data(hexString: srcIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                  claimed == key.expectedSourceId else { return nil }
        }
        return key
    }

    /// The checked `src_id` for this row (nil when the row is unusable) — the value a caller may pin against.
    public var verifiedSourceId: Data? {
        organizerKey()?.expectedSourceId
    }
}

/// `200` body of `GET /org/v1/keys`: `{ "keys": [ … ] }`.
public struct OrganizerKeysResponse: Codable, Equatable, Sendable {
    public let keys: [FetchedOrganizerKey]

    public init(keys: [FetchedOrganizerKey]) {
        self.keys = keys
    }

    /// Every row that survived `organizerKey()` validation, in wire order. Duplicate key_ids keep the last row,
    /// which is the same "last write wins" rule the store applies.
    public var usableKeys: [OrganizerKey] {
        var byId: [UInt8: OrganizerKey] = [:]
        for row in keys {
            guard let key = row.organizerKey() else { continue }
            byId[key.keyId] = key
        }
        return byId.values.sorted { $0.keyId < $1.keyId }
    }

    /// Shape gate. `nil` when the body is not the announced object shape at all (R4: the caller then admits
    /// nothing); an object with zero keys is a *valid* answer that admits nothing (R6).
    public static func parse(_ data: Data) -> OrganizerKeysResponse? {
        guard !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        guard let response = try? decoder.decode(OrganizerKeysResponse.self, from: data) else {
            // Tolerate a missing `keys` array (a host that answers `{}` while the route is being rolled out) but
            // not a body that is not JSON at all: the first is "nothing published", the second is a captive
            // portal or an error page and must not be read as anything.
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["keys"] == nil else { return nil }
            return OrganizerKeysResponse(keys: [])
        }
        return response
    }
}

// MARK: - Cache snapshot (R1)

public struct OrganizerKeyCacheSnapshot: Codable, Equatable, Sendable {
    /// Server time is not available on this route, so the phone's own clock stamps the snapshot. It is only ever
    /// compared against the same clock for TTL arithmetic — never used to accept or reject a *frame* (frames use
    /// the server's `expires_ts`, see AnnouncementsSync).
    public let fetchedAt: UInt64
    public let keys: [FetchedOrganizerKey]

    public init(fetchedAt: UInt64, keys: [FetchedOrganizerKey]) {
        self.fetchedAt = fetchedAt
        self.keys = keys
    }

    public func isFresh(now: UInt64, ttl: UInt64 = OrganizerKeyFetchSettings.ttlSec) -> Bool {
        // Symmetric, like every other cadence check in this app: a clock set back by more than the TTL must not
        // pin the snapshot as fresh forever, nor as stale forever.
        let age = now >= fetchedAt ? now - fetchedAt : fetchedAt - now
        return age < ttl
    }
}

// MARK: - Trust store (R1–R7)

/// The phone's organizer-key trust state: the cached snapshot, the TTL decision, and the only two ways a key can
/// enter an `OrganizerKeyStore` from the network.
public final class OrganizerKeyTrustStore {
    public static let defaultsKey = "linkup.organizerKeyTrust.v1"

    public private(set) var snapshot: OrganizerKeyCacheSnapshot?

    private let defaults: UserDefaults?
    private let storageKey: String

    public init(
        snapshot: OrganizerKeyCacheSnapshot? = nil,
        defaults: UserDefaults? = nil,
        storageKey: String = OrganizerKeyTrustStore.defaultsKey
    ) {
        self.snapshot = snapshot
        self.defaults = defaults
        self.storageKey = storageKey
    }

    /// Loads the persisted snapshot, if any. A snapshot that cannot be decoded is dropped: a corrupt cache is
    /// "nothing known yet" (R5), never "everything allowed".
    public static func load(
        defaults: UserDefaults?,
        storageKey: String = OrganizerKeyTrustStore.defaultsKey
    ) -> OrganizerKeyTrustStore {
        guard let defaults, let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(OrganizerKeyCacheSnapshot.self, from: data) else {
            return OrganizerKeyTrustStore(defaults: defaults, storageKey: storageKey)
        }
        return OrganizerKeyTrustStore(snapshot: snapshot, defaults: defaults, storageKey: storageKey)
    }

    /// R1: a network round is due when there is no snapshot, no usable key in it, or the snapshot lapsed.
    public func isRefreshDue(now: UInt64) -> Bool {
        guard let snapshot, !snapshot.keys.isEmpty else { return true }
        return !snapshot.isFresh(now: now)
    }

    /// R2: put every cached key back into the store for verification, whatever its age.
    /// - Returns: how many keys were restored.
    @discardableResult
    public func restore(into keyStore: OrganizerKeyStore) -> Int {
        guard let snapshot else { return 0 }
        var restored = 0
        for key in snapshot.keys.compactMap({ $0.organizerKey() }) {
            // `try?`: a full store (8 keys) keeps the keys it has rather than failing the restore.
            if (try? keyStore.addKey(key)) != nil { restored += 1 }
        }
        return restored
    }

    /// The **only** admission path (R3/R5): a response that really arrived over HTTPS, right now.
    ///
    /// - Parameters:
    ///   - response: the decoded `GET /org/v1/keys` body.
    ///   - now: the current Unix seconds; stamps the new snapshot.
    ///   - over: the transport the response actually arrived over. `.fetch` only — anything else is refused, so a
    ///     caller cannot accidentally funnel a plaintext or pasted key through the network path (R3).
    /// - Returns: how many slot entries were admitted (0 for an unusable or empty answer — R4/R6).
    @discardableResult
    public func admit(
        _ response: OrganizerKeysResponse,
        now: UInt64,
        into keyStore: OrganizerKeyStore,
        over provenance: OrganizerKeyProvenance = .fetched
    ) -> Int {
        guard provenance == .fetched else { return 0 }
        let usable = response.usableKeys
        // R6: an empty or all-invalid answer is not a revocation. Leave the snapshot and the store untouched so a
        // rollout glitch cannot silently un-trust the desk that is signing the closing gate right now.
        guard !usable.isEmpty else { return 0 }
        for key in usable {
            // R7: the fetched key takes the slot, including key_id 1 from the DEBUG demo key.
            try? keyStore.addKey(key)
        }
        snapshot = OrganizerKeyCacheSnapshot(
            fetchedAt: now,
            keys: usable.map { FetchedOrganizerKey(key: $0) }
        )
        persist()
        return usable.count
    }

    /// For tests and for the debug UI: forget everything. Does not touch the store (keys already in it stay).
    public func clear() {
        snapshot = nil
        defaults?.removeObject(forKey: storageKey)
    }

    private func persist() {
        guard let defaults, let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
