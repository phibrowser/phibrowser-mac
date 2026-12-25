// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PostHog

// MARK: - Progress

/// One unit of a run as the window draws it: what it is called, and whether it
/// is a Profile or a Space.
struct BrowserMigrationRunUnit: Equatable {
    let name: String
    let isSpace: Bool
}

/// Which unit of a run is being worked on, and the whole list it is worked
/// through. Coarse on purpose: the per-item signals the Chromium side sends up
/// carry no item identity and no total, so a finer bar would be fiction — but
/// the units themselves are known from the plan, so the window lists them.
struct BrowserMigrationProgress: Equatable {
    /// Zero-based; the view counts from one. Always a valid index into
    /// `units`: every value is built by the run, which never leaves the list.
    let unitIndex: Int
    /// In the order the run works through them, so the window renders the list
    /// rather than rebuilding it from the plan.
    let units: [BrowserMigrationRunUnit]

    var unitCount: Int { units.count }
    var currentUnit: BrowserMigrationRunUnit { units[unitIndex] }
}

// MARK: - The run

/// Runs a Migration plan. Process-level rather than window-level: closing the
/// wizard does not interrupt a run, and reopening the menu item returns to the
/// live progress or to the report of the run that just finished.
///
/// Work is strictly serial — one unit at a time, every Profile before any
/// Space — and best effort: a unit that fails is recorded and the run carries
/// on to the next one. Nothing is rolled back, and a failure never disturbs
/// browsing.
@MainActor
final class BrowserMigrationRunner: ObservableObject {
    static let shared = BrowserMigrationRunner()

    enum State {
        case idle
        case running(BrowserMigrationProgress)
        case finished(BrowserMigrationReport)
    }

    @Published private(set) var state: State = .idle

    /// The source the run in flight — or the finished one whose report is
    /// still up — was started from. The report interpolates its name, and must
    /// read it from here rather than from the wizard's pick: a run outlives
    /// its window, and the window reopened over the report may have moved the
    /// pick on since.
    @Published private(set) var runSource: BrowserMigrationSourceKind?

    private var outcomes = BrowserMigrationOutcomes()

    private init() {}

    var isIdle: Bool {
        if case .idle = state { return true }
        return false
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// Starts `plan` and reports whether it started. A run already in flight
    /// is left alone: the wizard returns to its progress rather than putting a
    /// second run against the same source in the air. A pinned-tab scope
    /// migration job in flight refuses the same way (B-3 stage 1, design 3.6):
    /// the plan's pinned owners are fanned out from the row's scope, which is
    /// about to move.
    ///
    /// `source` is what the plan was built from: the plan names source profiles
    /// and Spaces, and this says which browser they came out of — the importer
    /// type each Profile's data is pulled through and the directory its
    /// extensions are counted in.
    @discardableResult
    func start(plan: BrowserMigrationPlan, source: BrowserMigrationSourceKind) -> Bool {
        guard !isRunning, !BrowserDataActivity.pinScopeMigrationIsPending else { return false }
        let units = Self.units(of: plan)
        guard !units.isEmpty else { return false }
        AppLogInfo("[BrowserMigration] run started: \(plan.profiles.count) Profiles, "
            + "\(units.count - plan.profiles.count) Spaces")
        outcomes = BrowserMigrationOutcomes()
        runSource = source
        // Set here rather than in the task so the wizard has progress to draw
        // the moment it switches step.
        state = .running(Self.progress(at: 0, in: units))
        Task { await run(plan: plan, source: source, units: units) }
        return true
    }

    /// Clears a finished run's report so the wizard opens on the source list
    /// again. A run in flight is left alone.
    func dismissReport() {
        if case .finished = state { state = .idle }
    }

    // MARK: - The already-migrated mark

    /// Stands a mark up in tests, which have no bound account to read one
    /// from. Always nil in production.
    static var migratedSourcesOverrideForTesting: Set<String>?

    /// Whether this account has already completed a Migration from `source` —
    /// what the wizard warns on before starting a second one. The mark is per
    /// account: signing into another lifts it, since that account's data is
    /// empty anyway, and a guest session carries its own, which the
    /// guest→account data migration deliberately does not bring across.
    static func hasMigrated(from source: BrowserMigrationSourceKind) -> Bool {
        if let migratedSourcesOverrideForTesting {
            return migratedSourcesOverrideForTesting.contains(source.rawValue)
        }
        return accountDefaults?.migratedBrowserSources().contains(source.rawValue) ?? false
    }

    private static var accountDefaults: AccountUserDefaults? {
        AccountController.shared.localDataAccount?.userDefaults
    }

    // MARK: - Units

    /// One step of a run: a Profile, with its history, cookies and extensions,
    /// or one Space bound to it, with its Bookmarks and pinned entries.
    private struct Unit {
        let name: String
        let profile: BrowserMigrationPlannedProfile
        /// Nil for the Profile's own unit.
        let space: BrowserMigrationPlannedSpace?

        /// What the progress publishes for this unit — the name and the kind,
        /// without the planned records the run itself works from.
        var published: BrowserMigrationRunUnit {
            BrowserMigrationRunUnit(name: name, isSpace: space != nil)
        }
    }

    /// Every Profile ahead of every Space, so a Space always has its Profile
    /// by the time its unit runs; then the Spaces in the source's own order
    /// across Profiles (`spacesInSourceOrder` says why).
    private static func units(of plan: BrowserMigrationPlan) -> [Unit] {
        plan.profiles.map { Unit(name: $0.displayName, profile: $0, space: nil) }
            + plan.spacesInSourceOrder.map {
                Unit(name: $0.space.name, profile: $0.profile, space: $0.space)
            }
    }

    private static func progress(
        at index: Int, in units: [Unit]
    ) -> BrowserMigrationProgress {
        BrowserMigrationProgress(unitIndex: index, units: units.map(\.published))
    }

    /// The progress a run of `plan` publishes while it is on unit `index` —
    /// the value the window renders, off the same walk the run itself makes.
    /// Exposed for the suite that pins the unit list against the plan.
    static func progress(at index: Int, of plan: BrowserMigrationPlan)
        -> BrowserMigrationProgress {
        progress(at: index, in: units(of: plan))
    }

    private func run(
        plan: BrowserMigrationPlan,
        source: BrowserMigrationSourceKind,
        units: [Unit]
    ) async {
        // One importer for the whole run. It holds the continuations the
        // Chromium-side completion resumes, so it has to outlive each unit —
        // and no longer than the run, since it observes that completion for as
        // long as it exists.
        let importer = BrowserDataImporter()
        for (index, unit) in units.enumerated() {
            state = .running(Self.progress(at: index, in: units))
            if let space = unit.space {
                await create(space, of: unit.profile)
            } else {
                await create(unit.profile, from: source, through: importer)
            }
        }
        // The pinned entries go last, one import for each Profile with every
        // Space that the plan gave them, so that the copies of one entry
        // share a lineage and a later widening of the scope merges them, as
        // the legacy lineage did (docs/phi-data-core.md, "The Pins family").
        for profile in plan.profiles {
            guard let profileID = outcomes.profileIDs[profile.sourceProfileKey],
                  let spaces = createdSpaces[profile.sourceProfileKey] else { continue }
            let landed = await persistPinnedTabs(of: profile, profileID: profileID, spaces: spaces)
            for space in spaces {
                backfillFavicons(profileID: profileID, spaceID: space.spaceID,
                                 pinnedGUIDs: landed[space.spaceID] ?? [])
            }
        }
        AppLogInfo("[BrowserMigration] run finished: created "
            + "\(outcomes.profileIDs.count) Profiles, \(outcomes.spaceIDs.count) Spaces")
        // Once per run, whatever it left behind: the source and what was
        // actually created — counts only, never a name or a path.
        PostHogSDK.shared.capture("browser_migration_finished", properties: [
            "source_browser": source.rawValue,
            "profiles_created": outcomes.profileIDs.count,
            "spaces_created": outcomes.spaceIDs.count,
        ])
        // Marked only by a run that reached the end and created something:
        // one cut short by a quit, or one whose every Profile failed, left no
        // first copy for a second run to duplicate.
        if !outcomes.profileIDs.isEmpty {
            Self.accountDefaults?.addMigratedBrowserSource(source.rawValue)
        }
        state = .finished(.folded(
            plan: plan, outcomes: outcomes, requestedDataTypes: Set(source.requestedDataTypes)))
    }

    private func create(
        _ planned: BrowserMigrationPlannedProfile,
        from source: BrowserMigrationSourceKind,
        through importer: BrowserDataImporter
    ) async {
        let profileID = await withCheckedContinuation { continuation in
            ProfileManager.shared.addProfile(displayName: planned.displayName) {
                continuation.resume(returning: $0)
            }
        }
        guard let profileID else {
            AppLogWarn("[BrowserMigration] couldn't create Profile \(planned.displayName)")
            return
        }
        outcomes.profileIDs[planned.sourceProfileKey] = profileID
        await importBrowserData(
            of: planned, from: source, into: profileID, through: importer)
    }

    /// Moves the source profile's history, cookies and extensions into the
    /// Profile just created for it, from the directory the plan names for it —
    /// several Profiles may read one. The Profile is named by its on-disk
    /// basename, so no window is opened on it — a Profile Migration creates has
    /// none, and the user's own window must not be moved to make one.
    ///
    /// One Profile at a time, which the serial run gives for free: the
    /// Chromium-side completion is keyed by browser type alone, so a second
    /// import from the same source in flight would be indistinguishable from
    /// this one's.
    ///
    /// What comes back is a single flag for the whole request, and it is worth
    /// no more than the report claims of it: the extension installs it starts
    /// run on in the background with no way back here, and a denied Keychain
    /// prompt makes the importer skip the cookies while still reporting
    /// success. A Profile whose import fails is recorded and the run moves on
    /// to the next unit.
    private func importBrowserData(
        of planned: BrowserMigrationPlannedProfile,
        from source: BrowserMigrationSourceKind,
        into profileID: String,
        through importer: BrowserDataImporter
    ) async {
        let imported = await importer.importDataIntoProfile(
            source.browserType,
            destinationProfileId: profileID,
            sourceProfileDirectory: planned.sourceDirectory,
            dataTypes: source.migrationDataTypes)
        guard imported else {
            AppLogWarn("[BrowserMigration] couldn't import \(source.displayName) data "
                + "into Profile \(planned.displayName)")
            return
        }
        outcomes.profileExtensionCounts[planned.sourceProfileKey] =
            BrowserDataImporter.webStoreExtensionCount(
                userDataURL: source.userDataURL,
                sourceProfileDirectory: planned.sourceDirectory)
    }

    private func create(
        _ planned: BrowserMigrationPlannedSpace,
        of profile: BrowserMigrationPlannedProfile
    ) async {
        // Its Profile failed, so there is nothing to bind the Space to. The
        // report says the Space was not created and the run carries on.
        guard let profileID = outcomes.profileIDs[profile.sourceProfileKey] else {
            AppLogWarn("[BrowserMigration] skipping Space \(planned.name): "
                + "Profile \(profile.displayName) wasn't created")
            return
        }
        // Not made active: a run started in the background must not move the
        // user's current window. The report's button is how they switch.
        // Its Bookmarks and Pins are written right after, so it waits until
        // the bookmark store can write into the new Space.
        guard let spaceID = await SpaceManager.shared.createSpaceReadyForContent(
            name: planned.name,
            colorHex: planned.colorHex,
            iconName: planned.iconName,
            profileId: profileID,
            makeDefaultActive: false
        ) else {
            AppLogWarn("[BrowserMigration] couldn't create Space \(planned.name)")
            return
        }
        outcomes.spaceIDs[planned.sourceSpaceID] = spaceID
        // A Space's colour is its theme: the `colorHex` above is a cache the
        // theme re-derives, so pinning the theme is what makes the colour
        // stick — and what the sidebar and window actually render.
        SpaceManager.shared.setTheme(forSpaceId: spaceID, themeId: planned.themeID)
        await ImportTargetLock.shared.holding(spaceID) {
            // The Space's Bookmarks land here, into a Space that must not be
            // deleted or re-profiled underneath them, which is what the lock
            // refuses for as long as it is held. Its pinned entries go after
            // every Space of the run exists (`run`).
            await persistBookmarks(of: planned, profileID: profileID, spaceID: spaceID)
        }
        createdSpaces[profile.sourceProfileKey, default: []].append(
            (ownerSpaceID: planned.sourceSpaceID, spaceID: spaceID))
    }

    /// The Spaces that the run created, by the source Profile's key, with the
    /// source Space whose pinned entries they take.
    private var createdSpaces: [String: [(ownerSpaceID: String, spaceID: String)]] = [:]

    /// Holds the import lock of every Space in `spaceIDs` around `body`.
    private func holdingAll(_ spaceIDs: ArraySlice<String>, _ body: () async -> Void) async {
        guard let first = spaceIDs.first else {
            await body()
            return
        }
        await ImportTargetLock.shared.holding(first) {
            await holdingAll(spaceIDs.dropFirst(), body)
        }
    }

    /// Hands the Space's rows to the favicon backfill: the pinned entries the
    /// run recorded for it, then its Bookmarks read back from the store in
    /// sidebar order. Which of them are asked, and what is written, is the
    /// backfill's decision alone.
    private func backfillFavicons(profileID: String, spaceID: String, pinnedGUIDs: [String]) {
        var guids = pinnedGUIDs
        if let store = AccountController.shared.localDataAccount?.localStorage {
            guids += FaviconBackfill.bookmarkGUIDs(
                in: store.bookmarkStore.tree(of: BookmarkOwner(profileId: profileID, spaceId: spaceID)))
        }
        FaviconBackfill.shared.enqueue(profileId: profileID, guids: guids)
    }

    /// Writes the source Space's own tree into the Space just created for it,
    /// with no landing folder — the Space holds nothing else to keep it apart
    /// from.
    ///
    /// The outcome comes from the write itself rather than from any import
    /// completion signal, and a Space whose Bookmarks are dropped is recorded
    /// and left behind — the run carries on to the next unit either way.
    private func persistBookmarks(
        of planned: BrowserMigrationPlannedSpace,
        profileID: String,
        spaceID: String
    ) async {
        // No Mac-side tree to write: the source's bookmarks arrive through the
        // Chromium importer instead.
        guard let bookmarkRoot = planned.bookmarkRoot else { return }
        guard let store = AccountController.shared.localDataAccount?.localStorage else {
            AppLogWarn("[BrowserMigration] no local store for \(planned.name)'s Bookmarks")
            return
        }
        // Through the bookmark facade, in chunks: the tree at the front of the
        // new Space's root, with no landing folder.
        let rows = LocalStore.arcImportRows(bookmarkRoot, landingFolder: false)
        guard !rows.isEmpty else {
            outcomes.spaceBookmarkCounts[planned.sourceSpaceID] = 0
            return
        }
        let root = BookmarkDestination(owner: BookmarkOwner(profileId: profileID, spaceId: spaceID), parent: .root)
        guard let outcome = await store.bookmarkStore.importBookmarks(rows, at: root, index: 0) else {
            AppLogWarn("[BrowserMigration] couldn't save \(planned.name)'s Bookmarks")
            return
        }
        outcomes.spaceBookmarkCounts[planned.sourceSpaceID] = outcome.bookmarksWritten
    }

    /// Writes the pinned entries the plan gave this Space's owner — every one
    /// of the Profile's entries at `space` scope, and the whole set through
    /// its first Space at the other two, where the row belongs to the Profile
    /// or the app rather than to a Space.
    ///
    /// The copies of one source entry carry one lineage, so widening the
    /// Pinned Tab Scope later collapses them back into one entry as far as
    /// Phi's own fan-out copies collapse. An entry the store refuses is left
    /// out of the outcomes and reported as such; the rest still land, and
    /// their identifiers come back in source order.
    /// The pinned entries of a Profile's created Spaces: one import for all of
    /// them when every Space holds the same entries (the plan's copies, by
    /// lineage), else one import for each Space. The store's IDs by Space.
    private func persistPinnedTabs(
        of profile: BrowserMigrationPlannedProfile,
        profileID: String,
        spaces: [(ownerSpaceID: String, spaceID: String)]
    ) async -> [String: [String]] {
        let perSpace = spaces.map { space in
            (spaceID: space.spaceID, rows: profile.pinnedTabs.filter { $0.ownerSpaceID == space.ownerSpaceID })
        }.filter { !$0.rows.isEmpty }
        guard let first = perSpace.first else { return [:] }
        let shared = perSpace.allSatisfy { $0.rows.map(\.lineageID) == first.rows.map(\.lineageID) }
        let groups = shared ? [perSpace] : perSpace.map { [$0] }
        var landed: [String: [String]] = [:]
        for group in groups {
            await holdingAll(ArraySlice(group.map(\.spaceID))) {
                let ids = await persistPinnedTabs(of: profile, profileID: profileID,
                                                  copies: group.map { ($0.spaceID, $0.rows) })
                landed.merge(ids) { $1 }
            }
        }
        return landed
    }

    /// One import of the entries of `copies[0]` for every Space of `copies`,
    /// whose rows are the same entries; each Space's pages as it counted them.
    private func persistPinnedTabs(
        of profile: BrowserMigrationPlannedProfile,
        profileID: String,
        copies: [(spaceID: String, rows: [BrowserMigrationPlannedPinnedTab])]
    ) async -> [String: [String]] {
        guard let planned = copies.first?.rows, !planned.isEmpty else { return [:] }
        guard let store = AccountController.shared.localDataAccount?.localStorage else {
            AppLogWarn("[BrowserMigration] no local store for \(profile.displayName)'s "
                + "pinned tabs")
            return [:]
        }
        // The plan's rows as the import's entries: a split entry is its first
        // row with the second row's page, linked by the store after both
        // exist. In source order, and appended at the end of the collection,
        // so the order the user built survives the move.
        let byGUID = Dictionary(planned.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        let secondaryGUIDs = Set(planned.compactMap(\.secondaryGUID))
        let firstRows = planned.filter { !secondaryGUIDs.contains($0.guid) }
        let entries = firstRows.map { pin -> PinImportEntry in
            let second = pin.secondaryGUID.flatMap { byGUID[$0] }
            return PinImportEntry(primary: PinContent(url: pin.url, title: pin.title),
                                  secondary: second.map { PinContent(url: $0.url, title: $0.title) },
                                  layout: pin.splitLayout ?? SplitLayout.vertical.rawValue,
                                  lineageKey: pin.lineageID, secondaryLineageKey: second?.lineageID)
        }
        // One import for these owners, awaited before the locks go: the
        // Spaces have to still be undeletable when these land.
        let answer = await store.pinStore.perform(.importPins(entries, owners: copies.map {
            PinPlace(profileId: profileID, spaceId: $0.spaceID)
        }))
        guard answer.isTaken else {
            AppLogWarn("[BrowserMigration] couldn't pin \(profile.displayName)'s tabs: \(answer.outcome)")
            return [:]
        }
        // Each Space's pages as the runner counted them row by row; the IDs
        // come owner by owner. A skipped entry's IDs name no Pin. The report
        // counts the plan's rows; the backfill gets the store's IDs.
        let skippedEntries = Set(answer.skipped)
        var landed: [String: [String]] = [:]
        var cursor = 0
        for copy in copies {
            let ownGUIDs = Dictionary(copy.rows.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
            let ownSecondary = Set(copy.rows.compactMap(\.secondaryGUID))
            for (entry, pin) in copy.rows.filter({ !ownSecondary.contains($0.guid) }).enumerated() {
                let pages = [pin] + (pin.secondaryGUID.flatMap { ownGUIDs[$0] }.map { [$0] } ?? [])
                for page in pages {
                    defer { cursor += 1 }
                    guard cursor < answer.ids.count, !skippedEntries.contains(entry) else {
                        AppLogWarn("[BrowserMigration] couldn't pin \(page.url) in \(profile.displayName)")
                        continue
                    }
                    outcomes.pinnedTabGuids.insert(page.guid)
                    landed[copy.spaceID, default: []].append(answer.ids[cursor])
                }
            }
        }
        return landed
    }
}

// MARK: - Mutual exclusion

/// Whether a Migration or a browser-data import is in flight. One object, so
/// the places that gate on it cannot drift apart: the Migration menu item is
/// greyed out while an import is in flight, the import menu item while a
/// Migration is, and the Pinned Tab Scope reads the Migration run alone — a
/// browser-data import writes no pinned tabs. Each window's own owner answers
/// for it, since both outlive their close and "in flight" is not "a window
/// exists".
@MainActor
enum BrowserDataActivity {
    /// Stands a run up in tests, which have no Chromium bridge to start a real
    /// one with. Always nil in production.
    static var migrationRunOverrideForTesting: Bool?

    /// A Migration run is under way — what the Pinned Tab Scope refuses on: a
    /// run writes its pinned entries to the owners its plan was built for, so
    /// the scope must not move under it.
    static var migrationRunIsInFlight: Bool {
        migrationRunOverrideForTesting ?? BrowserMigrationRunner.shared.isRunning
    }

    /// Stands a pending pin scope change up in tests. Always nil in production.
    static var pinScopeMigrationPendingOverrideForTesting: Bool?

    /// `LocalStore.changePinnedTabScope` calls in flight, from its queueing
    /// check until its store job has returned, whoever the caller is.
    private(set) static var pinScopeJobsInFlight = 0

    static func pinScopeJobDidBegin() { pinScopeJobsInFlight += 1 }
    static func pinScopeJobDidEnd() { pinScopeJobsInFlight -= 1 }

    /// A pinned-tab scope migration job is in flight (B-3 stage 1, design 3.6
    /// as amended 2026-10-10). A Migration run does not start meanwhile. Not
    /// "the row is behind the setting": a follower in retry backoff holds
    /// nothing, since a scope job queued after a run has started is refused
    /// by the store, and the run plans from the row scope at its start.
    static var pinScopeMigrationIsPending: Bool {
        pinScopeMigrationPendingOverrideForTesting ?? (pinScopeJobsInFlight > 0)
    }

    /// A Migration run is under way, or its wizard is on screen: the import
    /// menu item is greyed out.
    static var migrationBlocksImport: Bool {
        migrationRunIsInFlight || AppController.browserMigrationWizardIsOnScreen
    }

    /// An import is under way, or its window is on screen: the Migration menu
    /// item is greyed out.
    static var importBlocksMigration: Bool {
        BrowserWindowController.importIsInFlight
    }
}
