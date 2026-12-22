// Copyright 2026 Phinomenon Inc.
// Local stand-ins for the login, the mode and the message context. The production store and its handler are compiled unchanged.
import Foundation
struct ExtensionMessageContext { let senderId: String; let payload: String }
@MainActor final class SidecarAIOutputStateStore { nonisolated static let extensionId = "sidecar" }
final class ApplicationState {
    static let shared = ApplicationState()
    var owned: UUID?
    @MainActor func ownsTrialSidebarSession(_ session: UUID) -> Bool { session == owned }
}
enum PhiPreferences { enum AthenaSettings { static var athenaActive = true } }

@main struct Check {
    @MainActor static func main() {
        let store = ChatAttentionStore.shared
        let session = UUID()
        ApplicationState.shared.owned = session
        func send(_ sender: String, _ payload: String) -> String {
            store.handle(ExtensionMessageContext(senderId: sender, payload: payload))
        }
        let ok = #"{"session":"\#(session.uuidString)","count":3}"#
        precondition(send("sidecar", ok) == "{}" && store.count == 3, "the current login's count is kept")
        precondition(send("other", ok.replacingOccurrences(of: "3", with: "9")) != "{}" && store.count == 3, "another sender is refused")
        precondition(send("sidecar", #"{"session":"\#(UUID().uuidString)","count":9}"#) != "{}" && store.count == 3, "an ended login is refused")
        precondition(send("sidecar", #"{"session":"\#(session.uuidString)","count":-1}"#) != "{}" && store.count == 3, "a negative count is refused")
        precondition(send("sidecar", #"{"session":"\#(session.uuidString)"}"#) != "{}" && store.count == 3, "a message without a count is refused")
        PhiPreferences.AthenaSettings.athenaActive = false
        precondition(send("sidecar", ok.replacingOccurrences(of: "3", with: "9")) != "{}" && store.count == 3, "outside Athena mode nothing is taken")
        PhiPreferences.AthenaSettings.athenaActive = true
        precondition(send("sidecar", #"{"session":"\#(session.uuidString)","count":0}"#) == "{}" && store.count == 0, "zero clears the mark")
        print("PASS: sidecar.chatAttention handler")
    }
}
