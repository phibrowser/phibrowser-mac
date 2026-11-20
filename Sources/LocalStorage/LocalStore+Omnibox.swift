// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

extension LocalStore {
    // Only called by the admitted coordinator read closure. Resolve the active
    // persisted pin scope in the writer context, never from a UI mirror.
    //
    // On the data core's integration branch the bookmarks are the core's
    // (`omniboxBookmarks`, docs/phi-data-core.md, "The Bookmarks family"):
    // they are read from that source in the same admitted job as the Pins, and
    // the snapshot's epoch is the sum of the writer's epoch and the source's,
    // so it advances with every writer job and with every replacement of the
    // bookmarks. The open-source build has no source and reads its rows.
    func readOmniboxSnapshot(profileID: String, spaceID: String,
                             ticket: OmniboxQueryTicket) async throws -> OmniboxNativeSearchSnapshot {
        let bookmarkSource = omniboxBookmarks
        return try await readForOmnibox { context, epoch in
            let scope = try self.pinnedTabScope(in: context)
            guard let bookmarkSource else {
                return try OmniboxNativeSnapshotReader.read(context: context, profileID: profileID,
                    spaceID: spaceID, pinScope: scope, epoch: epoch, ticket: ticket)
            }
            let bookmarks = bookmarkSource.read(BookmarkOwner(profileId: profileID, spaceId: spaceID))
            return try OmniboxNativeSnapshotReader.read(context: context, profileID: profileID,
                spaceID: spaceID, pinScope: scope, epoch: epoch &+ bookmarks.epoch, ticket: ticket,
                bookmarkInput: .core(bookmarks.bookmarks))
        }
    }

    // A bookmark of the core's source is validated in the admitted job, and
    // again in the main-actor step of the same job right before the dispatch:
    // the source is replaced on the main actor, outside the writer's FIFO, so
    // only that check holds the bookmark that the dispatch acts on.
    @MainActor
    func performOmniboxEntitySelection<Result: Sendable>(
        _ entity: OmniboxNativeEntity, expectedEpoch: String, expectedPinScope: String,
        profileID: String, spaceID: String, ticket: OmniboxQueryTicket,
        dispatch: @escaping @MainActor @Sendable (OmniboxNativeEntity) throws -> Result
    ) async throws -> Result {
        let bookmarkSource = entity.kind == .bookmark ? omniboxBookmarks : nil
        let owner = BookmarkOwner(profileId: profileID, spaceId: spaceID)
        return try await performOmniboxSelection(ticket: ticket, validate: { context, epoch in
            let scope = try self.pinnedTabScope(in: context)
            guard let bookmarkSource else {
                return try OmniboxNativeSnapshotReader.validate(entity, expectedEpoch: expectedEpoch,
                    expectedPinScope: expectedPinScope, context: context, profileID: profileID,
                    spaceID: spaceID, pinScope: scope, epoch: epoch, ticket: ticket)
            }
            guard expectedPinScope == scope.rawValue,
                  let actual = OmniboxNativeSnapshotReader.validateBookmark(
                    entity, rows: bookmarkSource.read(owner).bookmarks) else {
                AppLogDebug("[OmniboxNative] validate failed kind=bookmark scope=\(scope.rawValue)")
                throw OmniboxNativeQueryError.unavailable
            }
            if let error = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) { throw error }
            return actual
        }, dispatch: { validated in
            if let bookmarkSource,
               OmniboxNativeSnapshotReader.validateBookmark(validated, rows: bookmarkSource.read(owner).bookmarks) == nil {
                throw OmniboxNativeQueryError.unavailable
            }
            return try dispatch(validated)
        })
    }
}
