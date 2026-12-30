// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import SwiftData

/// The account directory's legacy data as the migration reads it
/// (docs/phi-data-core.md): the legacy store's files and the files
/// of the legacy sync engine. Discovery only looks; it
/// never opens, moves or writes a file.
struct DataCoreLegacySource: Equatable {
    /// The store file: `localDB/LocalStore.sqlite`, or the older place
    /// `LocalStore.sqlite` beside it. `nil` when the directory has neither.
    let storeFile: URL?
    /// The store's SQLite sidecars that exist.
    let sidecars: [URL]
    /// The legacy store's compatibility record, when it exists.
    let compatibilityRecord: URL?
    /// The files of `sync/` that the export carries (the core's closed list).
    let syncFiles: [URL]
    /// The other entries of `sync/`: never exported, only counted.
    let otherSyncEntries: Int
    /// The seal of the device's listed defaults: a binary property list in
    /// the host's migration directory, or its copy in a sealed source. Discovery leaves it nil; the
    /// driver adds it after the seal, and from then on it is part of the
    /// digest.
    var deviceDefaults: URL? = nil

    enum Problem: Error, Equatable {
        /// The store exists at both places.
        case twoStores
    }

    static let storeFileName = "LocalStore.sqlite"
    /// The role, and the name in a sealed copy, of the device defaults' seal.
    static let deviceDefaultsName = "device-defaults.plist"
    static let compatibilityRecordName = "LocalStoreCompatibility.json"
    /// The files of `sync/` that format 1 carries
    /// (`phi_core::legacy_export::MAC_SYNC_FILES`).
    static let syncFileNames = [
        "bookmarks-cursors.json", "marker.json", "pins-cursors.json", "urlrules-cursors.json",
    ]

    static func discover(in accountDirectory: URL, fileManager: FileManager = .default) throws -> DataCoreLegacySource {
        let inDirectory = accountDirectory.appendingPathComponent("localDB", isDirectory: true)
            .appendingPathComponent(storeFileName)
        let atRoot = accountDirectory.appendingPathComponent(storeFileName)
        let exists = { (url: URL) in fileManager.fileExists(atPath: url.path) }
        if exists(inDirectory) && exists(atRoot) { throw Problem.twoStores }
        let store = exists(inDirectory) ? inDirectory : (exists(atRoot) ? atRoot : nil)
        let sidecars = store.map { file in
            ["-wal", "-shm"].map { URL(fileURLWithPath: file.path + $0) }.filter(exists)
        } ?? []
        let record = store.map { $0.deletingLastPathComponent().appendingPathComponent(compatibilityRecordName) }
            .flatMap { exists($0) ? $0 : nil }
        let sync = accountDirectory.appendingPathComponent("sync", isDirectory: true)
        let entries = (try? fileManager.contentsOfDirectory(atPath: sync.path)) ?? []
        let listed = syncFileNames.filter(entries.contains).map { sync.appendingPathComponent($0) }
        return DataCoreLegacySource(storeFile: store, sidecars: sidecars, compatibilityRecord: record,
                                    syncFiles: listed,
                                    otherSyncEntries: entries.filter { !syncFileNames.contains($0) }.count)
    }

    /// Every file that the source digest covers, in a fixed order: the
    /// store with its sidecars, the listed `sync/` files and, once sealed,
    /// the device's listed defaults.
    var digestedFiles: [URL] {
        ([storeFile].compactMap { $0 } + sidecars + syncFiles + [deviceDefaults].compactMap { $0 })
    }

    /// This source with the seal of the device's defaults.
    func including(deviceDefaults seal: URL) -> DataCoreLegacySource {
        var source = self
        source.deviceDefaults = seal
        return source
    }

    /// The source's digest: SHA-256 over each covered file's role, length
    /// and bytes, in a fixed order. It reads the files and writes nothing.
    func digest() throws -> Data {
        var hash = SHA256()
        for file in digestedFiles {
            let role = Data(role(of: file).utf8)
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            hash.update(data: withUnsafeBytes(of: UInt64(role.count).bigEndian) { Data($0) })
            hash.update(data: role)
            hash.update(data: withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { Data($0) })
            hash.update(data: bytes)
        }
        return Data(hash.finalize())
    }

    /// A file's role in the digest and in the sealed copy: the store's own
    /// name with its suffix, `sync/<name>`, or the device defaults' seal.
    func role(of file: URL) -> String {
        if file == deviceDefaults { return Self.deviceDefaultsName }
        return syncFiles.contains(file) ? "sync/" + file.lastPathComponent : file.lastPathComponent
    }

    /// Copies every covered file byte for byte, and the compatibility record,
    /// into `sealed` (which must not exist), and returns the copy as a source.
    /// The originals are only read.
    func seal(into sealed: URL, fileManager: FileManager = .default) throws -> DataCoreLegacySource {
        try fileManager.createDirectory(at: sealed.appendingPathComponent("sync", isDirectory: true),
                                        withIntermediateDirectories: true)
        var copied: [URL: URL] = [:]
        for file in digestedFiles + [compatibilityRecord].compactMap({ $0 }) {
            let target = sealed.appendingPathComponent(role(of: file))
            try Data(contentsOf: file).write(to: target, options: .atomic)
            copied[file] = target
        }
        return DataCoreLegacySource(storeFile: storeFile.flatMap { copied[$0] },
                                    sidecars: sidecars.compactMap { copied[$0] },
                                    compatibilityRecord: compatibilityRecord.flatMap { copied[$0] },
                                    syncFiles: syncFiles.compactMap { copied[$0] },
                                    otherSyncEntries: otherSyncEntries,
                                    deviceDefaults: deviceDefaults.flatMap { copied[$0] })
    }

    /// The store format that the legacy store's compatibility record names,
    /// read before anything opens the copy; `nil` without a readable record.
    var recordedFormat: Int? {
        guard let compatibilityRecord,
              let data = try? Data(contentsOf: compatibilityRecord),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["activeStoreFormatVersion"] as? Int
    }
}

/// The export of a sealed legacy store in format 1 of the core
/// (`include/phi_host.proto`, `LegacyExport*`; `phi_core::legacy_export`).
/// Every property of the five models travels as a typed member: nil, empty
/// and absent stay apart, a date is its bit pattern, nothing is normalized.
/// Records are sorted by kind and handle; chunks fill up to the format's
/// bounds; the manifest names every chunk, file and defaults entry by its
/// SHA-256.
enum DataCoreLegacyExport {
    static let format: UInt32 = 1
    /// The schema the records are read through: the kept models of store
    /// format 15, whose five models are those of format 14.
    static let sourceSchema: UInt32 = 15
    /// The store's entities that format 1 does not carry
    /// (`phi_core::legacy_export::MAC_OUT_OF_SCOPE`): the development line's
    /// device-local tab archives, whose home in the core is undecided. The
    /// export counts their rows and never reads their content; an import
    /// leaves them only in the retained legacy store.
    static let outOfScopeEntities = ["TabArchiveModel", "TabArchivePreferenceModel", "TabArchiveActivityModel"]
    static let maxChunkRecords = 4096
    static let maxChunkBytes = 8 << 20
    static let filePart = 1 << 20

    /// The account's defaults keys that format 1 carries
    /// (`phi_core::legacy_export::MAC_ACCOUNT_DEFAULTS`).
    static let accountDefaultsKeys = [
        "defaultSpaceId", "spaceOverlayOpacities", "spacePureThemeSliderValues", "spaceThemeIds",
        "spaceThemePalettes", "spaceThemeSaturations", "sync.pairingEnrollment", "sync.pairingLocalReset",
        "sync.phiSpaces", "sync.profileDeletionIntents", "sync.profileGlobalUuids", "sync.spaceGlobalUuids",
    ]
    /// The device's defaults keys that format 1 carries beside the settings
    /// (`MAC_DEVICE_DEFAULTS`). The core applies the settings when
    /// `phi.sync.cursorAccount` proves the account and keeps them as evidence
    /// otherwise. The core lists no key of
    /// the parked device registration (`phi.sync.pendingDeviceRegistration.*`,
    /// secret material, `SECRET_KEY_PREFIXES`) and no presence flag for it, so
    /// nothing of it is read or exported.
    ///
    /// The last two mark the Profiles that the device keeps for its agents
    /// (core ABI 1.63, `phi_core::legacy_agent_profiles`): the import keeps
    /// such a Profile, with everything it owns, on the device. They travel as
    /// the device holds them: `PhiAgentOnlyProfileIds` an array of strings
    /// and `PhiAgentFallbackProfileId` a string, which the core reads as the
    /// Mac's `stringArray(forKey:)` and `string(forKey:)` do. As every listed
    /// key, each is exported only when the device's persistent domain holds
    /// it; this branch writes only `PhiAgentFallbackProfileId`
    /// (`PhiPreferences.AgentSpaces.agentFallbackProfileId`), and
    /// `PhiAgentOnlyProfileIds` is the Mac development line's (PHI-2264),
    /// present on a device that ran such a build.
    static let deviceDefaultsKeys = [
        "phi.sync.cursorAccount", "phi.sync.entityId", "phi.sync.hasAdopted", "phi.sync.hlcMax",
        "phi.sync.lastEntity", "phi.sync.tombstoneRounds", "phi.sync.unreadableSettings", "phi.sync.version",
        "phi.sync.wallClockOffsetMs", agentOnlyProfileIdsKey, agentFallbackProfileIdKey,
    ]
    /// The device's defaults keys of the agents' Profiles
    /// (`phi_core::legacy_agent_profiles::AGENT_ONLY_IDS_KEY` and
    /// `FALLBACK_ID_KEY`).
    static let agentOnlyProfileIdsKey = "PhiAgentOnlyProfileIds"
    static let agentFallbackProfileIdKey = "PhiAgentFallbackProfileId"
    /// The synced settings' keys (`phi_core::settings::ALL`) with their
    /// sidecars (`MAC_SETTING_SIDECARS`).
    static let settingKeys = [
        "openNewTabPageOnCmdT", "newTabsAtTop", "alwaysShowURLPath", "alwaysShowBookmarkBar",
        "showBookmarkBarOnNewTabPage", "suppressCloseIncognitoSpaceWarning", "layoutMode",
        "autoPictureInPictureMode", "PhiPinnedTabScope", "PhiDefaultSpaceUuid", "PhiUserAppearanceChoice",
        "PhiCurrentThemeId", "PhiSelectionTintEnabled",
    ]
    static var deviceKeys: [String] {
        deviceDefaultsKeys + settingKeys.flatMap { [$0, $0 + ".phiSyncTs", $0 + ".phiSyncVal"] }
    }

    enum Problem: Error, Equatable {
        /// The sealed copy cannot be opened by the kept models and their
        /// migration plan: a newer or a damaged store.
        case unreadableStore(String)
        /// A defaults value that is not a property list.
        case unreadableDefault
    }

    /// The records of a sealed store and the row counts of the entities
    /// that the export does not carry.
    struct StoreRead {
        let records: [Phi_Host_V1_LegacyExportRecord]
        let outOfScopeRows: [String: Int]
    }

    /// One export: the manifest's bytes and digest and the chunks' bytes.
    struct Export {
        let manifest: Data
        let digest: Data
        let chunks: [Data]
        /// Records by kind, for the log (no content).
        let counts: [Phi_Host_V1_LegacyExportRecordKind: UInt64]
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// The properties that `records(in:)` sets, by entity: every stored
    /// property of the five models (as at format 14). The reflection witness
    /// (`LegacyImportTests`) compares it with the models' schema, so a model
    /// change fails a test by the property's name instead of dropping it.
    static let exportedProperties: [String: Set<String>] = [
        "ProfileModel": ["guid", "profileId", "displayName", "syncId", "createdDate", "tabs", "bookmarkRoot"],
        "SpaceModel": ["spaceId", "profileId", "name", "colorHex", "iconName", "sortOrder", "createdDate",
                       "updatedDate", "bookmarkRoot"],
        "TabDataModel": ["guid", "title", "index", "url", "favicon", "createdDate", "updatedDate", "type",
                         "overrideTitle", "isOpenned", "isCreatedByChromium", "needUpdateMetaData", "spaceId",
                         "profileId", "source", "secondaryUrl", "secondaryTitle", "splitExtraPanes",
                         "splitPartnerGuid", "splitPaneGuids", "layout", "lastSeen", "icon", "pinLineageId",
                         "isPinnedTabDormant", "syncId", "contentUpdatedDate", "locationUpdatedDate", "parent",
                         "children", "profile"],
        "SpaceURLRule": ["id", "spaceId", "host", "pathPrefix", "askBeforeRouting", "sortOrder", "createdDate",
                         "syncId", "contentUpdatedDate", "targetUpdatedDate", "deletedDate", "pendingLocalEdit",
                         "mergePartnerSyncId"],
        "BrowserDataSettingsModel": ["id", "pinnedTabScopeRawValue"],
    ]

    // MARK: Records of the store

    /// Opens the sealed copy with the kept models of format 15 and the
    /// store's own migration plan (an older copy is migrated on the copy; the
    /// original is never opened; a newer one is unreadable), reads the in-scope rows
    /// of the five models into records and counts the rows of the entities
    /// that the export does not carry.
    static func storeRecords(sealedStore: URL) throws -> StoreRead {
        let container: ModelContainer
        do {
            container = try ModelContainer(
                for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
                BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
                TabArchiveActivityModel.self,
                migrationPlan: TabDataModelMigrationPlan.self,
                configurations: ModelConfiguration(url: sealedStore))
        } catch {
            throw Problem.unreadableStore(String(describing: type(of: error)))
        }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            let counts = [
                "TabArchiveModel": try context.fetchCount(FetchDescriptor<TabArchiveModel>()),
                "TabArchivePreferenceModel": try context.fetchCount(FetchDescriptor<TabArchivePreferenceModel>()),
                "TabArchiveActivityModel": try context.fetchCount(FetchDescriptor<TabArchiveActivityModel>()),
            ]
            return StoreRead(records: try records(in: context), outOfScopeRows: counts)
        } catch {
            throw Problem.unreadableStore(String(describing: type(of: error)))
        }
    }

    /// Leaves out the empty hidden bookmark roots that the legacy client can
    /// no longer show, so that such a leftover does not refuse the whole
    /// store (docs/phi-data-core.md, "Rows left out of the export").
    /// One structural rule; a row is left out when all of these hold:
    ///
    /// 1. It is a root folder as `LocalStore.bookmarkRoot` makes it: a folder
    ///    without a parent, at index 0, with the folder placeholder address,
    ///    the Phi source and no override title. Its title is not compared:
    ///    it is localized when the root is made.
    /// 2. It holds nothing and was never synced or edited: no children, no
    ///    sync identity, no edit stamp, and its GUID is unique.
    /// 3. No Profile or Space names it as its bookmark root.
    /// 4. No bookmark list can show it. The legacy list of a Space selects
    ///    the rows whose `profile` relationship is the Space's Profile and
    ///    whose `spaceId` is the Space's ID, so a row is shown only when a
    ///    Space has the row's `spaceId` and the Profile of its relationship.
    ///    A row whose relationship is empty, or whose Space is gone or
    ///    belongs to another Profile, is in no list.
    ///
    /// This covers the root of a Space under a former Profile, the root of a
    /// deleted Profile, a root made for a Space that no longer exists, and a
    /// root whose Profile row was deleted and created again. An empty
    /// unlinked root that a Space's list does show (a duplicate root, or the
    /// root of a Space that has not linked it yet) is exported and judged by
    /// the core as before, and so is any root that holds a row, was synced or
    /// edited, or is named by a pointer. The store itself is not changed.
    static func tabsForExport(_ tabs: [TabDataModel], profiles: [ProfileModel],
                              spaces: [SpaceModel]) -> [TabDataModel] {
        let named = Set((profiles.compactMap(\.bookmarkRoot) + spaces.compactMap(\.bookmarkRoot))
            .map(\.persistentModelID))
        let listed = Set(spaces.map { ListKey(spaceID: $0.spaceId, profileID: $0.profileId) })
        let guidCounts = tabs.reduce(into: [String: Int]()) { $0[$1.guid, default: 0] += 1 }

        func isLeftoverRoot(_ tab: TabDataModel) -> Bool {
            guard tab.dataType == .bookmarkFolder, tab.parent == nil, tab.index == 0,
                  tab.url.absoluteString == "https://bookmark.phi/folder",
                  tab.source == TabSource.phi.rawValue, tab.overrideTitle == nil,
                  tab.children.isEmpty, tab.syncId == nil, tab.locationUpdatedDate == nil,
                  tab.contentUpdatedDate == nil, guidCounts[tab.guid] == 1,
                  !named.contains(tab.persistentModelID)
            else { return false }
            guard let spaceID = tab.spaceId, let profileID = tab.profile?.profileId else { return true }
            return !listed.contains(ListKey(spaceID: spaceID, profileID: profileID))
        }
        return tabs.filter { !isLeftoverRoot($0) }
    }

    /// The selection of one legacy bookmark list: a Space's ID and its Profile.
    private struct ListKey: Hashable {
        let spaceID: String
        let profileID: String
    }

    static func records(in context: ModelContext) throws -> [Phi_Host_V1_LegacyExportRecord] {
        let profiles = try context.fetch(FetchDescriptor<ProfileModel>())
        let spaces = try context.fetch(FetchDescriptor<SpaceModel>())
        let tabs = try tabsForExport(context.fetch(FetchDescriptor<TabDataModel>()), profiles: profiles, spaces: spaces)
        let rules = try context.fetch(FetchDescriptor<SpaceURLRule>())
        let settings = try context.fetch(FetchDescriptor<BrowserDataSettingsModel>())

        // Handles: the entity's letter and an ordinal in a fixed order (the
        // identity property, then the creation date's bits, then the
        // store's order). They only need to be unique within the export,
        // which the host keeps as files until the core has taken it.
        func handles<T: PersistentModel>(_ rows: [T], _ letter: String,
                                         _ key: (T) -> (String, UInt64)) -> [PersistentIdentifier: Data] {
            let ordered = rows.enumerated().sorted { a, b in
                let (ka, kb) = (key(a.element), key(b.element))
                return ka != kb ? (ka.0, ka.1) < (kb.0, kb.1) : a.offset < b.offset
            }
            var out: [PersistentIdentifier: Data] = [:]
            for (ordinal, row) in ordered.enumerated() {
                out[row.element.persistentModelID] = Data("\(letter)\(String(format: "%08d", ordinal))".utf8)
            }
            return out
        }
        let profileHandles = handles(profiles, "P") { ($0.profileId, $0.createdDate.map(bits) ?? 0) }
        let spaceHandles = handles(spaces, "S") { ($0.spaceId, bits($0.createdDate)) }
        let tabHandles = handles(tabs, "T") { ($0.guid, bits($0.createdDate)) }
        let ruleHandles = handles(rules, "R") { ($0.id, bits($0.createdDate)) }
        let settingHandles = handles(settings, "D") { ($0.id, 0) }
        let tabHandle = { (tab: TabDataModel?) in tab.flatMap { tabHandles[$0.persistentModelID] } }

        var out: [Phi_Host_V1_LegacyExportRecord] = []
        for profile in profiles {
            var body = Phi_Host_V1_LegacyMacProfile()
            body.guid = profile.guid
            body.profileID = profile.profileId
            if let v = profile.displayName { body.displayName = v }
            if let v = profile.syncId { body.syncID = v }
            if let v = profile.createdDate { body.createdDate = bits(v) }
            body.tabs = profile.tabs.compactMap { tabHandles[$0.persistentModelID] }
            if let v = tabHandle(profile.bookmarkRoot) { body.bookmarkRoot = v }
            out.append(.with { $0.handle = profileHandles[profile.persistentModelID]!; $0.macProfile = body })
        }
        for space in spaces {
            var body = Phi_Host_V1_LegacyMacSpace()
            body.spaceID = space.spaceId
            body.profileID = space.profileId
            body.name = space.name
            body.colorHex = space.colorHex
            body.iconName = space.iconName
            body.sortOrder = Int64(space.sortOrder)
            body.createdDate = bits(space.createdDate)
            body.updatedDate = bits(space.updatedDate)
            if let v = tabHandle(space.bookmarkRoot) { body.bookmarkRoot = v }
            out.append(.with { $0.handle = spaceHandles[space.persistentModelID]!; $0.macSpace = body })
        }
        for tab in tabs {
            var body = Phi_Host_V1_LegacyMacTab()
            body.guid = tab.guid
            body.title = tab.title
            body.index = Int64(tab.index)
            body.url = urlText(tab.url)
            if let v = tab.favicon { body.favicon = v }
            body.createdDate = bits(tab.createdDate)
            body.updatedDate = bits(tab.updatedDate)
            body.kind = Int64(tab.type)
            if let v = tab.overrideTitle { body.overrideTitle = v }
            body.isOpenned = tab.isOpenned
            body.isCreatedByChromium = tab.isCreatedByChromium
            body.needUpdateMetaData = tab.needUpdateMetaData
            if let v = tab.spaceId { body.spaceID = v }
            if let v = tab.profileId { body.profileID = v }
            body.source = Int64(tab.source)
            if let v = tab.secondaryUrl { body.secondaryURL = urlText(v) }
            if let v = tab.secondaryTitle { body.secondaryTitle = v }
            if let v = tab.splitExtraPanes { body.splitExtraPanes = v }
            if let v = tab.splitPartnerGuid { body.splitPartnerGuid = v }
            if let v = tab.splitPaneGuids { body.splitPaneGuids = v }
            if let v = tab.layout { body.layout = v }
            if let v = tab.lastSeen { body.lastSeen = bits(v) }
            body.icon = tab.icon
            if let v = tab.pinLineageId { body.pinLineageID = v }
            body.isPinnedTabDormant = tab.isPinnedTabDormant
            if let v = tab.syncId { body.syncID = v }
            if let v = tab.contentUpdatedDate { body.contentUpdatedDate = bits(v) }
            if let v = tab.locationUpdatedDate { body.locationUpdatedDate = bits(v) }
            if let v = tabHandle(tab.parent) { body.parent = v }
            body.children = tab.children.compactMap { tabHandles[$0.persistentModelID] }
            if let owner = tab.profile, let v = profileHandles[owner.persistentModelID] { body.profile = v }
            out.append(.with { $0.handle = tabHandles[tab.persistentModelID]!; $0.macTab = body })
        }
        for rule in rules {
            var body = Phi_Host_V1_LegacyMacUrlRule()
            body.id = rule.id
            body.spaceID = rule.spaceId
            body.host = rule.host
            if let v = rule.pathPrefix { body.pathPrefix = v }
            body.askBeforeRouting = rule.askBeforeRouting
            body.sortOrder = Int64(rule.sortOrder)
            body.createdDate = bits(rule.createdDate)
            if let v = rule.syncId { body.syncID = v }
            if let v = rule.contentUpdatedDate { body.contentUpdatedDate = bits(v) }
            if let v = rule.targetUpdatedDate { body.targetUpdatedDate = bits(v) }
            if let v = rule.deletedDate { body.deletedDate = bits(v) }
            body.pendingLocalEdit = rule.pendingLocalEdit
            if let v = rule.mergePartnerSyncId { body.mergePartnerSyncID = v }
            out.append(.with { $0.handle = ruleHandles[rule.persistentModelID]!; $0.macURLRule = body })
        }
        for setting in settings {
            var body = Phi_Host_V1_LegacyMacDataSettings()
            body.id = setting.id
            body.pinnedTabScope = setting.pinnedTabScopeRawValue
            out.append(.with { $0.handle = settingHandles[setting.persistentModelID]!; $0.macDataSettings = body })
        }
        return out
    }

    /// The IEEE-754 bits of a date's reference-epoch seconds, as the store
    /// holds them.
    static func bits(_ date: Date) -> UInt64 { date.timeIntervalSinceReferenceDate.bitPattern }

    /// A URL as the store's text: `absoluteString` (witnessed against the
    /// stored column by `LegacyExportTests`).
    static func urlText(_ url: URL) -> String { url.absoluteString }

    // MARK: Files and defaults

    /// The parts of the sealed `sync/` files, at fixed 1 MiB offsets.
    static func fileRecords(_ source: DataCoreLegacySource) throws
        -> (records: [Phi_Host_V1_LegacyExportRecord], files: [Phi_Host_V1_LegacyExportFile]) {
        var records: [Phi_Host_V1_LegacyExportRecord] = []
        var files: [Phi_Host_V1_LegacyExportFile] = []
        for file in source.syncFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = file.lastPathComponent
            let bytes = try Data(contentsOf: file)
            files.append(.with {
                $0.kind = .macSync
                $0.name = name
                $0.size = UInt64(bytes.count)
                $0.digest = sha256(bytes)
            })
            var offset = 0
            repeat {
                let end = min(offset + filePart, bytes.count)
                let part = Phi_Host_V1_LegacyFilePart.with {
                    $0.kind = .macSync
                    $0.name = name
                    $0.offset = UInt64(offset)
                    $0.content = bytes.subdata(in: offset..<end)
                }
                var handle = Data([1]) + Data(name.utf8) + Data([0])
                handle.append(contentsOf: withUnsafeBytes(of: UInt64(offset).bigEndian) { Array($0) })
                records.append(.with { $0.handle = handle; $0.filePart = part })
                offset = end
            } while offset < bytes.count
        }
        return (records, files)
    }

    /// The device's listed defaults that its persistent domain holds: never
    /// a registered default, an argument
    /// or the global domain, which `UserDefaults.object(forKey:)` would also
    /// answer, so a setting that the user never set is absent. Keys off the
    /// closed list are left out.
    static func listedDeviceDefaults(persistentDomain: [String: Any]?) -> [String: Any] {
        guard let persistentDomain else { return [:] }
        var listed: [String: Any] = [:]
        for key in deviceKeys {
            if let value = persistentDomain[key] { listed[key] = value }
        }
        return listed
    }

    /// The listed defaults entries that exist: the account's and the
    /// device's, each from its seal. Each value travels as a binary property
    /// list of that one value. Only listed keys leave: a real account's file
    /// also holds keys that the core does not list (`activeSpaceId`,
    /// `cachedProfile`, `sync.lastCoordinatedSuccess` and others), which are
    /// left out here and so never refused by the core.
    static func defaultRecords(account: [String: Any], device: [String: Any]) throws
        -> (records: [Phi_Host_V1_LegacyExportRecord], entries: [Phi_Host_V1_LegacyExportDefault]) {
        var records: [Phi_Host_V1_LegacyExportRecord] = []
        var entries: [Phi_Host_V1_LegacyExportDefault] = []
        let all: [(Phi_Host_V1_LegacyExportDefaultsDomain, UInt8, String, Any?)] =
            accountDefaultsKeys.map { (.account, 1, $0, account[$0]) }
            + deviceKeys.map { (.device, 2, $0, device[$0]) }
        for (domain, code, key, value) in all {
            guard let value else { continue }
            let bytes: Data
            do {
                bytes = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            } catch {
                throw Problem.unreadableDefault
            }
            entries.append(.with { $0.domain = domain; $0.key = key; $0.digest = sha256(bytes) })
            let entry = Phi_Host_V1_LegacyDefaultValue.with { $0.domain = domain; $0.key = key; $0.value = bytes }
            records.append(.with { $0.handle = Data([code]) + Data(key.utf8); $0.defaultValue = entry })
        }
        return (records, entries)
    }

    // MARK: Chunks and manifest

    static func kind(of record: Phi_Host_V1_LegacyExportRecord) -> Phi_Host_V1_LegacyExportRecordKind {
        switch record.body {
        case .macProfile: return .macProfile
        case .macSpace: return .macSpace
        case .macTab: return .macTab
        case .macURLRule: return .macURLRule
        case .macDataSettings: return .macDataSettings
        case .filePart: return .filePart
        case .defaultValue: return .default
        case nil: return .unspecified
        }
    }

    /// Orders the records by kind and handle, fills chunks greedily within
    /// the bounds and builds the manifest for attempt `migration` of the
    /// source `digest`.
    static func build(records: [Phi_Host_V1_LegacyExportRecord],
                      files: [Phi_Host_V1_LegacyExportFile],
                      defaults: [Phi_Host_V1_LegacyExportDefault],
                      migration: Data, sourceDigest: Data) throws -> Export {
        let ordered = records.sorted { a, b in
            let (ka, kb) = (kind(of: a).rawValue, kind(of: b).rawValue)
            return ka != kb ? ka < kb : a.handle.lexicographicallyPrecedes(b.handle)
        }
        var chunks: [Phi_Host_V1_LegacyExportChunk] = []
        var current = Phi_Host_V1_LegacyExportChunk()
        // The serialized size of `current`.
        var currentBytes = 0
        func start() throws {
            current = Phi_Host_V1_LegacyExportChunk()
            current.migration = migration
            current.index = UInt32(chunks.count)
            currentBytes = try current.serializedData().count
        }
        try start()
        // A record joins the chunk unless the chunk would then hold more than
        // `maxChunkRecords` records or serialize to more than `maxChunkBytes`.
        // A chunk's serialized size is that of its own fields plus, for each
        // record, the record as a member of the repeated field (its tag, its
        // length and its bytes), which a chunk of that one record and nothing
        // else measures. So each record is measured once, and the growing
        // chunk is not serialized again for every record.
        var member = Phi_Host_V1_LegacyExportChunk()
        for record in ordered {
            member.records = [record]
            let recordBytes = try member.serializedData().count
            if !current.records.isEmpty,
               current.records.count + 1 > maxChunkRecords || currentBytes + recordBytes > maxChunkBytes {
                chunks.append(current)
                try start()
            }
            current.records.append(record)
            currentBytes += recordBytes
        }
        if !current.records.isEmpty { chunks.append(current) }
        // Format 1 needs at least one chunk; a legacy store holds its
        // default Profile and settings, so an export without a record names
        // no store at all.
        guard !chunks.isEmpty else { throw Problem.unreadableStore("empty") }
        let chunkBytes = try chunks.map { try $0.serializedData() }
        var counts: [Phi_Host_V1_LegacyExportRecordKind: UInt64] = [:]
        for record in ordered { counts[kind(of: record), default: 0] += 1 }
        var manifest = Phi_Host_V1_LegacyExportManifest()
        manifest.format = format
        manifest.migration = migration
        manifest.source = .with { $0.digest = sourceDigest; $0.kind = .mac; $0.schemaVersion = sourceSchema }
        manifest.chunks = zip(chunks, chunkBytes).map { chunk, bytes in
            .with { $0.digest = sha256(bytes); $0.records = UInt32(chunk.records.count); $0.size = UInt64(bytes.count) }
        }
        manifest.counts = counts.keys.sorted { $0.rawValue < $1.rawValue }
            .map { kind in .with { $0.kind = kind; $0.count = counts[kind]! } }
        manifest.files = files
        manifest.defaults = defaults.sorted { a, b in
            a.domain.rawValue != b.domain.rawValue ? a.domain.rawValue < b.domain.rawValue : a.key < b.key
        }
        let manifestBytes = try manifest.serializedData()
        return Export(manifest: manifestBytes, digest: sha256(manifestBytes), chunks: chunkBytes, counts: counts)
    }
}

/// The device-level seal of the device's listed defaults. The settings mirror
/// writes the mounted store's values (the
/// guest's, another account's) into the same `UserDefaults` keys that the
/// legacy client kept for the account named by `phi.sync.cursorAccount`, and
/// it never touches that key or the sidecars. A device's settings
/// therefore count as proven for an account only from a seal taken before any
/// store of the core could write them: once per data root, at the first
/// `AccountDataCore.shared(for:)` of the process, before any mount. The file
/// is written only when absent and never rewritten. It is trusted only when
/// no store of the core was ever mounted on the device (no
/// `users/*/core/claim.json`; a claim is written before every mount); an
/// untrusted, unreadable or absent file makes the export leave
/// `phi.sync.cursorAccount` out, so the core attributes none of the values to
/// the account: it takes them as the store's first values without a stamp,
/// which never beat an account's value and are never published, and keeps
/// every entry as evidence. Without a readable file the values come from the
/// live persistent domain (`sourceSeal`).
enum DataCoreDeviceDefaultsSeal {
    static let fileName = "core-device-defaults.plist"
    static let cursorAccountKey = "phi.sync.cursorAccount"
    /// The mark of a per-source seal that was taken from this file (an
    /// earlier build of the branch took it from the live domain, unmarked).
    /// The export reads listed keys only, so the mark never leaves.
    static let sourceMark = "phi.datacore.deviceSeal"

    /// The file in the data root (the directory that holds `users/`).
    static func url(dataRoot: URL) -> URL { dataRoot.appendingPathComponent(fileName) }

    /// The data root of an account directory (`<root>/users/<ID>`).
    static func dataRoot(ofAccountDirectory directory: URL) -> URL {
        directory.deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The app's device defaults: the persistent domain of
    /// `UserDefaults.standard` (its bundle identifier).
    static func appPersistentDomain() -> [String: Any]? {
        guard let domain = Bundle.main.bundleIdentifier else { return nil }
        return UserDefaults.standard.persistentDomain(forName: domain)
    }

    /// Whether a store of this branch was ever mounted in `dataRoot`: an
    /// account's or the guest's claim exists.
    static func branchMounted(dataRoot: URL, fileManager: FileManager = .default) -> Bool {
        let users = dataRoot.appendingPathComponent("users", isDirectory: true)
        let entries = (try? fileManager.contentsOfDirectory(atPath: users.path)) ?? []
        return entries.contains { entry in
            fileManager.fileExists(atPath: users.appendingPathComponent(entry)
                .appendingPathComponent(DataCoreAdmission.directoryName)
                .appendingPathComponent(DataCoreAdmission.claimFileName).path)
        }
    }

    /// Takes the seal unless the file exists: the listed keys of the
    /// persistent domain and whether they are trusted. Returns whether it
    /// wrote. A failure writes nothing, which reads as untrusted.
    @discardableResult
    static func ensure(dataRoot: URL, persistentDomain: () -> [String: Any]?,
                       fileManager: FileManager = .default) -> Bool {
        let file = url(dataRoot: dataRoot)
        guard !fileManager.fileExists(atPath: file.path) else { return false }
        let contents: [String: Any] = [
            "trusted": !branchMounted(dataRoot: dataRoot, fileManager: fileManager),
            "values": DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: persistentDomain()),
        ]
        do {
            try fileManager.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: contents, format: .binary, options: 0)
                .write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// The file as the export may use it: its listed values and whether they
    /// are trusted. An absent, unreadable or malformed file is untrusted and
    /// holds nothing.
    static func read(dataRoot: URL) -> (trusted: Bool, values: [String: Any]) {
        stored(dataRoot: dataRoot) ?? (false, [:])
    }

    /// The file's listed values and whether they are trusted; nil when it is
    /// absent, unreadable or malformed.
    static func stored(dataRoot: URL) -> (trusted: Bool, values: [String: Any])? {
        guard let data = try? Data(contentsOf: url(dataRoot: dataRoot)),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let values = object["values"] as? [String: Any] else { return nil }
        return (object["trusted"] as? Bool == true,
                DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: values))
    }

    /// Leaves the unpacked data folder `restored` with an untrusted seal, for
    /// a restore (docs/phi-data-core.md, "Backup and restore of the data
    /// folder"). Without it the next launch would take a trusted seal of the
    /// running installation's settings for the accounts of a folder that no
    /// core store was mounted in, and their import would publish them as
    /// edits that the user never made there. The values are kept: the
    /// folder's own, else the running folder's, else the live domain's.
    static func distrust(restored: URL, running: URL, persistentDomain: () -> [String: Any]?) throws {
        let values = stored(dataRoot: restored)?.values ?? stored(dataRoot: running)?.values
            ?? DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: persistentDomain())
        try PropertyListSerialization.data(fromPropertyList: ["trusted": false, "values": values] as [String: Any],
                                           format: .binary, options: 0)
            .write(to: url(dataRoot: restored), options: .atomic)
    }

    /// The per-source seal of `dataRoot`'s file: its listed values, without
    /// `phi.sync.cursorAccount` unless the file is trusted, and the mark.
    /// Without a readable file (its write failed, or it was damaged) the
    /// device's values are still exported, from the live persistent domain
    /// `persistentDomain` and never with `phi.sync.cursorAccount`, so that
    /// the core takes them as the store's first values without a stamp and
    /// the old values are not lost. The live domain may
    /// hold what the settings mirror wrote for another store; such values are
    /// never attributed to an account and never published.
    static func sourceSeal(dataRoot: URL, persistentDomain: () -> [String: Any]?) -> [String: Any] {
        var seal: [String: Any]
        if let file = stored(dataRoot: dataRoot) {
            seal = file.values
            if !file.trusted { seal[cursorAccountKey] = nil }
        } else {
            seal = DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: persistentDomain())
            seal[cursorAccountKey] = nil
        }
        seal[sourceMark] = true
        return seal
    }
}
