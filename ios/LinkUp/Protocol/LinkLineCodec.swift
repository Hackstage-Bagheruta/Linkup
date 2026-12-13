import Foundation

/// Shared by MEET-1 (`MeetLink`) and PIN-1 (`PinLink`): the 6-decimal coordinate rounding and the 280-byte
/// composer that puts a link line under a user sentence. Port of `core/meet/meet_link.mjs` `toMicro`,
/// `formatMicro` and `composeMessage`; both link kinds call this one implementation, so their byte rule cannot drift.
public enum LinkLineCodec {
    /// SPEC §5.3 MSG text limit (UTF-8 bytes).
    public static let maxMessageBytes = 280
    public static let ellipsis = "\u{2026}"

    public struct Composed: Equatable, Sendable {
        public let message: String
        public let truncated: Bool
        public var bytes: Int { message.utf8.count }
    }

    /// Integer microdegrees, rounding half away from zero: `floor(|x| × 10⁶ + 0.5)` with the sign of `x`.
    public static func micro(_ deg: Double) -> Int64 {
        let m = Int64((abs(deg) * 1e6 + 0.5).rounded(.down))
        return deg < 0 ? -m : m
    }

    /// `micro / 10⁶`, `.`, `micro mod 10⁶` zero-padded to 6 digits (no "-0.000000": 0 has no sign).
    public static func formatMicro(_ micro: Int64) -> String {
        let absValue = micro.magnitude
        let frac = String(absValue % 1_000_000)
        let padded = String(repeating: "0", count: 6 - frac.count) + frac
        return "\(micro < 0 ? "-" : "")\(absValue / 1_000_000).\(padded)"
    }

    /// Sentence (trimmed) + "\n" + line, within `maxBytes`. Only the sentence is cut, on a grapheme (Character)
    /// boundary, trailing whitespace removed and an ellipsis appended. Never the line. Empty sentence → line alone.
    public static func compose(sentence: String, line: String, maxBytes: Int = maxMessageBytes) -> Composed {
        var text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let budget = maxBytes - line.utf8.count - 1
        var truncated = false
        if text.utf8.count > budget {
            truncated = true
            let room = budget - ellipsis.utf8.count
            var out = ""
            var used = 0
            for ch in text {
                let size = String(ch).utf8.count
                if used + size > room { break }
                out.append(ch)
                used += size
            }
            text = trimTrailingWhitespace(out) + ellipsis
        }
        let message = text.isEmpty ? line : "\(text)\n\(line)"
        return Composed(message: message, truncated: truncated)
    }

    /// Receiver side: `(sentence, lastLine)` — the text after the LAST "\n" (or the whole text) and everything
    /// before it with trailing whitespace removed (empty when there is no "\n").
    public static func splitLastLine(_ text: String) -> (sentence: String, last: String)? {
        let utf8 = Array(text.utf8)
        let cut = utf8.lastIndex(of: 0x0A)
        let lastBytes = cut.map { Array(utf8[($0 + 1)...]) } ?? utf8
        guard let last = String(bytes: lastBytes, encoding: .utf8) else { return nil }
        let head = cut.map { String(decoding: utf8[..<$0], as: UTF8.self) } ?? ""
        return (trimTrailingWhitespace(head), last)
    }

    public static func trimTrailingWhitespace(_ s: String) -> String {
        var out = s
        while let last = out.last, last.isWhitespace { out.removeLast() }
        return out
    }
}
