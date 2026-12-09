// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftData
import Foundation

typealias TabDataModel = TabDataModelSchemaV15.TabDataModel
typealias ProfileModel = TabDataModelSchemaV15.ProfileModel
typealias SpaceModel = TabDataModelSchemaV15.SpaceModel
typealias SpaceURLRule = TabDataModelSchemaV15.SpaceURLRule
typealias BrowserDataSettingsModel = TabDataModelSchemaV15.BrowserDataSettingsModel

// `SplitBookmarkExtraPane` lives in BookmarkStore.swift, with the bookmark facade's values.

/// The JSON text form of the split-pane columns. An empty list is stored as nil, and text that
/// doesn't decode reads as empty, so a damaged row falls back to a pair or a solo pin.
enum SplitPaneColumnCoding {
    static func encode<Value: Encodable>(_ values: [Value]) -> String? {
        guard !values.isEmpty, let data = try? JSONEncoder().encode(values) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode<Value: Decodable>(_ text: String?) -> [Value] {
        guard let data = text?.data(using: .utf8),
              let values = try? JSONDecoder().decode([Value].self, from: data) else { return [] }
        return values
    }
}

extension TabDataModel {
    /// Members of a pinned split of three or four panes; empty otherwise.
    var decodedSplitPaneGuids: [String] {
        get { SplitPaneColumnCoding.decode(splitPaneGuids) }
        set { splitPaneGuids = SplitPaneColumnCoding.encode(newValue) }
    }

    /// A split bookmark's panes after the first two; empty otherwise.
    var decodedSplitExtraPanes: [SplitBookmarkExtraPane] {
        get { SplitPaneColumnCoding.decode(splitExtraPanes) }
        set { splitExtraPanes = SplitPaneColumnCoding.encode(newValue) }
    }
}

// The device-local tab archives of the History page's Auto Archive (store format 15, Mac
// 52a6f6e2). On the data core's integration branch the import counts these rows without carrying
// them, and the account's legacy-format shell refuses their writes once the core has claimed the
// account (docs/phi-data-core.md, "The merge of the Mac dev line at `d19373f7`").
typealias TabArchiveModel = TabDataModelSchemaV15.TabArchiveModel
typealias TabArchivePreferenceModel = TabDataModelSchemaV15.TabArchivePreferenceModel
typealias TabArchiveActivityModel = TabDataModelSchemaV15.TabArchiveActivityModel

extension TabDataModel: CustomStringConvertible {
    var description: String {
        return "Tab title: \(title), guid: \(guid)"
    }
}

enum TabDataModelMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [
            TabDataModelSchemaV1.self,
            TabDataModelSchemaV2.self,
            TabDataModelSchemaV3.self,
            TabDataModelSchemaV4.self,
            TabDataModelSchemaV5.self,
            TabDataModelSchemaV6.self,
            TabDataModelSchemaV7.self,
            TabDataModelSchemaV8.self,
            TabDataModelSchemaV9.self,
            TabDataModelSchemaV10.self,
            TabDataModelSchemaV11.self,
            TabDataModelSchemaV12.self,
            TabDataModelSchemaV13.self,
            TabDataModelSchemaV14.self,
            TabDataModelSchemaV15.self,
        ]
    }

    static var stages: [MigrationStage] {
        [migrateV1toV2, migrateV2toV3, migrateV3toV4, migrateV4toV5, migrateV5toV6, migrateV6toV7, migrateV7toV8, migrateV8toV9, migrateV9toV10, migrateV10toV11, migrateV11toV12, migrateV12toV13, migrateV13toV14, migrateV14toV15]
    }

    nonisolated(unsafe) static var v1TypeMapping: [String: Int] = [:]

    static let migrateV1toV2 = MigrationStage.custom(
        fromVersion: TabDataModelSchemaV1.self,
        toVersion: TabDataModelSchemaV2.self,
        willMigrate: { context in
            let descriptor = FetchDescriptor<TabDataModelSchemaV1.TabDataModel>()
            let oldTabs = try context.fetch(descriptor)
            var mapping: [String: Int] = [:]
            for tab in oldTabs {
                if tab.isPinned {
                    mapping[tab.guid] = TabDataType.pinnedTab.rawValue
                } else if tab.isBookmark && tab.isFolder {
                    mapping[tab.guid] = TabDataType.bookmarkFolder.rawValue
                } else if tab.isBookmark {
                    mapping[tab.guid] = TabDataType.bookmark.rawValue
                } else {
                    mapping[tab.guid] = TabDataType.tab.rawValue
                }
            }
            v1TypeMapping = mapping
            try context.save()
        },
        didMigrate: { context in
            let mapping = v1TypeMapping
            guard !mapping.isEmpty else { return }
            let descriptor = FetchDescriptor<TabDataModelSchemaV2.TabDataModel>()
            let newTabs = try context.fetch(descriptor)
            for tab in newTabs {
                if let rawType = mapping[tab.guid] {
                    tab.type = rawType
                }
            }
            v1TypeMapping = [:]
            try context.save()
        }
    )

    /// Additive: introduces optional `secondaryUrl` for split-view bookmarks.
    /// No data movement required — SwiftData fills the new column with nil.
    static let migrateV3toV4 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV3.self,
        toVersion: TabDataModelSchemaV4.self
    )

    /// Additive: introduces optional `splitPartnerGuid` so pinned splits
    /// survive restarts. No data movement required.
    static let migrateV4toV5 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV4.self,
        toVersion: TabDataModelSchemaV5.self
    )

    /// Additive: introduces optional `lastSeen` for persisted last-opened
    /// tracking on pinned tabs and bookmarks. No data movement required.
    static let migrateV5toV6 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV5.self,
        toVersion: TabDataModelSchemaV6.self
    )

    /// Adds `SpaceModel` and `SpaceURLRule` (schema-level additive) AND
    /// backfills every existing *bookmark* row where `spaceId == nil` to the
    /// well-known default space id. Only bookmarks are scoped per-Space (see
    /// the `SpaceModel` doc in `TabDataModelSchemaV7`): pinned tabs are
    /// per-profile and ordinary/open tabs are unscoped, so both keep
    /// `spaceId == nil` and are left untouched. Once backfilled, the bookmark
    /// queries can filter by `spaceId` without a nil-equivalence rule, and new
    /// spaces remain cleanly isolated from pre-Spaces data. `SpaceURLRule`
    /// starts as an empty table; SpaceManager populates rows when the user
    /// adds routing rules.
    static let migrateV6toV7 = MigrationStage.custom(
        fromVersion: TabDataModelSchemaV6.self,
        toVersion: TabDataModelSchemaV7.self,
        willMigrate: { _ in },
        didMigrate: { context in
            let descriptor = FetchDescriptor<TabDataModelSchemaV7.TabDataModel>()
            let tabs = try context.fetch(descriptor)
            // Mirrors `LocalStore.defaultSpaceId`; intentionally hard-coded here
            // so the migration is self-contained (app-level constants are not
            // guaranteed to be linked at migration time).
            let defaultSpaceId = "default-space"
            // Restrict to bookmark kinds: pinned tabs (per-profile) and
            // ordinary/open tabs (unscoped) never read `spaceId`, and the
            // `SpaceModel` doc requires their `spaceId` to stay nil. Tagging
            // them would falsify that invariant and pull them into
            // `deleteTaggedRows` / `deleteSpaceCascade(spaceId:)`.
            let bookmarkKinds: Set<Int> = [TabDataType.bookmark.rawValue,
                                           TabDataType.bookmarkFolder.rawValue]
            for tab in tabs where tab.spaceId == nil && bookmarkKinds.contains(tab.type) {
                tab.spaceId = defaultSpaceId
            }
            try context.save()
        }
    )

    /// Additive: introduces optional `displayName` on `ProfileModel` so Phi
    /// user-data backups can preserve Chromium profile labels. No data
    /// movement required — existing profiles start with nil.
    static let migrateV7toV8 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV7.self,
        toVersion: TabDataModelSchemaV8.self
    )

    /// Existing pinned tabs are profile-scoped. Give each one a stable
    /// logical identity and materialize the default preference alongside the
    /// schema upgrade so later scope changes can migrate atomically.
    static let migrateV8toV9 = MigrationStage.custom(
        fromVersion: TabDataModelSchemaV8.self,
        toVersion: TabDataModelSchemaV9.self,
        willMigrate: { _ in },
        didMigrate: { context in
            let pinnedRaw = TabDataType.pinnedTab.rawValue
            let tabs = try context.fetch(FetchDescriptor<TabDataModelSchemaV9.TabDataModel>())
            for tab in tabs where tab.type == pinnedRaw && tab.pinLineageId == nil {
                tab.pinLineageId = tab.guid
            }

            let settings = try context.fetch(FetchDescriptor<TabDataModelSchemaV9.BrowserDataSettingsModel>())
            if settings.isEmpty {
                context.insert(TabDataModelSchemaV9.BrowserDataSettingsModel())
            }
            try context.save()
        }
    )

    /// Preserve the released V10 bookmark icons and split layouts.
    static let migrateV9toV10 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV9.self,
        toVersion: TabDataModelSchemaV10.self
    )

    /// Add bookmark and pinned-tab sync identity and content timestamps.
    static let migrateV10toV11 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV10.self,
        toVersion: TabDataModelSchemaV11.self
    )

    /// Additive: the six `SpaceURLRule` account-sync columns and the two
    /// `ProfileModel` columns. All six rule columns are optional or carry a
    /// default, so the stage itself is lightweight; the `didMigrate` closure
    /// only backfills `syncId` (R-M3-4a-23: every live rule row has one).
    /// The backfill is per-device, so the "same" pre-sync rule on two machines
    /// becomes two entities — collapsed by the deterministic merge (spec §8.4).
    /// `ProfileModel`'s two columns are deliberately **not** backfilled.
    static let migrateV11toV12 = MigrationStage.custom(
        fromVersion: TabDataModelSchemaV11.self,
        toVersion: TabDataModelSchemaV12.self,
        willMigrate: { _ in },
        didMigrate: { context in
            let rules = try context.fetch(FetchDescriptor<TabDataModelSchemaV12.SpaceURLRule>())
            for rule in rules where rule.syncId == nil {
                rule.syncId = UUID().uuidString.lowercased()
            }
            try context.save()
        }
    )

    /// Additive: the optional `TabDataModel.locationUpdatedDate` column that edit-time
    /// stamping reads for the bookmark location merge unit (C2 / R2.2). Deliberately not
    /// backfilled: nil means "no recorded move", which `BookmarkKind.stamp` treats exactly
    /// as it treated every row before V13. Inventing a date here would instead publish a
    /// fabricated move time for every existing bookmark on the next round.
    static let migrateV12toV13 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV12.self,
        toVersion: TabDataModelSchemaV13.self
    )

    /// Additive: `TabDataModel.splitPaneGuids` and `splitExtraPanes`, the persisted form of a
    /// split with three or four panes. Not backfilled: every existing split is a pair, which
    /// keeps its `splitPartnerGuid` link or `secondaryUrl`.
    static let migrateV13toV14 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV13.self,
        toVersion: TabDataModelSchemaV14.self
    )

    /// Add three local-only tables without changing the V14 split columns.
    static let migrateV14toV15 = MigrationStage.lightweight(
        fromVersion: TabDataModelSchemaV14.self,
        toVersion: TabDataModelSchemaV15.self
    )

    static let migrateV2toV3 = MigrationStage.custom(
        fromVersion: TabDataModelSchemaV2.self,
        toVersion: TabDataModelSchemaV3.self,
        willMigrate: { _ in },
        didMigrate: { context in
            let profileDescriptor = FetchDescriptor<TabDataModelSchemaV3.ProfileModel>()
            let existingProfiles = try context.fetch(profileDescriptor)
            let defaultProfile: TabDataModelSchemaV3.ProfileModel
            if let existingProfile = existingProfiles.first(where: { $0.profileId == LocalStore.defaultProfileId }) {
                defaultProfile = existingProfile
            } else {
                let createdProfile = TabDataModelSchemaV3.ProfileModel(profileId: LocalStore.defaultProfileId)
                context.insert(createdProfile)
                defaultProfile = createdProfile
            }

            let tabDescriptor = FetchDescriptor<TabDataModelSchemaV3.TabDataModel>()
            let tabs = try context.fetch(tabDescriptor)
            for tab in tabs {
                tab.profile = defaultProfile
                tab.profileId = LocalStore.defaultProfileId
            }

            let bookmarkFolderRaw = TabDataType.bookmarkFolder.rawValue
            if let bookmarkRoot = tabs.first(where: {
                $0.type == bookmarkFolderRaw &&
                $0.parent == nil
            }) {
                defaultProfile.bookmarkRoot = bookmarkRoot
            }

            try context.save()
        }
    )
}



enum TabDataType: Int {
    case tab = 0
    case pinnedTab = 1
    case bookmark = 2
    case bookmarkFolder = 3
}

enum TabSource: Int {
    case phi = 0
    case chromium = 1
    case safari = 2
    case arc = 3
}

extension TabDataModel {
    var dataType: TabDataType {
        get { TabDataType(rawValue: type) ?? .tab }
        set { type = newValue.rawValue }
    }

    var tabSource: TabSource {
        get { TabSource(rawValue: source) ?? .phi }
        set { source = newValue.rawValue }
    }
}
