// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import SwiftData

extension LocalStore {

    /// Stable persisted target for URL rules that open matches in an
    /// ephemeral Kiosk window instead of a Space. This is a wire value shared
    /// with Chromium's `phi::kKioskRuleTargetId`; it must never change after
    /// rules using it have been stored.
    static let kioskURLRuleTargetId = "__phi_kiosk__"

    /// Value-typed view of a `SpaceURLRule` used at the LocalStore boundary.
    /// `applyURLRuleEditsThrowing(upserts:deletedIds:)` accepts these so callers never hold SwiftData models
    /// across contexts. The write body resolves stable `id` and writes only supplied units.
    ///
    /// Each merge unit is Optional: nil literally means omitted (§4.3 item 4 / R-M3-4a-72). Omitted units
    /// cause no writes, stamps or pending-edit contribution even if the stored value differs. Supplied units
    /// are compared against current rows and equal values also write/stamp nothing (ruling 2). Content members
    /// share one timestamp and one `ContentUnit`; a host-only change remains a whole-group wire write.
    ///
    /// Nil content preserves host/pathPrefix/askBeforeRouting and their stamp; nil spaceId preserves target
    /// and targetUpdatedDate, including concurrent remote edits; nil sortOrder preserves existing position or
    /// appends new rows; nil createdDate preserves existing dates or uses Date() on insertion. Default id
    /// remains UUID().uuidString (omission remints it, R-M3-4a-13).
    ///
    /// Field-dirty callers (M5 / 8b-4) use the synthesized memberwise initializer; the trailing extension
    /// provides a flat convenience initializer.
    struct URLRuleDraft {
        /// Content group: host/pathPrefix/askBeforeRouting share `contentUpdatedDate` (R-M3-4a-48).
        /// Construction calls `normalizedRule`, one of the three §8.1 sites, so the stored unit is a
        /// normalization fixed point.
        struct ContentUnit: Equatable {
            var host: String
            var pathPrefix: String?
            var askBeforeRouting: Bool

            init(host: String, pathPrefix: String? = nil, askBeforeRouting: Bool = false) {
                let normalized = LocalStore.normalizedRule(host: host, pathPrefix: pathPrefix)
                self.host = normalized.host
                self.pathPrefix = normalized.pathPrefix
                self.askBeforeRouting = askBeforeRouting
            }
        }

        var id: String = UUID().uuidString
        var syncId: String?
        var content: ContentUnit?
        var spaceId: String?
        var sortOrder: Int?
        var createdDate: Date?
        var contentUpdatedDate: Date?

        /// Compatibility read for pre-Task 11 callers (SpaceManager's two optimistic pushes and
        /// URLRouterTests): absent content returns its default empty host. Task 11 / 8b-4 use the content unit
        /// directly.
        var host: String { content?.host ?? "" }

        /// Compatibility read (see `host`): nil content returns nil.
        var pathPrefix: String? { content?.pathPrefix }

        /// Compatibility read (see `host`): nil content returns false.
        var askBeforeRouting: Bool { content?.askBeforeRouting ?? false }
    }

    /// Default read API excludes soft-deleted rows (`deletedDate != nil`), which are visible only to sync
    /// (R-M3-4a-51). A failed read returns [], which callers that replace a routing table must not use; they
    /// read through `readableURLRules()` instead.
    @MainActor
    func getAllURLRules() -> [SpaceRoutingRule] {
        readableURLRules() ?? []
    }

    /// Same rows as `getAllURLRules()`, but nil when the store cannot be read (no main context or a thrown
    /// fetch), so a routing-table consumer can keep its previous snapshot instead of blanking routing.
    /// `urlRulesPublisher()` reads through this API and inherits the soft-delete filter.
    @MainActor
    func readableURLRules() -> [SpaceRoutingRule]? {
        guard let context = mainContext else {
            AppLogError("[LocalStore] URL rule read skipped: no main context")
            return nil
        }
        do {
            let descriptor = FetchDescriptor<SpaceURLRule>(
                predicate: #Predicate { $0.deletedDate == nil },
                sortBy: [SortDescriptor(\.spaceId), SortDescriptor(\.sortOrder)]
            )
            return try context.fetch(descriptor).map { model in
                SpaceRoutingRule(id: model.id, spaceId: model.spaceId, host: model.host,
                                 pathPrefix: model.pathPrefix,
                                 askBeforeRouting: model.askBeforeRouting,
                                 sortOrder: model.sortOrder, createdDate: model.createdDate,
                                 syncId: model.syncId, deletedDate: model.deletedDate)
            }
        } catch {
            AppLogError("[LocalStore] URL rule read failed: \(error)")
            return nil
        }
    }

    @MainActor
    func getURLRules(forSpaceId spaceId: String) -> [SpaceRoutingRule] {
        guard let context = mainContext else { return [] }
        do {
            let descriptor = FetchDescriptor<SpaceURLRule>(
                predicate: #Predicate { $0.spaceId == spaceId && $0.deletedDate == nil },
                sortBy: [SortDescriptor(\.sortOrder)]
            )
            return try context.fetch(descriptor).map { model in
                SpaceRoutingRule(id: model.id, spaceId: model.spaceId, host: model.host,
                                 pathPrefix: model.pathPrefix,
                                 askBeforeRouting: model.askBeforeRouting,
                                 sortOrder: model.sortOrder, createdDate: model.createdDate,
                                 syncId: model.syncId, deletedDate: model.deletedDate)
            }
        } catch {
            AppLogError("[LocalStore] getURLRules(forSpaceId:) failed: \(error)")
            return []
        }
    }

    // MARK: - Sole public write entry (R-M3-4a-49 / §4.3 item 5)

    /// Apply all changes from one editor Save/agent call in one transaction. There is no nonthrowing sibling:
    /// absent `writeActor` throws `.storeUnavailable`; any body error makes `performThrowing` roll back the
    /// entire batch. Callers must distinguish silent failure from successful landing (R-M3-3-14).
    func applyURLRuleEditsThrowing(upserts: [URLRuleDraft], deletedIds: Set<String>) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try self.applyURLRuleEditsBody(upserts: upserts, deletedIds: deletedIds, in: context)
        }
    }

    /// Eight steps within one context.
    private func applyURLRuleEditsBody(upserts: [URLRuleDraft],
                                       deletedIds: Set<String>,
                                       in context: ModelContext) throws {
        // Step 1: one `now`, one full-table fetch including soft-deleted rows (R-M3-4a-56), and two indices.
        // Index stable IDs across the entire table, not per target-Space bucket (R-M3-4a-80).
        let now = Date()
        var rows = try context.fetch(FetchDescriptor<SpaceURLRule>())
        var byId: [String: SpaceURLRule] = [:]
        var bySyncId: [String: SpaceURLRule] = [:]
        for row in rows {
            byId[row.id] = row
            if let syncId = row.syncId {
                bySyncId[syncId] = row
            }
        }
        var touchedBuckets: Set<String> = []
        // Step 8 inputs: rows with an explicit sortOrder and rows inserted in step 6, ranked with Int.max.
        var placements: [String: Int] = [:]
        var insertedIds: Set<String> = []
        // Step 9 inputs: rows named by this batch, and those that actually wrote a unit in steps 4/5.
        var upsertedIds: [String] = []
        var wroteUnit: Set<String> = []

        for draft in upserts {
            // Step 2: resolve by draft.id, then draft.syncId. A syncId match also adopts draft.id (ruling 3
            // legacy fallback): editor Row initialization replaces legacy non-UUID IDs, so syncId preserves
            // identity.
            var located = byId[draft.id]
            var adoptsDraftId = false
            if located == nil, let syncId = draft.syncId, let bySync = bySyncId[syncId] {
                located = bySync
                adoptsDraftId = true
            }
            // Step 2b: a soft-deleted match (R-M3-4a-104 / ruling 8). The index includes rows already
            // soft-deleted by M2 or inbound tombstones.
            var mintsFreshId = false
            if let row = located, row.deletedDate != nil {
                guard draft.syncId == nil else {
                    // Sync landing must use its two per-row primitives, never this entry: fail closed.
                    throw LocalStoreWriteError.rowAlreadyMapped
                }
                // Editor/agent path: leave the soft-deleted row untouched while it awaits tombstone `.applied`
                // or §8.4.7's 30-day purge. Insert with a fresh ID instead, since the old row still owns
                // draft.id under the unique constraint.
                located = nil
                mintsFreshId = true
            }

            if let row = located {
                // Step 3: two identity guards, matching LocalStore+Bookmark.swift:2196-2199. A row can claim
                // identity only once: changing UUID would leave the old identity without a local row and cause
                // diff to tombstone its remote entity.
                if let draftSyncId = draft.syncId {
                    // (a) The row already has another syncId.
                    if let rowSyncId = row.syncId, rowSyncId != draftSyncId {
                        throw LocalStoreWriteError.rowAlreadyMapped
                    }
                    // (b) Another local row ID already owns this syncId.
                    if let owner = bySyncId[draftSyncId], owner !== row {
                        throw LocalStoreWriteError.rowAlreadyMapped
                    }
                    if row.syncId == nil {
                        // Claiming is not editing: write identity without stamping or setting pending edit.
                        row.syncId = draftSyncId
                        bySyncId[draftSyncId] = row
                    }
                }
                if adoptsDraftId {
                    byId[row.id] = nil
                    row.id = draft.id
                    byId[draft.id] = row
                }
                let rowId = row.id
                upsertedIds.append(rowId)

                // Step 4: content members share one stamp (R-M3-4a-48). Skip nil units entirely. Normalize
                // supplied units idempotently (§8.1's third site; landing bypasses drafts), compare each
                // field, and write only differences plus contentUpdatedDate = now. Equal content writes
                // nothing.
                if let unit = draft.content {
                    let normalized = LocalStore.normalizedRule(host: unit.host, pathPrefix: unit.pathPrefix)
                    var contentChanged = false
                    if row.host != normalized.host {
                        row.host = normalized.host
                        contentChanged = true
                    }
                    if row.pathPrefix != normalized.pathPrefix {
                        row.pathPrefix = normalized.pathPrefix
                        contentChanged = true
                    }
                    if row.askBeforeRouting != unit.askBeforeRouting {
                        row.askBeforeRouting = unit.askBeforeRouting
                        contentChanged = true
                    }
                    if contentChanged {
                        row.contentUpdatedDate = now
                        wroteUnit.insert(rowId)
                    }
                }

                // Step 5: nil target preserves spaceId and targetUpdatedDate even after concurrent remote
                // edits (§4.3 item 4); only record the current bucket. A changed target updates both fields
                // and records old/new buckets for normalization. Preserve syncId and content: changing target
                // moves the same row between buckets (R-M3-4a-80).
                if let spaceId = draft.spaceId {
                    if spaceId != row.spaceId {
                        touchedBuckets.insert(row.spaceId)
                        row.spaceId = spaceId
                        row.targetUpdatedDate = now
                        wroteUnit.insert(rowId)
                    }
                    touchedBuckets.insert(spaceId)
                } else {
                    touchedBuckets.insert(row.spaceId)
                }
                if let sortOrder = draft.sortOrder {
                    placements[rowId] = sortOrder
                }
            } else {
                // Step 6: insert after no identity match, or a nil-syncId draft matching a soft-deleted row
                // (step 2b). New rows cannot inherit missing units; reject incomplete drafts instead of
                // silently reporting success (R-M3-3-14).
                guard let unit = draft.content, let spaceId = draft.spaceId else {
                    throw LocalStoreWriteError.noCandidateSurvived
                }
                let normalized = LocalStore.normalizedRule(host: unit.host, pathPrefix: unit.pathPrefix)
                // Mint syncId on insertion (R-M3-4a-23), or preserve a supplied draft.syncId for sync landing.
                let syncId = draft.syncId ?? UUID().uuidString.lowercased()
                // Apply step 3 guard (b) before insertion.
                guard bySyncId[syncId] == nil else {
                    throw LocalStoreWriteError.rowAlreadyMapped
                }
                // Use draft.id if no row matched, preserving the editor row's position (R-M3-4a-101). Mint a
                // fresh UUID when a soft-deleted row owns that ID.
                let id = mintsFreshId ? UUID().uuidString.lowercased() : draft.id
                // Ruling 5: do not mint a content stamp for new rows; baseline-free projection uses
                // contentUpdatedDate ?? createdDate, and createdDate is current. sortOrder is a placeholder
                // normalized in step 8.
                let row = SpaceURLRule(
                    id: id,
                    spaceId: spaceId,
                    host: normalized.host,
                    pathPrefix: normalized.pathPrefix,
                    askBeforeRouting: unit.askBeforeRouting,
                    sortOrder: Int.max,
                    createdDate: draft.createdDate ?? Date(),
                    syncId: syncId,
                    contentUpdatedDate: draft.contentUpdatedDate,
                    targetUpdatedDate: nil,
                    deletedDate: nil,
                    pendingLocalEdit: true,
                    mergePartnerSyncId: nil
                )
                context.insert(row)
                rows.append(row)
                byId[id] = row
                bySyncId[syncId] = row
                insertedIds.insert(id)
                upsertedIds.append(id)
                if let sortOrder = draft.sortOrder {
                    placements[id] = sortOrder
                }
                touchedBuckets.insert(spaceId)
            }
        }

        // Step 7: soft-delete deletedIds (R-M3-4a-41) without touching pendingLocalEdit; deletion is not
        // editing (R-M3-4a-69). Ignore absent rows instead of throwing rowNotFound, since concurrent landing
        // may have hard-deleted them. Record their buckets to close index gaps.
        for id in deletedIds {
            guard let row = byId[id], row.deletedDate == nil else { continue }
            row.deletedDate = now
            touchedBuckets.insert(row.spaceId)
        }

        // Step 8: densify each touched bucket's live rows. Sort unplaced rows by prior (sortOrder, id), with
        // new rows at Int.max. Sort explicitly placed rows by (requested index, id), inserting each at
        // min(requested index, current count). Write only changed final 0…n-1 indices, without stamps
        // (R-M3-4a-11) or additional pending-edit flags.
        var reorderedIds: Set<String> = []
        for bucket in touchedBuckets {
            let live = rows.filter { $0.spaceId == bucket && $0.deletedDate == nil }
            var sequence = live
                .filter { placements[$0.id] == nil }
                .sorted { lhs, rhs in
                    let l = insertedIds.contains(lhs.id) ? Int.max : lhs.sortOrder
                    let r = insertedIds.contains(rhs.id) ? Int.max : rhs.sortOrder
                    if l != r { return l < r }
                    return lhs.id < rhs.id
                }
            let placed = live
                .filter { placements[$0.id] != nil }
                .sorted { lhs, rhs in
                    let l = placements[lhs.id] ?? Int.max
                    let r = placements[rhs.id] ?? Int.max
                    if l != r { return l < r }
                    return lhs.id < rhs.id
                }
            for row in placed {
                let requested = placements[row.id] ?? sequence.count
                sequence.insert(row, at: min(max(requested, 0), sequence.count))
            }
            for (index, row) in sequence.enumerated() where row.sortOrder != index {
                row.sortOrder = index
                reorderedIds.insert(row.id)
            }
        }

        // Step 9: set pendingLocalEdit only for upsert rows whose content, target or position actually changed
        // in steps 4/5/8 (§4.3). Neither omitted nor equal units contribute. Do not rewrite flags already
        // true.
        for id in upsertedIds where wroteUnit.contains(id) || reorderedIds.contains(id) {
            if let row = byId[id], !row.pendingLocalEdit {
                row.pendingLocalEdit = true
            }
        }
    }

    @MainActor
    func urlRulesPublisher() -> AnyPublisher<[SpaceRoutingRule], Never> {
        guard mainContext != nil else {
            AppLogError("[LocalStore] urlRulesPublisher: no main context")
            return Empty<[SpaceRoutingRule], Never>().eraseToAnyPublisher()
        }

        // A failed read emits nothing, so subscribers keep their last good snapshot (a nil initial value is
        // dropped by the compactMap below).
        let fetch = { self.readableURLRules() }
        let subject = CurrentValueSubject<[SpaceRoutingRule]?, Never>(fetch())

        let cancellable = NotificationCenter.default
            .publisher(for: .NSManagedObjectContextDidSave)
            .filter {
                Self.notificationContainsChanges(
                    $0,
                    matching: { $0.entity.name == SpaceURLRule.entityName }
                )
            }
            .receive(on: DispatchQueue.main)
            .sink { _ in
                if let rules = fetch() { subject.send(rules) }
            }

        return subject
            .compactMap { $0 }
            .removeDuplicates()
            .handleEvents(receiveCancel: { cancellable.cancel() })
            .prefix(untilOutputFrom: NotificationCenter.default.publisher(
                for: Self.willCloseNotification, object: self))
            .eraseToAnyPublisher()
    }

    // MARK: - Normalization (§8.1 fixed-point function)

    // Internal static methods on LocalStore; §8.1 introduces no namespace. Called for local edits
    // (URLRuleDraft.ContentUnit.init), inbound planning (URLRuleKind, Task 7), and landing
    // (applyURLRuleEditsBody/upsertURLRuleBody).

    /// Idempotent: normalizedRule(normalizedRule(x)) == normalizedRule(x). Proof in §8.1; CASE U-6.
    static func normalizedRule(host: String, pathPrefix: String?)
        -> (host: String, pathPrefix: String?) {
        (host: normalizedHost(host), pathPrefix: normalizedPathPrefix(pathPrefix))
    }

    /// Host normalization (R-M3-4a-21 / §8.1). Scan the right edge once with one character set: separate
    /// dot-stripping and whitespace-trimming passes are not fixed points for alternating suffixes, and
    /// repeated passes need an unjustified bound.
    static func normalizedHost(_ raw: String) -> String {
        var s = Substring(raw).drop(while: { $0.isWhitespace || $0.isNewline })
        while let last = s.last, last.isWhitespace || last.isNewline || last == "." {
            s = s.dropLast()
        }
        return String(s).lowercased()
    }

    /// Path normalization (R-M3-4a-21 / §8.1). Preserve step order: stripping trailing slashes before decoding
    /// lets re-encoding restore them because slash is urlPathAllowed. Then /foo%2F normalizes to /foo/ while
    /// /foo/ becomes /foo; worse, /%2F becomes // then nil, silently broadening the rule. Slash and nil
    /// differ: nil matches any path, slash only the root (URLRouter.swift:80-86; phi_url_router.cc:64-78).
    ///
    /// Both the Swift URLRouter and C++ phi::PhiURLRouter compare against the percent-encoded canonical path,
    /// so stored prefixes must use that form regardless of user input.
    static func normalizedPathPrefix(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "/" { return "/" }                                          // 0
        guard !trimmed.isEmpty else { return nil }                                // 1
        var s = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed                  // 2
        s = s.removingPercentEncoding ?? s                                        // 3
        s = s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s  // 4
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }                  // 5
        return s                                                                  // 6
    }

}

extension LocalStore.URLRuleDraft {
    /// Flat convenience initializer supplying content and spaceId for Task 11's four construction sites and
    /// the agent router (SpaceURLRulesEditor.swift:143-149; AgentSpaceRouter+Management.swift:247-252,
    /// 308-311, 350-353). Nil spaceId supports older callers whose SpaceManager.setAllRules/setRules supplies
    /// the target. Field-dirty callers (M5 / 8b-4) use memberwise initialization directly.
    init(id: String = UUID().uuidString,
         host: String,
         pathPrefix: String? = nil,
         askBeforeRouting: Bool = false,
         spaceId: String? = nil,
         sortOrder: Int? = nil,
         createdDate: Date? = nil,
         syncId: String? = nil,
         contentUpdatedDate: Date? = nil) {
        self.init(id: id,
                  syncId: syncId,
                  content: ContentUnit(host: host,
                                       pathPrefix: pathPrefix,
                                       askBeforeRouting: askBeforeRouting),
                  spaceId: spaceId,
                  sortOrder: sortOrder,
                  createdDate: createdDate,
                  contentUpdatedDate: contentUpdatedDate)
    }
}
