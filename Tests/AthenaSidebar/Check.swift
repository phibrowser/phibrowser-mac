@main struct Check {
    @MainActor static func main() async {
        let registry = AgentDirectChannelRegistry()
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
        registry.send(personal, 0, "spaces", [:])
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
        let windows = BrowserWindowControllersManager.shared.windows
        precondition(windows.count == 2)
        precondition(windows.values.allSatisfy { ($0 as? SpaceSessionWindowController)?.mounts == 1 })
        let tab = windows[1]!.focusingTab!, sibling = windows[2]!.focusingTab!
        let drives = AgentUserSpaceDriveRegistry.shared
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
        registry.send(personal, 10, "park", ["attachmentId": first])
        precondition(personal.results[10]?.contains("parked") == true)
        precondition(tab.webContentView?.remote == false && sibling.webContentView?.remote == true)
        for action in ["back", "reload", "park"] {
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
        registry.send(personal, 42, "handBackToAgent", ["attachmentId": first])
        verify(personal.results[42], tab, false, "parked")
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
        registry.send(personal, 6, "close", ["attachmentId": first])
        precondition(tab.operations.last == "close")
        precondition(ApplicationState.promotions == 0)
        precondition(windows.values.allSatisfy { $0.slot?.isAthenaSidebarHidden == true })
        drives.driver = sibling.guid
        registry.send(work, 7, "return", ["attachmentId": second])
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
        ApplicationState.isTemporarySpace = true
        let parked = manager.slots.last!.visibleController!.focusingTab!
        registry.send(own, 3, "park", ["attachmentId": first])
        drives.driver = parked.guid
        registry.send(own, 4, "return", ["attachmentId": first])
        verify(own.results[4], parked, true, "returned")
        precondition(drives.driver == parked.guid && drives.reclaimed == priorReclaims)
        drives.driver = nil
        precondition(ApplicationState.promotions == 2)
        precondition(AgentDirectChannelRegistry.returnedTemporarySpace)
        ApplicationState.isTemporarySpace = false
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
        precondition(hidden.operations == ["close"])
        print("Sidebar command and ownership checks passed")
    }
}
