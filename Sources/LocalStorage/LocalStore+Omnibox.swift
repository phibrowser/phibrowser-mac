// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

extension LocalStore {
    // Only called by the admitted coordinator read closure. Resolve the active
    // persisted pin scope in the writer context, never from a UI mirror.
    //
    // The bookmarks and the Pins are
    // the core's (`omniboxBookmarks`, `omniboxPins`; docs/phi-data-core.md,
    // "The Bookmarks family", "The Pins family"): they are read from those
    // copies in the admitted job, the Pin scope is the core's, and no legacy
    // row is read; the snapshot's epoch is the sum of the writer's epoch and
    // the copies' epochs, so it advances with every writer job and with every
    // replacement. Every build sets both copies; the paths that read the legacy
    // rows stay for the harnesses (`build-scripts/test-omnibox-local-store.sh`).
    func readOmniboxSnapshot(profileID: String, spaceID: String,
                             ticket: OmniboxQueryTicket) async throws -> OmniboxNativeSearchSnapshot {
        let bookmarkSource = omniboxBookmarks
        let pinSource = omniboxPins
        return try await readForOmnibox { context, epoch in
            let owner = BookmarkOwner(profileId: profileID, spaceId: spaceID)
            if let bookmarkSource, let pinSource {
                let bookmarks = bookmarkSource.read(owner)
                let pins = pinSource.read(profileID: profileID, spaceID: spaceID)
                return OmniboxNativeSearchSnapshot(
                    mutationEpoch: String(epoch &+ bookmarks.epoch &+ pins.epoch), pinScope: pins.scope ?? "",
                    bookmarks: try OmniboxNativeSnapshotReader.readBookmarks(bookmarks.bookmarks, ticket: ticket),
                    pins: try OmniboxNativeSnapshotReader.readEntities(pins.entities, ticket: ticket))
            }
            let scope = try self.pinnedTabScope(in: context)
            guard let bookmarkSource else {
                return try OmniboxNativeSnapshotReader.read(context: context, profileID: profileID,
                    spaceID: spaceID, pinScope: scope, epoch: epoch, ticket: ticket)
            }
            let bookmarks = bookmarkSource.read(owner)
            return try OmniboxNativeSnapshotReader.read(context: context, profileID: profileID,
                spaceID: spaceID, pinScope: scope, epoch: epoch &+ bookmarks.epoch, ticket: ticket,
                bookmarkInput: .core(bookmarks.bookmarks))
        }
    }

    // An entity of the core's copies is validated in the admitted job, and
    // again in the main-actor step of the same job right before the dispatch:
    // the copies are replaced on the main actor, outside the writer's FIFO, so
    // only that check holds the entity that the dispatch acts on.
    @MainActor
    func performOmniboxEntitySelection<Result: Sendable>(
        _ entity: OmniboxNativeEntity, expectedEpoch: String, expectedPinScope: String,
        profileID: String, spaceID: String, ticket: OmniboxQueryTicket,
        dispatch: @escaping @MainActor @Sendable (OmniboxNativeEntity) throws -> Result
    ) async throws -> Result {
        let bookmarkSource = omniboxBookmarks
        let pinSource = omniboxPins
        let owner = BookmarkOwner(profileId: profileID, spaceId: spaceID)
        // Nil: the entity is validated against the store's rows.
        let fromCopies: (@Sendable (OmniboxNativeEntity, String) -> OmniboxNativeEntity?)?
        switch entity.kind {
        case .bookmark where bookmarkSource != nil:
            fromCopies = { expected, scope in
                guard let bookmarkSource, expectedPinScope == scope else { return nil }
                return OmniboxNativeSnapshotReader.validateBookmark(expected, rows: bookmarkSource.read(owner).bookmarks)
            }
        case .pin where pinSource != nil:
            fromCopies = { expected, _ in
                guard let pinSource else { return nil }
                let pins = pinSource.read(profileID: profileID, spaceID: spaceID)
                guard pins.scope == expectedPinScope else { return nil }
                return OmniboxNativeSnapshotReader.validatePin(expected, entities: pins.entities)
            }
        default:
            fromCopies = nil
        }
        return try await performOmniboxSelection(ticket: ticket, validate: { context, epoch in
            guard let fromCopies else {
                let scope = try self.pinnedTabScope(in: context)
                let actual = try OmniboxNativeSnapshotReader.validate(entity, expectedEpoch: expectedEpoch,
                    expectedPinScope: expectedPinScope, context: context, profileID: profileID,
                    spaceID: spaceID, pinScope: scope, epoch: epoch, ticket: ticket)
                return (actual, scope.rawValue)
            }
            // The scope that a bookmark check compares: the core's when its
            // Pins are there, else the store's.
            let scope = try pinSource?.read(profileID: profileID, spaceID: spaceID).scope
                ?? self.pinnedTabScope(in: context).rawValue
            guard let actual = fromCopies(entity, scope) else {
                AppLogDebug("[OmniboxNative] validate failed kind=\(entity.kind.rawValue) scope=\(scope)")
                throw OmniboxNativeQueryError.unavailable
            }
            if let error = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) { throw error }
            return (actual, scope)
        }, dispatch: { validated in
            if let fromCopies, fromCopies(validated.0, validated.1) == nil {
                throw OmniboxNativeQueryError.unavailable
            }
            return try dispatch(validated.0)
        })
    }
}
