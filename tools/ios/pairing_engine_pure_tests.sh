#!/usr/bin/env bash
# FIRST-COMPILE GUARD for `PairingEngine.swift`: compile and test the real pairing state machine without Xcode.
#
# Why this exists (task 632ae482, alex 2026-12-13): `feat/field-build-all` passed a "Linux lane 240/0" and then failed
# its first Xcode build at
#
#     PairingEngine.swift:1032: error: operator '<=' requires that 'PairingEngine.ConsumedToken' conform to
#                               'BinaryInteger'
#
# — the token-replay prune still compared `ts <= $0.value` after the cache values became a `ConsumedToken` struct. No
# Linux lane compiled `PairingEngine.swift` at all, because `PairingCrypto.swift` imports CryptoKit and Security. The
# scope lint cannot see type errors either, so nothing but a Mac could have caught it.
#
# The fix is not "test PairingEngine harder", it is "compile it at all". `ios/LinkUp/Protocol/PairingEngine.swift`,
# `FrameCodec.swift`, `IdentityCodec.swift` and `BLEConstants.swift` are copied BYTE-IDENTICALLY; the only file here
# that is not product source is the PairingCrypto/DeviceKeyStore stub (CryptoKit/Security do not exist on Linux). It is
# a real Ed25519/X25519 stand-in for *shape* only: signatures are a keyed SHA-256 digest over the same signed bytes, so
# every guard ordering, proof comparison, timeout and prune in the engine runs unchanged, while the cryptographic
# strength is obviously not what is being tested. Anything that needs real Curve25519 (the Xcode suite
# `Low2PairingV13Tests`) stays a Mac check.
#
# What it proves: the engine and its closure bodies type-check, and the four behaviours in
# `PairingEngineLinuxLaneTests.swift` hold — the consumed-token prune uses the entry's `expiresAt`, an unanswered
# REQUEST times out at `outboundAckTimeoutSec` and a late ACK is `unknown_req`, and a REQ with a bad proof opens no
# prompt.
#
# Usage:  tools/ios/pairing_engine_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+; verified with 6.3.2).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/pairing-engine-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run the XCTest suite in Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Sources/CoreBluetooth" "$work/Tests/LinkUpTests"

product_sources=(
    "ios/LinkUp/Protocol/BLEConstants.swift"
    "ios/LinkUp/Protocol/FrameCodec.swift"
    "ios/LinkUp/Protocol/IdentityCodec.swift"
    "ios/LinkUp/Protocol/PairingEngine.swift"
)
test_sources=(ios/LinkUpTests/PairingEngineLinuxLaneTests.swift)

for source in "${product_sources[@]}" "${test_sources[@]}"; do
    if [ ! -f "$repo_root/$source" ]; then
        echo "FAIL missing $source" >&2
        exit 2
    fi
done
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# SHIM 1 — Linux has no CoreBluetooth, and `BLEConstants` constructs three `CBUUID`s.
cat > "$work/Sources/CoreBluetooth/CoreBluetooth.swift" <<'SHIM'
// Harness-only shim — NOT product source.
public struct CBUUID: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let uuidString: String
    public init(string: String) { self.uuidString = string }
    public var description: String { uuidString }
}
SHIM

# SHIM 2 — `PairingCrypto` + `DeviceKeyStore` shape, no CryptoKit. See the header: a keyed digest stands in for
# Ed25519 so the engine's guard order is what runs; this proves types and ordering, not cryptography.
cat > "$work/Sources/LinkUp/PairingCryptoStub.swift" <<'SHIM'
// Harness-only stub — NOT product source. Mirrors the signatures `PairingEngine` calls.
import Foundation

public enum PairingCrypto {
    public static func sha256(_ data: Data) -> Data {
        var out = Data(repeating: 0, count: 32)
        var accumulator: UInt8 = 0x5B
        for (index, byte) in data.enumerated() {
            accumulator = accumulator &* 31 &+ byte &+ UInt8(truncatingIfNeeded: index)
            out[index % 32] = out[index % 32] &+ accumulator
        }
        return out
    }
    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
    public static func ed25519FingerprintHex(_ publicKey: Data) -> String {
        publicKey.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
    /// Signature = sha256(publicKey || signedBytes): recomputable from the PUBLIC key, which is the only way a stub can
    /// verify without Curve25519. Deliberately not secure - it is a harness.
    static func taggedSignature(_ signedBytes: Data, key: Data) -> Data {
        let digest = sha256(key + signedBytes)                  // 32 bytes (a real Ed25519 signature is 64)
        return digest + PairingCrypto.sha256(digest + key)
    }
    public static func verifyEd25519Signature(frame: LinkUpFrame, publicKeyData: Data) -> Bool {
        guard let signature = frame.signature else { return false }
        return constantTimeEquals(taggedSignature(frame.signedBytes(), key: publicKeyData), signature)
    }
    static func proof16(_ data: Data) -> Data { sha256(data).prefix(16) }
    public static func computeFriendReqProof(token: Data, srcId: Data, senderIk: Data,
                                             senderXpk: Data, msgId: Data) -> Data {
        proof16(Data("linkup-freq-v1".utf8) + token + srcId + senderIk + senderXpk + msgId)
    }
    public static func computeFriendAckProof(token: Data, srcId: Data, dstId: Data, reqMsgId: Data,
                                             nonceB: Data, ackMsgId: Data) -> Data {
        proof16(Data("linkup-fack-v1".utf8) + token + srcId + dstId + reqMsgId + nonceB + ackMsgId)
    }
    public static func computeFriendConfirmProof(token: Data, srcId: Data, dstId: Data, reqMsgId: Data,
                                                 nonceB: Data, confirmMsgId: Data) -> Data {
        proof16(Data("linkup-fconf-v1".utf8) + token + srcId + dstId + reqMsgId + nonceB + confirmMsgId)
    }
    public static func deriveSAS(token: Data, idA: Data, idB: Data, ikA: Data, ikB: Data,
                                 xpkA: Data, xpkB: Data, nonceB: Data) -> String {
        let digest = sha256(token + idA + idB + ikA + ikB + xpkA + xpkB + nonceB)
        let value = digest.prefix(4).reduce(0) { ($0 << 8) | Int($1) } % 1_000_000
        return String(format: "%06d", value)
    }
}

public final class DeviceKeyStore: @unchecked Sendable {
    public let ed25519Key: Data
    public let x25519Key: Data
    public var ed25519PublicKeyData: Data { ed25519Key }
    public var x25519PublicKeyData: Data { x25519Key }
    public init(ed25519SeedData: Data, x25519PrivateData: Data) {
        self.ed25519Key = ed25519SeedData
        self.x25519Key = x25519PrivateData
    }
    public func sign(_ data: Data) throws -> Data {
        PairingCrypto.taggedSignature(data, key: ed25519Key)
    }
}
SHIM

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// Module named LinkUp on purpose: the test file says `@testable import LinkUp`, as in ios/LinkUpTests.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "CoreBluetooth", path: "Sources/CoreBluetooth"),
        .target(name: "LinkUp", dependencies: ["CoreBluetooth"], path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "product sources are byte-identical copies; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done
echo "not copied (harness-only stubs): Sources/CoreBluetooth/CoreBluetooth.swift, Sources/LinkUp/PairingCryptoStub.swift"
cd "$work"
# `PAIRING_PURE_TAIL=200` when a failure scrolls past the default tail.
swift test 2>&1 | tail -n "${PAIRING_PURE_TAIL:-40}"
