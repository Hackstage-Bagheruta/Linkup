import SwiftUI
import UIKit

// LinkUp design tokens (REDESIGN-1).
// Single source of truth: docs/design/tokens.md — keep values here identical to that file
// and to the Android `LUColor` / `LUType` mapping listed there.
// No third-party assets: system font only (compressed/condensed widths), SF Symbols only.

// MARK: - Color tokens

enum LUColor {
    /// `bg` #000000 — every screen canvas.
    static let background = Color(lu: 0x000000)
    /// `surface0` #0C0D0C — tab bar / nav bar / lowest raised surface.
    static let surface0 = Color(lu: 0x0C0D0C)
    /// `surface1` #161816 — solid cards, sheet backgrounds.
    static let surface1 = Color(lu: 0x161816)
    /// `surface2` #191B19 — pressed / nested surfaces.
    static let surface2 = Color(lu: 0x191B19)

    /// `glassFill` white @ 5% — glass card fill.
    static let glassFill = Color.white.opacity(0.05)
    /// `glassStroke` white @ 9% — 1pt glass card border.
    static let glassStroke = Color.white.opacity(0.09)

    /// `textPrimary` white.
    static let textPrimary = Color.white
    /// `textSecondary` white @ 66%.
    static let textSecondary = Color.white.opacity(0.66)
    /// `textTertiary` white @ 46%.
    static let textTertiary = Color.white.opacity(0.46)

    /// `accent` #00FF00 — the ONE accent: primary buttons (black label), active tab,
    /// highlighted heading words, ▼ separators, crowd meter fill, paired/verified state.
    static let accent = Color(lu: 0x00FF00)
    /// `onAccent` #000000 — text/icons placed on `accent`.
    static let onAccent = Color(lu: 0x000000)
    /// `accentSoft` accent @ 16% — chip backgrounds behind accent text.
    static let accentSoft = Color(lu: 0x00FF00).opacity(0.16)

    /// `alert` #FF6A60 — coral, ONLY for alerts / urgent / errors.
    static let alert = Color(lu: 0xFF6A60)
    /// `alertSoft` coral @ 16% — chip backgrounds behind coral text.
    static let alertSoft = Color(lu: 0xFF6A60).opacity(0.16)

    // REDESIGN-3: pink secondary accent in small doses on every screen (tokens.md rule 2, §1b).
    /// `violet` (pink) #E24CF8 — people & special: friend initials/ring, radar friends, Delivered ✓✓,
    /// QR corners, unread badges. Text on it is black (6.6:1). Never a whole screen or a primary button.
    static let violet = Color(lu: 0xE24CF8)
    /// `violetSoft` pink @ 16% — chip / avatar backgrounds behind pink text.
    static let violetSoft = Color(lu: 0xE24CF8).opacity(0.16)
    /// `violetGlow` #DF0BF6 — featured-card tint (7%) and the one soft glow per screen (≤ 8%).
    static let violetGlow = Color(lu: 0xDF0BF6)

    /// REDESIGN-3: one active colour for every tab (green pill, black icon/label).
    static let tabActive = accent
    static let onTabActive = onAccent
    /// Max alpha of the single decorative glow allowed per screen.
    static let maxGlowOpacity: Double = 0.08
    /// Tint of the one "featured" card a screen may have.
    static let featuredTintOpacity: Double = 0.07

    // CROWD-COLORS: data-scale tokens `crowd0..4` (tokens.md §1c). Never for buttons or brand.
    static let crowd0 = CrowdScale.green
    static let crowd1 = CrowdScale.green
    static let crowd2 = CrowdScale.yellow
    static let crowd3 = CrowdScale.orange
    static let crowd4 = CrowdScale.red

    // UIKit mirrors for appearance proxies.
    static let uiBackground = UIColor(lu: 0x000000)
    static let uiSurface0 = UIColor(lu: 0x0C0D0C)
    static let uiAccent = UIColor(lu: 0x00FF00)
    static let uiViolet = UIColor(lu: 0xE24CF8)
    static let uiOnAccent = UIColor(lu: 0x000000)
    static let uiTextTertiary = UIColor.white.withAlphaComponent(0.46)
}

extension Color {
    init(lu hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

extension UIColor {
    convenience init(lu hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

// MARK: - Type tokens (Dynamic Type text styles; system font only)

enum LUFont {
    /// Display / screen headings: UPPERCASE (apply `.textCase(.uppercase)`), compressed, black.
    static let display = Font.system(.largeTitle, design: .default, weight: .black).width(.compressed)
    /// Section headings: UPPERCASE, compressed, black.
    static let heading = Font.system(.title2, design: .default, weight: .black).width(.compressed)
    /// Card titles (stage names): UPPERCASE, condensed, heavy.
    static let cardTitle = Font.system(.title3, design: .default, weight: .heavy).width(.condensed)
    /// Ticker / labels / chips: UPPERCASE, condensed, heavy.
    static let label = Font.system(.subheadline, design: .default, weight: .heavy).width(.condensed)
    /// Pill button labels: UPPERCASE, condensed, heavy.
    static let button = Font.system(.subheadline, design: .default, weight: .heavy).width(.condensed)
    /// Small chips (badges): UPPERCASE, condensed, bold.
    static let chip = Font.system(.caption, design: .default, weight: .bold).width(.condensed)
    /// Body copy: regular system font.
    static let body = Font.body
    static let bodyEmphasis = Font.body.weight(.semibold)
    static let secondary = Font.subheadline
    static let caption = Font.caption
    static let mono = Font.caption2.monospaced()
}

// MARK: - Spacing & radii

enum LUSpacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 16
    static let l: CGFloat = 24
}

enum LURadius {
    static let card: CGFloat = 22
    static let inner: CGFloat = 14
}

// MARK: - Modifiers

private struct GlassCardModifier: ViewModifier {
    var padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(LUColor.glassFill, in: RoundedRectangle(cornerRadius: LURadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LURadius.card, style: .continuous)
                    .strokeBorder(LUColor.glassStroke, lineWidth: 1)
            )
    }
}

struct LUPillButtonStyle: ButtonStyle {
    var primary: Bool
    var compact: Bool = false
    /// Fill of a primary pill: `accent` (default) or `violet` on people screens. The label is always black.
    var fill: Color = LUColor.accent

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, primary: primary, compact: compact, fill: fill)
    }

    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let primary: Bool
        let compact: Bool
        let fill: Color
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(LUFont.button)
                .textCase(.uppercase)
                .lineLimit(1)
                .padding(.horizontal, compact ? 12 : 18)
                .padding(.vertical, compact ? 6 : 10)
                .foregroundStyle(primary ? LUColor.onAccent : LUColor.textPrimary)
                .background(Capsule().fill(primary ? fill : LUColor.glassFill))
                .overlay(Capsule().strokeBorder(primary ? Color.clear : LUColor.glassStroke, lineWidth: 1))
                .contentShape(Capsule())
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
        }
    }
}

/// Small capsule status chip (BLE state, HLL count, "Verified"...).
private struct ChipModifier: ViewModifier {
    var tint: Color
    var fill: Color

    func body(content: Content) -> some View {
        content
            .font(LUFont.chip)
            .textCase(.uppercase)
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(fill, in: Capsule())
    }
}

extension View {
    /// Glass card: white @5% fill + white @9% 1pt border, radius 22.
    func glassCard(padding: CGFloat = LUSpacing.m) -> some View {
        modifier(GlassCardModifier(padding: padding))
    }

    /// Capsule button. `primary`: accent fill + black label. Otherwise glass pill + white label.
    func pillButton(primary: Bool, compact: Bool = false) -> some View {
        buttonStyle(LUPillButtonStyle(primary: primary, compact: compact))
    }

    /// REDESIGN-3: the ONE soft radial glow a screen may have (≤ 8%), pink or green by context.
    func luGlow(_ color: Color = LUColor.violetGlow) -> some View {
        background(alignment: .top) {
            RadialGradient(
                colors: [color.opacity(LUColor.maxGlowOpacity), color.opacity(0)],
                center: .top,
                startRadius: 0,
                endRadius: 360
            )
            .frame(height: 420)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// REDESIGN-3: the one "featured" card per screen: 7% pink tint + pink hairline on top of `glassCard`.
    func luFeatured(cornerRadius: CGFloat = LURadius.card) -> some View {
        background(
            LUColor.violetGlow.opacity(LUColor.featuredTintOpacity),
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(LUColor.violet.opacity(0.35), lineWidth: 1)
        )
    }

    func luChip(tint: Color = LUColor.textPrimary, fill: Color = LUColor.glassFill) -> some View {
        modifier(ChipModifier(tint: tint, fill: fill))
    }

    /// Black canvas + hidden list/form backgrounds for a screen or sheet.
    func luScreenBackground() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(LUColor.background.ignoresSafeArea())
    }

    /// Chrome for sheets whose content lives in files owned by other branches
    /// (e.g. `QRPairingSheet`): black canvas, accent tint, forced dark.
    func luSheetChrome() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(LUColor.background.ignoresSafeArea())
            .tint(LUColor.accent)
            .preferredColorScheme(.dark)
    }
}

// MARK: - Heading with highlighted word

/// UPPERCASE compressed heading where `highlight` is rendered in the accent colour
/// (or `violet` on people screens, `alert` for announcements — REDESIGN-2).
struct LUHeading: View {
    let lead: String
    let highlight: String
    var trail: String = ""
    var font: Font = LUFont.heading
    var highlightColor: Color = LUColor.accent

    var body: some View {
        (Text(lead.isEmpty ? "" : lead + " ").foregroundColor(LUColor.textPrimary)
            + Text(highlight).foregroundColor(highlightColor)
            + Text(trail.isEmpty ? "" : " " + trail).foregroundColor(LUColor.textPrimary))
            .font(font)
            .textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - UIKit appearance (nav bar, tab bar, segmented control)

enum LUAppearance {
    static func configure() {
        let largeTitle = UIFontMetrics(forTextStyle: .largeTitle)
            .scaledFont(for: UIFont.systemFont(ofSize: 34, weight: .black, width: .compressed))
        let inlineTitle = UIFontMetrics(forTextStyle: .headline)
            .scaledFont(for: UIFont.systemFont(ofSize: 17, weight: .heavy, width: .condensed))

        // Title fonts only: keep the system bar material (Liquid Glass on iOS 26) and its scroll-edge behaviour.
        let navBar = UINavigationBar.appearance()
        navBar.largeTitleTextAttributes = [.foregroundColor: UIColor.white, .font: largeTitle]
        navBar.titleTextAttributes = [.foregroundColor: UIColor.white, .font: inlineTitle]
        UINavigationBar.appearance().tintColor = LUColor.uiAccent

        if #unavailable(iOS 26) {
            // Pre-Liquid-Glass tab bar: near-black surface, ONE active style for every tab (REDESIGN-3):
            // green pill behind a black icon/label.
            let tab = UITabBarAppearance()
            tab.configureWithOpaqueBackground()
            tab.backgroundColor = LUColor.uiSurface0
            tab.selectionIndicatorImage = Self.activeTabPill()
            for item in [tab.stackedLayoutAppearance, tab.inlineLayoutAppearance, tab.compactInlineLayoutAppearance] {
                item.normal.iconColor = LUColor.uiTextTertiary
                item.normal.titleTextAttributes = [.foregroundColor: LUColor.uiTextTertiary]
                item.selected.iconColor = LUColor.uiOnAccent
                item.selected.titleTextAttributes = [.foregroundColor: LUColor.uiOnAccent]
            }
            UITabBar.appearance().standardAppearance = tab
            UITabBar.appearance().scrollEdgeAppearance = tab
        }
        // iOS 26 keeps the system Liquid Glass bar: it ignores `selectionIndicatorImage`, so the active item is the
        // system glass pill with a green icon/label — still ONE active colour for every tab.
        UITabBar.appearance().tintColor = LUColor.uiAccent
        UITabBar.appearance().unselectedItemTintColor = LUColor.uiTextTertiary

        let seg = UISegmentedControl.appearance()
        seg.selectedSegmentTintColor = LUColor.uiAccent
        seg.setTitleTextAttributes([.foregroundColor: UIColor.black, .font: inlineTitle], for: .selected)
        seg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
    }

    /// Green capsule used as the pre-iOS 26 tab selection indicator (stretchable).
    static func activeTabPill(size: CGSize = CGSize(width: 64, height: 44)) -> UIImage {
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            LUColor.uiAccent.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4), cornerRadius: (size.height - 8) / 2).fill()
        }
        let cap = size.height / 2
        return image.resizableImage(withCapInsets: UIEdgeInsets(top: cap, left: cap, bottom: cap, right: cap))
    }
}

// MARK: - QR corner frame (REDESIGN-3: pink corners, not a full pink frame)

/// Four L-shaped corner brackets around a QR code / scanner reticle.
struct LUCornerBrackets: Shape {
    var length: CGFloat = 28
    var radius: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let l = min(length, rect.width / 2, rect.height / 2)
        let r = min(radius, l)
        // Top-left
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))
        // Top-right
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))
        // Bottom-right
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - l))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        // Bottom-left
        p.move(to: CGPoint(x: rect.minX + l, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        return p
    }
}
