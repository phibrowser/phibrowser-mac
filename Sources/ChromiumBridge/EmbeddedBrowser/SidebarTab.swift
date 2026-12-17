// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
#if !EMBEDDED_BROWSER_TEST
import AppKit
#endif
import Combine

@MainActor
final class SidebarTab {
    enum Origin { case borrowed, created, temporary }
    let origin: Origin
    let id: UUID
    let request: SidebarCommand
    let owner: String
    let profile: String
    let space: Space
    let storeID: UUID
    weak var slot: SpaceWindowSlot?
    let deadline = ContinuousClock.now + .seconds(10)
    var windowID: Int?
    weak var createdWindow: NSWindow?
    private weak var preparedTab: Tab?
    private enum Presentation {
        case opening, attached(EmbeddedTabHost), parked, finished
    }
    private var presentation = Presentation.opening
    var menu: SidebarMenu?
    weak var filePanel: NSSavePanel?
    var panelChanges: AnyCancellable?

    func cancelPanel() {
        let current = filePanel
        filePanel = nil
        panelChanges = nil
        current?.cancel(nil)
    }

    func ownsMenuSource(_ source: NSView) -> Bool {
        guard hosted != nil, let view = originalView, let window = originalWindow,
              source.window === window, view.window === window else { return false }
        // Never accept a shared window root. The original direct host
        // is the only ancestor dedicated to this view.
        return source === view || source.isDescendant(of: view) ||
            (source === originalContainer && view.superview === source)
    }

    func performMenu(_ request: SidebarCommand, tab: Tab) -> Bool {
        guard let menu, request.menuID == menu.id else { return false }
        self.menu = nil // Consume before Chromium can synchronously re-enter.
        guard menu.deadline > .now, let source = menu.source, ownsMenuSource(source),
              let action = request.menuCommand,
              !AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tab.guid) else { return false }
        if action == "consume" || action == "cancel" {
            // Athena validates its local actions here before dispatching them.
            menu.perform("cancel")
            return action == "consume"
        }
        guard menu.commands.contains(action) else { return false }
        menu.perform(action as NSString)
        return true
    }

    var target: String?
    private(set) var usedServices = Set<UUID>()
    private weak var originalView: NSView?
    private weak var originalContainer: NSView?
    private weak var originalWindow: NSWindow?
    private var carrier: AthenaTabCarrier?
    var hosted: EmbeddedTabHost? {
        if case .attached(let page) = presentation { return page }
        return nil
    }
    var parked: Bool {
        if case .parked = presentation { return true }
        return false
    }
    weak var controller: BrowserWindowController?
    weak var original: Tab?

    init(id: UUID, request: SidebarCommand, owner: String, profile: String, space: Space, storeID: UUID) {
        self.id = id
        self.request = request
        origin = request.operation == .accept ? .borrowed : (ApplicationState.isTemporarySpace ? .temporary : .created)
        self.owner = owner
        self.profile = profile
        self.space = space
        self.storeID = storeID
        usedServices.insert(id)
    }

    static func profiles() -> [PhiBrowserProfile] {
        guard let profiles = ProfileManager.readProfiles() else { return [] }
        return ProfileManager.userAssignableProfiles(in: profiles)
    }

    static func catalog() -> [(space: Space, name: String, incognito: Bool)] {
        let manager = SpaceManager.shared
        guard manager.acceptsStoreAction() else { return [] }
        let profiles = profiles()
        return manager.spaces.compactMap { space in
            if SpaceManager.isIncognitoSpaceId(space.spaceId) {
                guard space.profileId == SpaceManager.incognitoProfileId else { return nil }
                return (space, space.name, true)
            }
            guard !space.isAnyAgentSpace, let match = profiles.first(where: {
                $0.profileId.utf8.elementsEqual(space.profileId.utf8)
            }) else { return nil }
            return (space, match.displayName, false)
        }
    }

    func permitted() -> Bool {
        let manager = SpaceManager.shared
        return manager.acceptsStoreAction(from: storeID) && space.profileId.utf8.elementsEqual(profile.utf8)
            && Self.catalog().contains { $0.space === space && $0.incognito == request.incognito }
    }

    var browserType: ChromiumBrowserType { request.incognito ? .incognitoSpace : .normal }
    var borrowed: Bool { origin == .borrowed }

    func spawn() -> Bool {
        guard case .opening = presentation else { return false }
        guard windowID == nil, permitted(), let url = request.url, let bridge = ChromiumLauncher.sharedInstance().bridge
        else { return false }
        let manager = SpaceManager.shared
        let created = manager.createSlot(initialSpaceId: space.spaceId)
        slot = created
        guard let result = created.spawnSidebarBrowser(space: space, bridge: bridge),
              let number = result["windowId"] as? NSNumber, number.intValue > 0,
              let window = result["window"] as? NSWindow else {
            manager.reclaimMintedSlot(created, mintedForThisAttempt: true)
            return false
        }
        guard let actual = result["profileId"] as? String, actual.utf8.elementsEqual(profile.utf8),
              (result["windowType"] as? NSNumber)?.uintValue == browserType.rawValue,
              bridge.createNewTabStrictly(withUrl: url, windowId: number.int64Value, focusAfterCreate: true) else {
            window.close()
            return false
        }
        windowID = number.intValue
        createdWindow = window
        return true
    }

    func candidate() -> Tab? {
        guard let windowID, let current = BrowserWindowControllersManager.shared.controller(for: windowID),
              current.browserType == browserType, current.windowId == windowID,
              let slot, current.slot === slot, current.spaceId.utf8.elementsEqual(space.spaceId.utf8),
              current.browserState.spaceId.utf8.elementsEqual(space.spaceId.utf8),
              current.profileId.utf8.elementsEqual(profile.utf8),
              controller == nil || controller === current else { return nil }
        let state = current.browserState
        guard state.isIncognito == request.incognito, !state.isAgentSpace, !state.isKioskWindow,
              state.profileId.utf8.elementsEqual(profile.utf8),
              state.contentSurfaceView == nil || PhiSupportsPairedSurface(),
              let tab = controller == nil ? state.focusingTab : original,
              tab.guid >= 0, tab.windowId == windowID,
              state.tabs.contains(where: { $0 === tab }),
              tab.profileId.map({ $0.utf8.elementsEqual(profile.utf8) }) ?? true,
              !tab.devToolsAttached, (hosted != nil || parked || !tab.isInContentFullscreen),
              !state.splits.contains(where: { $0.tabIds.contains(tab.guid) }),
              let url = tab.url, SidebarCommand.http(url) || (request.url == "about:blank" && url == "about:blank")
        else { return nil }
        return tab
    }

    #if ATHENA_LIVE_QA
    private var previousStatus = ""
    func report(_ event: String = "mount") {
        guard CommandLine.arguments.dropFirst().first == "--athena-live-check" else { return }
        let manager = BrowserWindowControllersManager.shared
        let current = windowID.flatMap { manager.controller(for: $0) }
        let state = current?.browserState
        let tab = state?.focusingTab
        let view = tab?.webContentView
        let container = view?.superview as? WebContentHostView
        var status = "SidebarQA windows=\(manager.getAllWindows().count) created=\(windowID != nil)" +
            " registered=\(current != nil) type=\(current?.browserType == browserType)" +
            " profile=\(current?.profileId == profile) incognito=\(state?.isIncognito == request.incognito)" +
            " presented=\(current?.isPresentedOrLegacy == true) visible=\(current?.window?.isVisible == true)" +
            " tabs=\(state?.tabs.count ?? 0) focused=\(tab != nil) eligible=\(candidate() != nil)" +
            " shared=\(state?.contentSurfaceView != nil) target=\(tab?.webContentWrapper?.devToolsTargetId != nil)" +
            " native=\(view != nil) mounted=\(view?.window != nil) container=\(container != nil)" +
            " paused=\(container?.isFrameSyncPaused == true) hidden=\(view?.isHidden == true)" +
            " autoresize=\(view?.translatesAutoresizingMaskIntoConstraints == true) attached=\(hosted != nil)"
        status += " event=\(event) window=\(windowID ?? 0) permitted=\(permitted())"
        status += " sameController=\(current === controller) sameSlot=\(current?.slot === slot)"
        status += " sameSpace=\(current?.spaceId == space.spaceId) sameTab=\(original === tab)"
        if let hosted {
            status += " sameView=\(view === hosted.view) sameHost=\(container === hosted.container)"
            status += " sameWindow=\(view?.window === hosted.window) sameTarget=\(tab?.webContentWrapper?.devToolsTargetId == hosted.request.targetId)"
            status += " connected=\(PhiPairedViewConnected(hosted.session))"
            if let view { status += " lease=\(hosted.lease.matches(view))" }
        }
        if previousStatus != status {
            previousStatus = status
            FileHandle.standardError.write(Data((status + "\n").utf8))
        }
    }
    #endif

    func attach() -> Bool {
        guard case .opening = presentation else { return false }
        #if ATHENA_LIVE_QA
        defer { report() }
        #endif
        guard let windowID, let tab = candidate(), let size = request.size,
              let current = BrowserWindowControllersManager.shared.controller(for: windowID),
              (borrowed ? original === tab : current.browserState.tabs.count == 1),
              let target = tab.webContentWrapper?.devToolsTargetId,
              self.target == nil || self.target == target,
              !target.isEmpty else { return false }
        // A never-shown shell misses AppKit's appearance callback. Use
        // the existing off-screen restore path once, while this exact
        // tab is focused, then allow a layout pass before lending it.
        guard let session = current as? SpaceSessionWindowController,
              session.isPresentedOrLegacy, let view = tab.webContentView else { return false }
        if view.window == nil && preparedTab !== tab {
            preparedTab = tab
            session.mainSplitViewController.phiHandleRestoreFromMinimized()
            session.mainSplitViewController.view.layoutSubtreeIfNeeded()
            return false
        }
        guard view.window != nil, view.window === session.window else { return false }
        let loan = borrowed ? AthenaTabCarrier(page: view) : nil
        if borrowed && loan == nil { return false }
        // Roll back a failed native attachment before retrying it.
        defer {
            if carrier == nil { loan?.releasePage(restoreHere: true) }
        }
        if request.initiallyParked {
            guard !WebContentHostView.isRemotelyPresented(view) else { return false }
            presentation = .parked
        } else {
            let preview = EmbeddedViewRequest(selectionId: nil, attachmentId: id, targetId: target,
                                         profileId: profile, runnerPid: nil, driverPid: nil,
                                         serviceName: request.service, width: size.0, height: size.1)
            guard let page = EmbeddedTabHost(request: preview, requester: owner, driver: "", tab: tab) else { return false }
            presentation = .attached(page)
        }
        controller = current
        original = tab
        originalView = view
        originalContainer = view.superview
        originalWindow = view.window
        self.target = target
        if let loan {
            carrier = loan
            tab.isLentToAthena = true
            let state = current.browserState
            state.updateNormalTabs()
            Self.selectLocalTab(in: current, replacing: tab)
        }
        return true
    }

    // A loan changes the tab strip, never the visibility of a shared shell.
    // A later Cmd-W can also leave Chromium selecting the borrowed tab.
    static func selectLocalTab(in controller: BrowserWindowController, replacing lent: Tab) {
        let state = controller.browserState
        guard lent.isLentToAthena, let index = state.tabs.firstIndex(where: { $0 === lent }) else { return }
        let right = state.tabs[(index + 1)...].first { !$0.isLentToAthena }
        let left = state.tabs[..<index].last { !$0.isLentToAthena }
        if let next = right ?? left {
            next.webContentWrapper?.setAsActiveTab()
            state.focusTabWithTabId(next.guid)
            return
        }
        guard let slot = controller.slot, !slot.isAthenaSidebarHidden, !slot.isTearingDown,
              !state.athenaNewTabPending else { return }
        state.athenaNewTabPending = true
        // Leave Chromium's active-tab callback before mutating its tab strip.
        DispatchQueue.main.async { [weak controller, weak slot] in
            guard let controller else { return }
            let state = controller.browserState
            guard let slot, controller.slot === slot, !slot.isAthenaSidebarHidden, !slot.isTearingDown,
                  BrowserWindowControllersManager.shared.controller(for: controller.windowId) === controller,
                  state.athenaNewTabPending, !state.tabs.isEmpty, state.tabs.allSatisfy(\.isLentToAthena),
                  ChromiumLauncher.sharedInstance().bridge?.createNewTabStrictly(
                    withUrl: "chrome://newtab/", windowId: Int64(controller.windowId), focusAfterCreate: true
                  ) == true else {
                state.athenaNewTabPending = false
                return
            }
            // Keep the request pending until the new tab enters the local model.
        }
    }

    func current() -> Tab? {
        guard let tab = candidate(), original === tab, let target, let controller,
              let window = originalWindow,
              controller.window === (carrier?.sourceWindow ?? window),
              tab.webContentWrapper?.devToolsTargetId == target else { return nil }
        // A parked tab may be unmounted when its foreground child opens.
        // Keep the exact model and Chromium target, never a replacement.
        if parked && carrier == nil && controller.browserState.focusingTab !== tab { return tab }
        guard let view = originalView, let container = originalContainer,
              tab.webContentView === view, view.window === window,
              view.superview === container else { return nil }
        switch presentation {
        case .opening, .finished: return nil
        case .attached(let page): return page.matches(tab) ? tab : nil
        case .parked:
            guard borrowed || !window.isVisible, !view.isHiddenOrHasHiddenAncestor,
                  !WebContentHostView.isRemotelyPresented(view) else { return nil }
            return tab
        }
    }

    func park(_ tab: Tab) -> Bool {
        menu = nil
        cancelPanel()
        if parked { return current() === tab }
        guard let page = hosted, borrowed || originalWindow?.isVisible == false,
              page.restore(sameTab: true, activate: false) else { return false }
        presentation = .parked
        return current() === tab
    }

    func resume(_ tab: Tab, command: SidebarCommand) -> Bool {
        guard parked, let target, let size = command.size, let serviceID = command.newServiceID,
              usedServices.insert(serviceID).inserted else { return false }
        if carrier == nil, let controller, controller.browserState.focusingTab !== tab {
            controller.browserState.focusTabWithTabId(tab.guid)
            guard controller.browserState.focusingTab === tab else { return false }
            if let session = controller as? SpaceSessionWindowController {
                session.mainSplitViewController.phiHandleRestoreFromMinimized()
                session.mainSplitViewController.view.layoutSubtreeIfNeeded()
            }
            guard let view = tab.webContentView, view === originalView,
                  view.window === originalWindow else { return false }
            originalContainer = view.superview
        }
        // The pipe receives a new one-shot rendezvous name. The page,
        // its authenticated socket and its public attachment ID stay put.
        let next = EmbeddedViewRequest(selectionId: nil, attachmentId: serviceID, targetId: target,
                                  profileId: profile, runnerPid: nil, driverPid: nil,
                                  serviceName: command.service, width: size.0, height: size.1)
        guard let page = EmbeddedTabHost(request: next, requester: owner, driver: "", tab: tab) else { return false }
        presentation = .attached(page)
        return current() === tab
    }

    func result(_ tab: Tab, state: String? = nil, menuPerformed: Bool? = nil) -> String {
        let drives = AgentUserSpaceDriveRegistry.shared
        let driven = drives.isDriven(tabId: tab.guid)
        let awaiting = !driven && !drives.isReclaimedWithDriver(tabId: tab.guid) && drives.isReclaimed(tabId: tab.guid)
        let reclaimed = !driven && (awaiting || drives.isReclaimedWithDriver(tabId: tab.guid))
        var fields: [String: Any] = ["attachmentId": id.uuidString.lowercased(), "profileId": profile, "spaceId": space.spaceId,
                         "mode": request.incognito ? "incognito" : "regular",
                         "state": state ?? (parked ? "parked" : "attached"),
                         "tabId": tab.guid, "windowId": tab.windowId, "themeColor": Self.themeColor(space),
                         "agentDriven": driven, "agentReclaimed": reclaimed, "agentAwaitingAuthorization": awaiting,
                         "url": tab.url ?? "", "title": String(tab.title.prefix(512)),
                         "canGoBack": tab.canGoBack, "canGoForward": tab.canGoForward, "loading": tab.isLoading]
        if let menuPerformed { fields["menuPerformed"] = menuPerformed }
        return SidebarCommand.encode(fields)
    }

    static func themeColor(_ space: Space) -> String {
        let raw = space.colorHex.lowercased()
        let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard hex.count == 6 && hex.allSatisfy({ $0.isHexDigit }) else { return "#808080" }
        return "#" + hex
    }

    @discardableResult
    func finish(activate: Bool, hasSibling: Bool = false) -> Bool {
        // Release ownership before AppKit or Chromium can synchronously
        // re-enter. A late callback cannot attach this tab again.
        let wasParked = parked
        let previousHost = hosted
        presentation = .finished
        menu = nil
        cancelPanel()
        guard let windowID else { return false }
        self.windowID = nil
        let window = BrowserWindowControllersManager.shared.controller(for: windowID)
        let tab = original
        if carrier == nil && wasParked && activate, let tab, window === controller {
            window?.browserState.focusTabWithTabId(tab.guid)
        }
        let same = window === controller && tab != nil &&
            window?.browserState.tabs.contains(where: { $0 === tab }) == true
        let sameView = same && (carrier != nil || window?.browserState.focusingTab === tab)
        let restored = wasParked || previousHost?.restore(sameTab: sameView, activate: false) == true
        if borrowed {
            // Even a lost remote channel must release the local loan.
            // Never close, replace or navigate a tab the user lent us.
            let stillFocused = same && window?.browserState.focusingTab === tab
            carrier?.releasePage(restoreHere: stillFocused)
            carrier = nil
            tab?.isLentToAthena = false
            controller?.browserState.updateNormalTabs()
            if let slot, slot.isAthenaSidebarHidden {
                // A child can close itself before the socket disappears.
                // Its host still needs a terminal ownership decision.
                guard let window, window === controller, window.slot === slot else { return false }
                return finishHidden(window, owned: same ? tab : nil, activate: activate,
                                    restored: restored, hasSibling: hasSibling)
            }
            guard same, let tab, let window else { return false }
            if activate {
                guard ApplicationState.promoteAthenaBrowser() else { return false }
                if let session = window as? SpaceSessionWindowController, !session.isPresentedOrLegacy {
                    slot?.presentRequestedSession(session)
                }
                if !stillFocused {
                    tab.webContentWrapper?.setAsActiveTab()
                    window.browserState.focusTabWithTabId(tab.guid)
                }
                window.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                if !AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tab.guid),
                   let view = tab.webContentView, view.window === window.window {
                    window.window?.makeFirstResponder(view)
                }
            }
            return restored
        }
        guard let slot, slot.isAthenaSidebarHidden else { return false }
        guard let window else {
            if controller == nil { createdWindow?.close() }
            return false
        }
        guard window.slot === slot, window.lifecycleWindow === createdWindow,
              createdWindow != nil else { return false }
        return finishHidden(window, owned: same ? tab : nil, activate: activate,
                            restored: restored, hasSibling: hasSibling)
    }

    private func finishHidden(_ window: BrowserWindowController, owned: Tab?, activate: Bool,
                              restored: Bool, hasSibling: Bool) -> Bool {
        guard let slot, slot.isAthenaSidebarHidden else { return false }
        let others = window.browserState.tabs.filter { $0 !== owned }
        if hasSibling {
            owned?.webContentWrapper?.close()
            return !activate && restored && owned != nil
        }
        if let session = window as? SpaceSessionWindowController,
           (activate && restored && owned != nil) ||
           (!others.isEmpty && (target != nil || others.count > 1)),
           slot.returnSidebarSession(session) {
            // A missed offer or an external insertion may own a real tab
            // outside sidebarTabs. Preserve it in its original profile.
            if !activate {
                owned?.webContentWrapper?.close()
            } else if let owned {
                if window.browserState.focusingTab !== owned {
                    owned.webContentWrapper?.setAsActiveTab()
                    window.browserState.focusTabWithTabId(owned.guid)
                }
                if !AgentUserSpaceDriveRegistry.shared.isDriven(tabId: owned.guid),
                   let view = owned.webContentView { session.window?.makeFirstResponder(view) }
            }
            return restored && owned != nil
        }
        // Closing just the last tab seeds a replacement New Tab. Retire
        // only the exact empty or single-page private browser.
        guard others.isEmpty || (target == nil && others.count == 1) else { return false }
        ChromiumLauncher.sharedInstance().bridge?.markWindowRecordsNothing(onClose: Int64(window.windowId))
        window.closeChromiumWindow()
        return !activate && restored && owned != nil
    }
}
