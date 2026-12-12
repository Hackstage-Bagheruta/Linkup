import Foundation

/// MSG-STATUS: delivery state of an outgoing direct message, shown under its bubble.
/// UI only: derived from data the app already has (no wire change, SPEC §4 RECEIPT + NEEDS_RECEIPT).
///
/// - `sending`: queued on this phone, not yet handed to any nearby phone.
/// - `sent`: the last chunk of the MSG frame was written to at least one nearby phone/relay (§6.2 `sent_to`).
/// - `delivered`: a RECEIPT for the `msg_id` came back. Wins over everything, whatever order events arrive in.
/// - `notDelivered`: the MSG frame's TTL ran out with no RECEIPT.
enum MessageDeliveryState: Equatable {
    case sending
    case sent
    case delivered
    case notDelivered

    /// TTL used by `AppState.sendMessage` for outgoing MSG frames (`RelayEngine.originateMessage` default).
    static let outgoingMessageTTL: TimeInterval = 3600

    /// Pure state machine.
    /// - Parameters:
    ///   - delivered: a RECEIPT for this `msg_id` has been received.
    ///   - handedOff: the frame was handed over to at least one nearby phone.
    ///   - createdAt: the frame's `created_at`.
    ///   - now: current time.
    static func resolve(delivered: Bool, handedOff: Bool, createdAt: Date, now: Date) -> MessageDeliveryState {
        if delivered { return .delivered }
        if now.timeIntervalSince(createdAt) > outgoingMessageTTL { return .notDelivered }
        return handedOff ? .sent : .sending
    }

    /// Plain words shown to the user (never "ACK" / "RECEIPT").
    var title: String {
        switch self {
        case .sending: return "Sending…"
        case .sent: return "Sent"
        case .delivered: return "Delivered"
        case .notDelivered: return "Not delivered"
        }
    }

    /// SF Symbol for the status line and the conversation preview.
    var symbolName: String {
        switch self {
        case .sending: return "clock"
        case .sent: return "checkmark"
        case .delivered: return "checkmark.circle.fill"
        case .notDelivered: return "exclamationmark.circle.fill"
        }
    }
}
