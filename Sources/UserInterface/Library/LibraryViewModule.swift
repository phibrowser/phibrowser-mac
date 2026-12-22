// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import PostHog
import SnapKit
import SwiftUI

/// Owns Library navigation and content independently of its window presentation.
final class LibraryViewModule: NSViewController {
    enum Presentation {
        /// In the browser window beside the page: over the tab sidebar, or docked where there is none.
        case sidebar
        case standalone
    }

    /// Tags the sidebar presentation's root so its search fields claim Find only while it has focus.
    static let sidebarRootIdentifier = NSUserInterfaceItemIdentifier("library.sidebarRoot")

    enum Section: Int, CaseIterable {
        /// Mirage's Folio library page, hosted in the pane as the window's
        /// off-strip pane tab (`BrowserState.libraryPaneTab`).
        case folio
        case spaces, history, downloads, media

        var analyticsName: String {
            switch self {
            case .folio: return "folio"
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
            case .folio:
                return NSLocalizedString("library.navigation.folio", value: "Folio", comment: "Library - Saved content category")
            case .media:
                return NSLocalizedString("library.navigation.media", value: "Media", comment: "Library - Saved screenshots category")
            }
        }

        var symbol: String {
            switch self {
            case .downloads: return "arrow.down.circle"
            case .spaces: return "square.stack.3d.up"
            case .history: return "clock.arrow.circlepath"
            case .folio: return "book"
            case .media: return "photo.on.rectangle"
            }
        }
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
        /// Sidebar presentation: the top corner of Library the window controls are in, if any.
        var windowControls: HorizontalEdge?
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
    private let downloadsManager = DownloadsManager(profileIds: [])
    private var keyMonitor: Any?
    /// The Library yields to its browser: a page it opened, or a Folio link that became a tab.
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

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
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
        if event.keyCode == 123 || event.keyCode == 124, modifiers.isEmpty, navigationState.mediaPreview != nil,
           navigationState.stepMediaPreview(by: event.keyCode == 123 ? -1 : 1,
                                            in: ScreenshotMediaStore.shared.libraryItems(matching: navigationState.mediaQuery)) {
            return nil
        }
        switch presentation {
        case .sidebar:
            // Beside a live page, Library takes Escape only while it has focus.
            guard event.keyCode == 53, modifiers.isEmpty, event.window === window, ownsFocus else { return event }
            if let handle = window.firstResponder as? LibrarySpaceDragHandle.Handle, handle.isDragging {
                handle.cancelOperation(nil)
                return nil
            }
            // Let inline editors consume Escape to cancel their draft first.
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
                return event
            }
            onClose?()
            return nil
        case .standalone:
            guard navigationState.selection == .spaces, modifiers == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "f" else { return event }
            // Spaces has no search; keep Find from reaching the browser behind Library.
            return nil
        }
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

    /// The editor takes the preview's place; closing it returns to the preview.
    private func openMedia(_ id: UUID) {
        guard let window = view.window else { return }
        let insets: NSEdgeInsets
        switch presentation {
        case .sidebar:
            let inset = LibraryMediaPreview.windowInset
            insets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        case .standalone:
            let inset = LibraryMediaPreview.panelInset
            insets = NSEdgeInsets(top: LibraryContentView.titlebarClearance + inset, left: inset, bottom: inset, right: inset)
        }
        PageScreenshotPresenter.openMedia(id: id, parent: window,
                                          placement: .init(insets: insets, cornerRadius: LibraryMediaPreview.cornerRadius)) { [weak self] in
            self?.navigationState.mediaPreview = id
        }
    }

    private func openMediaPage(_ url: String) {
        browserState.createTab(url, customGuid: nil, focusAfterCreate: true)
        onDismiss?()
    }
}

extension EnvironmentValues {
    /// Extra room before a section's search row in the Library sidebar, for the window controls.
    @Entry var librarySearchRowInset: CGFloat = 0
}

/// The browser window moves by its background, which would take over drags of files out of Library.
private final class LibrarySidebarRootView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

extension NSView {
    /// Beside a page, as in the Library sidebar, keyboard shortcuts belong to the page unless this view's Library has focus.
    var ownsLibraryShortcuts: Bool {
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
    @State private var folioFlagEnabled = SaveForLaterService.featureEnabled
    /// Folio is never offered in an off-the-record window: Mirage, which
    /// serves the library page, does not run there (see
    /// `SaveForLaterService.isAvailable(in:)`).
    private var folioAvailable: Bool { folioFlagEnabled && !browserState.isIncognito }
    @State private var sidebarWidth: CGFloat = Self.minimumSidebarWidth
    private var compactSidebar: Bool { sidebarWidth < Self.compactSidebarThreshold }
    @State private var floatingSidebarVisible = false
    @State private var hoveringFloatingSidebar = false

    private static let minimumSidebarWidth: CGFloat = 80
    private static let maximumSidebarWidth: CGFloat = 240
    private static let compactSidebarThreshold: CGFloat = 108
    static let titlebarClearance: CGFloat = 32

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    /// Private windows keep no history.
    private func isAvailable(_ section: LibraryViewModule.Section) -> Bool {
        switch section {
        case .folio: return folioAvailable
        case .history: return !browserState.isIncognito
        case .spaces, .downloads, .media: return true
        }
    }

    var body: some View {
        Group {
            if presentation == .standalone {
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
            } else {
                // The sidebar's own backdrop shows through, as it does behind the tabs.
                HStack(spacing: 0) {
                    rail
                    content
                        .environment(\.librarySearchRowInset, searchesBesideWindowControls ? Self.windowControlsWidth - Self.railWidth : 0)
                        .padding(.top, sidebarContentInset)
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .themedForeground(.textPrimary)
        .tint(color(.themeColor))
        .task(id: selection) {
            folioFlagEnabled = SaveForLaterService.featureEnabled
            if selection == .folio, !folioAvailable {
                // Folio went away under a stale selection: fall back.
                selection = .downloads
                return
            }
            PostHogSDK.shared.capture("library_section_viewed", properties: [
                "section": selection.analyticsName,
                "is_standalone_window": presentation == .standalone,
            ])
        }
        // The Folio app connecting or quitting flips Folio while the Library
        // is open; re-read it rather than wait for the next selection.
        .onReceive(NotificationCenter.default.publisher(for: .agentCompanionsDidChange)) { _ in
            folioFlagEnabled = SaveForLaterService.featureEnabled
            if selection == .folio, !folioAvailable {
                selection = .downloads
            }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if selection == .downloads {
                AllDownloadsListView(downloadsManager: downloadsManager, compact: presentation == .sidebar)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if selection == .media {
                LibraryMediaView(store: .shared, query: Bindable(navigationState).mediaQuery,
                                 isPreviewing: navigationState.mediaPreview != nil,
                                 compact: presentation == .sidebar,
                                 open: openMedia, openPage: openMediaPage) { id in
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.12)) {
                        navigationState.mediaPreview = id
                    }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, presentation == .standalone ? Self.titlebarClearance : 0)
            } else if selection == .history {
                LibraryHistoryView(browserState: browserState, compact: presentation == .sidebar, dismiss: dismiss)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, presentation == .standalone ? Self.titlebarClearance : 0)
            } else if selection == .folio {
                LibraryFolioPane(browserState: browserState, dismiss: dismiss)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Keep the page below the window controls, as the Spaces cards are.
                    .padding(.top, presentation == .standalone ? Self.titlebarClearance : 0)
            } else {
                LibrarySpacesView(browserState: browserState)
                    // Keep standalone cards below the window controls in both sidebar states.
                    .padding(.top, presentation == .standalone ? Self.titlebarClearance : 0)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if presentation == .standalone {
                color(.contentOverlayBackground)
            }
        }
        .clipped()
    }

    private static let railWidth: CGFloat = 52
    private static let windowControlsWidth: CGFloat = 76
    private static let windowControlsHeight: CGFloat = 40

    /// The search row is wide enough to start after the window controls, but not to end before them.
    private var searchesBesideWindowControls: Bool {
        guard navigationState.windowControls == .leading else { return false }
        switch selection {
        case .history, .downloads, .media: return true
        case .folio, .spaces: return false
        }
    }

    private var sidebarContentInset: CGFloat {
        if searchesBesideWindowControls { return navigationState.searchRowOffset }
        return navigationState.windowControls == nil ? 0 : Self.windowControlsHeight
    }

    /// The sidebar presentation's sections, centered, with opening the Library window and closing at the bottom.
    private var rail: some View {
        VStack(spacing: 6) {
            // As tall as the two buttons at the bottom, which keeps the sections centered.
            Color.clear
                .frame(minHeight: navigationState.windowControls == .leading ? Self.windowControlsHeight : 0, maxHeight: 82)
            Spacer(minLength: 0)
            ForEach(LibraryViewModule.Section.allCases.filter(isAvailable), id: \.self) { section in
                railButton(symbol: section.symbol, title: section.title, isSelected: selection == section,
                           isHovered: hoveredSection == section,
                           bounces: selectionAnimationTriggers[section, default: 0]) {
                    selectionAnimationTriggers[section, default: 0] += 1
                    selection = section
                }
                .onHover { hovering in
                    if hovering {
                        hoveredSection = section
                    } else if hoveredSection == section {
                        hoveredSection = nil
                    }
                }
                .scaleEffect(!reduceMotion && hoveredSection == section ? 1.04 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredSection == section)
                .accessibilityAddTraits(selection == section ? [.isSelected] : [])
            }
            Spacer(minLength: 12)
            railButton(symbol: "arrow.up.forward.square",
                       title: NSLocalizedString("library.navigation.openInNewWindow", value: "Open Library in New Window", comment: "Profile menu - Opens Library in a separate window"),
                       isSelected: false, isHovered: false, bounces: 0, action: openInNewWindow)
                .accessibilityIdentifier("library.openInNewWindow")
            railButton(symbol: navigationState.coversTabs ? "chevron.backward" : "xmark",
                       title: navigationState.coversTabs
                           ? NSLocalizedString("library.navigation.backToTabs", value: "Back to Tabs", comment: "Library sidebar - Closes Library and shows the tabs it covers")
                           : NSLocalizedString("library.navigation.closeLibrary", value: "Close Library", comment: "Library sidebar - Closes Library beside the page"),
                       isSelected: false, isHovered: false, bounces: 0, action: close)
                .accessibilityIdentifier("library.close")
        }
        .padding(.vertical, 10)
        .frame(width: Self.railWidth)
        .frame(maxHeight: .infinity)
        .onHover { if !$0 { hoveredSection = nil } }
        .onDisappear { hoveredSection = nil }
    }

    private func railButton(symbol: String, title: String, isSelected: Bool, isHovered: Bool, bounces: Int,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(color(.themeColor))
                .symbolEffect(.bounce, options: .speed(1.6), value: reduceMotion ? 0 : bounces)
                .frame(width: 38, height: 38)
                .background {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(isSelected ? color(.themeColor).opacity(appearance.isDark ? 0.22 : 0.12) : Color.clear)
                        .overlay {
                            RoundedRectangle(cornerRadius: 9)
                                .fill(color(.hover).opacity(isHovered ? 1 : 0))
                        }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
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
                    VStack(spacing: 9) {
                        Image(systemName: section.symbol)
                            .font(.system(size: compact ? 22 : 25, weight: .regular))
                            .frame(width: 30, height: 30)
                            .foregroundStyle(color(.themeColor))
                            .symbolEffect(.bounce, options: .speed(1.6),
                                          value: reduceMotion ? 0 : selectionAnimationTriggers[section, default: 0])
                        if !compact {
                            Text(section.title)
                                .foregroundStyle(color(.textPrimary))
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, compact ? 0 : 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: compact ? 48 : 88)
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
        .padding(.horizontal, 10)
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
        let title = floating
            ? NSLocalizedString("library.navigation.showSidebar", value: "Show Sidebar", comment: "Library - Tooltip and accessibility label for expanding the navigation sidebar")
            : NSLocalizedString("library.navigation.hideSidebar", value: "Hide Sidebar", comment: "Library - Tooltip and accessibility label for collapsing the navigation sidebar")
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                navigationState.sidebarCollapsed = !floating
            }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 17))
                .foregroundStyle(color(.themeColor))
                .frame(width: 32, height: 32)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(floating ? "library.showSidebar" : "library.hideSidebar")
    }
}

/// The open Media item, over the content it was opened from: the standalone window's, or the page beside the sidebar.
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

/// The Folio pane: Mirage's library page, a Chromium tab of the Library's
/// window that the Library hosts off the strip (`BrowserState.libraryPaneTab`).
/// The pane asks for the tab when it enters a window and closes it when it
/// leaves one — a section switch, Library closing beside the page or the
/// standalone window closing — so the page lives exactly as long as it is on
/// screen.
private struct LibraryFolioPane: NSViewRepresentable {
    let browserState: BrowserState
    /// The Library yields to its browser window: a link followed inside the
    /// page adopted the tab into the strip, which now shows that page.
    let dismiss: () -> Void

    func makeNSView(context: Context) -> LibraryFolioPaneHostView {
        LibraryFolioPaneHostView(browserState: browserState, dismiss: dismiss)
    }

    func updateNSView(_ view: LibraryFolioPaneHostView, context: Context) {}

    static func dismantleNSView(_ view: LibraryFolioPaneHostView, coordinator: ()) {
        view.unmount()
    }
}

/// Hosts the pane tab's native view edge to edge. A Chromium web view mounted
/// outside the browser window's page container draws itself, in whichever
/// window it is in — the browser window beside the page or the standalone
/// Library window — as Peek's and Reader's do.
final class LibraryFolioPaneHostView: NSView {
    private weak var browserState: BrowserState?
    private let dismiss: () -> Void
    private var subscriptions = Set<AnyCancellable>()
    private weak var hostedTab: Tab?
    private weak var hostedWebView: NSView?

    init(browserState: BrowserState, dismiss: @escaping () -> Void) {
        self.browserState = browserState
        self.dismiss = dismiss
        super.init(frame: .zero)
        wantsLayer = true
        // Synchronous on purpose: `libraryPaneTabWillBeRemoved` runs inside
        // Chromium's close turn, and the view must leave before the
        // WebContents is destroyed.
        browserState.$libraryPaneTab
            .sink { [weak self] tab in self?.host(tab) }
            .store(in: &subscriptions)
        browserState.libraryPaneTabAdopted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.dismiss()
                // Library stays on screen, so a fresh library page takes the place of the one that left for the strip.
                if self.window != nil {
                    self.browserState?.requestLibraryPaneTab()
                }
            }
            .store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let browserState else { return }
        if window == nil {
            unmount()
            return
        }
        host(browserState.libraryPaneTab)
        browserState.requestLibraryPaneTab()
    }

    /// Leaves the window's pane tab: detaches the page and closes the tab.
    func unmount() {
        detachHostedWebView()
        browserState?.closeLibraryPane()
    }

    private func host(_ tab: Tab?) {
        guard let window else { return }
        if let tab, tab === hostedTab, hostedWebView?.superview === self { return }
        detachHostedWebView()
        guard let tab else { return }
        guard let webView = tab.webContentView else {
            // Without a native view there is nothing to host — show the page
            // as a tab instead of an empty pane. Deferred: this runs inside
            // the publish of `libraryPaneTab`, before the value is stored.
            AppLogWarn("📚 [LibraryPane] tab \(tab.guid) has no webContentView — expanding into a tab")
            DispatchQueue.main.async { [weak browserState] in
                browserState?.expandLibraryPaneIntoTab()
            }
            return
        }
        hostedTab = tab
        hostedWebView = webView
        webView.removeFromSuperview()
        webView.frame = bounds
        webView.autoresizingMask = [.width, .height]
        addSubview(webView)
        if window.isKeyWindow {
            window.makeFirstResponder(webView)
            tab.webContentWrapper?.focus()
        }
    }

    private func detachHostedWebView() {
        if let hostedWebView, hostedWebView.superview === self {
            hostedWebView.removeFromSuperview()
        }
        hostedWebView = nil
        hostedTab = nil
    }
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
