// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
#if !EMBEDDED_BROWSER_TEST
import AppKit
#endif

/// Owns the tabs lent over authenticated connections. All changes to a
/// Space, native attachment or presentation request run on the main actor.
@MainActor
final class EmbeddedBrowserSession {
    unowned let channel: AgentDirectChannelRegistry
    private(set) var returnedTemporarySpace = false
    private(set) var sidebarTabs: [String: SidebarTab] = [:]
    let sidebarExchange = SidebarExchange()
    private var pendingSidebarSpaces: [String: (id: String, store: UUID)] = [:]
    private var presentation: EmbeddedPresentation?

    init(channel: AgentDirectChannelRegistry) {
        self.channel = channel
        presentation = EmbeddedPresentation(self)
    }

    func owns(target: String, service: UUID? = nil) -> Bool {
        sidebarTabs.values.contains { page in
            page.target == target || service.map(page.usedServices.contains) == true
        }
    }

    func disconnect(_ id: String) {
        sidebarExchange.disconnected(id)
        #if ATHENA_LIVE_QA
        sidebarTabs[id]?.report("socket-closed")
        #endif
        if let page = sidebarTabs.removeValue(forKey: id) { retire(page) }
        abandonSidebarCreation(id)
    }

    private func sharesPrivateHost(_ page: SidebarTab) -> Bool {
        guard let slot = page.slot, slot.isAthenaSidebarHidden else { return false }
        return sidebarTabs.values.contains { $0 !== page && $0.slot === slot }
    }

    @discardableResult
    private func retire(_ page: SidebarTab, returning: Bool = false) -> Bool {
        page.finish(activate: returning, hasSibling: sharesPrivateHost(page))
    }

    private func abandonSidebarCreation(_ owner: String) {
        guard let pending = pendingSidebarSpaces.removeValue(forKey: owner) else { return }
        SpaceManager.shared.discardUnopenedSidebarSpace(pending.id, storeID: pending.store)
    }

    func receive(_ client: AgentDirectConnection, clientID: Int, command: SidebarCommand) {
        @MainActor func reject() {
            #if ATHENA_LIVE_QA
            if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
                let page = sidebarTabs[client.id]
                let status = "SidebarQA reject=\(command.operation.rawValue) owner=\(page != nil) sameID=\(page?.id == command.id)\n"
                FileHandle.standardError.write(Data(status.utf8))
                page?.report("command-rejected")
            }
            #endif
            client.sendError(clientId: clientID, error: "browser_unavailable")
        }
        func row(_ choice: (space: Space, name: String, incognito: Bool)) -> [String: String] {
            let space = choice.space
            return ["spaceId": space.spaceId, "name": space.name.isEmpty ? space.spaceId : space.name,
                    "profileId": space.profileId, "profileName": choice.name.isEmpty ? space.profileId : choice.name,
                    "mode": choice.incognito ? "incognito" : "regular"]
        }
        let manager = SpaceManager.shared
        let mayCreate = !client.usedPreview && manager.acceptsStoreAction() &&
            pendingSidebarSpaces[client.id] == nil && pendingSidebarSpaces.count + sidebarTabs.count < 32
        if command.operation == .watch {
            guard !client.usedPreview else { return reject() }
            sidebarExchange.watcher = client
            NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            client.sendResult(clientId: clientID, responseJson: SidebarCommand.encode(["watching": true]))
            return
        }
        if command.operation == .authorizeDriver {
            guard let host = client.agentPid, let runner = command.runner, let driver = command.driver,
                  AgentCDPListener.shared.authorizeTemporaryDriver(host: host, runner: runner, driver: driver)
            else { return reject() }
            client.sendResult(clientId: clientID, responseJson: SidebarCommand.encode(["authorized": true]))
            return
        }
        if command.operation == .spaces {
            let choices = SidebarTab.catalog().filter { choice in
                !pendingSidebarSpaces.contains { $0.key != client.id && $0.value.id == choice.space.spaceId }
            }
            client.sendResult(clientId: clientID, responseJson: SidebarCommand.encode([
                "spaces": choices.map(row), "incognito": choices.contains(where: { $0.incognito }),
                "canCreateIncognito": mayCreate, "temporary": false
            ]))
            return
        }
        if command.operation == .createIncognito {
            guard mayCreate, let store = manager.storeIdentifier,
                  ChromiumLauncher.sharedInstance().bridge != nil else { return reject() }
            let fresh = manager.createIncognitoSpace()
            pendingSidebarSpaces[client.id] = (fresh, store)
            guard manager.acceptsStoreAction(from: store), channel.isLive(connectionId: client.id),
                  let choice = SidebarTab.catalog().first(where: { $0.incognito && $0.space.spaceId == fresh })
            else {
                abandonSidebarCreation(client.id)
                return reject()
            }
            client.sendResult(clientId: clientID, responseJson: SidebarCommand.encode(row(choice)))
            return
        }
        guard let id = command.id else { return reject() }
        if command.operation == .open || command.operation == .accept {
            guard !client.usedPreview, sidebarTabs.count < 32, sidebarTabs[client.id] == nil,
                  !sidebarTabs.values.contains(where: { $0.usedServices.contains(id) }),
                  !channel.hasPreview(service: id) else { return reject() }
        }
        if command.operation == .accept {
            guard let page = acceptOffer(command, client: client, id: id) else { return reject() }
            client.usedPreview = true
            sidebarTabs[client.id] = page
            observeSidebar(page, client: client, opening: clientID)
            return
        }
        if command.operation == .open {
            guard let profile = command.profile, let bridge = ChromiumLauncher.sharedInstance().bridge else { return reject() }
            guard let spaceID = command.spaceID, let storeID = SpaceManager.shared.storeIdentifier,
                  let space = SidebarTab.catalog().first(where: {
                      $0.space.spaceId.utf8.elementsEqual(spaceID.utf8) && $0.incognito == command.incognito
                  })?.space else { return reject() }
            if let pending = pendingSidebarSpaces[client.id] {
                guard pending.store == storeID, pending.id == spaceID, command.incognito else { return reject() }
            } else if pendingSidebarSpaces.values.contains(where: { $0.id == spaceID }) { return reject() }
            let page = SidebarTab(id: id, request: command, owner: client.id, profile: profile,
                                  space: space, storeID: storeID)
            guard page.permitted(), validateRelated(page, client: client) else { return reject() }
            client.usedPreview = true
            sidebarTabs[client.id] = page
            let loadedProfile: @Sendable (Bool) -> Void = { [weak self, weak page] loaded in
                DispatchQueue.main.async {
                    guard let self, let page, self.sidebarTabs[page.owner] === page,
                          self.channel.isLive(connectionId: page.owner) else { return }
                    if !loaded || ContinuousClock.now >= page.deadline || !page.spawn() {
                        self.sidebarTabs[page.owner] = nil
                        self.retire(page)
                        self.abandonSidebarCreation(page.owner)
                        reject()
                    } else {
                        // From this point normal Space and window lifetime applies.
                        self.pendingSidebarSpaces[page.owner] = nil
                    }
                }
            }
            if command.incognito { bridge.ensureIncognitoSpaceProfileLoaded(loadedProfile) }
            else { bridge.ensureProfileLoaded(profile, completion: loadedProfile) }
            observeSidebar(page, client: client, opening: clientID)
            return
        }
        guard let page = sidebarTabs[client.id], page.id == id,
              let tab = page.current(), page.permitted() else { return reject() }
        let drives = AgentUserSpaceDriveRegistry.shared
        if page.parked {
            switch command.operation {
            case .info, .contextMenuAction, .takeOver, .handBackToAgent, .park, .resume, .restore, .close: break
            default: return reject()
            }
        }
        // A drive changes input ownership only. A toolbar click may race the
        // first drive report, so return current state without navigating.
        switch command.operation {
        case .navigate, .back, .forward, .reload, .stop:
            page.menu = nil
            if drives.isDriven(tabId: tab.guid) {
                client.sendResult(clientId: clientID, responseJson: page.result(tab))
                return
            }
        default: break
        }
        switch command.operation {
        case .spaces, .watch, .authorizeDriver, .createIncognito, .open, .accept: return reject()
        case .park:
            guard page.park(tab) else { return reject() }
            client.sendResult(clientId: clientID, responseJson: page.result(tab, state: "parked"))
            return
        case .resume:
            guard let fresh = command.newServiceID,
                  !channel.hasPreview(service: fresh),
                  !sidebarTabs.values.contains(where: { $0.usedServices.contains(fresh) }),
                  page.resume(tab, command: command) else { return reject() }
        case .close, .restore:
            let returning = command.operation == .restore
            let result = page.result(tab, state: returning ? "returned" : "closed")
            // Never promote a sibling into the user session by accident.
            if returning && sharesPrivateHost(page) { return reject() }
            sidebarTabs[client.id] = nil
            guard retire(page, returning: returning) else { return reject() }
            // The same driver still owns the tab. No drive-state change
            // announces that its view can now be sent back to Athena.
            NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            if returning && ApplicationState.isTemporarySpace {
                // The parent closes stdin only after receiving this response.
                // Closing the listener here could race the terminal write.
                returnedTemporarySpace = true
            }
            client.sendResult(clientId: clientID, responseJson: result)
            return
        case .info: break
        case .contextMenuAction:
            let performed = page.performMenu(command, tab: tab)
            client.sendResult(clientId: clientID, responseJson: page.result(tab, menuPerformed: performed))
            return
        case .takeOver:
            // Resolve the tab from this socket's validated attachment. A
            // delayed click after driving ended must not create a new hold.
            if drives.isDriven(tabId: tab.guid) { drives.takeControl(tabId: tab.guid) }
        case .handBackToAgent:
            if !drives.isDriven(tabId: tab.guid) {
                if drives.isReclaimedWithDriver(tabId: tab.guid) {
                    drives.handBack(tabId: tab.guid)
                } else {
                    drives.authorizeAfterDisconnect(tabId: tab.guid)
                }
            }
        case .resize:
            guard let size = command.size, let hosted = page.hosted, PhiResizeGuest(hosted.session, size.0, size.1)
            else { return reject() }
        case .navigate:
            guard let url = command.url else { return reject() }
            #if ATHENA_LIVE_QA
            page.report("navigate-accepted")
            #endif
            tab.webContentWrapper?.navigate(toURL: url)
        case .back: if tab.canGoBack { tab.goBack() }
        case .forward: if tab.canGoForward { tab.goForward() }
        case .reload: tab.reload()
        case .stop: tab.stopLoading()
        }
        client.sendResult(clientId: clientID, responseJson: page.result(tab))
    }

    private func observeSidebar(_ page: SidebarTab, client: AgentDirectConnection, opening: Int?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (opening == nil ? 0.25 : 0.05)) {
            [weak self, weak page, weak client] in
            guard let self, let page, let client, self.sidebarTabs[client.id] === page else { return }
            if !self.channel.isLive(connectionId: client.id) || (opening != nil && ContinuousClock.now >= page.deadline) {
                #if ATHENA_LIVE_QA
                page.report("disconnected-or-expired")
                #endif
                self.sidebarTabs[client.id] = nil
                self.retire(page)
                self.abandonSidebarCreation(client.id)
                if let opening { client.sendError(clientId: opening, error: "browser_unavailable") }
                return
            }
            if let opening, !page.attach() {
                self.observeSidebar(page, client: client, opening: opening)
                return
            }
            guard let tab = page.current(), page.permitted() else {
                #if ATHENA_LIVE_QA
                page.report("observer-revoked")
                #endif
                self.sidebarTabs[client.id] = nil
                self.retire(page)
                self.abandonSidebarCreation(client.id)
                if let opening { client.sendError(clientId: opening, error: "browser_unavailable") }
                return
            }
            if let opening {
                self.completeRelated(page, tab: tab)
                client.sendResult(clientId: opening, responseJson: page.result(tab))
            }
            self.observeSidebar(page, client: client, opening: nil)
        }
    }
}
