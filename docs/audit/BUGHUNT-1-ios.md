# BUGHUNT-1 — iOS concurrency & state bug hunt (AppState / BLE / Services / Radar)

**Task:** `4b592183` (BUGHUNT-1) · **Branch:** `bugfix/ios-concurrency-hunt` · **Base:** `origin/main` @ `8e0811f`
(includes `df0ad4b`), merged forward to `origin/main` @ `70badca` · **Author:** teodor-mistral · **Date:** see commit.

**Revision history.** `1140259` was the first cut. `ania-gemini` ran the suite on it and rejected it on two
regressions (`PairingAckDeliveryTests:226`, `Radar3VectorTests:341`). Both were mine, both were caused by moving a
durable write off the calling thread, and both tests were right — details in F5/F6/F7 below. The second commit
reverts those three patches (and the three test-harness edits they needed), keeps the eight that no existing
contract objects to, and merges `main` forward so CI's test list matches the files that exist.

**Scope read:** `AppState.swift` (3 779 lines), `BLE/LinkUpBLEManager.swift`, `Logging/EventLogger.swift`,
`Protocol/{RelayEngine,PairingEngine,LocationSharingEngine,FrameCodec,ChunkCodec,IdentityCodec,HeatmapCodec,IssueReportCodec,RelayPolicy}.swift`,
`Services/**`, `Radar/**`, `Signal/{Cal2Rssi,CrowdLevels,Radar3,…}.swift`, `Models/{ConversationHistoryStore,SharedStageStore,Heatmap,IssueReports}.swift`,
`Views/RadarView.swift` (only where it consumes the state above).

## Verification status — read this first

**No Swift here.** This machine has no Swift toolchain and no simulator, so every Swift patch is reasoned against the
source, not validated by a compiler, and the XCTests in `ios/LinkUpTests/BugHunt1ConcurrencyTests.swift` (5 tests)
are **UNRUN**. `ania-gemini` runs them on the Mac:

```
cd ios && xcodegen generate && \
xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
  -only-testing:LinkUpTests/BugHunt1ConcurrencyTests
```

Each test is written to be **red on `origin/main`**: either red by assertion (it compiles against `main` and fails)
or red at compile time (it needs a `…ForTesting` seam this branch adds). Which is which is stated per test below;
I did not claim a compile result I did not run.

What *was* run here: the JavaScript CI step this branch edits. `node --test core/signal/signal.test.mjs
core/signal/windowed_hll.test.mjs core/signal/cal2_rssi.test.mjs core/meet/meet_link.test.mjs core/radar/radar3.test.mjs
core/radar/radar6.test.mjs core/radar/fuse.test.mjs core/radar/warmth.test.mjs core/radar/assist.test.mjs
core/radar/indoor_fix.test.mjs core/netloc/netloc.test.mjs` → **115 tests, 115 pass**, `indoor_fix` contributing 21 of
them. Negative control on the newly wired file: mutating `>=` to `>` in `core/radar/indoor_fix.mjs:177` turns 3 of
its 21 red, so the step is not decoration.

Constraint check used throughout: *someone else's malformed frame must never crash the phone* and *nothing
time-critical may block the BLE queue*. Findings are ranked by user impact, not by how interesting the bug is.

---

## Findings, sorted by severity

| # | Severity | Where (`main` line) | Finding | User-visible effect |
|---|----------|---------------------|---------|---------------------|
| F1 | **wrongness (high)** | `AppState.swift:231`, `:1646–1710`; `Views/RadarView.swift:489` | `discoveredPeers` is append-only: no code path ever removes a peer, and the radar list has no age gate | A friend who left an hour ago is still listed under **"Friends nearby"** with their last RSSI, CAL-2 band and derived distance — *"Very close · About 1 m"* for someone in another city; the count is wrong too. Same list is frozen across background→foreground |
| F2 | **leak (medium)** + wasted radio | `BLE/LinkUpBLEManager.swift:140,142,144,146,162,175,185` | Five per-peripheral dictionaries (one holds strong `CBPeripheral`s) and `user_id→peripheral.identifier` are never pruned, while CoreBluetooth mints a new identifier on every RPA rotation | Memory grows for the whole session; `evaluateKnownPeer` keeps dialling handles that are minutes dead, each attempt burning a §3.3 slot and a 10 s watchdog, delaying real deliveries |
| F3 | **leak (medium)** | `Protocol/ChunkCodec.swift:100–190`; `BLE/LinkUpBLEManager.swift:646–660` | In-flight reassembly table is keyed by `(connectionId, frame_seq)`, `frame_seq` is 16-bit, and `handleDisconnect` is never called in production — only from a test | A central that keeps sending chunk 0 of a 255-chunk frame parks up to 65 536 assemblies (each an `[UInt8: Data]`) per connection for the 10 s window → memory spike, real frames time out behind it |
| F4 | **perf + memory (medium)** | `Protocol/RelayEngine.swift:427` → `:809` | Every accepted frame queues a **full** atomic rewrite of the 4 096-entry dedup seen-set, plus a dictionary copy per queued block, with no coalescing | Permanent disk-write loop in a crowd; queued snapshot copies are retained until the utility queue drains, so a frame burst grows memory without bound and the write falls further behind |
| F5 | **perf (medium)** — *found, not fixed here* | `AppState.swift:2610`; `Models/ConversationHistoryStore.swift:68–90` | The whole chat history is JSON-encoded and atomically rewritten **on the main actor**, after every received message *and* after every hand-off mark (twice per message); history has no cap | Chat scroll/animation hitches that get worse the longer the festival goes. See the note below: moving it off-main changes a durability contract that the existing suite encodes |
| F7 | **perf (medium)** — *found, not fixed here* | `BLE/LinkUpBLEManager.swift:429,534` (`bleQueue.sync`), callers `AppState.swift:2146,2198,2868` | The pairing-ACK path blocks the main thread on the CoreBluetooth queue, from inside the inbound-frame pipeline | The SAS prompt and the UI stall behind whatever the transport is doing at the exact moment the user must compare a code. The non-blocking variant I shipped first broke the synchronous `pairing_ack_queued` record — see the note below |
| F10 | **perf (medium-low)** | `AppState.swift:2468–2499` | Every incoming LOW-6 `REPORT`/`VOTE`/`RESOLVE` frame rewrites the whole persisted frame array (up to 1 024 entries) into `UserDefaults` on the main actor | A few reports per second (anyone can self-sign them) make `UserDefaults` writes the hot path on main; UI stutter during incident bursts |
| F6 | **perf (low-medium)** — *found, not fixed here* | `Protocol/LocationSharingEngine.swift:243` → `:473` | `next_tx_seq` is persisted with a **Keychain** write + atomic file rewrite on the main actor, for every outbound LOC frame | Periodic main-thread stalls while the radar is open and sharing is on. Making it async breaks SPEC §7.3 replay durability and `Radar3VectorTests:341` — see the note below |
| F8 | **wrongness (low)** | `BLE/LinkUpBLEManager.swift:1159`, `:1510` (and `:1083`, `:1093`) | Freshness/backoff decisions use the wall clock (`Date`); `PrecisionRanging` already uses `systemUptime` for exactly this reason | A backward clock jump (NTP correction, user changing the date) makes the 10 s per-peer cooldown/dir 5 s unknown-peer backoff permanently "unexpired": queued messages stop being delivered until the clock catches up. A forward jump instead makes the 60 s stale-bond backoff expire instantly (reconnect storm) |
| F9 | **perf (low-medium)** | `Logging/EventLogger.swift:636–669` | With `onStatsChanged` wired (it is, `AppState.swift:1569`), every appended log line reads the whole ring file (up to 5 MB) and counts newlines, then hops to the main actor to publish two `@Published` counters | Every advert/frame does a full-file read; the main actor receives a Task per log line. Directly caused by the `peer_seen` 1 Hz-per-peer path |
| F11 | **perf (low-medium)** | `AppState.swift:1979–1999` | The whole §6.1 receive pipeline — frame decode, Ed25519/P-256 verification, key-store lookup, queue scan — runs on the **main actor** because `onFrameReceived` hops there first (`:1640`) and `relayEngine.receive` runs inline | Signature verification on the UI thread per inbound frame; in a dense crowd the main queue becomes the transport bottleneck, adding latency to every relay hop |
| F14 | **leak (low)** | `AppState.swift:544` (now capped), `:423`, `:454`, `:290`; `BLE/LinkUpBLEManager.swift:152` | Peer-keyed maps grow with the number of distinct `user_id`s ever seen. `user_id` is peer-chosen, so an attacker (or just a big festival) grows them without bound; only `radar6PeerHistory`/`rssiSamplesByFriend` are age-pruned | Slow memory growth; `resolveDisplayName`/hop-trace formatting get slower as the maps grow |
| F12 | **nit** | `AppState.swift:735` | `?? (try! PeerIdentity(userId:displayName:))` — the fallback to the fallback is a `try!` | Not reachable today (`loadOrCreateUserId` validates the id, `truncateDisplayName` the name), but it is a launch crash waiting for either initializer to tighten. Use a stored constant instead |
| F13 | **nit** | `Protocol/LocationSharingEngine.swift:347` | `recentNetMids[peerId]!.count` twice in one line, right after `default: []` append | Safe as written (`append` just created it), but the double force-unwrap invites a future refactor to crash. Use a local `var list` |
| F15 | **nit** | `AppState.swift:3830` (DEBUG) | `radar6FixtureTimer` is created by the UI-test fixture and never invalidated | DEBUG-only UI-test build keeps a 1 Hz timer alive for the process lifetime |

**What this branch ships vs defers.** Fixed: **F1, F2, F3, F4, F8, F9** (plus the F14 name cap).
Found and documented, deliberately **not** fixed: **F5, F6, F7** — each needs a contract-preserving design
(synchronous ordering kept, cost moved), not a thread hop, and each has a test in the suite that says so.
**F10, F11** stay as follow-ups because they need their own review. `F12`, `F13`, `F15` are nits.

Nothing in this list is a *crash on a malformed frame*: that class of bug was hunted specifically and came back
clean (see "what I checked and found clean"). The two "planted" crash candidates that exist in the tree are nits
F12/F13, neither of which any peer can reach.

---

## Detail, reproduction and patch per finding

### F1 — a friend who left is still "nearby" (wrongness, high)

`handlePeerDiscovered` appends to `discoveredPeers` and updates `lastSeen`; **nothing ever removes an entry**.
The radar's friend list is `RadarPlotEntries.friends(appState.discoveredPeers, isPaired:)`
(`Views/RadarView.swift:489`) — a filter on `isPaired`, no age test — and the row prints
`peer.proximityText` / `peer.estimatedMeters` / (DEBUG) `peer.rawRSSI` from that stored sample (`:635–660`).

Repro (field, no debugger): open the radar next to a paired friend → their row says *"Very close · About 1 m"*.
Friend walks away. Row never changes, or changes only when they come back into range. Same thing after
background→foreground: iOS stops reporting adverts, the list keeps the pre-background values.

Two processes are involved, which is why "just read the list" misses it: the BLE queue updates
`bleManager.latestRSSIByPeripheralId` and calls `onPeerRSSI`; `AppState` only learns about a peer through
`handlePeerDiscovered` (main actor, via `Task`), so a peer that stops advertising sends no further events at all.
Nothing is time-driven about peer removal — the 2 s crowd tick never looks at `discoveredPeers`.

Patch (this branch): `AppState.pruneStalePeers(now:)` called at the top of `refreshCrowdDisplay(now:)` (the 2 s
tick, which is also the first thing that runs on foreground return), dropping peers whose `lastSeen` is older than
`peerStaleAfterSec = 20` (2× the CAL-2 10 s window, ~10 ticks, so a genuinely-present peer is never dropped by one
missed advert) and pruning their `rssiTrackersByPeer` entries with them. Also caps `seenNamesByUserId`
(`maxRememberedPeerNames = 512`) since it is keyed by peer-chosen ids (`F14`).

Test: `testBug_stalePeersAreDroppedFromTheFriendList` (red on `main`: no seam, no prune).

### F2 — per-peripheral state grows for the whole session (leak, medium)

`peripheralsById` (`:140`) keeps a strong `CBPeripheral`; `identityByPeripheralId` (`:142`),
`latestPeripheralIdByUserId` (`:144`), `latestRSSIByPeripheralId` (`:146`), `lastAttemptByUnknownPeripheralId`
(`:162`), `pairingErrorBackoffUntilByPeripheralId` (`:175`) and `lastPeerSeenLogByPeripheralId` (`:185`) are written
on discovery and only ever *read* afterwards — no remove path exists anywhere in the file (only `stop()` clears
`activeSessions` and the watchdogs).

`peripheral.identifier` is CoreBluetooth's per-peer handle. Android rotates its resolvable private address roughly
every 15 minutes, so a 6-hour festival seen through the BLE queue is ~24 identifiers **per Android peer** (plus
every non-LinkUp device seen by the unfiltered foreground scan — that path returns early at `:757` before
`peripheralsById`, so only LinkUp peers, good). Each stale handle also poisons
`latestPeripheralIdByUserId[user_id]`: `evaluateKnownPeer` will dial a 20-minute-old `CBPeripheral`, spend a §3.3
connection slot on it, and free it only when the 10 s watchdog fires — during which a peer that *is* there waits.

Patch: `pruneStalePeripheralState(now:)` (`stalePeripheralStateSec = 300`, run at most every 30 s from
`didDiscover`), keeping anything with a live `activeSessions` entry, dropping the stale ids from all seven
dictionaries, dropping the `user_id → peripheralId` mappings that pointed at them, and expiring the 60 s
stale-bond flags when their backoff has passed (so the "Forget Device" banner does not stay up forever).

Test: `testBug_peripheralStateIsPrunedAfterAddressRotation` (red on `main`: no seam, no prune).

### F3 — reassembly table bounded only by 65 536 × connections (leak, medium)

`ChunkReassembler.ingest` creates `inFlight[(connectionId, frameSeq)]` for any chunk that is ≥ 5 bytes with
`1 ≤ chunk_count ≤ 255` and `chunk_idx < chunk_count`. `frame_seq` is attacker-chosen 16-bit, so one connection can
open 65 536 half-finished assemblies, each holding its own `[UInt8: Data]`, and `pruneExpired` (10 s) only drops
them when the next chunk arrives. The peripheral role accepts writes from any central, so this is reachable from
"someone else's device", which is exactly the threat model we are told to design for.

`handleDisconnect(connectionId:)` exists but production never calls it (`grep` finds one caller: a test), so a
dropped link's partials survive up to 10 s and a reconnect from the same central that restarts at `frame_seq 0` can
append to them. The §5 length check rejects the resulting mix (it cannot smuggle a valid frame: lengths and ids are
all validated in `LinkUpFrame.decode`), so the practical cost is wasted radio time plus one more growth path.

Patch: `ChunkReassembler.maxInFlightAssemblies = 64` with oldest-assembly eviction; `LinkUpBLEManager` now also
calls `chunkReassembler.handleDisconnect` from `peripheralManager(_:central:didUnsubscribeFrom:)` and
`chunkReassembler.removeAll()` in `stop()`.

Test: `testBug_chunkReassemblerBoundsInFlightAssemblies` — **red on `main` by assertion** (this one compiles
unchanged against `main`).

### F4 — the dedup seen-set is rewritten for every accepted frame (perf + memory, medium)

`RelayEngine.receive` inserts into `dedupSet` for every frame that passes verification (`:427`), and `insertDedup`
calls `schedulePersistDedupLocked` (`:809`) which does `let snapshot = dedupSet` (a 4 096-entry dictionary copy)
and then, on the utility queue, `JSONEncoder` + `.atomic` write of the entire set (~100 KB).

At 5 accepted frames/s that is 5 whole-file rewrites per second plus 5 retained snapshot copies — and nothing
coalesces them, so the queue can only fall further behind, holding each copy in memory until it runs.

Patch: one snapshot in flight at a time (`dedupPersistInFlight`), with `dedupPersistDirty` so a change that lands
mid-write owes exactly one trailing write; `flushDedupPersistence()` now drains that owed write too, so the file
matches memory when it returns. Cost of coalescing: entries added between two writes can be lost if the process is
killed — the seen-set is advisory (it suppresses re-delivery of an already-delivered `msg_id`), not a correctness
invariant, so this is the right trade.

Test: `testBug_dedupSnapshotIsNotRewrittenPerFrame` (40 frames must produce ≤ 3 writes; on `main` it is 40).

### F5 — chat history rewritten on the main actor, twice per message (perf, medium) — **NOT FIXED HERE**

`persistConversationHistory()` (`:2610`) calls `ConversationHistoryStore.save`, which JSON-encodes the whole
document and does `data.write(to:options:[.atomic, .completeFileProtectionUntilFirstUserAuthentication])`
(`Models/ConversationHistoryStore.swift:85`). It is called from `processDeliveredFrame` (inbound MSG, bcast…),
`sendMessage`, `markMessageHandedOff` (**a second full write per message**), `deleteConversation`,
`deleteAllConversations`, `removeFriend`. There is no cap on `messages`, so the per-message cost is linear in the
whole history.

**Why it is not patched:** I shipped a version of this (a `HistoryPersistenceWriter` on a utility queue) in commit
`1140259` and it changed a durability contract the suite encodes: three tests simulate a restart by constructing a
fresh `AppState` on the same history file right after mutating the old one
(`DeleteConversationTests`, `DeleteFriendTests`, `MessageDeliveryStateTests`), which only works while the write is
synchronous. I had "fixed" that by adding a `flushHistoryPersistence()` call to those helpers — i.e. I edited three
existing tests to match my code, which is exactly what this hunt is not allowed to do. Reverted.

The Android side (`android/…/ble/ConversationHistoryStore.kt:addMessage`) also persists per message before
returning, so asynchronous-by-default would be a platform divergence as well as a lost-message window on a crash.

**Correct fix (needs its own task):** keep the call synchronous in *ordering*, but make it cheap — an append-only
journal line per mutation with periodic compaction, written before the call returns (or an fsync-free append, which
is what the per-message atomic rewrite is standing in for). Then the durability contract survives, the
main-thread cost becomes one small append, and `restart()` in tests keeps working unchanged. A shared serial
queue with `ConversationHistoryStore.load()` syncing on it would also remove the cross-instance race, but it still
leaves the crash window, which is the part that matters.

### F7 — the pairing-ACK path blocks the main thread on the BLE queue (perf, medium) — **NOT FIXED HERE**

`requestUrgentDelivery(for:)` uses `bleQueue.sync` (`:429`) and `AppState` calls it from `processDeliveredFrame`
(FRIEND_REQ, FRIEND_CONFIRM) and `confirmResponderSAS` — all main actor, all inside the frame pipeline. The doc
comment above it says *"Synchronous on purpose … nothing on `bleQueue` blocks on main"*, which is true about
deadlock (I checked every reverse path: `publishState`, `knownPeers`, the stale-bond state and the logger callback
all use `DispatchQueue.main.async`, and there is no `DispatchQueue.main.sync` in `ios/LinkUp/`), but it is not an
argument that blocking *main* on the BLE queue is free: that queue is the busiest in the app and the block lands
right where a SAS prompt has to appear.

**Why it is not patched:** `1140259` shipped a `requestUrgentDeliveryAsync` variant that moved the whole call —
including `eventLogger.logPairingAckQueued(...)` — into the completion, so the `pairing_ack_queued` record was no
longer written by the time the caller returned. `PairingAckDeliveryTests:226` (`XCTAssertEqual(queued.count, 1)`
right after `handleIncomingRawFrame` + `eventLogger.flush()`) caught it, and it is right to: the entire PAIR-ACK
workstream (field bugs `fe31fd99`, `362c3875`) exists so the *next* field log says why an ACK had no path. Deferring
that record by two queue hops can lose it exactly when the process is about to be killed. Reverted.

**Correct fix (needs its own task):** publish the four context fields through a lock-guarded snapshot on the
manager, updated wherever they change on `bleQueue` (identified link, `isRunning`, background mode, active session
count). Then `pairing_ack_queued` can be logged synchronously from that snapshot AND the transport request can be
fire-and-forget, with no `bleQueue.sync` on the main thread and no change to what the log promises.

### F10 — per-frame `UserDefaults` rewrite on the main actor (perf, medium-low)

`applyIssueReportEvent` (`:2468`) → `saveIssueReportFrames()` (`:2494`) serialises up to
`maxStoredIssueReportFrames = 1 024` frames into `[ [String: Any] ]` and calls `userDefaults.set` on every applied
REPORT/VOTE/RESOLVE. Reports are self-signed (`key_id 0`, any phone can mint one), so the rate is not under our
control.

Not patched in this branch — it needs a decision (persist off-main like F5, or persist incrementally, or drive it
from the 2 s tick instead of the frame path). Filed as a follow-up below, with the F5 pattern as the suggested fix.

### F6 — LOC sequence persisted on the main actor (perf, low-medium) — **NOT FIXED HERE**

`nextTxSeq` (`:243`) → `persistSequenceSnapshot` (`:473`) does a `SecItemUpdate` **and** an atomic file rewrite, on
the main actor, for every outbound LOC. `acceptRxSeq` batches its own writes to one per 10 s, but the send path
does not.

**Why it is not patched:** `1140259` moved the Keychain/file write to a serial queue. That broke SPEC §7.3 replay
durability, which `Radar3VectorTests:341` encodes: the test writes a frame from engine A, lets a *temporary* engine
B accept it, then constructs `b2` on the same `sequenceStorageURL` and requires the replay to be dropped. With the
write queued, `b2` reads the file before the write lands, sees no `rx_seq`, and accepts the replay. The contract is
not "eventually persisted", it is "persisted before the frame can be replayed", and the code says so at
`LocationSharingEngine.swift:241` (*"persists `next_tx_seq` BEFORE transmitting (SPEC §7.3)"*). This is a security
property, not a performance detail, so the perf win does not get to move it. Reverted.

**Correct fix (needs its own task):** make the sequence state authoritative in memory and write a small
write-ahead record synchronously (one `SecItemUpdate` per send is the expensive part; a fixed-size 64-byte append
or a pre-allocated file region is not), or move the whole durability unit — `next_tx_seq` bump + record — onto the
BLE/NET send path itself so the main actor never touches it and the ordering stays "before transmit".

### F8 — wall clock for freshness/backoff (wrongness, low)

`evaluateKnownPeer` compared `Date().timeIntervalSince(lastDisconnect) < 10` (`:1159`), the unknown-peer retry
`` now.timeIntervalSince(lastAttempt) < 5 `` (`:1089`), `isInStaleBondBackoff` compares `now < backoffUntil`
(`:1510`), and `urgentDeliveryUntilByUserId`/`lastUrgentUnknownConnectAt` are `Date`s too. `Date` moves: NTP
corrections of minutes are normal, users change the date, and a restored device can jump.

- Clock back → elapsed negative → the 10 s cooldown and 5 s backoff never expire → frames for that peer are not
  delivered until the clock catches up.
- Clock forward → the 60 s stale-bond backoff (a user action, "Forget Device") expires instantly → reconnect storm
  against a bond we cannot use.

Patch (minimal, no API churn): both gates now only apply to a **non-negative** elapsed time — a negative elapsed
time is a broken measurement, not a cooldown, so the reconnect is allowed. `isInStaleBondBackoff` is a `Date`
comparison that a clamp cannot fix; it is left alone and flagged in the follow-ups, together with the proper fix:
one monotonic clock (`ProcessInfo.processInfo.systemUptime`, as `PrecisionRanging` already does at
`Radar/PrecisionRanging.swift:57–69`) behind a small provider, and `TimeInterval` instead of `Date` in those five
dictionaries. That refactor touches test call sites (`isInStaleBondBackoff(peripheralId:now: Date)` is used by
`StaleBondBackoffTests`), so it should not ride along with a bug hunt.

Test: `testBug_backwardClockJumpDoesNotTrapThePeerCooldown`.

### F9 — LOG-v1 stats read the whole file per log line (perf, low-medium)

`appendLocked` ends with `if let onStatsChanged { let current = computeStatsLocked() … }` and
`computeStatsLocked` does `Data(contentsOf: fileURL)` + a newline count (`:669`). `AppState.configureCallbacks`
always sets `onStatsChanged`, so this runs after **every** record, on the logger queue, and each one hops to the
main actor to update `logByteCount`/`logEventCount` (both `@Published`, so every one invalidates views).

Patch: publish at most once per second (`minStatsPublishIntervalSec = 1`); `refreshLogStats()` still forces a read
for the Developer screen. The deeper fix (incremental byte/line counters maintained on append and trim) is a
follow-up.

### F11 — the receive pipeline runs on the main actor (perf, low-medium)

`onFrameReceived` is documented as "invoked on `bleQueue`", and `AppState` hops to `@MainActor` immediately
(`:1621`), so `handleIncomingRawFrame` → `relayEngine.receive` (`:1999`) runs frame decode, dedup, Ed25519/P-256
verification, `keyStore.verify` and the queue scan on the UI thread, holding `RelayEngine.stateLock` there.

Not patched: the outcome must end up on the main actor anyway (`processDeliveredFrame` mutates `@Published` state),
so the correct change is to call `receive` on `bleQueue` and hop only the outcome — that moves ~300 lines of
ordering (dedup → verify → deliver → originate receipt → relay) behind a queue boundary and needs its own review
plus fixture re-runs (`fixtures/ble-v1.json` results must be identical). Filed as a follow-up with the exact seam.

---

## What I checked and found clean (so the next person does not re-audit it)

1. **Malformed-frame crash surface (the important one).** `LinkUpFrame.decode` (`Protocol/FrameCodec.swift:506–620`)
   checks `maxFrameSize`, `headerSize`, version, type, hop limits and an **exact** `bytes.count == expectedLen`
   before any slice; the hop trace and payload slices are then in-range by construction. `FriendReqPayload.decode`
   (`:190–210`), `FriendAckPayload`/`FriendConfirmPayload`, `IdentityCodec.decode` (`IdentityCodec.swift:164–195`,
   which re-checks `userId` reserved values, `name_len` and the total length), `HeatmapCodec.decode`
   (`HeatmapCodec.swift:86–140`) and `IssueReportCodec.decode(frame:)` (`IssueReportCodec.swift:69–125`) all follow
   the same guard-then-slice shape, and every failure returns a `DropReason` rather than throwing out of the
   pipeline. `ChunkReassembler.ingest` rejects `chunk_count == 0`, `chunk_idx >= chunk_count`, count mismatch and
   frames over 512 B. I could not find an input that indexes out of bounds, traps on a `UInt8`/`Int` conversion, or
   forces an unwrap.
2. **Force-unwraps / `try!` / `fatalError` on peer data.** `grep` over `ios/LinkUp` (excluding `Views`): two `try!`
   (`AppState.swift:735` — nit F12), one `as!` (`Views/QRScannerView.swift:387`, on a layer we created), one
   `fatalError` (`Protocol/OrganizerKeyStore.swift:104`, a programmer-error path), one double force-unwrap
   (`LocationSharingEngine.swift:347` — nit F13). No peer-controlled path reaches any of them.
3. **Main-actor violations in the BLE callback wiring.** Every `bleManager`/`headingMonitor` callback that touches
   `AppState` state hops with `Task { @MainActor … }` (`AppState.swift:1560–1645`); the three closures that run
   *on* `bleQueue` on purpose (`onPassiveDeviceObserved` (`:1626`), `eligibleFramesProvider`, `txDoneDetailProvider`,
   `onLinkUpDensityChanged`) touch only lock-guarded state (`PassiveAdvertBatcher`, `RelayEngine.stateLock`) and,
   in the advert case, nothing at all outside the batcher. No `@Published` property is ever written from `bleQueue`:
   `publishState`, `knownPeers`, `hasStaleBondError`/`staleBondPeerIds` and the logger stats all go through
   `DispatchQueue.main.async`. There is **no** `DispatchQueue.main.sync` in `ios/LinkUp/`.
4. **Deadlock audit of the `sync` sites.** `bleQueue.sync` appears only in the `…ForTesting` seams plus
   `requestUrgentDelivery`/`relayTransportCountersSnapshot` (`:534`, F7 — a latency bug, not a deadlock: nothing on
   `bleQueue` ever waits on main). `EventLogger`'s `queue.sync` (`flush`/`stats`/`exportFileURL`/`clear`) is never
   called from its own queue. `RelayEngine.deinit`/`flushDedupPersistence` sync on `persistenceQueue`, which never
   calls back — `RelayEngine.deinit` is the one place that now writes an owed dedup snapshot on the way out (F4),
   and it takes `stateLock` only to copy the set, before syncing on the write queue.
5. **Timers and retain cycles.** Five timers in `AppState` (`radar3Timer`, `crowdRefreshTimer`, `relayStatsTimer`,
   `pairingTimer`, DEBUG `radar6FixtureTimer` at `:3774`) — all `[weak self]`, all invalidated by `stop()`, and
   `pairingTimer` only exists while a prompt/session is live (`updatePairingTimerState` invalidates it as soon as
   both are nil). `start()` is idempotent (`started`), `stop()` is never called by the app (`LinkUpApp.swift` only
   calls `start()`), so no double-start. BLE watchdogs are `DispatchWorkItem`s cancelled on connect, disconnect,
   failure and `stop()`. `PrecisionRanging`'s expiry `Task` is cancelled per observation and guarded by
   `generation`. `RadarUWBCoordinator`/`findUWBTask`/`uwbStartTask` are cancelled on background and on exit.
   No closure in the reviewed files strongly captures `AppState`.
6. **Radar / UWB actor discipline.** `RadarUWBCoordinator`, `PrecisionRanging` and `NearbyInteractionPeerRanging`
   are `@MainActor`, `NISession.delegateQueue = .main` is set explicitly, and `MainActor.assumeIsolated` in the
   delegate callbacks is therefore correct. Freshness there uses `ProcessInfo.processInfo.systemUptime`
   (monotonic) — the pattern the rest of the app should copy (F8).
7. **`Cal2RssiTracker`** guards negative `dt` (`tSec > last`, `minDtSec`), filters the 2 s p75 window on both ends
   and applies the 30 s timeout, so a clock jump cannot make the Kalman filter diverge.
8. **`PassiveAdvertBatcher`** is `NSLock`-guarded, capped at 20 000 devices per batch, O(1) per advert on the BLE
   queue, and drained by the 2 s tick — clean.
9. **`EventLogger` core**: own serial queue, ring cap enforced with a newline-safe trim, `[weak self]` dispatch, and
   appends never block the caller (only F9's stats computation was wrong).
10. **`RelayEngine` state**: every `dedupSet`/`outboundQueue`/stats mutation is under `stateLock`, the caps (4 096
    dedup, 256 queue with expiry-preferred eviction) are enforced, `pruneExpiredQueue` runs on every
    `eligibleFrames`, and `markSent` is only called after the last chunk's write response (§6.2).
11. **Services**: `NetLocClient` and `HeatmapSyncClient` use ephemeral sessions (no cookies/cache), lock-guarded
    opt-in flags, `NWPathMonitor.start` guarded by `monitorStarted` (it can only be started once), `deinit`
    cancels the monitor, and nothing waits on the network from main. `CloudBackend` is Foundation-only and the
    consent gates (both switches + a host) are re-checked per round.
12. **`ConversationHistoryStore.load`** returns `.empty` on a missing/unreadable/unknown-version file — a corrupted
    history file cannot crash the launch.
13. **`SharedStageStore` writes** are gated on an actual change and the widget reload is throttled to 60 s, so the
    2 s crowd tick does not hammer the App Group.
14. **Background→foreground**: `setAppActive` re-reads the radio state, rescans and restarts the RADAR-3 net/location
    refresh; `startCrowdDisplay`'s scan credit is capped at 5 s per tick so suspended time is not counted as
    scanning. The only stale-state bug found on this path is F1.

## Deliberately not changed in this branch

- Wire format, `frame_seq`, chunk layout, §3.3 gate thresholds, §7.3 crypto — no protocol/spec change.
- **No existing test, assertion or test harness was modified.** The three `restart()` helpers edited in `1140259`
  are back to their original form; history and LOC-sequence persistence are back to their original synchronous
  behaviour.
- F5, F6, F7 (contract-preserving designs named in their sections), F10, F11 (both need their own review), and
  F8's full monotonic-clock refactor + F9's incremental counters.

## Follow-up tasks proposed (not filed here)

1. F6 with its contract intact: keep `next_tx_seq` durable *before transmit* but move the write off the main actor
   (fixed-size append or send-path ownership). Security-relevant; do not merge a thread hop for it.
2. F7 with its contract intact: lock-guarded `PairingDeliveryContext` snapshot so `pairing_ack_queued` stays
   synchronous and the transport request becomes fire-and-forget.
3. F5 with its contract intact: append-only history journal + periodic compaction, synchronous append before
   return (Android `addMessage` parity).
4. Move the §6.1 receive pipeline onto `bleQueue`, hop only the outcome (F11).
5. Monotonic clock provider for all freshness/backoff state in `LinkUpBLEManager` + `AppState` (F8 remainder).
6. Persist issue-report frames off the main actor / incrementally (F10).
7. Incremental byte/line counters in `EventLogger` (F9 remainder).
8. Kill the nits F12/F13/F15 with a small hygiene PR.

## CI gap fixed alongside (from alex)

`.github/workflows/ci.yml:119` lists the Swift/core test files explicitly instead of globbing, so
`core/radar/indoor_fix.test.mjs` (added with RADAR-INDOOR-1 on `main`) was never executed by CI. It is now in that
line; the step was run locally (115/115 green, 21 of them from `indoor_fix`), and a mutation of
`core/radar/indoor_fix.mjs:177` (`>=` → `>`) turns 3 of its 21 red, so the newly wired file can actually fail.
