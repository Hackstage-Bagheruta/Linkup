import SwiftUI

/// CROWD-COLORS: semantic traffic-light scale for the organizer crowd level (0–4) and queue times.
/// Tokens `crowd0..4` in docs/design/tokens.md §1c. Data scale only: never for buttons or brand.
/// Shared by the app and the Stages widget (see ios/project.yml), so it has no dependency on Theme.swift.
enum CrowdScale {
    /// `crowd0` / `crowd1` #00FF00 (accent green): Quiet / Easy.
    static let green = Color(.sRGB, red: 0x00 / 255, green: 0xFF / 255, blue: 0x00 / 255, opacity: 1)
    /// `crowd2` #FFE14D: Busy.
    static let yellow = Color(.sRGB, red: 0xFF / 255, green: 0xE1 / 255, blue: 0x4D / 255, opacity: 1)
    /// `crowd3` #FF9F1C: Crowded.
    static let orange = Color(.sRGB, red: 0xFF / 255, green: 0x9F / 255, blue: 0x1C / 255, opacity: 1)
    /// `crowd4` #FF3B30: Packed.
    static let red = Color(.sRGB, red: 0xFF / 255, green: 0x3B / 255, blue: 0x30 / 255, opacity: 1)

    /// Organizer crowd levels are `0...4`; anything else is clamped.
    static func clampedLevel(_ level: Int) -> Int {
        min(max(level, 0), 4)
    }

    /// Colour of every lit meter segment for `level` (all lit segments share the current level's colour).
    static func color(forLevel level: Int) -> Color {
        switch clampedLevel(level) {
        case 0, 1: return green
        case 2: return yellow
        case 3: return orange
        default: return red
        }
    }

    /// Plain-word label for `level`.
    static func label(forLevel level: Int) -> String {
        switch clampedLevel(level) {
        case 0: return "Quiet"
        case 1: return "Easy"
        case 2: return "Busy"
        case 3: return "Crowded"
        default: return "Packed"
        }
    }

    /// Queue time colour: < 5 min green, 5–14 yellow, 15–29 orange, ≥ 30 red.
    static func color(forQueueMinutes minutes: Int) -> Color {
        switch minutes {
        case ..<5: return green
        case 5..<15: return yellow
        case 15..<30: return orange
        default: return red
        }
    }
}
