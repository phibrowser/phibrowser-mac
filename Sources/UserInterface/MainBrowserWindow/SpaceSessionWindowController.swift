// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit
import SwiftUI

/// A Space's Browser: its page tree and sidebar pages
/// (`MainSplitViewController`) and, in hosted mode, its place in the slot's
/// shell window, whose `windowController` is the presented one while the
/// Browser's own window stays hidden (`hostedChromiumWindow`). A standalone
/// Incognito window is one too, shown in its own window.
class SpaceSessionWindowController: BrowserWindowController {
    let mainSplitViewController: MainSplitViewController

    /// Where the session shows.
    private enum Placement {
        /// In its own window: a standalone Incognito window.
        case standalone
        /// In the slot's shell; `chromiumWindow` is the Browser's own,
        /// hidden.
        case hosted(chromiumWindow: NSWindow)
        /// In the slot's shell ahead of its Browser.
        case dormant
    }

    private var placement: Placement

    required init?(coder: NSCoder) {
        fatalError("not support")
    }

    /// Hosted mode: the hidden Chromium window whose Browser backs this
    /// session. `window` is then the slot's shared `ShellWindow`, which every
    /// session of the slot presents into in turn.
    override var hostedChromiumWindow: NSWindow? {
        if case .hosted(let chromiumWindow) = placement { return chromiumWindow }
        return nil
    }
    /// Hosted mode: hands the hidden Chromium window's title on to the shell
    /// while this session is presented; see `observeChromiumWindowTitle()`.
    private var chromiumTitleObservation: NSKeyValueObservation?
    /// Hosted mode: a session built ahead of its Browser. The slot creates
    /// one per Space it presents, keyed by a window id reserved from
    /// Chromium's session-id generator, so the Swift side of the Space —
    /// sidebar, pinned tabs, bookmarks, strip — exists before the Space is
    /// first visited. The first switch spawns the Browser under that id and
    /// `attachChromiumWindow` turns this into an ordinary hosted session.
    override var isDormant: Bool {
        if case .dormant = placement { return true }
        return false
    }
    override var isHosted: Bool {
        if case .standalone = placement { return false }
        return true
    }
    /// The window whose close ends this controller's life: the Chromium window
    /// in hosted mode (the shell outlives its sessions), `window` otherwise.
    /// A dormant session has none yet.
    override var lifecycleWindow: NSWindow? {
        if isDormant { return nil }
        return hostedChromiumWindow ?? window
    }
    /// Hosted mode: whether this session's split view is installed in the
    /// shell right now.
    private var presentedInShell = false
    override var isPresented: Bool { presentedInShell }
    /// True when the user sees this controller's content through `window`:
    /// always in legacy mode, only while presented in hosted mode. Gates every
    /// window-level side effect (panels, traffic lights, overlays) that a
    /// background session of the shared shell must not perform.
    override var isPresentedOrLegacy: Bool { !isHosted || isPresented }
    
    var searchTabsContainerViewController: SearchTabsContainerViewController?
    
    private lazy var toastContainerViewController: OverlayToastViewController = {
        return OverlayToastViewController(state: browserState)
    }()

    private lazy var imagePreviewOverlayViewController: ImagePreviewOverlayViewController = {
        ImagePreviewOverlayViewController(state: browserState.imagePreviewState)
    }()

    /// Library beside this Space's page, created on first use.
    private var librarySidebarController: LibrarySidebarController?
    /// Library over the window in Comfortable, which has no sidebar, created on first use.
    private var libraryOverlayController: LibraryOverlayController?
    var isLibraryOverlayVisible: Bool { libraryOverlayController?.isVisible == true }
    var isLibraryVisible: Bool { librarySidebarController?.isVisible == true || isLibraryOverlayVisible }
    private var libraryWindowController: LibraryWindowController?

    func openLibraryInNewWindow(section: LibraryViewModule.Section? = nil) {
        guard let window else { return }
        dismissLibraryImmediately()
        if libraryWindowController == nil {
            libraryWindowController = LibraryWindowController(parent: window, browserState: browserState)
        }
        libraryWindowController?.present(section: section)
    }

    /// Opens Library at `section`, beside the page or over the window by layout; with no section, as the
    /// Library button does, toggles it.
    func showLibrary(from source: NSView, section: LibraryViewModule.Section? = nil) {
        guard let window, source.window === window else { return }
        window.customTooltipController.dismissAll()
        if section == nil, dismissLibraryIfVisible() { return }
        if browserState.layoutMode.isTraditional {
            let controller = libraryOverlayController ?? LibraryOverlayController(parent: window, browserState: browserState)
            libraryOverlayController = controller
            controller.show(from: source, section: section)
            return
        }
        let controller = librarySidebarController ?? LibrarySidebarController(session: self)
        librarySidebarController = controller
        controller.show(section: section)
    }

    func showLibraryCapture(_ thumbnail: CGImage) {
        // An open Library hides the button the capture flies into, and shows the capture in Media itself.
        guard isPresentedOrLegacy, window?.isVisible == true, window?.isMiniaturized == false,
              !browserState.layoutMode.isTraditional, librarySidebarController?.isVisible != true else { return }
        let split = mainSplitViewController
        let bar = split.isSidebarCollapsed
            ? split.webContentContainerViewController.floatingSidebarViewController?.bottomBarSwiftUI
            : split.sidebarViewController?.bottomBarSwiftUI
        bar?.showLibraryCapture(thumbnail)
    }

    @discardableResult
    func dismissLibraryIfVisible() -> Bool {
        guard isLibraryVisible else { return false }
        librarySidebarController?.dismiss()
        libraryOverlayController?.dismiss()
        return true
    }

    /// Library leaves with the Space it is on.
    private func dismissLibraryImmediately() {
        librarySidebarController?.dismiss(restoresFocus: false, animated: false)
        libraryOverlayController?.dismiss(animated: false, restoreFocus: false)
    }

    /// ⌘W while Library is open; see `LibrarySidebarController.handleCloseTab`.
    func closeLibraryForCloseTab() -> Bool {
        librarySidebarController?.handleCloseTab() == true || dismissLibraryIfVisible()
    }

    /// Peek popup panel, created on first present. Exposed to the
    /// coordinator (`tabWillBeRemove`) for the synchronous view detach.
    private var peekPanelController: PeekPanelController?
    var peekPanelControllerIfLoaded: PeekPanelController? { peekPanelController }
    /// Feeds the peek panel's appear flight. Lives here rather than in the
    /// panel controller because it has to be recording before the first peek
    /// opens — which is when that controller is built.
    private var peekOriginTracker: PeekOriginTracker?
    /// Peek tab id per opener as of the previous `peeksByOpener` emission.
    /// What makes "the user just opened this peek" decidable: mounting
    /// content in the panel happens both for a fresh peek and for switching
    /// to another opener's existing one, and only the first may fly.
    private var previousPeekTabIdsByOpener: [Int: Int] = [:]
    /// Focused tab id as of the previous emission, so a focus change can
    /// invalidate a recorded press before it funds an unrelated peek.
    private var lastFocusedTabIdForPeek: Int?

    /// Reader View overlay panels, one per split pane slot (a single tab
    /// uses slot 0), created on first present: each pane of a split can
    /// show its own reader. Slots follow the split group, so moving focus
    /// between panes never swaps a panel's content. Exposed to the
    /// coordinator (`tabWillBeRemove`) for the synchronous view detach.
    private var readerPanelControllers: [Int: ReaderPanelController] = [:]
    var readerPanelControllersIfLoaded: [ReaderPanelController] { Array(readerPanelControllers.values) }

    /// Draws above the floating sidebar tab search can open from and
    /// overlap (`WebContentContainerViewController.LayerZIndex.windowOverlay`).
    lazy var searchTabsBackgroundView: EventBlockBgView = {
        let view = EventBlockBgView()
        view.layer?.zPosition = WebContentContainerViewController.LayerZIndex.windowOverlay
        return view
    }()
    
    /// Holds the native traffic lights on the chrome row beside them;
    /// see `updateTrafficLightPlacement(fullScreen:)`.
    private var trafficLightPositioner: TrafficLightPositioner?
    /// The layout the live positioner was built for, so the titlebar is
    /// only handed back and re-shifted when the layout actually changes.
    private var trafficLightLayout: WebContentLayout?
    /// Balanced centers the lights on the page header, whose height follows the text size.
    private var trafficLightTextSize: InterfaceTextSize?
    override var tabStripView: TabStrip? {
        mainSplitViewController.webContentContainerViewController.tabStripView
    }

    override var addressBarAnchorView: NSView? {
        mainSplitViewController.webContentContainerViewController.addressBarAnchorView
    }

    override var omniBoxHostView: NSView? {
        isHosted ? shellSplit?.view : super.omniBoxHostView
    }

    override func hideOverlaysForOmniBox() {
        if searchTabsContainerViewController?.hasShown ?? false {
            searchTabsContainerViewController?.hideSearchTabs()
        }
    }

    init(window: NSWindow,
         windowId: Int,
         browserType: ChromiumBrowserType = .normal,
         profileId: String = LocalStore.defaultProfileId,
         spaceId: String = SpaceManager.shared.currentDefaultSpaceId,
         account: Account = AccountController.shared.account ?? AccountController.defaultAccount,
         slot: SpaceWindowSlot? = nil,
         browserState suppliedBrowserState: BrowserState? = nil,
         chromiumWindow: NSWindow? = nil,
         dormant: Bool = false,
         prewarmedContent: MainSplitViewController? = nil) {
        if let chromiumWindow {
            placement = .hosted(chromiumWindow: chromiumWindow)
        } else {
            placement = dormant ? .dormant : .standalone
        }
        let state = suppliedBrowserState ?? BrowserState(
            windowId: windowId,
            localStore: account.localStorage,
            profileId: profileId,
            spaceId: spaceId,
            isIncognito: browserType == .incognito || browserType == .incognitoSpace,
            isIncognitoSpace: browserType == .incognitoSpace,
            isAgentSpace: browserType == .agentSpace
        )
        assert(prewarmedContent == nil || (dormant && prewarmedContent?.state === state))
        self.mainSplitViewController = prewarmedContent ?? MainSplitViewController(
            state: state,
            hosted: chromiumWindow != nil || dormant,
            mediaController: slot?.sidebarMediaController)
        super.init(window: window, windowId: windowId, browserType: browserType,
                   profileId: profileId, spaceId: spaceId, account: account, browserState: state)
        self.slot = slot
        if let slot, prewarmedContent != nil {
            mainSplitViewController.useMediaController(slot.sidebarMediaController)
        }
        switch placement {
        case .standalone:
            adoptOwnWindow(content: mainSplitViewController) {
                setupContentView()
                observeBlockingOverlayVisibility()
            }
        case .dormant:
            // The Browser-bound wiring waits for `attachChromiumWindow`.
            setupHostedSession()
            installMultiSelectionEscapeMonitor()
            BrowserWindowControllersManager.shared.retainDormantSession(self)
            slot?.registerDormantSession(self, for: spaceId)
            // `NSWindowController.init(window:)` made this dormant session the
            // shell's window controller; the responder chain, menu validation
            // and `NSView.unsafeBrowserWindowController` must keep pointing
            // at the presented session (same repair as `registerHostedSession`
            // does for a live background session).
            if let visible = slot?.visibleController, visible !== self {
                window.windowController = visible
            }
        case .hosted:
            // The shell is bound before the mouse-down ownership is set: the
            // page view reads the flag off the window that contains it, which
            // in hosted mode is the shell, and the bridge mirrors the flag onto
            // the shell only once it knows which shell that is.
            Self.setPresentationHostIfSupported(window, windowId: windowId)
            claimMouseDownForWebContents()
            setupHostedSession()
            installMultiSelectionEscapeMonitor()
            BrowserWindowControllersManager.shared.retainWindowControllerUntilWindowClosed(self)
            // Normal, Incognito Space, and agent-Space windows participate in
            // the Space mapping. Agent-Space windows are hidden TYPE_NORMAL
            // windows the user can switch to, so they must register too —
            // otherwise the Space has no `windowsBySpaceId[spaceId]` entry, its
            // seed tab is never created, and surfacing the pip shows an empty
            // Space even though the Chromium window has live tabs.
            if browserType == .normal || browserType == .incognitoSpace || browserType == .agentSpace {
                slot?.registerWindow(self, for: spaceId)
            }
            NotificationCenter.default.post(name: .mainBrowserWindowCreated, object: window)
        }
    }

    /// Hosted-mode counterpart of `adoptOwnWindow`. The shell is dressed by
    /// `ShellWindowCoordinator`; this session only wires what is its own —
    /// teardown on ITS Chromium window's close, theme following while
    /// presented, and the content tree, which `presentInShell()` installs.
    private func setupHostedSession() {
        observeChromiumWindowClose()
        observeChromiumWindowTitle()
        observePlaceholderModeForOmniBox()
        browserState.themeContext.themeAppearancePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                guard let self, self.isPresented, let window = self.window else { return }
                self.applyThemeAppearance(to: window)
            }
            .store(in: &cancellables)
        WindowThemeMessageRouter.shared.observeWindow(browserState)
        NotificationCenter.default.publisher(for: .appearanceDidChange, object: ThemeManager.shared)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isPresented, let window = self.window else { return }
                guard self.browserState.themeContext.hasFixedWindowAppearance else { return }
                self.applyThemeAppearance(to: window)
            }
            .store(in: &cancellables)
        setupContentView()
        observeBlockingOverlayVisibility()
    }

    private func observeChromiumWindowClose() {
        guard let chromiumWindow = hostedChromiumWindow else { return }
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(browserWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification,
                                               object: chromiumWindow)
    }

    /// Chromium titles the hidden window after its active tab, but only the
    /// shell is on screen, and the shell is what the Dock menu, the Window
    /// menu and Mission Control list. The slot sets the title when it
    /// presents a session; this keeps it current through tab switches,
    /// navigations and placeholder mode, and catches up a dormant session
    /// presented before its Browser arrived. Leaving placeholder mode reads
    /// the window's title again: Chromium does not set it again when the new
    /// tab's title matches the one it left there.
    private func observeChromiumWindowTitle() {
        guard let chromiumWindow = hostedChromiumWindow else { return }
        chromiumTitleObservation = chromiumWindow.observe(\.title, options: [.initial]) {
            [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retitleShell(inPlaceholderMode: self.browserState.isInPlaceholderMode)
            }
        }
        browserState.$isInPlaceholderMode
            .dropFirst()
            .sink { [weak self] inPlaceholderMode in
                self?.retitleShell(inPlaceholderMode: inPlaceholderMode)
            }
            .store(in: &cancellables)
    }

    private func retitleShell(inPlaceholderMode: Bool) {
        guard isPresented else { return }
        slot?.retitleShell(presenting: self, inPlaceholderMode: inPlaceholderMode)
    }

    /// Builds and hosts the dormant session's tree hidden, so a first switch
    /// into its Space has nothing left to construct or attach. `presentInShell` would
    /// otherwise load it on the switch.
    func warmUpDormantTree() {
        guard isDormant else { return }
        mainSplitViewController.loadViewIfNeeded()
        mainSplitViewController.adoptAutosavedSplitPositionNow()
        if let bounds = window?.contentView?.bounds {
            mainSplitViewController.view.frame = NSRect(origin: .zero, size: bounds.size)
        }
        mainSplitViewController.view.layoutSubtreeIfNeeded()
        hostSidebarViewInShell()
    }

    /// The Browser spawned under this dormant session's reserved window id
    /// has arrived: `chromiumWindow` is its hidden NSWindow. Wires everything
    /// `init` skipped for a dormant session and registers with the slot as a
    /// live hosted session. If the session is presented already (the switch
    /// showed it ahead of the spawn), Chromium learns that now.
    func attachChromiumWindow(_ chromiumWindow: NSWindow) {
        guard isDormant, let window = self.window else { return }
        placement = .hosted(chromiumWindow: chromiumWindow)
        // Shell first, then the flag it mirrors — as in `init`.
        Self.setPresentationHostIfSupported(window, windowId: windowId)
        claimMouseDownForWebContents()
        observeChromiumWindowClose()
        observeChromiumWindowTitle()
        BrowserWindowControllersManager.shared.noteChromiumWindowAttached(self)
        if isPresented {
            (window as? ShellWindow)?.commandTargetWindow = chromiumWindow
            mirrorFrameToChromiumWindow()
            pushPresentedToChromium(true)
            pushShellFullscreenToChromium(window.styleMask.contains(.fullScreen))
            // Items only this Space watches had no Browser to query through
            // when it was presented.
            SitePreviewStore.shared.refreshWatched(inWindow: windowId)
        }
        if browserType == .normal || browserType == .incognitoSpace || browserType == .agentSpace {
            slot?.registerWindow(self, for: spaceId)
        }
        NotificationCenter.default.post(name: .mainBrowserWindowCreated, object: window)
        replayPendingBrowserCalls()
    }

    /// Tab-opening bridge calls made while this session is dormant. Chromium
    /// has no Browser under the reserved window id yet and would open the URL
    /// in a new window of the last-used profile instead, so they wait for
    /// `attachChromiumWindow`. Bounded, like the shell's command queue.
    private var pendingBrowserCalls: [() -> Void] = []
    private static let pendingBrowserCallLimit = 8

    /// Runs `call` now, or once the Browser arrives if the session is dormant.
    override func performWithBrowser(_ call: @escaping () -> Void) {
        guard isDormant else {
            call()
            return
        }
        guard pendingBrowserCalls.count < Self.pendingBrowserCallLimit else {
            AppLogWarn("[SpaceSessionWindowController] dropping a bridge call for dormant session \(windowId): queue full")
            return
        }
        pendingBrowserCalls.append(call)
    }

    private func replayPendingBrowserCalls() {
        guard !pendingBrowserCalls.isEmpty else { return }
        let calls = pendingBrowserCalls
        pendingBrowserCalls.removeAll()
        // One turn later: the spawn seeds the Space's first tab synchronously
        // after `createBrowser` returns, and the queued tabs belong after it.
        DispatchQueue.main.async {
            calls.forEach { $0() }
        }
    }

    /// Drops a dormant session that will never get a Browser: its Space left
    /// the slot, its profile changed, or the slot closed. A live session is
    /// retired through its Chromium window's close instead.
    func discardDormant() {
        guard isDormant else { return }
        browserState.omniboxNativeSearchAdapter?.close(reason: "window_closed")
        pendingBrowserCalls.removeAll()
        leaveShell()
        removeMultiSelectionEscapeMonitor()
        cancellables.removeAll()
        WindowThemeMessageRouter.shared.stopObservingWindow(windowId: windowId)
        BrowserWindowControllersManager.shared.releaseDormantSession(self)
    }

    override func windowDidDeminiaturize() {
        mainSplitViewController.phiHandleRestoreFromMinimized()
    }

    override func applyThemeAppearanceToContent(_ appearance: NSAppearance?) {
        if mainSplitViewController.isViewLoaded {
            mainSplitViewController.view.appearance = appearance
            if isHosted {
                if mainSplitViewController.sidebarPage.isViewLoaded {
                    mainSplitViewController.sidebarPage.view.appearance = appearance
                }
                if mainSplitViewController.floatingSidebarPage.isViewLoaded {
                    mainSplitViewController.floatingSidebarPage.view.appearance = appearance
                }
            }
        }
    }

    /// Hosted mode: pins this session's own trees (page tree, sidebar page
    /// and floating sidebar content) to the appearance they draw in, resolved to
    /// a concrete one even when it follows the system. Those trees otherwise
    /// inherit the shell window's appearance, which is the presented
    /// session's and changes only when a slide lands (`applyWindowChrome`):
    /// during a switch between Spaces of different appearances — an
    /// Incognito Space is always dark — both trees drew in the leaving one's,
    /// and the entering Space flipped to its own after the landing. The
    /// landing's `applyThemeAppearance` hands them back to the window.
    func pinContentAppearanceForSwitch() {
        guard isHosted, mainSplitViewController.isViewLoaded else { return }
        let appearance = resolvedContentAppearance
        mainSplitViewController.view.appearance = appearance
        if mainSplitViewController.sidebarPage.isViewLoaded {
            mainSplitViewController.sidebarPage.view.appearance = appearance
        }
        if mainSplitViewController.floatingSidebarPage.isViewLoaded {
            mainSplitViewController.floatingSidebarPage.view.appearance = appearance
        }
    }

    /// The appearance this session's content draws in: its fixed window
    /// appearance, or the one the app currently resolves to.
    var resolvedContentAppearance: NSAppearance? {
        let context = browserState.themeContext
        return context.windowAppearance ?? context.currentAppearance.nsAppearance
    }
    
    /// The page tree's overlays and the window-level state that follows it.
    /// A standalone window's content view controller is the page tree
    /// already; a hosted one installs it in the shell when presented.
    private func setupContentView() {
        guard let _ = self.window else { return }

        let sidebarExpansionFinished = mainSplitViewController.sidebarExpansionDidFinish
        $browserState.compactMap { $0 }
            .flatMap { state in
                state.sidebarCollapsedPublisher.combineLatest(
                    state.$isInFullScreenMode,
                    NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                        .map { _ in }
                        .merge(with: state.$isTranscriptDocked.map { _ in }, sidebarExpansionFinished,
                               state.$focusingTab
                                   .map { $0?.$isInContentFullscreen.map { _ in }.eraseToAnyPublisher()
                                       ?? Just(()).eraseToAnyPublisher() }
                                   .switchToLatest())
                        .prepend(())
                )
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshTrafficLightVisibility() }
            .store(in: &cancellables)

        // Again, synchronously, because the sink above delivers on the main
        // queue: its first pass lands a turn after this window is built, and a
        // Space switched to cold builds and presents its window inside that
        // turn. The lights would be drawn once where AppKit put them and then
        // visibly step onto the row. A warm Space was placed long before it is
        // shown, which is why only a cold one shows the step. The layout guard
        // inside makes the sink's own first pass a no-op.
        if !isHosted {
            updateTrafficLightPlacement(
                fullScreen: browserState.isInFullScreenMode
            )
        }

        // A hosted Space shows its toasts in the shell's shared overlay
        // (`ShellSplitViewController.presentToastOverlay(for:)`).
        if !isHosted {
            mainSplitViewController.addChild(toastContainerViewController)
            mainSplitViewController.view.addSubview(toastContainerViewController.view)
            toastContainerViewController.view.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
        }

        mainSplitViewController.addChild(imagePreviewOverlayViewController)
        mainSplitViewController.view.addSubview(imagePreviewOverlayViewController.view)
        imagePreviewOverlayViewController.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        // A standalone window's floating panel goes after the window-wide
        // views above, as a hosted shell keeps its panel above the whole
        // session: the panel draws over them, so it takes the clicks where
        // it covers them too.
        mainSplitViewController.webContentContainerViewController
            .setupFloatingSidebar(in: mainSplitViewController)

        // A peek's appear flight starts from the press that opened it, which
        // is long gone by the time the panel is built — start recording now.
        peekOriginTracker = PeekOriginTracker(
            paneViewController: mainSplitViewController.webContentContainerViewController
        )

        // Peek popup: each peek belongs to its opener tab, so the one panel
        // always shows the focused tab's peek — or its split partner's, as a
        // peek covers the whole split. Switching tabs swaps the hosted
        // content to the newly focused opener's peek, hides the panel while
        // the focused tab has none, and dismisses it only when no peek is
        // left in the window.
        $browserState
            .flatMap { state in
                state.peekState.$peeksByOpener
                    .combineLatest(state.$focusingTab, state.$splits)
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] peeksByOpener, focusingTab, splits in
                guard let self else { return }
                let peekTabIds = peeksByOpener.mapValues { $0.guid }
                let previousPeekTabIds = self.previousPeekTabIdsByOpener
                self.previousPeekTabIdsByOpener = peekTabIds
                // A press funds only the peek it opened. The focused tab does
                // not change while a peek is created (the opener stays
                // focused), so a focus change means the recorded press and
                // whatever peek shows up next are unrelated — drop it, or a
                // peek revealed later flies out of an unrelated click.
                if focusingTab?.guid != self.lastFocusedTabIdForPeek {
                    self.lastFocusedTabIdForPeek = focusingTab?.guid
                    self.peekOriginTracker?.invalidate()
                }
                guard !peeksByOpener.isEmpty else {
                    self.peekPanelController?.dismiss()
                    return
                }
                if let visible = BrowserState.visiblePeek(focusingTab: focusingTab,
                                                          peeksByOpener: peeksByOpener,
                                                          splits: splits) {
                    self.presentPeekPanel(
                        for: visible.tab,
                        flyIn: Self.isFreshlyOpenedPeek(
                            previousPeekTabIdsByOpener: previousPeekTabIds,
                            openerTabId: visible.openerTabId,
                            peekTabId: visible.tab.guid
                        )
                    )
                } else {
                    self.peekPanelController?.hide()
                }
            }
            .store(in: &cancellables)

        // Reader View overlay: each reader belongs to its origin tab — a
        // strip tab, or the page in a peek — so the one panel always shows
        // the reader on screen for the focused tab (its own, else its
        // peek's): switching tabs swaps the hosted content, hides the panel
        // while the focused tab has none, and dismisses it only when no
        // reader is left in the window. Peeks are an input because a peek's
        // reader comes and goes with its peek.
        $browserState
            .flatMap { state in
                state.readerOverlayState.$readersByOrigin
                    .combineLatest(state.$focusingTab, state.peekState.$peeksByOpener, state.$splits)
                    .map { readersByOrigin, focusingTab, peeksByOpener, splits in
                        (readersByOrigin.isEmpty,
                         BrowserState.visibleReaderOverlays(focusingTab: focusingTab,
                                                            readersByOrigin: readersByOrigin,
                                                            peeksByOpener: peeksByOpener,
                                                            splits: splits))
                    }
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] noReaders, visibleReaders in
                guard let self else { return }
                guard !noReaders else {
                    self.readerPanelControllers.values.forEach { $0.dismiss() }
                    return
                }
                self.showReaderPanels(visibleReaders)
            }
            .store(in: &cancellables)
    }

    /// Handles the window's blocking overlays: the omnibox eclipses the
    /// peek/reader panels beneath it, and tab search conceals them.
    private func observeBlockingOverlayVisibility() {
        NotificationCenter.default.publisher(for: .phiInWindowOverlayVisibilityChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self,
                      let visible = notification.userInfo?["visible"] as? Bool else { return }
                // Hosted mode: every session of the shell sees the shell's
                // overlays, so they carry the posting session. Its own hide
                // must still land after it left the shell — `concealFromShell`
                // dismisses the overlays once `isPresented` is already false,
                // and possibly after its tree (tab search included) left the
                // window — or its peek/reader stay eclipsed or concealed on
                // return.
                if let owner = notification.userInfo?["windowId"] as? Int {
                    guard owner == self.windowId,
                          !visible || self.isPresentedOrLegacy else { return }
                } else {
                    guard notification.object as? NSWindow === self.window,
                          self.isPresentedOrLegacy else { return }
                }
                if notification.userInfo?["surface"] as? String == "omnibox" {
                    self.peekPanelController?.setEclipsedByInWindowOverlay(visible)
                    self.readerPanelControllers.values.forEach {
                        $0.setEclipsedByInWindowOverlay(visible)
                    }
                } else {
                    self.peekPanelController?.setConcealedByInWindowOverlay(visible)
                    self.readerPanelControllers.values.forEach {
                        $0.setConcealedByInWindowOverlay(visible)
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// Whether the focused opener's peek is one the user just opened, rather
    /// than one that was already mounted under that opener — switching back
    /// to an existing peek must not spend a press on a flight.
    static func isFreshlyOpenedPeek(previousPeekTabIdsByOpener: [Int: Int],
                                    openerTabId: Int,
                                    peekTabId: Int) -> Bool {
        previousPeekTabIdsByOpener[openerTabId] != peekTabId
    }

    private func presentPeekPanel(for tab: Tab, flyIn: Bool) {
        // A background session of a hosted shell owns no on-screen surface;
        // its panel is re-shown by the peek/reader sinks once presented.
        guard let window = self.window, isPresentedOrLegacy else { return }
        if peekPanelController == nil {
            let container = mainSplitViewController.webContentContainerViewController
            peekPanelController = PeekPanelController(
                browserState: browserState,
                parentWindow: window,
                anchorView: container.view,
                cardViewProvider: { [weak container] in container?.currentPageCardView },
                headerViewProvider: { [weak container] in container?.currentHeaderRowView },
                originTracker: peekOriginTracker
            )
            // A reader over the peek covers the peek card, which moves with
            // the peek's own layout.
            peekPanelController?.onLayout = { [weak self] in
                self?.readerPanelControllers.values.forEach { $0.relayoutIfVisible() }
            }
            container.onPageMounted = { [weak self] in
                self?.peekPanelController?.relayoutIfVisible()
            }
        }
        peekPanelController?.present(tab: tab, flyIn: flyIn)
    }

    /// The card a reader covers: the peek card when its origin is the page
    /// the peek panel is showing, its origin's pane card when that tab is in
    /// the mounted split, else the focused tab's page card.
    private func readerCard(for readerTab: Tab,
                            container: WebContentContainerViewController?) -> ReaderPanelController.Card? {
        let originTabId = browserState.readerOverlayState.originTabId(forReaderTabId: readerTab.guid)
        if let originTabId,
           let peekTab = browserState.peekState.peekTab(withId: originTabId),
           let peekPanel = peekPanelController, peekPanel.isHosting(peekTab) {
            return .init(view: peekPanel.pageCardView,
                         cornerRadius: PeekPanelController.cornerRadius)
        }
        if let originTabId,
           let paneCard = container?.currentSplitPaneCardView(forTabId: originTabId) {
            // Inside the pane's focus ring, so the ring shows which pane is
            // focused; the corner stays concentric with the pane's.
            let inset = SplitPaneHostView.focusRingThickness
            return .init(view: paneCard,
                         cornerRadius: max(0, (paneCard.layer?.cornerRadius ?? 0) - inset),
                         inset: inset)
        }
        guard let card = container?.currentPageCardView else { return nil }
        return .init(view: card,
                     cornerRadius: card.layer?.cornerRadius ?? 0)
    }

    /// Shows `visibleReaders` (see `BrowserState.visibleReaderOverlays`),
    /// each in its pane's slot, and hides the slots left without one.
    private func showReaderPanels(_ visibleReaders: [Tab]) {
        var shownSlots = Set<Int>()
        for reader in visibleReaders {
            let slot = readerPanelSlot(for: reader)
            shownSlots.insert(slot)
            presentReaderPanel(for: reader, slot: slot)
        }
        for (slot, panel) in readerPanelControllers where !shownSlots.contains(slot) {
            panel.hide()
        }
        // Moving focus between panes remounts the split in the newly focused
        // tab's controller, possibly after this pass: re-fit to the pane
        // cards that are live once it has.
        DispatchQueue.main.async { [weak self] in
            self?.readerPanelControllers.values.forEach { $0.relayoutIfVisible() }
        }
    }

    /// A split pane's reader takes the panel for that pane's slot; every
    /// other reader (single tab, over a peek) slot 0.
    private func readerPanelSlot(for readerTab: Tab) -> Int {
        guard let originTabId = browserState.readerOverlayState.originTabId(forReaderTabId: readerTab.guid),
              let slot = browserState.splitGroup(forTabId: originTabId)?.slot(of: originTabId) else {
            return 0
        }
        return slot
    }

    private func presentReaderPanel(for tab: Tab, slot: Int) {
        guard let window = self.window, isPresentedOrLegacy else { return }
        if readerPanelControllers[slot] == nil {
            let container = mainSplitViewController.webContentContainerViewController
            readerPanelControllers[slot] = ReaderPanelController(
                browserState: browserState,
                parentWindow: window,
                anchorView: container.view,
                cardViewProvider: { [weak self, weak container] readerTab in
                    self?.readerCard(for: readerTab, container: container)
                }
            )
        }
        // A reader moving to the other slot (panes swapped) leaves its old
        // panel first: a native view has one superview.
        for (otherSlot, panel) in readerPanelControllers where otherSlot != slot {
            panel.detachContentIfHosting(tabId: tab.guid)
        }
        readerPanelControllers[slot]?.present(tab: tab,
                                              focusContent: browserState.readerOverlayTakesFocus(tab))
    }

    // MARK: - Hosted window mode

    /// Installs this session's content in the slot's shell and makes it the
    /// window's controller, so the responder chain, menu validation and
    /// `BrowserWindowControllersManager.findControllerWith` resolve to
    /// the Space on screen. The previous session's content leaves the window
    /// with the content-view-controller swap, which is what takes its tab's
    /// native view out of the window and lets Chromium mark it hidden.
    /// `installingView: false` leaves the tree out of the shell for a slide
    /// that places it itself (`installSessionViewInShell` later);
    /// `completing: false` defers the focus and panel hand-over to
    /// `completePresentationInShell`, called when that slide lands.
    ///
    /// `deferringChromium` keeps the Chromium round trips (frame mirror,
    /// `setPresented:`) off the current run-loop pass: a switch that animates
    /// wants its first frame on screen before anything else runs, and the
    /// slot pushes both sides' presentation to Chromium one turn later.
    func presentInShell(installingView: Bool = true,
                        completing: Bool = true,
                        deferringChromium: Bool = false) {
        guard isHosted, let window = self.window else { return }
        presentedInShell = true
        window.windowController = self
        (window as? ShellWindow)?.commandTargetWindow = hostedChromiumWindow
        // The shell stays key across a Space switch, so no key notification
        // tells the manager that the active controller changed.
        BrowserWindowControllersManager.shared.notePresentedInShell(self)
        // A freshly built tree would otherwise show the default sidebar width
        // for one tick and then jump to the saved one.
        mainSplitViewController.adoptAutosavedSplitPositionNow()
        if installingView {
            installSessionViewInShell()
        }
        if !deferringChromium {
            pushPresentationToChromium()
        }
        if completing {
            completePresentationInShell()
        }
    }

    /// The Chromium half of presenting: the hidden window takes the shell's
    /// frame and its Browser learns it is the presented one.
    func pushPresentationToChromium() {
        guard isPresented else { return }
        mirrorFrameToChromiumWindow()
        pushPresentedToChromium(true)
    }

    /// The deferred half of `concealFromShell(deferringChromium: true)`.
    func pushConcealmentToChromium() {
        guard !isPresented else { return }
        pushPresentedToChromium(false)
    }

    /// Hosted mode: tells Chromium the presented Browser lost (or regained)
    /// the activation a key window carries. Presentation is not activation:
    /// this session stays presented in its shell while the user works in
    /// another shell, a standalone Incognito or Kiosk window, or another
    /// app, and Chromium's activation order — `chrome.windows.getLastFocused`,
    /// the Dock's "New Window", external URL opens — has to follow key, not
    /// what is on screen. The shell resigning key is the only signal for
    /// that: its hidden browser window is never key itself.
    func pushActiveToChromium(_ active: Bool) {
        guard isHosted, isPresented, hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setHostedActive(_:forWindowId:)))
        else { return }
        AppLogDebug("[SpaceSessionWindowController] hosted \(windowId) active=\(active)")
        bridge.setHostedActive(active, forWindowId: Int64(windowId))
    }

    /// Hosted mode: mirrors the shell's native fullscreen state onto this
    /// session's Browser. Chromium never fullscreens the hidden window, so a
    /// transition the user starts on the shell — the green button, the menu
    /// item — reaches Chromium only through here; without it a tab's DOM
    /// fullscreen survives the shell's exit. Idempotent on the Chromium
    /// side, so the transitions Chromium started itself (content
    /// fullscreen, press-and-hold Esc — answered by `requestShellFullscreen`) are
    /// no-ops. Dormant sessions have no Browser to tell yet;
    /// `attachChromiumWindow` catches a presented one up. Chromium passes a
    /// presented session's state on to the window's other Space instances at
    /// once, so the push at one of their later presents is a no-op there.
    func pushShellFullscreenToChromium(_ fullscreen: Bool) {
        guard isHosted, hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setHostedFullscreen(_:forWindowId:)))
        else { return }
        let windowId = Int64(self.windowId)
        // Same deferral as `pushPresentedToChromium`: a fullscreen state
        // change runs Chromium's transition callbacks, not something to do
        // from inside Browser::Create.
        if BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPresented, self.hostedChromiumWindow != nil,
                      let window = self.window,
                      window.styleMask.contains(.fullScreen) == fullscreen else { return }
                AppLogDebug("[SpaceSessionWindowController] hosted \(windowId) fullscreen=\(fullscreen) (deferred)")
                bridge.setHostedFullscreen(fullscreen, forWindowId: windowId)
            }
            return
        }
        AppLogDebug("[SpaceSessionWindowController] hosted \(windowId) fullscreen=\(fullscreen)")
        bridge.setHostedFullscreen(fullscreen, forWindowId: windowId)
    }

    /// Hosted mode: re-announces this presented session to Chromium. The
    /// shell becoming key (the user clicking from one shell to another) is
    /// not a widget activation Chromium can observe, so the activation order
    /// that `chrome.windows.getLastFocused`, the Dock's "New Window" and
    /// external URL opens follow is refreshed by hand. Idempotent on the
    /// Chromium side.
    func reassertPresentedToChromium() {
        guard isHosted, isPresented else { return }
        pushPresentedToChromium(true)
    }

    /// Window-level chrome for this session: appearance, fullscreen state,
    /// traffic lights. Applied when the session takes the whole shell — at
    /// once for an instant present, when the slide lands for an animated one,
    /// so the titlebar and background do not change ahead of the content.
    private func applyWindowChrome() {
        guard let window else { return }
        applyThemeAppearance(to: window)
        let isNativeFullScreen = window.styleMask.contains(.fullScreen)
        if browserState.isInFullScreenMode != isNativeFullScreen {
            browserState.toggleFullScreenMode(isNativeFullScreen)
        }
        // A session presented into a shell that is already fullscreen (or
        // no longer is) takes the shell's state on the Chromium side too.
        pushShellFullscreenToChromium(isNativeFullScreen)
        applyTrafficLightVisibility(collapsed: browserState.sidebarCollapsed,
                                    fullScreen: isNativeFullScreen)
    }

    /// The session's tree as a subview of the shell's root — not the window's
    /// content view controller: two trees coexist during a switch (the
    /// leaving one animates out live), and installing a view never resizes
    /// the window the way a content view controller does.
    func installSessionViewInShell() {
        guard isHosted, let split = shellSplit else { return }
        presentSidebarViewInShell()
        installPageTreeInShell()
        split.sidebarHost.followTheme(of: self)
        split.contentHost.followTheme(of: self)
        split.floatingSidebarHost.present(browserState)
    }

    /// The page tree alone, into the shell's page area, above whatever is
    /// there (the band slide mounts the entering page tree at its start,
    /// keeping it transparent until the sidebar animation lands).
    func installPageTreeInShell() {
        guard isHosted, let split = shellSplit else { return }
        let t0 = CACurrentMediaTime()
        split.contentHost.install(mainSplitViewController.view)
        AppLogDebug("[SpaceSessionWindowController] page tree installed in \(Int((CACurrentMediaTime() - t0) * 1000))ms (dormant=\(isDormant))")
    }

    /// Makes this session's page tree and its page of the window's sidebar
    /// resident in the shell (hidden until presented), sized by their
    /// respective hosts. Done as soon as a session has a shell — dormant or
    /// background — so its first switch has nothing to bring into the window.
    func hostSidebarViewInShell() {
        guard isHosted, let split = shellSplit else { return }
        mainSplitViewController.loadViewIfNeeded()
        split.contentHost.host(mainSplitViewController.view)
        mainSplitViewController.webContentContainerViewController.bindSpacesPickerToSession()
        let sidebar = split.sidebar(startingWith: self)
        sidebar.bindSpaceStripToSession()
        let page = mainSplitViewController.sidebarPage
        sidebar.host(page)
        page.view.layoutSubtreeIfNeeded()
        if !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            split.floatingSidebarHost.host(browserState)
        }
    }

    /// Makes this session's page the sidebar's, and its Space the one the
    /// sidebar's header and bottom bar show.
    func presentSidebarViewInShell() {
        guard isHosted, let split = shellSplit else { return }
        let page = mainSplitViewController.sidebarPage
        page.view.layer?.transform = CATransform3DIdentity
        split.sidebar(startingWith: self).present(page)
    }

    /// Shows this session's page in the sidebar without making it the
    /// sidebar's own: the band slide brings it in beside the leaving page,
    /// and the sidebar takes it when the slide lands.
    func showSidebarPageInShell() {
        guard isHosted, let split = shellSplit else { return }
        let page = mainSplitViewController.sidebarPage
        page.view.layer?.transform = CATransform3DIdentity
        split.sidebar(startingWith: self).show(page)
    }

    /// The shell split this session presents into, once it has a shell.
    var shellSplit: ShellSplitViewController? {
        (window as? ShellWindow)?.shellController?.split
    }

    /// Focus and panel hand-over, one turn after the tree is in the shell (or
    /// when a slide has landed on it).
    func completePresentationInShell() {
        guard isPresented else { return }
        applyWindowChrome()
        shellSplit?.presentToastOverlay(for: browserState)
        SitePreviewStore.shared.refreshWatched(inWindow: windowId)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented, self.window?.isKeyWindow == true else { return }
            self.mainSplitViewController.webContentContainerViewController.restoreFocusAfterPresentation()
            self.reshowOverlayPanelsAfterPresent()
        }
        if omniBoxOwedForEmptyWindow {
            openOmniBoxForEmptyWindowIfConfigured()
        }
    }

    /// The peek and reader sinks only act while presented, so a session
    /// re-entering the shell re-shows the panels its focused tab owns.
    private func reshowOverlayPanelsAfterPresent() {
        guard let focusingTab = browserState.focusingTab else { return }
        if let peekTab = browserState.visiblePeek(focusingTab: focusingTab)?.tab {
            presentPeekPanel(for: peekTab, flyIn: false)
        }
        showReaderPanels(browserState.visibleReaderOverlays(focusingTab: focusingTab))
    }

    /// Content fullscreen (video, `requestFullscreen`) on one of this
    /// session's tabs. The window is not driven from here in either mode:
    /// Chromium fullscreens a legacy window itself, and in hosted mode its
    /// change to the hidden window's fullscreen state reaches the shell
    /// through `windowRequestedFullscreen:` (`requestShellFullscreen`) —
    /// which also carries the cases a content notification cannot, such as
    /// a page leaving fullscreen inside a window the user had fullscreened.
    /// The slot's restore record leaves a page's fullscreen out, so it is
    /// rewritten here (`SpaceWindowSlot.snapshotIsFullScreen`).
    override func handleTabContentFullscreen(isFullscreen: Bool) {
        slot?.sessionContentFullscreenDidChange(self)
    }

    /// Hosted mode: Chromium changed this session's Browser fullscreen
    /// state; the shell follows while this session is presented.
    func requestShellFullscreen(_ fullscreen: Bool, targetDisplayId: Int64 = -1) {
        guard isHosted else {
            // Chromium hosts this Browser but this side does not follow it;
            // nothing will answer the request, so end the transition Chromium
            // is waiting on.
            Self.completeHostedFullscreenTransition(windowId: windowId)
            return
        }
        guard let slot else {
            completeShellFullscreenTransition()
            return
        }
        slot.sessionRequestedShellFullscreen(self, fullscreen: fullscreen,
                                             targetDisplayId: targetDisplayId)
    }

    func beginFullscreenEscape() -> (() -> Void)? {
        guard isHosted, isPresented, hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.beginHostedFullscreenEscape(windowId:)))
        else { return nil }
        return bridge.beginHostedFullscreenEscape(windowId: Int64(windowId))
    }

    func preHandleKeyEquivalent(_ event: NSEvent) -> PhiKeyEquivalentHandling {
        guard isHosted, isPresented, hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.preHandleHostedKeyEquivalent(_:forWindowId:)))
        else { return .unhandled }
        return bridge.preHandleHostedKeyEquivalent(event, forWindowId: Int64(windowId))
    }

    func postHandleKeyEquivalent(_ event: NSEvent) -> PhiKeyEquivalentHandling {
        guard isHosted, isPresented, hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.postHandleHostedKeyEquivalent(_:forWindowId:)))
        else { return .unhandled }
        return bridge.postHandleHostedKeyEquivalent(event, forWindowId: Int64(windowId))
    }

    func completeShellFullscreenTransition() {
        guard isHosted, hostedChromiumWindow != nil else { return }
        Self.completeHostedFullscreenTransition(windowId: windowId)
    }

    /// Ends the fullscreen transition Chromium marked pending for a hosted
    /// Browser when it asked the shell to follow its fullscreen change.
    static func completeHostedFullscreenTransition(windowId: Int) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.hostedFullscreenTransitionDidComplete(forWindowId:)))
        else { return }
        bridge.hostedFullscreenTransitionDidComplete(forWindowId: Int64(windowId))
    }

    /// Withdraws this session from the shell without removing its content:
    /// the entering session's `presentInShell()` replaces it. Window-level
    /// surfaces this session put up (panels, traffic-light positioner) are
    /// dropped so the entering session can take them over.
    ///
    /// `removingView` false is the Space switch: the entering session takes
    /// over the page area and the leaving sidebar content stays resident.
    /// True means the session is leaving the shell, sidebar content included.
    /// `deferringChromium` leaves `setPresented:NO` to the slot, which pushes
    /// it together with the entering session's `setPresented:YES` after the
    /// switch's first frame.
    func concealFromShell(removingView: Bool = true, deferringChromium: Bool = false) {
        guard isHosted, isPresented else { return }
        shellSplit?.sidebar?.bottomBarSwiftUI.clearLibraryCapture()
        shellSplit?.floatingSidebarHost.floatingSidebarViewController?.bottomBarSwiftUI.clearLibraryCapture()
        browserState.omniboxNativeSearchAdapter?.beginContextTransition(reason: "surface_hidden")
        presentedInShell = false
        // Library covers the window's one sidebar, which the next Space takes over.
        dismissLibraryImmediately()
        if removingView {
            removeSessionViewFromShell(evictingSidebar: true)
        }
        peekPanelController?.hide()
        readerPanelControllers.values.forEach { $0.hide() }
        // Transient overlays are dismissed, not carried across the switch:
        // `reshowOverlayPanelsAfterPresent` does not bring them back, and a
        // stale `hasShown` would make the next ⌘T/⌘L/⌘W act on an overlay
        // that is no longer on screen.
        if omniBoxContainerViewController?.hasShown == true {
            omniBoxContainerViewController?.hideOmniBox()
        }
        if searchTabsContainerViewController?.hasShown == true {
            searchTabsContainerViewController?.hideSearchTabs()
        }
        // A Ctrl+Tab session is watched through the shell, which a switch
        // (⌃1…⌃9 shares its modifier) keeps key; left running, releasing
        // Ctrl would select a tab in this hidden Space.
        browserState.tabSwitchManager.cancelSession()
        browserState.tabSwitchManager.noteSpaceConcealed()
        // An unanswered ask-Space chooser is a child of the shell, not of
        // this Space's tree; it resolves as declined instead of staying over
        // the next Space.
        PhiChromiumCoordinator.shared.declineChooser(windowId: Int64(windowId))
        if !deferringChromium {
            pushPresentedToChromium(false)
        }
    }

    /// Takes this session out of the shell entirely — page tree and resident
    /// sidebar content — whether or not it was presented. For a session
    /// that is leaving the slot (closing in the background, dropped while
    /// dormant); a presented one goes through `concealFromShell()`.
    func leaveShell() {
        browserState.omniboxNativeSearchAdapter?.beginContextTransition(reason: "surface_hidden")
        guard isHosted else { return }
        if isPresented {
            concealFromShell()
        } else {
            removeSessionViewFromShell(evictingSidebar: true)
        }
    }

    /// Hides this session's page of the sidebar (the band slide hides the
    /// leaving band ahead of the page tree).
    func concealSidebarViewInShell() {
        guard isHosted, mainSplitViewController.isViewLoaded, let split = shellSplit else { return }
        split.sidebar?.conceal(mainSplitViewController.sidebarPage)
    }

    /// Conceals the resident page and sidebar trees for the next switch.
    /// Chromium observes the page's hidden ancestor through viewDidHide.
    /// `evictingSidebar` removes both trees when the session leaves the shell
    /// (closing, rebinding, or a dormant session being dropped).
    func removeSessionViewFromShell(evictingSidebar: Bool = false) {
        guard isHosted, mainSplitViewController.isViewLoaded else { return }
        if evictingSidebar {
            shellSplit?.floatingSidebarHost.evictContent(for: browserState)
        }
        // A fullscreen page is lifted out of the page tree, under the
        // shell's content view; hiding the tree would leave it on screen.
        mainSplitViewController.webContentContainerViewController
            .collapseContentFullscreenForConcealment()
        let content = mainSplitViewController.view
        if let host = shellSplit?.contentHost {
            if evictingSidebar {
                host.evict(content)
            } else {
                host.conceal(content)
            }
        } else {
            content.removeFromSuperview()
        }
        let page = mainSplitViewController.sidebarPage
        guard page.isViewLoaded, let sidebar = page.sidebar as? SidebarViewController else { return }
        page.view.layer?.transform = CATransform3DIdentity
        if evictingSidebar {
            sidebar.evict(page)
        } else {
            sidebar.conceal(page)
        }
    }

    /// Keeps the hidden Chromium window's frame equal to the shell's so
    /// Chromium's bounds-dependent logic (popup placement, `chrome.windows`
    /// bounds, new-window cascading) answers for the window the user sees.
    func mirrorFrameToChromiumWindow() {
        guard let chromiumWindow = hostedChromiumWindow, let window = self.window else { return }
        let target = window.frame
        if chromiumWindow.frame != target {
            chromiumWindow.setFrame(target, display: false)
        }
    }

    private static func setPresentationHostIfSupported(_ shell: NSWindow?, windowId: Int) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setPresentationHost(_:forWindowId:)))
        else { return }
        bridge.setPresentationHost(shell, forWindowId: Int64(windowId))
    }

    /// Tells Chromium whether this session is the one presented in its shell.
    /// Nothing is sent for a dormant session (no Browser answers to its id
    /// yet; `attachChromiumWindow` sends the state once one does).
    ///
    /// Presenting drives `Browser::DidBecomeActive()`. From inside Chromium's
    /// synchronous window-created callback that would re-enter a Browser
    /// still under construction (the same hazard the deferred close in
    /// `SpaceWindowSlot.registerWindow` avoids), so the call is deferred one
    /// turn there, and dropped if the session's state moved on meanwhile.
    private func pushPresentedToChromium(_ presented: Bool) {
        guard hostedChromiumWindow != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setPresented(_:forWindowId:)))
        else { return }
        let windowId = Int64(self.windowId)
        if BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPresented == presented,
                      self.hostedChromiumWindow != nil else { return }
                bridge.setPresented(presented, forWindowId: windowId)
            }
            return
        }
        bridge.setPresented(presented, forWindowId: windowId)
    }

    // MARK: - Traffic light placement

    /// Shows or hides the native traffic lights for the sidebar state and
    /// re-places them on the chrome row. Driven by the sidebar/fullscreen sink
    /// and, in hosted mode, re-applied when a session is presented (the sink
    /// is silent for background sessions).
    private func applyTrafficLightVisibility(collapsed: Bool, fullScreen: Bool) {
        guard let window else { return }
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        let waitingForSidebar = mainSplitViewController.isSidebarExpanding
        let hideTrafficLights = !fullScreen && !traditionalLayout
            && (collapsed || waitingForSidebar)

        // This runs on every defaults change, and a set of `isHidden` or
        // `titlebarAppearsTransparent` retiles the titlebar, so only actual
        // changes are applied.
        window.setTitlebarButtonsHidden(hideTrafficLights)
        // Right-sidebar full screen keeps the lights in the sidebar header
        // (`SidebarHeaderView.updateTrafficLights`), so the bar that slides
        // down with the menu bar would only repeat them on the wrong side.
        // A page in full screen or Library covers the header, so the bar keeps them.
        window.setTitlebarContainerHidden(fullScreen && SidebarPosition.isOnRight
            && librarySidebarController?.isVisible != true
            && window.styleMask.contains(.fullScreen)
            && browserState.focusingTab?.isInContentFullscreen != true)

        if window.titlebarAppearsTransparent == fullScreen {
            window.titlebarAppearsTransparent = !fullScreen
        }
        updateTrafficLightPlacement(fullScreen: fullScreen)
    }

    /// Reconciles the native buttons with the current sidebar.
    override func refreshTrafficLightVisibility() {
        guard isPresentedOrLegacy else { return }
        // Library in a collapsed sidebar's place has the lights over it, as the sidebar would.
        applyTrafficLightVisibility(collapsed: browserState.sidebarCollapsed && shellSplit?.isLibraryOpen != true,
                                    fullScreen: browserState.isInFullScreenMode)
    }

    /// Centre line of the chrome row that runs beside the traffic lights, as a
    /// distance from the top of the window.
    ///
    /// Vertical layouts share the sidebar control row's placement;
    /// `.comfortable` is the horizontal tab strip, whose tab row starts
    /// `WebContentConstant.edgesSpacing - 2` below the top of the window.
    static func chromeRowCenter(
        for layoutMode: LayoutMode,
        edgeToEdgeEnabled: Bool = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue()
    ) -> CGFloat {
        switch layoutMode {
        case .performance, .balanced:
            return SidebarHeaderView.controlRowTopOffset(for: layoutMode, edgeToEdgeEnabled: edgeToEdgeEnabled) + 12
        case .comfortable:
            return WebContentConstant.edgesSpacing - 2 + TabStripMetrics.Strip.tabHeight / 2
        }
    }

    /// Shifts the native traffic lights onto the chrome row beside them.
    ///
    /// AppKit centres the discs in the titlebar height Chromium reports, which
    /// is the same place in all three layouts while Phi's own row sits
    /// somewhere different in each — so left alone the lights line up with at
    /// most one layout. The lights are what moves, rather than the rows: a row
    /// carries the header's vertical rhythm and the strip's hit targets with
    /// it, and the lights carry nothing.
    /// `KioskBrowserWindowController` holds its own lights on its toolbar's
    /// centre line with the same positioner.
    ///
    /// The row centre is handed over as an absolute distance from the top of
    /// the window rather than as a shift off AppKit's placement, so a titlebar
    /// AppKit re-tiles or re-heights later — which is what a system overlay
    /// over the window does — cannot leave the lights describing the place the
    /// row used to be.
    private func updateTrafficLightPlacement(fullScreen: Bool) {
        guard let window else { return }
        // Hosted: the lights belong to the shell window, which keeps one
        // positioner across every Space it presents.
        if isHosted {
            (window as? ShellWindow)?.shellController?.updateTrafficLightPlacement(fullScreen: fullScreen)
            return
        }
        let layout = WebContentLayout(browserState: browserState)
        guard !fullScreen else {
            // AppKit rebuilds the titlebar across the transition and restores
            // the default placement on its own. The direction still follows
            // the layout: the Comfortable strip aligns to the zoom button.
            trafficLightPositioner?.stop(restoringPlacement: false)
            trafficLightPositioner = nil
            trafficLightLayout = nil
            window.setTitlebarLayoutDirection(layout.titlebarLayoutDirection)
            return
        }
        let textSize = InterfaceTextSize.current
        guard !layout.placesTrafficLights(like: trafficLightLayout)
                || trafficLightTextSize != textSize
                || trafficLightPositioner == nil else { return }

        trafficLightPositioner?.stop(restoringPlacement: true)
        let positioner = TrafficLightPositioner(window: window, layout: layout)
        trafficLightPositioner = positioner
        trafficLightLayout = layout
        trafficLightTextSize = textSize
        positioner.start()
    }

    override func tearDownForWindowClose() {
        browserState.teardownLibraryPaneForWindowClose()
        libraryWindowController?.close()
        libraryWindowController = nil
        dismissLibraryImmediately()
        // Drop peek bookkeeping and the panel; the peek tab itself is torn
        // down by Chromium together with the window's tab strip.
        browserState.teardownPeekForWindowClose()
        peekPanelController?.dismiss()
        // Same for the reader overlay and its surface tab.
        browserState.teardownReaderOverlayForWindowClose()
        readerPanelControllers.values.forEach { $0.dismiss() }
    }


    /// Restore and show a window that was previously hidden (e.g., dangling window after login)
    /// This restores the window to normal state and makes it visible
    override func restoreAndShowWindow() {
        guard let window = self.window else { return }

        if isHosted {
            // `window` is the slot's shared shell, placed by the slot; only the
            // hidden Chromium window was parked by `hideDanglingWindow`. Undo
            // that without showing it, and front the shell only for the
            // session it presents.
            if let chromiumWindow = hostedChromiumWindow {
                chromiumWindow.level = .normal
                chromiumWindow.alphaValue = 1.0
            }
            mirrorFrameToChromiumWindow()
            if isPresented {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            AppLogInfo("🪟 [WindowController] Hosted dangling session restored - windowId: \(windowId) presented: \(isPresented)")
            return
        }
        super.restoreAndShowWindow()
    }

    func bounceContentForSpaceSwitchEdge(forward: Bool) {
        guard let subviews = window?.contentView?.subviews, !subviews.isEmpty else { return }
        let offset: CGFloat = forward ? -32 : 32
        for view in subviews {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            let bounce = CAKeyframeAnimation(keyPath: "transform.translation.x")
            bounce.values = [0, offset, 0]
            bounce.keyTimes = [0, 0.4, 1]
            bounce.timingFunctions = [
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeInEaseOut)
            ]
            bounce.duration = 0.3
            layer.add(bounce, forKey: "spaceSwitchEdgeBounce")
        }
    }

    override func containsTabDragBoundary(at screenLocation: CGPoint) -> Bool {
        if tabStripView?.containsScreenLocation(screenLocation) == true {
            return true
        }
        return mainSplitViewController.containsSidebarTabDragBoundary(at: screenLocation)
    }

    // =========================================================================
    // DevTools embedding
    // =========================================================================

    override func handleDevToolsDidAttach(tabId: Int, devToolsView: NSView) {
        if let (tab, host) = pageOverlayDevToolsTarget(tabId: tabId) {
            PageOverlayDevToolsDock.attach(devToolsView, to: tab, in: host)
            return
        }
        mainSplitViewController.webContentContainerViewController
            .handleDevToolsDidAttach(tabId: tabId, devToolsView: devToolsView)
    }

    override func handleDevToolsDidDetach(tabId: Int) {
        if let (tab, host) = pageOverlayDevToolsTarget(tabId: tabId) {
            PageOverlayDevToolsDock.detach(tab, in: host)
            return
        }
        mainSplitViewController.webContentContainerViewController
            .handleDevToolsDidDetach(tabId: tabId)
    }

    override func handleUpdateInspectedPageBounds(tabId: Int, bounds: CGRect, hide: Bool) {
        if let (tab, host) = pageOverlayDevToolsTarget(tabId: tabId) {
            PageOverlayDevToolsDock.updateInspectedPageBounds(bounds, hide: hide,
                                                              for: tab, in: host)
            return
        }
        mainSplitViewController.webContentContainerViewController
            .handleUpdateInspectedPageBounds(tabId: tabId, bounds: bounds, hide: hide)
    }

    /// Peek and Reader overlay tabs have no WebContentViewController; their
    /// docked DevTools lives in the overlay panel hosting them. `host` is nil
    /// while that panel isn't showing the tab.
    private func pageOverlayDevToolsTarget(tabId: Int) -> (tab: Tab, host: NSView?)? {
        if let tab = browserState.peekState.peekTab(withId: tabId) {
            return (tab, peekPanelController?.devToolsHost(for: tab))
        }
        if let tab = browserState.readerOverlayState.readerTab(withId: tabId) {
            return (tab, readerPanelControllers.values.lazy
                        .compactMap { $0.devToolsHost(for: tab) }.first)
        }
        return nil
    }

}


extension NSView {
    func containsScreenLocation(_ screenLocation: CGPoint) -> Bool {
        guard let window else { return false }
        let pointInWindow = window.convertPoint(fromScreen: NSPoint(x: screenLocation.x, y: screenLocation.y))
        let pointInView = convert(pointInWindow, from: nil)
        return bounds.contains(pointInView)
    }
}
