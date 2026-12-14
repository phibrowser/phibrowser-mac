@main struct Check {
    @MainActor static func main() async {
        let registry = AgentDirectChannelRegistry()
        let personal = AgentDirectConnection(), work = AgentDirectConnection()
        let first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        func open(_ id: String, _ profile: String, _ mode: String) -> [String: Any] {
            ["attachmentId": id, "profileId": profile, "mode": mode,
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
        registry.send(personal, 1, "open", initial)
        registry.send(work, 1, "open", open(second, "Profile 2", "incognito"))
        for _ in 0..<50 where personal.results[1] == nil || work.results[1] == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        precondition(personal.results[1]?.contains("attached") == true)
        precondition(work.results[1]?.contains("incognito") == true)
        let windows = BrowserWindowControllersManager.shared.windows
        precondition(windows.count == 2)
        let tab = windows[1]!.focusingTab!, sibling = windows[2]!.focusingTab!
        registry.send(work, 2, "close", ["attachmentId": first])
        precondition(work.results[2] == "error")
        for action in ["back", "forward", "reload", "stop"] {
            registry.send(personal, 3, action, ["attachmentId": first])
        }
        registry.send(personal, 4, "navigate", ["attachmentId": first, "url": "https://example.test/b"])
        precondition(tab.url == "https://example.test/b")
        precondition(tab.operations == ["back", "forward", "reload", "stop"] && sibling.operations.isEmpty)
        AgentUserSpaceDriveRegistry.shared.driver = tab.guid
        registry.send(personal, 5, "info", ["attachmentId": first])
        precondition(personal.results[5] == "error")
        AgentUserSpaceDriveRegistry.shared.driver = nil
        registry.send(personal, 6, "close", ["attachmentId": first])
        precondition(tab.operations.last == "close")
        registry.send(work, 7, "return", ["attachmentId": second])
        precondition(work.results[7]?.contains("returned") == true && sibling.operations.isEmpty)
        registry.send(work, 8, "open", initial)
        precondition(work.results[8] == "error")
        print("Sidebar command and ownership checks passed")
    }
}
