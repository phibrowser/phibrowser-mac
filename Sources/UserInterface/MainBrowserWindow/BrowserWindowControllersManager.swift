// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Foundation

protocol MainBrowserWindowLookup {
    func controller(for windowId: Int) -> BrowserWindowController?
}

/// Represents a browser window created before browser access is available.
/// These windows are held until either Guest Mode or signed-in access is ready.
struct DanglingWindow {
    let window: NSWindow
    let windowId: Int
    let browserType: ChromiumBrowserType
    let profileId: String
    let spaceId: String
    let isWebAuthenticationSession: Bool
    /// Slot resolved at window-creation time (pre-login). Captured here so
    /// `processDanglingWindow` hands it to the real `BrowserWindowController`
    /// without re-resolving — the slot already holds any pending spawn
    /// intent / frame for this windowId.
    weak var slot: SpaceWindowSlot?
    /// Tabs created before browser access, replayed once access is available.
    var pendingTabs: [Tab] = []
    /// Tab-group events emitted before the window's BrowserState exists
    /// (e.g., Chromium replays an existing-group state right after the
    /// window is created but before browser access). Replayed after the pending
    /// tabs in `processDanglingWindow` so kCreated handlers find the
    /// already-arrived members.
    var pendingGroupActions: [TabGroupEvent.TabGroupAction] = []
    /// The content surface Chromium sent for this window (chromium ADR 0014).
    /// It arrives once per Space instance, right after the window and so
    /// before browser access; `processDanglingWindow` hands it to the new
    /// `BrowserState` ahead of the pending tabs.
    var contentSurfaceView: NSView?
}

/// The rows of the guest that pages of an account's windows still name while
/// the transfer is owed. The pages keep the guest's IDs themselves, in
/// Chromium too, so that both outlive a quit; this says which IDs they are.
struct GuestPageTies: Equatable {
    /// Pins and bookmarks named by a page.
    var rows: Set<String> = []
    /// The bookmark that each split was opened from, by the split's ID.
    var splits: [String: String] = [:]
    /// The Spaces of the guest's windows.
    var spaces: Set<String> = []

    private static let key = "guestTransferPageTies"

    static func of(_ account: Account) -> GuestPageTies {
        let saved = account.userDefaults.object(forKey: key) as? [String: Any] ?? [:]
        return GuestPageTies(rows: Set(saved["rows"] as? [String] ?? []),
                             splits: saved["splits"] as? [String: String] ?? [:],
                             spaces: Set(saved["spaces"] as? [String] ?? []))
    }

    func save(for account: Account) {
        account.userDefaults.set(
            self == GuestPageTies() ? nil : ["rows": rows.sorted(), "splits": splits, "spaces": spaces.sorted()],
            forKey: Self.key)
    }
}

class BrowserWindowControllersManager: MainBrowserWindowLookup {
    private struct RebindGroupSnapshot {
        let token: String
        let title: String
        let color: GroupColor
        let isCollapsed: Bool
        let tabIds: [Int]
    }

    private struct RebindWindowPresentation {
        let frame: NSRect
        let level: NSWindow.Level
        let alphaValue: CGFloat
        let wasVisible: Bool
        let wasMiniaturized: Bool
        let wasKey: Bool
    }

    /// What a rebuild of a window does with the ties of its pages to rows of
    /// the guest.
    enum GuestTies {
        /// The mappings say all: a row without one is not in the account, and
        /// its page becomes an ordinary one.
        case settle
        /// The transfer is still owed: the pages show as ordinary ones and
        /// keep the guest's IDs until it ends (`GuestPageTies`).
        case keep
        /// The transfer landed after `keep`: the kept ties are settled, every
        /// other binding is the account's own.
        case land(GuestPageTies)
    }

    static let shared = BrowserWindowControllersManager()

    /// Chromium windows the shell deliberately leaves unmanaged: browser types
    /// that never get a `BrowserWindowController`, such as web-app windows
    /// (Phi Chat, hosted by its macOS app shim). Bridge events scoped to these
    /// ids are expected and must not be reported as missing windows.
    private var unmanagedWindowIds: Set<Int> = []
    private var unmanagedWindowCloseObservers: [Int: NSObjectProtocol] = [:]
    private(set) var activeWindowController: BrowserWindowController? {
        didSet {
            guard oldValue !== activeWindowController else { return }
            NotificationCenter.default.post(
                name: .activeBrowserWindowDidChange,
                object: activeWindowController
            )
        }
    }
    private var windowControllers: Set<BrowserWindowController> = []

    @MainActor
    func revokeOmniboxContexts(reason: String, account: Account? = nil, permanently: Bool = false) {
        // Snapshot ownership before callbacks can rebind or close a window.
        let adapters = windowControllers.compactMap { controller -> OmniboxNativeSearchAdapter? in
            guard account == nil || controller.account === account else { return nil }
            return controller.browserState.omniboxNativeSearchAdapter
        }
        for adapter in adapters {
            if permanently { adapter.close(reason: reason) }
            else { adapter.beginContextTransition(reason: reason) }
        }
    }
    
    /// Windows waiting to be converted to BrowserWindowController.
    private(set) var danglingWindows: [DanglingWindow] = []

    /// Original per-window interaction state captured while Guest-to-account
    /// migration temporarily freezes browser input.
    private var guestTransitionOriginalIgnoresMouseEvents: [ObjectIdentifier: Bool] = [:]
    private(set) var isGuestTransitionInteractionBlocked = false
    
    private init() {
        // Listen for login completion to process dangling windows
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLoginCompleted),
            name: .loginCompleted,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBrowserAccessStateDidChange),
            name: .browserAccessStateDidChange,
            object: nil
        )
    }
    
    /// Add a window created before browser access is available.
    /// The window stays hidden until Guest or signed-in access is granted.
    /// - Parameters:
    ///   - window: The NSWindow created by Chromium
    ///   - windowId: The window identifier
    ///   - browserType: The type of browser window (normal, incognito, etc.)
    func addDanglingWindow(_ window: NSWindow,
                           windowId: Int,
                           browserType: ChromiumBrowserType,
                           profileId: String,
                           spaceId: String = SpaceManager.shared.currentDefaultSpaceId,
                           slot: SpaceWindowSlot? = nil,
                           isWebAuthenticationSession: Bool = false) {
        assert(Thread.isMainThread)
        AppLogInfo("🪟 [WindowManager] Adding dangling window - windowId: \(windowId), type: \(browserType.rawValue)")

        // Hide the window until browser access is available.
        hideDanglingWindow(window)

        let danglingWindow = DanglingWindow(window: window,
                                            windowId: windowId,
                                            browserType: browserType,
                                            profileId: profileId,
                                            spaceId: spaceId,
                                            isWebAuthenticationSession: isWebAuthenticationSession,
                                            slot: slot)
        danglingWindows.append(danglingWindow)
        applyGuestTransitionInteractionBlockIfNeeded(to: window)

        AppLogInfo("🪟 [WindowManager] Dangling windows count: \(danglingWindows.count)")
    }
    
    /// Add a pending tab to a dangling window.
    /// The tab is replayed when browser access creates the window controller.
    /// - Parameters:
    ///   - tab: The tab created by Chromium
    ///   - windowId: The window identifier to associate the tab with
    /// - Returns: true if the tab was added to a dangling window, false if no matching window found
    @discardableResult
    func addPendingTabToDanglingWindow(_ tab: Tab, windowId: Int) -> Bool {
        assert(Thread.isMainThread)
        
        guard let index = danglingWindows.firstIndex(where: { $0.windowId == windowId }) else {
            AppLogWarn("🪟 [WindowManager] No dangling window found for windowId: \(windowId)")
            return false
        }
        
        danglingWindows[index].pendingTabs.append(tab)
        AppLogInfo("🪟 [WindowManager] Added pending tab to dangling window - windowId: \(windowId), tabGuid: \(tab.guid), total pending tabs: \(danglingWindows[index].pendingTabs.count)")
        return true
    }
    
    /// Check if a dangling window exists for the given window ID
    /// - Parameter windowId: The window identifier to check
    /// - Returns: true if a dangling window exists for the given ID
    func hasDanglingWindow(for windowId: Int) -> Bool {
        return danglingWindows.contains { $0.windowId == windowId }
    }

    /// Drops the records of `ids`. A record processed on its own stays
    /// registered (only `materializeDanglingWindows` clears the registry), so
    /// a test removes the records it added.
    func removeDanglingWindowsForTesting(ids: [Int]) {
        assert(Thread.isMainThread)
        danglingWindows.removeAll { ids.contains($0.windowId) }
    }

    /// Buffer a tab-group action for a dangling window so it can be
    /// replayed once the window's BrowserState comes up. Without this,
    /// any group event (kCreated/kClosed/kJoined/kLeft/kVisualsChanged)
    /// that arrives between window creation and login is silently
    /// dropped by `EventBus.handleWindowEvent`'s "Window not found"
    /// guard, permanently flattening grouped tabs on cold start.
    @discardableResult
    func addPendingGroupActionToDanglingWindow(_ action: TabGroupEvent.TabGroupAction,
                                                windowId: Int) -> Bool {
        assert(Thread.isMainThread)
        guard let index = danglingWindows.firstIndex(where: { $0.windowId == windowId }) else {
            return false
        }
        danglingWindows[index].pendingGroupActions.append(action)
        AppLogInfo(
            "🪟 [WindowManager] Buffered group action for dangling window " +
            "windowId=\(windowId) total=\(danglingWindows[index].pendingGroupActions.count)"
        )
        return true
    }

    /// Keep the content surface Chromium sent for a dangling window; see
    /// `DanglingWindow.contentSurfaceView`.
    @discardableResult
    func addContentSurfaceToDanglingWindow(_ hostingView: NSView, windowId: Int) -> Bool {
        assert(Thread.isMainThread)
        guard let index = danglingWindows.firstIndex(where: { $0.windowId == windowId }) else {
            return false
        }
        danglingWindows[index].contentSurfaceView = hostingView
        AppLogInfo("[ContentSurface] [WindowManager] kept for dangling windowId=\(windowId)")
        return true
    }
    
    /// Hide a dangling window completely
    private func hideDanglingWindow(_ window: NSWindow) {
        // Set window level to behind everything to prevent it from stealing focus
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)))
        // Hide the window completely
        window.setFrame(NSRect(origin: .zero, size: .zero), display: false)
        window.setIsVisible(false)
        window.alphaValue = 0
        window.orderOut(nil)
    }
    
    /// Process all dangling windows after login or explicit Guest entry.
    @MainActor
    @objc private func handleLoginCompleted() {
        processDanglingWindowsIfBrowserAccessIsAvailable()
    }

    /// Guest entry grants the same Native-window access without emitting a
    /// semantically false login-completed event.
    @MainActor
    @objc private func handleBrowserAccessStateDidChange() {
        // Crash recovery releases browser access while the promotion fence is
        // still active. The mapping rebind below owns those dangling
        // windows so they cannot be constructed and shown once with Guest
        // identifiers before immediately being rebuilt with target identifiers.
        guard !ApplicationState.shared.isGuestAccountPromotionInProgress else {
            return
        }
        // SpaceManager consumes the same notification to bind the new
        // local-data owner. Defer one turn so correctness never depends on
        // NotificationCenter observer registration order.
        DispatchQueue.main.async { [weak self] in
            self?.processDanglingWindowsIfBrowserAccessIsAvailable()
        }
    }

    @MainActor
    private func processDanglingWindowsIfBrowserAccessIsAvailable() {
        assert(Thread.isMainThread)
        guard ApplicationState.shared.canUseBrowser,
              let account = AccountController.shared.localDataAccount else {
            return
        }
        materializeDanglingWindows(to: account, mappings: nil)
    }

    @MainActor
    private func materializeDanglingWindows(
        to account: Account,
        mappings: DataCoreGuestMappings?,
        ties: GuestTies = .settle
    ) {
        assert(Thread.isMainThread)
        AppLogInfo(
            "🪟 [WindowManager] Browser access granted - processing " +
            "\(danglingWindows.count) dangling window(s)"
        )

        var danglingSlots: [SpaceWindowSlot] = []
        for danglingWindow in danglingWindows {
            guard let slot = danglingWindow.slot,
                  !danglingSlots.contains(where: { $0 === slot }) else {
                continue
            }
            danglingSlots.append(slot)
        }

        for danglingWindow in danglingWindows {
            processDanglingWindow(
                danglingWindow,
                account: account,
                mappings: mappings,
                ties: ties
            )
        }

        // Clear dangling windows after processing
        danglingWindows.removeAll()
        removeEmptyDanglingSlots(danglingSlots)
        AppLogInfo("🪟 [WindowManager] All dangling windows processed")
    }

    /// Runs `processDanglingWindow` outside `materializeDanglingWindows`. The
    /// test host starts without browser access and holds a real dangling
    /// window of its own, which that would process too.
    @MainActor
    func processDanglingWindowForTesting(
        _ danglingWindow: DanglingWindow,
        account: Account,
        mappings: DataCoreGuestMappings?
    ) {
        processDanglingWindow(danglingWindow, account: account, mappings: mappings, ties: .settle)
    }
    
    /// Restore a dangling window, or close it if no tabs arrived before access.
    @MainActor
    private func processDanglingWindow(
        _ danglingWindow: DanglingWindow,
        account: Account,
        mappings: DataCoreGuestMappings?,
        ties: GuestTies
    ) {
        AppLogInfo("🪟 [WindowManager] Processing dangling window - windowId: \(danglingWindow.windowId), pending tabs: \(danglingWindow.pendingTabs.count)")
        guard !danglingWindow.pendingTabs.isEmpty else {
            closeEmptyDanglingWindow(danglingWindow)
            return
        }

        let destinationProfileId =
            mappings?.profileIDs[danglingWindow.profileId]
            ?? danglingWindow.profileId
        let destinationSpaceId =
            mappings?.spaceIDs[danglingWindow.spaceId]
            ?? danglingWindow.spaceId
        let customValueUpdates: [(tab: Tab, guid: String?)]
        if let mappings {
            danglingWindow.slot?.prepareAccountTransitionPendingWindow(
                from: danglingWindow.spaceId,
                to: destinationSpaceId
            )
            customValueUpdates = remapLiveLocalDataIdentifiers(
                in: danglingWindow.pendingTabs,
                destinationProfileId: destinationProfileId,
                destinationSpaceId: destinationSpaceId,
                mappings: mappings,
                ties: ties,
                // No list tells what the pages of this window name. The other
                // values in the same place are no UUIDs.
                isRow: { UUID(uuidString: $0) != nil }
            )
            if case .keep = ties {
                keepTies(ofSpace: danglingWindow.spaceId, tabs: danglingWindow.pendingTabs, splits: [:],
                         isRow: { UUID(uuidString: $0) != nil }, for: account)
            }
            for tab in danglingWindow.pendingTabs {
                tab.profileId = destinationProfileId
            }
        } else {
            customValueUpdates = []
        }

        // Create the BrowserWindowController now that browser access is ready.
        // The slot was resolved at addDanglingWindow time; if it was dropped
        // by the manager in the meantime (unlikely pre-login but defensive),
        // fall back to a fresh slot for slot-owned windows so the new
        // controller still has somewhere to register. Incognito Space
        // windows are slot-owned too: Chromium hosts them, so a standalone
        // controller would leave the window with no shell to appear in.
        let slot: SpaceWindowSlot?
        if danglingWindow.browserType == .normal
            || danglingWindow.browserType == .incognitoSpace
            || danglingWindow.browserType == .agentSpace {
            slot = danglingWindow.slot
                ?? SpaceManager.shared.createSlot(initialSpaceId: destinationSpaceId)
        } else {
            slot = nil
        }
        let hosted = Self.isHostedSession(browserType: danglingWindow.browserType, slot: slot)
        let windowController = createWindowController(
            window: hosted
                ? slot!.ensureShell(initialFrame: slot!.initialShellFrame(forWindowId: danglingWindow.windowId)).window
                : danglingWindow.window,
            windowId: danglingWindow.windowId,
            browserType: danglingWindow.browserType,
            profileId: destinationProfileId,
            spaceId: destinationSpaceId,
            account: account,
            slot: slot,
            presentationRequest: danglingWindow.isWebAuthenticationSession ? .webAuthenticationSession : nil,
            chromiumWindow: hosted ? danglingWindow.window : nil
        )
        // The surface before the tabs: the replayed tabs mount into a
        // container that already hosts it.
        if let hostingView = danglingWindow.contentSurfaceView {
            windowController.browserState.adoptContentSurface(hostingView)
        }
        // The replay below matches each tab to its record by binding, so the
        // migrated bindings go in first; Chromium is told after the replay.
        for update in customValueUpdates {
            windowController.browserState.setBinding(update.guid, for: update.tab, writeToChromium: false)
        }

        // Process pending tabs that were created before browser access.
        for tab in danglingWindow.pendingTabs {
            AppLogInfo("🪟 [WindowManager] Processing pending tab - tabGuid: \(tab.guid)")
            if tab.url?.hasPrefix("chrome://newtab") ?? false {
                tab.title = "New Tab"
            }
            windowController.browserState.handleNewTabFromChromium(tab)
        }

        // Replay buffered tab-group actions AFTER the tabs are in place so
        // kCreated / kJoined handlers see their members already on
        // `BrowserState.tabs` (or, for races, populate the
        // `pendingGroupClaims` map for backfill on later arrival).
        if !danglingWindow.pendingGroupActions.isEmpty {
            AppLogInfo(
                "🪟 [WindowManager] Replaying \(danglingWindow.pendingGroupActions.count) " +
                "buffered group action(s) for windowId=\(danglingWindow.windowId)"
            )
            for action in danglingWindow.pendingGroupActions {
                EventBus.shared.send(TabGroupEvent(browserId: danglingWindow.windowId,
                                                    action: action))
            }
        }

        if windowController.browserState.focusingTab == nil,
            let last = danglingWindow.pendingTabs.last {
            windowController.browserState.focuseTab(last)
        }
        for update in customValueUpdates {
            windowController.browserState.setBinding(update.guid, for: update.tab)
        }
        // Restore and show the window
        windowController.restoreAndShowWindow()
        
        AppLogInfo("🪟 [WindowManager] Dangling window processed and displayed - windowId: \(danglingWindow.windowId)")
    }

    @MainActor
    private func closeEmptyDanglingWindow(_ danglingWindow: DanglingWindow) {
        AppLogInfo("🪟 [WindowManager] Closing empty dangling window - windowId: \(danglingWindow.windowId)")
        if let bridge = ChromiumLauncher.sharedInstance().bridge {
            bridge.executeCommand(
                Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue),
                windowId: Int64(danglingWindow.windowId)
            )
        } else {
            danglingWindow.window.close()
        }
    }

    @MainActor
    private func removeEmptyDanglingSlots(_ slots: [SpaceWindowSlot]) {
        for slot in slots where slot.windowsBySpaceId.isEmpty {
            SpaceManager.shared.removeSlot(slot)
        }
    }
    
    func retainWindowControllerUntilWindowClosed(_ windowController: BrowserWindowController) {
        assert(Thread.isMainThread)
        guard !windowControllers.contains(windowController),
              let window = windowController.window,
              let lifecycleWindow = windowController.lifecycleWindow else {
            return
        }
        
        if windowControllers.isEmpty {
            activeWindowController = windowController
        }
        
        windowControllers.insert(windowController)
        applyGuestTransitionInteractionBlockIfNeeded(to: window)
        
        // The close that ends a controller's life is its Chromium window's:
        // in hosted mode that is not the (shared, longer-lived) shell.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification,
                                               object: lifecycleWindow)
        // A hosted shell reports key status through `ShellWindowCoordinator`
        // (`noteWindowBecameKey`), resolving to the presented session.
        if !windowController.isHosted {
            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(windowDidBecomeKey(_:)),
                                                   name: NSWindow.didBecomeKeyNotification,
                                                   object: window)
        }
    }

    /// Hosted-window mode: tracks a session built ahead of its Browser (see
    /// `BrowserWindowController.isDormant`). No close observer — there is no
    /// window to close yet; `noteChromiumWindowAttached` adds it when the
    /// Browser arrives, `releaseDormantSession` drops a session that never
    /// gets one.
    func retainDormantSession(_ windowController: BrowserWindowController) {
        assert(Thread.isMainThread)
        guard !windowControllers.contains(windowController),
              let window = windowController.window else { return }
        windowControllers.insert(windowController)
        applyGuestTransitionInteractionBlockIfNeeded(to: window)
    }

    func noteChromiumWindowAttached(_ windowController: BrowserWindowController) {
        assert(Thread.isMainThread)
        guard windowControllers.contains(windowController),
              let lifecycleWindow = windowController.lifecycleWindow else { return }
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification,
                                               object: lifecycleWindow)
    }

    func releaseDormantSession(_ windowController: BrowserWindowController) {
        assert(Thread.isMainThread)
        windowControllers.remove(windowController)
        if activeWindowController === windowController {
            activeWindowController = windowControllers.first(where: { $0.isPresentedOrLegacy })
                ?? windowControllers.first
        }
    }

    /// Hosted-window mode: whether a slot-bound Chromium window is presented
    /// through the slot's shell rather than adopted as its own NSWindow.
    static func isHostedSession(browserType: ChromiumBrowserType, slot: SpaceWindowSlot?) -> Bool {
        guard slot != nil else { return false }
        return browserType == .normal || browserType == .incognitoSpace || browserType == .agentSpace
    }

    /// Creates the native owner matching Chromium's semantic window type.
    /// Keeping this decision in the registry preserves specialized state and
    /// presentation when a dangling window is materialized or an account
    /// transition rebinds an existing NSWindow.
    @MainActor
    @discardableResult
    func createWindowController(
        window: NSWindow,
        windowId: Int,
        browserType: ChromiumBrowserType,
        profileId: String,
        spaceId: String = SpaceManager.shared.currentDefaultSpaceId,
        account: Account = AccountController.shared.account
            ?? AccountController.defaultAccount,
        slot: SpaceWindowSlot? = nil,
        presentationRequest: KioskWindowPresentationRequest? = nil,
        chromiumWindow: NSWindow? = nil,
        dormant: Bool = false
    ) -> BrowserWindowController {
        if browserType == .kiosk || browserType == .kioskIncognito {
            return KioskBrowserWindowController(
                window: window,
                windowId: windowId,
                browserType: browserType,
                profileId: profileId,
                presentationRequest: presentationRequest,
                account: account
            )
        }
        if browserType == .shadow {
            return BrowserWindowController(shadowWindow: window, windowId: windowId,
                                           profileId: profileId, spaceId: spaceId, account: account)
        }
        return SpaceSessionWindowController(
            window: window,
            windowId: windowId,
            browserType: browserType,
            profileId: profileId,
            spaceId: spaceId,
            account: account,
            slot: slot,
            chromiumWindow: chromiumWindow,
            dormant: dormant
        )
    }

    /// Freezes or restores browser-window mouse interaction during the
    /// Guest-to-account transaction. Each window's prior value is preserved,
    /// including windows that arrive while the transaction is in progress.
    @MainActor
    func setGuestTransitionInteractionBlocked(_ blocked: Bool) {
        assert(Thread.isMainThread)
        guard blocked != isGuestTransitionInteractionBlocked else { return }
        isGuestTransitionInteractionBlocked = blocked
        if blocked { revokeOmniboxContexts(reason: "context_changed") }

        let windows = trackedWindows()
        if blocked {
            for window in windows {
                applyGuestTransitionInteractionBlockIfNeeded(to: window)
            }
            return
        }

        for window in windows {
            let identifier = ObjectIdentifier(window)
            guard let originalValue = guestTransitionOriginalIgnoresMouseEvents[identifier] else {
                continue
            }
            window.ignoresMouseEvents = originalValue
        }
        guestTransitionOriginalIgnoresMouseEvents.removeAll()
    }

    /// Rebuilds Native browser controllers against a new local-data account
    /// while preserving the existing NSWindows and Chromium WebContents.
    ///
    /// This is the commit seam for Guest-to-account migration: callers first
    /// migrate local data, then invoke this method with the destination
    /// account. No Chromium window is closed or recreated.
    ///
    /// The mappings, empty when nothing of the guest moved yet, are applied
    /// to the Native controller configuration and to every live Chromium
    /// tab's persisted custom value before replay. `isOwed`: the transfer goes
    /// on later (`GuestTies.keep`).
    @MainActor
    func rebindWindowControllers(
        to account: Account,
        mappings: DataCoreGuestMappings,
        isOwed: Bool
    ) {
        assert(Thread.isMainThread)
        // Hosted: a dormant session has no Browser to carry over, and its
        // Space belongs to the outgoing account. Rebuilt through the loop
        // below it would come back as a live, non-hosted controller against
        // the shared shell with its reserved id registered as a window. Drop
        // them first; each slot rebuilds its set for the destination
        // account's Spaces once the Space list has changed hands.
        let dormantSlots = windowControllers
            .filter(\.isDormant)
            .compactMap(\.slot)
        var reconcilingSlots: [SpaceWindowSlot] = []
        for slot in dormantSlots where !reconcilingSlots.contains(where: { $0 === slot }) {
            reconcilingSlots.append(slot)
        }
        for slot in reconcilingSlots {
            slot.discardDormantSessions()
        }
        defer {
            for slot in reconcilingSlots {
                slot.scheduleDormantReconcile()
            }
        }
        let controllers = Array(windowControllers)
            .filter { !$0.isDormant }
            .sorted { $0.windowId < $1.windowId }
        let shouldMaterializeDanglingWindows =
            !danglingWindows.isEmpty
        guard !controllers.isEmpty || shouldMaterializeDanglingWindows else {
            return
        }

        let wasAlreadyBlocked = isGuestTransitionInteractionBlocked
        if !wasAlreadyBlocked {
            setGuestTransitionInteractionBlocked(true)
        }
        defer {
            if !wasAlreadyBlocked {
                setGuestTransitionInteractionBlocked(false)
            }
        }

        AppLogInfo(
            "🪟 [WindowManager] Rebinding \(controllers.count) window controller(s) " +
            "and materializing " +
            "\(shouldMaterializeDanglingWindows ? danglingWindows.count : 0) " +
            "dangling window(s) to account \(account.userID)"
        )

        let ties: GuestTies = isOwed ? .keep : .settle
        GuestPageTies().save(for: account)
        for oldController in controllers {
            rebindWindowController(
                oldController,
                to: account,
                mappings: mappings,
                ties: ties
            )
        }
        // The promotion observer intentionally left recovery windows
        // dangling. SpaceManager has now consumed the access notification
        // and bound the target store, so map every identifier before the
        // first controller construction and show each window only once.
        materializeDanglingWindows(
            to: account,
            mappings: mappings,
            ties: ties
        )
    }

    /// Settles the ties that `GuestTies.keep` left, once the transfer landed
    /// after the sign-in or will not work (`mappings` nil). A window that
    /// names a row of the guest that moved (its Space, a tab's bookmark or
    /// Pin, a split's bookmark) is rebuilt as at the sign-in, so that every
    /// list of it shows the account's row as open; the other windows are the
    /// account's own and stay as they are. A page whose row did not move
    /// becomes an ordinary one.
    @MainActor
    func settleGuestReferences(in account: Account, mappings: DataCoreGuestMappings?) {
        let ties = GuestPageTies.of(account)
        if let mappings {
            let controllers = windowControllers
                .filter { !$0.isDormant && Self.namesGuestRow($0, mappings, ties) }
                .sorted { $0.windowId < $1.windowId }
            for controller in controllers {
                rebindWindowController(controller, to: account, mappings: mappings, ties: .land(ties))
            }
        }
        for state in windowControllers.map(\.browserState) {
            for tab in state.tabs where tab.guidInLocalDB.map(ties.rows.contains) == true {
                guard let row = tab.guidInLocalDB, mappings?.has(row) != true, !Self.lists(state, row) else {
                    continue
                }
                state.setBinding(nil, for: tab)
            }
        }
        showWindowsOfMissingSpaces(ties, in: account)
        GuestPageTies().save(for: account)
    }

    /// While the transfer goes on being owed, the pages of a guest's window
    /// whose Space the account does not have are shown in another Space.
    @MainActor
    func showGuestWindows(in account: Account) {
        showWindowsOfMissingSpaces(GuestPageTies.of(account), in: account)
    }

    /// The Space bar offers no way to a window whose Space is not in the
    /// account. Its place becomes a Space of the same Profile.
    @MainActor
    private func showWindowsOfMissingSpaces(_ ties: GuestPageTies, in account: Account) {
        let spaces = SpaceManager.shared.spaces
        let defaultSpaceId = SpaceManager.shared.currentDefaultSpaceId
        let controllers = windowControllers
            .filter { controller in
                !controller.isDormant && controller.browserType == .normal && controller.slot != nil
                    && ties.spaces.contains(controller.spaceId)
                    && !spaces.contains { $0.spaceId == controller.spaceId }
            }
            .sorted { $0.windowId < $1.windowId }
        for controller in controllers {
            let candidates = spaces.filter { $0.profileId == controller.profileId && !$0.isAnyAgentSpace }
            guard let space = candidates.first(where: { $0.spaceId == defaultSpaceId }) ?? candidates.first else {
                continue
            }
            rebindWindowController(
                controller, to: account,
                mappings: DataCoreGuestMappings(spaceIDs: [controller.spaceId: space.spaceId]),
                ties: .settle, keepsBindings: true)
        }
    }

    @MainActor
    private static func namesGuestRow(_ controller: BrowserWindowController, _ mappings: DataCoreGuestMappings,
                                      _ ties: GuestPageTies) -> Bool {
        let state = controller.browserState
        if let space = mappings.spaceIDs[controller.spaceId], space != controller.spaceId { return true }
        return (state.tabs + Array(state.aiChatTabs.values)).contains {
            $0.guidInLocalDB.map { mappings.moves($0) || ties.rows.contains($0) && mappings.has($0) } == true
        } || state.splits.contains { ties.splits[$0.id].map(mappings.has) == true }
            || state.splitBookmarkBindings.keys.contains(where: mappings.moves)
    }

    /// Whether a list of the window shows the Pin or the bookmark `guid`.
    @MainActor
    private static func lists(_ state: BrowserState, _ guid: String) -> Bool {
        state.pinnedTabs.contains { $0.guidInLocalDB == guid }
            || state.bookmarkManager.bookmark(withGuid: guid) != nil
    }

    /// Notes what the pages of a guest's window name (`GuestTies.keep`).
    @MainActor
    private func keepTies(ofSpace spaceId: String, tabs: [Tab], splits: [String: String],
                          isRow: (String) -> Bool, for account: Account) {
        var ties = GuestPageTies.of(account)
        ties.rows.formUnion(tabs.compactMap(\.guidInLocalDB).filter(isRow))
        ties.splits.merge(splits) { _, new in new }
        ties.spaces.insert(spaceId)
        ties.save(for: account)
    }

    /// Runs `rebindWindowController` outside `rebindWindowControllers(to:mappings:)`,
    /// which would rebind every other live controller in the test host too
    /// and block input on every window while it runs.
    @MainActor
    func rebindWindowControllerForTesting(
        _ oldController: BrowserWindowController,
        to account: Account,
        mappings: DataCoreGuestMappings?,
        ties: GuestTies = .settle
    ) {
        rebindWindowController(oldController, to: account, mappings: mappings, ties: ties)
    }

    /// With `keepsBindings` only the window's own place changes: its pages
    /// are the account's already.
    @MainActor
    private func rebindWindowController(
        _ oldController: BrowserWindowController,
        to account: Account,
        mappings: DataCoreGuestMappings?,
        ties: GuestTies,
        keepsBindings: Bool = false
    ) {
        oldController.browserState.omniboxNativeSearchAdapter?.close(reason: "context_changed")
        guard let oldWindow = oldController.window else {
            windowControllers.remove(oldController)
            if activeWindowController === oldController {
                activeWindowController = nil
            }
            return
        }

        let oldState = oldController.browserState
        let tabs = oldState.tabs
        let aiChatTabs = Array(oldState.aiChatTabs.values)
        let activeTabId = oldState.focusingTab?.guid
        let groups = oldState.groups.values
            .map { info in
                RebindGroupSnapshot(
                    token: info.token,
                    title: info.title,
                    color: info.color,
                    isCollapsed: info.isCollapsed,
                    tabIds: tabs.filter { $0.groupToken == info.token }.map(\.guid)
                )
            }
            .sorted { $0.token < $1.token }
        let splits = oldState.splits
        let selectedTabIds = oldState.multiSelection.guids
        let selectedBookmarkGuids = Set(oldState.multiSelection.bookmarkGuids.map {
            mappings?.bookmarkIDs[$0] ?? $0
        })
        let destinationProfileId =
            mappings?.profileIDs[oldController.profileId]
            ?? oldController.profileId
        let destinationSpaceId =
            mappings?.spaceIDs[oldController.spaceId]
            ?? oldController.spaceId
        let presentation = RebindWindowPresentation(
            frame: oldWindow.frame,
            level: oldWindow.level,
            alphaValue: oldWindow.alphaValue,
            wasVisible: oldWindow.isVisible,
            wasMiniaturized: oldWindow.isMiniaturized,
            wasKey: oldWindow.isKeyWindow
        )
        let wasActiveController = activeWindowController === oldController

        // Eviction is deliberately side-effect-light: unlike unregisterWindow,
        // it neither hands the slot to a sibling nor starts a close cascade.
        var slot = oldController.slot
        if let oldSession = oldController as? SpaceSessionWindowController,
           oldController.browserType == .normal
            || oldController.browserType == .incognitoSpace
            || oldController.browserType == .agentSpace {
            if let separate = slot?.separateForAccountTransition(
                oldSession, from: oldController.spaceId, to: destinationSpaceId
            ) {
                slot = separate
            } else {
                _ = slot?.prepareAccountTransitionWindowReplacement(
                    oldSession,
                    from: oldController.spaceId,
                    to: destinationSpaceId
                )
            }
        }
        // Hosted: the old session's tree and panels leave the shared shell
        // (and Chromium learns it is no longer presented) before the
        // replacement presents its own tree; the shell itself stays as it is.
        if oldController.isHosted {
            (oldController as? SpaceSessionWindowController)?.leaveShell()
        }
        detachWindowControllerForRebind(oldController, window: oldWindow)
        // A group of its own has a shell of its own.
        let window = if oldController.isHosted, let slot, slot !== oldController.slot {
            slot.ensureShell(initialFrame: oldWindow.frame.offsetBy(dx: 24, dy: -24)).window
        } else {
            oldWindow
        }

        // The page's own mark is not reliable for a Pin reopened from its
        // record, so the lists of the old window decide what a page names.
        let isRow = { (guid: String) in Self.lists(oldState, guid) }
        let customValueUpdates: [(tab: Tab, guid: String?)]
        var splitBindings = oldState.splitBookmarkBindings
        if let mappings, !keepsBindings {
            if case .keep = ties {
                keepTies(ofSpace: oldController.spaceId, tabs: tabs,
                         splits: Dictionary(splitBindings.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first }),
                         isRow: { guid in isRow(guid) || tabs.contains { $0.isPinned && $0.guidInLocalDB == guid } },
                         for: account)
            }
            customValueUpdates = remapLiveLocalDataIdentifiers(
                in: tabs + aiChatTabs,
                destinationProfileId: destinationProfileId,
                destinationSpaceId: destinationSpaceId,
                mappings: mappings,
                ties: ties,
                isRow: isRow
            )
            let targets = splitBindings.compactMap { bookmark, split -> (String, String)? in
                switch ties {
                case .settle: mappings.bookmarkIDs[bookmark].map { ($0, split) }
                case .keep: nil
                case .land: (mappings.bookmarkIDs[bookmark] ?? bookmark, split)
                }
            }
            splitBindings = Dictionary(targets, uniquingKeysWith: { first, _ in first })
            if case .land(let kept) = ties {
                for split in splits where !splitBindings.values.contains(split.id) {
                    guard let target = kept.splits[split.id].flatMap({ mappings.bookmarkIDs[$0] }) else { continue }
                    splitBindings[target] = split.id
                }
            }
        } else {
            customValueUpdates = []
        }
        for tab in tabs + aiChatTabs {
            tab.profileId = destinationProfileId
        }

        let replacement = createWindowController(
            window: window,
            windowId: oldController.windowId,
            browserType: oldController.browserType,
            profileId: destinationProfileId,
            spaceId: destinationSpaceId,
            account: account,
            slot: slot,
            presentationRequest: (oldState as? KioskBrowserState)?.isWebAuthenticationSession == true
                ? .webAuthenticationSession : nil,
            chromiumWindow: oldController.hostedChromiumWindow
        )
        let newState = replacement.browserState
        // The replay below matches each tab to its record by binding, so the
        // migrated bindings go in first; Chromium is told after the replay.
        for update in customValueUpdates {
            newState.setBinding(update.guid, for: update.tab, writeToChromium: false)
        }
        // The content surface is sent once per Space instance (chromium ADR
        // 0014): the replacement takes it over from the old state before the
        // tabs are replayed into it.
        if let hostingView = oldState.contentSurfaceView {
            newState.adoptContentSurface(hostingView)
        }

        let released = Set(customValueUpdates.filter { $0.guid == nil }.map(\.tab.guid))
        let keepsPinnedSplits = if case .keep = ties { false } else { true }
        for split in splits where split.isPinned && keepsPinnedSplits && released.isDisjoint(with: split.tabIds) {
            newState.pendingPinnedSplitMarkByCreateId.insert(split.id)
        }

        // A split's bookmark is not named by its tabs: the replay binds the
        // split again from the bindings that the account keeps.
        newState.takeOverSplitBookmarkBindings(splitBindings)

        var previousTabId: Int?
        var restoredTabs: [(tab: Tab, context: NativeTabCreationContext)] = []
        restoredTabs.reserveCapacity(tabs.count + aiChatTabs.count)
        for tab in tabs {
            restoredTabs.append((
                tab: tab,
                context: NativeTabCreationContext(
                    isActiveAtCreation: tab.guid == activeTabId,
                    creationKind: .restore,
                    insertAfterTabId: previousTabId
                )
            ))
            previousTabId = tab.guid
        }
        for tab in aiChatTabs {
            restoredTabs.append((
                tab: tab,
                context: NativeTabCreationContext(creationKind: .restore)
            ))
        }

        let splitActions = splits.map {
            SplitEvent.SplitAction.created(
                splitId: $0.id,
                tabIds: $0.tabIds,
                layout: $0.layout,
                fractions: $0.fractions,
                title: $0.title,
                icon: $0.icon
            )
        }
        newState.handleRestoredWindowSnapshot(
            BrowserState.RestoredWindowSnapshot(
                tabs: restoredTabs,
                activeTabId: activeTabId,
                splitActions: splitActions
            )
        )

        for group in groups {
            newState.handleTabGroupCreated(
                token: group.token,
                title: group.title,
                color: group.color,
                isCollapsed: group.isCollapsed,
                initialTabIds: group.tabIds
            )
        }
        _ = newState.replaceMultiSelection(
            tabIds: selectedTabIds,
            bookmarkGuids: selectedBookmarkGuids
        )
        for update in customValueUpdates {
            newState.setBinding(update.guid, for: update.tab)
        }

        // Hosted: `window` is the slot's shell, which was never touched by
        // the rebind; the replacement's registration presented its tree.
        if !replacement.isHosted {
            window.setFrame(presentation.frame, display: true)
            window.level = presentation.level
            window.alphaValue = presentation.alphaValue
            if presentation.wasMiniaturized {
                window.miniaturize(nil)
            } else if presentation.wasVisible {
                if presentation.wasKey {
                    window.makeKeyAndOrderFront(nil)
                } else {
                    window.orderFront(nil)
                }
            } else {
                window.orderOut(nil)
            }
        }
        if wasActiveController {
            activeWindowController = replacement
        }

        AppLogInfo(
            "🪟 [WindowManager] Rebound windowId=\(replacement.windowId) " +
            "profileId=\(destinationProfileId) spaceId=\(destinationSpaceId) " +
            "tabs=\(tabs.count) groups=\(groups.count) splits=\(splits.count)"
        )
    }

    /// A page whose row the account does not have becomes an ordinary tab
    /// (nil): a page that is only marked as pinned, without a record, is in no
    /// list. `isRow` says which IDs name a Pin or a bookmark of the guest.
    private func remapLiveLocalDataIdentifiers(
        in tabs: [Tab],
        destinationProfileId: String,
        destinationSpaceId: String,
        mappings: DataCoreGuestMappings,
        ties: GuestTies,
        isRow: (String) -> Bool
    ) -> [(tab: Tab, guid: String?)] {
        var customValueUpdates: [(tab: Tab, guid: String?)] = []
        func showAsOrdinary(_ tab: Tab) {
            tab.isPinned = false
            tab.splitPartnerGuid = nil
            tab.splitPaneGuids = []
        }
        func release(_ tab: Tab) {
            showAsOrdinary(tab)
            customValueUpdates.append((tab, nil))
        }
        let place = PinPlace(profileId: destinationProfileId, spaceId: destinationSpaceId)
        for tab in tabs {
            guard let sourceGUID = tab.guidInLocalDB, !sourceGUID.isEmpty else {
                continue
            }
            switch ties {
            case .settle:
                break
            case .keep:
                if tab.isPinned || isRow(sourceGUID) { showAsOrdinary(tab) }
                continue
            case .land(let kept):
                // The user put the page into a tab group in the meantime,
                // where Chromium allows no bound tab.
                if kept.rows.contains(sourceGUID), tab.groupToken != nil {
                    release(tab)
                    continue
                }
            }
            let targetGUID: String
            switch mappings.target(of: sourceGUID, at: place) {
            case .pin(let pin):
                targetGUID = pin.id
                tab.splitPartnerGuid = pin.splitPartnerId
                tab.splitPaneGuids = pin.splitPaneIds
            case .bookmark(let guid):
                targetGUID = guid
            case .ambiguous:
                AppLogError(
                    "🪟 [WindowManager] Ambiguous pinned GUID migration for " +
                    "source=\(sourceGUID) profile=\(destinationProfileId) " +
                    "space=\(destinationSpaceId)"
                )
                release(tab)
                continue
            case .none:
                let isTied = switch ties {
                case .land(let kept): kept.rows.contains(sourceGUID)
                case .settle, .keep: tab.isPinned || isRow(sourceGUID)
                }
                if isTied { release(tab) }
                continue
            }
            guard targetGUID != sourceGUID else { continue }
            customValueUpdates.append((tab, targetGUID))
        }
        return customValueUpdates
    }

    private func detachWindowControllerForRebind(
        _ controller: BrowserWindowController,
        window: NSWindow
    ) {
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.willCloseNotification,
            object: window
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
        NotificationCenter.default.removeObserver(controller, name: nil, object: window)
        // Hosted sessions observe their close on the Chromium window, not on
        // the shared shell.
        if let lifecycleWindow = controller.lifecycleWindow, lifecycleWindow !== window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.willCloseNotification,
                object: lifecycleWindow
            )
            NotificationCenter.default.removeObserver(controller, name: nil, object: lifecycleWindow)
        }
        controller.cancellables.removeAll()
        WindowThemeMessageRouter.shared.stopObservingWindow(windowId: controller.windowId)
        windowControllers.remove(controller)
    }

    private func trackedWindows() -> [NSWindow] {
        var result: [NSWindow] = []
        var identifiers = Set<ObjectIdentifier>()
        let browserWindows = windowControllers.compactMap(\.window)
            + danglingWindows.map(\.window)
        let otherPhiWindows = NSApp.windows.filter { window in
            // Recovery/onboarding remains usable; failure alerts are created
            // after this snapshot and therefore are not frozen.
            !(window.windowController is OnboardingWindowController)
        }
        for window in browserWindows + otherPhiWindows {
            if identifiers.insert(ObjectIdentifier(window)).inserted {
                result.append(window)
            }
        }
        return result
    }

    private func applyGuestTransitionInteractionBlockIfNeeded(to window: NSWindow) {
        guard isGuestTransitionInteractionBlocked else { return }
        let identifier = ObjectIdentifier(window)
        if guestTransitionOriginalIgnoresMouseEvents[identifier] == nil {
            guestTransitionOriginalIgnoresMouseEvents[identifier] = window.ignoresMouseEvents
        }
        if window.isKeyWindow {
            window.makeFirstResponder(nil)
        }
        window.ignoresMouseEvents = true
    }
    
    @objc private func windowWillClose(_ noti: NSNotification) {
        guard let window = noti.object as? NSWindow,
              let windowController = controller(forLifecycleWindow: window) else {
            return
        }
        WindowThemeMessageRouter.shared.stopObservingWindow(windowId: windowController.windowId)
        OverlayToastCenter.shared.clearWindow(windowId: windowController.windowId)
        // Normal, Incognito Space, and agent-Space windows live in slots
        // (mirrors the registerWindow gate in SpaceSessionWindowController.init).
        // Skipping the Incognito Space's window here left its dead controller
        // registered: a window-driven cascade that included the Incognito Space
        // never drained its last entry, so the cascade-veto recovery "recovered"
        // onto the already-closed NSWindow and surfaced a blank shell. Agent
        // Space windows register too, so they must unregister here as well.
        if let session = windowController as? SpaceSessionWindowController,
           windowController.browserType == .normal || windowController.browserType == .incognitoSpace || windowController.browserType == .agentSpace {
            // Slot.unregisterWindow handles the per-slot "surface another
            // visible controller if this was the visible one" logic and
            // asks SpaceManager to drop the slot when it becomes empty. Agent
            // Space windows register (see SpaceSessionWindowController.init), so
            // they must unregister here too or their slot/window leaks when the
            // Space is closed.
            windowController.slot?.unregisterWindow(session, for: windowController.spaceId)
        }
        // Shadow windows live outside slots entirely (see
        // AgentSpaceManager+Shadow.swift). Chromium can still tear one down on
        // its own — closing its last tab does, since shadow browsers skip
        // placeholder mode — so drop the registry entry or a re-bind would
        // hand its driver a dead windowId.
        if windowController.browserType == .shadow {
            MainActor.assumeIsolated {
                AgentSpaceManager.shared.shadowWindowDidClose(
                    windowId: windowController.windowId)
            }
        }
        windowControllers.remove(windowController)
        if activeWindowController === windowController {
            // Hosted sessions share a visible shell; only the presented one
            // stands for it.
            activeWindowController = windowControllers.first(where: {
                $0.window?.isVisible == true && $0.isPresentedOrLegacy
            }) ?? windowControllers.first(where: { !$0.isDormant })
        }
        // Chromium keeps every window close pending until it is told the gesture
        // is over; a cascade in flight makes this a no-op (see
        // `SpaceManager.reportWindowGroupCloseSettled`).
        SpaceManager.shared.reportWindowGroupCloseSettled()
    }
    
    @objc private func windowDidBecomeKey(_ noti: NSNotification) {
        guard let window = noti.object as? NSWindow,
              let windowController = window.windowController as? BrowserWindowController else {
            return
        }
        activeWindowController = windowController
        AppLogDebug("window did become key window: \(windowController.windowId)")
        // A legacy window that entered placeholder mode before it was shown
        // (⌘N under the Omnibox "New tab behavior") opens its omnibox now.
        if windowController.omniBoxOwedForEmptyWindow {
            windowController.openOmniBoxForEmptyWindowIfConfigured()
        }
    }

    /// Hosted-window mode: a shell became key — its presented session is now
    /// the active controller. Called by `ShellWindowCoordinator`.
    func noteWindowBecameKey(_ window: NSWindow) {
        guard let windowController = findControllerWith(window: window) else { return }
        activeWindowController = windowController
        AppLogDebug("shell did become key window: \(windowController.windowId)")
    }

    /// Hosted-window mode: `controller` was just presented in its shell. The
    /// shell stays key across a Space switch, so no key notification announces
    /// that the session standing for it changed; if the shell is key, the
    /// presented session is the active controller from now on.
    func notePresentedInShell(_ controller: BrowserWindowController) {
        // The shell's window group: a switch made while one of its child
        // panels holds key (peek, reader, find bar) is still the user's
        // window, and the menu actions reading `activeWindowController`
        // must follow it.
        let ownsKey = (controller.window as? ShellWindow)?.groupOwnsKey
            ?? controller.window?.isKeyWindow
        guard ownsKey == true else { return }
        activeWindowController = controller
        AppLogDebug("presented session became active: \(controller.windowId)")
    }

    /// True while `PhiChromiumCoordinator` is inside Chromium's synchronous
    /// window-created callback, where the Browser being reported is still
    /// under construction. Hosted sessions defer their activation push to
    /// Chromium while this is set.
    var isInsideWindowCreatedCallback = false

    /// The controller whose life the close of `window` ends: the adopted
    /// window's controller, or in hosted mode the session backed by that
    /// Chromium window.
    private func controller(forLifecycleWindow window: NSWindow) -> BrowserWindowController? {
        windowControllers.first { $0.lifecycleWindow === window }
    }
    
    func getBrowserState(for browserId: Int) -> BrowserState? {
        return windowControllers.first(where: { $0.windowId == browserId })?.browserState
    }

    /// Records a Chromium window the shell will not manage so that
    /// window-scoped bridge events for it are dropped quietly until it closes.
    func registerUnmanagedWindow(_ window: NSWindow, windowId: Int) {
        unmanagedWindowIds.insert(windowId)
        if let previous = unmanagedWindowCloseObservers[windowId] {
            NotificationCenter.default.removeObserver(previous)
        }
        unmanagedWindowCloseObservers[windowId] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.unregisterUnmanagedWindow(windowId)
        }
    }

    func isUnmanagedWindow(_ windowId: Int) -> Bool {
        unmanagedWindowIds.contains(windowId)
    }

    private func unregisterUnmanagedWindow(_ windowId: Int) {
        unmanagedWindowIds.remove(windowId)
        if let observer = unmanagedWindowCloseObservers.removeValue(forKey: windowId) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func controller(for windowId: Int) -> BrowserWindowController? {
        windowControllers.first(where: { $0.windowId == windowId })
    }
    
    /// Resolves an NSWindow to its controller. A hosted shell is shared by
    /// every session of its slot, so it resolves to the PRESENTED one; a
    /// hosted session's hidden Chromium window resolves to that session
    /// (Chromium's command pipeline hands that window back).
    /// The session a context click landed in: the one presented in the window
    /// under the click. A right-click does not make its window key, so
    /// `activeWindowController` can be another window's Space. Falls back to
    /// it for menus not opened from a window (the menu bar).
    func controllerUnderContextClick() -> BrowserWindowController? {
        if let window = NSApp.currentEvent?.window,
           let controller = findControllerWith(window: window) {
            return controller
        }
        return activeWindowController
    }

    func findControllerWith(window: NSWindow) -> BrowserWindowController? {
        if let presented = windowControllers.first(where: { $0.window === window && $0.isPresentedOrLegacy }) {
            return presented
        }
        if let hosted = windowControllers.first(where: { $0.hostedChromiumWindow === window }) {
            return hosted
        }
        // Between a conceal and the next present no session of a shell is
        // presented; answer with a live session rather than a dormant one,
        // whose reserved id no Browser answers to.
        return windowControllers.first { $0.window === window && !$0.isDormant }
            ?? windowControllers.first { $0.window === window }
    }
    
    func getActiveWindowState() -> BrowserState? { activeWindowController?.browserState }
    
    /// Returns every tracked browser window controller. Dormant sessions are
    /// left out: they carry a reserved window id no Browser answers to yet.
    func getAllWindows() -> [BrowserWindowController] {
        return windowControllers.filter { !$0.isDormant }
    }

    /// True only after a user-facing regular browser window has completed its
    /// Chromium Show() call. Kiosk cold opens wait for this so their later
    /// activating show wins the foreground order.
    var hasVisibleRegularBrowserWindow: Bool {
        windowControllers.contains { controller in
            switch controller.browserType {
            case .normal:
                // A hosted shell is visible for every session of its slot;
                // only the presented one is on screen.
                return controller.isPresentedOrLegacy && controller.window?.isVisible == true
            default:
                return false
            }
        }
    }

    /// Get the first available window ID, checking both active windows and dangling windows
    /// This is useful before Guest entry or login has completed.
    /// - Returns: The first available window ID, or nil if no windows exist
    func getFirstAvailableWindowId() -> Int? {
        // First try to get from active window controllers. A dormant session's
        // reserved id has no Browser behind it yet, so it is never handed out.
        if let windowId = windowControllers.first(where: { !$0.isDormant })?.windowId {
            return windowId
        }
        // Fall back to windows waiting for browser access.
        return danglingWindows.first?.windowId
    }
    
    /// Closes auxiliary UI before logout presents the login window.
    @MainActor
    func closeNonBrowserWindows() {
        let browserWindows = windowControllers.compactMap(\.window)
            + windowControllers.compactMap(\.lifecycleWindow)
            + danglingWindows.map(\.window)
        Self.closeNonBrowserWindows(in: NSApp.windows, excluding: browserWindows)
    }

    @MainActor
    static func closeNonBrowserWindows(in windows: [NSWindow], excluding browserWindows: [NSWindow]) {
        let browserWindowIDs = Set(browserWindows.map(ObjectIdentifier.init))
        // Snapshot before closing: delegates can release controllers and mutate NSApp.windows.
        let auxiliaryWindows = windows.filter {
            !browserWindowIDs.contains(ObjectIdentifier($0))
                && !($0 is ShellWindow)
                && !($0.windowController is BrowserWindowController)
        }
        for window in auxiliaryWindows {
            if let parent = window.sheetParent {
                parent.endSheet(window, returnCode: .cancel)
            }
            // Logout has already been confirmed; non-closable panels must also disappear.
            window.close()
        }
    }

    /// Closes every browser window, for example during logout flows.
    @MainActor
    func closeAllWindows() {
        AppLogInfo("🪟 [WindowManager] closeAllWindows called")
        AppLogInfo("🪟 [WindowManager] Current window count: \(windowControllers.count)")
        
        // Copy first so window teardown cannot mutate the set during iteration.
        let controllers = Array(windowControllers)
        
        // Use `performClose` so Chromium gets the same lifecycle as a user-initiated close.
        for (index, controller) in controllers.enumerated() {
            AppLogInfo("🪟 [WindowManager] Closing window \(index + 1)/\(controllers.count) (windowId: \(controller.windowId))")
            if let window = controller.window {
                window.performClose(nil)
                AppLogInfo("🪟 [WindowManager] Window \(controller.windowId) performClose called")
            } else {
                AppLogInfo("🪟 [WindowManager] Window \(controller.windowId) has no window object")
            }
        }
        
        // Clear the active-window reference once close requests are issued.
        activeWindowController = nil
        AppLogInfo("🪟 [WindowManager] Active window controller cleared")
        AppLogInfo("🪟 [WindowManager] closeAllWindows completed")
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

extension Notification.Name {
    /// Posted when the focused browser window changes (or is cleared). Menu
    /// state that depends on the active window — e.g. the menu-bar Spaces
    /// menu, which is hidden for incognito windows — refreshes on this.
    static let activeBrowserWindowDidChange = Notification.Name("activeBrowserWindowDidChange")
}
