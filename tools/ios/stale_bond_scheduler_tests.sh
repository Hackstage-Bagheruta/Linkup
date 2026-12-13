#!/usr/bin/env bash
# PAIR-ACK-STALE-BOND review nit 1: the scheduled early-retry decision, executable with no radio.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/stale-bond-sched-$$
trap 'rm -rf "$work"' EXIT
command -v swift >/dev/null 2>&1 || { echo "FAIL no swift on PATH" >&2; exit 2; }
mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"
# WIRING RED: the pure decision above is worth nothing if nothing books it. On the base commit (2fc29f5) the
# refusal branch returns without scheduling anything, so these checks fail there and pass on the fix - and they
# stay as a guard against a later edit that keeps the seam green while dropping a call site.
python3 - "$repo_root/ios/LinkUp/BLE/LinkUpBLEManager.swift" <<'WIRING'
import io, sys

src = io.open(sys.argv[1], encoding='utf-8').read()


def body(signature):
    """The brace-balanced body of the first function that contains `signature`, or None."""
    at = src.find(signature)
    if at < 0:
        return None
    open_at = src.index('{', at)
    depth = 0
    for i in range(open_at, len(src)):
        if src[i] == '{':
            depth += 1
        elif src[i] == '}':
            depth -= 1
            if depth == 0:
                return src[open_at:i + 1]
    return None


fails = []


def need(label, signature, needle, why):
    fn = body(signature)
    if fn is None:
        fails.append(f"  - {label}: {signature}() not found at all")
    elif needle not in fn:
        fails.append(f"  - {label}: {why}")


need("book on refusal", "func beginUnknownPeripheralConnect(",
     "scheduleStaleBondRetryWakeUp(",
     "the stale-bond refusal must book the wake-up")
need("cancel on stop", "public func stop()",
     "cancelAllStaleBondRetryWakeUps()",
     "stop() must cancel every wake-up")
need("cancel on successful connect", "func clearStaleBondBackoff(",
     "cancelStaleBondRetryWakeUp(",
     "clearStaleBondBackoff must cancel the pending wake-up")
need("cancel on friend removal", "func forgetWriterBinding(",
     "cancelStaleBondRetryWakeUp(",
     "forgetWriterBinding must cancel wake-ups aimed at the removed friend")
need("no double-connect", "func scheduleStaleBondRetryWakeUp(",
     "guard self.isRunning, self.activeSessions[peripheralId] == nil else { return }",
     "the wake-up must re-check isRunning and the slot before connecting")

if fails:
    print("RED wiring:", *fails, sep="\n", file=sys.stderr)
    sys.exit(1)
print("wiring: 5/5 call sites present")
WIRING
# RED on the base commit (2fc29f5) is an ABSENCE: the seam under test does not exist there, so say so instead of
# failing on a bare `cp`. This is the red half of nit 1 - there is no scheduling decision to unit-test before it.
if [[ ! -f "$repo_root/ios/LinkUp/BLE/StaleBondRetryScheduler.swift" ]]; then
    echo "RED ios/LinkUp/BLE/StaleBondRetryScheduler.swift is absent - StaleBondRetryScheduler cannot be referenced (pre-nit-1)" >&2
    exit 1
fi
cp "$repo_root/ios/LinkUp/BLE/StaleBondRetryScheduler.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUpTests/StaleBondRetrySchedulerTests.swift" "$work/Tests/LinkUpTests/"


cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "LinkUp", path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST
cd "$work"
swift test 2>&1 | grep -E "Test Case|error:|Executed" | tail -30
