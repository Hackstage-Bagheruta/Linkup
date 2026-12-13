#!/usr/bin/env bash
# RANGE-CARRIER-RX-PEER review lane (cross-model review of b476a32, task da438063).
#
# `ios/LinkUp/BLE/CentralPeerBinder.swift` imports Foundation and nothing else, so the binding/release/park
# logic — the whole of the security-relevant decision — compiles and runs on a Linux host with no Xcode.
# This script builds a SwiftPM package out of BYTE-IDENTICAL copies of the product source and the two test
# files, named LinkUp so the test sources keep their `@testable import LinkUp` line unedited.
#
# What this CANNOT prove: everything in `LinkUpBLEManager.didReceiveWrite` (CoreBluetooth does not exist on
# Linux) — i.e. the ordering between `decode`, `learn`, and the carrier release is asserted by source reading
# only, and the device half is a two-phone run.
#
# Usage:  tools/ios/central_peer_binder_tests.sh
# Needs:  swift + swiftc on PATH (see docs/ops/IOS-UWB-SPIKE.md for the Fedora toolchain unpack).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/central-peer-binder-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run CentralPeerBinderTests from Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

product_sources=(
    "ios/LinkUp/BLE/CentralPeerBinder.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/CentralPeerBinderTests.swift"      # Alex's 11
    "ios/LinkUpTests/CentralPeerBinderR2Tests.swift"    # re-review: the three blockers, as tests
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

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

echo "harness: $work"
echo "product source is a byte-identical copy; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done

cd "$work"
swift test 2>&1 | tail -n 60

echo
echo "== swiftc -parse: the write path that cannot compile on Linux (CoreBluetooth) =="
for source in \
    "ios/LinkUp/BLE/LinkUpBLEManager.swift"
do
    if swiftc -parse "$repo_root/$source" 2>"$work/parse.err"; then
        echo "  parse OK   $source"
    else
        echo "  PARSE FAIL $source"
        cat "$work/parse.err"
        exit 1
    fi
done
