import Combine
import Foundation

func AppLogInfo(_ message: String) {}
func AppLogDebug(_ message: String) {}
enum AgentPeerIdentity { static let firstPartyKey = "fixture" }
final class ChromiumLauncher {
    static func sharedInstance() -> ChromiumLauncher { ChromiumLauncher() }
    var bridge: ChromiumLauncher? { nil }
    func setUserReclaimedTabs(_ ids: [NSNumber]) {}
}
final class AgentAnimationManager {
    static let shared = AgentAnimationManager()
    func isActive(for id: Int) -> Bool { false }
    func setActive(_ active: Bool, for id: Int) {}
}

final class AgentDirectConnection {
    let id = "driver"
    var errors = 0
    func sendError(clientId: Int, error: String) { errors += 1 }
}
final class Tab { let guid = 1 }
final class EmbeddedTabHost {
    let requester = "requester", driver = "driver"
    let request = (targetId: "target", profileId: "profile", identity: ["targetId": "target"])
    let tab = Tab()
    func matches(_ value: Tab) -> Bool { value === tab }
    func restore(sameTab: Bool, activate: Bool) -> Bool { sameTab }
}

@main @MainActor
final class AgentDirectChannelRegistry {
    let lock = NSLock()
    let connections = ["requester": AgentDirectConnection()]
    let page = EmbeddedTabHost()
    private var claims: [String: TabClaim] = [:]
    private var releases: [String: (driver: String, observer: AnyCancellable)] = [:]
    var previews: [String: EmbeddedTabHost] = [:]
    var polls = 0
    var released: [[String: String]] = []
    var revocations = 0

    func liveTab(target: String, profile: String) -> Tab? { polls += 1; return page.tab }
    func isLive(connectionId: String) -> Bool { true }
    func soleHandoffDriver() -> AgentDirectConnection? { AgentDirectConnection() }
    @discardableResult
    func send(type: String, payloadJson: String, connectionId: String) -> Bool {
        if type == "agentSpace.athena.release" {
            precondition(connectionId == page.driver)
            released.append(try! JSONDecoder().decode([String: String].self, from: Data(payloadJson.utf8)))
        } else if type == "agentSpace.athena.revoked" { revocations += 1 }
        return true
    }

    enum Scenario: CaseIterable { case timeout, disconnect, returned, driverLost, handBack }
    static func main() async throws {
        for scenario in Scenario.allCases {
            let channel = AgentDirectChannelRegistry()
            try await channel.run(scenario)
            print("Passed", scenario)
        }
    }

    private func run(_ scenario: Scenario) async throws {
        let drives = AgentUserSpaceDriveRegistry.shared
        drives.didOperate(tabId: 1, windowId: 1, sessionId: 10)
        drives.takeControl(tabId: 1)
        var claim = TabClaim(target: "target", profile: "profile", attachment: UUID(), tabID: 1,
                             clientID: 5, requester: page.requester, driver: page.driver)
        claim.acknowledged = scenario != .timeout
        claims[claim.target] = claim
        previews[claim.target] = page
        observeRelease(claim)
        observePreview(page)
        switch scenario {
        case .timeout:
            try await Task.sleep(until: claim.deadline + .seconds(1), clock: .continuous)
        case .disconnect: disconnectPreviews(page.requester)
        case .returned: precondition(endPreview(page, activate: true))
        case .driverLost: disconnectPreviews(page.driver)
        case .handBack: drives.handBack(tabId: 1)
        }
        precondition(previews.isEmpty && claims.isEmpty)
        precondition(connections[page.requester]?.errors == (scenario == .timeout ? 1 : 0))
        precondition(revocations == (scenario == .returned ? 0 : 1))
        let count = polls
        try await Task.sleep(for: .milliseconds(350))
        precondition(count == polls)
        if scenario != .handBack {
            drives.finish(tabId: 2)
            precondition(drives.isReclaimed(tabId: 1) && released.isEmpty)
            drives.handBack(tabId: 1)
        }
        drives.finish(tabId: 1)
        precondition(releases.isEmpty)
        precondition(released == (scenario == .driverLost ? [] : [["targetId": "target", "challenge": claim.challenge]]))
    }
}
