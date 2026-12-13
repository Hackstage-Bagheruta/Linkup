# LinkUp Design Tokens (REDESIGN-1)

This file is the **single source of truth** for LinkUp's visual design on iOS and Android.
iOS implements it in `ios/LinkUp/Theme.swift` (`LUColor`, `LUFont`, `LUSpacing`, `LURadius`,
`.glassCard()`, `.pillButton(primary:)`). Android should mirror the **Compose name** column
exactly (e.g. an `object LUColor { val Accent = Color(0xFF00FF00) … }` in `ui/theme/`).
If a value changes, change it here first, then in both platforms.

Direction: black festival-night canvas, one neon-green accent, heavy condensed uppercase
display type, glass cards, pill buttons. The app is and stays named **LinkUp**.

## 0. Rules

1. **No assets from third-party sites.** Don't copy, trace or download any logo, photo, illustration,
   copy text or font file from another website, festival or brand. The look was *inspired by*
   a festival website. Every asset is ours or comes from the platform (SF Symbols / Material Symbols,
   system fonts).
2. **Balanced palette on every screen (REDESIGN-3, replaces REDESIGN-2's per-tab colours).** No screen or
   tab is "the green one" or "the pink one": every screen mixes the same accents in small doses.
   - **60-30-10 per screen:** black/surfaces ~85–90%, green ~7–10%, pink ~2–4%, coral only when something
     is urgent. Same on Radar, Conversations, Chat, Stages, Announcements, QR and onboarding.
     `tools/color_coverage.py <screenshots>` estimates the mix and flags a screen with no pink, no green,
     or pink above half of the accent pixels.
   - **Green `accent` (#00FF00) = structure, primary action, live/now:** CTA buttons, active pill, the
     tab bar's single active colour (green pill + black icon/label on every tab), "LIVE"/"NOW", the
     highlighted heading word on ALL screens, radar sweep and rings, crowd 0–1.
   - **Pink `violet` (#E24CF8) = people & special, small doses on ALL screens:** friend avatar ring/initials,
     unread badge, "Delivered" ✓✓, paired/friend blips and "Me" on the radar, QR corner brackets, optionally
     one pink word in a sub-heading, and at most ONE featured card per screen with a 7% pink tint
     (`.luFeatured()`, e.g. the next stage or the newest announcement). Never a primary button, a whole
     bubble or a whole screen.
   - **Coral `alert` (#FF6A60) = urgency only:** unread-announcements megaphone/NEW badge, queue ≥ 15 min,
     crowd "Packed", BLE off/unsupported, errors, "Not delivered".
   - **Chat:** own bubble = `surface2` + 1pt hairline (green or pink, iOS uses green so pink stays on the
     avatar and ✓✓); incoming = `surface1`.
   - **Glow:** at most one subtle glow per screen (≤ 8%, `.luGlow()`), pink or green by context.
   Don't add blue, yellow or orange. **Exception (CROWD-COLORS):** the data scale `crowd0..4` (§1c) may use
   yellow, orange and red, only for crowd meters and queue times, never for buttons or brand.
3. **Always force dark.** The UI is dark-only (`.preferredColorScheme(.dark)` on iOS, a dark-only
   `MaterialTheme` colour scheme on Android).
4. **Text on accent is black.** Never put white text on `accent` (1.37:1 contrast, fails).
5. **System fonts only** for now (iOS SF with `compressed`/`condensed` width, Android Roboto Flex
   or the default sans with `FontWeight.Black` + negative letter spacing). Bundling an OFL display
   font (e.g. *Anton*, SIL Open Font License) is a possible later step. It needs explicit approval
   and a licence review before any font file goes into the repo.

## 1. Colour tokens

| Token | Hex | Alpha | iOS (`LUColor.`) | Android Compose name | Usage |
|---|---|---:|---|---|---|
| `bg` | `#000000` | 100% | `background` | `LUColor.Background` = `Color(0xFF000000)` | Every screen canvas, radar scope fill |
| `surface0` | `#0C0D0C` | 100% | `surface0` | `LUColor.Surface0` = `Color(0xFF0C0D0C)` | Tab bar / nav bar (pre-iOS 26), ticker strip |
| `surface1` | `#161816` | 100% | `surface1` | `LUColor.Surface1` = `Color(0xFF161816)` | Solid cards, text fields, sheet surfaces |
| `surface2` | `#191B19` | 100% | `surface2` | `LUColor.Surface2` = `Color(0xFF191B19)` | Pressed / nested surfaces |
| `glassFill` | `#FFFFFF` | 5% | `glassFill` | `LUColor.GlassFill` = `Color(0x0DFFFFFF)` | Glass card + secondary pill fill (≈ `#0D0D0D` over black) |
| `glassStroke` | `#FFFFFF` | 9% | `glassStroke` | `LUColor.GlassStroke` = `Color(0x17FFFFFF)` | 1 pt/dp glass card border, inactive meter segments |
| `textPrimary` | `#FFFFFF` | 100% | `textPrimary` | `LUColor.TextPrimary` = `Color(0xFFFFFFFF)` | Titles, body |
| `textSecondary` | `#FFFFFF` | 66% | `textSecondary` | `LUColor.TextSecondary` = `Color(0xA8FFFFFF)` | Subtitles, captions, timestamps, hop traces |
| `textTertiary` | `#FFFFFF` | 46% | `textTertiary` | `LUColor.TextTertiary` = `Color(0x75FFFFFF)` | Helper hints, inactive tab, radar ring labels |
| `accent` | `#00FF00` | 100% | `accent` | `LUColor.Accent` = `Color(0xFF00FF00)` | Primary pill buttons, active tab, highlighted heading word, ▼ separators, crowd meter fill, radar rings/blips, paired/verified chips |
| `onAccent` | `#000000` | 100% | `onAccent` | `LUColor.OnAccent` = `Color(0xFF000000)` | Text/icons on `accent` (and on `alert` toasts) |
| `accentSoft` | `#00FF00` | 16% | `accentSoft` | `LUColor.AccentSoft` = `Color(0x2900FF00)` | Chip background behind accent text |
| `alert` | `#FF6A60` | 100% | `alert` | `LUColor.Alert` = `Color(0xFFFF6A60)` | Errors, urgent queue, packed crowd, BLE off, organizer-alert rail |
| `alertSoft` | `#FF6A60` | 16% | `alertSoft` | `LUColor.AlertSoft` = `Color(0x29FF6A60)` | Chip background behind coral text |

### 1b. Pink secondary accent (REDESIGN-2 tokens, REDESIGN-3 usage)

| Token | Hex | Alpha | iOS (`LUColor.`) | Android Compose name | Usage |
|---|---|---:|---|---|---|
| `violet` | `#E24CF8` | 100% | `violet` | `LUColor.Violet` = `Color(0xFFE24CF8)` | Small doses on every screen (rule 2): friend avatar initial/ring, unread badge, Delivered ✓✓, radar friend blips and "Me", QR corner brackets, featured-card hairline |
| `violetSoft` | `#E24CF8` | 16% | `violetSoft` | `LUColor.VioletSoft` = `Color(0x29E24CF8)` | Avatar / pink chip background behind pink text |
| `violetGlow` | `#DF0BF6` | 7% / ≤8% | `violetGlow` | `LUColor.VioletGlow` = `Color(0x12DF0BF6)` (7%) | Featured-card tint (7%) and the one decorative glow per screen (≤ 8%) |

Contrast (WCAG): black on violet 6.6:1 ✅ · violet on black 6.6:1 ✅ · violet on surface1 5.6:1 ✅ ·
**white on violet 3.2:1 ❌ for body text** → text on a solid violet fill is black (`onAccent`).
Gradient accent (decorative only, e.g. the radar link line, header underline): green → violet.

### 1c. CROWD-COLORS data scale

Crowd meter (organizer level 0–4) and queue times. All lit meter segments take the colour of the
**current** level; unlit = `glassStroke`. The level word may use the colour; the rest of the label stays
`textSecondary`. iOS: `CrowdScale` (shared with the widget) and `LUColor.crowd0..4`.

| Token | Hex | Level / queue | Word | Android Compose name |
|---|---|---|---|---|
| `crowd0` | `#00FF00` | level 0 · queue < 5 min | Quiet | `LUColor.Crowd0` = `Color(0xFF00FF00)` |
| `crowd1` | `#00FF00` | level 1 | Easy | `LUColor.Crowd1` = `Color(0xFF00FF00)` |
| `crowd2` | `#FFE14D` | level 2 · queue 5–14 min | Busy | `LUColor.Crowd2` = `Color(0xFFFFE14D)` |
| `crowd3` | `#FF9F1C` | level 3 · queue 15–29 min | Crowded | `LUColor.Crowd3` = `Color(0xFFFF9F1C)` |
| `crowd4` | `#FF3B30` | level 4 · queue ≥ 30 min | Packed | `LUColor.Crowd4` = `Color(0xFFFF3B30)` |

Queue chips use the colour as text on the same colour at 16% (`chip` style).

Alpha → ARGB byte: 5% = `0x0D`, 9% = `0x17`, 16% = `0x29`, 46% = `0x75`, 66% = `0xA8`.

### 1d. FIND-WARMTH level scale

Find screen (FIND-WARMTH): the friend's distance level, red → blue. Same five steps on both
platforms — iOS resolves them as semantic system colours (`ios/LinkUp/Views/FindFriendView.swift`,
`levelColor`), Android pins the matching ARGB in `ui/theme/LinkUpTheme.kt` (`warmth0..4`).
Data scale only: never for buttons or brand. `ui/WarmthUi.kt` maps level → token and names no hex.

| Token | Hex | System colour | Level | Word |
|---|---|---|---|---|
| `warmth0` | `#FF453A` | red | `VERY_HOT` | Very hot |
| `warmth1` | `#FF9F0A` | orange | `HOT` | Hot |
| `warmth2` | `#FFD60A` | yellow | `WARM` | Warm |
| `warmth3` | `#30B0C7` | teal | `COOL` | Cool |
| `warmth4` | `#0A84FF` | blue | `COLD` | Cold |

No estimate at all is **not** Cold: the level is `null` and the caller keeps `textSecondary`.

## 2. Type scale

Display and headings are **UPPERCASE, heavy and condensed, with tight tracking**. Body copy uses the regular
system font. Every role maps to a Dynamic Type text style on iOS and to `sp` on Android, so it scales
with the user's font size. Don't use fixed point sizes for text.

| Role | iOS (`LUFont.`) | iOS text style + weight + width | Android `sp` + weight | Case | Usage |
|---|---|---|---|---|---|
| Display | `display` | `.largeTitle` · `.black` · `.compressed` (nav large title: 34 pt `UIFontMetrics(.largeTitle)`) | 34 sp · `Black` (900) · letterSpacing −0.5 sp | UPPER | Screen titles (`RADAR`, `STAGES & ALERTS`) |
| Heading | `heading` | `.title2` · `.black` · `.compressed` | 22 sp · `Black` · −0.25 sp | UPPER | Section headings with one green word (`LIVE STAGES`) |
| Card title | `cardTitle` | `.title3` · `.heavy` · `.condensed` | 20 sp · `ExtraBold` (800) | UPPER | Stage names, sheet card titles |
| Label / ticker | `label` | `.subheadline` · `.heavy` · `.condensed` | 15 sp · `ExtraBold` | UPPER | UP NEXT ticker items |
| Button | `button` | `.subheadline` · `.heavy` · `.condensed` | 15 sp · `ExtraBold` | UPPER | Pill button labels |
| Chip | `chip` | `.caption` · `.bold` · `.condensed` | 12 sp · `Bold` | UPPER | Status chips (`BLE ACTIVE`, `~N NEARBY`, `VERIFIED`) |
| Inline nav title | (UIKit appearance) | `.headline` · `.heavy` · `.condensed` | 17 sp · `ExtraBold` | as given | Sheet titles |
| Body | `body` | `.body` · regular | 17 sp · `Normal` | Sentence | Alert text, descriptions |
| Secondary | `secondary` | `.subheadline` | 15 sp · `Normal` | Sentence | `Now <act>`, empty-state copy |
| Caption | `caption` | `.caption` | 12 sp · `Normal` | Sentence | Helpers, footers |
| Mono | `mono` | `.caption2.monospaced()` | 11 sp · `FontFamily.Monospace` | as given | Hop traces, IDs, URIs |

## 3. Shape and spacing

| Token | Value | iOS | Android |
|---|---:|---|---|
| `radius.card` | 22 | `LURadius.card` (`.continuous`) | `RoundedCornerShape(22.dp)` |
| `radius.inner` | 14 | `LURadius.inner` | `RoundedCornerShape(14.dp)` (text fields, inner tiles) |
| `radius.pill` | full | `Capsule()` | `CircleShape` / `RoundedCornerShape(50)` |
| `space.xs` | 4 | `LUSpacing.xs` | `4.dp` |
| `space.s` | 8 | `LUSpacing.s` | `8.dp` |
| `space.m` | 16 | `LUSpacing.m` (card padding, screen margin) | `16.dp` |
| `space.l` | 24 | `LUSpacing.l` (between sections) | `24.dp` |
| Glass card | fill `glassFill` + 1 pt `glassStroke` border, radius 22, padding 16 | `.glassCard()` | `Modifier.background(GlassFill, shape).border(1.dp, GlassStroke, shape)` |
| Primary pill | `accent` fill, `onAccent` label, 18 × 10 padding (compact 12 × 6) | `.pillButton(primary: true)` | `Button(colors = ButtonDefaults.buttonColors(Accent, OnAccent), shape = CircleShape)` |
| Secondary pill | `glassFill` + `glassStroke` border, white label | `.pillButton(primary: false)` | `OutlinedButton(border = BorderStroke(1.dp, GlassStroke))` |
| Crowd meter | 4 capsule segments, 18 × 8, gap 4. Filled = `crowd<level>` (§1c), empty = `glassStroke` | `StageCardView.crowdMeter` | same |

## 4. Motion

| Rule | Value |
|---|---|
| UP NEXT ticker (Stages tab) | Infinite horizontal marquee at **36 pt/s**, linear. Items are `STAGE · ACT` (plus `STAGE NEXT · ACT` when a `next` act exists), separated by a green `▼`. Copy comes from the live stage records, which are seeded from `fixtures/widget-seed.json`. The bundled seed is the fallback. Edges fade over 4% / 8% of the width. |
| Reduce Motion | When `accessibilityReduceMotion` (iOS) or `Settings.Global.ANIMATOR_DURATION_SCALE == 0` / `isReduceMotionEnabled` (Android) is on, the ticker is **static**: no automatic movement, but the user can scroll it by hand. VoiceOver/TalkBack reads one combined label, "Up next: …". |
| Radar heading | Keeps the existing 0.2 s ease-out rotation. Blips and the centre dot get a soft green glow (static, no pulsing). |
| Press feedback | Pills drop to 70% opacity while pressed. Disabled = 40% opacity. |
| Toasts | Existing 0.2 s slide/opacity. Success = `accent` bg + black text, error = `alert` bg + black text. |

## 5. AA contrast table

The ratios below are WCAG 2.x relative-luminance contrast ratios, computed from sRGB values by
`python3 tools/design_contrast.py`. Alpha colours are composited first. "Glass" means `glassFill` over `bg` = `#0D0D0D`.

| Foreground | Background | Ratio | AA normal (4.5) | AA large (3.0) |
|---|---|---:|:-:|:-:|
| white | `#000000` | **21.00** | pass | pass |
| white | `#161816` | **17.85** | pass | pass |
| white | glass (`#0D0D0D`) | **19.47** | pass | pass |
| white @66% | `#000000` | **8.86** | pass | pass |
| white @66% | `#161816` | **8.26** | pass | pass |
| white @66% | glass | **8.64** | pass | pass |
| white @46% | `#000000` | **4.58** | pass (just) | pass |
| white @46% | `#161816` | **4.64** | pass (just) | pass |
| white @46% | glass | **4.68** | pass (just) | pass |
| `#00FF00` | `#000000` | **15.30** | pass | pass |
| `#00FF00` | `#161816` | **13.01** | pass | pass |
| `#00FF00` | glass | **14.19** | pass | pass |
| `#00FF00` | `accentSoft` chip (16% over black) | **11.64** | pass | pass |
| black | `#00FF00` | **15.30** | pass | pass |
| `#FF6A60` | `#000000` | **7.48** | pass | pass |
| `#FF6A60` | `#161816` | **6.36** | pass | pass |
| `#FF6A60` | glass | **6.94** | pass | pass |
| black | `#FF6A60` | **7.48** | pass | pass |
| `#FF6A60` | `alertSoft` chip (16% over black) | **6.34** | pass | pass |
| `#E24CF8` | `#000000` | **6.62** | pass | pass |
| `#E24CF8` | `#161816` | **5.63** | pass | pass |
| `#E24CF8` | glass | **6.14** | pass | pass |
| `#E24CF8` | `violetSoft` chip (16% over black) | **5.71** | pass | pass |
| `#E24CF8` | `violetSoft` over `#161816` (avatar) | **4.63** | pass | pass |
| white | `surface2` own bubble (REDESIGN-3) | **17.32** | pass | pass |
| `#E24CF8` | featured card (7% `#DF0BF6` over `#161816`) | **5.40** | pass | pass |
| white | featured card (7% `#DF0BF6` over `#161816`) | **17.13** | pass | pass |
| black | `#E24CF8` (violet pill label) | **6.62** | pass | pass |
| ~~white~~ | ~~`#00FF00`~~ | 1.37 | **FAIL** | **FAIL** — never use |
| `#FFE14D` (crowd2) | `#161816` | **13.71** | pass | pass |
| `#FF9F1C` (crowd3) | `#161816` | **8.69** | pass | pass |
| `#FF3B30` (crowd4) | `#161816` | **5.03** | pass | pass |
| `#FF3B30` (crowd4) | 16% chip over black | **5.20** | pass | pass |
| ~~white~~ | ~~`#FF6A60`~~ | 2.81 | **FAIL** | **FAIL** — never use |
| ~~white~~ | ~~`#E24CF8`~~ | 3.17 | **FAIL** | large only — don't use for labels |

`textTertiary` (46%) only just passes, so don't put it on anything lighter than `surface2`.

## 6. Platform notes

- **iOS:** `LUAppearance.configure()` (called from `LinkUpApp.init`) sets the compressed/condensed
  nav-bar title fonts and the green segmented control. REDESIGN-3: one active tab style for every tab
  (`LUColor.tabActive` = `accent`, `onTabActive` = black), no per-tab tint. Before iOS 26 the opaque
  `surface0` tab bar draws a green capsule (`LUAppearance.activeTabPill()`) behind a black icon/label.
  On iOS 26 the system Liquid Glass tab bar is kept: it ignores `selectionIndicatorImage`, so the active
  item is the system glass pill with a green icon/label. Primary buttons are always green
  (`.pillButton(primary: true)`); `.luGlow()` is the one glow per screen and `.luFeatured()` the one
  pink-tinted card. Nav-bar title
  fonts are computed at launch, so a Dynamic Type change takes effect on the next launch. All SwiftUI text uses text styles and
  scales live.
- **Android:** use the *Compose name* column verbatim. Tab bar is a `NavigationBar` on `Surface0`
  with `unselectedIconColor/TextColor = TextTertiary`. REDESIGN-3 target (rule 2, same on every tab):
  `indicatorColor = Accent`, `selectedIconColor/TextColor = OnAccent` (black).

## 7. Before/after references

- Before: `docs/ui-ref/ios/*.png` (system palette, blue accent).
- After: `docs/ui-ref/ios-redesign/{radar,messages,stages,qr_my,qr_scan}.png` (iPhone 17 Pro simulator, iOS 26).
