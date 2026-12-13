#!/usr/bin/env bash
# FIELD-AUDIT (feat/field-permission-audit): run the field-readiness matrix without Xcode.
#
# The whole model — capabilities, statuses, severity, the banner policy, every copy string, the UWB flag
# provenance and the own-velocity line — lives in
#   ios/LinkUp/Models/FieldReadiness.swift
# which imports **Foundation and nothing else**, so the capability × status matrix is a Linux test here instead of
# a claim checked on a phone. That is the point of the split: the one file that talks to CoreMotion /
# CoreLocation / AVFoundation / CoreBluetooth (`FieldReadinessProbe.swift`) is NOT compiled here, and neither is
# `FieldReadinessActions.swift` or any SwiftUI view. Those are only `swiftc -parse`d (see the task report), because
# Linux cannot import UIKit, CoreMotion or CoreBluetooth at all.
#
# What is real here: `FieldReadiness.swift` and `OwnVelocityEstimator.swift` are byte-identical copies of the repo
# files, and the tests are the real `ios/LinkUpTests/FieldReadinessTests.swift`. Nothing under test is a
# transcription, so a drift in the copy is a red test on both platforms.
#
# Usage:  tools/ios/field_permission_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+). On Fedora:
#         export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
#         export LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
#         export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
# Env:    FIELD_PURE_TAIL=200   when a failure scrolls past the default tail.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/field-permission-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo 'FAIL no swift on PATH: install a Swift toolchain, or run this in an Xcode environment' >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Not one line is edited to make them compile here.
product_sources=(
    "ios/LinkUp/Models/FieldReadiness.swift"
    # The model reads `OwnVelocity` and `OwnVelocityEstimator.motionAliveMs` (the estimator's own liveness window,
    # so "samples arriving" means the same thing to the panel and to the estimator). Foundation-only.
    "ios/LinkUp/Signal/OwnVelocityEstimator.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/FieldReadinessTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# No stub file: the model needs nothing from an SDK. The "probe" seam the tests use (`ScriptedProbe`) is defined
# inside the test file, which is where a stub belongs.
cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test file says `@testable import LinkUp`, exactly as it does in
// ios/LinkUpTests, so no test source is edited to run here.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "LinkUp", path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "product sources are byte-identical copies; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done
echo 'not copied (needs UIKit / CoreMotion / CoreBluetooth, parse-checked instead):'
echo '  ios/LinkUp/Models/FieldReadinessProbe.swift'
echo '  ios/LinkUp/Models/FieldReadinessActions.swift'
echo '  ios/LinkUp/Views/FieldReadinessBannerView.swift'
echo '  ios/LinkUp/Views/FieldReadinessView.swift'
cd "$work"
swift test 2>&1 | tail -n "${FIELD_PURE_TAIL:-40}"
