// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine

/// Embedded AI Chat controller hosted inside `WebContentViewController`.
class EmbeddedChatViewController: NSViewController {
    private lazy var contentView = NSView()
    private lazy var loginRequiredOverlayView = LoginRequiredOverlayView()
    private lazy var cancellables = Set<AnyCancellable>()
    /// Cancellables scoped to `associatedTab` — re-bound whenever the
    /// associated tab changes so observers always track the current tab.
    private var tabCancellables = Set<AnyCancellable>()
    private weak var browserState: BrowserState?
    private var isSetup = false

    /// The associated Tab for this embedded chat
    private(set) weak var associatedTab: Tab?

    /// The current AI Chat Tab being displayed
    private(set) weak var currentAIChatTab: Tab?

    /// The identifier for the associated tab (used for AI Chat tab lookup)
    private var tabIdentifier: String?

    /// See `WebContentViewController.hasContentSurface`.
    var hasContentSurface = false {
        didSet {
            guard hasContentSurface != oldValue, isViewLoaded else { return }
            applyFill()
        }
    }

    private func applyFill() {
        contentView.setFill(NSColor.clear <> NSColor.clear, overContentSurface: hasContentSurface)
    }

    init(with browserState: BrowserState, tab: Tab? = nil) {
        self.browserState = browserState
        self.associatedTab = tab
        super.init(nibName: nil, bundle: nil)
        _ = self.view
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        self.view = NSView()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(contentView)
        contentView.wantsLayer = true
        contentView.layer?.cornerCurve = .continuous
        contentView.layer?.cornerRadius = LiquidGlassCompatible.webContentInnerComponentsCornerRadius
        applyFill()

        contentView.layer?.borderWidth = 0
        
        contentView.snp.makeConstraints { make in
            make.top.bottom.trailing.equalToSuperview().inset(WebContentConstant.contentEdgeSpacing)
            make.leading.equalToSuperview()
        }

        NotificationCenter.default.publisher(for: .browserAccessStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateLoginRequiredPresentation()
                if self.canLoadAIChat {
                    let wasAlreadySetup = self.isSetup
                    self.setupIfNeeded()
                    if wasAlreadySetup,
                       let state = self.browserState,
                       let tab = self.associatedTab {
                        self.tabIdentifier = state.chatIdentifier(for: tab)
                        self.bindAssociatedTabObservers(tab)
                        self.loadAIChatForCurrentTab()
                    }
                }
            }
            .store(in: &cancellables)
        updateLoginRequiredPresentation()
    }
    
    override func viewWillAppear() {
        super.viewWillAppear()
        setupIfNeeded()
    }
    
    override func viewDidAppear() {
        super.viewDidAppear()
        updateLoginRequiredPresentation()
        reattachAIChatViewIfNeeded()
    }
    
    // MARK: - Focus Management

    /// Same gate as `WebContentViewController.ownsWindowFocus`: only the
    /// session the shell presents may move the window's first responder.
    private var ownsWindowFocus: Bool {
        browserState?.windowController?.isPresentedOrLegacy ?? true
    }

    #if ATHENA_CANARY_TRIAL
    /// Only transfer the keyboard from the requesting page to its existing
    /// panel. A late menu request must not activate a different tab or window.
    @MainActor
    static func focusSelection(_ context: ExtensionMessageContext) {
        struct Request: Decodable {
            let tabId: Int
            let session: UUID
        }
        guard context.senderId == SidecarAIOutputStateStore.extensionId,
              let request = try? JSONDecoder().decode(Request.self, from: Data(context.payload.utf8)) else { return }
        focusVisibleSidebar(tabId: request.tabId, session: request.session)
    }

    @MainActor
    static func focusVisibleSidebar(tabId: Int, session: UUID, shortcutPanel: Int? = nil) {
        guard ApplicationState.shared.ownsTrialSidebarSession(session),
              PhiPreferences.AISettings.phiAIEnabled.loadValue(),
              PhiPreferences.AthenaSettings.athenaActive,
              let controller = BrowserWindowControllersManager.shared.activeWindowController,
              controller.isPresentedOrLegacy,
              let window = controller.window, window.isKeyWindow else { return }

        let state = controller.browserState
        guard !state.isInPlaceholderMode, state.groupOverviewState == nil,
              let tab = state.focusingTab, tab.guid == tabId, !tab.aiChatCollapsed,
              let source = tab.webContentView,
              let chat = state.aiChatTabs[state.chatIdentifier(for: tab)],
              shortcutPanel == nil || shortcutPanel == chat.guid else { return }

        guard canTransferFocus(in: window, from: source, shortcut: shortcutPanel != nil),
              let view = chat.webContentView, view.window === window,
              !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty,
              let wrapper = chat.webContentWrapper,
              wrapper.responds(to: #selector(WebContentWrapper.restoreFocus)),
              window.makeFirstResponder(view) else { return }
        wrapper.restoreFocus()
    }

    @MainActor
    static func canTransferFocus(in window: NSWindow, from source: NSView, shortcut: Bool) -> Bool {
        // AppKit can leave the key window itself as first responder on
        // collapse. A web selection still requires the source view.
        guard source.window === window else { return false }
        if window.firstResponder === window { return shortcut }
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === source || responder.isDescendant(of: source)
    }
    #endif

    /// Moves focus into the embedded AI Chat content.
    func focusAIChat() {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        guard let wrapper = currentAIChatTab?.webContentWrapper else { return }
        DispatchQueue.main.async { [weak self] in
            // Hosted mode: the chat's Space may have left the shell since the
            // request (a switch within the async hop or the web-content
            // readiness poll). Its hidden page must not take the shell's first
            // responder from the Space on screen; re-presenting restores it.
            guard self?.ownsWindowFocus == true else { return }
            if let nativeView = self?.currentAIChatTab?.webContentView {
                self?.view.window?.makeFirstResponder(nativeView)
            }
            if wrapper.responds(to: #selector(WebContentWrapper.focus)) {
                wrapper.restoreFocus()
            }
        }
    }
    
    // MARK: - Public Methods
    
    /// Updates the primary tab associated with this chat pane.
    func updateAssociatedTab(_ tab: Tab) {
        guard tab !== associatedTab else { return }

        self.associatedTab = tab
        bindAssociatedTabObservers(tab)

        if let state = browserState {
            let newIdentifier = state.chatIdentifier(for: tab)
            if newIdentifier != tabIdentifier {
                tabIdentifier = newIdentifier
                if canLoadAIChat {
                    loadAIChatForCurrentTab()
                } else {
                    updateLoginRequiredPresentation()
                }
            }
        }
    }

    /// Re-bind observers that follow the current `associatedTab`. In a split
    /// both panes' chat controllers exist simultaneously, but a single chat
    /// `webContentView` can only live in one pane's `contentView`. When focus
    /// moves to this pane (`tab.isActive` flips true) we must pull the chat
    /// view back into this controller — otherwise it stays in the previously
    /// active pane and this pane shows a blank chat area.
    private func bindAssociatedTabObservers(_ tab: Tab) {
        tabCancellables.removeAll()
        tab.$isActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isActive in
                guard let self, isActive else { return }
                self.reattachAIChatViewIfNeeded()
            }
            .store(in: &tabCancellables)
    }
    
    // MARK: - Private Methods
    
    /// Also called by the hosting page controller when it expands this pane:
    /// a page controller created for a tab whose panel is already expanded
    /// uncollapses the pane while it is itself still appearing, and AppKit
    /// then skips this controller's own appearance callbacks. Does nothing
    /// once set up.
    func setupIfNeeded() {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        guard !isSetup, let state = browserState, state.isIncognito == false else {
            return
        }
        isSetup = true

        if let tab = associatedTab {
            tabIdentifier = state.chatIdentifier(for: tab)
            bindAssociatedTabObservers(tab)
        }
        
        state.$aiChatTabs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabs in
                // Re-resolve first: when the *other* pane in a split creates
                // a chat, this pane's resolver now points at that chat and
                // we should switch to it rather than create a second one.
                self?.refreshChatIdentifierIfNeeded()
                self?.handleAIChatTabsChanged(tabs)
            }
            .store(in: &cancellables)

        state.$splits
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshChatIdentifierIfNeeded()
            }
            .store(in: &cancellables)

        loadAIChatForCurrentTab()
    }
    
    /// Handles changes to the `aiChatTabs` lookup.
    private func handleAIChatTabsChanged(_ tabs: [String: Tab]) {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        guard let identifier = tabIdentifier else { return }
        
        if let aiChatTab = tabs[identifier], aiChatTab !== currentAIChatTab {
            switchToAIChatTab(aiChatTab, isNewlyCreated: true)
        } else if tabs[identifier] == nil, currentAIChatTab != nil {
            clearCurrentAIChatTab()
        }
    }
    
    private func clearCurrentAIChatTab() {
        detachChatNativeIfHostedHere(currentAIChatTab?.webContentView)
        currentAIChatTab?.onFocusGained = nil
        currentAIChatTab = nil
        contentView.subviews.forEach { $0.removeFromSuperview() }
    }
    
    /// Re-resolves the shared chat identifier when split membership/ownership
    /// changes, switching the displayed chat tab if the resolved key moved.
    private func refreshChatIdentifierIfNeeded() {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        guard let state = browserState, let tab = associatedTab else { return }
        let resolved = state.chatIdentifier(for: tab)
        guard resolved != tabIdentifier else { return }
        tabIdentifier = resolved
        loadAIChatForCurrentTab()
    }

    /// Loads or creates the AI Chat tab for the associated browser tab.
    private func loadAIChatForCurrentTab() {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        guard let state = browserState, let identifier = tabIdentifier, let tab = associatedTab else { return }

        if let existingTab = state.aiChatTabs[identifier] {
            switchToAIChatTab(existingTab, isNewlyCreated: false)
        } else {
            let chromeTabId = tab.guid
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak state] in
                guard let self,
                      self.canLoadAIChat,
                      let state,
                      let tab = self.associatedTab else { return }
                // Re-resolve at firing time: between the click and now, the
                // other pane in a split may have created the shared chat —
                // in which case we should adopt it, not create a duplicate.
                let resolved = state.chatIdentifier(for: tab)
                if state.aiChatTabs[resolved] == nil {
                    state.createAIChatTab(for: resolved, chromeTabId: chromeTabId)
                }
            }
        }
    }
    
    /// Switch to display the specified AI Chat tab
    /// - Parameters:
    ///   - tab: AI Chat Tab to switch to
    ///   - isNewlyCreated: Whether to focus the chat after the content loads.
    private func switchToAIChatTab(_ tab: Tab, isNewlyCreated: Bool) {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        if currentAIChatTab !== tab {
            detachChatNativeIfHostedHere(currentAIChatTab?.webContentView)
            currentAIChatTab?.onFocusGained = nil
        }
        
        currentAIChatTab = tab
        
        setupFocusCallbackForAIChatTab(tab)
        
        if let native = tab.webContentView {
            addWebContent(native)
            if isNewlyCreated {
                focusAIChat()
            }
        } else {
            observeWebContentReady(for: tab, focusWhenReady: isNewlyCreated)
        }
    }
    
    /// Updates the primary tab focus target when the AI Chat gains focus.
    private func setupFocusCallbackForAIChatTab(_ aiChatTab: Tab) {
        aiChatTab.onFocusGained = { [weak self] in
            self?.associatedTab?.updateFocusTarget(.aiChat)
        }
        
        if aiChatTab.webContentWrapper?.isFocused == true {
            associatedTab?.updateFocusTarget(.aiChat)
        }
    }
    
    /// Waits for the native web view to become available.
    private func observeWebContentReady(for tab: Tab, focusWhenReady: Bool = false) {
        var checkCount = 0
        let maxChecks = 20
        
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak tab] timer in
            checkCount += 1
            
            guard let self, let tab else {
                timer.invalidate()
                return
            }
            
            guard tab === self.currentAIChatTab else {
                timer.invalidate()
                return
            }

            guard self.canLoadAIChat else {
                timer.invalidate()
                self.updateLoginRequiredPresentation()
                return
            }
            
            if let native = tab.webContentView {
                timer.invalidate()
                self.addWebContent(native)
                if focusWhenReady {
                    self.focusAIChat()
                }
            } else if checkCount >= maxChecks {
                timer.invalidate()
            }
        }
    }
    
    private func detachChatNativeIfHostedHere(_ native: NSView?) {
        guard let native, native.superview === contentView else { return }
        native.removeFromSuperview()
    }

    private func addWebContent(_ native: NSView) {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        // In a split both panes share one chat tab, but its single
        // webContentView can only live in one contentView. Both panes' chat
        // controllers receive viewDidAppear/observer callbacks (e.g. when the
        // shared sidebar expands), so an inactive pane must not claim the view
        // — otherwise it steals it from the active pane, which goes blank until
        // the next pane switch reclaims it.
        if let tab = associatedTab,
           browserState?.splitGroup(forTabId: tab.guid) != nil,
           tab.isActive == false {
            return
        }
        contentView.subviews.forEach { $0.removeFromSuperview() }
        
        currentAIChatTab?.enableTransparentChatCanvas()
        contentView.addSubview(native)
        native.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }
    
    /// Reattaches the AI Chat view if another container moved it away,
    /// or rebuilds the AI Chat tab when it was previously cleared (e.g. after
    /// `closeAllAIContent` followed by the user re-opening the sidebar).
    ///
    /// Calling `loadAIChatForCurrentTab()` here can race with the call from
    /// `setupIfNeeded()` on the first appear; the dedup in
    /// `BrowserState.createAIChatTab(for:chromeTabId:)` (`aiChatTabsBeingCreated`
    /// in-flight set) is what keeps Chromium from building duplicate AI tabs.
    func reattachAIChatViewIfNeeded() {
        guard canLoadAIChat else {
            updateLoginRequiredPresentation()
            return
        }
        if currentAIChatTab == nil {
            loadAIChatForCurrentTab()
            return
        }
        guard let native = currentAIChatTab?.webContentView else { return }
        if native.superview === contentView { return }
        addWebContent(native)
    }

    private var shouldPresentLoginRequired: Bool {
        LoginRequiredPresentationPolicy.shouldPresent(
            for: .aiChat,
            isGuest: ApplicationState.shared.isGuest,
            isPhiAIEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue()
        )
    }

    private var canLoadAIChat: Bool {
        ApplicationState.shared.isAuthenticated
    }

    private func updateLoginRequiredPresentation() {
        guard !canLoadAIChat else {
            loginRequiredOverlayView.removeFromSuperview()
            return
        }

        detachChatNativeIfHostedHere(currentAIChatTab?.webContentView)
        currentAIChatTab?.onFocusGained = nil
        currentAIChatTab = nil
        tabIdentifier = nil
        contentView.subviews
            .filter { $0 !== loginRequiredOverlayView }
            .forEach { $0.removeFromSuperview() }

        guard shouldPresentLoginRequired else {
            loginRequiredOverlayView.removeFromSuperview()
            return
        }

        guard loginRequiredOverlayView.superview !== contentView else { return }
        loginRequiredOverlayView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(loginRequiredOverlayView)
        NSLayoutConstraint.activate([
            loginRequiredOverlayView.topAnchor.constraint(equalTo: contentView.topAnchor),
            loginRequiredOverlayView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            loginRequiredOverlayView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            loginRequiredOverlayView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }
}

// MARK: - Native sidebar menu

struct SidebarNativeMenuItem: Decodable {
    let id: String?
    let title: String?
    let separator: Bool?
    let enabled: Bool?
    let checked: Bool?
    let icon: String?
    let items: [SidebarNativeMenuItem]?
}

@MainActor
final class SidebarNativeMenuSelection: NSObject {
    private(set) var selectedId: String?

    func makeMenu(_ items: [SidebarNativeMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.separator == true {
                menu.addItem(.separator())
                continue
            }
            guard let title = item.title else { continue }
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            entry.isEnabled = item.enabled ?? true
            entry.state = item.checked == true ? .on : .off
            if let icon = item.icon {
                entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            }
            if let children = item.items {
                entry.submenu = makeMenu(children)
            } else if let id = item.id {
                entry.representedObject = id
                entry.target = self
                entry.action = #selector(selectItem(_:))
            }
            menu.addItem(entry)
        }
        return menu
    }

    @objc func selectItem(_ sender: NSMenuItem) {
        guard sender.isEnabled else { return }
        selectedId = sender.representedObject as? String
    }
}

/// AppKit owns the menu window, material, positioning, and tracking lifecycle.
@MainActor
enum SidebarNativeMenu {
    private struct Request: Decodable {
        struct Anchor: Decodable {
            let x: CGFloat
            let y: CGFloat
            let width: CGFloat
            let height: CGFloat
            let viewportWidth: CGFloat
            let viewportHeight: CGFloat
        }
        let windowId: Int
        let tabId: Int
        let dark: Bool
        let anchor: Anchor
        let items: [SidebarNativeMenuItem]
    }

    static func handle(_ context: ExtensionMessageContext) -> String? {
        guard context.senderId == SidecarAIOutputStateStore.extensionId,
              ApplicationState.shared.isAuthenticated,
              PhiPreferences.AISettings.phiAIEnabled.loadValue(),
              let data = context.payload.data(using: .utf8),
              let request = try? JSONDecoder().decode(Request.self, from: data),
              request.items.count <= 128,
              [request.anchor.x, request.anchor.y, request.anchor.width,
               request.anchor.height, request.anchor.viewportWidth,
               request.anchor.viewportHeight].allSatisfy(\.isFinite),
              request.anchor.viewportWidth > 0, request.anchor.viewportHeight > 0 else {
            return #"{"error":"invalid_native_menu"}"#
        }
        guard let controller = BrowserWindowControllersManager.shared.getAllWindows().first(where: {
            $0.browserState.windowId == request.windowId
        }), controller.isPresentedOrLegacy,
              let chat = controller.browserState.aiChatTabs.values.first(where: { tab in
                  guard let url = tab.webContentWrapper?.urlString,
                        let parts = URLComponents(string: url) else { return false }
                  return parts.queryItems?.contains(where: {
                      $0.name == "tabId" && $0.value == String(request.tabId)
                  }) == true
              }), let view = chat.webContentView, view.window?.isVisible == true,
              view.bounds.width > 0, view.bounds.height > 0 else {
            return #"{"error":"native_menu_anchor_unavailable"}"#
        }

        // Enter AppKit's menu tracking from the run loop, rather than nesting
        // it inside a main-dispatch callback that the bridge needs to finish.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                let selection = SidebarNativeMenuSelection()
                let menu = selection.makeMenu(request.items)
                menu.appearance = request.dark ? NSAppearance(named: .darkAqua) : view.effectiveAppearance
                let x = min(max(0, request.anchor.x), request.anchor.viewportWidth)
                    * view.bounds.width / request.anchor.viewportWidth
                let y = min(max(0, request.anchor.y + request.anchor.height), request.anchor.viewportHeight)
                    * view.bounds.height / request.anchor.viewportHeight
                let point = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
                menu.popUp(positioning: nil, at: point, in: view)
                let reply: [String: Any] = ["selectedId": selection.selectedId as Any? ?? NSNull()]
                guard let result = try? JSONSerialization.data(withJSONObject: reply),
                      let json = String(data: result, encoding: .utf8) else { return }
                ExtensionMessaging.shared.sendResponse(json, requestId: context.requestId)
            }
        }
        return nil
    }
}

/// CSS transparency reveals Chromium's default canvas unless the compositor
/// canvas is also clear. Keep the app-owned session alive with the Chat tab
/// and reapply its override after another DevTools session disconnects.
@MainActor
final class EmbeddedChatCanvas {
    private let targetId: String
    private var session: AppDevToolsPageSession?
    private var applyTask: Task<Void, Never>?
    private var disconnectObserver: AnyCancellable?

    init?(wrapper: WebContentWrapper & NSObject) {
        guard wrapper.responds(to: #selector(getter: WebContentWrapper.devToolsTargetId)),
              let targetId = wrapper.devToolsTargetId, !targetId.isEmpty else { return nil }
        self.targetId = targetId
        disconnectObserver = NotificationCenter.default.publisher(for: .agentCDPPeerDidDisconnect)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
    }

    func apply() {
        guard applyTask == nil else { return }
        let targetId = targetId
        applyTask = Task { @MainActor [weak self] in
            var connection: AppDevToolsPageSession?
            defer { self?.applyTask = nil }
            do {
                let opened: AppDevToolsPageSession
                if let existing = self?.session {
                    opened = existing
                } else {
                    opened = try await AppDevToolsPageSession.open(targetId: targetId)
                }
                connection = opened
                guard !Task.isCancelled, self != nil else {
                    opened.close()
                    return
                }
                _ = try await opened.command("Emulation.setDefaultBackgroundColorOverride", params: [
                    "color": ["r": 0, "g": 0, "b": 0, "a": 0],
                ])
                guard !Task.isCancelled, let self else {
                    opened.close()
                    return
                }
                self.session = opened
                AppLogDebug("[ChatCanvas] transparent compositor canvas applied")
            } catch {
                connection?.close()
                self?.session = nil
                if !Task.isCancelled {
                    AppLogWarn("[ChatCanvas] transparent compositor canvas unavailable: \(error)")
                }
            }
        }
    }

    isolated deinit {
        applyTask?.cancel()
        session?.close()
    }
}
