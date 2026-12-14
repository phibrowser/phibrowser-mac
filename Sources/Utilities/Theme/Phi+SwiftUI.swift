// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

// MARK: - Theme Environment Key

private struct ThemeKey: EnvironmentKey {
    static let defaultValue: Theme = ThemeManager.shared.currentTheme
}

private struct AppearanceKey: EnvironmentKey {
    static let defaultValue: Appearance = ThemeManager.shared.currentAppearance
}

private struct ThemeObserverKey: EnvironmentKey {
    static let defaultValue: ThemeObserver = .shared
}

public extension EnvironmentValues {
    var phiTheme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
    
    var phiAppearance: Appearance {
        get { self[AppearanceKey.self] }
        set { self[AppearanceKey.self] = newValue }
    }
    
    var phiThemeObserver: ThemeObserver {
        get { self[ThemeObserverKey.self] }
        set { self[ThemeObserverKey.self] = newValue }
    }
}

// MARK: - ThemeObserver

/// ObservableObject that mirrors theme and appearance changes.
public final class ThemeObserver: ObservableObject {
    /// Shared observer used by SwiftUI views to avoid duplicate subscriptions.
    public static let shared = ThemeObserver(themeSource: ThemeManager.shared)
    
    @Published public var theme: Theme
    @Published public var appearance: Appearance
    
    private var subscription: AnyObject?
    private weak var boundSource: ThemeStateProvider?
    private var generation: UInt = 0
    
    public init(themeSource: ThemeStateProvider = ThemeManager.shared) {
        self.theme = themeSource.currentTheme
        self.appearance = themeSource.currentAppearance
        bindSubscription(to: themeSource)
    }
    
    /// Rebinds this observer to a different theme source without replacing the object.
    /// Existing SwiftUI environment references stay valid.
    /// Returns whether the observer was rebound.
    @discardableResult
    public func rebind(to source: ThemeStateProvider) -> Bool {
        // Reused hosting views reenter the same window during scrolling.
        // Keep their live subscription without invalidating unchanged content.
        guard boundSource !== source || theme !== source.currentTheme ||
                appearance != source.currentAppearance else { return false }
        AppLogDebug("[ThemeDebug] rebind: source=\(type(of: source)), theme=\(source.currentTheme.id), appearance=\(source.currentAppearance)")
        self.theme = source.currentTheme
        self.appearance = source.currentAppearance
        bindSubscription(to: source)
        return true
    }

    /// Rebinds only when `source` is not the source this observer follows:
    /// one bound to another tree's source, or one whose source was freed.
    /// A correctly bound observer keeps its subscription untouched.
    @discardableResult
    public func rebindIfSourceChanged(to source: ThemeStateProvider) -> Bool {
        guard boundSource !== source else { return false }
        return rebind(to: source)
    }

    #if DEBUG || NIGHTLY_BUILD
    var debugBoundSource: ThemeStateProvider? { boundSource }
    #endif
    
    private func bindSubscription(to source: ThemeStateProvider) {
        boundSource = source
        generation &+= 1
        let expectedGeneration = generation
        self.subscription = source.subscribe { [weak self, weak source] theme, appearance in
            // Appearance is UI state. Deliver an actual change immediately
            // on the main thread, while keeping initial view binding deferred.
            if Thread.isMainThread, let self, self.generation == expectedGeneration,
               self.appearance != appearance {
                self.theme = theme
                self.appearance = appearance
                return
            }
            DispatchQueue.main.async {
                guard let self, self.generation == expectedGeneration,
                      source?.currentAppearance == appearance,
                      source?.currentTheme === theme else { return }
                self.theme = theme
                self.appearance = appearance
            }
        }
    }

    /// Resolves a themed color into a SwiftUI color.
    public func resolve(_ themedColor: ThemedColor, appearance override: Appearance? = nil) -> Color {
        themedColor.resolver(theme, override ?? appearance).swiftUIColor
    }
    
    public func resolveNSColor(_ themedColor: ThemedColor, appearance override: Appearance? = nil) -> NSColor {
        themedColor.resolver(theme, override ?? appearance)
    }
}

extension ColorScheme {
    var phiAppearance: Appearance {
        self == .dark ? .dark : .light
    }
}

// MARK: - ThemedColor to SwiftUI Color

public extension ThemedColor {
    /// Resolves a SwiftUI color for a specific theme and appearance.
    func swiftUIColor(theme: Theme, appearance: Appearance) -> Color {
        resolver(theme, appearance).swiftUIColor
    }
    
    /// Resolves a SwiftUI color from the current theme manager state.
    var color: Color {
        dynamicColor().swiftUIColor
    }
}

// MARK: - NSColor to SwiftUI Color Extension

public extension NSColor {
    /// Converts the AppKit color into a SwiftUI color.
    var swiftUIColor: Color {
        if #available(macOS 12.0, *) {
            return Color(nsColor: self)
        } else {
            // Fallback for macOS 10.15 - 11
            // Convert through RGB components
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if let rgbColor = self.usingColorSpace(.sRGB) {
                rgbColor.getRed(&r, green: &g, blue: &b, alpha: &a)
                return Color(red: Double(r), green: Double(g), blue: Double(b), opacity: Double(a))
            }
            return Color.black
        }
    }
}

// MARK: - View Modifiers

private struct ThemeObserverEnvironmentBridge: ViewModifier {
    @ObservedObject private var observer: ThemeObserver
    
    init(observer: ThemeObserver) {
        _observer = ObservedObject(wrappedValue: observer)
    }
    
    func body(content: Content) -> some View {
        content
            .environment(\.phiThemeObserver, observer)
            .environment(\.phiTheme, observer.theme)
            .environment(\.phiAppearance, observer.appearance)
    }
}

/// Applies a themed foreground color.
struct ThemedForegroundModifier: ViewModifier {
    let themedColor: ThemedColor
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    func body(content: Content) -> some View {
        content.foregroundColor(themedColor.swiftUIColor(theme: theme, appearance: appearance))
    }
}

/// Applies a themed background color.
struct ThemedBackgroundModifier: ViewModifier {
    let themedColor: ThemedColor
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    func body(content: Content) -> some View {
        content.background(themedColor.swiftUIColor(theme: theme, appearance: appearance))
    }
}

/// Applies a themed tint color.
struct ThemedTintModifier: ViewModifier {
    let themedColor: ThemedColor
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    func body(content: Content) -> some View {
        if #available(macOS 12.0, *) {
            content.tint(themedColor.swiftUIColor(theme: theme, appearance: appearance))
        } else {
            content.accentColor(themedColor.swiftUIColor(theme: theme, appearance: appearance))
        }
    }
}

/// Applies a themed border.
struct ThemedBorderModifier: ViewModifier {
    let themedColor: ThemedColor
    let width: CGFloat
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    func body(content: Content) -> some View {
        content.border(themedColor.swiftUIColor(theme: theme, appearance: appearance), width: width)
    }
}

/// Applies a themed shadow color.
struct ThemedShadowModifier: ViewModifier {
    let themedColor: ThemedColor
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    func body(content: Content) -> some View {
        content.shadow(
            color: themedColor.swiftUIColor(theme: theme, appearance: appearance),
            radius: radius,
            x: x,
            y: y
        )
    }
}

// MARK: - View Extensions

public extension View {
    func phiThemeObserver(_ observer: ThemeObserver) -> some View {
        modifier(ThemeObserverEnvironmentBridge(observer: observer))
    }
    
    /// Applies a themed foreground color.
    func themedForeground(_ themedColor: ThemedColor) -> some View {
        modifier(ThemedForegroundModifier(themedColor: themedColor))
    }
    
    /// Applies a themed background color.
    func themedBackground(_ themedColor: ThemedColor) -> some View {
        modifier(ThemedBackgroundModifier(themedColor: themedColor))
    }
    
    /// Applies a themed tint color.
    func themedTint(_ themedColor: ThemedColor) -> some View {
        modifier(ThemedTintModifier(themedColor: themedColor))
    }
    
    /// Applies a themed border.
    func themedBorder(_ themedColor: ThemedColor, width: CGFloat = 1) -> some View {
        modifier(ThemedBorderModifier(themedColor: themedColor, width: width))
    }
    
    /// Applies a themed shadow.
    func themedShadow(
        _ themedColor: ThemedColor,
        radius: CGFloat,
        x: CGFloat = 0,
        y: CGFloat = 0
    ) -> some View {
        modifier(ThemedShadowModifier(themedColor: themedColor, radius: radius, x: x, y: y))
    }
}

// MARK: - Shape Extensions

public extension Shape {
    /// Fills the shape with a themed color.
    func themedFill(_ themedColor: ThemedColor) -> some View {
        ThemedShapeFill(shape: self, themedColor: themedColor)
    }
    
    /// Strokes the shape with a themed color.
    func themedStroke(_ themedColor: ThemedColor, lineWidth: CGFloat = 1) -> some View {
        ThemedShapeStroke(shape: self, themedColor: themedColor, lineWidth: lineWidth)
    }
}

/// Shape fill view backed by a themed color.
struct ThemedShapeFill<S: Shape>: View {
    let shape: S
    let themedColor: ThemedColor
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    var body: some View {
        shape.fill(themedColor.swiftUIColor(theme: theme, appearance: appearance))
    }
}

/// Shape stroke view backed by a themed color.
struct ThemedShapeStroke<S: Shape>: View {
    let shape: S
    let themedColor: ThemedColor
    let lineWidth: CGFloat
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    var body: some View {
        shape.stroke(themedColor.swiftUIColor(theme: theme, appearance: appearance), lineWidth: lineWidth)
    }
}

// MARK: - Themed Hosting

/// NSHostingController that automatically injects window-scoped theme environment.
///
/// Resolves theme source in order: explicit parameter → active browser window → ThemeManager.shared.
///
///     // Auto-resolve from active window (settings pages, standalone panels)
///     let hc = ThemedHostingController(rootView: MySettingView())
///
///     // Explicit source (browser window components)
///     let hc = ThemedHostingController(rootView: MyView(), themeSource: browserState.themeContext)
///
public class ThemedHostingController<Content: View>: NSHostingController<AnyView> {
    private let themeObserver: ThemeObserver

    public init(rootView content: Content, themeSource: ThemeStateProvider? = nil) {
        let source = themeSource ?? Self.resolveNonIncognitoContext()
        let observer = ThemeObserver(themeSource: source)
        self.themeObserver = observer
        super.init(rootView: AnyView(content.phiThemeObserver(observer)))
    }

    /// Follows `source`'s theme from now on, keeping the root view.
    public func rebindThemeSource(_ source: ThemeStateProvider) {
        themeObserver.rebind(to: source)
    }

    private static func resolveNonIncognitoContext() -> ThemeStateProvider {
        if let controller = BrowserWindowControllersManager.shared.activeWindowController,
           !controller.browserState.isIncognito {
            return controller.browserState.themeContext
        }
        return ThemeManager.shared
    }

    @MainActor @preconcurrency required dynamic public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// NSHostingView subclass that automatically injects and rebinds window-scoped theme environment.
///
/// On `viewDidMoveToWindow`, the observer rebinds to the window's `themeStateProvider`
/// so existing SwiftUI environment references stay valid without rebuilding the root view.
///
///     // Auto-resolve from active window
///     let hosting = ThemedHostingView(rootView: MySwiftUIView())
///
///     // Explicit source
///     let hosting = ThemedHostingView(rootView: MyView(), themeSource: browserState.themeContext)
///
public class ThemedHostingView: NSHostingView<AnyView> {
    private var themeObserver: ThemeObserver
    #if DEBUG || NIGHTLY_BUILD
    private var themeBindRecord: ThemeBindRecord?
    private var reportedStaleThemeBinding = false
    #endif

    public init<Content: View>(rootView content: Content, themeSource: ThemeStateProvider? = nil) {
        let source = themeSource ?? Self.resolveNonIncognitoContext()
        let observer = ThemeObserver(themeSource: source)
        self.themeObserver = observer
        super.init(rootView: AnyView(content.phiThemeObserver(observer)))
        #if DEBUG || NIGHTLY_BUILD
        themeBindRecord = ThemeBindRecord(source: source,
                                          origin: themeSource == nil ? "init.activeWindow" : "init.explicit")
        #endif
    }

    @MainActor @preconcurrency required public init(rootView: AnyView) {
        self.themeObserver = ThemeObserver(themeSource: ThemeManager.shared)
        super.init(rootView: rootView)
    }

    private static func resolveNonIncognitoContext() -> ThemeStateProvider {
        if let controller = BrowserWindowControllersManager.shared.activeWindowController,
           !controller.browserState.isIncognito {
            return controller.browserState.themeContext
        }
        return ThemeManager.shared
    }

    @MainActor @preconcurrency required dynamic public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        let provider = themeStateProvider
        #if DEBUG || NIGHTLY_BUILD
        if themeObserver.rebind(to: provider) {
            themeBindRecord = ThemeBindRecord(source: provider, origin: "moveToWindow." + themeProviderOrigin)
            reportedStaleThemeBinding = false
        }
        #else
        themeObserver.rebind(to: provider)
        #endif
    }

    /// The observer binds when the view enters a window. Re-resolve on
    /// appearance changes too, so a view bound to another tree's source, or
    /// to a freed one, follows its own tree again instead of keeping that
    /// source's appearance.
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard window != nil else { return }
        let provider = themeStateProvider
        #if DEBUG || NIGHTLY_BUILD
        reportStaleThemeBindingIfNeeded()
        if themeObserver.rebindIfSourceChanged(to: provider) {
            themeBindRecord = ThemeBindRecord(source: provider, origin: "appearance." + themeProviderOrigin)
            reportedStaleThemeBinding = false
        }
        #else
        themeObserver.rebindIfSourceChanged(to: provider)
        #endif
    }

    #if DEBUG || NIGHTLY_BUILD
    /// Flags an observer that no longer follows the provider this view
    /// resolves to now, before the appearance change rebinds it.
    private func reportStaleThemeBindingIfNeeded() {
        guard !reportedStaleThemeBinding, window != nil else { return }
        let provider = themeStateProvider
        let bound = themeObserver.debugBoundSource
        guard bound !== provider else { return }
        reportedStaleThemeBinding = true
        let host = superview.map { String(describing: type(of: $0)) } ?? "nil"
        let record = themeBindRecord
        let age = record.map { String(format: "%.1f", ProcessInfo.processInfo.systemUptime - $0.time) } ?? "?"
        AppLogInfo("[ThemeBind] stale host=\(host) observer=\(themeObserver.appearance) bound=\(themeSourceDebugLabel(bound)) boundAs=\(record?.sourceLabel ?? "?") via=\(record?.origin ?? "?") \(age)s ago expected=\(themeSourceDebugLabel(provider)) via=\(themeProviderOrigin)")
    }
    #endif

    /// Updates the hosted content while preserving theme injection.
    public func setThemedContent<Content: View>(_ content: Content) {
        rootView = AnyView(content.phiThemeObserver(themeObserver))
    }
}

// MARK: - Convenience Color Extension

public extension Color {
    /// Creates a static SwiftUI color from a themed color.
    static func themed(_ themedColor: ThemedColor) -> Color {
        themedColor.color
    }
}

// MARK: - ThemedText

/// `Text` wrapper that tracks themed foreground colors.
public struct ThemedText: View {
    let text: String
    let themedColor: ThemedColor
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    
    public init(_ text: String, color: ThemedColor) {
        self.text = text
        self.themedColor = color
    }
    
    public var body: some View {
        Text(text)
            .foregroundColor(themedColor.swiftUIColor(theme: theme, appearance: appearance))
    }
}

// MARK: - Theme Swatch

/// A circular theme swatch with an optional selection ring and caption.
///
/// Shared by the theme pickers so their dot, ring, and caption treatment stays
/// consistent. Each caller owns its surface-specific metrics and layout width.
struct ThemeSwatchView: View {
    /// Dot fill color.
    let fillColor: Color
    /// Selection ring color, drawn only while `selected`.
    let ringColor: Color
    let selected: Bool
    /// Caption under the dot; `nil` hides the caption row. When present it only
    /// fades in once selected, so the row keeps a stable height.
    let title: String?
    /// Faint dark border for light dots (e.g. the white "Pure" swatch) so they
    /// read against a light background.
    var showsContrastBorder: Bool = false
    var dotDiameter: CGFloat = 22
    var ringDiameter: CGFloat = 26
    var titleFontSize: CGFloat = 11
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Circle()
                    .fill(fillColor)
                    .frame(width: dotDiameter, height: dotDiameter)
                    .frame(width: ringDiameter, height: ringDiameter)
                    .overlay {
                        Circle()
                            .stroke(selected ? ringColor : Color.clear, lineWidth: 2)
                    }
                    .overlay {
                        Circle()
                            .stroke(Color.black.opacity(showsContrastBorder ? 0.12 : 0), lineWidth: 0.5)
                            .frame(width: dotDiameter, height: dotDiameter)
                    }
                    .shadow(color: Color.black.opacity(0.12), radius: 4, y: 1)

                if let title {
                    Text(title)
                        .font(.system(size: titleFontSize))
                        .themedForeground(.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .opacity(selected ? 1 : 0)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
