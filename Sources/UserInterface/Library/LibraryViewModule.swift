// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PostHog
import SnapKit
import SwiftUI

/// Owns Library navigation and content independently of its window presentation.
final class LibraryViewModule: NSViewController {
    enum Presentation {
        /// In the browser window beside the page: over the tab sidebar, or docked while that is collapsed.
        case sidebar
        /// A card over the whole browser window; see `LibraryOverlayController`.
        case overlay
        case standalone
    }

    /// Tags the sidebar presentation's root so its search fields claim Find only while it has focus.
    static let sidebarRootIdentifier = NSUserInterfaceItemIdentifier("library.sidebarRoot")

    enum Section: Int, CaseIterable {
        case media, downloads, spaces, history

        var analyticsName: String {
            switch self {
            case .spaces: return "spaces"
            case .history: return "history"
            case .downloads: return "downloads"
            case .media: return "media"
            }
        }

        var title: String {
            switch self {
            case .downloads:
                return NSLocalizedString("library.navigation.downloads", value: "Downloads", comment: "Library - Downloads category")
            case .spaces:
                return NSLocalizedString("library.navigation.spaces", value: "Spaces", comment: "Library - Spaces category")
            case .history:
                return NSLocalizedString("library.navigation.history", value: "History", comment: "Library - Browsing history category")
            case .media:
                return NSLocalizedString("library.navigation.media", value: "Media", comment: "Library - Saved screenshots category")
            }
        }

        var symbol: String {
            switch self {
            case .downloads: return "arrow.down.circle"
            case .spaces: return "square.stack.3d.up"
            case .history: return "clock.arrow.circlepath"
            case .media: return "photo.on.rectangle"
            }
        }

        /// The width Library asks for beside the page. Spaces wants all its cards in view, and room for two at least.
        func sidebarWidth(spaceCount: Int) -> CGFloat {
            guard self == .spaces else { return 360 }
            return LibraryContentView.railWidth + LibrarySpacesLayout.fittingWidth(cardCount: max(spaceCount, 2))
        }

        /// Spaces leaves so little of the page in view that the page moves out of the window instead of getting narrower.
        var pushesPage: Bool { self == .spaces }
    }

    static var title: String {
        NSLocalizedString("library.navigation.title", value: "Library", comment: "Library - Title and entry button label")
    }

    @Observable
    final class NavigationState {
        var selection: Section = .downloads
        var sidebarCollapsed = false
        var mediaPreview: UUID?
        var mediaQuery = ""
        /// Sidebar presentation: the side the rail is on, the window's outer edge.
        var railEdge: HorizontalEdge = .leading
        /// Sidebar presentation: the window controls are over the top of the rail.
        var hasWindowControls = false
        /// Sidebar presentation: moves the search row onto the window controls' line.
        var searchRowOffset: CGFloat = 0
        /// Sidebar presentation: Library covers the tab sidebar, so closing it shows the tabs again.
        var coversTabs = false

        /// Moves the preview through Media in grid order; false when there is no preview.
        @discardableResult
        func stepMediaPreview<Item: Identifiable>(by offset: Int, in items: [Item]) -> Bool where Item.ID == UUID {
            guard let mediaPreview else { return false }
            if let index = items.firstIndex(where: { $0.id == mediaPreview }), items.indices.contains(index + offset) {
                self.mediaPreview = items[index + offset].id
            }
            return true
        }
    }

    let navigationState = NavigationState()
    private let browserState: BrowserState
    private let presentation: Presentation
    let downloadsManager = DownloadsManager(profileIds: [])
    private var keyMonitor: Any?
    /// The Library yields to its browser for a page it opened.
    var onDismiss: (() -> Void)?
    /// Sidebar presentation: the close button, and Escape while Library has focus.
    var onClose: (() -> Void)?
    /// Sidebar presentation: the panel showing the media preview, whose keys Library handles too.
    weak var previewWindow: NSWindow?

    init(browserState: BrowserState, presentation: Presentation) {
        self.browserState = browserState
        self.presentation = presentation
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    override var acceptsFirstResponder: Bool { presentation != .overlay }

    override func mouseDown(with event: NSEvent) {
        guard presentation != .overlay else {
            super.mouseDown(with: event)
            return
        }
        // Unhandled blank-area clicks must end editing without closing Library.
        takeFocus()
    }

    /// Focuses Library itself rather than one of its controls. The browser window archives its first responder
    /// with its restorable state, which raises for a view controller, so the sidebar focuses its root view.
    func takeFocus() {
        view.window?.makeFirstResponder(presentation == .sidebar ? view : self)
    }

    /// Whether keyboard focus is inside Library rather than on the page beside it.
    var ownsFocus: Bool {
        guard let responder = viewIfLoaded?.window?.firstResponder else { return false }
        return responder === self || (responder as? NSView)?.isDescendant(of: view) == true
    }

    override func loadView() {
        let content = LibraryContentView(navigationState: navigationState, openInNewWindow: { [weak self] in
            guard let self else { return }
            let owner = BrowserWindowControllersManager.shared.controller(for: browserState.windowId)
                as? SpaceSessionWindowController
            owner?.openLibraryInNewWindow(section: self.navigationState.selection)
        }, browserState: browserState, presentation: presentation,
                                         downloadsManager: downloadsManager,
                                         openMedia: { [weak self] id in self?.openMedia(id) },
                                         openMediaPage: { [weak self] url in self?.openMediaPage(url) },
                                         close: { [weak self] in self?.onClose?() }) { [weak self] in
            self?.onDismiss?()
        }
        let host = ThemedHostingController(rootView: content, themeSource: browserState.themeContext)
        addChild(host)
        if presentation == .sidebar {
            // The sidebar's width is the column's or the dock's to set, never the content's.
            host.sizingOptions = []
            let root = LibrarySidebarRootView()
            root.identifier = Self.sidebarRootIdentifier
            root.addSubview(host.view)
            host.view.snp.makeConstraints { $0.edges.equalToSuperview() }
            view = root
        } else {
            view = host.view
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.viewIfLoaded?.window, window.isVisible,
                  event.window === window || (event.window != nil && event.window === self.previewWindow) else { return event }
            return self.handleKeyDown(event, in: window)
        }
    }

    private func handleKeyDown(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 53, modifiers.isEmpty, closeMediaPreview() {
            return nil
        }
        // In the preview's own panel the browser window does not get ⌘W.
        if event.window !== window, ShortcutsKey.eventKeys(for: event)?.matches(Shortcuts.key(for: .IDC_CLOSE_TAB)) == true {
            closeMediaPreview()
            return nil
        }
        // These run only with the browser window focused, and the tab switcher also needs it to see the keys released.
        if event.window !== window, Self.needsBrowserFocus(event) {
            closeMediaPreview()
            window.makeKey()
            return event.retargeted(to: window)
        }
        if event.keyCode == 123 || event.keyCode == 124, modifiers.isEmpty, navigationState.mediaPreview != nil,
           navigationState.stepMediaPreview(by: event.keyCode == 123 ? -1 : 1,
                                            in: ScreenshotMediaStore.shared.libraryItems(matching: navigationState.mediaQuery)) {
            return nil
        }
        switch presentation {
        case .sidebar:
            // The page and every other view keep their own Escape while they have the keys.
            guard event.keyCode == 53, modifiers.isEmpty, !event.isARepeat, event.window === window,
                  ownsFocus || window.firstResponder === window else { return event }
            if let handle = window.firstResponder as? LibrarySpaceDragHandle, handle.isDragging {
                handle.cancelOperation(nil)
                return nil
            }
            // Inline editors cancel their draft first, and a search field clears its text.
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
               !(editor.delegate is NSSearchField && editor.string.isEmpty) {
                return event
            }
            onClose?()
            return nil
        case .overlay, .standalone:
            guard navigationState.selection == .spaces, modifiers == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "f" else { return event }
            // Spaces has no search; keep Find from reaching the browser behind Library.
            return nil
        }
    }

    private static func needsBrowserFocus(_ event: NSEvent) -> Bool {
        if CommandDispatcher.interceptedPhiCommand(for: event) != nil { return true }
        guard let keys = ShortcutsKey.eventKeys(for: event) else { return false }
        return [CommandWrapper.IDC_TAB_SEARCH, .PHI_TOGGLE_SIDEBAR, .PHI_TOGGLE_CHATBAR]
            .contains { keys.matches(Shortcuts.key(for: $0)) }
    }

    /// The media preview for the sidebar presentation, which shows it over the whole window instead of inside the sidebar.
    func makeMediaPreviewController() -> NSViewController {
        let layer = LibraryMediaPreviewLayer(navigationState: navigationState, topInset: 0, inset: LibraryMediaPreview.windowInset,
                                             edit: { [weak self] id in self?.openMedia(id) },
                                             openPage: { [weak self] url in self?.openMediaPage(url) })
            .ignoresSafeArea(.container, edges: .top)
        let host = ThemedHostingController(rootView: layer, themeSource: browserState.themeContext)
        host.sizingOptions = []
        return host
    }

    /// Escape and dismissal close the media preview before the Library itself.
    @discardableResult
    func closeMediaPreview() -> Bool {
        guard navigationState.mediaPreview != nil else { return false }
        withAnimation(.easeIn(duration: 0.12)) { navigationState.mediaPreview = nil }
        return true
    }

    /// The editor covers what it was opened from, the preview or the grid; closing it returns there.
    private func openMedia(_ id: UUID) {
        guard let window = view.window else { return }
        let insets: NSEdgeInsets
        switch presentation {
        case .sidebar:
            let inset = LibraryMediaPreview.windowInset
            insets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        case .overlay:
            let inset = LibraryOverlayController.cardInset + LibraryMediaPreview.panelInset
            insets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        case .standalone:
            let inset = LibraryMediaPreview.panelInset
            insets = NSEdgeInsets(top: LibraryContentView.titlebarClearance + inset, left: inset, bottom: inset, right: inset)
        }
        PageScreenshotPresenter.openMedia(id: id, parent: window,
                                          placement: .init(insets: insets, cornerRadius: LibraryMediaPreview.cornerRadius,
                                                           needsScrim: navigationState.mediaPreview == nil))
    }

    private func openMediaPage(_ url: String) {
        browserState.createTab(url, customGuid: nil, focusAfterCreate: true)
        onDismiss?()
    }
}

/// The browser window moves by its background, which would take over drags of files out of Library.
private final class LibrarySidebarRootView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private extension NSEvent {
    func retargeted(to window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifierFlags, timestamp: timestamp,
                         windowNumber: window.windowNumber, context: nil, characters: characters ?? "",
                         charactersIgnoringModifiers: charactersIgnoringModifiers ?? "", isARepeat: isARepeat, keyCode: keyCode)
    }
}

extension NSView {
    /// Beside a page, as in the Library sidebar, keyboard shortcuts belong to the page unless this view's Library has focus.
    /// A section hidden behind the selected one has none.
    var ownsLibraryShortcuts: Bool {
        guard !isHiddenOrHasHiddenAncestor else { return false }
        var ancestor = superview
        while let view = ancestor, view.identifier != LibraryViewModule.sidebarRootIdentifier {
            ancestor = view.superview
        }
        guard let root = ancestor else { return true }
        return (window?.firstResponder as? NSView)?.isDescendant(of: root) == true
    }
}

private struct LibraryContentView: View {
    let navigationState: LibraryViewModule.NavigationState
    let openInNewWindow: () -> Void
    let browserState: BrowserState
    let presentation: LibraryViewModule.Presentation
    let downloadsManager: DownloadsManager
    let openMedia: (UUID) -> Void
    let openMediaPage: (String) -> Void
    let close: () -> Void
    let dismiss: () -> Void
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var selection: LibraryViewModule.Section {
        get { navigationState.selection }
        nonmutating set { navigationState.selection = newValue }
    }
    @State private var selectionAnimationTriggers: [LibraryViewModule.Section: Int] = [:]
    @State private var hoveredSection: LibraryViewModule.Section?
    @State private var sidebarWidth: CGFloat = Self.minimumSidebarWidth
    private var compactSidebar: Bool { sidebarWidth < Self.compactSidebarThreshold }
    @State private var floatingSidebarVisible = false
    @State private var hoveringFloatingSidebar = false

    private static let minimumSidebarWidth: CGFloat = 88
    private static let maximumSidebarWidth: CGFloat = 240
    private static let compactSidebarThreshold: CGFloat = 120
    static let titlebarClearance: CGFloat = 32

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    /// Private windows keep no history.
    private func isAvailable(_ section: LibraryViewModule.Section) -> Bool {
        switch section {
        case .history: return !browserState.isIncognito
        case .spaces, .downloads, .media: return true
        }
    }

    var body: some View {
        Group {
            switch presentation {
            case .standalone:
                HSplitView {
                    if !navigationState.sidebarCollapsed {
                        navigation(compact: compactSidebar)
                            .ignoresSafeArea(.container, edges: .top)
                            .frame(minWidth: Self.minimumSidebarWidth, idealWidth: sidebarWidth, maxWidth: Self.maximumSidebarWidth)
                            .background(LibrarySidebarPosition(width: sidebarWidth))
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                geometry.size.width
                            } action: { width in
                                guard !navigationState.sidebarCollapsed, width >= Self.minimumSidebarWidth else { return }
                                sidebarWidth = min(width, Self.maximumSidebarWidth)
                            }
                    }
                    // Keep the detail in place when the sidebar is removed so its
                    // search, reader, and internal split state survive collapsing.
                    content
                        .ignoresSafeArea(.container, edges: .top)
                        .layoutPriority(1)
                }
                .ignoresSafeArea(.container, edges: .top)
                .overlay(alignment: .leading) {
                    if navigationState.sidebarCollapsed {
                        floatingSidebar
                    }
                }
                .background(color(.windowBackground.withAlphaComponent(1)))
                .overlay {
                    LibraryMediaPreviewLayer(navigationState: navigationState, topInset: Self.titlebarClearance,
                                             inset: LibraryMediaPreview.panelInset,
                                             edit: openMedia, openPage: openMediaPage)
                        .ignoresSafeArea(.container, edges: .top)
                }
            case .overlay:
                HStack(spacing: 0) {
                    navigation(compact: false)
                        .frame(width: 136)
                    Rectangle()
                        .fill(color(.separator))
                        .frame(width: 1)
                    content
                }
                .background(color(.windowBackground.withAlphaComponent(1)))
                .overlay {
                    LibraryMediaPreviewLayer(navigationState: navigationState, topInset: 0, inset: LibraryMediaPreview.panelInset,
                                             edit: openMedia, openPage: openMediaPage)
                }
                .clipShape(.rect(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(color(.border), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            case .sidebar:
                // The sidebar's own backdrop shows through, as it does behind the tabs.
                HStack(spacing: 0) {
                    if navigationState.railEdge == .leading { rail }
                    content
                        .padding(.top, sidebarContentInset)
                    if navigationState.railEdge == .trailing { rail }
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .themedForeground(.textPrimary)
        .tint(color(.themeColor))
    }

    private var content: some View {
        LibrarySections(selection: selection, navigationState: navigationState,
                        isStandalone: presentation == .standalone) { section in
            if section == .spaces {
                return LibrarySpacesViewController(browserState: browserState,
                                                   topInset: presentation == .standalone ? Self.titlebarClearance : 0)
            }
            let page = LibrarySectionPage(section: section, navigationState: navigationState, browserState: browserState,
                                          presentation: presentation, downloadsManager: downloadsManager,
                                          openMedia: openMedia, openMediaPage: openMediaPage, dismiss: dismiss)
            let host = ThemedHostingController(rootView: page, themeSource: browserState.themeContext)
            host.sizingOptions = []
            host.safeAreaRegions = []
            return host
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if presentation != .sidebar {
                color(.contentOverlayBackground)
            }
        }
        .clipped()
        .onChange(of: selection) { _, section in
            // Files may have been moved or deleted since the list was last shown.
            if section == .downloads { downloadsManager.refreshDownloads() }
        }
    }

    /// A little wider than the window controls at its top.
    static let railWidth: CGFloat = 88
    private static let windowControlsHeight: CGFloat = 40

    /// Beside the rail the content starts at the top, its search row in line with the window controls.
    private var sidebarContentInset: CGFloat {
        navigationState.hasWindowControls && selection != .spaces ? navigationState.searchRowOffset : 0
    }

    /// The sidebar presentation's sections, centered, with opening the Library window and closing at the bottom.
    private var rail: some View {
        let isLeading = navigationState.railEdge == .leading
        let contentSide: Alignment = isLeading ? .trailing : .leading
        return VStack(spacing: 6) {
            // As tall as the two buttons at the bottom, which keeps the sections centered.
            Color.clear
                .frame(minHeight: navigationState.hasWindowControls ? Self.windowControlsHeight : 0, maxHeight: 94)
            Spacer(minLength: 0)
            ForEach(LibraryViewModule.Section.allCases.filter(isAvailable), id: \.self) { section in
                LibraryRailButton(symbol: section.symbol, title: section.title, isSelected: selection == section,
                                  bounces: selectionAnimationTriggers[section, default: 0]) {
                    selectionAnimationTriggers[section, default: 0] += 1
                    selection = section
                }
                .accessibilityAddTraits(selection == section ? [.isSelected] : [])
            }
            Spacer(minLength: 12)
            LibraryRailButton(symbol: isLeading ? "arrow.up.forward.square" : "arrow.up.backward.square",
                              title: NSLocalizedString("library.navigation.openInNewWindow", value: "Open Library in New Window", comment: "Profile menu - Opens Library in a separate window"),
                              isSmall: true, action: openInNewWindow)
                .accessibilityIdentifier("library.openInNewWindow")
            LibraryRailButton(symbol: navigationState.coversTabs ? (isLeading ? "chevron.backward" : "chevron.forward") : "xmark",
                              title: navigationState.coversTabs
                                  ? NSLocalizedString("library.navigation.backToTabs", value: "Back to Tabs", comment: "Library sidebar - Closes Library and shows the tabs it covers")
                                  : NSLocalizedString("library.navigation.closeLibrary", value: "Close Library", comment: "Library sidebar - Closes Library beside the page"),
                              isSmall: true, action: close)
                .accessibilityIdentifier("library.close")
        }
        .padding(.vertical, 10)
        .frame(width: Self.railWidth)
        .frame(maxHeight: .infinity)
        .overlay(alignment: contentSide) {
            Rectangle()
                .fill(color(.border))
                .frame(width: 1)
        }
        // The shadow the rail casts on the content, which shares its backdrop.
        .overlay(alignment: contentSide) {
            LinearGradient(colors: [.black.opacity(appearance.isDark ? 0.12 : 0.04), .clear],
                           startPoint: isLeading ? .leading : .trailing, endPoint: isLeading ? .trailing : .leading)
                .frame(width: 12)
                .offset(x: isLeading ? 12 : -12)
                .allowsHitTesting(false)
        }
        .zIndex(1)
    }

    private var floatingSidebar: some View {
        Color.clear
            .frame(width: floatingSidebarVisible ? sidebarWidth + 10 : 15)
            .contentShape(.rect)
            .overlay(alignment: .leading) {
                if floatingSidebarVisible {
                    navigation(compact: compactSidebar, floating: true)
                        .frame(width: sidebarWidth)
                        .clipShape(.rect(cornerRadius: 14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(color(.border), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .shadow(color: .black.opacity(0.18), radius: 8, x: 2, y: 2)
                        .padding(.leading, 5)
                        .padding(.top, Self.titlebarClearance)
                        .padding(.bottom, 5)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("library.sidebarReveal")
            .onHover { hovering in
                hoveringFloatingSidebar = hovering
                if hovering {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        floatingSidebarVisible = true
                    }
                }
            }
            .task(id: hoveringFloatingSidebar) {
                guard !hoveringFloatingSidebar else { return }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.15)) {
                    floatingSidebarVisible = false
                }
            }
            .onDisappear {
                hoveringFloatingSidebar = false
                floatingSidebarVisible = false
            }
    }

    private func navigation(compact: Bool, floating: Bool = false) -> some View {
        VStack(spacing: 12) {
            ForEach(LibraryViewModule.Section.allCases.filter(isAvailable), id: \.self) { section in
                Button {
                    selectionAnimationTriggers[section, default: 0] += 1
                    selection = section
                } label: {
                    VStack(spacing: compact ? 4 : 9) {
                        Image(systemName: section.symbol)
                            .font(.system(size: compact ? 20 : 25, weight: .regular))
                            .frame(width: 30, height: compact ? 24 : 30)
                            .foregroundStyle(color(.themeColor))
                            .symbolEffect(.bounce, options: .speed(1.6),
                                          value: reduceMotion ? 0 : selectionAnimationTriggers[section, default: 0])
                        Text(section.title)
                            .foregroundStyle(color(.textPrimary))
                            .font(.system(size: compact ? 11 : 12, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(height: compact ? 14 : 15)
                    }
                    .padding(.horizontal, compact ? 2 : 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: compact ? 56 : 88)
                    .background {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(selection == section
                                  ? color(.themeColor).opacity(appearance.isDark ? 0.22 : 0.12)
                                  : Color.clear)
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(color(.hover).opacity(hoveredSection == section ? 1 : 0))
                            }
                    }
                    .contentShape(.rect)
                    .scaleEffect(!reduceMotion && hoveredSection == section ? 1.025 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredSection == section)
                }
                .buttonStyle(.plain)
                .help(section.title)
                .accessibilityLabel(section.title)
                .onHover { hovering in
                    if hovering {
                        hoveredSection = section
                    } else if hoveredSection == section {
                        hoveredSection = nil
                    }
                }
                .accessibilityAddTraits(selection == section ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, compact ? 6 : 10)
        .padding(.vertical, 24)
        .frame(minWidth: Self.minimumSidebarWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .overlay(alignment: .bottom) {
            sidebarButton(floating: floating)
                .padding(.bottom, 16)
        }
        .background(color(.windowBackground.withAlphaComponent(1)))
        .onHover { if !$0 { hoveredSection = nil } }
        .onDisappear { hoveredSection = nil }
    }

    private func sidebarButton(floating: Bool) -> some View {
        let isOverlay = presentation == .overlay
        let title = isOverlay
            ? NSLocalizedString("library.navigation.openInNewWindow", value: "Open Library in New Window", comment: "Profile menu - Opens Library in a separate window")
            : floating
                ? NSLocalizedString("library.navigation.showSidebar", value: "Show Sidebar", comment: "Library - Tooltip and accessibility label for expanding the navigation sidebar")
                : NSLocalizedString("library.navigation.hideSidebar", value: "Hide Sidebar", comment: "Library - Tooltip and accessibility label for collapsing the navigation sidebar")
        return Button {
            if isOverlay {
                openInNewWindow()
            } else {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    navigationState.sidebarCollapsed = !floating
                }
            }
        } label: {
            Image(systemName: isOverlay ? "arrow.up.forward.square" : "sidebar.left")
                .font(.system(size: 17))
                .foregroundStyle(color(.themeColor))
                .frame(width: 32, height: 32)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(isOverlay ? "library.openInNewWindow" : floating ? "library.showSidebar" : "library.hideSidebar")
    }
}

private struct LibrarySectionPage: View {
    let section: LibraryViewModule.Section
    let navigationState: LibraryViewModule.NavigationState
    let browserState: BrowserState
    let presentation: LibraryViewModule.Presentation
    let downloadsManager: DownloadsManager
    let openMedia: (UUID) -> Void
    let openMediaPage: (String) -> Void
    let dismiss: () -> Void
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        page
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Keep standalone content below the window controls in both sidebar states.
            .padding(.top, presentation == .standalone && section != .downloads ? LibraryContentView.titlebarClearance : 0)
            .themedForeground(.textPrimary)
            .tint(ThemedColor.themeColor.swiftUIColor(theme: theme, appearance: appearance))
    }

    @ViewBuilder
    private var page: some View {
        switch section {
        case .spaces:
            // Not a SwiftUI page: LibrarySpacesViewController.
            EmptyView()
        case .history:
            if presentation == .sidebar {
                LibraryHistoryView(browserState: browserState, dismiss: dismiss)
            } else {
                LibraryFullHistoryView(browserState: browserState, dismiss: dismiss)
            }
        case .downloads:
            AllDownloadsListView(downloadsManager: downloadsManager, compact: presentation == .sidebar)
        case .media:
            LibraryMediaView(store: .shared, query: Bindable(navigationState).mediaQuery,
                             isPreviewing: navigationState.mediaPreview != nil,
                             compact: presentation == .sidebar,
                             open: openMedia, openPage: openMediaPage) { id in
                withAnimation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.12)) {
                    navigationState.mediaPreview = id
                }
            }
        }
    }
}

private struct LibrarySections: NSViewControllerRepresentable {
    /// Has SwiftUI update the controller when it changes.
    let selection: LibraryViewModule.Section
    let navigationState: LibraryViewModule.NavigationState
    let isStandalone: Bool
    let makePage: (LibraryViewModule.Section) -> NSViewController

    func makeNSViewController(context: Context) -> LibrarySectionsController {
        LibrarySectionsController(selection: { [navigationState] in navigationState.selection },
                                  isStandalone: isStandalone, makePage: makePage)
    }

    func updateNSViewController(_ controller: LibrarySectionsController, context: Context) {
        controller.selectionDidChange()
    }
}

/// One stay in a section: reported when the section comes up, and again when this is released because another
/// section was selected or Library closed.
private final class LibrarySectionVisit {
    private let properties: [String: Any]
    private let capture: LibrarySectionsController.Capture
    private let start = ProcessInfo.processInfo.systemUptime

    init(section: LibraryViewModule.Section, isStandalone: Bool, capture: @escaping LibrarySectionsController.Capture) {
        properties = ["section": section.analyticsName, "is_standalone_window": isStandalone]
        self.capture = capture
        capture("library_section_viewed", properties)
    }

    deinit {
        let duration = max(0, ProcessInfo.processInfo.systemUptime - start)
        capture("library_section_left", properties.merging(["duration_seconds": duration]) { current, _ in current })
    }
}

/// Builds a section when it is first selected, keeps it hidden behind the others, and tears all of them down
/// once Library has left its window.
final class LibrarySectionsController: NSViewController {
    typealias Capture = (_ event: String, _ properties: [String: Any]) -> Void

    private final class ContainerView: NSView {
        var windowDidChange: (() -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowDidChange?()
        }
    }

    private let makePage: (LibraryViewModule.Section) -> NSViewController
    private(set) var pages: [LibraryViewModule.Section: NSViewController] = [:]
    /// Read when needed: it can change while Library is closed, when SwiftUI does not update the controller.
    private let selection: () -> LibraryViewModule.Section
    private var shown: LibraryViewModule.Section? {
        didSet {
            visit = nil
            visit = shown.map { LibrarySectionVisit(section: $0, isStandalone: isStandalone, capture: capture) }
        }
    }
    private var visit: LibrarySectionVisit?
    private let isStandalone: Bool
    private let capture: Capture

    init(selection: @escaping () -> LibraryViewModule.Section,
         isStandalone: Bool = false,
         capture: @escaping Capture = { PostHogSDK.shared.capture($0, properties: $1) },
         makePage: @escaping (LibraryViewModule.Section) -> NSViewController) {
        self.selection = selection
        self.isStandalone = isStandalone
        self.capture = capture
        self.makePage = makePage
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let container = ContainerView()
        container.clipsToBounds = true
        container.windowDidChange = { [weak self] in self?.windowDidChange() }
        view = container
    }

    func selectionDidChange() {
        guard selection() != shown else { return }
        // After Library's width changes for the section, so a page is laid out once, at its own width.
        DispatchQueue.main.async { [weak self] in self?.showSelection() }
    }

    /// Only the shown page follows the size; a hidden one catches up when it is shown.
    override func viewDidLayout() {
        super.viewDidLayout()
        guard let page = shown.flatMap({ pages[$0] })?.view, page.frame != view.bounds else { return }
        page.frame = view.bounds
    }

    private func showSelection() {
        let selection = selection()
        guard let window = view.window, shown != selection else { return }
        if let previous = shown.flatMap({ pages[$0] })?.view {
            if (window.firstResponder as? NSView)?.isDescendant(of: previous) == true {
                window.makeFirstResponder(nil)
            }
            previous.isHidden = true
        }
        shown = selection
        if let page = pages[selection] {
            page.view.isHidden = false
        } else {
            let page = makePage(selection)
            pages[selection] = page
            addChild(page)
            page.view.autoresizingMask = []
            page.view.frame = view.bounds
            view.addSubview(page.view)
        }
        view.needsLayout = true
    }

    private func windowDidChange() {
        guard view.window == nil else {
            showSelection()
            return
        }
        // Moving to another place in the window also takes the view out of it for a moment.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window == nil else { return }
            self.pages.values.forEach {
                $0.view.removeFromSuperview()
                $0.removeFromParent()
            }
            self.pages = [:]
            self.shown = nil
        }
    }
}

private struct LibraryRailButton: View {
    let symbol: String
    let title: String
    var isSelected = false
    var bounces = 0
    /// For the secondary actions at the bottom of the rail, which show no title.
    var isSmall = false
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: isSmall ? 15 : 20, weight: isSmall ? .semibold : .regular))
                    .symbolEffect(.bounce, options: .speed(1.6), value: reduceMotion ? 0 : bounces)
                    .frame(height: isSmall ? 30 : 24)
                if !isSmall {
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 2)
                        .frame(height: 14)
                }
            }
            .foregroundStyle(color(.bookmarkFolderStroke))
            .frame(width: isSmall ? 36 : 76, height: isSmall ? 30 : 56)
            .background {
                RoundedRectangle(cornerRadius: isSmall ? 8 : 11)
                    .fill(isSelected ? color(.bookmarkFolderStroke).opacity(0.12) : Color.clear)
                    .overlay {
                        RoundedRectangle(cornerRadius: isSmall ? 8 : 11)
                            .fill(color(.hover).opacity(isHovered ? 1 : 0))
                    }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .scaleEffect(!reduceMotion && isHovered ? 1.04 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .onDisappear { isHovered = false }
    }
}

/// The open Media item, over the content it was opened from: Library's own, or the page beside the sidebar.
struct LibraryMediaPreviewLayer: View {
    let navigationState: LibraryViewModule.NavigationState
    let topInset: CGFloat
    let inset: CGFloat
    let edit: (UUID) -> Void
    let openPage: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if navigationState.selection == .media, let id = navigationState.mediaPreview {
            let items = ScreenshotMediaStore.shared.libraryItems(matching: navigationState.mediaQuery)
            LibraryMediaPreview(store: .shared, items: items, id: id, topInset: topInset, inset: inset,
                                close: {
                                    withAnimation(reduceMotion ? nil : .easeIn(duration: 0.12)) {
                                        navigationState.mediaPreview = nil
                                    }
                                },
                                step: { navigationState.stepMediaPreview(by: $0, in: items) },
                                edit: edit,
                                openPage: openPage)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
        }
    }
}

/// The native History page, opening pages in new tabs of the Library's browser window.
private struct LibraryFullHistoryView: NSViewControllerRepresentable {
    let browserState: BrowserState
    let dismiss: () -> Void

    func makeNSViewController(context: Context) -> NativeHistoryViewController {
        NativeHistoryViewController(browserState: browserState, initialTab: .visits, host: .library(dismiss: dismiss))
    }

    func updateNSViewController(_ controller: NativeHistoryViewController, context: Context) {}
}

/// HSplitView has no divider-position binding. Restore the saved width once when
/// the sidebar is inserted, then leave subsequent divider dragging to SwiftUI.
private struct LibrarySidebarPosition: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> Anchor { Anchor(width: width) }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private let width: CGFloat

        init(width: CGFloat) {
            self.width = width
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                var ancestor = self.superview
                while let view = ancestor {
                    if let split = view as? NSSplitView {
                        guard split.arrangedSubviews.count == 2 else { return }
                        split.setPosition(self.width, ofDividerAt: 0)
                        return
                    }
                    ancestor = view.superview
                }
            }
        }
    }
}
