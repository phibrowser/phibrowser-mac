// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine

/// Shared theme state shape used by both the global manager and window-scoped contexts.
public protocol ThemeStateProvider: ThemeSource {
    var currentTheme: Theme { get }
    var currentAppearance: Appearance { get }
    var userAppearanceChoice: UserAppearanceChoice { get }
    var themeAppearancePublisher: PassthroughSubject<(Theme, Appearance), Never> { get }
}

extension ThemeManager: ThemeStateProvider {}

/// Initial theme configuration for a browser window.
public struct BrowserThemeConfiguration {
    public let currentTheme: Theme
    public let userAppearanceChoice: UserAppearanceChoice
    public let mirrorsSharedTheme: Bool
    public let mirrorsSharedAppearance: Bool
    
    public init(
        currentTheme: Theme,
        userAppearanceChoice: UserAppearanceChoice,
        mirrorsSharedTheme: Bool,
        mirrorsSharedAppearance: Bool
    ) {
        self.currentTheme = currentTheme
        self.userAppearanceChoice = userAppearanceChoice
        self.mirrorsSharedTheme = mirrorsSharedTheme
        self.mirrorsSharedAppearance = mirrorsSharedAppearance
    }
}

/// Resolves the initial theme configuration for a browser window.
enum BrowserThemeConfigurationResolver {
    @MainActor
    static func resolve(isIncognito: Bool) -> BrowserThemeConfiguration {
        if isIncognito {
            return BrowserThemeConfiguration(
                currentTheme: .incognito,
                userAppearanceChoice: .dark,
                mirrorsSharedTheme: false,
                mirrorsSharedAppearance: false
            )
        }
        let manager = ThemeManager.shared
        let theme = resolveTheme(id: manager.currentTheme.id, manager: manager)
        return BrowserThemeConfiguration(
            currentTheme: theme,
            userAppearanceChoice: manager.userAppearanceChoice,
            mirrorsSharedTheme: true,
            mirrorsSharedAppearance: true
        )
    }
    
    @MainActor
    private static func resolveTheme(id: String, manager: ThemeManager) -> Theme {
        if let theme = manager.registeredThemes[id] {
            return theme
        }
        if manager.currentTheme.id == id {
            return manager.currentTheme
        }
        return .default
    }
}

/// Window-scoped theme source for one browser window.
public final class BrowserThemeContext: NSObject, ThemeStateProvider {
    public private(set) var currentTheme: Theme {
        didSet {
            guard currentTheme !== oldValue else { return }
            notifyThemeChange()
        }
    }
    
    public private(set) var userAppearanceChoice: UserAppearanceChoice {
        didSet {
            guard userAppearanceChoice != oldValue else { return }
            notifyAppearanceChange()
        }
    }
    
    public var currentAppearance: Appearance {
        switch userAppearanceChoice {
        case .system:
            return appAppearance
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
    
    public var windowAppearance: NSAppearance? {
        switch userAppearanceChoice {
        case .system:
            return nil
        case .light:
            return Appearance.light.nsAppearance
        case .dark:
            return Appearance.dark.nsAppearance
        }
    }
    
    public var hasFixedWindowAppearance: Bool {
        windowAppearance != nil
    }
    
    public let themePublisher = PassthroughSubject<Theme, Never>()
    public let appearancePublisher = PassthroughSubject<Appearance, Never>()
    public let themeAppearancePublisher = PassthroughSubject<(Theme, Appearance), Never>()
    
    /// Whether changes to the global `ThemeManager.shared.currentTheme` are
    /// mirrored onto this window's theme. Flipped to false by `SpaceManager`
    /// when a Space has an explicit theme override, so a later global theme
    /// switch doesn't clobber the Space's pinned theme. The mirror sink is
    /// installed unconditionally and gates on this flag at fire time, so
    /// callers can toggle this freely after construction.
    public var mirrorsSharedTheme: Bool
    public var mirrorsSharedAppearance: Bool

    /// Recomputes the theme this window should display from its Space's
    /// persisted state (pinned theme + color-component adjustment). Installed
    /// by `SpaceManager` when it pins a Space theme and consulted on global
    /// theme publishes so registry edits reach pinned windows without losing
    /// the Space's own variant.
    public var spaceThemeResolver: (() -> Theme?)?

    #if DEBUG || NIGHTLY_BUILD
    /// Owner description for theme-binding diagnostics.
    var debugName: String?
    #endif

    /// A fixed palette for surfaces such as Kiosk; appearance can still follow the app.
    private let fixedTheme: Theme?
    private var cancellables = Set<AnyCancellable>()

    @MainActor
    public init(configuration: BrowserThemeConfiguration, fixedTheme: Theme? = nil) {
        self.fixedTheme = fixedTheme
        self.currentTheme = ThemeColorAdjustment.applyingStandardAlpha(
            to: fixedTheme ?? configuration.currentTheme
        )
        self.userAppearanceChoice = configuration.userAppearanceChoice
        self.mirrorsSharedTheme = fixedTheme == nil && configuration.mirrorsSharedTheme
        self.mirrorsSharedAppearance = configuration.mirrorsSharedAppearance
        super.init()
        bindSharedTheme()
    }
    
    public func subscribe(_ action: @escaping (Theme, Appearance) -> Void) -> AnyObject {
        action(currentTheme, currentAppearance)
        
        let themeCancellable = themePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] theme in
                guard let self else { return }
                action(theme, self.currentAppearance)
            }
        
        let appearanceCancellable = appearancePublisher
            .sink { [weak self] appearance in
                if Thread.isMainThread {
                    guard let self else { return }
                    action(self.currentTheme, appearance)
                } else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        action(self.currentTheme, appearance)
                    }
                }
            }
        
        return CompoundObservation([
            themeCancellable as AnyObject,
            appearanceCancellable as AnyObject
        ])
    }
    
    public func setTheme(_ theme: Theme) {
        guard fixedTheme == nil else { return }
        currentTheme = ThemeColorAdjustment.applyingStandardAlpha(to: theme)
    }
    
    public func setUserAppearanceChoice(_ choice: UserAppearanceChoice) {
        userAppearanceChoice = choice
    }

    /// The context this one shows the theme and appearance of, if any.
    private weak var followedContext: BrowserThemeContext?
    private var followCancellables = Set<AnyCancellable>()

    /// A context that shows `source`'s theme and appearance and keeps up
    /// with it. A window's shared chrome binds to one and is pointed at the
    /// presented Space's context with `follow(_:)`.
    @MainActor
    public convenience init(following source: BrowserThemeContext) {
        self.init(configuration: BrowserThemeConfiguration(
            currentTheme: source.currentTheme,
            userAppearanceChoice: source.userAppearanceChoice,
            mirrorsSharedTheme: false,
            mirrorsSharedAppearance: false
        ))
        follow(source)
    }

    /// Takes `source`'s theme and appearance now and on every change.
    public func follow(_ source: BrowserThemeContext) {
        guard followedContext !== source else { return }
        followCancellables.removeAll()
        followedContext = source
        currentTheme = source.currentTheme
        userAppearanceChoice = source.userAppearanceChoice
        source.themePublisher
            .sink { [weak self] theme in self?.currentTheme = theme }
            .store(in: &followCancellables)
        source.appearancePublisher
            .sink { [weak self, weak source] _ in
                guard let self, let source else { return }
                if self.userAppearanceChoice != source.userAppearanceChoice {
                    self.userAppearanceChoice = source.userAppearanceChoice
                } else {
                    self.notifyAppearanceChange()
                }
            }
            .store(in: &followCancellables)
    }

    @MainActor
    private func bindSharedTheme() {
        let manager = ThemeManager.shared

        // Install both mirror sinks unconditionally; each gates on its own
        // `mirrorsShared*` flag at fire time so callers (e.g. `SpaceManager`
        // applying a Space-pinned theme) can toggle mirroring on/off at
        // runtime without tearing down or re-installing subscriptions.
        manager.themePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] theme in
                guard let self, self.fixedTheme == nil, self.followedContext == nil else { return }
                if self.mirrorsSharedTheme {
                    self.currentTheme = ThemeColorAdjustment.applyingStandardAlpha(to: theme)
                } else if let resolved = self.spaceThemeResolver?() {
                    self.currentTheme = ThemeColorAdjustment.applyingStandardAlpha(to: resolved)
                } else if let refreshed = manager.registeredThemes[self.currentTheme.id] {
                    self.currentTheme = ThemeColorAdjustment.applyingStandardAlpha(to: refreshed)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .appearanceDidChange, object: manager)
            .sink { [weak self] _ in
                guard let self, self.mirrorsSharedAppearance else { return }
                let sharedChoice = manager.userAppearanceChoice
                if self.userAppearanceChoice != sharedChoice {
                    self.userAppearanceChoice = sharedChoice
                } else if sharedChoice == .system {
                    self.notifyAppearanceChange()
                }
            }
            .store(in: &cancellables)
    }
    
    private func notifyThemeChange() {
        themePublisher.send(currentTheme)
        themeAppearancePublisher.send((currentTheme, currentAppearance))
    }
    
    private func notifyAppearanceChange() {
        appearancePublisher.send(currentAppearance)
        themeAppearancePublisher.send((currentTheme, currentAppearance))
    }
}

public extension NSWindow {
    var browserThemeContext: BrowserThemeContext? {
        // Child panels have no browser controller of their own and follow their parent.
        (windowController as? BrowserWindowController)?.browserState.themeContext
            ?? parent?.browserThemeContext
    }
    
    var themeStateProvider: ThemeStateProvider {
        browserThemeContext ?? ThemeManager.shared
    }
}

/// A responder that answers the theme context for the views under it:
/// `MainSplitViewController` for a session's own tree, and the shell's
/// sidebar host, which follows whichever session it is presenting (or, mid
/// switch, the one whose theme is ramping across the slide).
public protocol BrowserThemeContextProviding: AnyObject {
    var providedBrowserThemeContext: BrowserThemeContext? { get }
}

private var subtreeThemeSourceKey: UInt8 = 0

public extension NSView {
    /// A scoped surface can share the existing theme pipeline without changing its window.
    var subtreeThemeSource: ThemeStateProvider? {
        get { objc_getAssociatedObject(self, &subtreeThemeSourceKey) as? ThemeStateProvider }
        set { objc_setAssociatedObject(self, &subtreeThemeSourceKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// The theme context of the browser tree this view belongs to.
    ///
    /// Resolved through the view's own tree first: one shell window presents
    /// one Space session at a time, and its controller names the presented
    /// session, while every other Space's tree stays resident (hidden) in the
    /// same window and the leaving and entering trees are both visible during
    /// a switch. A view must follow its own tree's context (the leaving
    /// sidebar ramps its theme across the slide) rather than the window's, so
    /// the nearest ancestor whose controller is `BrowserThemeContextProviding`
    /// wins; the window answers for views outside any tree (child panels,
    /// overlays).
    ///
    /// Ancestors are walked by `superview`, checking each one's
    /// `nextResponder`, not by following the responder chain from this view:
    /// a table cell enters the window while its row view's `nextResponder` is
    /// still nil, so a responder walk ends there and falls back to the window,
    /// binding the row to whichever Space is presented at that moment.
    var browserThemeContext: BrowserThemeContext? {
        var ancestor: NSView? = self
        while let view = ancestor {
            if let providing = view.nextResponder as? BrowserThemeContextProviding {
                return providing.providedBrowserThemeContext
            }
            ancestor = view.superview
        }
        return window?.browserThemeContext
    }
    
    var themeStateProvider: ThemeStateProvider {
        var ancestor: NSView? = self
        while let view = ancestor {
            if let source = view.subtreeThemeSource { return source }
            ancestor = view.superview
        }
        return browserThemeContext ?? ThemeManager.shared
    }
}

#if DEBUG || NIGHTLY_BUILD
struct ThemeBindRecord {
    let sourceLabel: String
    let origin: String
    let time = ProcessInfo.processInfo.systemUptime

    init(source: ThemeStateProvider, origin: String) {
        sourceLabel = themeSourceDebugLabel(source)
        self.origin = origin
    }
}

func themeSourceDebugLabel(_ source: ThemeStateProvider?) -> String {
    guard let source else { return "deallocated" }
    let address = String(UInt(bitPattern: ObjectIdentifier(source).hashValue), radix: 16)
    if let context = source as? BrowserThemeContext {
        return "\(context.debugName ?? "context")@\(address)(\(context.userAppearanceChoice)/\(context.currentAppearance))"
    }
    return "\(type(of: source))@\(address)(\(source.currentAppearance))"
}

extension NSView {
    /// Which branch of `themeStateProvider` answers for this view.
    var themeProviderOrigin: String {
        var ancestor: NSView? = self
        while let view = ancestor {
            if view.subtreeThemeSource != nil { return "subtree:\(type(of: view))" }
            ancestor = view.superview
        }
        ancestor = self
        while let view = ancestor {
            if let providing = view.nextResponder, providing is BrowserThemeContextProviding {
                return "responder:\(type(of: providing))"
            }
            ancestor = view.superview
        }
        return window?.browserThemeContext != nil ? "window" : "shared"
    }
}
#endif

public extension ThemedColor {
    func resolve(in view: NSView?) -> NSColor {
        let provider = view?.themeStateProvider ?? ThemeManager.shared
        let theme = provider.currentTheme
        let appearance = provider.currentAppearance
        return resolver(theme, appearance)
    }
    
    func resolve(in window: NSWindow?) -> NSColor {
        let provider = window?.themeStateProvider ?? ThemeManager.shared
        let theme = provider.currentTheme
        let appearance = provider.currentAppearance
        return resolver(theme, appearance)
    }
}
