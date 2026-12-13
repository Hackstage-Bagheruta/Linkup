#!/usr/bin/env bash
# FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6) — the RED PROOF, as two compiled programs and two exit codes.
#
# The claim under test is one sentence, taken from the 09:03–09:06 trace on deab131:
#
#   "6 s after a Find session's NI session died, with the Find session still open, the Find surfaces have made a new
#    start attempt — a second `find_gate` record exists."
#
# On the base there is no such call anywhere: `AppState.startFind` is the only caller of
# `RadarUWBCoordinator.startFind` and runs once per session; a dead session (`PrecisionRangingEvent.lost` → `stop()`)
# leaves the state at `.bluetooth` with nothing to re-attempt it; and neither the 1 s tick, nor the Compass dial's
# tap, nor the Find screen's `onAppear` reaches the ranging start. So the assertion must FAIL there.
#
#   OLD  the product files sliced out of git at $BASE, driven the way the base app drives them — the claim must FAIL;
#   NEW  the same files from this working tree, with the Find surfaces calling `ensureFindRanging` through the pure
#        rate bound (`FindRangingKeepalive`) — the claim must PASS.
#
# NOTE ON THE OLD BUILD: the base's `RadarUWBCoordinator.swift` does not compile in a DEBUG configuration
# (`let outcome = rangeRate?.outcome`, where `rangeRate` was already unwrapped by the `guard let rangeRate` a few
# statements up: optional chaining on a non-optional is a build error, and the whole block is inside `#if DEBUG`,
# which is how it survived — a Release build never compiles it and no Xcode exists on this host). This script
# repairs that ONE line in the old slice and says so, so the pre-fix behaviour can be observed at all; the repaired
# line is not the line under test, and the repair is exactly the one this branch ships.
#
#   bash tools/ios/compass_tab_startfind_red_proof.sh                    # compare against origin/feat/field-build-all
#   BASE=<sha> bash tools/ios/compass_tab_startfind_red_proof.sh         # or any other base
#   bash tools/ios/compass_tab_startfind_red_proof.sh --keep             # leave the programs in $TMPDIR
#
# Exit 0 means "the hole is real on the base and closed here" (old 1 / new 0). Exit 1 means the proof did not
# demonstrate that — a signal, not a failure of the code under test.
set -euo pipefail

if ! command -v swiftc >/dev/null 2>&1; then
    echo "FAIL no swiftc on PATH (see the header of tools/ios/uwb_spike_pure_tests.sh)" >&2
    exit 2
fi

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
base=${BASE:-origin/feat/field-build-all}
keep=0
[ "${1:-}" = "--keep" ] && keep=1
work=${TMPDIR:-/tmp}/compass-tab-red-proof-$$
mkdir -p "$work/old" "$work/new"

cleanup() { [ "$keep" -eq 0 ] && rm -rf "$work"; return 0; }
trap cleanup EXIT

echo "repo     : $repo_root"
echo "base     : $base ($(git -C "$repo_root" rev-parse --short "$base" 2>/dev/null || echo 'not a commit'))"
echo "branch   : $(git -C "$repo_root" rev-parse --short HEAD) $(git -C "$repo_root" rev-parse --abbrev-ref HEAD)"
echo "work dir : $work"
echo

# The shared harness stubs, extracted from the lane script so the two cannot drift.
sed -n "/^cat > \"\$work\/Sources\/LinkUp\/HarnessStubs.swift\" <<'STUBS'$/,/^STUBS$/p" \
    "$repo_root/tools/ios/compass_tab_startfind_tests.sh" | sed '1d;$d' > "$work/HarnessStubs.swift"
if ! grep -q "final class NearbyInteractionPeerRanging" "$work/HarnessStubs.swift"; then
    echo "FAIL could not extract the harness stubs from tools/ios/compass_tab_startfind_tests.sh" >&2
    exit 2
fi

sources=(
    "ios/LinkUp/Radar/PrecisionRanging.swift"
    "ios/LinkUp/Radar/RadarUWBCoordinator.swift"
    "ios/LinkUp/Radar/UWBFindBearing.swift"
    "ios/LinkUp/Signal/FindCompass.swift"
    "ios/LinkUp/Signal/FindArrowTruth.swift"
    "ios/LinkUp/Signal/UWBFindDistance.swift"
    "ios/LinkUp/Signal/BearingLatch.swift"
    "ios/LinkUp/Signal/RangeRateBearing.swift"
    "ios/LinkUp/Signal/FindBearingEvent.swift"
)
for source in "${sources[@]}"; do
    git -C "$repo_root" show "$base:$source" > "$work/old/$(basename "$source")"
    cp "$repo_root/$source" "$work/new/$(basename "$source")"
done
# NEW-only: the pure rule the app layer rate-bounds the retries with.
cp "$repo_root/ios/LinkUp/Signal/FindRangingKeepalive.swift" "$work/new/"

# The one-character repair the base needs to compile in DEBUG (see the header). Loud, and limited to that line.
if grep -q "let outcome = rangeRate?.outcome" "$work/old/RadarUWBCoordinator.swift"; then
    python3 - "$work/old/RadarUWBCoordinator.swift" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "let outcome = rangeRate?.outcome"
assert old in s, "the base no longer needs the one-line repair; update this script"
open(p, "w").write(s.replace(old, "let outcome = rangeRate.outcome", 1))
print("repaired (base DEBUG build error): rangeRate?.outcome -> rangeRate.outcome")
PY
else
    echo "note: the base slice no longer contains the DEBUG build error this script repairs"
fi

# The mocks, shared by both programs (the same shape as the lane's test doubles).
cat > "$work/mocks.swift" <<'MOCKS'
import Foundation

@MainActor
final class MockNative: NativePeerRanging {
    var isAvailable = true
    var prepareCount = 0
    private var events: ((PrecisionRangingEvent) -> Void)?

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
        self.events = events
        return Data([2])
    }

    func run(peerToken: Data) throws {}
    func stop() { events = nil }
    func emit(_ event: PrecisionRangingEvent) { events?(event) }
}

@MainActor
final class MockExchange: AuthenticatedRangingExchange {
    private enum ExchangeError: Error { case unavailable }
    var isAvailable = true

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        guard isAvailable else { throw ExchangeError.unavailable }
        return AuthenticatedRangingReply(
            friendID: request.friendID, mode: request.mode, nonce: request.nonce,
            peerToken: Data([3]), peerConsented: true
        )
    }
}

MOCKS

# The scenario, shared by both programs. The only difference is what the Find surfaces do on each 1 s tick.
cat > "$work/scenario.swift" <<'SWIFT'
import Foundation

/// The 09:03-09:06 shape: Find opens (one attempt, one `find_gate`), the NI session dies while the Find session
/// stays open, and then the Find surfaces run once a second for 10 s.
@MainActor
func runScenario(_ label: String, tick: (RadarUWBCoordinator, Data) async -> Void) async -> Int {
    let friend = Data([1, 2, 3])
    let native = MockNative()
    let exchange = MockExchange()
    var gateRecords = 0
    let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: false)
    ranging.onGateDiagnostic = { _ in gateRecords += 1 }
    let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { $0 == friend },
                                          rangeRateEnabled: false)

    await coordinator.startFind(for: friend)
    print("  \(label): Find opened -> \(gateRecords) find_gate record(s), "
          + (coordinator.state == .waiting ? "session live" : "NO session"))

    native.emit(.lost)
    print("  \(label): session lost -> state \(coordinator.state == .bluetooth ? "no session behind an open Find" : "?")")

    for _ in 0..<10 { await tick(coordinator, friend) }
    return gateRecords
}
SWIFT

cat > "$work/old/main.swift" <<'SWIFT'
import Foundation

@main
struct Probe {
@MainActor
static func main() async {
    var failures = 0
    func check(_ ok: Bool, _ what: String, _ detail: String) {
        print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
        if !ok { failures += 1 }
    }

    print("PRE-FIX (base) — the Find surfaces the base has: none reaches the ranging start")
    // The base's 1 s tick, Compass dial tap and Find screen onAppear never call into the coordinator, so this tick
    // is empty BY CODE, not by omission: there is no method on the base coordinator for a surface to call.
    let records = await runScenario("base") { _, _ in }
    check(records >= 2, "CLAIM: a new start attempt within 6 s of the session dying",
          "\(records) find_gate record(s) after 10 s of an open Find session with no session behind it")
    print(failures == 0 ? "RESULT: PASS on the pre-fix code (unexpected)" : "RESULT: RED, \(failures) assertion(s) failed")
    exit(failures == 0 ? 0 : 1)
    }
}
SWIFT

cat > "$work/new/main.swift" <<'SWIFT'
import Foundation

@main
struct Probe {
@MainActor
static func main() async {
    var failures = 0
    func check(_ ok: Bool, _ what: String, _ detail: String) {
        print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
        if !ok { failures += 1 }
    }

    print("FIXED (this tree) — the Find surfaces ask the same seam, rate-bounded by the pure rule")
    var lastAttemptAt: Double?
    var tickIndex = 0
    let records = await runScenario("fixed") { coordinator, friend in
        // The tick surface, exactly as `AppState.ensureFindRanging` drives it: the pure rule decides, the
        // coordinator pays for the attempt. One second per tick; the first tick is 1 s after the session died.
        tickIndex += 1
        let now = Double(tickIndex)
        defer { lastAttemptAt = now }
        guard FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                 lastAttemptAt: lastAttemptAt, now: now) else { return }
        await coordinator.ensureFindRanging(for: friend)
    }
    check(records >= 2, "CLAIM: a new start attempt within 6 s of the session dying",
          "\(records) find_gate record(s) after 10 s of an open Find session with no session behind it")
    check(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                             lastAttemptAt: 0, now: 5),
          "the rate bound allows one attempt per 5 s", "shouldAttempt(lastAttemptAt: 0, now: 5)")
    check(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .precision,
                                             lastAttemptAt: nil, now: 0) == false,
          "a live session is never re-attempted", "shouldAttempt(session: .precision) is false")
    print(failures == 0 ? "RESULT: GREEN, 0 assertion(s) failed" : "RESULT: RED, \(failures) assertion(s) failed")
    exit(failures == 0 ? 0 : 1)
    }
}
SWIFT

echo "--- compiling both programs (-DDEBUG: the find_gate record is a DEBUG event, so the sink only exists there)"
debug_flags="-DDEBUG"
common=(PrecisionRanging.swift RadarUWBCoordinator.swift UWBFindBearing.swift FindCompass.swift FindArrowTruth.swift UWBFindDistance.swift BearingLatch.swift RangeRateBearing.swift FindBearingEvent.swift)
old_sources=()
for source in "${common[@]}"; do old_sources+=("$work/old/$source"); done
new_sources=()
for source in "${common[@]}"; do new_sources+=("$work/new/$source"); done
swiftc $debug_flags -parse-as-library -o "$work/old/probe" "$work/HarnessStubs.swift" "${old_sources[@]}" \
    "$work/mocks.swift" "$work/scenario.swift" "$work/old/main.swift"
swiftc $debug_flags -parse-as-library -o "$work/new/probe" "$work/HarnessStubs.swift" "${new_sources[@]}" \
    "$work/new/FindRangingKeepalive.swift" "$work/mocks.swift" "$work/scenario.swift" "$work/new/main.swift"
echo

echo "=== OLD (base $base) ==="
set +e
"$work/old/probe"; old_rc=$?
echo "exit $old_rc"
echo
echo "=== NEW (this tree) ==="
"$work/new/probe"; new_rc=$?
echo "exit $new_rc"
set -e
echo

if [ "$old_rc" -eq 1 ] && [ "$new_rc" -eq 0 ]; then
    echo "PROOF: the Find surfaces never re-attempt on the base and do here (old exit 1, new exit 0)."
    exit 0
fi
echo "NO PROOF: expected old exit 1 / new exit 0, got old $old_rc / new $new_rc." >&2
exit 1
