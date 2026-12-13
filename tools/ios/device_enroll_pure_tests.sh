#!/usr/bin/env bash
# DEVICE-ENROLL-IOS: run `ios/LinkUpTests/DeviceEnrollTests.swift` without Xcode (same pattern as
# tools/ios/uwb_spike_pure_tests.sh on the UWB spike branch).
#
# `ios/LinkUp/Models/DeviceEnrollment.swift` and `ios/LinkUp/Services/DeviceEnrollClient.swift` import Foundation
# and nothing else: the install key and the signature arrive as closures, and the socket arrives as
# `DeviceEnrollTransport`. That is the whole reason the enrollment wire — the RULED 56-byte preimage, the request
# body, the 201 body, the status mapping, the idempotent-across-launches rule and the 401 contract — can be
# EXECUTED on a Linux box with no Apple toolchain. No SDK stub file is needed; the two files are copied verbatim.
#
# It is NOT a substitute for `xcodebuild build-for-testing` or a device: it cannot see SwiftUI, UIKit, CoreBluetooth
# or CryptoKit, so it proves the enrollment logic and its bytes, and nothing about the app that hosts it.
#
# The wire itself (server accepts THESE bytes) is proven separately and end to end by
# `node --test tools/ios/device_enroll_wire.test.mjs`, against the repo's own `createOrgServer`.
#
# Usage:  tools/ios/device_enroll_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+). On Fedora: extract swift-lang with rpm2cpio, then export
#         PATH/LD_LIBRARY_PATH/LIBRARY_PATH to it (Swift 6.3.2 was used for the run recorded in the task report).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/device-enroll-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run this in an Xcode environment" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests" "$work/fixtures"
cp "$repo_root/ios/LinkUp/Models/DeviceEnrollment.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUp/Services/DeviceEnrollClient.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUpTests/DeviceEnrollTests.swift" "$work/Tests/LinkUpTests/"
# The test finds the wire fixture through `#filePath` (three levels up: Tests/LinkUpTests/<file>), so the harness
# keeps the same layout and copies the SAME file the node wire test reads. One artifact, both sides.
cp "$repo_root/fixtures/device-enroll-v1.json" "$work/fixtures/"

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
echo "sources are byte-identical copies; verify with:"
for f in DeviceEnrollment.swift DeviceEnrollClient.swift; do
    echo "  sha256sum \"$repo_root/ios/LinkUp/{Models,Services}/$f\" \"$work/Sources/LinkUp/$f\""
done
cd "$work"
swift test 2>&1 | tail -n 60
