# Phi Theme System

A theme framework for macOS that supports runtime theme switching and system light/dark appearance, with APIs for both AppKit and SwiftUI.

> Updated in 2026-03: the main browser window now uses a window-scoped theme-context model. `ThemeManager.shared` still exists, but it now primarily acts as a theme registry, shared default source, and compatibility fallback. The real theme state for browser-window UI lives in `BrowserState.themeContext`. Incognito windows use a fixed dark appearance and no longer follow system appearance or app-level appearance changes.

## Design Summary

The Space theme editor stores a local `ThemePalette` in account preferences.
`SpaceManager.resolvedTheme` gives it precedence over legacy saturation and
brightness adjustments. The palette stores an anchor hue, a radial position,
intensity, and the selected harmony.
Color resolution follows the locally inspected Arc 1.173.1 SpaceStyleEditor:
angle maps directly to hue, radius maps linearly to HSL lightness, and HSL
saturation is preserved independently in `colorSaturation`. Explicit light
appearance uses 0.575–0.97 lightness; dark uses 0.02–0.425. The pad reaches
99% of its half-width. Presets use their own range in both appearances: the
seed lightness minus and plus 0.25, limited to 0.01 and 0.97. Dragging preserves
that range and the preset's saturation. Swatches start at their catalog color,
including white and black at the endpoints. The editor groups the built-in
swatches into four solid pages and one gradient page, with nine swatches each.
Built-in presets retain the current intensity and noise. Gradient presets use neighboring
hues. The three-color presets select hues 40 degrees on either side of the primary.
Legacy brightness remains stored for compatibility.
The Intensity slider stores a normalized 0–1 position. Arc's color-layer alpha
is `a = 0.2 + 0.55 * intensity`; the neutral underlay alpha is `min(a, 0.5)`
in light appearance and `0.35 * min(a, 0.5)` in dark appearance. Phi flattens
these into its existing backdrop using `a + underlayAlpha * (1 - a)` and
unpremultiplied RGB over white or black. This replaces the Zen composite and
the previous 40%/70% minimum opacity mapping. No 8-bit rounding is applied.
Version 6 adds independent HSL saturation; older palettes default to full
saturation and retain their radial position, hue, harmony and intensity position.
Version 7 stores the preset lightness separately from the handle position.
Existing palettes without a seed keep their appearance-based ranges.
Noise is an optional normalized palette value and defaults to zero for existing
palettes. Navigation backdrops sample stationary RGB grain in backing-pixel
coordinates so split surfaces stay aligned. Each channel varies independently
with a one-pixel neighborhood. Core Animation composites cached image tiles and
reuses them across resizes. The texture multiplies the tint, with its uncovered
fraction receiving the grain color directly. Group opacity still controls the
window fill, and the noise slider controls the grain coverage.
The editor retains Phi's handle geometry over a transparent six-point dot grid;
handles show the selected HSL colors before backdrop compositing. Analogous mode
links two neighboring colors 40 degrees apart. Complementary mode links two
opposite colors (180 degrees). The three-color control and three-color presets
use analogous harmony with an accent 40 degrees on each side of the primary hue.
Previously stored split-complementary palettes retain their stored harmony
until the user selects the three-color control again.
Clicking the field places the primary handle. Clicking or dragging updates the
hue anchor and radial position while preserving the harmony across hue wrap.
`Theme.navigationPalette` travels with window-scoped theme copies. Navigation
backdrops opt into its gradient through `ColoredVisualEffectView.usesThemePalette`;
the renderer holds a solid primary color and fades supporting colors in
vertically from the top and bottom. It applies window opacity to the composed fill and
shares the same layers with the preset and settings previews. Backdrops
painting an explicit theme, such as Library Space cards, pass its colors
through `setStaticFill(_:paletteColors:noise:)`. Other semantic surfaces retain solid colors. Native headers above New Tab,
internal pages and empty states use `Theme.extensionSurfaceBackground(for:)`:
white in light appearance, or the primary navigation color under a black scrim
in dark appearance. `Theme.extensionSurfaceScrimOpacity` is the shared strength
(currently 80%). `WindowThemeMessageRouter` forwards it as `surfaceScrimOpacity`
so extension NTP and browser Chat surfaces use the same value. Ordinary page headers continue to follow Chromium's
page color, compositing translucent colors over `extensionSurfaceBackground` and
using that same surface when page colors are unavailable or disabled in split view.
The resolved header background also reaches the address bar and adjacent chrome.
Default page backings and split-pane gaps use the same extension surface through
`ThemedColor.extensionSurfaceBackground`, including content-surface windows.
The separate `windowBackground` role
always resolves to opaque white in light appearance and `#212121` in dark
appearance, regardless of presets, saved snapshots, or per-Space adjustments.
Palette records are
local and are not part of the existing Space sync payload or global theme snapshots.
Navigation gradients use 513 samples of a continuous Oklab blend and a floating
point gradient layer. Three colors use a quadratic blend with squared progress:
the primary dominates the upper area, both supporting colors overlap below it,
and the third reaches its full color at the bottom. This avoids separate color
bands and abrupt changes in the transition rate.
The `getWindowTheme` response and `windowThemechanged` event include
`navigationColors`: one to three ordered `{ light, dark }` colors from the
window's resolved navigation palette. Preset themes without a palette emit
their single `windowOverlayBackground` color. Extension New Tab backgrounds
use these endpoints to reproduce the navigation blend beneath a black scrim.
Editor handles show the resolved color at full opacity.
Window chrome uses a theme-color overlay at 80% opacity above the macOS
visual-effect material. This alpha is shared by solid colors, gradients and
restored theme snapshots; page backgrounds remain fully opaque.
When Chat or a docked panel separates the page into inset cards, their shared
frame uses `ThemedColor.separatedContentFrameBackground`: 60% opaque black in
dark appearance and 60% opaque white in light appearance. The
page container's content-surface backdrop follows the same separation state
so the frame is painted once, including while Chat collapses or panels hand off.
The embedded Chat card's native backing is clear and its outer border is removed in both appearances so its
transparent extension document reveals the shared frame.
The Chat tab also owns an `EmbeddedChatCanvas` session using the existing
app-owned DevTools transport. `Emulation.setDefaultBackgroundColorOverride`
clears Chromium's otherwise opaque default canvas. The session survives pane
reparenting, follows wrapper replacement, retries after document load and closes
with its tab. CSS transparency alone cannot reveal the native frame.
Both fields sample `ThemePalette.color(at:appearance:)`, sharing the handles'
coordinate mapping, saturation and brightness resolution. Presentation applies a
linear-light Gaussian blur and modest saturation/contrast reduction to soften
spectral boundaries. The field is a visual guide; handles keep the exact resolved
colors. Each opaque 16-bit sRGB image is cached by brightness and appearance, so
dragging handles does not regenerate the fields. Light and dark fields crossfade
on appearance changes with the same softening in both modes.
Light/dark changes animate solid and gradient
backdrops in every following window for 0.3 seconds, starting from their current
presentation colors; direct palette edits remain immediate. Reduce Motion skips
these transitions. Appearance changes propagate immediately on the main thread;
the ease-out transition starts visibly at once, and appearance buttons update
their selection without animation. Appearance icons contain only glyphs, and the editor owns
their selected backgrounds.

The editor's light/dark buttons use the existing application appearance choice.
The compact editor has no brightness slider or randomizer.
The bottom toolbar selects single, analogous, complementary or split-complementary
colors directly, with appearance
controls on the left. Pointer edits within approximately 6 points of the center
snap every linked handle to neutral, preserving the anchor hue, brightness and
selected harmony. The field's color sampling remains continuous and does not
apply the interaction-only snap.
Version 1 palettes
decode at maximum brightness, the removed slider's rightmost endpoint; version 2
records retain explicit brightness edits from the existing settings panes.
Version 3 records also persist the harmony; older records retain their existing
single, complementary or split-complementary mode based on color count.
In dark appearance, the stored saturation controls radial position. Resolved HSB
saturation rises continuously from zero at the center to 90% at 40% of the radius,
then falls to 45% at the edge, with a smooth peak between the two curves.
The inner branch uses squared smoothstep so low-saturation dark colors occupy
a useful area instead of clustering at the center: saturation is about 2.2%
at 10% radius and 22.5% at 20% radius, with zero slope at both inner endpoints.
Field sampling, handle colors and color import share the same curve and its
analytic inverse radius mapping.
At maximum palette brightness, HSB brightness rises from 36% at the neutral center
to 90% at the edge. Color import prefers the outer radius when both saturation
branches can represent the input brightness.
Clicking the field always
moves the primary handle with an eased transition; dragging an existing handle
keeps direct tracking and preserves the linked harmony. Reduce Motion disables
the transition. Changes use the existing per-Space theme notification path and
preview immediately in the Space's windows. Pointer tracking saves once on release
or editor dismissal; keyboard and discrete control edits save immediately. Unchanged
navigation gradient samples are reused across repeated theme notifications, and
Oklab samples are constructed directly in sRGB without per-sample AppKit conversion.
The standalone editor uses AppKit's titled-window mask
and popover material; the field uses a continuous corner mask. Empty editor
background can drag the panel, while control bounds retain their own input.

A macOS app needs to respond to two dimensions:

1. Appearance: system light/dark mode.
2. Theme: app-defined color palettes.

Instead of manually observing and updating colors in each view, Phi uses declarative bindings.

```swift
// Imperative approach
label.textColor = isDark ? .white : .black
NotificationCenter.addObserver(...) { label.textColor = isDark ? .white : .black }

// Phi approach
label.phi.setTextColor(.black <> .white)
```

## Core Concepts

```text
┌──────────────────────────────────────────────────────────────┐
│                    ThemeManager.shared                      │
│      Theme registry + shared defaults + compatibility       │
└──────────────────────────┬───────────────────────────────────┘
                           │
                 resolve default config
                           │
                           ▼
┌──────────────────────────────────────────────────────────────┐
│                  BrowserState.themeContext                  │
│ currentTheme / userAppearanceChoice / currentAppearance     │
│ fixed-window-appearance semantics when choice != .system    │
│                  (one per browser window)                   │
└──────────────────────────┬───────────────────────────────────┘
                           │
             ┌─────────────┴─────────────┐
             ▼                           ▼
┌─────────────────────────┐   ┌──────────────────────────────┐
│   AppKit Phi Binding    │   │ SwiftUI ThemeObserver/env    │
└─────────────────────────┘   └──────────────────────────────┘
```

1. `ThemeManager`: shared theme registry, shared defaults, and fallback source for non-browser windows.
2. `BrowserThemeContext`: browser-window-scoped theme state attached to `BrowserState`.
   Any window with `userAppearanceChoice != .system` is treated as a fixed-appearance window and no longer follows later system or app-level appearance changes.
3. `Mapper<V>`: value mapper resolved from `(theme, appearance)`.
4. `ThemedColor`: color abstraction with theme/appearance-aware resolution.
5. `Phi<Base>`: binder that applies mappers to AppKit properties.
6. `ThemeObserver`: `ObservableObject` used by SwiftUI to consume window-scoped theme state through environment values. Supports `rebind(to:)` to switch theme source without replacing the object.
7. `ThemedHostingController`: `NSHostingController` subclass that auto-injects theme environment at the AppKit–SwiftUI boundary.
8. `ThemedHostingView`: `NSHostingView` subclass that auto-injects theme environment and rebinds on `viewDidMoveToWindow`.

## Implementation

### AppKit

AppKit bindings are driven by `ThemeSource`, KVO, and associated objects.

- `Phi` stores subscriptions on the target control.
- Bindings resolve from the current `ThemeSource`, which may be the enclosing browser window's `BrowserThemeContext` or the shared fallback.
- `NSView` prefers `themeStateProvider.currentAppearance` instead of treating `effectiveAppearance` as the only appearance truth.

Example:

```swift
extension NSView: ThemeSource {
    public func subscribe(_ action: @escaping (Theme, Appearance) -> Void) -> AnyObject {
        let provider = themeStateProvider
        action(provider.currentTheme, provider.currentAppearance)

        let appearanceObs = observe(\.effectiveAppearance) { _, _ in
            action(provider.currentTheme, self.currentAppearance)
        }

        let themeObs = provider.subscribe { theme, _ in
            action(theme, self.currentAppearance)
        }

        return CompoundObservation([appearanceObs, themeObs])
    }
}
```

### SwiftUI

SwiftUI bindings use `Combine`, `ObservableObject`, and environment propagation.

- `ThemedHostingController` is the recommended way to bridge `NSHostingController` boundaries. It auto-creates a `ThemeObserver` and injects `phiTheme` / `phiAppearance` environment values, resolving the theme source in order: explicit parameter → active browser window → `ThemeManager.shared`.
- `ThemedHostingView` is the recommended way to bridge `NSHostingView` boundaries. Same auto-injection as `ThemedHostingController`, plus automatic `rebind` on `viewDidMoveToWindow` (views may be created before being added to a window) and `rebindIfSourceChanged` on `viewDidChangeEffectiveAppearance`, so a view bound to another tree's source (or a freed one) recovers on the next appearance change. `NSView.browserThemeContext` finds a view's tree by walking its superviews for one whose `nextResponder` is `BrowserThemeContextProviding`; it does not follow the responder chain from the view, because a table cell enters the window before its row view's `nextResponder` is set.
- Themed SwiftUI modifiers resolve from `@Environment(\.phiTheme)` and `@Environment(\.phiAppearance)` so they stay aligned with the current browser window.
- For custom `NSHostingView` subclasses (e.g. `ZeroSafeAreaHostingView`, `HitTransparentHostingView`), keep a `ThemeObserver` property and call `themeObserver.rebind(to: themeStateProvider)` in `viewDidMoveToWindow`.

Example – hosting controller:

```swift
// Auto-resolve from active browser window (settings pages, standalone panels)
let hc = ThemedHostingController(rootView: MySettingView())

// Explicit source (browser window components with known BrowserState)
let hc = ThemedHostingController(rootView: MyView(), themeSource: browserState.themeContext)

// Subclassing
class MyViewController: ThemedHostingController<MyContentView> {
    init(browserState: BrowserState) {
        super.init(rootView: MyContentView(), themeSource: browserState.themeContext)
    }
}
```

Example – hosting view:

```swift
// Direct usage (replaces NSHostingView + manual .phiThemeObserver wrapping)
let hosting = ThemedHostingView(rootView: ChatButton(action: action))

// Content update (preserves theme injection)
hosting.setThemedContent(ChatButton(action: newAction))
```

Example – custom hosting view subclass with `rebind`:

```swift
private var themeObserver = ThemeObserver(themeSource: themeStateProvider)
let hosting = ZeroSafeAreaHostingView(rootView: AnyView(myView.phiThemeObserver(themeObserver)))

override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else { return }
    themeObserver.rebind(to: themeStateProvider)
}
```

Example – themed modifier internals:

```swift
struct ThemedForegroundModifier: ViewModifier {
    let themedColor: ThemedColor
    @Environment(\.phiTheme) var theme
    @Environment(\.phiAppearance) var appearance

    func body(content: Content) -> some View {
        content.foregroundColor(themedColor.swiftUIColor(theme: theme, appearance: appearance))
    }
}
```

## Key Design Choices

| Decision | AppKit | SwiftUI | Why |
|---|---|---|---|
| Change observation | KVO | Combine | Native pattern in each framework |
| State storage | Associated objects | `@ObservedObject` / environment | Fits lifecycle model |
| Update trigger | Direct property set | `@Published` body recompute | Aligns with framework update model |
| Subscription lifecycle | Owned by control | Owned by observer | Automatic cleanup |
| Browser-window truth | `BrowserThemeContext` | `phiTheme` / `phiAppearance` environment | Keeps theme and appearance scoped to one window |

## Features

- Automatic light/dark adaptation.
- User choice: follow system, force light, force dark.
- Fixed-appearance windows do not follow later system or app-level appearance changes.
- Multi-theme switching.
- Browser-window theme isolation.
- Incognito windows always stay dark.
- Works in both AppKit and SwiftUI.
- Persistent user preference.
- Concise `<>` mapper operator.
- Dynamic image tinting based on theme/appearance.

## Quick Start

### AppKit

```swift
import AppKit

// Mapper syntax
label.phi.textColor = .red <> .yellow
label.phi.textColor = 0x333333 <> 0xFFFFFF

// Recommended: set APIs with ThemedColor
label.phi.setTextColor(.textPrimary)
label.phi.setBackgroundColor(.windowBackground)

// set APIs also accept Mapper
label.phi.setTextColor(.red <> .white)
label.phi.setBackgroundColor(0xF5F5F5 <> 0x1C1C1E)

// Layer styling
view.wantsLayer = true
view.phiLayer?.setBackgroundColor(.windowBackground)
view.phiLayer?.setBorderColor(.border)

// Button
button.phi.title = "Light Mode" <> "Dark Mode"
button.phi.setContentTintColor(.themeColor)
```

### SwiftUI

```swift
import SwiftUI

Text("Hello")
    .themedForeground(.textPrimary)

Rectangle()
    .themedFill(.cardBackground)

RoundedRectangle(cornerRadius: 8)
    .themedStroke(.border, lineWidth: 1)

VStack { ... }
    .themedShadow(.primary, radius: 10, y: 5)
```

## User Appearance Preference

### Current Model

- For main browser windows, theme and appearance should be understood primarily as `BrowserState.themeContext` state.
- Normal windows currently still initialize from `ThemeManager.shared` shared defaults.
- Incognito windows force `.dark` and do not follow system appearance, app-level appearance, or shared appearance changes.
- Any browser window with `userAppearanceChoice != .system` is a fixed-appearance window.
- All `NSHostingController` boundaries should use `ThemedHostingController` instead of raw `NSHostingController` to ensure theme environment is injected.
- All `NSHostingView` boundaries should use `ThemedHostingView` instead of raw `NSHostingView`. For custom subclasses, use `ThemeObserver.rebind(to:)` in `viewDidMoveToWindow`.
- Both `ThemedHostingController` and `ThemedHostingView` without an explicit `themeSource` auto-resolve from the active browser window, falling back to `ThemeManager.shared`.

### Update Shared Defaults

```swift
// Follow system
ThemeManager.shared.setUserAppearanceChoice(.system)

// Force light
ThemeManager.shared.setUserAppearanceChoice(.light)

// Force dark
ThemeManager.shared.setUserAppearanceChoice(.dark)

let choice = ThemeManager.shared.userAppearanceChoice
```

### Read or Update a Specific Browser Window

If you already have the relevant `BrowserState`, prefer the window-scoped context:

```swift
let choice = browserState.themeContext.userAppearanceChoice
let appearance = browserState.themeContext.currentAppearance

browserState.themeContext.setTheme(Theme.ocean)
browserState.themeContext.setUserAppearanceChoice(.dark)
```

### SwiftUI Settings Example

```swift
struct AppearanceSettingsView: View {
    @State private var selectedChoice: UserAppearanceChoice = ThemeManager.shared.userAppearanceChoice

    var body: some View {
        Picker("Appearance", selection: $selectedChoice) {
            ForEach(UserAppearanceChoice.allCases, id: \.self) { choice in
                Text(choice.localizedName).tag(choice)
            }
        }
        .onChange(of: selectedChoice) { newValue in
            ThemeManager.shared.setUserAppearanceChoice(newValue)
        }
    }
}
```

### AppKit Settings Example

```swift
popupButton.removeAllItems()
for choice in UserAppearanceChoice.allCases {
    popupButton.addItem(withTitle: choice.localizedName)
}
popupButton.selectItem(at: ThemeManager.shared.userAppearanceChoice.rawValue)

@objc func appearanceChanged(_ sender: NSPopUpButton) {
    if let choice = UserAppearanceChoice(rawValue: sender.indexOfSelectedItem) {
        ThemeManager.shared.setUserAppearanceChoice(choice)
    }
}
```

## Theme Management

### Create and Switch Shared Theme

```swift
let myTheme = Theme(id: "ocean", name: "Ocean")
myTheme.setColor(light: .blue, dark: .cyan, for: .primary)
myTheme.setColor(light: .teal, dark: .mint, for: .secondary)
myTheme.setColor(light: .black, dark: .white, for: .textPrimary)

ThemeManager.shared.registerTheme(myTheme)
ThemeManager.shared.switchTheme(to: "ocean")
```

### Apply Theme to a Specific Browser Window

```swift
browserState.themeContext.setTheme(Theme.ocean)
browserState.themeContext.setUserAppearanceChoice(.dark)
```

### Built-in Themes

```swift
Theme.default
Theme.ocean
Theme.forest
Theme.sunset
Theme.violet
```

## Predefined Color Roles

```swift
ThemedColor.primary
ThemedColor.secondary
ThemedColor.accent

ThemedColor.textPrimary
ThemedColor.textSecondary
ThemedColor.textTertiary
ThemedColor.textInverse

ThemedColor.background
ThemedColor.backgroundSecondary
ThemedColor.cardBackground
ThemedColor.popoverBackground

ThemedColor.border
ThemedColor.separator

ThemedColor.success
ThemedColor.warning
ThemedColor.error
ThemedColor.info

ThemedColor.hover
ThemedColor.pressed
ThemedColor.disabled
```

## Dynamic Image Tinting

### NSImage Extensions

```swift
imageView.phi.image = icon.themed(tint: .primary)
imageView.phi.image = icon.themed(tint: .red <> .blue)
imageView.phi.image = lightIcon.themed(dark: darkIcon)
```

### `ThemedImage`

```swift
let themedIcon = ThemedImage(icon, tint: .primary)
imageView.phi.image = themedIcon.mapper

let coloredIcon = ThemedImage(icon, tint: .red <> .blue)
button.phi.image = coloredIcon.mapper

let switchIcon = ThemedImage(light: sunIcon, dark: moonIcon)
imageView.phi.image = switchIcon.mapper
```

### SwiftUI

```swift
Image(systemName: "star.fill")
    .themedTint(.primary)

ThemedImageView(icon, tint: .accent)
    .frame(width: 32, height: 32)

ThemedImageView(light: sunImage, dark: moonImage)
```

### Direct NSImage Tint

```swift
let tintedImage = originalImage.tinted(with: .red)
```

## API Style Recommendation

Two equivalent styles are available:

```swift
// Property assignment with Mapper
label.phi.textColor = .red <> .white
view.phiLayer?.backgroundColor = 0xF5F5F5 <> 0x2C2C2E

// set APIs with ThemedColor or Mapper
label.phi.setTextColor(.textPrimary)
label.phi.setTextColor(.red <> .white)
view.phiLayer?.setBackgroundColor(.windowBackground)
```

Prefer `set` APIs with `ThemedColor` for clearer semantics and easier global color management.

## Advanced Usage

### Observe Theme and Appearance Changes

Observe one browser window:

```swift
browserState.themeContext.themeAppearancePublisher
    .sink { theme, appearance in
        print("Theme: \(theme.name), Appearance: \(appearance)")
    }
    .store(in: &cancellables)
```

Observe shared fallback notifications:

```swift
NotificationCenter.default.addObserver(
    forName: .themeDidChange,
    object: nil,
    queue: .main
) { _ in
    // Handle change
}
```

Use `phiSubscribe` for the shared fallback source:

```swift
view.phiSubscribe { theme, appearance in
    // Handle change
}
```

Use a window-scoped `Phi` source when the view already belongs to a browser window:

```swift
view.phi(source: view.themeStateProvider).subscribe { theme, appearance in
    // Handle the browser-window-scoped change
}
```

### Dynamic NSColor

```swift
let dynamicColor = ThemedColor.primary.dynamicColor()
view.layer?.backgroundColor = dynamicColor.cgColor
```

### Custom `ThemedColor`

```swift
let customColor = ThemedColor(light: .red, dark: .orange)

let hexColor = ThemedColor(lightHex: 0x333333, darkHex: 0xEEEEEE)

let fullCustom = ThemedColor { theme, appearance in
    if theme.id == "ocean" {
        return appearance.isDark ? .cyan : .blue
    } else {
        return appearance.isDark ? .white : .black
    }
}
```

## File Layout

```text
Sources/Utilities/Theme/
├── Appearance.swift
├── Bags.swift
├── BrowserThemeContext.swift
├── ColorRole.swift
├── Key.swift
├── Mapper.swift
├── Phi.swift
├── Phi+AppKit.swift
├── Phi+SwiftUI.swift
├── Theme.swift
├── ThemedColor.swift
├── ThemedColors.swift
├── ThemedImage.swift
├── ThemeExample.swift
├── ThemeManager.swift
└── README.md
```

## Localization Keys

Add the following keys in `Localizable.xcstrings`:

```text
"System" = "Follow System";
"Light" = "Light";
"Dark" = "Dark";
```

## API Reference

### `ThemedHostingController<Content: View>`

| Method | Description |
|---|---|
| `init(rootView:themeSource:)` | Create a hosting controller with auto-injected theme environment. `themeSource` defaults to active browser window context → `ThemeManager.shared`. |

### `ThemedHostingView`

| Method | Description |
|---|---|
| `init(rootView:themeSource:)` | Create a hosting view with auto-injected theme environment. Auto-rebinds on `viewDidMoveToWindow`. |
| `setThemedContent(_:)` | Update the hosted SwiftUI content while preserving theme injection. |

### `ThemeObserver`

| Method | Description |
|---|---|
| `init(themeSource:)` | Create an observer subscribed to the given `ThemeStateProvider`. |
| `rebind(to:)` | Switch to a new theme source without replacing the observer object. Existing SwiftUI environment references stay valid. |

### `BrowserThemeContext`

| Property / Method | Description |
|---|---|
| `currentTheme` | Current theme for this browser window |
| `currentAppearance` | Effective appearance for this browser window |
| `userAppearanceChoice` | Window-scoped appearance choice |
| `setTheme(_:)` | Update the current window theme |
| `setUserAppearanceChoice(_:)` | Update the current window appearance choice |
| `themeAppearancePublisher` | Observe theme/appearance changes for this window |

### `ThemeManager`

| Property / Method | Description |
|---|---|
| `shared` | Shared registry / fallback instance |
| `currentTheme` | Shared default theme |
| `currentAppearance` | Shared default appearance |
| `userAppearanceChoice` | Shared default appearance mode |
| `setUserAppearanceChoice(_:)` | Set the shared default appearance mode |
| `registerTheme(_:)` | Register a theme |
| `switchTheme(to:)` | Switch the shared default theme |

### `UserAppearanceChoice`

| Value | Description |
|---|---|
| `.system` | Follow system |
| `.light` | Force light mode |
| `.dark` | Force dark mode |

### `Phi` Extensions

#### `NSTextField`

| Method / Property | Description |
|---|---|
| `setTextColor(_:)` | Set text color (`ThemedColor` or `Mapper`) |
| `setBackgroundColor(_:)` | Set background color (`ThemedColor` or `Mapper`) |
| `textColor` | Text color mapper property |
| `backgroundColor` | Background color mapper property |

#### `NSButton`

| Method / Property | Description |
|---|---|
| `setContentTintColor(_:)` | Set content tint (`ThemedColor` or `Mapper`) |
| `title` | Button title |
| `attributedTitle` | Attributed title |
| `contentTintColor` | Content tint mapper property |

#### `NSImageView`

| Method / Property | Description |
|---|---|
| `setContentTintColor(_:)` | Set content tint (`ThemedColor` or `Mapper`) |
| `image` | Image |
| `contentTintColor` | Content tint mapper property |

#### `NSView`

| Property | Description |
|---|---|
| `isHidden` | Visibility |
| `alphaValue` | Opacity |

#### `CALayer` (via `phiLayer`)

| Method / Property | Description |
|---|---|
| `setBackgroundColor(_:)` | Set background color (`ThemedColor` or `Mapper`) |
| `setBorderColor(_:)` | Set border color (`ThemedColor` or `Mapper`) |
| `setShadowColor(_:)` | Set shadow color (`ThemedColor` or `Mapper`) |
| `backgroundColor` | Background mapper property |
| `borderColor` | Border mapper property |
| `shadowColor` | Shadow mapper property |

### `ThemedImage`

| Method / Property | Description |
|---|---|
| `init(_ image:, tint: ThemedColor)` | Theme color tint |
| `init(_ image:, tint: Mapper<NSColor>)` | Mapper tint |
| `init(light:, dark:)` | Appearance-based image switch |
| `.mapper` | Convert to `Mapper<NSImage?>` |
| `.resolved()` | Resolve with current theme/appearance |

### `NSImage` Extensions

| Method | Description |
|---|---|
| `tinted(with: NSColor)` | Tint image with fixed color |
| `themed(tint: ThemedColor)` | Create theme-tinted image mapper |
| `themed(tint: Mapper<NSColor>)` | Create mapper-tinted image |
| `themed(dark: NSImage?)` | Create light/dark image switch |

### SwiftUI `Image` Extension

| Method | Description |
|---|---|
| `themedTint(_ color: ThemedColor)` | Apply theme tint |
