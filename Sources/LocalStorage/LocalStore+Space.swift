// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import SwiftData

extension LocalStore {
    /// Stable id of the implicit "Default" space created on first launch so
    /// existing pinned tabs and bookmarks (where `TabDataModel.spaceId` is
    /// nil) can be attributed to a real Space row at migration time.
    static let defaultSpaceId = "default-space"

    private static let defaultSpaceName = "Default"
    static let defaultSpaceColorHex = "#3A6FF8"
    // Keep the existing view-grid-add artwork while using the semantic asset
    // name written by the current icon chooser.
    private static let defaultSpaceIconName = "phi:phi-icon-view-grid-add"

    @MainActor
    func ensureDefaultSpace(profileId: String) {
        performBackgroundWrite { context in
            do {
                let defaultSpaceId = Self.defaultSpaceId
                let defaultSpaceDescriptor = FetchDescriptor<SpaceModel>(
                    predicate: #Predicate { $0.spaceId == defaultSpaceId }
                )
                let defaultSpace: SpaceModel
                if let existing = try context.fetch(defaultSpaceDescriptor).first {
                    defaultSpace = existing
                } else if try context.fetchCount(FetchDescriptor<SpaceModel>()) == 0 {
                    let created = SpaceModel(
                        spaceId: Self.defaultSpaceId,
                        profileId: profileId,
                        name: Self.defaultSpaceName,
                        colorHex: Self.defaultSpaceColorHex,
                        iconName: Self.defaultSpaceIconName,
                        sortOrder: 0
                    )
                    context.insert(created)
                    defaultSpace = created
                } else {
                    // Other Spaces exist but the well-known default row is
                    // gone — the user deleted it and its role moved to
                    // another Space (`SpaceManager.currentDefaultSpaceId`).
                    // Recreating it here would resurrect a deleted Space,
                    // so this is strictly a first-launch (empty store)
                    // bootstrap.
                    return
                }

                // Backlink: legacy installs already have `profile.bookmarkRoot`
                // but the new `space.bookmarkRoot` is nil. Wire them up so
                // existing bookmarks remain reachable through the Space API
                // without any data movement.
                if defaultSpace.bookmarkRoot == nil,
                   let profile = try self.profile(
                       with: defaultSpace.profileId,
                       in: context,
                       createIfNeeded: false
                   ),
                   let profileRoot = profile.bookmarkRoot {
                    defaultSpace.bookmarkRoot = profileRoot
                }
            } catch {
                AppLogError("[LocalStore] ensureDefaultSpace failed: \(error)")
            }
        }
    }

    func createSpace(profileId: String,
                     name: String,
                     colorHex: String,
                     iconName: String,
                     spaceId: String = UUID().uuidString,
                     afterSpaceId: String? = nil) {
        performBackgroundWrite { context in
            do {
                try self.createSpaceBody(profileId: profileId, name: name, colorHex: colorHex,
                                         iconName: iconName, spaceId: spaceId,
                                         createdDate: nil, afterSpaceId: afterSpaceId, in: context)
            } catch {
                AppLogError("[LocalStore] createSpace failed: \(error)")
            }
        }
    }

    /// Throwing sibling used ONLY by the sync layer: `PhiSyncEngine` may write
    /// the `reconciled` / `server` baselines only after the row landed, and the
    /// fire-and-forget original swallows its own failure (§5.6).
    func createSpaceThrowing(profileId: String,
                             name: String,
                             colorHex: String,
                             iconName: String,
                             spaceId: String,
                             createdDate: Date?) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.createSpaceBody(profileId: profileId, name: name, colorHex: colorHex,
                                     iconName: iconName, spaceId: spaceId,
                                     createdDate: createdDate, in: context)
        }
    }

    /// Shared creation body. UI creation can insert after a source Space;
    /// sync creation preserves its supplied date and the append behavior.
    private func createSpaceBody(profileId: String, name: String, colorHex: String,
                                 iconName: String, spaceId: String,
                                 createdDate: Date?, afterSpaceId: String? = nil,
                                 in context: ModelContext) throws {
        // Spaces from every profile share one strip order.
        let existing = try context.fetch(FetchDescriptor<SpaceModel>(sortBy: [
            SortDescriptor(\.sortOrder), SortDescriptor(\.profileId), SortDescriptor(\.createdDate),
        ]))
        // `spaceId` is unique, so inserting a duplicate would silently overwrite the existing row
        // (profile binding and order reset, bookmark root orphaned). No caller relies on that: UI
        // creation passes a fresh UUID, and sync lands an existing row through its update branch.
        guard !existing.contains(where: { $0.spaceId == spaceId }) else {
            throw LocalStoreWriteError.spaceAlreadyExists
        }
        // Insert and shift the following Spaces in the same write so observers
        // never see the new Space briefly appended at the end of the strip.
        let anchorIndex = afterSpaceId.flatMap { id in existing.firstIndex { $0.spaceId == id } }
        let nextOrder = anchorIndex.map { $0 + 1 }
            ?? ((existing.map(\.sortOrder).max() ?? -1) + 1)
        if anchorIndex != nil {
            for (index, space) in existing.enumerated() {
                space.sortOrder = index < nextOrder ? index : index + 1
            }
        }
        let space = SpaceModel(
            spaceId: spaceId,
            profileId: profileId,
            name: name,
            colorHex: colorHex,
            iconName: iconName,
            sortOrder: nextOrder,
            createdDate: createdDate ?? Date()
        )
        context.insert(space)
        // Materialize an empty bookmark root immediately so the first
        // bookmark write in this Space doesn't have to discover it
        // lazily — `bookmarkRoot(profileId:spaceId:)` will simply
        // return what's already linked.
        _ = try self.bookmarkRoot(profileId: profileId,
                                  spaceId: spaceId,
                                  in: context,
                                  createIfNeeded: true)
    }

    func updateSpace(spaceId: String,
                     name: String? = nil,
                     colorHex: String? = nil,
                     iconName: String? = nil) {
        performBackgroundWrite { context in
            do {
                try self.updateSpaceBody(spaceId: spaceId, name: name, colorHex: colorHex,
                                         iconName: iconName, createdDate: nil, in: context)
            } catch {
                AppLogError("[LocalStore] updateSpace failed: \(error)")
            }
        }
    }

    /// Throwing sibling used ONLY by the sync layer — see `createSpaceThrowing`.
    func updateSpaceThrowing(spaceId: String, name: String?, colorHex: String?,
                             iconName: String?, createdDate: Date?) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.updateSpaceBody(spaceId: spaceId, name: name, colorHex: colorHex,
                                     iconName: iconName, createdDate: createdDate, in: context)
        }
    }

    /// Single implementation shared by both entry points; the existing body plus
    /// the optional `createdDate` the sync layer needs so a remote
    /// `created_at_ms` (merged with `min()`) really reaches the row.
    private func updateSpaceBody(spaceId: String, name: String?, colorHex: String?,
                                 iconName: String?, createdDate: Date?,
                                 in context: ModelContext) throws {
        let descriptor = FetchDescriptor<SpaceModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )
        guard let space = try context.fetch(descriptor).first else { return }
        if let name { space.name = name }
        if let colorHex { space.colorHex = colorHex }
        if let iconName { space.iconName = iconName }
        if let createdDate { space.createdDate = createdDate }
        space.updatedDate = Date()
    }

    /// Re-binds a Space to a different profile. More than a field set, which
    /// is why it isn't an `updateSpace` parameter: every bookmark row is
    /// stamped with `(profileId, profile)` and all bookmark fetches filter
    /// on them, so the Space's whole subtree must be re-stamped in the same
    /// write or its bookmarks become unreachable. Space-scoped pinned tabs
    /// are re-stamped as well so they stay with the Space. `sortOrder` is left
    /// untouched — the strip sorts by it first, so keeping the value keeps
    /// the Space's position; any tie with the new profile's existing values
    /// stays deterministic via the `getAllSpaces` tiebreaks.
    /// The default space is excluded: its bookmark root is shared with the
    /// legacy `profile.bookmarkRoot` (see `ensureDefaultSpace`), so migrating
    /// it would mutate the old profile's root.
    func changeSpaceProfile(spaceId: String, toProfileId newProfileId: String) {
        performBackgroundWrite { context in
            do {
                try self.changeSpaceProfileBody(spaceId: spaceId,
                                                toProfileId: newProfileId,
                                                in: context)
            } catch {
                AppLogError("[LocalStore] changeSpaceProfile failed: \(error)")
            }
        }
    }

    /// Throwing sibling used ONLY by the sync layer — see `createSpaceThrowing`.
    func changeSpaceProfileThrowing(spaceId: String, toProfileId newProfileId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.changeSpaceProfileBody(spaceId: spaceId,
                                            toProfileId: newProfileId,
                                            in: context)
        }
    }

    /// Single implementation shared by both entry points; the existing body,
    /// unchanged.
    private func changeSpaceProfileBody(spaceId: String, toProfileId newProfileId: String,
                                        allowingDefaultSpace: Bool = false,
                                        in context: ModelContext) throws {
        guard allowingDefaultSpace || spaceId != Self.defaultSpaceId else { return }
        let descriptor = FetchDescriptor<SpaceModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )
        guard let space = try context.fetch(descriptor).first,
              space.profileId != newProfileId else { return }
        guard let newProfile = try self.profile(with: newProfileId,
                                                in: context,
                                                createIfNeeded: true) else { return }
        // Flat fetch by spaceId rather than a walk from
        // `space.bookmarkRoot`: it also catches orphan roots left by
        // the heal-on-read path in `bookmarkRoot(profileId:spaceId:)`,
        // which would otherwise stay keyed to the old profile and
        // become unreachable.
        try retagSpaceRowsBody(spaceId: spaceId, toProfile: newProfile, in: context)
        space.profileId = newProfileId
        space.updatedDate = Date()
    }

    /// The other families' part of a Space's change of Profile: its bookmarks
    /// and, under the Space Pin scope, its Pins follow the Profile.
    func retagSpaceRowsBody(spaceId: String, toProfile newProfile: ProfileModel,
                                    in context: ModelContext) throws {
        let newProfileId = newProfile.profileId
        let rows = try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        ))
        let bookmarkTypes = [TabDataType.bookmark.rawValue,
                             TabDataType.bookmarkFolder.rawValue]
        let includesPinnedTabs = try self.pinnedTabScope(in: context) == .space
        let pinnedType = TabDataType.pinnedTab.rawValue
        for row in rows where bookmarkTypes.contains(row.type)
            || (includesPinnedTabs && row.type == pinnedType) {
            row.profileId = newProfileId
            row.profile = newProfile
        }
    }

    /// Data core branch (docs/phi-data-core.md, "The Spaces family"): the
    /// retag of `retagSpaceRowsBody` alone, after the core bound the Space,
    /// which owns the Space row.
    func retagSpaceRowsThrowing(spaceId: String, toProfileId newProfileId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            guard let newProfile = try self.profile(with: newProfileId,
                                                    in: context,
                                                    createIfNeeded: true) else { return }
            try self.retagSpaceRowsBody(spaceId: spaceId, toProfile: newProfile, in: context)
        }
    }

    /// Deletes a space row. Tagged pinned tabs / bookmarks are NOT cascade-deleted
    /// here — callers must decide whether to reassign them to another space or
    /// delete them, because the right call depends on the UX flow (e.g. confirm
    /// dialog vs. silent reassign-to-default).
    func deleteSpace(spaceId: String) {
        performBackgroundWrite { context in
            do {
                let descriptor = FetchDescriptor<SpaceModel>(
                    predicate: #Predicate { $0.spaceId == spaceId }
                )
                for space in try context.fetch(descriptor) {
                    context.delete(space)
                }
            } catch {
                AppLogError("[LocalStore] deleteSpace failed: \(error)")
            }
        }
    }

    /// Cascade helper for `SpaceManager.deleteSpace`. Removes every `TabDataModel`
    /// (pinned tabs and bookmarks, since both share that entity) carrying the
    /// supplied `spaceId`, so the rows don't linger as orphans after the Space
    /// row itself is gone. Kept separate from `deleteSpace` so callers that
    /// want a "reassign to default" UX can opt into it later without paying
    /// for the cascade.
    func deleteTaggedRows(forSpaceId spaceId: String) {
        performBackgroundWrite { context in
            do {
                let descriptor = FetchDescriptor<TabDataModel>(
                    predicate: #Predicate { $0.spaceId == spaceId }
                )
                for row in try context.fetch(descriptor) {
                    context.delete(row)
                }
            } catch {
                AppLogError("[LocalStore] deleteTaggedRows failed: \(error)")
            }
        }
    }
}

/// What the pairing reset would remove, and what it verifies is gone afterwards
/// (docs/sync.md, "Replacing this Mac's data at pairing"). Every field counts exactly the rows the
/// reset deletes, so a fresh install (default Space, Default Profile, empty bookmark roots) is all zero.
struct PhiDataCounts: Equatable, Sendable {
    /// User Spaces other than `default-space`. Agent Spaces are excluded by the caller's predicate;
    /// Incognito Spaces have no rows.
    var nonDefaultUserSpaces = 0
    /// Bookmark nodes.
    var bookmarks = 0
    /// Folders other than the canonical per-Space roots.
    var bookmarkFolders = 0
    /// Every pinned-tab row in every scope, dormant copies included.
    var pinnedTabs = 0
    /// Live URL rules.
    var urlRules = 0
    /// Soft-deleted URL rule rows, which the reset hard-deletes too.
    var softDeletedURLRules = 0

    /// Rows the owned-item wipe removes.
    var ownedItemRows: Int { bookmarks + bookmarkFolders + pinnedTabs + urlRules + softDeletedURLRules }
}

extension LocalStore {
    // MARK: - Pairing reset (docs/sync.md, "Replacing this Mac's data at pairing")

    /// Creates the `default-space` row when it is missing, even while other Spaces exist, bound to
    /// `profileId` and with its bookmark root. `ensureDefaultSpace` refuses that case on purpose: a
    /// deleted default Space must not come back by itself. The pairing reset needs the row because
    /// it deletes every other user Space and the store must keep one. An existing row is left as it
    /// is. Returns whether a row was created.
    @discardableResult
    func recreateDefaultSpaceForPairingResetThrowing(profileId: String) async throws -> Bool {
        try await performBackgroundWriteAndWaitThrowing { context in
            let defaultSpaceId = Self.defaultSpaceId
            guard try context.fetchCount(FetchDescriptor<SpaceModel>(
                predicate: #Predicate { $0.spaceId == defaultSpaceId })) == 0 else { return false }
            let lowestOrder = try context.fetch(FetchDescriptor<SpaceModel>()).map(\.sortOrder).min()
            context.insert(SpaceModel(spaceId: defaultSpaceId, profileId: profileId,
                                      name: Self.defaultSpaceName, colorHex: Self.defaultSpaceColorHex,
                                      iconName: Self.defaultSpaceIconName,
                                      sortOrder: (lowestOrder ?? 1) - 1))
            // The same root resolution as a first launch: the Profile's legacy root when it has
            // one, otherwise a new empty root linked on both the Space and the Profile.
            _ = try self.bookmarkRoot(profileId: profileId, spaceId: defaultSpaceId,
                                      in: context, createIfNeeded: true)
            return true
        }
    }

    /// Re-binds `default-space` to `profileId`, re-stamping its tagged rows like any Space rebind.
    /// Ordinary rebinds refuse the default Space because its bookmark root is shared with the old
    /// Profile's legacy root pointer. The pairing reset rebinds it only away from a Profile it is
    /// about to delete, after which nothing else reads that pointer. Only `SpaceManager` calls this,
    /// from its pairing-reset entry, which also replaces the Space's windows.
    func rebindDefaultSpaceForPairingResetThrowing(toProfileId profileId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.changeSpaceProfileBody(spaceId: Self.defaultSpaceId, toProfileId: profileId,
                                            allowingDefaultSpace: true, in: context)
        }
    }

    /// One transaction: delete every pinned-tab row (dormant included), every bookmark and folder
    /// row except the canonical roots, and HARD-delete every URL rule. Run only while the device is
    /// unpaired, so no tombstone is published for any of it. Idempotent.
    func wipePhiOwnedItemsForPairingReset() async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.deleteAllPinnedTabRowsBody(in: context)
            try self.deleteBookmarksExceptRootsBody(in: context)
            try self.hardDeleteAllURLRulesBody(in: context)
        }
    }

    /// Removes what a Profile deleted by the pairing reset leaves in the store: its `ProfileModel`
    /// row and every tab or bookmark row still stamped with it that no Space links as its root
    /// (the Profile's legacy bookmark root, Profile-scoped pins). Runs after the Profile's Spaces are
    /// gone, so nothing reachable is removed; a root `default-space` still links stays. Throws on
    /// failure and is idempotent, so a rerun converges after a crash between the Chromium deletion
    /// and this cleanup.
    func deleteProfileRowsForPairingResetThrowing(profileId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.deleteProfileRowsForPairingResetBody(profileId: profileId, in: context)
        }
    }

    /// The body of `deleteProfileRowsForPairingResetThrowing`, shared with the Pin facade.
    func deleteProfileRowsForPairingResetBody(profileId: String, in context: ModelContext) throws {
        let linkedRoots = Set(try context.fetch(FetchDescriptor<SpaceModel>()).compactMap { $0.bookmarkRoot?.guid })
        let owner: String? = profileId
        for row in try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.profileId == owner }
        )) where !linkedRoots.contains(row.guid) {
            context.delete(row)
        }
        for profile in try context.fetch(FetchDescriptor<ProfileModel>(
            predicate: #Predicate { $0.profileId == profileId }
        )) {
            context.delete(profile)
        }
    }

    /// Profile ids that still have a `ProfileModel` row. Throws instead of answering empty.
    @MainActor
    func profileRowIds() throws -> Set<String> {
        guard let context = mainContext else { throw LocalStoreWriteError.storeUnavailable }
        return Set(try context.fetch(FetchDescriptor<ProfileModel>()).map(\.profileId))
    }

    /// Counts for the pairing reset. `isExcludedSpace` names Spaces that are not user Spaces (the
    /// agent signatures, which this layer does not know about). Throws instead of answering zero:
    /// a failed read must never look like an empty store.
    @MainActor
    func phiDataCounts(isExcludedSpace: (_ name: String, _ iconName: String, _ colorHex: String) -> Bool) throws -> PhiDataCounts {
        guard let context = mainContext else { throw LocalStoreWriteError.storeUnavailable }
        var counts = PhiDataCounts()
        counts.nonDefaultUserSpaces = try context.fetch(FetchDescriptor<SpaceModel>()).filter {
            $0.spaceId != Self.defaultSpaceId && !isExcludedSpace($0.name, $0.iconName, $0.colorHex)
        }.count
        (counts.bookmarks, counts.bookmarkFolders) = try bookmarkCountsExcludingRoots(in: context)
        counts.pinnedTabs = try pinnedTabRowCount(in: context)
        (counts.urlRules, counts.softDeletedURLRules) = try urlRuleRowCounts(in: context)
        return counts
    }
}

/// Origin of a Space cascade deletion (R-M3-4a-85), affecting rules only. `.userIntent` soft-deletes with
/// `deletedDate = now`, expressing account deletion intent. `.retentionPurge` uses `context.delete`: retention
/// follows prior decisions (R-M3-4a-5); setting `deletedDate` would make §5.7 `explicitDeletions` bypass both
/// owner gates and delete still-valid remote rules. Neither origin sets `pendingLocalEdit` (R-M3-4a-69
/// classifies entry points, not shared bodies). TabDataModel and SpaceModel deletion is identical for both
/// origins.
enum SpaceCascadeOrigin {
    case userIntent
    case retentionPurge
}

extension LocalStore {
    /// Atomically removes a Space and everything tagged to it — the `SpaceModel` row, its tagged pinned tabs /
    /// bookmarks (`TabDataModel`), and its URL routing rules (`SpaceURLRule`) — in a single write/save.
    /// `SpaceManager.deleteSpace` uses this instead of issuing the three deletes as separate transactions: a
    /// crash between separate saves would otherwise leave a content-less ghost Space (or orphaned tagged
    /// rows), and the intermediate saves would briefly publish an inconsistent strip/bookmark state.
    /// `deleteSpace` / `deleteTaggedRows` / `applyURLRuleEditsThrowing` stay separate for callers that want a
    /// non-cascade or reassign-to-default flow.
    ///
    /// `origin` has no default: `SpaceManager.deleteSpace` and `PhiSpaceLocalAccess.purge` must each choose
    /// explicitly (R-M3-4a-85).
    func deleteSpaceCascade(spaceId: String, origin: SpaceCascadeOrigin) {
        performBackgroundWrite { context in
            do {
                try self.deleteSpaceCascadeBody(spaceId: spaceId, origin: origin, in: context)
            } catch {
                AppLogError("[LocalStore] deleteSpaceCascade failed: \(error)")
            }
        }
    }

    /// Throwing sibling used ONLY by the sync layer — see `createSpaceThrowing`.
    func deleteSpaceCascadeThrowing(spaceId: String, origin: SpaceCascadeOrigin) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.deleteSpaceCascadeBody(spaceId: spaceId, origin: origin, in: context)
        }
    }

    /// Single implementation shared by both entry points. Only rules branch on `origin`; TabDataModel and
    /// SpaceModel handling remains unchanged.
    func deleteSpaceCascadeBody(spaceId: String,
                                        origin: SpaceCascadeOrigin,
                                        in context: ModelContext) throws {
        try deleteSpaceOwnedRowsBody(spaceId: spaceId, origin: origin, in: context)
        for space in try context.fetch(FetchDescriptor<SpaceModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )) {
            context.delete(space)
        }
    }

    /// Data core branch (docs/phi-data-core.md, "The Spaces family"): what a
    /// user's deletion of a Space removes of the other families, after the
    /// core deleted the Space, which owns the Space row.
    func deleteSpaceOwnedRowsThrowing(spaceId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            // The URL rules are the core's: the core deleted the Space's rules
            // with it, and no legacy rule row is written.
            try self.deleteSpaceOwnedRowsBody(spaceId: spaceId, origin: .userIntent, includingRules: false,
                                              in: context)
        }
    }

    /// The other families' part of a Space's deletion: its tagged rows go,
    /// and its URL rules go (a purge) or are marked deleted (the user's).
    func deleteSpaceOwnedRowsBody(spaceId: String,
                                          origin: SpaceCascadeOrigin,
                                          includingRules: Bool = true,
                                          in context: ModelContext) throws {
        // All rule rows in this cascade share one `now` stamp.
        let now = Date()
        for row in try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )) {
            context.delete(row)
        }
        for rule in try context.fetch(FetchDescriptor<SpaceURLRule>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )) where includingRules {
            switch origin {
            case .retentionPurge:
                context.delete(rule)
            case .userIntent:
                // Soft-delete (R-M3-4a-41), leaving existing deletion dates unchanged. Never touch
                // `pendingLocalEdit`: deletion is not editing (R-M3-4a-69).
                if rule.deletedDate == nil {
                    rule.deletedDate = now
                }
            }
        }
    }

    /// Persists a new strip ordering. `orderedSpaceIds` is the full list of
    /// space ids (across every profile) in the desired top-to-bottom order;
    /// each gets its list index as `sortOrder`, so the values are globally
    /// unique and the strip sort reproduces the arrangement exactly. Ids
    /// absent from the list keep their existing `sortOrder` and rely on the
    /// `getAllSpaces` tiebreaks.
    func reorderSpaces(orderedSpaceIds: [String]) {
        performBackgroundWrite { context in
            do {
                try self.reorderSpacesBody(orderedSpaceIds: orderedSpaceIds, in: context)
            } catch {
                AppLogError("[LocalStore] reorderSpaces failed: \(error)")
            }
        }
    }

    /// How many Spaces the account holds. Separate from `getAllSpaces` because
    /// callers that only need the size pay for neither the rows nor the three
    /// sort descriptors that make the strip's order deterministic.
    @MainActor
    func spaceCount() -> Int {
        guard let context = mainContext else { return 0 }
        do {
            return try context.fetchCount(FetchDescriptor<SpaceModel>())
        } catch {
            AppLogError("[LocalStore] spaceCount failed: \(error)")
            return 0
        }
    }

    /// Throwing sibling used ONLY by the sync layer — see `createSpaceThrowing`.
    func reorderSpacesThrowing(orderedSpaceIds: [String]) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.reorderSpacesBody(orderedSpaceIds: orderedSpaceIds, in: context)
        }
    }

    /// Single implementation shared by both entry points; the existing body,
    /// unchanged.
    private func reorderSpacesBody(orderedSpaceIds: [String], in context: ModelContext) throws {
        let spaces = try context.fetch(FetchDescriptor<SpaceModel>())
        let byId = Dictionary(uniqueKeysWithValues: spaces.map { ($0.spaceId, $0) })
        for (index, spaceId) in orderedSpaceIds.enumerated() {
            byId[spaceId]?.sortOrder = index
        }
    }

    /// Returns Spaces. With `profileId == nil` (the default for the
    /// multi-profile sidebar) every Space is returned regardless of which
    /// profile it's bound to; passing an explicit profileId restricts the
    /// result to that profile (used by callers that genuinely care about a
    /// single profile's scope, e.g. seed-on-first-run checks).
    @MainActor
    func getAllSpaces(profileId: String? = nil) -> [Space] {
        guard let context = mainContext else { return [] }
        do {
            // A manual reorder assigns globally-unique sortOrders and
            // `createSpace` appends with global max+1, but legacy rows
            // (written when create numbered per-profile) and
            // `changeSpaceProfile` — which carries the old value into the
            // new profile — can still tie across (or within) profiles;
            // without stable tiebreaks the strip's interleave would
            // reshuffle between launches. profileId then createdDate makes
            // the combined order deterministic.
            let tiebreaks: [SortDescriptor<SpaceModel>] = [
                SortDescriptor(\.sortOrder),
                SortDescriptor(\.profileId),
                SortDescriptor(\.createdDate),
            ]
            let descriptor: FetchDescriptor<SpaceModel>
            if let profileId {
                descriptor = FetchDescriptor<SpaceModel>(
                    predicate: #Predicate { $0.profileId == profileId },
                    sortBy: tiebreaks
                )
            } else {
                descriptor = FetchDescriptor<SpaceModel>(
                    sortBy: tiebreaks
                )
            }
            return try context.fetch(descriptor).map { model in
                Space(spaceId: model.spaceId, profileId: model.profileId,
                      name: model.name, colorHex: model.colorHex,
                      iconName: model.iconName, sortOrder: model.sortOrder,
                      createdDate: model.createdDate, updatedDate: model.updatedDate,
                      storeIdentifier: identifier)
            }
        } catch {
            AppLogError("[LocalStore] getAllSpaces failed: \(error)")
            return []
        }
    }

    @MainActor
    func spacesPublisher(profileId: String? = nil) -> AnyPublisher<[Space], Never> {
        guard mainContext != nil else {
            return Just([]).eraseToAnyPublisher()
        }

        let subject = CurrentValueSubject<[Space], Never>([])
        let fetch = { self.getAllSpaces(profileId: profileId) }
        subject.send(fetch())

        let cancellable = NotificationCenter.default
            .publisher(for: .NSManagedObjectContextDidSave)
            .filter {
                Self.notificationContainsChanges(
                    $0,
                    matching: { $0.entity.name == SpaceModel.entityName }
                )
            }
            .receive(on: DispatchQueue.main)
            .sink { _ in subject.send(fetch()) }

        // Snapshot before downstream consumers reconcile observable objects.
        let snapshots = subject.map { spaces -> (spaces: [Space], ids: [String], content: [Space.Content]) in
            (spaces: spaces, ids: spaces.map(\.spaceId), content: spaces.map(\.content))
        }
        let changes = snapshots.removeDuplicates { lhs, rhs in
            lhs.ids == rhs.ids && lhs.content == rhs.content
        }
        return changes
            .map { $0.spaces }
            .handleEvents(receiveCancel: { cancellable.cancel() })
            .prefix(untilOutputFrom: NotificationCenter.default.publisher(
                for: Self.willCloseNotification, object: self))
            .eraseToAnyPublisher()
    }
}
