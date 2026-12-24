// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation

/// How many of the account's Athena conversations hold something for the
/// person: rows not read, or cards waiting for an answer. Athena's service
/// owns the number and its rule; the Chat button shows a mark while it is
/// above zero (docs/companion-apps.md, `sidecar.chatAttention`). Zero in
/// every build and mode that is not the trial's Athena mode.
@MainActor
final class ChatAttentionStore: ObservableObject {
    static let shared = ChatAttentionStore()

    @Published private(set) var count = 0

    func update(count: Int) {
        let next = max(0, count)
        if next != self.count { self.count = next }
    }

    func clear() {
        update(count: 0)
    }
}

// MARK: - Sidecar message

#if ATHENA_CANARY_TRIAL
extension ChatAttentionStore {
    /// `sidecar.chatAttention { session, count }` from the built-in Sidecar's
    /// worker. A count for a login that has ended, or sent outside Athena
    /// mode, is refused and changes nothing.
    func handle(_ context: ExtensionMessageContext) -> String {
        struct Request: Decodable {
            let session: UUID
            let count: Int
        }
        guard context.senderId == SidecarAIOutputStateStore.extensionId,
              let request = try? JSONDecoder().decode(Request.self, from: Data(context.payload.utf8)),
              request.count >= 0,
              ApplicationState.shared.ownsTrialSidebarSession(request.session),
              PhiPreferences.AthenaSettings.athenaActive else {
            return #"{"error":"unavailable"}"#
        }
        update(count: request.count)
        return "{}"
    }
}
#endif
