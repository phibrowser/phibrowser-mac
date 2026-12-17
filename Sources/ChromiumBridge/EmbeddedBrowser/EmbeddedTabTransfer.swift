// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
#if !EMBEDDED_BROWSER_TEST
import AppKit
#endif

extension EmbeddedBrowserSession {
    @MainActor
    final class SidebarExchange {
        weak var watcher: AgentDirectConnection?
        var offers: [UUID: Offer] = [:]
        var requests: [UUID: Related] = [:]

        struct Offer {
            weak var tab: Tab?
            weak var controller: BrowserWindowController?
            let space: Space
            let target: String
            let store: UUID
            let watcher: String
            let expires = ContinuousClock.now + .seconds(15)
        }

        struct Related {
            weak var requester: AgentDirectConnection?
            weak var parent: SidebarTab?
            let watcher: String
            let clientID: Int
            let url: String
            var child: UUID?
        }

        func disconnected(_ owner: String) {
            if watcher?.id == owner {
                watcher = nil
                NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            }
            offers = offers.filter { $0.value.watcher != owner }
            for (key, request) in requests where request.requester?.id == owner || request.watcher == owner {
                fail(key)
            }
        }

        func fail(_ key: UUID) {
            guard let request = requests.removeValue(forKey: key) else { return }
            request.requester?.sendError(clientId: request.clientID, error: "browser_unavailable")
        }
    }

    // Local Chromium delegate callbacks only. Never expose a source or
    // DevTools WebContents through the sidebar protocol. A window can have
    // multiple parked tabs, so only the exact active attachment can qualify.
    func sidebarInspectionTab(windowID: Int, tabID: Int) -> Tab? {
        guard let page = sidebarTabs.values.first(where: {
            $0.windowID == windowID && $0.original?.guid == tabID && $0.hosted != nil
        }), page.permitted(), let tab = page.current(), tab.guid == tabID else { return nil }
        return tab
    }

    func sidebarSourceOwner(windowID: Int, url: String, openerID: Int?) -> Tab? {
        guard url.hasPrefix("view-source:") else { return nil }
        let source = String(url.dropFirst("view-source:".count))
        guard SidebarCommand.http(source) else { return nil }
        let matches = sidebarTabs.values.compactMap { page -> Tab? in
            guard page.windowID == windowID, page.hosted != nil, page.permitted(),
                  let tab = page.current(), openerID == nil || openerID == tab.guid,
                  tab.url?.utf8.elementsEqual(source.utf8) == true else { return nil }
            return tab
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func canOfferToAthena(_ tab: Tab) -> Bool {
        guard let watcher = sidebarExchange.watcher, channel.isLive(connectionId: watcher.id),
              !sidebarTabs.values.contains(where: { $0.original === tab }),
              let target = tab.webContentWrapper?.devToolsTargetId, !target.isEmpty,
              !channel.hasPreview(target: target), !tab.isInContentFullscreen, !tab.devToolsAttached,
              let controller = BrowserWindowControllersManager.shared.controller(for: tab.windowId),
              controller.browserState.focusingTab === tab, controller.slot != nil,
              !tab.isPinnedOrInDB, tab.groupToken == nil,
              !controller.browserState.splits.contains(where: { $0.tabIds.contains(tab.guid) }),
              !controller.browserState.isAgentSpace, !controller.browserState.isKioskWindow,
              let url = tab.url, SidebarCommand.http(url) else { return false }
        return true
    }

    func offerToAthena(_ tab: Tab, parentTabID: Int? = nil) {
        guard canOfferToAthena(tab), let watcher = sidebarExchange.watcher,
              let target = tab.webContentWrapper?.devToolsTargetId,
              let controller = BrowserWindowControllersManager.shared.controller(for: tab.windowId),
              let store = SpaceManager.shared.storeIdentifier,
              let choice = SidebarTab.catalog().first(where: {
                  $0.space.spaceId == controller.spaceId && $0.space.profileId == controller.profileId &&
                  $0.incognito == controller.browserState.isIncognito
              }) else { return }
        let token = UUID()
        sidebarExchange.offers = sidebarExchange.offers.filter {
            $0.value.tab != nil && $0.value.tab !== tab && $0.value.expires > .now
        }
        guard sidebarExchange.offers.count < 32 else { return }
        sidebarExchange.offers[token] = .init(tab: tab, controller: controller, space: choice.space,
                                              target: target, store: store, watcher: watcher.id)
        var payload: [String: Any] = [
            "offerId": token.uuidString.lowercased(), "tabId": tab.guid, "windowId": tab.windowId,
            "profileId": controller.profileId, "spaceId": controller.spaceId,
            "mode": choice.incognito ? "incognito" : "regular",
            "reason": parentTabID == nil ? "control" : "child",
            "url": tab.url ?? "", "title": String(tab.title.prefix(512))
        ]
        if let parentTabID { payload["parentTabId"] = parentTabID }
        watcher.sendEvent(type: SidebarCommand.prefix + "offer", payloadJson: SidebarCommand.encode(payload))
        AppLogInfo("[AthenaSidebar] offer=\(token) tab=\(tab.guid) window=\(tab.windowId)")
    }

    /// A foreground insertion with no Athena owner must not unmount a
    /// live surface. A real child parks its opener before this callback.
    /// Leave the tab-strip mutation before moving the unrelated tab using
    /// Chromium's existing same-profile window move.
    func divertUnexpectedFocus(_ tab: Tab, in controller: BrowserWindowController) -> Bool {
        guard let slot = controller.slot, slot.isAthenaSidebarHidden,
              let page = sidebarTabs.values.first(where: {
                  $0.controller === controller && !$0.borrowed && $0.hosted != nil
              }), let original = page.original, original !== tab,
              controller.browserState.focusingTab === original,
              !sidebarTabs.values.contains(where: { $0.original === tab }) else { return false }
        DispatchQueue.main.async { [weak self, weak controller, weak tab, weak page] in
            guard let self, let controller, let tab, let page,
                  self.sidebarTabs[page.owner] === page, page.hosted != nil,
                  controller.slot === slot, slot.isAthenaSidebarHidden, !slot.isTearingDown,
                  page.original === original, page.permitted(),
                  controller.browserState.tabs.contains(where: { $0 === original }),
                  controller.browserState.tabs.contains(where: { $0 === tab }),
                  !self.sidebarTabs.values.contains(where: { $0.original === tab }),
                  let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
            original.webContentWrapper?.setAsActiveTab()
            bridge.moveTabsToNewWindow(withWindowId: Int64(controller.windowId),
                                       tabIds: [NSNumber(value: tab.guid)])
        }
        return true
    }

    // Called before the foreground-tab notification can unmount its
    // opener. A browser-created child must carry a real opener identity.
    func sidebarChildCreated(_ child: Tab, openerID: Int, foreground: Bool) {
        guard let parent = sidebarTabs.values.first(where: { $0.original?.guid == openerID }),
              let opener = parent.original, parent.permitted(), child !== opener,
              child.windowId == opener.windowId, child.guid >= 0,
              let watcher = sidebarExchange.watcher, channel.isLive(connectionId: watcher.id) else { return }
        if foreground && !parent.parked && !parent.park(opener) { return }
        // Registration of the new tab and its target follows this callback.
        let deadline = ContinuousClock.now + .seconds(3)
        func offerWhenReady() {
            guard sidebarTabs[parent.owner] === parent, parent.permitted(),
                  sidebarExchange.watcher === watcher,
                  child.windowId == opener.windowId, ContinuousClock.now < deadline else { return }
            if canOfferToAthena(child) {
                offerToAthena(child, parentTabID: openerID)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { offerWhenReady() }
        }
        DispatchQueue.main.async { offerWhenReady() }
    }

    func acceptOffer(_ command: SidebarCommand, client: AgentDirectConnection, id: UUID) -> SidebarTab? {
        guard let key = command.offerID, let offer = sidebarExchange.offers[key],
              let watcher = sidebarExchange.watcher, watcher.id == offer.watcher,
              let pid = client.agentPid, pid == watcher.agentPid, offer.expires > .now,
              let tab = offer.tab, let controller = offer.controller,
              let slot = controller.slot, tab.webContentWrapper?.devToolsTargetId == offer.target,
              canOfferToAthena(tab) else { return nil }
        sidebarExchange.offers[key] = nil
        var request = command
        request.incognito = controller.browserState.isIncognito
        let page = SidebarTab(id: id, request: request, owner: client.id, profile: controller.profileId,
                              space: offer.space, storeID: offer.store)
        page.controller = controller
        page.slot = slot
        page.windowID = controller.windowId
        page.original = tab
        page.target = offer.target
        guard page.permitted(), page.candidate() === tab else { return nil }
        AppLogInfo("[AthenaSidebar] accepted=\(key) attachment=\(id) tab=\(tab.guid)")
        return page
    }

    func openRelated(_ driver: AgentDirectConnection, clientID: Int, fields: [String: Any]) {
        func fail() { driver.sendError(clientId: clientID, error: "browser_unavailable") }
        guard fields.count == 2, let parentID = SidebarCommand.integer(fields["parentTabId"]),
              let url = fields["url"] as? String, SidebarCommand.http(url) || url == "about:blank",
              !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: parentID) else { return fail() }
        guard let parent = sidebarTabs.values.first(where: { $0.original?.guid == parentID }) else {
            guard let controller = BrowserWindowControllersManager.shared.getAllWindows().first(where: { controller in
                controller.browserState.tabs.contains(where: { $0.guid == parentID && $0.windowId == controller.windowId })
            }), !controller.browserState.isAgentSpace, !controller.browserState.isKioskWindow,
                  SidebarTab.catalog().contains(where: {
                      $0.space.spaceId == controller.spaceId && $0.space.profileId == controller.profileId
                  }) else { return fail() }
            driver.sendResult(clientId: clientID, responseJson: SidebarCommand.encode([
                "sidebar": false, "parentTabId": parentID, "windowId": controller.windowId,
                "profileId": controller.profileId, "spaceId": controller.spaceId]))
            return
        }
        guard parent.permitted(), let tab = parent.current(), tab.guid == parentID,
              let watcher = sidebarExchange.watcher, channel.isLive(connectionId: watcher.id),
              driver.athenaDriver == nil || driver.athenaDriver?.host == watcher.agentPid,
              sidebarExchange.requests.count < 32 else { return fail() }
        let key = UUID()
        sidebarExchange.requests[key] = .init(requester: driver, parent: parent, watcher: watcher.id,
                                               clientID: clientID, url: url)
        watcher.sendEvent(type: SidebarCommand.prefix + "openRelated", payloadJson: SidebarCommand.encode([
            "requestId": key.uuidString.lowercased(), "parentTabId": parentID, "url": url,
            "windowId": tab.windowId, "profileId": parent.profile, "spaceId": parent.space.spaceId,
            "mode": parent.request.incognito ? "incognito" : "regular"]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.sidebarExchange.fail(key) }
    }

    func validateRelated(_ child: SidebarTab, client: AgentDirectConnection) -> Bool {
        guard let key = child.request.requestID else { return true }
        guard let pending = sidebarExchange.requests[key], pending.child == nil,
              let watcher = sidebarExchange.watcher, watcher.id == pending.watcher,
              let host = client.agentPid, host == watcher.agentPid,
              let driver = pending.requester, channel.isLive(connectionId: driver.id),
              let parent = pending.parent, sidebarTabs[parent.owner] === parent, parent.permitted(),
              let tab = parent.current(), !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: tab.guid),
              parent.space === child.space, parent.profile == child.profile,
              parent.request.incognito == child.request.incognito, pending.url == child.request.url else { return false }
        sidebarExchange.requests[key]?.child = child.id
        return true
    }

    func completeRelated(_ child: SidebarTab, tab: Tab) {
        guard let key = child.request.requestID, let pending = sidebarExchange.requests[key],
              pending.child == child.id else { return }
        guard let parent = pending.parent, sidebarTabs[parent.owner] === parent, parent.permitted(),
              let original = parent.current(), !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: original.guid)
        else { return sidebarExchange.fail(key) }
        sidebarExchange.requests[key] = nil
        pending.requester?.sendResult(clientId: pending.clientID, responseJson: SidebarCommand.encode([
            "sidebar": true, "tabId": tab.guid, "windowId": tab.windowId,
            "profileId": child.profile, "spaceId": child.space.spaceId, "parentTabId": original.guid]))
        AppLogInfo("[AthenaSidebar] related=\(key) parent=\(original.guid) child=\(tab.guid)")
    }
}

@MainActor
enum EmbeddedTabReturn {
    static func permits(_ slot: SpaceWindowSlot, _ controller: SpaceSessionWindowController) -> Bool {
        slot.isAthenaSidebarHidden && slot.windowsBySpaceId[controller.spaceId] === controller &&
            slot.visibleController === controller && ApplicationState.promoteAthenaBrowser()
    }
}
