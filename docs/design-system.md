# Design system

The contract for colour, type, spacing, shape and motion in the app. It exists so a change to one value
is a one-line edit instead of a search for every place that value was retyped. The workflow is in
[`development.md`](development.md); open design work is in [`roadmap.md`](roadmap.md).

---

## 0. Where things live

| What | Where |
|---|---|
| Primitives, semantic colours, type, spacing, radius, motion, elevation, device classes | `TaptionEncoder/Shared/DesignSystem/TaptionDesignSystem.swift` |
| Card container | `TaptionEncoder/Shared/UI/ProgressCard.swift` |
| Primary button | `TaptionEncoder/Shared/UI/PrimaryActionButton.swift` |
| Status banner | `TaptionEncoder/Shared/UI/StatusBanner.swift` |
| Layout scale factors | `TaptionEncoder/Features/Home/HomeLayoutMetrics.swift` |

Two layers, and the rule is one-directional:

```
TaptionColor (primitives)  →  TaptionTheme (semantic)  →  views
        never referenced directly            never a raw hex
```

A view names a **role** (`TaptionTheme.border`), never a **value** (`#2F4650`). That is what makes a
palette change safe.

---

## 1. Device matrix

One binary serves four shapes. The foldable changes class while running, so the class comes from
geometry, not `UIUserInterfaceIdiom` (an unfolded Duo still reports `.phone`).

| Class | Device | Points | Short side | Scale | Layout |
|---|---|---|---|---|---|
| `phone` | iPhone 18 Pro Max | 440 × 956 | 440 | 3× | compact |
| `phone` | iPhone 18 Pro | 402 × 874 | 402 | 3× | compact |
| `foldableOuter` | iPhone Duo, folded | 466 × 678 | 466 | 3× | compact, scaled to 0.74 |
| `foldableInner` | iPhone Duo, unfolded | 626 × 890 | 626 | 3× | wide (the iPad arrangement) |
| `pad` | iPad mini | 744 × 1133 | 744 | 2× | wide |

Sources: Apple's iPhone Duo specifications (inner 1878 × 2670 px @ 430 ppi, outer 1398 × 2034 px @ 460
ppi) divided by the 3× scale.

**The wide-layout threshold is 600 pt** (`HomeLayoutMetrics.wideLayoutMinimumShortSide`). It sits in
the gap between 466 and 626, so the folded Duo keeps the phone layout, the unfolded Duo cannot miss the
wide layout, and no iPhone reaches it (landscape short side tops out at 440). Rotation follows the same
predicate (`AppOrientationController.homeOrientations`); the folded Duo stays portrait-only.

**The window decides, not the device.** An iPad or Mac window that is narrower than 600 pt on its short
side (Split View third or portrait half, Slide Over, a small Mac window) gets the phone layout, and a
wider one the wide layout. An iPad turns every way, whatever its window: a scene that resizes cannot be
locked. `ResizableWindowRenderTests` renders Home at these sizes.

**On the outer display the layout is scaled to fit, not stretched.** The panel is 466 × 678 pt; the
layout keeps the phone content column (capped at 430 pt) and shrinks type to the shorter height:
`heightScale = 678 / 844 = 0.803` → `contentScale 0.739` (floor 0.72), `canvasWidth = min(466, 430)`,
about 18 pt gutters. A 466 pt column would reflow every row for a screen used for glances.

---

## 2. Principles

1. **Dark by construction.** The palette is a single teal-slate ramp; light mode is out of scope. The app
   is a video tool and the dark surface keeps attention on the footage.
2. **Role names, never appearance names.** `elevatedSurface`, not `darkBlue2`.
3. **One radius.** 8 pt is the default (about 75 uses); a second radius has to justify itself.
4. **Type scales, it does not truncate.** Dense layouts drop one Dynamic Type step
   (`TaptionType.header(compact:)`) instead of clipping.
5. **Contrast is measured, not eyeballed.** Every text/background pair below has a computed WCAG ratio.
6. **The interface stays out of the footage's way.** Mood, weights, radii and the flat card follow the
   Runway reference in the root `DESIGN.md` (borrowed, not copied; Apple HIG and this palette win).
   Titles top out at semibold, containers use 4 / 8 / 16 pt radii, and cards carry no shadow.
7. **Unlimited changes the hue, not the roles.** Owners get a gold-and-black ramp behind the same role
   names, so no view ever branches on it.

---

## 3. Colour

### 3.1 Primitives

Raw values. Only `TaptionDesignSystem.swift` may reference these.

| Token | Hex | Note |
|---|---|---|
| `ink1000` | `#0B1B21` | darkest, text on accent |
| `ink900` | `#0F191E` | app background |
| `ink800` | `#182931` | card surface |
| `ink700` | `#1D333D` | raised surface |
| `ink600` | `#203E48` | selected row |
| `ink500` | `#2F4650` | hairline border |
| `ink400` | `#526E7A` | strong border, inactive glyph |
| `ink300` | `#78909B` | disabled text |
| `ink200` | `#9AAFBA` | secondary text |
| `ink100` | `#E8F3F7` | primary text |
| `focus500` | `#628391` | interactive edge (3.70:1 on `surface`) |
| `cyan500` | `#6DD0E5` | accent |
| `coral500` | `#EBA58B` | warning / destructive |
| `mint500` | `#91CBB6` | success |
| `amber500` | `#E5C184` | reward / stars |

**Unlimited (gold) ramp**, selected by `TaptionTheme.isPro` (`LifetimeUnlock.isActive`, read on every
access): `noir1000 #050505`, `noir900 #0B0A08`, `noir800 #16130E`, `noir700 #1F1A12`, `noir600 #2B2418`,
`noir500 #3D3322`, `noir400 #5E4E30`, `noir300 #8C7E66`, `noir200 #C2B59A`, `noir100 #F6EFDF`, plus
`goldFocus500 #9A7B3F` (clears 3:1 on `noir800`), `gold500 #E2B54E` (accent) and `gold300 #F4D27A` (reward).
The Pro contrast ratios have not been measured; do it before changing them.

### 3.2 Semantic

| Token | Primitive | Used for |
|---|---|---|
| `appBackground` | `ink900` | window background |
| `surface` | `ink800` | cards, panels |
| `elevatedSurface` | `ink700` | controls inside a card, sheets |
| `selectedSurface` | `ink600` | selected queue row |
| `border` | `ink500` | decorative card hairline |
| `strongBorder` | `ink400` | dividers that must be seen, disabled glyphs |
| `focusBorder` | `focus500` | enabled controls, tappable rows and tiles, focus rings |
| `primaryText` | `ink100` | body, titles |
| `mutedText` | `ink200` | secondary labels, metadata |
| `disabledText` | `ink300` | **disabled controls only** |
| `accent` | `cyan500` | primary action, selection, progress |
| `accentButtonText` | `ink1000` | label on an accent fill |
| `coral` | `coral500` | failure, destructive |
| `success` | `mint500` | completion |
| `reward` | `amber500` | star balance |

### 3.3 Measured contrast (default ramp)

WCAG 2.1 ratios from the sRGB values above.

| Foreground | on `appBackground` | on `surface` | on `elevatedSurface` | Verdict |
|---|---|---|---|---|
| `primaryText` | 15.78 | 13.28 | 11.67 | AAA |
| `mutedText` | 7.82 | 6.58 | 5.78 | AAA on bg, AA elsewhere |
| `disabledText` | 5.31 | 4.47 | 3.93 | disabled controls only (§3.4) |
| `accent` | 10.02 | 8.43 | 7.41 | AAA |
| `coral` | 8.73 | 7.35 | 6.46 | AAA |
| `success` | 9.70 | 8.16 | 7.17 | AAA |
| `reward` | 10.43 | 8.78 | 7.72 | AAA |
| `accentButtonText` on `accent` | | 9.89 | | AAA |

| Non-text pair | Ratio | Requirement |
|---|---|---|
| `focusBorder` on `surface` | 3.70 | 3.0, met |
| `border` on `surface` | 1.51 | decoration only |
| `strongBorder` on `surface` | 2.76 | |
| `surface` on `appBackground` | 1.19 | |

### 3.4 Rules these numbers impose

- **Control boundaries use `focusBorder`, not `border`.** A card edge reaches only 1.19:1 of fill plus a
  1.51:1 hairline, short of the 3:1 WCAG 1.4.11 asks of a control boundary. Anything interactive
  (enabled buttons, tappable file rows and folder tiles, menu items, the cancel control, the star badge)
  draws `focusBorder`; decorative containers keep the hairline. `#628391` is the smallest step that
  clears 3:1 on every surface.
- **`disabledText` is 3.93:1 on `elevatedSurface`**, under the 4.5:1 for body text. WCAG exempts disabled
  controls, but it is close enough that the token must never be reused for live text. Every call site
  gates on a disabled or interactable flag; keep it that way.
- **No ad-hoc white.** Enabled labels use `primaryText`, not `Color.white.opacity(0.86…0.96)`: the ad-hoc
  value will not follow a palette change and does not take part in Increase Contrast. Opacities below
  0.86 (secondary labels, hairlines) and the white ad placeholder card are deliberate exceptions.
- **Guard tests count strokes, not mentions.** `testFocusBorderIsTheAccessibleEdgeForInteractiveControls`
  holds a file whose edges are all interactive to zero decorative strokes and pins an explicit count for
  each container allowed to keep the hairline. A test that only asked whether a file *mentioned*
  `focusBorder` once passed while wrong strokes remained; do not weaken it. Changing a count means
  deciding whether the edge you touched is tappable. `testNearWhiteLabelsUseTheTextToken` and
  `testDesignSystemPaletteIsNotReferencedOutsideItsFile` cover the other two rules.

---

## 4. Typography

Dynamic Type styles, never fixed sizes; the app must survive a text-size change.

| Token | Style | Used for |
|---|---|---|
| `screenTitle` | `.title2.semibold` | screen titles |
| `sectionTitle` | `.title3.semibold` | section headers |
| `rowTitle` | `.body.semibold` | file names, row leads |
| `body` | `.body` | body copy |
| `secondary` | `.subheadline` | metadata, helper text |
| `caption` | `.caption` | badges, timestamps |
| `button` / `compactButton` | `.body.semibold` / `.caption.semibold` | controls |
| `numeric` / `numericCaption` | body + `monospacedDigit` | progress, sizes, durations |
| `header(compact:)` | `.title3` / `.subheadline` | home header, shrinks on dense layouts |

**Numbers always use `monospacedDigit`;** a percentage that changes width every tick makes the row jitter.

## 5. Spacing

A 4 pt grid plus the half-steps the layout uses.

| Token | pt | Typical use |
|---|---|---|
| `hairline` | 2 | separator inset |
| `xxs` | 4 | icon-to-label |
| `xs` | 6 | badge padding |
| `s` | 8 | tight stack |
| `sm` | 10 | control inner padding |
| `m` | 12 | card padding (`cardContentPadding`) |
| `ml` | 14 | section gap |
| `l` | 18 | screen gutter |
| `xl` | 24 | group separation |
| `xxl` | 32 | empty-state blocks |
| `xxxl` | 40 | wide-layout gutter floor |

The home screen does **not** use these for its proportional layout; that comes from `HomeLayoutMetrics`,
which derives spacing from a scale factor between 0.72 and 1.18. These constants are for fixed chrome.

## 6. Radius

| Token | pt | Use |
|---|---|---|
| `small` | 4 | chips, badges |
| `medium` (= `card`, `control`) | 8 | cards, buttons, banners |
| `large` | 16 | sheets, popovers, overlays on video |
| `pill` | 999 | fully rounded |

Always `RoundedRectangle(cornerRadius:style: .continuous)`; `.circular` on an 8 pt radius reads as a
machined corner and clashes with the rest.

## 7. Motion

| Token | Value | Use |
|---|---|---|
| `quick` | `.easeOut(0.16)` | highlight, colour change |
| `standard` | `.easeOut(0.22)` | layout change, the default |
| `slow` | `.easeInOut(0.35)` | sheet, full-screen |
| `interactive` | `.spring(0.32, 0.86)` | anything the finger drags |

Respect Reduce Motion: gate transforms on `@Environment(\.accessibilityReduceMotion)` and fall back to
a cross-fade. `TaptionMotion.spring(_:reduceMotion:)` returns `nil` (apply instantly, since the overshoot
is the travel the setting asks us to drop) and `TaptionMotion.transition(_:reduceMotion:)` returns
`.opacity`. `testMotionRespectsReduceMotion` keeps an inline `.transition(.move(…))` or `.scale…` out.

## 8. Elevation

The palette is dark, so height is carried by surface lightness first and shadow second.

| Token | Value | Use |
|---|---|---|
| `card` | none (flat) | cards on the background |
| `floating` | black 28%, r16, y6 | mini player, popovers |

```swift
.taptionShadow(TaptionElevation.floating)
```

Shadows on a dark UI are nearly invisible; never use them as the only signal that something floats.

## 9. Components

**Card, `ProgressCard`:** `surface` fill, radius 8, 1 pt border, padding 12, content `maxWidth: .infinity`.

**Primary button, `PrimaryActionButton`:**

| State | Fill | Label |
|---|---|---|
| enabled, prominent | `accent` | `accentButtonText` (9.89:1) |
| enabled, secondary | `elevatedSurface` | `primaryText` |
| disabled | `elevatedSurface` | `disabledText` |
| pressed | `accent` at 65% / 18% | |

Minimum hit target 44 pt, which `HomeLayoutMetrics.controlHeight` enforces.

**Status banner, `StatusBanner`:**

| Kind | Accent | Icon |
|---|---|---|
| info | `accent` | info |
| success | `success` | checkmark |
| warning | `reward` | exclamation |
| failure | `coral` | xmark |

Never signal state by colour alone; the banner always carries text.

---

## 10. Adoption rules

1. A new colour needs a **role**, not a hex. If no role fits, add one to `TaptionTheme` **and** §3.2 in the
   same commit, with a Pro value.
2. A new radius or spacing value needs a reason; prefer the nearest existing token.
3. Never reference `TaptionColor` outside `TaptionDesignSystem.swift`.
4. Never write `Color(taptionHex:)` in a view; if you are tempted, a role is missing.
5. Text uses a `TaptionType` token; numbers use the `numeric` variants.
6. A new surface states which of the four device classes (§1) it was checked on.
7. Check a new surface in the Unlimited (gold) theme too: launch a Debug build with `--taption-debug-pro`.
