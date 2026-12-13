import SwiftUI

/// FIND-COMPASS-WRAP-UI (task `cf58ecdf`): rotate to an angle the way a compass physically would — by the
/// SHORTER arc — so crossing north moves 2° instead of spinning 358°.
///
/// # Why a modifier and not `.rotationEffect(.degrees(angle))`
///
/// `.rotationEffect(.degrees(x))` with `.animation(_, value: x)` animates the *number* `x`, and every angle in
/// this app arrives wrapped into `[0, 360)`. A heading crossing north hands the animation `1 - 359 = -358`, so
/// the needle takes the long way round in 0.3 s on a phone that has not moved. `ShortestArc`
/// (`ios/LinkUp/Signal/ShortestArc.swift`) turns the wrapped stream into a continuous one — `359 -> 1` becomes
/// `+2` — and this modifier is the only place that continuous value reaches SwiftUI.
///
/// # Three properties this keeps, all of them load-bearing
///
/// 1. **The first angle jumps, it does not animate in.** `.onAppear` seeds the state with the current target, so
///    opening Find does not send the needle spinning from `0°` to wherever the friend is.
/// 2. **A dropped sample holds the needle.** `ShortestArc.advance` returns the previous value for a non-finite
///    target, so a stale compass freezes the needle instead of snapping it to north.
/// 3. **The value is allowed past 360.** That is the whole trick: `+361°` and `+1°` are the same needle position,
///    and only the un-wrapped one animates by 2°.
///
/// The `value:` on `.animation` is the continuous angle, never the raw one — animating the raw one is the bug.
///
/// NOT verifiable on Linux: SwiftUI does not exist there, so this file is `swiftc -parse`d only
/// (`tools/ios/find_compass_shortest_arc_tests.sh`). The arithmetic underneath it is covered by
/// `ShortestArcTests`.
public struct ShortestArcRotation: ViewModifier {
    /// The angle to end up pointing at, in any wrapping (it is reduced with `ShortestArc.normalize180`).
    private let targetDegrees: Double
    private let animation: Animation
    /// The continuous angle handed to SwiftUI. `nil` until the first frame, so the first angle cannot animate.
    @State private var continuousDegrees: Double?

    public init(targetDegrees: Double, animation: Animation = .easeOut(duration: 0.3)) {
        self.targetDegrees = targetDegrees
        self.animation = animation
    }

    /// What actually reaches the renderer. Before the first `onAppear`/`onChange` this is the raw target, which
    /// is exactly right: one frame, no interpolation.
    private var renderedDegrees: Double {
        continuousDegrees ?? targetDegrees
    }

    public func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(renderedDegrees))
            .animation(animation, value: renderedDegrees)
            .onAppear {
                // Seed, do not animate: the first angle is a position, not a movement.
                if continuousDegrees == nil { continuousDegrees = targetDegrees }
            }
            .onChange(of: targetDegrees) { next in
                continuousDegrees = ShortestArc.advance(continuousDegrees ?? next, toward: next)
            }
    }
}

extension View {
    /// Rotate by the shorter arc (FIND-COMPASS-WRAP-UI). Use this instead of `.rotationEffect(.degrees(_:))` for
    /// anything driven by a heading or a bearing — a wrapped angle must never reach the renderer directly.
    public func shortestArcRotation(
        _ targetDegrees: Double,
        animation: Animation = .easeOut(duration: 0.3)
    ) -> some View {
        modifier(ShortestArcRotation(targetDegrees: targetDegrees, animation: animation))
    }
}
