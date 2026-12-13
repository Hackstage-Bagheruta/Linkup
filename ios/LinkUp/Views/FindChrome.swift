import Foundation

/// FIND-X-BUTTON-HANG (task aeb2124f): the geometry and the cooldown arithmetic behind "the X does nothing".
///
/// The Find chrome is a row of SF Symbol buttons with no `.frame`, so the region SwiftUI makes tappable is the
/// glyph box — 28 pt at `.font(.title)` — and not the 44 pt the platform asks for. A tap that lands 20 pt off the
/// glyph centre therefore misses a control the user can plainly see, which is exactly what "the button does
/// nothing, sometimes" looks like. That number, and the cooldown that turns the pin button into a silent dead
/// button for 10 s, are the two things about this defect a host without SwiftUI can still prove.
///
/// Nothing here imports SwiftUI: `FindFriendView` reads `FindChromeMetrics.minTapTarget` for its `.frame`, and
/// `ios/LinkUpTests/FindCloseTests.swift` reads the same constants to show the old hit region was not compliant and
/// that a tap 20 pt below the glyph centre misses it. What this file CANNOT show is what SwiftUI lays out — that
/// half is the Mac lane (`docs/ops/FIND-CLOSE-BUTTON.md` §4).
public enum FindChromeMetrics {
    /// The minimum comfortable tap target, in points (HIG / UIKit).
    public static let minTapTarget: Double = 44
    /// The bounding box of an SF Symbol at `.font(.title)` — what a `Button` with no `.frame` becomes tappable as.
    public static let titleGlyph: Double = 28
    /// A `.font(.caption.weight(.semibold))` text button, e.g. "Turn again" / "Cancel".
    public static let captionGlyph: Double = 22

    /// A tappable rectangle, in points. `width`/`height` are the *declared* size of the control.
    public struct TapTarget: Equatable, Sendable {
        public let width: Double
        public let height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }

        public static func square(_ side: Double) -> TapTarget {
            TapTarget(width: side, height: side)
        }

        /// True when both dimensions reach the minimum. This is the rule the fix must satisfy, and the check that
        /// fails for every chrome button before it.
        public var isCompliant: Bool {
            width + 0.001 >= FindChromeMetrics.minTapTarget && height + 0.001 >= FindChromeMetrics.minTapTarget
        }

        /// True when a tap at `(x, y)` — measured from the target's centre, as a finger lands — is inside it.
        /// Used to show the pre-fix X missing a tap the fixed one accepts.
        public func contains(x: Double, y: Double) -> Bool {
            abs(x) <= width / 2 + 0.001 && abs(y) <= height / 2 + 0.001
        }
    }

    /// Grow a target to the minimum in each direction, never shrink it. What `.frame(minWidth:minHeight:)` applies.
    public static func clamped(_ target: TapTarget) -> TapTarget {
        TapTarget(width: max(target.width, minTapTarget), height: max(target.height, minTapTarget))
    }
}

/// FIND-X-BUTTON-HANG: how long the Find close path waits before it does the work that blocks.
///
/// The test asserts it is longer than two frames at 60 Hz, because that is the condition the fix depends on: the
/// `fullScreenCover` dismissal must be committed to the render server before the Nearby-Interaction invalidate and
/// the CoreMotion stop run on the main thread, or the cover stays up and the X looks dead again.
public enum FindCloseTiming {
    public static let teardownDelaySeconds: Double = 0.12
    /// One frame at 60 Hz.
    public static let frameSeconds: Double = 1.0 / 60.0
}

/// FIND-X-BUTTON-HANG: the pin-request cooldown, as arithmetic instead of a `.disabled(true)` a user cannot see
/// through.
///
/// `requestPinButton` disables itself for 10 s after a successful request. Before this, the only cue was the label
/// changing on the same 0.5 s `TimelineView` tick the whole Find screen redraws on, so a tap inside the window was
/// indistinguishable from a broken button — the second half of "some buttons do not work sometimes".
public enum FindPinCooldown {
    /// How long the pin button stays disabled after a successful request.
    public static let seconds: Double = 10

    /// Seconds left before the button works again; 0 when it is ready.
    public static func remaining(lastRequestedAt: Date?, now: Date) -> Double {
        guard let lastRequestedAt else { return 0 }
        return max(0, seconds - now.timeIntervalSince(lastRequestedAt))
    }

    /// Ready to send right now. Deliberately `<= 0` rather than `< seconds`: the screen redraws every 0.5 s, so the
    /// button must already be live on the tick that crosses the boundary instead of one tick later.
    public static func isEnabled(lastRequestedAt: Date?, now: Date) -> Bool {
        remaining(lastRequestedAt: lastRequestedAt, now: now) <= 0
    }

    /// The disabled label: never a bare "Location requested" that could mean sent-or-ignored. Whole seconds,
    /// rounded up, so the countdown never reads 0 s while the tap is still swallowed.
    ///
    /// `readyLabel` is passed in rather than read from `PinWording`, so this file stays Foundation-only and the
    /// caller keeps owning the copy.
    public static func label(remaining: Double, readyLabel: String) -> String {
        guard remaining > 0 else { return readyLabel }
        let shown = Int(remaining.rounded(.up))
        return "Location requested · \(shown)s"
    }
}
