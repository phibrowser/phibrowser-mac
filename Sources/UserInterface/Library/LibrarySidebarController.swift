// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import Observation
import SwiftUI

/// Shows Library beside the page, which stays live, in the vertical layouts:
/// over the tab sidebar, as Arc does, or docked at the page area's leading
/// edge in a standalone window whose sidebar is collapsed.
@MainActor
final class LibrarySidebarController {
    enum Placement: Equatable {
        /// In the sidebar's place, at Library's own width.
        case coveringTabs
        /// At the page area's leading edge.
        case docked
    }

    private final class PreviewPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private weak var session: SpaceSessionWindowController?
    let module: LibraryViewModule
    private let pane: LibraryPaneView
    /// Where Library is; nil once it starts to leave.
    private(set) var placement: Placement?
    var isVisible: Bool { placement != nil }
    /// Still holds the pane while it slides out.
    private weak var host: LibraryHost?
    private var layoutSubscriptions = Set<AnyCancellable>()
    private var previewPanel: PreviewPanel?
    private var previewObservers: [NSObjectProtocol] = []
    private var themeSubscription: AnyCancellable?

    init(session: SpaceSessionWindowController) {
        self.session = session
        module = LibraryViewModule(browserState: session.browserState, presentation: .sidebar)
        pane = LibraryPaneView(content: module.view, themeSource: session.browserState.themeContext)
        module.onClose = { [weak self] in self?.dismiss() }
        observeMediaPreview()
        observeSelection()
    }

    func show(section: LibraryViewModule.Section? = nil) {
        guard let session, session.window != nil else { return }
        if let section { module.navigationState.selection = section }
        guard !isVisible else { return }
        place()
        AppLogInfo("📚 [LibrarySidebar] show placement=\(String(describing: placement)) section=\(module.navigationState.selection.analyticsName)")
        observeLayout()
        // Escape and Find go to Library until the page is clicked.
        module.takeFocus()
    }

    /// Not animated, it also ends a slide out that is still on its way.
    func dismiss(restoresFocus: Bool = true, animated: Bool = true) {
        guard isVisible else {
            if !animated { host?.hideLibrary(animated: false) }
            return
        }
        AppLogInfo("📚 [LibrarySidebar] dismiss placement=\(String(describing: placement))")
        let ownedFocus = module.ownsFocus
        if ownedFocus {
            // End field editing before the field leaves the window.
            module.view.window?.makeFirstResponder(nil)
        }
        layoutSubscriptions.removeAll()
        module.navigationState.mediaPreview = nil
        hidePreviewPanel()
        placement = nil
        host?.hideLibrary(animated: animated)
        session?.refreshTrafficLightVisibility()
        if restoresFocus, ownedFocus {
            session?.mainSplitViewController.webContentContainerViewController.focusWebContent()
        }
    }

    /// ⌘W with Library open closes what Library shows instead of the tab.
    func handleCloseTab() -> Bool {
        guard isVisible else { return false }
        if !module.closeMediaPreview() { dismiss() }
        return true
    }

    // MARK: Placement

    private var width: CGFloat {
        module.navigationState.selection.sidebarWidth(spaceCount: SpaceManager.shared.userSpaces.count)
    }

    private func updateWidth() {
        guard isVisible else { return }
        host?.setLibraryWidth(width, pushesPage: module.navigationState.selection.pushesPage, animated: true)
    }

    /// Puts Library where the window's layout calls for it.
    private func place() {
        guard let session else { return }
        let split = session.mainSplitViewController
        let covers = session.isHosted || !split.isSidebarCollapsed
        let newHost: LibraryHost = covers ? split : split.webContentContainerViewController
        if let host, host !== newHost { host.hideLibrary(animated: false) }
        host = newHost
        placement = covers ? .coveringTabs : .docked
        module.navigationState.coversTabs = !split.isSidebarCollapsed
        updateWindowControls()
        newHost.showLibrary(pane, width: width, pushesPage: module.navigationState.selection.pushesPage, animated: true)
        session.refreshTrafficLightVisibility()
        updatePreviewPanel()
    }

    /// In the sidebar's place Library has its rail at the window's edge, under the window controls,
    /// which full screen hides.
    private func updateWindowControls() {
        guard let state = session?.browserState else { return }
        let navigation = module.navigationState
        let covers = placement == .coveringTabs
        let railEdge: HorizontalEdge = covers && SidebarPosition.isOnRight ? .trailing : .leading
        let hasWindowControls = covers && !state.isInFullScreenMode
        // The row's center is 26 points below the top of its section.
        let offset = SpaceSessionWindowController.chromeRowCenter(for: state.layoutMode) - 26
        if navigation.railEdge != railEdge { navigation.railEdge = railEdge }
        if navigation.hasWindowControls != hasWindowControls { navigation.hasWindowControls = hasWindowControls }
        if navigation.searchRowOffset != offset { navigation.searchRowOffset = offset }
        pane.updatePageEdgeShadow(WebContentLayout(browserState: state), visible: covers)
    }

    private func observeSelection() {
        withObservationTracking {
            _ = module.navigationState.selection
        } onChange: { [weak self] in
            // Called before the change lands.
            DispatchQueue.main.async {
                guard let self else { return }
                self.updateWidth()
                self.observeSelection()
            }
        }
    }

    private func observeLayout() {
        layoutSubscriptions.removeAll()
        guard let session else { return }
        let state = session.browserState
        // A new layout mode, or showing or hiding the sidebar, leaves Library. Asynchronous, so the layout has settled.
        state.$layoutMode.map { _ in }
            .merge(with: session.mainSplitViewController.sidebarCollapsedPublisher.dropFirst().map { _ in })
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.dismiss() }
            .store(in: &layoutSubscriptions)
        // Full screen, and the settings for the sidebar's side and the page's edges.
        state.$isInFullScreenMode.map { _ in }
            .merge(with: NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateWindowControls() }
            .store(in: &layoutSubscriptions)
        // Adding or deleting a Space changes the room the cards need.
        SpaceManager.shared.$spaces
            .map(\.count)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateWidth() }
            .store(in: &layoutSubscriptions)
        // Going to another tab leaves Library; moving between a split's panes does not.
        state.$focusingTab
            .map { $0?.guid }
            .removeDuplicates()
            .scan((nil, nil)) { ($0.1, $1) }
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak state] (previous: Int?, current: Int?) in
                if let previous, let current, state?.splitGroup(forTabId: previous)?.contains(tabId: current) == true { return }
                self?.dismiss()
            }
            .store(in: &layoutSubscriptions)
    }

    // MARK: Media preview

    /// The sidebar is too narrow for the preview, so it covers the whole window until closed.
    private func observeMediaPreview() {
        let navigation = module.navigationState
        withObservationTracking {
            _ = navigation.mediaPreview
            _ = navigation.selection
        } onChange: { [weak self] in
            // Called before the change lands.
            DispatchQueue.main.async {
                self?.updatePreviewPanel()
                self?.observeMediaPreview()
            }
        }
    }

    private func updatePreviewPanel() {
        let navigation = module.navigationState
        if isVisible, navigation.selection == .media, navigation.mediaPreview != nil {
            showPreviewPanel()
        } else {
            hidePreviewPanel()
        }
    }

    private func showPreviewPanel() {
        guard let window = module.view.window else { return }
        let panel = previewPanel ?? makePreviewPanel()
        layoutPreviewPanel()
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
        module.previewWindow = panel
        guard previewObservers.isEmpty else { return }
        previewObservers = [
            NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                   queue: .main) { [weak self] _ in self?.layoutPreviewPanel() },
            NotificationCenter.default.addObserver(forName: .phiInWindowOverlayVisibilityChanged, object: window,
                                                   queue: .main) { [weak self] in self?.overlayVisibilityDidChange($0) },
        ]
        focusPreviewPanel()
        announcePreviewVisibility(true, in: window)
    }

    private func overlayVisibilityDidChange(_ notification: Notification) {
        switch (notification.userInfo?["surface"] as? String, notification.userInfo?["visible"] as? Bool) {
        case ("omnibox", true):
            // It opens in the browser window, under the preview.
            module.closeMediaPreview()
        case ("screenshotEditor", false):
            // The closing editor hands focus to the browser window right after this.
            DispatchQueue.main.async { [weak self] in self?.focusPreviewPanel() }
        default:
            break
        }
    }

    /// Takes focus only from the browser window it covers, never from an editor open above it.
    private func focusPreviewPanel() {
        guard let previewPanel, let parent = previewPanel.parent, parent.isKeyWindow else { return }
        previewPanel.makeKey()
    }

    private func hidePreviewPanel() {
        previewObservers.forEach(NotificationCenter.default.removeObserver)
        previewObservers = []
        module.previewWindow = nil
        guard let previewPanel, previewPanel.isVisible || previewPanel.parent != nil else { return }
        let parent = previewPanel.parent
        let wasKey = previewPanel.isKeyWindow
        parent?.removeChildWindow(previewPanel)
        previewPanel.orderOut(nil)
        if wasKey { parent?.makeKey() }
        if let parent { announcePreviewVisibility(false, in: parent) }
    }

    private func announcePreviewVisibility(_ visible: Bool, in window: NSWindow) {
        NotificationCenter.default.post(name: .phiInWindowOverlayVisibilityChanged, object: window,
                                        userInfo: ["surface": "library", "visible": visible,
                                                   "windowId": session?.browserState.windowId as Any])
    }

    private func makePreviewPanel() -> PreviewPanel {
        let panel = PreviewPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.contentViewController = module.makeMediaPreviewController()
        if let themeContext = session?.browserState.themeContext {
            panel.appearance = themeContext.windowAppearance
            themeSubscription = themeContext.themeAppearancePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak panel, weak themeContext] _ in panel?.appearance = themeContext?.windowAppearance }
        }
        previewPanel = panel
        return panel
    }

    private func layoutPreviewPanel() {
        guard let previewPanel, let window = module.view.window, let content = window.contentView else { return }
        // Clipped to rounded corners like the window's own; fullscreen windows have square ones.
        let rounded = window.styleMask.contains(.titled) && !window.styleMask.contains(.fullScreen)
        let style: NSWindow.StyleMask = rounded ? [.titled, .fullSizeContentView] : [.borderless, .fullSizeContentView]
        if previewPanel.styleMask != style { previewPanel.styleMask = style }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            previewPanel.standardWindowButton(button)?.isHidden = true
        }
        previewPanel.setFrame(window.convertToScreen(content.convert(content.bounds, to: nil)), display: true)
    }
}
