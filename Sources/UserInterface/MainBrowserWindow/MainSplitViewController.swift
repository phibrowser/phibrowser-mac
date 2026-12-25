// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
class MainSplitViewController: NSViewController, BrowserThemeContextProviding {
    static let leftItemMinWidth: CGFloat = 193
    static let leftItemMaxWidth: CGFloat = 500
    
    private let splitViewController = PhiSplitViewController()

    /// Hosted: the session presents into a shell window whose
    /// `ShellSplitViewController` owns the split. This controller then
    /// builds no split of its own — its view is the page tree alone, the
    /// sidebar view is handed to the shell's column separately, and the
    /// sidebar geometry calls forward to the shell. Standalone Incognito
    /// windows (adopted NSWindows) keep the split here.
    let isHosted: Bool

    /// Resolved through the session's owning window, including while dormant
    /// or concealed. Presentation never changes sidebar ownership.
    private var shellSplit: ShellSplitViewController? { state.sessionWindowController?.shellSplit }
    private let sidebarGeometryChanges = PassthroughSubject<Void, Never>()

    /// An animated expansion of the window's sidebar has started and not
    /// finished; the collapsed state changes as soon as it starts.
    var isSidebarExpanding: Bool {
        shellSplit?.isSidebarExpanding ?? splitViewController.isSidebarExpanding
    }

    var sidebarExpansionDidFinish: AnyPublisher<Void, Never> {
        (shellSplit?.sidebarExpansionDidFinish ?? splitViewController.sidebarExpansionDidFinish)
            .eraseToAnyPublisher()
    }

    var isSidebarCollapsed: Bool {
        if isHosted { return shellSplit?.isSidebarCollapsed ?? false }
        return sideBarSplitViewItem?.isCollapsed
            ?? PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
    }

    var sidebarWidth: CGFloat {
        if isHosted { return shellSplit?.sidebarWidth ?? 0 }
        guard let item = sideBarSplitViewItem, !item.isCollapsed else { return 0 }
        return item.viewController.view.frame.width
    }

    /// Standalone: Library over the sidebar, whose split item takes Library's width while it is open.
    private struct LibraryCover {
        let pane: LibraryPaneView
        let edge: NSLayoutConstraint
        let paneWidth: NSLayoutConstraint
        let onRight: Bool
        /// The sidebar's own width, to go back to.
        let sidebarWidth: CGFloat
        var width: CGFloat
        var isClosing = false
        /// The page pushes: it stays laid out beside a sidebar this wide, and the split moves for the rest.
        var pushedPageInset: CGFloat?
    }

    private struct LibraryTween {
        let start = CACurrentMediaTime()
        let from: (pageEdge: CGFloat, paneOffset: CGFloat)
        let to: (pageEdge: CGFloat, paneOffset: CGFloat)
        let timing: LibrarySlide.Timing
        let link: CADisplayLink
    }

    private var libraryCover: LibraryCover?
    private var libraryTween: LibraryTween?
    /// The split's left and right edges, which move together when Library pushes the page.
    private var splitEdges: [NSLayoutConstraint] = []

    override func viewDidLayout() {
        super.viewDidLayout()
        // A pushed page leaves the window free to get narrower than Library.
        guard let libraryCover, libraryTween == nil, !libraryCover.isClosing, libraryCover.pushedPageInset != nil else { return }
        let width = effectiveLibraryWidth(libraryCover.width)
        if libraryCover.paneWidth.constant != width { layOutLibrary(pageEdge: width, paneOffset: 0) }
    }

    var sidebarCollapsedPublisher: AnyPublisher<Bool, Never> {
        if isHosted, let shellSplit { return shellSplit.sidebarCollapsedPublisher }
        return sidebarGeometryChanges
            .map { [weak self] _ in self?.isSidebarCollapsed ?? false }
            .prepend(isSidebarCollapsed)
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var sidebarWidthPublisher: AnyPublisher<CGFloat, Never> {
        if isHosted, let shellSplit { return shellSplit.sidebarWidthPublisher }
        return sidebarGeometryChanges
            .map { [weak self] _ in self?.sidebarWidth ?? 0 }
            .prepend(sidebarWidth)
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Whether the sidebar takes its width from the page area; see
    /// `ShellSplitViewController.sidebarTakesPageSpacePublisher`. A
    /// standalone window's does whenever it is not collapsed.
    var sidebarTakesPageSpace: Bool {
        if isHosted { return shellSplit?.sidebarTakesPageSpace ?? true }
        return !isSidebarCollapsed
    }

    var sidebarTakesPageSpacePublisher: AnyPublisher<Bool, Never> {
        if isHosted, let shellSplit { return shellSplit.sidebarTakesPageSpacePublisher }
        return sidebarCollapsedPublisher.map { !$0 }.eraseToAnyPublisher()
    }

    var providedBrowserThemeContext: BrowserThemeContext? { state.themeContext }

    private var sidebarMediaController: SidebarMediaController

    /// A prewarmed tree acquires its real window owner before presentation.
    func useMediaController(_ controller: SidebarMediaController) {
        guard sidebarMediaController !== controller else { return }
        sidebarMediaController = controller
        if !isHosted {
            standaloneSidebar.useMediaController(controller)
        }
    }

    /// The player this session's sidebars show: its window's.
    var mediaController: SidebarMediaController { sidebarMediaController }

    /// This Space's page of the window's sidebar: its pinned tabs and tab
    /// list. Hosted, it shows in the shell's one sidebar
    /// (`ShellSplitViewController.sidebar`) while its Space is presented.
    private(set) lazy var sidebarPage = SidebarSpacePageViewController(state: state)

    /// A standalone window's own sidebar, which only ever shows `sidebarPage`.
    private lazy var standaloneSidebar: SidebarViewController = {
        let sidebar = SidebarViewController(presented: PresentedSession(fixed: state),
                                            mediaController: sidebarMediaController)
        sidebar.present(sidebarPage)
        return sidebar
    }()

    /// This Space's page of the window's floating sidebar; the panel, its
    /// sidebar and its visibility belong to the window
    /// (`FloatingSidebarHostViewController`). Keeping the page makes a
    /// return switch as ready as the docked sidebar's.
    private(set) lazy var floatingSidebarPage = SidebarSpacePageViewController(state: state, style: .floating)


    /// The sidebar this session shows in: its window's own, or, hosted, the
    /// shell's, once the session has a shell.
    var sidebarViewController: SidebarViewController? {
        isHosted ? shellSplit?.sidebar : standaloneSidebar
    }

    let webContentContainerViewController: WebContentContainerViewController

    @Published private var sideBarSplitViewItem: NSSplitViewItem!
    private var webContentSplitViewItem: NSSplitViewItem!
    private lazy var cancellables = Set<AnyCancellable>()

    private var lastUseHorizontalTabs: Bool?

    let state: BrowserState
    init(state: BrowserState, hosted: Bool = false, mediaController: SidebarMediaController? = nil) {
        self.sidebarMediaController = mediaController ?? SidebarMediaController(browserState: state)
        self.state = state
        self.isHosted = hosted
        self.webContentContainerViewController = WebContentContainerViewController(state: state)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        // The shell owns titlebar hit testing for hosted sessions. Returning
        // nil here would let the shell's page backdrop recapture an empty
        // titlebar hit before it reaches the shell's outer hit-test boundary.
        self.view = isHosted ? NSView() : TitlebarTransparentView()
    }

    private static var splitViewAutosaveName: String {
        SidebarPosition.isOnRight ? "phiMainBrowserSplitViewRight" : "phiMainBrowserSplitView"
    }

    private var sidebarOnRight = false
    private var isReorderingSidebar = false

    private func updateSidebarPosition() {
        let right = SidebarPosition.isOnRight
        guard sidebarOnRight != right else { return }
        // A width the floating panel left belongs to the side it was set on;
        // the destination side keeps its own.
        pendingDockWidth = nil
        let destinationWidth = AccountController.shared.localDataAccount?.userDefaults
            .lastKnownSidebarWidth(for: SidebarPosition.effective) ?? 0
        isReorderingSidebar = true
        sideBarSplitViewItem = splitViewController.repositionSidebarItem(
            sideBarSplitViewItem, onRight: right, width: destinationWidth,
            autosaveName: Self.splitViewAutosaveName
        )
        sidebarOnRight = right
        isReorderingSidebar = false
        updateSidebarWidth()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        if isHosted {
            setupHostedContent()
            return
        }
        setupChildSplitViewController()
        setupSplitViewItems()
        setupTitlebarAwareLayout()
        updateSidebarWidth()

        DispatchQueue.main.async { [weak self] in
            self?.splitViewController.splitView.autosaveName = Self.splitViewAutosaveName
        }
    }

    /// Hosted: the page tree fills this view.
    private func setupHostedContent() {
        webContentContainerViewController.paintsOwnBackdrop = false
        addChild(webContentContainerViewController)
        let content = webContentContainerViewController.view
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    /// Applies the persisted split position now instead of waiting for the
    /// deferred viewDidLoad tick above. Session-restored windows are surfaced
    /// by Chromium while the main thread is still replaying the session, so
    /// that tick cannot run before their first visible frame — the sidebar
    /// would show its default width and visibly jump once the tick lands.
    /// AppKit restores the saved divider position when `autosaveName` is
    /// assigned; the deferred tick re-assigning the same name is a no-op.
    func adoptAutosavedSplitPositionNow() {
        guard !isHosted else { return }
        splitViewController.splitView.autosaveName = Self.splitViewAutosaveName
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        cancellables.removeAll()
        guard !isHosted else { return }

        $sideBarSplitViewItem
            .compactMap { $0 }
            .map { $0.publisher(for: \.isCollapsed) }
            .switchToLatest()
            .sink { [weak self] isCollapsed in
                guard let self else { return }
                self.updateSidebarWidth()
                // Traditional layout must keep the sidebar collapsed even if split view state
                // restoration or other external changes try to expand it.
                if PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
                    if !isCollapsed {
                        self.sideBarSplitViewItem.isCollapsed = true
                    }
                    return
                }
                // Expanded some other way than `setSidebarCollapsed`: still
                // dock at the width the floating panel left.
                if !isCollapsed, let width = self.pendingDockWidth {
                    self.pendingDockWidth = nil
                    DispatchQueue.main.async { [weak self] in
                        guard let splitView = self?.splitViewController.splitView else { return }
                        splitView.setPosition(SidebarPosition.isOnRight
                            ? splitView.bounds.width - splitView.dividerThickness - width
                            : width, ofDividerAt: 0)
                    }
                }
            }
            .store(in: &cancellables)

        // Track sidebar width changes from frame updates.
        standaloneSidebar.view.postsFrameChangedNotifications = true
        NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: standaloneSidebar.view)
            .sink { [weak self] _ in
                self?.updateSidebarWidth()
            }
            .store(in: &cancellables)

        // Rebuild layout when the layout preference changes.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLayoutForHorizontalTabs()
            }
            .store(in: &cancellables)

        updateLayoutForHorizontalTabs()
    }

    override func viewDidAppear() {
        super.viewDidAppear()

        #if DEBUG
        applySidebarHeaderWidthOverrideForUITestsIfNeeded()
        #endif
    }

    /// A window created minimized never runs `viewWillAppear` for this tree,
    /// and deminiaturizing doesn't re-trigger it — so layout and the web
    /// content mount never happen, leaving the restored window blank. Re-run
    /// the appearance-time setup explicitly (idempotent) once visible again.
    func phiHandleRestoreFromMinimized() {
        viewWillAppear()
        sidebarViewController?.bindDownloadsManagerIfNeeded()
        webContentContainerViewController.mountActiveTabForRestore()
    }

    func toggleSidebar(_ sender: Any?) {
        // Sidebar is always collapsed in traditional layout.
        guard !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional else { return }
        if isHosted {
            shellSplit?.toggleSidebar()
            return
        }
        setSidebarCollapsed(!isSidebarCollapsed, animated: true)
    }

    /// The per-Space chrome that should slide during a cross-Space swap.
    /// Traditional (horizontal) layout only — the full content view slides
    /// so the tab strip and page content move together as a coherent page
    /// swipe. Vertical layout runs its own transition instead (the sidebar
    /// content band pushes in over a ramping tint gradient; see
    /// `SpaceManager.performVerticalSidebarPushIn`), so a nil return here
    /// means the horizontal slide shouldn't run. Read-only; never used for
    /// layout.
    var swapAnchorView: NSView? {
        PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional ? view : nil
    }

    /// Explicit window geometry changes (for example the UI-test width
    /// override). Space creation and switching never call this.
    func setSidebarGeometry(width: CGFloat?, collapsed: Bool) {
        if PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            // Traditional layout pins the sidebar collapsed regardless of the
            // source window's state; don't fight that here.
            return
        }
        if isHosted {
            shellSplit?.setSidebarGeometry(width: width, collapsed: collapsed)
            return
        }
        // An explicit width wins over the one the floating panel left.
        if width != nil { pendingDockWidth = nil }
        setSidebarCollapsed(collapsed, animated: false)
        guard !collapsed, let width, width > 0 else { return }
        let clamped = min(max(width, Self.leftItemMinWidth), Self.leftItemMaxWidth)
        splitViewController.splitView.setPosition(SidebarPosition.isOnRight ? splitViewController.splitView.bounds.width - splitViewController.splitView.dividerThickness - clamped : clamped, ofDividerAt: 0)
    }

    /// Standalone: the width the column docks at when it next expands, set by
    /// resizing the floating panel while the column is collapsed.
    private var pendingDockWidth: CGFloat?

    /// Takes the floating panel's width, resized by the user while the column
    /// is collapsed, as the column's width. A standalone window writes it to
    /// the account only once the column docks, as it does for divider drags.
    func adoptFloatingSidebarWidth(_ width: CGFloat) {
        if isHosted {
            shellSplit?.adoptFloatingSidebarWidth(width)
            return
        }
        guard let item = sideBarSplitViewItem, item.isCollapsed else { return }
        pendingDockWidth = min(max(width, Self.leftItemMinWidth), Self.leftItemMaxWidth)
    }

    func toggleAIChat(_ sender: Any?) {
        webContentContainerViewController.toggleAIChat()
    }

    func containsSidebarTabDragBoundary(at screenLocation: CGPoint) -> Bool {
        if isHosted {
            return shellSplit?.containsSidebarTabDragBoundary(at: screenLocation) ?? false
        }
        guard sideBarSplitViewItem.isCollapsed == false else {
            return false
        }
        return standaloneSidebar.view.containsScreenLocation(screenLocation)
    }

    private func setupChildSplitViewController() {
        let splitView = PhiSplitView()
        splitView.isVertical = true

        splitViewController.splitView = splitView

        addChild(splitViewController)
        view.addSubview(splitViewController.view)

        splitViewController.view.translatesAutoresizingMaskIntoConstraints = false
        splitEdges = [
            splitViewController.view.leftAnchor.constraint(equalTo: view.leftAnchor),
            splitViewController.view.rightAnchor.constraint(equalTo: view.rightAnchor)
        ]
        NSLayoutConstraint.activate(splitEdges + [
            splitViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            splitViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func setupSplitViewItems() {
        setupLeftSplitViewItem()
        setupWebContentSplitViewItem()
        updateSidebarPosition()
    }

    private func setupLeftSplitViewItem() {
        // A plain item on every OS and side, never `sidebarWithViewController:`.
        // Before macOS 26 AppKit reveals a collapsed sidebar-behavior item by
        // itself when the pointer reaches the screen edge in full screen. That
        // edge is also the floating sidebar's trigger, and the reveal reports
        // the column as expanded, which hides the floating panel and moves the
        // top bar's borrowed buttons away while the pointer is still there.
        sideBarSplitViewItem = NSSplitViewItem(viewController: standaloneSidebar)
        sideBarSplitViewItem.minimumThickness = Self.leftItemMinWidth
        sideBarSplitViewItem.maximumThickness = Self.leftItemMaxWidth
        sideBarSplitViewItem.canCollapse = true
        sideBarSplitViewItem.collapseBehavior = SidebarPosition.isOnRight ? .preferResizingSiblingsWithFixedSplitView : .default
        sideBarSplitViewItem.holdingPriority = .init(rawValue: 260)
        
        if PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            sideBarSplitViewItem.isCollapsed = true
        }

        splitViewController.addSplitViewItem(sideBarSplitViewItem)
    }

    private func setupWebContentSplitViewItem() {
        webContentSplitViewItem = NSSplitViewItem(contentListWithViewController: webContentContainerViewController)
        webContentSplitViewItem.holdingPriority = .init(rawValue: 240)
        splitViewController.addSplitViewItem(webContentSplitViewItem)
    }

    /// Updates the split-view layout based on the current tab-bar mode.
    private func updateLayoutForHorizontalTabs() {
        if !isHosted { updateSidebarPosition() }
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        if lastUseHorizontalTabs != nil && traditionalLayout == lastUseHorizontalTabs {
            return
        }

        let changingLayout = lastUseHorizontalTabs != nil
        lastUseHorizontalTabs = traditionalLayout
        if traditionalLayout || changingLayout {
            setSidebarCollapsed(traditionalLayout, animated: false)
        }
    }

    func setSidebarCollapsed(_ collapsed: Bool, animated: Bool) {
        if isHosted {
            shellSplit?.setSidebarCollapsed(collapsed, animated: animated)
            return
        }
        loadViewIfNeeded()
        let target = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional || collapsed
        guard sideBarSplitViewItem.isCollapsed != target else { return }
        let dockWidth = pendingDockWidth
        if !target { pendingDockWidth = nil }
        splitViewController.setSidebarCollapsed(target, item: sideBarSplitViewItem, animated: animated,
                                                dockWidth: dockWidth)
        updateSidebarWidth()
    }

    #if DEBUG
    private func applySidebarHeaderWidthOverrideForUITestsIfNeeded() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-uitest"),
              let widthFlagIndex = arguments.firstIndex(of: "-sidebarHeaderWidth"),
              arguments.indices.contains(widthFlagIndex + 1),
              let requestedWidth = Double(arguments[widthFlagIndex + 1]),
              !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional else {
            return
        }

        let width = CGFloat(requestedWidth)
        [0.0, 0.2, 0.8, 1.5, 3.0, 5.0].forEach { delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.applySidebarHeaderWidthOverrideForUITests(width: width)
            }
        }
    }

    private func applySidebarHeaderWidthOverrideForUITests(width: CGFloat) {
        guard !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional else {
            return
        }

        setSidebarGeometry(width: width, collapsed: false)
        view.layoutSubtreeIfNeeded()
        splitViewController.splitView.layoutSubtreeIfNeeded()
        updateSidebarWidth()
    }
    #endif

    private func setupTitlebarAwareLayout() {
        if let window = view.window, window.styleMask.contains(.fullSizeContentView) {
            standaloneSidebar.view.wantsLayer = true
            
            let titleBarHeight: CGFloat = 28
            let topInset = NSView()
            topInset.translatesAutoresizingMaskIntoConstraints = false
            topInset.wantsLayer = true
            topInset.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            
            standaloneSidebar.view.addSubview(topInset)
            
            NSLayoutConstraint.activate([
                topInset.topAnchor.constraint(equalTo: standaloneSidebar.view.topAnchor),
                topInset.leadingAnchor.constraint(equalTo: standaloneSidebar.view.leadingAnchor),
                topInset.trailingAnchor.constraint(equalTo: standaloneSidebar.view.trailingAnchor),
                topInset.heightAnchor.constraint(equalToConstant: titleBarHeight)
            ])
            
            if let scrollView = standaloneSidebar.view.subviews.first(where: { $0 is NSScrollView }) {
                scrollView.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    scrollView.topAnchor.constraint(equalTo: topInset.bottomAnchor),
                    scrollView.leadingAnchor.constraint(equalTo: standaloneSidebar.view.leadingAnchor),
                    scrollView.trailingAnchor.constraint(equalTo: standaloneSidebar.view.trailingAnchor),
                    scrollView.bottomAnchor.constraint(equalTo: standaloneSidebar.view.bottomAnchor)
                ])
            }
        }
    }
}

extension MainSplitViewController {
    private func updateSidebarWidth() {
        guard !isReorderingSidebar else { return }
        guard sideBarSplitViewItem != nil else { return }
        let width = sidebarWidth
        sidebarGeometryChanges.send(())
        guard width != Self.leftItemMinWidth, libraryCover == nil else {
            return
        }
        AccountController.shared.localDataAccount?.userDefaults.setLastKnownSidebarWidth(width, for: SidebarPosition.effective)
    }
}

protocol TitlebarAwareHitTestable: NSView {
    /// Returns whether this view should consume a hit inside titlebar space.
    func shouldConsumeHitTest(at point: NSPoint) -> Bool
}

/// Coordinates hit testing for Phi content that extends into the native titlebar.
///
/// Returning `nil` for empty or explicitly non-consuming titlebar regions lets
/// AppKit handle native window dragging and the system titlebar double-click
/// action. Ordinary descendant hits—including Chromium WebContents—must remain
/// unchanged so their mouse events reach the original view.
class TitlebarTransparentView: NSView {
    /// The view under `point` before the titlebar band gives empty space to
    /// the window, such as the floating sidebar's header over the page
    /// header; see `WebContentHeaderHostingView.isPointerCovered(by:)`.
    func viewUnderTitlebarRule(at point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // AppKit supplies `point` in the superview's coordinate space. Convert
        // it before local bounds/titlebar checks; treating it as local can make
        // an offset WebContents miss the hit and fall through to the titlebar.
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else {
            return nil
        }

        let superHit = super.hitTest(point)
        guard let window else {
            return superHit
        }

        guard isPointInTitlebar(localPoint, window: window) else {
            return superHit
        }

        if let titlebarAwareView = superHit as? TitlebarAwareHitTestable {
            let hitPoint = titlebarAwareView.convert(localPoint, from: self)
            if !titlebarAwareView.shouldConsumeHitTest(at: hitPoint) {
                return nil
            }
        }

        if superHit == nil || superHit === self {
            return nil
        }

        // Preserve normal descendants, especially Chromium's native view.
        // Chromium then decides whether that WebContents may move the window.
        return superHit
    }

    private func isPointInTitlebar(_ point: NSPoint, window: NSWindow) -> Bool {
        let titlebarHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        let heightFromTop = bounds.height - point.y
        return heightFromTop <= titlebarHeight
    }
}

extension MainSplitViewController {
    /// The docked sidebar's tab list position; see
    /// `SidebarTabListViewController.scrollOffset`.
    var sidebarTabListScrollOffset: NSPoint {
        get { sidebarPage.tabListScrollOffset }
        set { sidebarPage.tabListScrollOffset = newValue }
    }
}

/// A hosted session's Library is the shell's. A standalone window's split is
/// an `NSSplitView`, so its Library moves by layout, a frame at a time.
extension MainSplitViewController: LibraryHost {
    func showLibrary(_ pane: LibraryPaneView, width: CGFloat, pushesPage: Bool, animated: Bool) {
        if isHosted {
            shellSplit?.showLibrary(pane, width: width, pushesPage: pushesPage, animated: animated)
            return
        }
        let start = libraryPosition
        if let libraryCover, libraryCover.pane === pane {
            self.libraryCover?.width = width
            self.libraryCover?.isClosing = false
        } else {
            let onRight = SidebarPosition.isOnRight
            let sidebarWidth = sidebarWidth
            pane.paintsBackdrop = true
            pane.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(pane, positioned: .above, relativeTo: splitViewController.view)
            let edge = onRight ? pane.rightAnchor.constraint(equalTo: view.rightAnchor)
                : pane.leftAnchor.constraint(equalTo: view.leftAnchor)
            let paneWidth = pane.widthAnchor.constraint(equalToConstant: width)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: view.topAnchor),
                pane.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                edge, paneWidth,
            ])
            libraryCover = LibraryCover(pane: pane, edge: edge, paneWidth: paneWidth, onRight: onRight,
                                        sidebarWidth: sidebarWidth, width: width)
            standaloneSidebar.setContentCovered(true)
        }
        let effectiveWidth = effectiveLibraryWidth(width)
        if pushesPage {
            let inset = libraryCover?.sidebarWidth
            libraryCover?.pushedPageInset = inset
        } else if libraryCover?.pushedPageInset != nil {
            libraryCover?.pushedPageInset = effectiveWidth
        }
        tweenLibrary(from: start ?? (sidebarWidth, effectiveWidth), to: (effectiveWidth, 0), animated: animated)
    }

    func setLibraryWidth(_ width: CGFloat, pushesPage: Bool, animated: Bool) {
        if isHosted {
            shellSplit?.setLibraryWidth(width, pushesPage: pushesPage, animated: animated)
            return
        }
        guard let libraryCover, !libraryCover.isClosing, libraryCover.width != width, let start = libraryPosition else { return }
        self.libraryCover?.width = width
        if pushesPage {
            self.libraryCover?.pushedPageInset = libraryCover.pushedPageInset ?? effectiveLibraryWidth(libraryCover.width)
        } else if libraryCover.pushedPageInset != nil {
            self.libraryCover?.pushedPageInset = effectiveLibraryWidth(width)
        }
        tweenLibrary(from: start, to: (effectiveLibraryWidth(width), 0), timing: .resize, animated: animated)
    }

    func hideLibrary(animated: Bool) {
        if isHosted {
            shellSplit?.hideLibrary(animated: animated)
            return
        }
        guard let libraryCover, let start = libraryPosition else { return }
        self.libraryCover?.isClosing = true
        if libraryCover.pushedPageInset != nil { self.libraryCover?.pushedPageInset = libraryCover.sidebarWidth }
        // A sidebar collapsed under Library has no width to slide back to.
        tweenLibrary(from: start, to: (libraryCover.sidebarWidth, effectiveLibraryWidth(libraryCover.width)),
                     animated: animated && !isSidebarCollapsed)
    }

    private func effectiveLibraryWidth(_ width: CGFloat) -> CGFloat {
        ShellSplitGeometry.effectiveLibraryWidth(width, inContainerOfWidth: view.bounds.width)
    }

    private var libraryPosition: (pageEdge: CGFloat, paneOffset: CGFloat)? {
        guard let libraryCover else { return nil }
        guard let libraryTween else {
            return libraryCover.isClosing ? nil : (effectiveLibraryWidth(libraryCover.width), 0)
        }
        let progress = libraryTween.timing.progress(at: CACurrentMediaTime() - libraryTween.start)
        let (from, to) = (libraryTween.from, libraryTween.to)
        return (from.pageEdge + (to.pageEdge - from.pageEdge) * progress,
                from.paneOffset + (to.paneOffset - from.paneOffset) * progress)
    }

    private func tweenLibrary(from: (pageEdge: CGFloat, paneOffset: CGFloat), to: (pageEdge: CGFloat, paneOffset: CGFloat),
                              timing: LibrarySlide.Timing = .slide, animated: Bool) {
        libraryTween?.link.invalidate()
        libraryTween = nil
        guard animated, LibrarySlide.shouldAnimate(in: view) else {
            landLibrary()
            return
        }
        let link = view.displayLink(target: self, selector: #selector(stepLibrary))
        libraryTween = LibraryTween(from: from, to: to, timing: timing, link: link)
        layOutLibrary(pageEdge: from.pageEdge, paneOffset: from.paneOffset)
        link.add(to: .main, forMode: .common)
        // The link gives no frames while the display sleeps.
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.duration * 2) { [weak self] in
            guard let self, self.libraryTween?.link === link else { return }
            self.landLibrary()
        }
    }

    @objc private func stepLibrary() {
        guard let libraryTween, let position = libraryPosition else { return }
        if CACurrentMediaTime() - libraryTween.start >= libraryTween.timing.duration {
            landLibrary()
        } else {
            layOutLibrary(pageEdge: position.pageEdge, paneOffset: position.paneOffset)
        }
    }

    private func landLibrary() {
        libraryTween?.link.invalidate()
        libraryTween = nil
        guard let libraryCover else { return }
        guard libraryCover.isClosing else {
            let width = effectiveLibraryWidth(libraryCover.width)
            layOutLibrary(pageEdge: width, paneOffset: 0)
            // The page was moved only for the way here.
            if libraryCover.pushedPageInset == width { self.libraryCover?.pushedPageInset = nil }
            return
        }
        splitEdges.forEach { $0.constant = 0 }
        if isSidebarCollapsed {
            pendingDockWidth = libraryCover.sidebarWidth
        } else {
            pinSidebar(to: libraryCover.sidebarWidth)
            view.layoutSubtreeIfNeeded()
        }
        sideBarSplitViewItem.minimumThickness = Self.leftItemMinWidth
        sideBarSplitViewItem.maximumThickness = Self.leftItemMaxWidth
        // The pane is used again, and holds this constraint itself.
        libraryCover.paneWidth.isActive = false
        libraryCover.pane.removeFromSuperview()
        self.libraryCover = nil
        standaloneSidebar.setContentCovered(false)
        updateSidebarWidth()
    }

    private func layOutLibrary(pageEdge: CGFloat, paneOffset: CGFloat) {
        guard let libraryCover else { return }
        libraryCover.edge.constant = libraryCover.onRight ? paneOffset : -paneOffset
        // Only a pane that slides keeps its width; one that is in ends at the page.
        libraryCover.paneWidth.constant = paneOffset > 0 ? effectiveLibraryWidth(libraryCover.width) : pageEdge
        let inset = libraryCover.pushedPageInset ?? pageEdge
        splitEdges.forEach { $0.constant = libraryCover.onRight ? inset - pageEdge : pageEdge - inset }
        if !isSidebarCollapsed { pinSidebar(to: inset) }
    }

    /// Minimum and maximum meet, so the divider cannot be dragged.
    private func pinSidebar(to width: CGFloat) {
        guard let item = sideBarSplitViewItem else { return }
        item.maximumThickness = max(width, item.minimumThickness)
        item.minimumThickness = width
        item.maximumThickness = width
    }
}
