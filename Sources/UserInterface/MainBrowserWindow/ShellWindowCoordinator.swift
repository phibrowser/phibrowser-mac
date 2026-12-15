// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// Hosted-window mode: the one visible NSWindow of a `SpaceWindowSlot`.
///
/// In hosted-window mode (`SpaceManager.isHostedWindowMode`) Chromium never
/// shows a browser window of its own. The slot owns this shell, and each Space
/// it has surfaced is a `SpaceSessionWindowController` session whose split
/// view is installed as the shell's content while that Space is presented.
/// Switching Space swaps the content view controller; the hidden Chromium
/// windows behind the sessions only carry the Browser's lifecycle and mirror
/// the shell's frame.
///
/// Main-menu items carry Chromium's `commandDispatch:` action. On a
/// Chromium-created window AppKit finds that selector on the window itself;
/// here the shell forwards it — and its validation — to the presented
/// session's Chromium window, so the existing pipeline (Chromium's
/// CommandDispatcher → PhiCommandHandler → `PhiChromiumCoordinator`
/// → `CommandDispatcher`) runs unchanged and resolves back to the presented
/// session through `BrowserWindowControllersManager.findControllerWith`.
final class ShellWindow: NSWindow {
    /// The presented session's hidden Chromium window, which owns the
    /// command pipeline. Set by `SpaceSessionWindowController.presentInShell`; nil
    /// while a dormant session is presented ahead of its Browser.
    weak var commandTargetWindow: NSWindow? {
        didSet {
            if oldValue !== commandTargetWindow { endFullscreenEscape() }
            replayPendingCommands()
        }
    }

    /// The controller that owns this window (sessions reach the shell's
    /// window-level state, such as the traffic-light positioner, through it).
    weak var shellController: ShellWindowCoordinator?

    /// Commands dispatched while the presented session had no Chromium window
    /// yet (a dormant session presented ahead of its spawn). Replayed on the
    /// window that arrives, so ⌘T/⌘W pressed right after a cold switch are
    /// not lost. Bounded: a burst beyond this is more likely a stuck key.
    private var pendingCommands: [(sessionId: Int, selector: Selector, sender: Any?)] = []
    private static let pendingCommandLimit = 8

    /// True while the presented session is waiting for its Browser.
    private var presentedSessionIsDormant: Bool {
        (windowController as? SpaceSessionWindowController)?.isDormant == true
    }

    private var hiddenByAthena: Bool {
        if ApplicationState.isAthenaBackgroundHidden ||
            (delegate as? ShellWindowCoordinator)?.slot?.isAthenaSidebarHidden == true { return true }
        guard let browser = windowController as? SpaceSessionWindowController else { return false }
        let tabs = browser.browserState.tabs
        return !tabs.isEmpty && tabs.allSatisfy(\.isLentToAthena)
    }

    override var canBecomeKey: Bool { !hiddenByAthena }
    override var canBecomeMain: Bool { !hiddenByAthena }

    // Block startup and later visibility reconciliation at the shell itself.
    // Polling orderOut after presentation leaves a visible, focusable frame.
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        guard place == .out || !hiddenByAthena else { return }
        super.order(place, relativeTo: otherWin)
    }

    /// Same contract as the Chromium browser window's property of this name:
    /// an `NSUserInterfaceLayoutDirection` raw value, nil keeps AppKit's.
    /// Set through `NSWindow.setTitlebarLayoutDirection(_:)`.
    @objc var phiTitlebarLayoutDirection: NSNumber?

    override var windowTitlebarLayoutDirection: NSUserInterfaceLayoutDirection {
        phiTitlebarLayoutDirection
            .flatMap { NSUserInterfaceLayoutDirection(rawValue: $0.intValue) }
            ?? super.windowTitlebarLayoutDirection
    }

    /// Every session of the slot is built with this window, and
    /// `NSWindowController.init(window:)` makes each one the window's
    /// `nextResponder`; reassigning `windowController` later leaves that link
    /// on the last session built. Nil-targeted actions implemented on the
    /// session (the tab context menu's Pin/Unpin, Close Other Tabs) then run
    /// against a background Space, so the chain follows the controller here.
    override var windowController: NSWindowController? {
        didSet { nextResponder = windowController }
    }

    @objc func commandDispatch(_ sender: Any?) {
        forwardCommand(#selector(ShellWindow.commandDispatch(_:)), sender: sender)
    }

    @objc func commandDispatchUsingKeyModifiers(_ sender: Any?) {
        forwardCommand(#selector(ShellWindow.commandDispatchUsingKeyModifiers(_:)), sender: sender)
    }

    private func forwardCommand(_ selector: Selector, sender: Any?) {
        guard let target = commandTargetWindow else {
            if let session = windowController as? SpaceSessionWindowController,
               session.isDormant, pendingCommands.count < Self.pendingCommandLimit,
               !Self.isRepeatedNewTabOrWindow(sender) {
                pendingCommands.append((session.windowId, selector, sender))
            }
            return
        }
        guard target.responds(to: selector) else { return }
        _ = target.perform(selector, with: sender)
    }

    /// Chromium drops an autorepeated New Tab/Window before dispatch; a
    /// dormant session has no Browser to run that pass, so the menu path
    /// applies the same rule before a repeat is queued.
    private static func isRepeatedNewTabOrWindow(_ sender: Any?) -> Bool {
        // `isARepeat` asserts on anything but a key event, and the menu path
        // also runs from mouse clicks, scripted dispatch and no event at all.
        guard let event = NSApp.currentEvent, event.type == .keyDown || event.type == .keyUp,
              event.isARepeat, let item = sender as? NSMenuItem else { return false }
        return [CommandWrapper.IDC_NEW_TAB, .IDC_NEW_WINDOW, .IDC_NEW_INCOGNITO_WINDOW]
            .contains { $0.rawValue == item.tag }
    }

    private func replayPendingCommands() {
        guard let target = commandTargetWindow,
              let session = windowController as? SpaceSessionWindowController,
              !pendingCommands.isEmpty else { return }
        let sessionId = session.windowId
        let commands = pendingCommands.filter { $0.sessionId == sessionId }
        pendingCommands.removeAll()
        // One turn later: the spawn that attached the window seeds the
        // Space's first tab synchronously after `createBrowser` returns, and
        // the replayed commands belong after that tab.
        DispatchQueue.main.async { [weak self, weak target, weak session] in
            guard let self, let target, let session else { return }
            for command in commands {
                // A previous command can close or switch the session too.
                guard self.windowController === session,
                      self.commandTargetWindow === target else { return }
                guard target.responds(to: command.selector) else { continue }
                _ = target.perform(command.selector, with: command.sender)
            }
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(ShellWindow.commandDispatch(_:))
                || item.action == #selector(ShellWindow.commandDispatchUsingKeyModifiers(_:)) else {
            return super.validateUserInterfaceItem(item)
        }
        guard let target = commandTargetWindow else {
            // A dormant session's Browser is ~150 ms away; keep the items
            // usable and queue what is chosen.
            return presentedSessionIsDormant
        }
        return target.validateUserInterfaceItem(item)
    }

    // MARK: - Child-window key status

    /// Whether the key window is a child of this shell: the omnibox host
    /// panel and every child window Chromium attaches here for the presented
    /// browser (find bar, permission bubble, dialogs). The chain is a finite acyclic AppKit
    /// window hierarchy, so the walk terminates.
    var childWindowIsKey: Bool {
        guard let key = NSApp.keyWindow, key !== self else { return false }
        return isAncestor(of: key)
    }

    /// Whether a picture-in-picture window (video or document), or a window
    /// attached to one, holds key while this shell is the one the user was
    /// last in. The PiP is no child of this shell: a click in it takes key
    /// and main, and AppKit gives key back to it when it was the last key
    /// window as Phi returns from another app (Cmd-Tab, Dock). Other shells
    /// stay ordinary background windows, whose first click only brings them
    /// forward.
    private var pictureInPictureIsKeyOverThisShell: Bool {
        guard let key = NSApp.keyWindow, key !== self,
              BrowserWindowControllersManager.shared.activeWindowController?.window === self else {
            return false
        }
        return ChromiumLauncher.sharedInstance().bridge?.isPictureInPictureWindow?(
            PictureInPictureOnlyDesktop.attachedTo(key)) == true
    }

    /// Whether `window` is one of this shell's descendants (see
    /// `childWindowIsKey` for what those are).
    func isAncestor(of window: NSWindow) -> Bool {
        var ancestor = window.parent
        while let current = ancestor {
            if current === self { return true }
            ancestor = current.parent
        }
        return false
    }

    /// The shell and its descendants as one key-owning group: what a real
    /// browser window is to Chromium, which keeps painting a window active
    /// while one of its child widgets has focus.
    var groupOwnsKey: Bool {
        isKeyWindow || childWindowIsKey
    }

    /// The key-reclaim rule the Chromium browser window carried for adopted
    /// windows (`BrowserNativeWidgetWindow`, remote_cocoa): AppKit's
    /// `makeFirstResponder:` makes the receiving window key as a side effect
    /// when it is not, which would steal key from an open child window and
    /// break keyboard input in it. Block the call while a child is key;
    /// intentional interactions (a click, a shortcut) reclaim key explicitly
    /// in `sendEvent` first.
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if childWindowIsKey { return false }
        return super.makeFirstResponder(responder)
    }

    // MARK: - Key-change diagnostics

    /// The shell that resigned key most recently, for the next shell's
    /// become-key log line.
    private static weak var lastResignedKeyShell: ShellWindow?

    /// Session window id of the Space this shell presents, or nil while a
    /// dormant session has no Browser yet.
    private var presentedWindowId: Int? {
        (windowController as? SpaceSessionWindowController)?.windowId
    }

    /// Logs every shell key change with its caller. A long-running 2.12.0
    /// process once moved key to the oldest shell after each Cmd-W tab close
    /// (`phibrowser-cmd-w-closes-whole-shell-window-on-stable-2-12` in the
    /// company KB); stable builds cannot be attached, so the stack is the only
    /// way to name the caller. `becomeKey` runs synchronously inside
    /// `makeKeyWindow` and AppKit's own key fallback, so the stack holds the
    /// code that moved key. Remove once that cause is found and fixed.
    override func becomeKey() {
        super.becomeKey()
        let previous = Self.lastResignedKeyShell
        let previousId = previous.flatMap { $0.presentedWindowId }.map(String.init) ?? "nil"
        let eventType = NSApp.currentEvent.map { String($0.type.rawValue) } ?? "nil"
        let stack = Thread.callStackSymbols.dropFirst().prefix(16).joined(separator: "\n    ")
        AppLogInfo(
            "[ShellKey] became key windowId=\(presentedWindowId.map(String.init) ?? "nil") "
                + "previousShell=\(previous === self ? "self" : previousId) event=\(eventType)\n    \(stack)"
        )
    }

    override func resignKey() {
        endFullscreenEscape()
        super.resignKey()
        Self.lastResignedKeyShell = self
    }

    /// A key event the presented session's Chromium window is redispatching.
    ///
    /// A shortcut the page declines (⌘T with the web content focused) comes
    /// back through Chromium's `CommandDispatcher` on that hidden window,
    /// which re-sends it with `NSEvent.window` set to itself. AppKit still
    /// routes key events to the key window, this shell, so the shell hands
    /// them straight back to that window: its dispatcher recognises the
    /// second pass, skips the page, and lets the main menu (or a non-menu
    /// accelerator) run the command. Handling the pass here instead would
    /// send the event to the page a second time and loop.
    private func redispatchTarget(for event: NSEvent) -> NSWindow? {
        guard let target = commandTargetWindow, event.window === target else { return nil }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            return target
        default:
            return nil
        }
    }

    /// Mouse back/forward side buttons over a sidebar (docked or floating)
    /// switch Space; over the page they still navigate. Routed here instead
    /// of up the responder chain because the sidebar's own views swallow
    /// `otherMouseDown` rather than passing it on: the tab list's
    /// NSOutlineView and the SwiftUI hosting views (Spaces strip, rows,
    /// bottom bar) all keep it. `sendEvent` calls it for the button shape;
    /// `PhiApplication.sendEvent` calls it for the swipe shape, which it
    /// turns into page Back/Forward before any window sees it. Returns false
    /// when the pointer isn't over a sidebar, or the sidebar didn't take the
    /// event.
    @objc func routeSideButtonToSidebar(_ event: NSEvent) -> Bool {
        guard event.type == .otherMouseDown || event.type == .swipe,
              let hit = contentView?.superview?.hitTest(event.locationInWindow) else { return false }
        let surface = sequence(first: hit as NSResponder, next: { $0.nextResponder })
            .lazy.compactMap { $0 as? any SpaceSwitchBandSurface }.first
        return surface?.handleSideButtonSpaceSwitch(event) == true
    }

    /// Handle Shift-wheel before the tab list or an overflowing strip can
    /// scroll. Leave page scrolling and phased trackpad gestures to AppKit.
    func routeShiftWheelToSpaces(_ event: NSEvent, at location: NSPoint) -> Bool {
        guard event.type == .scrollWheel,
              event.modifierFlags.intersection([.shift, .command, .control, .option]) == .shift,
              event.phase.isEmpty, event.momentumPhase.isEmpty,
              let slot = shellController?.slot,
              slot.visibleController?.browserState.participatesInSpaces == true,
              let hit = contentView?.superview?.hitTest(location) else { return false }

        // AppKit can remap Shift-wheel to X. Some drivers still report Y.
        let delta = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
        guard delta != 0 else { return false }
        let step = delta < 0 ? 1 : -1
        for responder in sequence(first: hit as NSResponder, next: { $0.nextResponder }) {
            if responder is SidebarMediaHostingView { return false }
            let sidebar = responder as? any SpaceSwitchBandSurface
            guard sidebar != nil || responder is TabStripBarView else { continue }
            // Ignore further wheel steps while this switch settles.
            if slot.isSwitchAnimationInFlight { return true }
            return slot.activateAdjacentSpace(by: step) {
                sidebar?.bounceSpaceSwitchBand(forward: step > 0)
            }
        }
        return false
    }

    /// NSApp.currentEvent can still be an earlier event during nested dispatch
    /// or a direct touch hit test outside sendEvent.
    private var dispatchingEvent: NSEvent?
    var dispatchingEventType: NSEvent.EventType? { dispatchingEvent?.type }

    private var releaseFullscreenEscape: (() -> Void)?

    func endFullscreenEscape() {
        let release = releaseFullscreenEscape
        releaseFullscreenEscape = nil
        release?()
    }

    private func fullscreenEscapeSession(for event: NSEvent) -> SpaceSessionWindowController? {
        guard event.type == .keyDown, event.keyCode == 53, event.window === self,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let session = windowController as? SpaceSessionWindowController,
              session.browserState.isInFullScreenMode,
              session.browserState.focusingTab?.isInContentFullscreen != true else { return nil }
        return session
    }

    override func cancelOperation(_ sender: Any?) {
        // A text editor or other native control gets to cancel first. Only
        // replace NSWindow's own single-press exit with the browser's hold.
        if let event = dispatchingEvent, let session = fullscreenEscapeSession(for: event) {
            if event.isARepeat || releaseFullscreenEscape != nil { return }
            if let release = session.beginFullscreenEscape() {
                releaseFullscreenEscape = release
                return
            }
        }
        super.cancelOperation(sender)
    }

    override func sendEvent(_ event: NSEvent) {
        let previousEvent = dispatchingEvent
        dispatchingEvent = event
        defer { dispatchingEvent = previousEvent }
        if let target = redispatchTarget(for: event) {
            // Nothing took the second pass: the Chromium window's
            // `sendEvent` marks the redispatch unhandled and stops.
            target.sendEvent(event)
            return
        }
        if routeSideButtonToSidebar(event) { return }
        switch event.type {
        case .keyUp where event.keyCode == 53 && releaseFullscreenEscape != nil:
            endFullscreenEscape()
            return
        case .scrollWheel:
            if routeShiftWheelToSpaces(event, at: event.locationInWindow) { return }
        case .keyDown:
            // AppKit does not run performKeyEquivalent for Option-only keys;
            // Chromium treats them as key equivalents (extension commands
            // run before the page). A Chromium window synthesises that pass
            // in its own sendEvent, so the shell does the same.
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if modifiers == [.option], performKeyEquivalent(with: event) {
                return
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // macOS does not hand key back from a child window to its parent
            // on a click. Reclaim it before dispatch so the
            // `makeFirstResponder` guard does not swallow the click and tabs,
            // sidebar and page handle it at once instead of on a second try.
            // The same for a picture-in-picture window holding key over this
            // shell: AppKit would spend the click on making the shell key,
            // and the page, which does not accept the first mouse, would
            // never see it. AppKit still orders the shell front on the click.
            if childWindowIsKey || pictureInPictureIsKeyOverThisShell {
                makeKey()
            }
        default:
            break
        }
        let titlebarDoubleClick = beginTitlebarDoubleClick(event)
        super.sendEvent(event)
        if titlebarDoubleClick {
            finishTitlebarDoubleClick()
        }
    }

    /// Window origin when the second click of a bare-titlebar double-click
    /// went down. A window drag started by that click must not zoom on release.
    private var titlebarDoubleClickDownOrigin: NSPoint?
    /// True while a bare-titlebar double-click's release is inside
    /// `super.sendEvent`.
    private var isDispatchingTitlebarDoubleClick = false
    /// Whether AppKit zoomed, miniaturized or reframed the window during that
    /// dispatch — the native action (or the top-edge fill) ran on its own.
    private var appKitActedOnTitlebarDoubleClick = false

    /// Whether `location` is bare titlebar: AppKit's own hit test ends on the
    /// frame view itself, so neither Phi's content (`TitlebarTransparentView`
    /// passes empty titlebar points through) nor a traffic light takes it.
    private func isBareTitlebar(_ location: NSPoint) -> Bool {
        guard !styleMask.contains(.fullScreen),
              NSRect(origin: .zero, size: frame.size).contains(location),
              let frameView = contentView?.superview else { return false }
        return frameView.hitTest(location) === frameView
    }

    /// Tracks the second click of a bare-titlebar double-click; returns true
    /// for its release, which `finishTitlebarDoubleClick` completes once
    /// AppKit has seen it.
    private func beginTitlebarDoubleClick(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown || event.type == .leftMouseUp,
              event.clickCount == 2,
              !event.modifierFlags.contains(.control),
              isBareTitlebar(event.locationInWindow) else {
            if event.type == .leftMouseDown { titlebarDoubleClickDownOrigin = nil }
            return false
        }
        if event.type == .leftMouseDown {
            titlebarDoubleClickDownOrigin = frame.origin
            return false
        }
        defer { titlebarDoubleClickDownOrigin = nil }
        guard titlebarDoubleClickDownOrigin == frame.origin else { return false }
        isDispatchingTitlebarDoubleClick = true
        appKitActedOnTitlebarDoubleClick = false
        return true
    }

    /// macOS 27.2 no longer runs the titlebar double-click action for a
    /// window whose titlebar is transparent: the action belongs to the
    /// titlebar container's double-click recognizer, a transparent container
    /// no longer takes the hit, and the frame view the click lands on does
    /// nothing with it (PHI-1881). Run the System Settings action here when
    /// AppKit did not, the way Chromium does for its draggable regions; an OS
    /// that still handles the click natively is left to do so.
    private func finishTitlebarDoubleClick() {
        isDispatchingTitlebarDoubleClick = false
        guard !appKitActedOnTitlebarDoubleClick else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize":
            performMiniaturize(nil)
        case "None":
            break
        case "Fill":
            let fill = Selector(("_zoomFill:"))
            if responds(to: fill) {
                _ = perform(fill, with: nil)
            } else {
                performZoom(nil)
            }
        default:
            // "Maximize", or never changed in System Settings.
            performZoom(nil)
        }
    }

    private func noteWindowActionDuringTitlebarDoubleClick() {
        guard isDispatchingTitlebarDoubleClick else { return }
        appKitActedOnTitlebarDoubleClick = true
    }

    override func zoom(_ sender: Any?) {
        noteWindowActionDuringTitlebarDoubleClick()
        super.zoom(sender)
    }

    override func miniaturize(_ sender: Any?) {
        noteWindowActionDuringTitlebarDoubleClick()
        super.miniaturize(sender)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        noteWindowActionDuringTitlebarDoubleClick()
        logProgrammaticResize(to: frameRect)
        super.setFrame(frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        noteWindowActionDuringTitlebarDoubleClick()
        logProgrammaticResize(to: frameRect)
        super.setFrame(frameRect, display: displayFlag, animate: animateFlag)
    }

    /// Expanding the sidebar column makes AppKit widen the window when the
    /// page area can't give up the column's width.
    private func logProgrammaticResize(to frameRect: NSRect) {
        guard !inLiveResize, frameRect.size != frame.size else { return }
        AppLogDebug("[SidebarToggle] window frame \(frame) -> \(frameRect)")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let target = redispatchTarget(for: event) {
            return target.performKeyEquivalent(with: event)
        }
        // Phi-only shortcuts and the agent lock are intercepted here, exactly
        // where a Chromium window's command dispatcher lets the Mac side see
        // the event first (`PhiCommandDispatcherDelegate`).
        if CommandDispatcher.handleKeyEquivalent(event, window: self) {
            return true
        }
        if event.modifierFlags.contains(.command) {
            // Chromium's command dispatcher refreshes the Close Tab/Close
            // Window menu roles before matching shortcuts. The shell's
            // NSWindow path skips that dispatcher, so refresh through the
            // existing menu owner before AppKit matches the event.
            if let fileMenu = NSApp.mainMenu?.items.first(where: {
                ChromiumMainMenuRole(tag: $0.tag) == .file
            })?.submenu {
                fileMenu.delegate?.menuNeedsUpdate?(fileMenu)
            }
            // Mirror PhiCommandDispatcherDelegate's placeholder handling:
            // its WebContents consumes command equivalents without replaying
            // them. Let AppKit run the menu action instead (Cmd+W becomes
            // Close Window when no tabs remain). Plain keys still reach the
            // placeholder page.
            if (windowController as? SpaceSessionWindowController)?.browserState.isInPlaceholderMode == true {
                return false
            }
        }
        // Chromium reserves browser commands and checks extension accelerators
        // before web content. Run only that first pass on the backing browser;
        // AppKit still sends unhandled shortcuts to the real responder here.
        guard let session = windowController as? SpaceSessionWindowController else {
            return super.performKeyEquivalent(with: event)
        }
        switch session.preHandleKeyEquivalent(event) {
        case .handled: return true
        case .passToMainMenu: return false
        case .unhandled: break
        @unknown default: break
        }
        if super.performKeyEquivalent(with: event) {
            return true
        }
        // The post-responder accelerator pass only sees key-down. Defer
        // unclaimed Esc to cancelOperation so the hold also gets its key-up.
        if fullscreenEscapeSession(for: event) != nil { return false }
        // A native responder (sidebar search, address field) declined the
        // key: the pass a Chromium window runs after its view hierarchy,
        // which executes non-menu browser commands. Web content never gets
        // here: it claims the key and redispatches through `redispatchTarget`.
        switch session.postHandleKeyEquivalent(event) {
        case .handled: return true
        case .passToMainMenu, .unhandled: return false
        @unknown default: return false
        }
    }
}

/// Owns a slot's shell window and relays its AppKit lifecycle — key status,
/// fullscreen, frame changes, close — to the slot. Deliberately not an
/// `NSWindowController`: the presented session's controller takes the
/// window's `windowController` role so the responder chain and
/// `BrowserWindowControllersManager` resolve to the Space on screen.
final class ShellWindowCoordinator: NSObject, NSWindowDelegate {
    static let defaultContentSize = SpaceSessionWindowController.defaultWindowSize

    let window: ShellWindow
    private(set) weak var slot: SpaceWindowSlot?

    /// The sidebar | content split this window owns across every Space it
    /// presents.
    private(set) var split: ShellSplitViewController!

    /// Set by the slot once its sessions have drained, so the pending close
    /// that `windowShouldClose` refused can go through.
    var allowsClose = false

    /// The one traffic-light positioner of this window. Sessions come and go
    /// inside the shell; the lights belong to the window and must not move
    /// on a Space switch, so the positioner is rebuilt only when the layout
    /// mode changes (or dropped for fullscreen), never per session.
    private var trafficLightPositioner: TrafficLightPositioner?
    private var trafficLightLayout: WebContentLayout?
    /// Balanced centers the lights on the page header, whose height follows the text size.
    private var trafficLightTextSize: InterfaceTextSize?

    /// Whether the shell's key group (`ShellWindow.groupOwnsKey`) owned key
    /// at the last reconcile — the state Chromium was last told.
    private var groupOwnedKey = false
    private var keyGroupReconcileScheduled = false
    private var keyStatusObservers: [NSObjectProtocol] = []

    /// Key ownership is tracked for the shell and its descendants as one
    /// group, from AppKit's key notifications for any window in it. The
    /// shell's own delegate callbacks are not enough: every child window
    /// parented here, Chromium's included, is a window of its own, so key
    /// leaving one of THEM for another shell, a standalone Incognito or
    /// Kiosk window or another app — or coming straight back into one —
    /// never passes through the shell.
    ///
    /// Decided one turn after the notification, once AppKit has made the
    /// next window key; only a change of the group's ownership is forwarded,
    /// so key moving within the group (shell to find bar, panel to shell) is
    /// silent, as it is for a real browser window and its child widgets.
    private func observeKeyStatusChanges() {
        let center = NotificationCenter.default
        keyStatusObservers = [NSWindow.didBecomeKeyNotification,
                              NSWindow.didResignKeyNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let self, let changed = notification.object as? NSWindow,
                      changed === self.window || self.window.isAncestor(of: changed) else { return }
                MainActor.assumeIsolated { self.scheduleKeyGroupReconcile() }
            }
        }
    }

    @MainActor
    private func scheduleKeyGroupReconcile() {
        guard !keyGroupReconcileScheduled else { return }
        keyGroupReconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.keyGroupReconcileScheduled = false
            self.reconcileKeyGroup()
        }
    }

    @MainActor
    private func reconcileKeyGroup() {
        let ownsKey = window.groupOwnsKey
        guard ownsKey != groupOwnedKey else { return }
        groupOwnedKey = ownsKey
        if ownsKey {
            // Key came back through a child window (a reader or peek panel
            // clicked directly), so the shell's own become-key path did not
            // run: the native active-controller bookkeeping that menu
            // actions read (Toggle Sidebar, Bookmark This Tab) has to move
            // to this shell's presented session here as well.
            AppLogDebug("[ShellWindow] key regained through child window: \(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")")
            BrowserWindowControllersManager.shared.noteWindowBecameKey(window)
            slot?.shellGroupDidGainKey()
        } else {
            AppLogDebug("[ShellWindow] key left the shell group for: \(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")")
            slot?.shellDidResignKey()
        }
    }

    deinit {
        for observer in keyStatusObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @MainActor
    func updateTrafficLightPlacement(fullScreen: Bool) {
        let layout = WebContentLayout(browserState: (window.windowController as? SpaceSessionWindowController)?.browserState)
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
        guard trafficLightLayout != layout
                || trafficLightTextSize != textSize
                || trafficLightPositioner == nil else { return }
        trafficLightPositioner?.stop(restoringPlacement: true)
        let positioner = TrafficLightPositioner(window: window, layout: layout)
        trafficLightPositioner = positioner
        trafficLightLayout = layout
        trafficLightTextSize = textSize
        positioner.start()
    }

    init(slot: SpaceWindowSlot, frame: NSRect?) {
        self.slot = slot
        let contentRect = frame ?? Self.defaultFrame()
        window = ShellWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor.windowBackgroundColor
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Phi"
        window.isMovableByWindowBackground = true
        // Otherwise a table view rebuilds the key view loop of every row it
        // adds, forcing an extra layout of the row's SwiftUI content; when
        // the window recalculates the loop itself, it does so only on Tab.
        window.autorecalculatesKeyViewLoop = true
        window.animationBehavior = .none
        // Chromium owns session restore and the slot owns frame continuity,
        // exactly as for the adopted Chromium windows (see
        // `BrowserWindowController.adoptOwnWindow`).
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = NSSize(width: 400, height: 300)
        // The window's one split — sidebar column | page area — which every
        // presented session contributes its views to; see
        // `SpaceSessionWindowController.presentInShell`.
        split = ShellSplitViewController()
        // Sized before it becomes the content view controller: AppKit takes
        // the window's content size from the controller's view.
        split.view.frame = NSRect(origin: .zero, size: contentRect.size)
        window.contentViewController = split
        window.shellController = self
        window.delegate = self
        if frame != nil {
            window.setFrame(contentRect, display: false)
        }
        observeKeyStatusChanges()
    }

    private static func defaultFrame() -> NSRect {
        let size = defaultContentSize
        guard let screen = NSScreen.main else {
            return NSRect(origin: .zero, size: size)
        }
        let visible = screen.visibleFrame
        let fitted = fittedDefaultSize(in: visible)
        let origin = NSPoint(
            x: visible.midX - fitted.width / 2,
            y: visible.midY - fitted.height / 2
        )
        return NSRect(origin: origin, size: fitted)
    }

    /// The default window size capped to `visibleFrame`, so a first window on
    /// a small display (a 13" laptop at default scaling, a large Dock) opens
    /// whole instead of spilling under the menu bar, Dock and screen edges.
    /// Unchanged wherever the default already fits.
    static func fittedDefaultSize(in visibleFrame: NSRect,
                                  chrome: NSSize = .zero) -> NSSize {
        NSSize(
            width: min(defaultContentSize.width, visibleFrame.width - chrome.width),
            height: min(defaultContentSize.height, visibleFrame.height - chrome.height)
        )
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    /// Takes the closing shell off screen while its sessions are still being
    /// torn down; `show()` brings it back. Flushed because the hide otherwise
    /// reaches the screen only once the main thread is idle again, which is
    /// after the teardown.
    func hideAheadOfTeardown() {
        window.orderOut(nil)
        CATransaction.flush()
    }

    /// Takes the closing shell off screen for good, ahead of the teardown
    /// `closeForTeardown(afterFullscreenTransition:)` still has to finish.
    func hideForTeardown() {
        allowsClose = true
        window.delegate = nil
        hideAheadOfTeardown()
    }

    // The slot drops the shell when its last session drains. AppKit's delegate
    // is weak, so keep it alive until the transition settles or the window closes.
    private var pendingFullscreenClose: ShellWindowCoordinator?

    /// Closing a fullscreen page can start a native exit as its Browser goes
    /// away. Closing the NSWindow mid-animation can leave an empty window.
    func closeForTeardown(afterFullscreenTransition: Bool) {
        if afterFullscreenTransition {
            slot = nil
            pendingFullscreenClose = self
            return
        }
        allowsClose = true
        window.delegate = nil
        split.windowWillClose()
        window.close()
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if pendingFullscreenClose != nil { return false }
        if allowsClose { return true }
        guard let slot else { return true }
        // A user close of the shell is a window-driven close of the whole
        // slot: every session is closed through Chromium first, and the shell
        // goes once the last one is gone.
        return slot.shellRequestedClose()
    }

    func windowWillClose(_ notification: Notification) {
        pendingFullscreenClose = nil
        split.windowWillClose()
        slot?.shellDidClose()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        BrowserWindowControllersManager.shared.noteWindowBecameKey(window)
        // The shell itself becoming key re-presents (and so activates) the
        // session synchronously; the group observer then has nothing to add.
        groupOwnedKey = true
        slot?.shellDidBecomeKey()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        slot?.shellFullScreenWillChange(isFullScreen: true)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        window.endFullscreenEscape()
        slot?.shellFullScreenWillChange(isFullScreen: false)
    }

    private func finishFullscreenTransition(failed: Bool = false) {
        if pendingFullscreenClose != nil {
            pendingFullscreenClose = nil
            closeForTeardown(afterFullscreenTransition: false)
        } else if failed {
            slot?.shellFullScreenDidFail()
        } else {
            slot?.shellFullScreenDidSettle()
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        finishFullscreenTransition()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        finishFullscreenTransition()
    }

    /// A will-enter that never lands: AppKit cancels or fails the transition
    /// without a will-exit, so the state the will-enter promised is settled
    /// here from the window's actual style mask.
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        finishFullscreenTransition(failed: true)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        finishFullscreenTransition(failed: true)
    }

    func windowDidResize(_ notification: Notification) {
        slot?.shellFrameDidChange()
    }

    func windowDidMove(_ notification: Notification) {
        slot?.shellFrameDidChange()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        slot?.shellDidDeminiaturize()
    }
}
