import CoreBluetooth
import Foundation

/// Protocol-wide constants matching LinkUp BLE-SPEC v1.2.
public enum BLEConstants {
    // MARK: - GATT UUIDs (§3)

    /// Primary service UUID (`LINKUP`).
    public static let serviceUUIDString = "6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00"
    /// Read characteristic UUID (`IDENTITY`, §3.2).
    public static let identityCharacteristicUUIDString = "6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a01"
    /// Write-with-response characteristic UUID (`INBOX`, §4).
    public static let inboxCharacteristicUUIDString = "6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a02"

    public static let serviceUUID = CBUUID(string: serviceUUIDString)
    public static let identityCharacteristicUUID = CBUUID(string: identityCharacteristicUUIDString)
    public static let inboxCharacteristicUUID = CBUUID(string: inboxCharacteristicUUIDString)

    // MARK: - Identities (§2)

    public static let userIdLength = 8
    public static let msgIdLength = 8
    public static let zeroId = Data(repeating: 0x00, count: userIdLength)
    public static let broadcastId = Data(repeating: 0xFF, count: userIdLength)
    public static let minDisplayNameBytes = 1
    public static let maxDisplayNameBytes = 32
    public static let minIdentityValueBytes = 10
    public static let maxIdentityValueBytes = 41

    // MARK: - Frame Layout & Limits (§5)

    public static let version: UInt8 = 0x01
    public static let maxFrameSize = 512
    public static let headerSize = 38
    public static let maxHops: UInt8 = 2
    public static let defaultMaxHops: UInt8 = 2
    public static let minTTLSec: UInt16 = 1
    public static let maxTTLSec: UInt16 = 21_600
    public static let ttlRange: ClosedRange<UInt16> = minTTLSec...maxTTLSec
    public static let defaultMsgTTLSec: UInt16 = 3_600
    public static let defaultReceiptTTLSec: UInt16 = 3_600

    public static let minMsgPayloadSize = 1
    public static let maxMsgPayloadSize = 280
    public static let receiptPayloadSize = 8
    public static let minBcastPayloadSize = 3
    public static let maxBcastPayloadSize = 394
    public static let minBcastAlertBodySize = 1
    public static let maxBcastAlertBodySize = 200
    public static let minBcastStageBodySize = 1
    public static let maxBcastStageBodySize = 392

    // MARK: - Crypto (§7)

    public static let publicKeySize = 32
    public static let signatureSize = 64
    public static let maxOrganizerKeys = 8

    // MARK: - Chunking & Link Layer (§3.3, §4)

    public static let chunkHeaderSize = 4
    public static let minChunkSize = 5
    public static let maxChunkCount = 255
    public static let minWriteSize = 20
    public static let reassemblyTimeoutSec: TimeInterval = 10
    public static let reconnectCooldownSec: TimeInterval = 10
    public static let maxOutboundConnections = 4

    // MARK: - Relay & Dedup (§6)

    public static let clockSkewSec: UInt64 = 300
    public static let dedupCap = 4_096
    public static let queueCap = 256
}
