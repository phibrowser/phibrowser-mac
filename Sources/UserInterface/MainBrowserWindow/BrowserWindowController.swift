// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit

/// The window controller of one Chromium Browser: its identity, its
/// `BrowserState`, the omnibox it can open, and, for a Browser shown in its
/// own NSWindow (Kiosk, a shadow window, a standalone Incognito window), that
/// window's setup (`adoptOwnWindow(content:afterContent:)`).
///
/// A Space's Browser is a `SpaceSessionWindowController`. The queries about
/// window membership (`slot`, `isHosted`, `isPresented`, `isDormant`) answer
/// for a Browser in its own window here and are overridden there.
class BrowserWindowController: NSWindowController {
    static let defaultWindowSize = NSSize(width: 1280, height: 860)

    let account: Account
    let browserType: ChromiumBrowserType
    let profileId: String
    let spaceId: String
    private(set) var windowId = 0
    @Published private(set) var browserState: BrowserState
    lazy var cancellables = Set<AnyCancellable>()

    /// The window-group this controller belongs to: a Space's Browser in a
    /// shell. Set by the caller right after construction. Weak so the
    /// controller doesn't pin a slot the manager has already dropped from its
    /// registry. nil for a Browser in its own window.
    weak var slot: SpaceWindowSlot?

    /// Shows in a slot's shell rather than in its own window.
    var isHosted: Bool { false }
    /// Hosted mode: the Browser's own window, hidden behind the shell.
    var hostedChromiumWindow: NSWindow? { nil }
    /// Built ahead of its Browser, which has not arrived yet.
    var isDormant: Bool { false }
    /// Shown in its slot's shell right now.
    var isPresented: Bool { false }
    /// True when the user sees this controller's content through `window`.
    /// Gates every window-level side effect (panels, traffic lights,
    /// overlays) that a background session of a shared shell must not
    /// perform.
    var isPresentedOrLegacy: Bool { true }
    /// The window whose close ends this controller's life.
    var lifecycleWindow: NSWindow? { window }

    var omniBoxContainerViewController: OmniBoxContainerViewController?
    /// Omnibox "New tab behavior": the window entered placeholder mode while
    /// not on screen (a Space spawned empty, a new window before its reveal),
    /// so the omnibox it owes opens once the session is presented. See
    /// `openOmniBoxForEmptyWindowIfConfigured`.
    var omniBoxOwedForEmptyWindow = false
    var centeredOmniBoxHorizontalInset: CGFloat { 0 }

    /// Draws above the floating sidebar the omnibox can open from and
    /// overlap (`WebContentContainerViewController.LayerZIndex.windowOverlay`).
    lazy var omnibackgroundView: EventBlockBgView = {
        let view = EventBlockBgView()
        view.layer?.zPosition = WebContentContainerViewController.LayerZIndex.windowOverlay
        return view
    }()

    private var multiSelectionEscapeMonitor: Any?

    required init?(coder: NSCoder) {
        fatalError("not support")
    }

    init(window: NSWindow,
         windowId: Int,
         browserType: ChromiumBrowserType,
         profileId: String,
         spaceId: String,
         account: Account,
         browserState: BrowserState) {
        self.windowId = windowId
        self.account = account
        self.browserType = browserType
        self.profileId = profileId
        self.spaceId = spaceId
        self.browserState = browserState
        // Adopt the Space's persisted theme BEFORE any view reads the theme
        // context: the register-time apply runs after the view hierarchy is
        // built, and its corrective update is deferred behind a busy main
        // queue during session restore — the restored window's first paint
        // would show the default theme and repaint later. No-op for Spaces
        // without persisted customization (shared mirroring stays as
        // configured) and for incognito windows, whose fixed incognito theme
        // must survive the real Space id they are created with.
        SpaceManager.shared.seedPersistedTheme(into: browserState, spaceId: spaceId)
        super.init(window: window)
        browserState.windowController = self
    }

    /// A shadow window: an agent task's Browser, never on screen, that only
    /// has to render its pages.
    convenience init(shadowWindow window: NSWindow,
                     windowId: Int,
                     profileId: String,
                     spaceId: String,
                     account: Account) {
        let state = BrowserState(windowId: windowId, localStore: account.localStorage,
                                 profileId: profileId, spaceId: spaceId)
        self.init(window: window, windowId: windowId, browserType: .shadow,
                  profileId: profileId, spaceId: spaceId, account: account, browserState: state)
        adoptOwnWindow(content: FocusedTabContentViewController(state: state))
    }

    deinit {
        removeMultiSelectionEscapeMonitor()
    }

    override var windowNibName: NSNib.Name? { "" }

    /// The controller ends the window's responder chain. A key that no native
    /// responder handles (a letter typed with the sidebar list focused) lands
    /// here, and AppKit's default beeps. Chromium's `BridgedContentView`
    /// swallowed such keys before hosted mode; drop them the same way.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { return }
        super.noResponder(for: eventSelector)
    }

    // MARK: - A Browser in its own window

    /// Takes over the Browser's own NSWindow with `content`: the window's
    /// look, its theme, its fullscreen and close notifications, then the
    /// registration every live Browser window needs. `afterContent` runs
    /// once `content` is the window's content view controller.
    func adoptOwnWindow(content: NSViewController, afterContent: () -> Void = {}) {
        guard let window else { return }
        claimMouseDownForWebContents()
        observePlaceholderModeForOmniBox()

        window.contentView?.removeFromSuperview()

        window.backgroundColor = NSColor.windowBackgroundColor
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        // See `ShellWindowCoordinator.init`: keeps sidebar rows from each
        // forcing an extra layout to rebuild the key view loop.
        window.autorecalculatesKeyViewLoop = true
        window.animationBehavior = .none
        // Do NOT let AppKit secure-state restoration bring these windows back in
        // fullscreen. On a slot that owned several Space windows in one
        // fullscreen Space at quit, AppKit re-applies the persisted `.fullScreen`
        // styleMask per window on cold launch; combined with Chromium's own
        // session restore recreating the windows, that leaves an orphaned, empty
        // fullscreen Space (the blank desktop in Mission Control). Chromium owns
        // session restore (tabs/content) and `SpaceWindowSlot` owns frame/Space
        // continuity, so AppKit window restoration is redundant here — turning it
        // off makes restored windows come back as normal windows.
        window.isRestorable = false
        // No frame autosave name. Chromium owns window placement (CreateParams
        // override bounds / WindowSizer / saved-placement prefs /
        // --window-size/--window-position), and a shared autosave slot would
        // clobber that for every windows.create window. Preserve the frame
        // Chromium set across the content swap below.
        let frameToRestore = window.frame
        applyThemeAppearance(to: window)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(ownWindowWillEnterFullScreen(_:)),
                           name: NSWindow.willEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(ownWindowWillExitFullScreen(_:)),
                           name: NSWindow.willExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(ownWindowDidChangeFullScreen(_:)),
                           name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(ownWindowDidChangeFullScreen(_:)),
                           name: NSWindow.didExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(browserWindowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(ownWindowDidDeminiaturize(_:)),
                           name: NSWindow.didDeminiaturizeNotification, object: window)
        browserState.themeContext.themeAppearancePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                guard let self, let window = self.window else { return }
                self.applyThemeAppearance(to: window)
            }
            .store(in: &cancellables)
        WindowThemeMessageRouter.shared.observeWindow(browserState)
        NotificationCenter.default.publisher(for: .appearanceDidChange, object: ThemeManager.shared)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let window = self.window else { return }
                guard self.browserState.themeContext.hasFixedWindowAppearance else { return }
                self.applyThemeAppearance(to: window)
            }
            .store(in: &cancellables)

        contentViewController = content
        afterContent()
        applyThemeAppearance(to: window)
        window.setFrame(frameToRestore, display: true)

        installMultiSelectionEscapeMonitor()
        BrowserWindowControllersManager.shared.retainWindowControllerUntilWindowClosed(self)
        NotificationCenter.default.post(name: .mainBrowserWindowCreated, object: window)
    }

    /// Clicks on the page go to the page first. The bridge mirrors the flag
    /// onto the window that contains the page: in hosted mode the shell must
    /// already be bound.
    func claimMouseDownForWebContents() {
        ChromiumLauncher.sharedInstance().bridge?
            .setWebContentsOwnsMouseDown(true, windowId: Int64(windowId))
    }

    @objc private func ownWindowWillEnterFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        browserState.toggleFullScreenMode(true)
    }

    @objc private func ownWindowWillExitFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        browserState.toggleFullScreenMode(false)
    }

    @objc private func ownWindowDidChangeFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        // The titlebar has moved into the full-screen bar, or back.
        refreshTrafficLightVisibility()
    }

    /// Minimizing a window whose content was never set up leaves it blank.
    @objc private func ownWindowDidDeminiaturize(_ notification: Notification) {
        windowDidDeminiaturize()
    }

    /// Restores the window's content after it was minimized.
    func windowDidDeminiaturize() {}

    /// The window that ends this controller closes.
    @objc func browserWindowWillClose(_ notification: Notification) {
        browserState.omniboxNativeSearchAdapter?.close(reason: "window_closed")
        tearDownForWindowClose()
        // Defensive teardown for placeholder mode. In practice Chromium's
        // Browser::~Browser → HidePlaceholder fires first and clears state,
        // making this a no-op; kept as a backstop in case the destruction
        // order ever shifts.
        browserState.exitPlaceholderMode()
    }

    /// Closes what the window's content opened over it.
    func tearDownForWindowClose() {}

    /// Places the window's buttons for its content.
    func refreshTrafficLightVisibility() {}

    /// Applies the window's theme appearance without dragging the content view
    /// hierarchy into existence.
    ///
    /// Reading `.view` on a not-yet-loaded `NSViewController` forces
    /// `loadView`/`viewDidLoad`. Without the `isViewLoaded` guards, the first
    /// call from `adoptOwnWindow` pulled the whole content tree into window
    /// initialization purely to assign an appearance — and in the default
    /// "follow the system" case the value being assigned is `nil`.
    ///
    /// Because of those guards, an appearance change that arrives while the
    /// views are unloaded is **dropped, not queued**. Any code that defers
    /// building the hierarchy must therefore re-run a full
    /// `applyThemeAppearance(to:)` once it materializes the views, or the
    /// window shows up wearing the theme it had when it was deferred.
    func applyThemeAppearance(to window: NSWindow) {
        let appearance = browserState.themeContext.windowAppearance
        window.appearance = appearance
        window.contentView?.appearance = appearance
        if let contentViewController, contentViewController.isViewLoaded {
            contentViewController.view.appearance = appearance
        }
        applyThemeAppearanceToContent(appearance)
    }

    /// Content of this Browser that lives outside the window's content view
    /// controller.
    func applyThemeAppearanceToContent(_ appearance: NSAppearance?) {}

    func restoreAndShowWindow() {
        guard let window = self.window else { return }
        window.level = .normal
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            let chrome = window.frameRect(forContentRect: .zero).size
            window.setContentSize(
                ShellWindowCoordinator.fittedDefaultSize(in: visible, chrome: chrome))
        } else {
            window.setContentSize(Self.defaultWindowSize)
        }
        window.alphaValue = 1.0
        window.setIsVisible(true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppLogInfo("🪟 [WindowController] Window restored and displayed - windowId: \(windowId)")
    }

    /// Closes the window whose close ends this controller. Callers that retire
    /// a Space's window must use this rather than `window?.close()`, which in
    /// hosted mode would close the whole shell.
    func closeChromiumWindow() {
        browserState.omniboxNativeSearchAdapter?.close(reason: "window_closed")
        lifecycleWindow?.close()
    }

    // MARK: - Hooks a Browser's content answers

    func handleTabReadyToDisplay(tabId: Int) {}

    func handleDevToolsDidAttach(tabId: Int, devToolsView: NSView) {}

    func handleDevToolsDidDetach(tabId: Int) {}

    func handleUpdateInspectedPageBounds(tabId: Int, bounds: CGRect, hide: Bool) {}

    var tabStripView: TabStrip? { nil }

    func containsTabDragBoundary(at screenLocation: CGPoint) -> Bool { false }

    /// A page in this Browser entered or left content fullscreen.
    func handleTabContentFullscreen(isFullscreen: Bool) {}

    /// Runs a bridge call that needs the Browser: now, unless it has not
    /// arrived yet.
    func performWithBrowser(_ call: @escaping () -> Void) {
        call()
    }

    // MARK: - Omnibox

    /// The view the omnibox mounts over.
    var omniBoxHostView: NSView? { contentViewController?.view }

    /// The address bar in the page header, where the page's popovers drop
    /// from.
    var addressBarAnchorView: NSView? { nil }

    /// Hides what the omnibox replaces when it opens.
    func hideOverlaysForOmniBox() {}

    /// Placeholder mode under the Omnibox "New tab behavior" means the window
    /// has nothing in it on purpose — no tab was auto-created — so the omnibox
    /// opens over it. Every setup path installs this once; `cancellables`
    /// dies with the controller.
    func observePlaceholderModeForOmniBox() {
        browserState.$isInPlaceholderMode
            .removeDuplicates()
            .sink { [weak self] inPlaceholderMode in
                guard let self else { return }
                if inPlaceholderMode {
                    // `@Published` emits from willSet: the property still reads
                    // false inside this sink, so act once the write has landed.
                    DispatchQueue.main.async { [weak self] in
                        self?.openOmniBoxForEmptyWindowIfConfigured()
                    }
                } else {
                    self.omniBoxOwedForEmptyWindow = false
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Keys

    func installMultiSelectionEscapeMonitor() {
        guard multiSelectionEscapeMonitor == nil else { return }
        multiSelectionEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, let window = self.window, self.isPresentedOrLegacy else { return event }
            return Self.handleMultiSelectionEscape(
                event,
                in: window,
                browserState: self.browserState
            )
        }
    }

    func removeMultiSelectionEscapeMonitor() {
        guard let multiSelectionEscapeMonitor else { return }
        NSEvent.removeMonitor(multiSelectionEscapeMonitor)
        self.multiSelectionEscapeMonitor = nil
    }

    @MainActor
    static func handleMultiSelectionEscape(
        _ event: NSEvent,
        in window: NSWindow,
        browserState: BrowserState
    ) -> NSEvent? {
        if event.type == .keyDown,
           event.window === window,
           BrowserWindowControllersManager.shared
            .isGuestTransitionInteractionBlocked {
            let modifiers = event.modifierFlags.intersection([
                .command,
                .option,
                .shift,
                .control,
            ])
            if modifiers == [.command],
               event.charactersIgnoringModifiers?.lowercased() == "q" {
                return event
            }
            return nil
        }

        guard event.type == .keyDown,
              event.keyCode == 53,
              event.window === window,
              browserState.multiSelection.isActive else {
            return event
        }
        browserState.clearMultiSelection()
        return nil
    }
}

extension BrowserWindowController {
    /// Omnibox "New tab behavior": a window with nothing in it gets no
    /// auto-created tab — Chromium puts it in placeholder mode instead, whether
    /// the last tab just closed, a Space was opened empty, or ⌘N opened a new
    /// window — and this opens the omnibox over the placeholder, as ⌘T would.
    /// Under New Tab Page nothing happens here: those windows get a tab.
    /// A window not yet on screen (a spawn before its reveal) owes the open
    /// until `completePresentationInShell` or the first key-window pass.
    func openOmniBoxForEmptyWindowIfConfigured() {
        guard browserState.isInPlaceholderMode,
              !PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue(),
              !MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentOwned(browserState.spaceId) }) else {
            omniBoxOwedForEmptyWindow = false
            return
        }
        guard isPresentedOrLegacy, window?.isVisible == true else {
            omniBoxOwedForEmptyWindow = true
            return
        }
        omniBoxOwedForEmptyWindow = false
        // One turn later: placeholder entry is delivered inside Chromium's
        // strip mutation (or the spawn's synchronous bridge call), and the
        // omnibox must not mount mid-callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.browserState.isInPlaceholderMode, self.isPresentedOrLegacy,
                  self.omniBoxContainerViewController?.hasShown != true else { return }
            self.toggleOmniBox(fromAddressBar: false)
        }
    }

    @IBAction func selectTabWithIndex(_ index: Int) {
        browserState.selectTabWithIndex(index)
    }
    
    @objc func toggleOmniBox(fromAddressBar: Bool, addressView: NSView? = nil) {
        guard (browserState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
        hideOverlaysForOmniBox()

        if omniBoxContainerViewController?.hasShown ?? false == false {
            if omniBoxContainerViewController == nil {
                omniBoxContainerViewController = OmniBoxContainerViewController(
                    browserState: browserState,
                    superView: omnibackgroundView,
                    centeredHorizontalInset: centeredOmniBoxHorizontalInset
                )
            }
            omniBoxContainerViewController?.omniBoxController?.beginOpenTrace(
                trigger: fromAddressBar ? "address-bar" : "omnibox",
                addressViewPresent: addressView != nil
            )
            
            // The omnibox lives in the window's own tree, like tab search and
            // the Peek and Reader overlays it can open above. Its backdrop
            // owns nothing but the box: a click anywhere else lands on the
            // real control and dismisses the omnibox at the same time.
            omnibackgroundView.clickThroughOutside = { [weak self] in
                self?.omniBoxContainerViewController?.omniBoxController?.view
            }
            omnibackgroundView.clickedThroughOutside = { [weak self] in
                // One turn later: the click is mid-dispatch to the view
                // beneath, and the overlay must not leave the hierarchy
                // under it.
                DispatchQueue.main.async {
                    guard let container = self?.omniBoxContainerViewController,
                          container.hasShown else { return }
                    container.hideOmniBox()
                }
            }
            guard let hostView = omniBoxHostView else {
                AppLogWarn("[Omnibox] cannot present without a host for window \(windowId)")
                return
            }
            // Resolve the shell and address-bar geometry before mounting
            // the overlay or asking its text field to become first responder.
            hostView.layoutSubtreeIfNeeded()
            omnibackgroundView.frame = hostView.bounds
            hostView.addSubview(omnibackgroundView)
            omnibackgroundView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }

            // Add omniBox container to background view
            if let containerView = omniBoxContainerViewController?.view {
                containerView.frame = omnibackgroundView.bounds
                omnibackgroundView.addSubview(containerView)
                containerView.snp.remakeConstraints { make in
                    make.edges.equalToSuperview()
                }
            }
            hostView.layoutSubtreeIfNeeded()
            if fromAddressBar {
                if browserState.groupOverviewState != nil {
                    omniBoxContainerViewController?.omniBoxController?
                        .updateStatusForGroupOverview()
                } else if let tab = browserState.pageCommandTarget {
                    // The page in front of the user — the peek when one is
                    // up, else the focused tab: Cmd+L shows, selects and
                    // copies its URL, and a submission navigates it.
                    omniBoxContainerViewController?.omniBoxController?.updateStatus(
                        with: tab,
                        suppressAutomaticSearch: true
                    )
                }
            }
            omniBoxContainerViewController?.showOmniBox(fromAddressBar: fromAddressBar, addressView: addressView)
        } else if omniBoxContainerViewController?.omniBoxController?.openningFromCurrenTab == false,
                  fromAddressBar,
                  addressView == nil {
            // `Cmd+L` while already open should refill the current tab state.
            omniBoxContainerViewController?.omniBoxController?.beginOpenTrace(
                trigger: "address-bar-refill",
                addressViewPresent: false
            )
            if browserState.groupOverviewState != nil {
                omniBoxContainerViewController?.omniBoxController?
                    .updateStatusForGroupOverview()
                omniBoxContainerViewController?.omniBoxController?.requestAtonce(source: .manualRefresh)
            } else if let tab = browserState.pageCommandTarget {
                omniBoxContainerViewController?.omniBoxController?.updateStatus(
                    with: tab,
                    suppressAutomaticSearch: true
                )
                omniBoxContainerViewController?.omniBoxController?.requestAtonce(source: .manualRefresh)
            }
        } else {
            // Already showing, just hide it
            omniBoxContainerViewController?.hideOmniBox(fromAddressBar: fromAddressBar)
        }
    }

    @IBAction func reload(_ sender: Any) {
        browserState.pageCommandTarget?.reload()
    }
    
    /// will be called by PhiApplication.sendEvent
    @IBAction func goBack(_ sender: Any?) {
        guard !AgentAnimationManager.shared.isActive(for: browserState.focusingTab?.guid ?? 0) else {
            return
        }
        if browserState.closePeekForBackForwardNavigation() { return }
        if browserState.closeReaderOverlayForBackForwardNavigation() { return }
        browserState.focusingTab?.goBack()
    }

    @IBAction func goForward(_ sender: Any?) {
        guard !AgentAnimationManager.shared.isActive(for: browserState.focusingTab?.guid ?? 0) else {
            return
        }
        if browserState.closePeekForBackForwardNavigation() { return }
        if browserState.closeReaderOverlayForBackForwardNavigation() { return }
        browserState.focusingTab?.goForward()
    }

    @IBAction func sharePage(_ sender: Any?) {
        guard let url = PageSharingPresenter.shareableURL(for: browserState.pageCommandTarget),
              let contentView = window?.contentView else {
            return
        }
        // The header's address bar anchor only exists in layouts that show
        // navigation at the top. The performance layout has no header, and
        // an anchor left over from a previous layout is off-window — the
        // picker would silently not appear — so drop down from the top of
        // the content view there instead.
        let headerAnchor = addressBarAnchorView
        let headerAnchorUsable = PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
            && headerAnchor?.window === window
        if headerAnchorUsable, let headerAnchor {
            PageSharingPresenter.share(url: url, anchorView: headerAnchor)
        } else {
            // A 1×1 rect just inside the top edge: a rect outside the view's
            // bounds is not a valid popover anchor.
            let topCenter = NSRect(x: contentView.bounds.midX - 0.5, y: contentView.bounds.maxY - 1, width: 1, height: 1)
            PageSharingPresenter.share(url: url, anchorView: contentView, relativeTo: topCenter)
        }
    }

    @IBAction func toggleBookmark(_ sender: Any?) {
        let state = browserState

        guard state.isIncognito == false else { return }

        // The peek in front of the focused tab when one is up — the page the
        // user is looking at, not the opener behind the panel.
        guard let tab = state.pageCommandTarget,
              let url = tab.url, !url.isEmpty else { return }

        // When the focused tab is a pane of a split, bookmark the whole split
        // (matching the right-click "Add Split to Bookmark"), keyed off the
        // split's first pane so the toggle round-trips with `openBookmark`.
        //
        // Saving never blocks the page: the result is a non-modal toast whose
        // Edit button opens the editor on demand. A repeat press finds the
        // existing bookmark, so it never creates a duplicate.
        if let group = state.splitGroup(forTabId: tab.guid),
           let primaryTab = state.tabs.first(where: { $0.guid == group.firstTabId }),
           let primaryURL = primaryTab.url, !primaryURL.isEmpty {
            let alreadyBookmarked = state.bookmarkManager.findSplitBookmark(byPrimaryURL: primaryURL) != nil
            guard alreadyBookmarked || state.addSplitBookmarkFromTab(tab, bindLiveSplit: false) else { return }
            showBookmarkSavedToast(alreadyBookmarked: alreadyBookmarked) { manager in
                manager.findSplitBookmark(byPrimaryURL: primaryURL)
            }
            return
        }

        let alreadyBookmarked = state.bookmarkManager.findBookmark(byURL: url) != nil
        if !alreadyBookmarked {
            state.bookmarkManager.addBookmark(title: tab.title,
                                              url: url,
                                              faviconData: tab.liveFaviconData ?? tab.cachedFaviconData)
        }
        showBookmarkSavedToast(alreadyBookmarked: alreadyBookmarked) { manager in
            manager.findBookmark(byURL: url)
        }
    }

    /// Resolves the bookmark when Edit is clicked rather than up front: a new
    /// bookmark reaches the tree asynchronously, and it may be gone by then.
    private func showBookmarkSavedToast(alreadyBookmarked: Bool,
                                        resolveBookmark: @escaping (BookmarkManager) -> Bookmark?) {
        OverlayToastCenter.shared.showBookmarkSavedConfirmation(
            alreadyBookmarked: alreadyBookmarked,
            in: browserState
        ) { [weak self] in
            guard let self,
                  let bookmark = resolveBookmark(self.browserState.bookmarkManager) else { return }
            self.presentBookmarkEditor(for: bookmark)
        }
    }

    private func presentBookmarkEditor(for bookmark: Bookmark) {
        let state = browserState
        let bookmarkGuid = bookmark.guid
        let originalParentGuid = bookmark.parent?.guid
        // Pass the existing secondary URL and title into the editor so a split
        // bookmark shows the Left/Right name + URL fields and preserves the
        // values when those rows are left untouched.
        let initialSecondaryUrl = bookmark.secondaryUrl
        let initialSecondaryTitle = bookmark.secondaryTitle

        EditPinnedTabPresenter.presentModal(
            mode: .editOrMoveBookmark,
            title: bookmark.title,
            urlString: bookmark.url ?? "",
            secondaryUrlString: initialSecondaryUrl,
            secondaryTitleString: initialSecondaryTitle,
            extraPanes: bookmark.splitExtraPanes,
            modelContainer: state.localStore.container,
            profileId: state.profileId,
            spaceId: state.spaceId,
            initialFolderGuid: originalParentGuid,
            from: window,
            onRemove: {
                state.bookmarkManager.removeBookmark(bookmark)
            },
            onCreateFolder: { folderName in
                let guid = UUID().uuidString
                state.localStore.createDirectory(
                    title: folderName, profileId: state.profileId,
                    parentId: nil, guid: guid, spaceId: state.spaceId
                )
                return guid
            },
            onSave: { result in
                // Use double-optional for the split fields: `.none` leaves them
                // alone (non-split bookmark untouched), `.some(value)` writes —
                // including `.some("")` to clear.
                let secondaryUrlUpdate: String?? = (initialSecondaryUrl == nil) ? nil : .some(result.secondaryUrl ?? "")
                let secondaryTitleUpdate: String?? = (initialSecondaryUrl == nil) ? nil : .some(result.secondaryTitle ?? "")
                state.undoGesture(BookmarkEditUndoCommand.editActionName) {
                    state.bookmarkManager.updateBookmark(
                        guid: bookmarkGuid,
                        title: result.title,
                        url: result.url,
                        secondaryUrl: secondaryUrlUpdate,
                        secondaryTitle: secondaryTitleUpdate,
                        splitExtraPanes: result.extraPanes
                    )
                    if let newParentGuid = result.parentFolderGuid,
                       newParentGuid != originalParentGuid {
                        if let targetFolder = state.bookmarkManager.bookmark(withGuid: newParentGuid) {
                            state.bookmarkManager.moveBookmark(bookmark, to: targetFolder)
                        } else {
                            state.localStore.moveBookmark(
                                bookmarkGuid, profileId: state.profileId,
                                to: newParentGuid, newIndex: Int.max
                            )
                        }
                    }
                }
            }
        )
    }

    @discardableResult
    func showFeedbackWindow(
        crashContextTab: Tab? = nil,
        previousSessionCrash: PreviousSessionCrashContext? = nil
    ) -> Bool {
        let identifier = NSUserInterfaceItemIdentifier("Phi Feedback Window")
        // Check if about window already exists
        if let existingWindow = NSApp.windows.first(where: { $0.identifier == identifier }) {
            // The feedback window is app-global; rebind it to the window now
            // reopening it so the report's window-scoped context (Chromium system
            // logs, focusingTab fallback) follows the current window, then refresh
            // the crash context (else it keeps the previously-shown tab's url/title).
            if let fvc = existingWindow.contentViewController as? FeedbackViewController {
                if let previousSessionCrash {
                    guard !existingWindow.isVisible, !existingWindow.isMiniaturized,
                          fvc.setPreviousSessionCrash(previousSessionCrash) else { return false }
                }
                fvc.rebindHost(self)
                fvc.setCrashContextTab(crashContextTab)
            }
            existingWindow.makeKeyAndOrderFront(nil)
            return true
        }

        let vc = FeedbackViewController(host: self)
        if let previousSessionCrash {
            vc.setPreviousSessionCrash(previousSessionCrash)
        }
        vc.setCrashContextTab(crashContextTab)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = identifier
        window.center()
        window.isReleasedWhenClosed = false
        window.title = NSLocalizedString("app.feedback.windowTitle", value: "Send Feedback to Phi", comment: "Feedback window - Window title for feedback submission")
        window.contentViewController = vc
        window.delegate = vc
        window.makeKeyAndOrderFront(nil)
        return true
    }
    
    /// The import window is a singleton and is not released when it closes, so
    /// this identifier is how its re-invocation path finds it again.
    static let importWindowIdentifier =
        NSUserInterfaceItemIdentifier("Phi Import Data Window")

    /// The import window is on screen, or an import it started is still going
    /// with the window closed. Read by `BrowserDataActivity`, which greys the
    /// Migration menu item out for as long as it is true. A miniaturised
    /// window reports itself invisible but is still the user's open window, so
    /// neither test answers this on its own.
    @MainActor
    static var importIsInFlight: Bool {
        guard let window = NSApp.windows.first(where: {
            $0.identifier == importWindowIdentifier
        }) else { return false }
        return window.isVisible || window.isMiniaturized
            || (window.contentViewController
                as? ImportFromOtherBrowserViewController)?.isImporting == true
    }

    /// Stable key for associating the long-lived import view controller with its
    /// window, so a re-invocation can retarget it (see `objc_setAssociatedObject`).
    private static var importVCAssociationKey: UInt8 = 0

    /// Shown when "Import from Another Browser..." is invoked from an
    /// off-the-record window: import writes into a Space's profile, which
    /// neither a standalone incognito window nor the Incognito Space has.
    func presentImportUnavailableInIncognitoAlert() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("app.importBrowserData.unavailableInIncognito.title", value: "Can't Import Browser Data",
            comment: "Import browser data - Alert title when import is invoked from an incognito window or the Incognito Space"
        )
        alert.informativeText = NSLocalizedString("app.importBrowserData.unavailableInIncognito.message", value: "Browser data can't be imported into Incognito. Switch to a regular Space or window, then try again.",
            comment: "Import browser data - Alert body explaining import is unavailable off-the-record"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("app.importBrowserData.unavailableInIncognito.dismissButton", value: "OK", comment: "Import browser data - Unavailable-in-Incognito alert dismiss button"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    func showImportDataWindow() {
        let identifier = Self.importWindowIdentifier
        BrowserImportAnalytics().captureMenuPresentation()
        // The import window is a singleton. Re-invoking import from another Space
        // retargets the existing window to the current context — unless an import
        // is already running, in which case it is only brought forward so the
        // in-flight import keeps its destination — rather than opening a second
        // window, which would let two imports race over shared bookmark staging.
        if let existingWindow = NSApp.windows.first(where: { $0.identifier == identifier }) {
            if let vc = objc_getAssociatedObject(existingWindow, &BrowserWindowController.importVCAssociationKey) as? ImportFromOtherBrowserViewController {
                // Reopening a CLOSED singleton reuses the same VC; clear the previous
                // import's stale selection/status so it starts fresh. A MINIATURIZED
                // window also reports isVisible == false but is a restore, not a reopen,
                // so preserve its in-progress work and just deminiaturize it below.
                // (resetForReuse also no-ops internally while an import is in flight.)
                if !existingWindow.isVisible && !existingWindow.isMiniaturized {
                    vc.resetForReuse()
                }
                vc.rebindTarget(
                    profileId: browserState.profileId,
                    spaceId: browserState.spaceId,
                    windowId: browserState.windowId
                )
            }
            if existingWindow.isMiniaturized {
                existingWindow.deminiaturize(nil)
            }
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }
        
        let vc = ImportFromOtherBrowserViewController(
            displayMode: .normal,
            targetProfileId: browserState.profileId,
            targetSpaceId: browserState.spaceId,
            targetWindowId: browserState.windowId
        )
        vc.onCompletion = { [weak vc] in
            vc?.view.window?.close()
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 760),
            styleMask: [.titled,.closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = identifier
        window.center()
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentViewController = vc
        window.makeKeyAndOrderFront(nil)

        // Keep vc alive and discoverable for the window's lifetime: the singleton
        // re-invocation path looks it up via this associated object to rebindTarget.
        objc_setAssociatedObject(window, &BrowserWindowController.importVCAssociationKey, vc, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

/// A Browser's focused tab, and nothing else: the content of a window that
/// only has to render its pages.
final class FocusedTabContentViewController: NSViewController {
    private let state: BrowserState
    private var cancellable: AnyCancellable?

    init(state: BrowserState) {
        self.state = state
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        mountFocusedTab()
        cancellable = state.$focusingTab
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.mountFocusedTab() }
    }

    private func mountFocusedTab() {
        let focusedView = state.focusingTab?.webContentView
        for subview in view.subviews where subview !== focusedView {
            subview.removeFromSuperview()
        }
        guard let focusedView else { return }
        if focusedView.superview !== view {
            focusedView.removeFromSuperview()
            view.addSubview(focusedView)
        }
        focusedView.isHidden = false
        focusedView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
        }
    }
}

extension NSNotification.Name {
    static let mainBrowserWindowCreated = NSNotification.Name("MainBrowserWindowCreated")
}
