#!/usr/bin/env bash
# ANNOUNCE-TRUST-FETCH: run the fetched-desk-key trust suite without Xcode.
#
# `ios/LinkUpTests/OrganizerKeyTrustFetchTests.swift` only imports Foundation, XCTest and CryptoKit, and so do the
# five app sources it exercises, so the whole suite runs on a Linux box — the same pattern as
# `tools/ios/uwb_spike_pure_tests.sh`. Unlike that harness this one needs **real Ed25519** (the point of the task is
# that a fetched public key verifies a real signed frame), which Linux has no CryptoKit for. So the harness builds
# apple/swift-crypto and re-exports its `Crypto` module under the name `CryptoKit` from a one-line shim target:
# every app/test source is copied **byte-identical**, no `import` is rewritten.
#
# What it proves (each case names its trust rule R1–R7, see ios/LinkUp/Models/OrganizerKeyFetch.swift):
#   * a key fetched from the announced `GET /org/v1/keys` shape verifies the checked-in 183-byte desk frame, and
#     that frame becomes displayable through the ONE gate (`AnnouncementDTO.verifiedAnnouncement`);
#   * a frame signed by any other key is `badSignature` (or `organizerSourceMismatch`) and is never displayed;
#   * no key at all is `unknownKey` and never displayed;
#   * an expired cache keeps verifying what it already signed but admits nothing new;
#   * a plain-HTTP fetch is refused before a request exists, and a plaintext answer is refused even behind an
#     HTTPS base URL;
#   * key_id 1: the FETCHED desk key beats the bundled DEBUG demo key (the tie-break alex-claude ruled on).
#
# It is NOT a substitute for `xcodebuild test`: it cannot see SwiftUI, UIKit or CoreBluetooth, so `AppState`'s wiring
# (the cadence hook `refreshOrganizerKeysIfDue`, the init order that makes fetched beat bundled, the Settings footer)
# and the real `URLSession` path are Xcode-only and must be checked on a Mac (see the branch report).
#
# Usage:  tools/ios/announce_trust_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+; verified with 6.3.2) and network access for swift-crypto on the first run.
#         On Fedora: dnf download swift-lang swift-lang-runtime, extract both with rpm2cpio, point the symlinks in
#         usr/bin at usr/libexec/swift/<ver>/bin, then export PATH/LD_LIBRARY_PATH/LIBRARY_PATH to that tree.
#
# Env:
#   SWIFT_CRYPTO_PATH  a local apple/swift-crypto checkout (skips the network; default: $TMPDIR/…/swift-crypto)
#   HARNESS_DIR        scratch package (default: ~/.cache/linkup-ios-announce-trust) — kept between runs so the
#                      BoringSSL C build is not repeated; set it to a temp dir for a from-scratch run.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
harness=${HARNESS_DIR:-$HOME/.cache/linkup-ios-announce-trust}
crypto_path=${SWIFT_CRYPTO_PATH:-${TMPDIR:-/tmp}/scrypto/swift-crypto}

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run the XCTest suite in Xcode" >&2
    exit 2
fi

# The app sources the suite needs. Every one of them is Foundation/CryptoKit only; anything reaching SwiftUI,
# UIKit, Security or UserNotifications is deliberately absent.
sources=(
    ios/LinkUp/Protocol/BLEConstants.swift
    ios/LinkUp/Protocol/IdentityCodec.swift
    ios/LinkUp/Protocol/FrameCodec.swift
    ios/LinkUp/Protocol/OrganizerKeyStore.swift
    ios/LinkUp/Models/AnnouncementVerification.swift
    ios/LinkUp/Models/OrganizerKeyFetch.swift
    ios/LinkUp/Services/OrganizerKeysClient.swift
)
tests=(ios/LinkUpTests/OrganizerKeyTrustFetchTests.swift)

rm -rf "$harness/Sources" "$harness/Tests"
mkdir -p "$harness/Sources/LinkUp" "$harness/Sources/CryptoKit" "$harness/Sources/CoreBluetooth" \
         "$harness/Tests/LinkUpTests"

for f in "${sources[@]}"; do cp "$repo_root/$f" "$harness/Sources/LinkUp/"; done
for f in "${tests[@]}";   do cp "$repo_root/$f" "$harness/Tests/LinkUpTests/"; done

# Linux has no CryptoKit. swift-crypto's `Crypto` module implements the same API (same types, same names), so a
# re-export is enough for the app sources to compile unmodified.
cat > "$harness/Sources/CryptoKit/CryptoKit.swift" <<'SHIM'
@_exported import Crypto
SHIM

# Linux has no CoreBluetooth either. BLEConstants constructs three CBUUIDs; nothing in the pure subset reads them
# back, so recording the string is enough.
cat > "$harness/Sources/CoreBluetooth/CoreBluetooth.swift" <<'SHIM'
public struct CBUUID: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let uuidString: String
    public init(string: String) { self.uuidString = string }
    public var description: String { uuidString }
}
SHIM

if [ -f "$crypto_path/Package.swift" ]; then
    crypto_dep='.package(path: "'"$crypto_path"'")'
else
    # No local checkout: let SwiftPM fetch the pinned release instead.
    crypto_dep='.package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.0")'
fi

cat > "$harness/Package.swift" <<MANIFEST
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LinkUp",
    dependencies: [$crypto_dep],
    targets: [
        .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")], path: "Sources/CryptoKit"),
        .target(name: "CoreBluetooth", path: "Sources/CoreBluetooth"),
        .target(name: "LinkUp", dependencies: ["CryptoKit", "CoreBluetooth"], path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $harness"
echo "copied byte-identical; spot-check with:"
echo "  sha256sum \"$repo_root/ios/LinkUp/Models/OrganizerKeyFetch.swift\" \"$harness/Sources/LinkUp/OrganizerKeyFetch.swift\""

# Anti-drift: the suite embeds the checked-in desk frame as a hex literal (a pure test cannot read the repo). Fail
# loudly if it ever stops matching fixtures/org/desk_frame.debug.json.
fixture_hex=$(python3 - "$repo_root" <<'PY'
import json, sys, pathlib
root = pathlib.Path(sys.argv[1])
data = json.loads((root / "fixtures/org/desk_frame.debug.json").read_text())
print(data["sample_frame"]["hex"])
PY
)
if ! grep -qF "$fixture_hex" "$repo_root/ios/LinkUpTests/OrganizerKeyTrustFetchTests.swift"; then
    echo "FAIL the fixture frame in fixtures/org/desk_frame.debug.json no longer appears verbatim in the test:" >&2
    echo "  ${fixture_hex:0:64}…" >&2
    exit 1
fi
echo "fixture: sample_frame hex matches fixtures/org/desk_frame.debug.json (${#fixture_hex} hex chars)"

# Release configuration on purpose: it compiles the `#if DEBUG` bundled-anchor blocks out, so the harness runs the
# shipping trust store ([]) with no stubs. The kid-1 tie-break test builds the bundled demo slot explicitly.
cd "$harness"
swift test -c release 2>&1 | tail -n 30
