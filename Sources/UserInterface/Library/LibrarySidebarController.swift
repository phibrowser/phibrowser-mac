// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import Observation

/// Shows Library beside the page, which stays live: over the tab sidebar
/// where there is one, as Arc does, and docked at the page area's leading
/// edge where there is none (Comfortable, or a collapsed sidebar).
@MainActor
final class LibrarySidebarController {
    enum Placement: Equatable {
        /// Over the tab sidebar, at the sidebar's width.
        case coveringTabs
        /// At the page area's leading edge, moving the page over.
        case docked
    }

    private final class PreviewPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    /// Library's narrowest width, docked or over the tab sidebar.
    static let width = WebContentContainerViewController.libraryDockWidth
    /// Room above the rail for the window controls when Library sits at the window's leading edge.
    static let windowControlsClearance: CGFloat = 40

    private weak var session: SpaceSessionWindowController?
    let module: LibraryViewModule
    private(set) var placement: Placement?
    var isVisible: Bool { placement != nil }
    private weak var coveredSidebar: SidebarViewController?
    private weak var dockHost: WebContentContainerViewController?
    private var layoutSubscriptions = Set<AnyCancellable>()
    private var previewPanel: PreviewPanel?
    private var previewObservers: [NSObjectProtocol] = []
    private var themeSubscription: AnyCancellable?

    init(session: SpaceSessionWindowController) {
        self.session = session
        module = LibraryViewModule(browserState: session.browserState, presentation: .sidebar)
        module.onClose = { [weak self] in self?.dismiss() }
        module.pageArea = { [weak self] in self?.pageAreaInWindow() }
        observeMediaPreview()
    }

    /// The Library button and menu item: open Library, or close it when it is already open.
    func toggle() {
        if isVisible {
            dismiss()
        } else {
            show()
        }
    }

    func show(section: LibraryViewModule.Section? = nil) {
        guard let session, let window = session.window else { return }
        if let section { module.navigationState.selection = section }
        let wasVisible = isVisible
        relocate()
        guard isVisible else { return }
        guard !wasVisible else { return }
        AppLogInfo("📚 [LibrarySidebar] show placement=\(String(describing: placement)) section=\(module.navigationState.selection.analyticsName)")
        observeLayout()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            fadeIn()
        }
        // Escape and Find go to Library until the page is clicked.
        window.makeFirstResponder(module)
    }

    func dismiss(restoresFocus: Bool = true) {
        guard isVisible else { return }
        AppLogInfo("📚 [LibrarySidebar] dismiss placement=\(String(describing: placement))")
        let ownedFocus = module.ownsFocus
        if ownedFocus {
            // End field editing before the field leaves the window.
            module.view.window?.makeFirstResponder(nil)
        }
        layoutSubscriptions.removeAll()
        module.navigationState.mediaPreview = nil
        hidePreviewPanel()
        uninstall()
        if restoresFocus, ownedFocus {
            session?.mainSplitViewController.webContentContainerViewController.focusWebContent()
        }
    }

    // MARK: Placement

    private func preferredPlacement() -> (Placement, SidebarViewController?) {
        guard let session else { return (.docked, nil) }
        let split = session.mainSplitViewController
        if !session.browserState.layoutMode.isTraditional, !split.isSidebarCollapsed,
           let sidebar = split.sidebarViewController, sidebar.isViewLoaded,
           sidebar.view.window === session.window, sidebar.view.bounds.width > 0 {
            return (.coveringTabs, sidebar)
        }
        return (.docked, nil)
    }

    /// Moves Library to where the window's layout now calls for it.
    private func relocate() {
        guard let session else { return }
        let (target, sidebar) = preferredPlacement()
        if target == placement, target == .docked || sidebar === coveredSidebar { return }
        let focused = module.ownsFocus
        uninstall()
        let navigation = module.navigationState
        switch target {
        case .coveringTabs:
            guard let sidebar else { return }
            navigation.coversTabs = true
            navigation.topInset = SidebarPosition.isOnRight ? 8 : Self.windowControlsClearance
            // Library needs more room than a narrow sidebar has; the column goes back when it closes.
            session.mainSplitViewController.setTemporaryMinimumSidebarWidth(Self.width)
            sidebar.setLibraryCover(module.view)
            coveredSidebar = sidebar
        case .docked:
            let container = session.mainSplitViewController.webContentContainerViewController
            navigation.coversTabs = false
            // Below the tab strip in Comfortable; at the window's top edge beside a collapsed sidebar.
            navigation.topInset = session.browserState.layoutMode.isTraditional ? 0 : Self.windowControlsClearance
            container.attachLibraryDock(module.view)
            dockHost = container
        }
        placement = target
        if focused { module.view.window?.makeFirstResponder(module) }
        updatePreviewPanel()
    }

    private func uninstall() {
        if let coveredSidebar, coveredSidebar.libraryCover === module.viewIfLoaded {
            coveredSidebar.setLibraryCover(nil)
            session?.mainSplitViewController.setTemporaryMinimumSidebarWidth(nil)
        }
        coveredSidebar = nil
        if let dockHost, dockHost.libraryDockView === module.viewIfLoaded {
            dockHost.detachLibraryDock()
        }
        dockHost = nil
        placement = nil
    }

    private func observeLayout() {
        layoutSubscriptions.removeAll()
        guard let session else { return }
        // Asynchronous, so the layout has settled when Library moves.
        session.browserState.$layoutMode
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.relocate() }
            .store(in: &layoutSubscriptions)
        session.mainSplitViewController.sidebarCollapsedPublisher
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.relocate() }
            .store(in: &layoutSubscriptions)
    }

    private func fadeIn() {
        module.view.wantsLayer = true
        guard let layer = module.view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.14
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "library.fadeIn")
    }

    /// The window's area beside Library, where the media preview and editor show.
    private func pageAreaInWindow() -> NSRect? {
        guard isVisible, let window = module.view.window, let content = window.contentView else { return nil }
        let bounds = content.convert(content.bounds, to: nil)
        let library = module.view.convert(module.view.bounds, to: nil)
        if library.midX < bounds.midX {
            return NSRect(x: library.maxX, y: bounds.minY, width: max(0, bounds.maxX - library.maxX), height: bounds.height)
        }
        return NSRect(x: bounds.minX, y: bounds.minY, width: max(0, library.minX - bounds.minX), height: bounds.height)
    }

    // MARK: Media preview

    /// The sidebar is too narrow for the preview, so it shows over the page until closed.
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
        module.view.postsFrameChangedNotifications = true
        let relayout: (Notification) -> Void = { [weak self] _ in self?.layoutPreviewPanel() }
        previewObservers = [
            NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                                   queue: .main, using: relayout),
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: module.view,
                                                   queue: .main, using: relayout),
        ]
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
        guard let previewPanel, let window = module.view.window, let area = pageAreaInWindow() else { return }
        // Clipped to rounded corners like the window's own; fullscreen windows have square ones.
        let rounded = window.styleMask.contains(.titled) && !window.styleMask.contains(.fullScreen)
        let style: NSWindow.StyleMask = rounded ? [.titled, .fullSizeContentView] : [.borderless, .fullSizeContentView]
        if previewPanel.styleMask != style { previewPanel.styleMask = style }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            previewPanel.standardWindowButton(button)?.isHidden = true
        }
        previewPanel.setFrame(window.convertToScreen(area), display: true)
    }
}
