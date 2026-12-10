// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

@MainActor
extension SpaceWindowSlot: SpaceUndoWindow {
    /// How long Undo waits for a Space switch before it gives up and keeps the entry.
    private static let showTimeout: TimeInterval = 5

    var shownSpaceId: String? { activeSpaceId }

    func browserState(forSpace spaceId: String) -> BrowserState? {
        windowController(for: spaceId)?.browserState
    }

    func spaceName(_ spaceId: String) -> String? {
        SpaceManager.shared.spaces.first { $0.spaceId == spaceId }?.name
    }

    func spaceExists(_ spaceId: String) -> Bool {
        SpaceManager.shared.spaces.contains { $0.spaceId == spaceId }
    }

    func show(spaceId: String) async -> Bool {
        guard spaceExists(spaceId) else { return false }
        return await withCheckedContinuation { continuation in
            var finished = false
            let finish: (Bool) -> Void = { shown in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: shown)
            }
            activate(spaceId: spaceId,
                     onActivationFailed: { finish(false) },
                     onSwapSettled: { finish(true) })
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.showTimeout) { finish(false) }
        }
    }
}
