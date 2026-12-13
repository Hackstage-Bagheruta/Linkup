#!/usr/bin/env bash
# PAIR-ACK-STALE-BOND review lane (632ae482): the connect-gate arithmetic with no radio.
# StaleBondRetryGate.swift is Foundation-only, so the predicate the manager calls is executable on Linux.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/stale-bond-gate-$$
trap 'rm -rf "$work"' EXIT
command -v swift >/dev/null 2>&1 || { echo "FAIL no swift on PATH" >&2; exit 2; }
mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"
cp "$repo_root/ios/LinkUp/BLE/StaleBondRetryGate.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUpTests/StaleBondRetryGateTests.swift" "$work/Tests/LinkUpTests/"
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
swift test 2>&1 | grep -E "Test Case|error:|Executed|XCTAssert" | tail -40
echo "== swiftc -parse: the CoreBluetooth half (cannot compile on Linux) =="
swiftc -parse "$repo_root/ios/LinkUp/BLE/LinkUpBLEManager.swift" && echo "  parse OK   LinkUpBLEManager.swift"
