import Foundation

@main struct Check {
    @MainActor static func main() async {
        let channel = AgentDirectChannelRegistry()
        let registry = EmbeddedBrowserSession(channel: channel)
        defer { withExtendedLifetime(channel) {} }
        let personal = AgentDirectConnection(), work = AgentDirectConnection()
        let first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        func open(_ id: String, _ profile: String, _ mode: String) -> [String: Any] {
            ["attachmentId": id, "profileId": profile, "mode": mode,
             "spaceId": mode == "incognito" ? "space.incognito.test" : (id == first ? "one" : "two"),
             "serviceName": "com.phibrowser.athena.view." + id, "width": 800, "height": 600,
             "url": "https://example.test/"]
        }
        let initial = open(first, "Default", "regular")
        for invalid: [String: Any] in [
            ["mode": "temporary"], ["width": true], ["height": 4097], ["url": "file:///tmp/path"],
            ["url": "https://user@example.test"], ["targetId": "user-tab"], ["profileId": ""], ["serviceName": "other"]
        ] {
            let fields = initial.merging(invalid) { $1 }
            precondition(SidebarCommand(type: SidebarCommand.prefix + "open", fields: fields) == nil)
        }
        precondition(!registry.hasActiveAthenaPages)
        registry.send(personal, 0, "spaces", [:])
        precondition(personal.isSidebarSession && !work.isSidebarSession)
        precondition(!registry.hasActiveAthenaPages)
        precondition(personal.results[0]?.contains("two") == true)
        registry.send(personal, -1, "open", open(first, "Profile 2", "regular"))
        precondition(personal.results[-1] == "error")
        registry.send(personal, 1, "open", initial)
        registry.send(work, 1, "open", open(second, "Default", "regular"))
        for _ in 0..<50 where personal.results[1] == nil || work.results[1] == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        precondition(personal.results[1]?.contains("attached") == true)
        precondition(work.results[1]?.contains("two") == true)
        precondition(registry.hasActiveAthenaPages)
        let windows = BrowserWindowControllersManager.shared.windows
        precondition(windows.count == 2)
        precondition(windows.values.allSatisfy { ($0 as? SpaceSessionWindowController)?.mounts == 1 })
        let tab = windows[1]!.focusingTab!, sibling = windows[2]!.focusingTab!
        // Only a native inspection of the currently hosted page qualifies.
        precondition(registry.sidebarInspectionTab(windowID: 1, tabID: tab.guid) === tab)
        precondition(registry.sidebarInspectionTab(windowID: 1, tabID: sibling.guid) == nil)
        let sourceURL = "view-source:" + tab.url!
        precondition(registry.sidebarSourceOwner(windowID: 1, url: sourceURL, openerID: tab.guid) === tab)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: sourceURL, openerID: nil) === tab)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: sourceURL, openerID: sibling.guid) == nil)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: sourceURL + "other", openerID: nil) == nil)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: "view-source:file:///tmp", openerID: nil) == nil)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: "view-source:chrome://settings/", openerID: nil) == nil)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "navigate",
            fields: ["attachmentId": first, "url": sourceURL]) == nil)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "open",
            fields: initial.merging(["url": sourceURL]) { $1 }) == nil)
        tab.devToolsAttached = true
        precondition(registry.sidebarInspectionTab(windowID: 1, tabID: tab.guid) == nil)
        tab.devToolsAttached = false
        let drives = AgentUserSpaceDriveRegistry.shared
        // Chromium keeps the callback. Only a current command on this
        // attachment's socket can spend it, at most once.
        var claims = 0
        var performed = [String]()
        func menu(_ source: NativeView) -> String? {
            let claim: @convention(block) () -> Void = { claims += 1 }
            let perform: @convention(block) (NSString) -> Void = { performed.append($0 as String) }
            let request: NSDictionary = [
                "claim": claim as AnyObject, "perform": perform as AnyObject,
                "commands": ["copy", "print", "translate", "search", "copyImageURL"],
                "hasSelection": true, "selection": "private text", "isEditable": false,
                "linkURL": "https://example.test/article", "imageURL": "file:///local",
                "x": 40, "y": 250
            ]
            let count = channel.emittedMenus.count
            NotificationCenter.default.post(name: .init("PhiPageContextMenuRequest"),
                                            object: source, userInfo: ["request": request])
            guard channel.emittedMenus.count > count, let event = channel.emittedMenus.last else { return nil }
            precondition(event.owner == personal.id && event.type == SidebarCommand.prefix + "contextMenu")
            let info = payload(event.json)
            precondition(info["attachmentId"] as? String == first)
            precondition(info["commands"] as? [String] == ["copy", "copyImageURL"])
            precondition(info["selection"] == nil && info["hasSelection"] as? Bool == true)
            precondition(info["imageURL"] == nil && info["linkURL"] as? String == "https://example.test/article")
            precondition(info["x"] as? Int == 40 && info["y"] as? Int == 250)
            return info["menuId"] as? String
        }
        func act(_ key: String, _ command: String) -> Bool {
            registry.send(personal, 50, "contextMenuAction", ["attachmentId": first, "menuId": key, "command": command])
            return payload(personal.results[50])["menuPerformed"] as? Bool == true
        }
        let native = tab.webContentView!
        func panel(_ window: NSWindow, _ file: NSSavePanel) -> NSMutableDictionary {
            let request = NSMutableDictionary(dictionary: ["panel": file])
            NotificationCenter.default.post(name: .init("PhiPageFilePanelRequest"),
                object: window, userInfo: ["request": request])
            return request
        }
        func validate(_ request: NSMutableDictionary) -> Bool {
            let callback = unsafeBitCast(request["validate"] as AnyObject, to: (@convention(block) () -> Bool).self)
            return callback()
        }
        let panelOwner = native.window!
        precondition(panel(NSWindow(), NSSavePanel())["cancel"] == nil)
        NSWorkspace.shared.processIdentifier = 321
        precondition(panel(panelOwner, NSSavePanel())["cancel"] as? Bool == true)
        NSWorkspace.shared.processIdentifier = 123
        let firstPanel = NSSavePanel()
        let active = panel(panelOwner, firstPanel)
        precondition(active["cancel"] as? Bool == false)
        precondition(panel(panelOwner, NSSavePanel())["cancel"] as? Bool == true)
        precondition(validate(active) && !validate(active))
        let stale = panel(panelOwner, firstPanel)
        tab.isLoading = true
        tab.isLoading = false
        precondition(firstPanel.cancelled && !validate(stale))
        let drivenPanel = NSSavePanel()
        let driving = panel(panelOwner, drivenPanel)
        drives.driver = tab.guid
        precondition(drivenPanel.cancelled && !validate(driving))
        precondition(panel(panelOwner, NSSavePanel())["cancel"] as? Bool == true)
        drives.driver = nil
        let inner = NativeView()
        inner.window = native.window
        inner.superview = native
        let outside = NativeView()
        outside.window = native.window
        precondition(menu(outside) == nil && claims == 0)
        let firstMenu = menu(inner)!
        precondition(claims == 1)
        registry.send(work, 50, "contextMenuAction", ["attachmentId": second, "menuId": firstMenu, "command": "copy"])
        precondition(performed.isEmpty)
        precondition(act(firstMenu, "copy") && !act(firstMenu, "copy"))
        precondition(!act(menu(native)!, "paste"))
        precondition(!act(menu(native)!, "print"))
        native.superview!.window = native.window
        precondition(!act(menu(native.superview!)!, "cancel"))
        let localMenu = menu(native)!
        precondition(act(localMenu, "consume") && !act(localMenu, "consume"))
        precondition(!act(menu(native)!, "openLink"))
        precondition(performed == ["copy", "cancel", "cancel"])
        let old = menu(native)!
        let latestMenu = menu(native)!
        precondition(!act(old, "copy") && act(latestMenu, "copy"))
        let reloaded = menu(native)!
        tab.isLoading = true
        tab.isLoading = false
        precondition(!act(reloaded, "consume"))
        let changed = menu(native)!
        let priorURL = tab.url
        tab.url = "https://example.test/other"
        tab.url = priorURL
        precondition(!act(changed, "copy"))
        let beforeDrive = menu(native)!
        drives.driver = tab.guid
        let previousClaims = claims
        precondition(menu(native) == nil && claims == previousClaims + 1)
        drives.driver = nil
        precondition(!act(beforeDrive, "copy"))
        precondition(performed == ["copy", "cancel", "cancel", "copy"])
        drives.driver = tab.guid
        // Observe through at least one 250 ms validation pass.
        try? await Task.sleep(for: .milliseconds(550))
        registry.send(personal, 30, "info", ["attachmentId": first])
        guard personal.results[30] != "error", tab.webContentView?.remote == true,
              tab.operations.isEmpty else {
            print("Driven sidebar lost its original attachment: \(tab.operations)")
            exit(1)
        }
        func verify(_ response: String?, _ current: Tab, _ driven: Bool, _ state: String = "attached", reclaimed: Bool = false) {
            guard let response, let fields = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
            else { preconditionFailure("expected metadata") }
            precondition(fields["tabId"] as? Int == current.guid)
            precondition(fields["agentDriven"] as? Bool == driven)
            precondition(fields["agentReclaimed"] as? Bool == reclaimed)
            precondition(fields["state"] as? String == state)
        }
        verify(personal.results[30], tab, true)
        verify(personal.results[1], tab, false)
        registry.send(personal, 31, "resize", ["attachmentId": first, "width": 700, "height": 400])
        verify(personal.results[31], tab, true)
        for operation in ["back", "forward", "reload", "stop", "navigate"] {
            var fields = ["attachmentId": first]
            if operation == "navigate" { fields["url"] = "https://example.test/blocked" }
            registry.send(personal, 32, operation, fields)
            verify(personal.results[32], tab, true)
        }
        precondition(tab.operations.isEmpty && tab.url == "https://example.test/")
        let injected: [String: Any] = ["attachmentId": first, "tabId": sibling.guid]
        precondition(SidebarCommand(type: SidebarCommand.prefix + "takeOver", fields: injected) == nil)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "handBackToAgent", fields: injected) == nil)
        registry.send(work, 33, "takeOver", ["attachmentId": first])
        precondition(work.results[33] == "error" && drives.driver == tab.guid)
        drives.driver = nil
        let beforePark = menu(native)!
        registry.send(personal, 10, "park", ["attachmentId": first])
        precondition(!act(beforePark, "copy"))
        let claimsBeforePark = claims
        precondition(menu(native) == nil && claims == claimsBeforePark)
        precondition(personal.results[10]?.contains("parked") == true)
        precondition(registry.sidebarInspectionTab(windowID: 1, tabID: tab.guid) == nil)
        precondition(registry.sidebarSourceOwner(windowID: 1, url: sourceURL, openerID: tab.guid) == nil)
        precondition(tab.webContentView?.remote == false && sibling.webContentView?.remote == true)
        for action in ["back", "reload"] {
            registry.send(personal, 11, action, ["attachmentId": first])
            precondition(personal.results[11] == "error")
        }
        func resume(_ service: String) -> [String: Any] {
            ["attachmentId": first, "serviceName": "com.phibrowser.athena.view." + service,
             "width": 400, "height": 320]
        }
        precondition(SidebarCommand(type: SidebarCommand.prefix + "resume", fields: resume(first)) == nil)
        registry.send(personal, 12, "resume", resume(second))
        precondition(personal.results[12] == "error")
        let fresh = UUID().uuidString.lowercased()
        drives.driver = nil
        registry.send(personal, 13, "info", ["attachmentId": first])
        verify(personal.results[13], tab, false, "parked")
        drives.driver = tab.guid
        registry.send(personal, 13, "info", ["attachmentId": first])
        verify(personal.results[13], tab, true, "parked")
        registry.send(personal, 14, "resume", resume(fresh))
        verify(personal.results[14], tab, true)
        registry.send(personal, 34, "takeOver", ["attachmentId": first])
        verify(personal.results[34], tab, false, reclaimed: true)
        registry.send(personal, 35, "takeOver", ["attachmentId": first])
        verify(personal.results[35], tab, false, reclaimed: true)
        precondition(drives.reclaimed == [tab.guid])
        precondition(tab.webContentView?.remote == true && windows[1]!.focusingTab === tab)
        registry.send(work, 36, "handBackToAgent", ["attachmentId": first])
        precondition(work.results[36] == "error" && drives.handBacks.isEmpty)
        registry.send(personal, 37, "handBackToAgent", ["attachmentId": first])
        verify(personal.results[37], tab, true)
        registry.send(personal, 38, "handBackToAgent", ["attachmentId": first])
        verify(personal.results[38], tab, true)
        precondition(drives.handBacks == [tab.guid] && drives.driver == tab.guid)
        registry.send(personal, 15, "park", ["attachmentId": first])
        registry.send(personal, 39, "takeOver", ["attachmentId": first])
        verify(personal.results[39], tab, false, "parked", reclaimed: true)
        registry.send(personal, 40, "handBackToAgent", ["attachmentId": first])
        verify(personal.results[40], tab, true, "parked")
        registry.send(personal, 41, "takeOver", ["attachmentId": first])
        drives.held = nil // The driver disconnected before the user's click arrived.
        registry.send(personal, 43, "info", ["attachmentId": first])
        verify(personal.results[43], tab, false, "parked", reclaimed: true)
        precondition(personal.results[43]?.contains("\"agentAwaitingAuthorization\":true") == true)
        registry.send(personal, 42, "handBackToAgent", ["attachmentId": first])
        verify(personal.results[42], tab, false, "parked")
        precondition(drives.protected == nil)
        precondition(drives.driver == nil && drives.handBacks == [tab.guid, tab.guid])
        let priorReclaims = drives.reclaimed
        registry.send(personal, 16, "resume", resume(fresh))
        precondition(personal.results[16] == "error")
        registry.send(personal, 17, "resume", resume(UUID().uuidString.lowercased()))
        precondition(personal.results[17]?.contains("attached") == true)
        registry.send(work, 2, "close", ["attachmentId": first])
        precondition(work.results[2] == "error")
        for action in ["back", "forward", "reload", "stop"] {
            registry.send(personal, 3, action, ["attachmentId": first])
        }
        registry.send(personal, 4, "navigate", ["attachmentId": first, "url": "https://example.test/b"])
        precondition(tab.url == "https://example.test/b")
        SpaceManager.shared.spaces[1].profileId = "Profile 2"
        registry.send(work, 4, "return", ["attachmentId": second])
        precondition(work.results[4] == "error")
        SpaceManager.shared.spaces[1].profileId = "Default"
        precondition(tab.operations == ["back", "forward", "reload", "stop"] && sibling.operations.isEmpty)
        AgentUserSpaceDriveRegistry.shared.driver = tab.guid
        registry.send(personal, 5, "info", ["attachmentId": first])
        verify(personal.results[5], tab, true)
        drives.driver = nil
        let retiring = registry.sidebarTabs[personal.id]!
        let closingPanel = NSSavePanel()
        let pendingPanel = panel(panelOwner, closingPanel)
        registry.send(personal, 6, "close", ["attachmentId": first])
        precondition(closingPanel.cancelled && !validate(pendingPanel))
        precondition(retiring.current() == nil && !retiring.attach() && !retiring.spawn())
        precondition(!retiring.finish(activate: true) && !retiring.resume(tab, command: retiring.request))
        precondition(windows[1]!.tabs.isEmpty, "A hidden browser must close with its last page")
        precondition(!tab.operations.contains("close"))
        precondition(ApplicationState.promotions == 0)
        precondition(windows.values.allSatisfy { $0.slot?.isAthenaSidebarHidden == true })
        drives.driver = sibling.guid
        let control = AgentDirectConnection()
        registry.send(control, 1, "watch", [:])
        precondition(!registry.canOfferToAthena(sibling))
        final class Refresh: @unchecked Sendable { var count = 0 }
        let refresh = Refresh()
        let observer = NotificationCenter.default.addObserver(
            forName: .athenaSidebarAvailabilityChanged, object: nil, queue: nil
        ) { _ in refresh.count += 1 }
        registry.send(work, 7, "return", ["attachmentId": second])
        NotificationCenter.default.removeObserver(observer)
        precondition(refresh.count == 1 && registry.canOfferToAthena(sibling))
        verify(work.results[7], sibling, true, "returned")
        precondition(drives.driver == sibling.guid && drives.reclaimed == priorReclaims)
        precondition(windows[2]!.window?.focusedPage == false && sibling.webContentView?.remote == false)
        registry.send(work, 71, "takeOver", ["attachmentId": second])
        precondition(work.results[71] == "error" && drives.driver == sibling.guid)
        drives.driver = nil
        precondition(ApplicationState.promotions == 1)
        precondition(windows[2]!.slot?.isAthenaSidebarHidden == false)
        precondition(windows[1]!.slot?.isAthenaSidebarHidden == true)
        precondition(work.results[7]?.contains("returned") == true && sibling.operations.isEmpty)
        precondition(windows[2]!.slot?.returned == "two")
        let privateWindow = AgentDirectConnection()
        registry.send(privateWindow, 1, "open", open(second, "PhiIncognitoSpace", "incognito"))
        for _ in 0..<50 where privateWindow.results[1] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(privateWindow.results[1]?.contains("space.incognito.test") == true)
        registry.send(privateWindow, 2, "park", ["attachmentId": second])
        registry.send(privateWindow, 3, "close", ["attachmentId": second])
        precondition(privateWindow.results[3]?.contains("closed") == true)
        registry.send(work, 8, "open", initial)
        precondition(work.results[8] == "error")
        let manager = SpaceManager.shared
        let previous = manager.spaces.map(\.spaceId)
        let cancelled = AgentDirectConnection()
        registry.send(cancelled, 1, "createIncognito", [:])
        let created = manager.spaces.last!.spaceId
        precondition(!previous.contains(created) && cancelled.results[1]?.contains(created) == true)
        registry.send(cancelled, 2, "createIncognito", [:])
        precondition(cancelled.results[2] == "error")
        let other = AgentDirectConnection()
        registry.send(other, 1, "spaces", [:])
        precondition(other.results[1]?.contains(created) == false)
        var chosen = open(first, "PhiIncognitoSpace", "incognito")
        chosen["spaceId"] = created
        registry.send(other, 2, "open", chosen)
        precondition(other.results[2] == "error")
        registry.disconnect(cancelled)
        precondition(manager.spaces.map(\.spaceId) == previous)
        registry.send(other, 3, "createIncognito", [:])
        let used = manager.spaces.last!.spaceId
        manager.inUse.insert(used)
        registry.disconnect(other)
        precondition(manager.spaces.last?.spaceId == used)
        let own = AgentDirectConnection()
        registry.send(own, 1, "createIncognito", [:])
        let requested = manager.spaces.last!.spaceId
        chosen["spaceId"] = requested
        registry.send(own, 2, "open", chosen)
        for _ in 0..<50 where own.results[2] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(own.results[2]?.contains(requested) == true)
        precondition(ApplicationState.promotions == 1)
        let parked = manager.slots.last!.visibleController!.focusingTab!
        registry.send(own, 3, "park", ["attachmentId": first])
        drives.driver = parked.guid
        registry.send(own, 4, "return", ["attachmentId": first])
        verify(own.results[4], parked, true, "returned")
        precondition(drives.driver == parked.guid && drives.reclaimed == priorReclaims)
        drives.driver = nil
        precondition(ApplicationState.promotions == 2)
        precondition(own.results[3]?.contains("parked") == true)
        registry.disconnect(own)
        precondition(manager.spaces.last?.spaceId == requested)
        let denied = AgentDirectConnection()
        registry.send(denied, 1, "open", initial)
        for _ in 0..<50 where denied.results[1] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(denied.results[1]?.contains("attached") == true)
        let latest = manager.slots.last!
        let hidden = latest.visibleController!.focusingTab!
        ApplicationState.mayPromote = false
        registry.send(denied, 2, "return", ["attachmentId": first])
        precondition(denied.results[2] == "error")
        precondition(latest.isAthenaSidebarHidden && latest.returned == nil)
        precondition(latest.visibleController!.tabs.isEmpty && hidden.operations.isEmpty)
        ApplicationState.mayPromote = true
        let watcher = AgentDirectConnection(), driver = AgentDirectConnection()
        registry.send(watcher, 1, "watch", [:])
        precondition(watcher.results[1]?.contains("watching") == true)
        func payload(_ json: String?) -> [String: Any] {
            guard let json, let result = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            else { preconditionFailure("Expected JSON result") }
            return result
        }
        func awaitResult(_ receiver: AgentDirectConnection, _ key: Int) async {
            for _ in 0..<100 where receiver.results[key] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        }
        func freshOpen(_ url: String) -> [String: Any] {
            var params = initial
            let token = UUID().uuidString.lowercased()
            params["attachmentId"] = token
            params["serviceName"] = "com.phibrowser.athena.view." + token
            params["url"] = url
            params["parked"] = true
            return params
        }
        let parent = AgentDirectConnection()
        let blank = freshOpen("about:blank")
        registry.send(parent, 1, "open", blank)
        await awaitResult(parent, 1)
        let parentInfo = payload(parent.results[1])
        let parentTab = manager.slots.last!.visibleController!.focusingTab!
        let parentAttachment = parentInfo["attachmentId"] as! String
        precondition(parentInfo["windowId"] as? Int == parentTab.windowId)
        precondition(parentInfo["themeColor"] as? String == "#ffbb00")
        precondition(parentInfo["state"] as? String == "parked")
        precondition(parentTab.webContentView?.remote == false)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "navigate",
                                   fields: ["attachmentId": parentAttachment, "url": "about:blank"]) == nil)
        parentTab.url = "https://example.test/navigated"
        registry.send(parent, 2, "info", ["attachmentId": parentAttachment])
        precondition(payload(parent.results[2])["url"] as? String == parentTab.url)
        let childURL = "https://example.test/related"
        registry.related(driver, 1, ["parentTabId": parentTab.guid, "url": childURL])
        precondition(watcher.events.last?.0 == SidebarCommand.prefix + "openRelated")
        let childRequest = payload(watcher.events.last!.1)
        let child = AgentDirectConnection()
        var childFields = freshOpen(childURL)
        childFields["requestId"] = childRequest["requestId"]
        var spoof = childFields
        spoof["url"] = "https://other.example.test/"
        registry.send(child, 0, "open", spoof)
        precondition(child.results[0] == "error")
        registry.send(child, 1, "open", childFields)
        await awaitResult(child, 1)
        let childInfo = payload(child.results[1])
        let linked = payload(driver.results[1])
        precondition(linked["tabId"] as? Int == childInfo["tabId"] as? Int)
        precondition(linked["parentTabId"] as? Int == parentTab.guid)
        precondition(linked["sidebar"] as? Bool == true && parentTab.operations.isEmpty)
        let replay = AgentDirectConnection()
        var secondChild = freshOpen(childURL)
        secondChild["requestId"] = childRequest["requestId"]
        registry.send(replay, 1, "open", secondChild)
        precondition(replay.results[1] == "error")
        registry.related(driver, 2, ["parentTabId": -1, "url": childURL])
        precondition(driver.results[2] == "error")

        // The original user's tab and driver survive a browser-initiated offer.
        drives.driver = sibling.guid
        let source = windows[2]!
        source.window?.isVisible = true
        sibling.groupToken = "protected"
        precondition(!registry.canOfferToAthena(sibling))
        sibling.groupToken = nil
        sibling.isPinnedOrInDB = true
        precondition(!registry.canOfferToAthena(sibling))
        sibling.isPinnedOrInDB = false
        source.splits = [.init(tabIds: [sibling.guid, 42])]
        precondition(!registry.canOfferToAthena(sibling))
        source.splits = []
        registry.offerToAthena(sibling)
        precondition(watcher.events.last?.0 == SidebarCommand.prefix + "offer")
        let offer = payload(watcher.events.last!.1)
        let acceptID = UUID().uuidString.lowercased()
        let accept: [String: Any] = [
            "attachmentId": acceptID, "offerId": offer["offerId"]!,
            "serviceName": "com.phibrowser.athena.view." + acceptID, "width": 400, "height": 280
        ]
        let borrowed = AgentDirectConnection()
        borrowed.agentPid = 321
        registry.send(borrowed, 0, "accept", accept)
        precondition(borrowed.results[0] == "error")
        borrowed.agentPid = watcher.agentPid
        registry.send(borrowed, 1, "accept", accept)
        await awaitResult(borrowed, 1)
        verify(borrowed.results[1], sibling, true)
        precondition(!registry.canOfferToAthena(sibling))
        precondition(sibling.isLentToAthena && source.window?.isVisible == true)
        for _ in 0..<5 { SidebarTab.selectLocalTab(in: source, replacing: sibling) }
        await Task.yield()
        precondition(source.normalTabs.count == 1 && source.tabs.count == 2)
        let replacementTab = source.normalTabs[0]
        precondition(replacementTab.url == "chrome://newtab/" && source.focusingTab === replacementTab)
        replacementTab.navigate(toURL: "https://example.test/keep")
        precondition(source.tabs.first === sibling)
        registry.send(borrowed, 2, "close", ["attachmentId": acceptID])
        precondition(payload(borrowed.results[2])["state"] as? String == "closed")
        precondition(sibling.webContentView?.remote == false && sibling.operations.isEmpty)
        precondition(source.window?.isVisible == true && source.normalTabs.first === sibling)
        precondition(source.focusingTab === replacementTab && source.normalTabs.count == 2)
        precondition(replacementTab.url == "https://example.test/keep")
        precondition(drives.driver == sibling.guid)
        registry.send(replay, 2, "accept", accept)
        precondition(replay.results[2] == "error")
        registry.related(driver, 3, ["parentTabId": sibling.guid, "url": childURL])
        precondition(payload(driver.results[3])["sidebar"] as? Bool == false)
        // A Chromium link opens in the same window. Its opener remains
        // bound to its own tab even after focus moves to the child.
        let shell = BrowserWindowControllersManager.shared.controller(for: parentTab.windowId)!
        let popup = Tab(parentTab.windowId, "Default", childURL, guid: 9001)
        popup.webContentView?.window = shell.window
        shell.tabs.insert(popup, at: 0)
        shell.focusTabWithTabId(popup.guid)
        registry.sidebarChildCreated(popup, openerID: parentTab.guid, foreground: true)
        for _ in 0..<50 where watcher.events.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        let popupOffer = payload(watcher.events.last?.1)
        precondition(popupOffer["reason"] as? String == "child")
        precondition(popupOffer["parentTabId"] as? Int == parentTab.guid)
        precondition(popupOffer["tabId"] as? Int == popup.guid)
        registry.send(parent, 3, "info", ["attachmentId": parentAttachment])
        verify(parent.results[3], parentTab, false, "parked")
        let owner = AgentDirectConnection()
        var offerFields = accept
        offerFields["parked"] = true
        offerFields["offerId"] = popupOffer["offerId"]
        registry.send(owner, 1, "accept", offerFields)
        await awaitResult(owner, 1)
        verify(owner.results[1], popup, false, "parked")
        precondition(parentTab.operations.isEmpty && popup.operations.isEmpty)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "authorizeDriver",
                                    fields: ["runnerPid": 123, "driverPid": true]) == nil)
        precondition(SidebarCommand(type: SidebarCommand.prefix + "authorizeDriver",
                                    fields: ["runnerPid": 123, "driverPid": 456]) != nil)
        // A loan leaves both normal neighbors usable and the driver's tab
        // anchored at its original position through park, resume and return.
        let before = Tab(2, "Default", "https://example.test/before", guid: 1001)
        let after = Tab(2, "Default", "https://example.test/after", guid: 1002)
        source.tabs = [before, sibling, after]
        source.focusTabWithTabId(sibling.guid)
        let order = source.tabs.map(\.guid)
        for handBack in [true, false] {
            registry.offerToAthena(sibling)
            let replacement = AgentDirectConnection()
            var loan = accept
            let acceptID = UUID().uuidString.lowercased()
            loan["attachmentId"] = acceptID
            loan["serviceName"] = "com.phibrowser.athena.view." + acceptID
            loan["offerId"] = payload(watcher.events.last?.1)["offerId"]
            registry.send(replacement, 1, "accept", loan)
            await awaitResult(replacement, 1)
            verify(replacement.results[1], sibling, true)
            precondition(source.normalTabs.map(\.guid) == [before.guid, after.guid])
            precondition(source.window?.isVisible == true && source.focusingTab === after)
            source.focusTabWithTabId(after.guid)
            try? await Task.sleep(for: .milliseconds(350))
            registry.send(replacement, 2, "park", ["attachmentId": acceptID])
            verify(replacement.results[2], sibling, true, "parked")
            registry.send(replacement, 3, "resume", [
                "attachmentId": acceptID, "width": 600, "height": 320,
                "serviceName": "com.phibrowser.athena.view." + UUID().uuidString.lowercased()])
            verify(replacement.results[3], sibling, true)
            precondition(source.focusingTab === after && sibling.isLentToAthena)
            if handBack {
                registry.send(replacement, 4, "return", ["attachmentId": acceptID])
                verify(replacement.results[4], sibling, true, "returned")
                precondition(source.focusingTab === sibling)
            } else {
                source.tabs = [sibling]
                source.updateNormalTabs()
                SidebarTab.selectLocalTab(in: source, replacing: sibling)
                SidebarTab.selectLocalTab(in: source, replacing: sibling)
                await Task.yield()
                precondition(source.normalTabs.count == 1 && source.window?.isVisible == true)
                let active = source.normalTabs[0]
                registry.disconnect(replacement)
                precondition(source.focusingTab === active && source.window?.isVisible == true)
                precondition(source.normalTabs.count == 2 && source.normalTabs.first === sibling)
            }
            if handBack { precondition(source.tabs.map(\.guid) == order && source.normalTabs.map(\.guid) == order) }
            precondition(drives.driver == sibling.guid && sibling.operations.isEmpty)
            precondition(!sibling.isLentToAthena && sibling.webContentView?.remote == false)
        }
        registry.disconnect(parent)
        precondition(parentTab.operations.last == "close" && popup.operations.isEmpty)
        precondition(!shell.tabs.isEmpty)
        // Chromium already completed the parent close. Losing the last
        // offered child before disconnect must still retire its empty host.
        shell.tabs = []
        registry.disconnect(owner)
        precondition(shell.hostCloseCount == 1)

        let survivor = AgentDirectConnection()
        var single = freshOpen("https://example.test/preserve")
        single["parked"] = false
        registry.send(survivor, 1, "open", single)
        await awaitResult(survivor, 1)
        let extraHost = manager.slots.last!.visibleController!
        let original = extraHost.focusingTab!
        let extra = Tab(extraHost.windowId, "Default", childURL, guid: 9991)
        extraHost.tabs.append(extra)
        precondition(registry.divertUnexpectedFocus(extra, in: extraHost))
        await Task.yield()
        precondition(ChromiumLauncher.shared.relocated == [extra.guid])
        precondition(extraHost.tabs.count == 1 && extraHost.focusingTab === original)
        // If the external insertion raced a disconnect before the move,
        // releasing the owner must still preserve the actual extra tab.
        extraHost.tabs.append(extra)
        extraHost.focusTabWithTabId(extra.guid)
        registry.send(survivor, 2, "info", ["attachmentId": single["attachmentId"]!])
        precondition(survivor.results[2] != "error", "Focus change must preserve the attached target")
        precondition(payload(survivor.results[2])["tabId"] as? Int == original.guid)
        registry.disconnect(survivor)
        precondition(extraHost.hostCloseCount == 0 && extra.operations.isEmpty)
        precondition(original.operations == ["close"])
        precondition(extraHost.slot?.isAthenaSidebarHidden == false)
        print("Sidebar command and ownership checks passed")
    }
}
