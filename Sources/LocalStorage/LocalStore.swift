// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import AppKit
import CoreData
import SwiftData
import Combine

@ModelActor
actor LocalStoreActor {
    private var omniboxMutationEpoch: UInt64 = 0

    func beginOmniboxWriteJob() {
        // Saturation disables future reads; never reuse an earlier authority.
        if omniboxMutationEpoch < UInt64.max { omniboxMutationEpoch += 1 }
    }

    func readForOmnibox<Result: Sendable>(
        _ block: (ModelContext, UInt64) throws -> Result
    ) throws -> Result {
        guard omniboxMutationEpoch < UInt64.max else {
            throw OmniboxNativeQueryError.unavailable
        }
        return try block(modelContext, omniboxMutationEpoch)
    }

    func perform(_ block: (ModelContext) -> Void) {
        block(modelContext)
        do {
            try modelContext.save()
        } catch {
            AppLogError("[LocalStore] save error: \(error)")
            // Roll back as performThrowing does. All background writes share this ModelActor's modelContext;
            // failed saves otherwise retain invalid pending models and poison every subsequent write,
            // including sync landing, until some throwing operation happens to roll back.
            modelContext.rollback()
        }
    }

    func performThrowing<Result: Sendable>(
        _ block: (ModelContext) throws -> Result
    ) throws -> Result {
        do {
            let result = try block(modelContext)
            try modelContext.save()
            return result
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}

class LocalStore {
    /// Sent synchronously on the main actor before the terminal FIFO operation.
    static let willCloseNotification = Notification.Name("LocalStore.willClose")
    /// Posted when a write is submitted; omnibox native snapshots re-read after it.
    static let omniboxNativeDataWillChangeNotification =
        Notification.Name("LocalStore.omniboxNativeDataWillChange")
    static let defaultProfileId = "Default"
    static let compatibilityConfiguration = LocalStoreCompatibilityConfiguration(
        currentStoreFormatVersion: 15,
        readableStoreFormatVersions: 1...15,
        storeFilename: "LocalStore.sqlite"
    )

    private(set) var container: ModelContainer?
    let account: Account
    /// Unique per open store, including a reopened account after rollback.
    let identifier = UUID()
    private let userStorageURL: URL
    private var cancellable: AnyCancellable?
    private var writeActor: LocalStoreActor?
    /// True only after an explicitly requested terminal migration barrier.
    /// A store that merely failed to open must not be mistaken for a sealed
    /// source that can resume from its durable migration snapshot.
    @MainActor private(set) var isClosedForAccountDirectoryRemoval = false

    /// Serial FIFO queue for background writes. `writeActor` serializes write
    /// *execution*, but `performBackgroundWrite` previously dispatched each
    /// write as an independent `Task`, and unstructured tasks carry no
    /// guarantee of reaching the actor in submission order. A "create record"
    /// write could therefore land after a follow-up "update field" write that
    /// targets it, and the update would silently no-op (its fetch finds no
    /// row). This broke pinned-split pairing: the `splitPartnerGuid` set right
    /// after the two pinned rows were created would sometimes apply before the
    /// rows existed, leaving the pair unlinked and rendering as two cells once
    /// the live SplitGroup went away (e.g. on close). Funnelling every write
    /// through this stream restores submit-order == apply-order, which every
    /// caller already assumes.
    private var writeJobContinuation: AsyncStream<() async -> Void>.Continuation?
    private let omniboxReadAdmission = OmniboxReadAdmission()
    private(set) var compatibilityStatus: LocalStoreCompatibilityStatus = .notChecked
    /// In-memory count of pin scope migrations that changed the row scope; see `pinScopeGeneration`.
    let pinScopeGenerationCounter = PinScopeGenerationCounter()

    @MainActor var mainContext: ModelContext? {
        container?.mainContext
    }
    
    init(
        account: Account,
        storeDirectoryURL: URL? = nil,
        presentsCompatibilityAlerts: Bool = true
    ) {
        self.account = account
        
        let userDir = account.userDataStorage
        let storeURL = storeDirectoryURL ?? userDir.appendingPathComponent("localDB")
        userStorageURL = storeURL
        if storeDirectoryURL == nil {
            Self.migrateOldDatabaseIfNeeded(from: userDir, to: storeURL)
        }
        
        try? FileManager.default.createDirectory(at: userStorageURL,
                                                 withIntermediateDirectories: true)

        let compatibilityController = LocalStoreCompatibilityController(
            configuration: Self.compatibilityConfiguration
        )
        let compatibilityResult: LocalStoreCompatibilityResult
        do {
            compatibilityResult = try compatibilityController.prepareStore(at: userStorageURL)
        } catch {
            AppLogError("[LocalStore] Failed to prepare local store compatibility state: \(error)")
            compatibilityStatus = .failed(error.localizedDescription)
            container = nil
            writeActor = nil
            writeJobContinuation = nil
            return
        }

        let openPlan: LocalStoreOpenPlan
        switch compatibilityResult {
        case .ready(let plan):
            compatibilityStatus = .ready(plan)
            openPlan = plan
        case .requiresNewerApp(let issue):
            AppLogError(
                "[LocalStore] Store format \(issue.activeStoreFormatVersion) requires a newer app. Current readable range: \(issue.readableStoreFormatVersions)"
            )
            compatibilityStatus = .requiresNewerApp(issue)
            container = nil
            writeActor = nil
            writeJobContinuation = nil
            if presentsCompatibilityAlerts {
                Self.runRequiresNewerAppAlert()
            }
            return
        }
        
        let storeFileURL = userStorageURL.appendingPathComponent(Self.compatibilityConfiguration.storeFilename)
        var openResult = Result { try Self.makeModelContainer(storeURL: storeFileURL) }
        if case .failure(let error) = openResult {
            AppLogError("Failed to create ModelContainer: \(error)")
            // Only a store proven to match none of the shipped schemas is moved
            // aside. Any other failure keeps the files in place and the store
            // closed, exactly as before.
            if Self.storeHasUnrecognisedSchema(at: storeFileURL) {
                do {
                    let quarantine = try compatibilityController.quarantineUnrecognisedStore(at: userStorageURL)
                    AppLogError(
                        "[LocalStore] Store schema matches no known format; moved it to \(quarantine.directoryName) and creating an empty store"
                    )
                    openResult = Result { try Self.makeModelContainer(storeURL: storeFileURL) }
                    if case .failure(let retryError) = openResult {
                        AppLogError("Failed to create ModelContainer after quarantine: \(retryError)")
                    }
                } catch {
                    AppLogError("[LocalStore] Failed to quarantine unrecognised store: \(error)")
                }
            }
        }

        switch openResult {
        case .success(let modelContainer):
            container = modelContainer
            let actor = LocalStoreActor(modelContainer: modelContainer)
            writeActor = actor
            // Drain queued writes one at a time, in submission order. Buffering
            // is unbounded so no write is ever dropped, and yields made before
            // this consumer starts are replayed in order.
            let (stream, continuation) = AsyncStream<() async -> Void>.makeStream()
            writeJobContinuation = continuation
            Task {
                for await job in stream {
                    await job()
                }
            }
            do {
                try compatibilityController.markStoreOpenedSuccessfully(openPlan, at: userStorageURL)
            } catch {
                AppLogError("[LocalStore] Failed to record opened local store format: \(error)")
            }
            // Queue one-time duplicate-pin repair first: GUID-indexed readers can trap on existing duplicate
            // rows. Since repair is fire-and-forget, readers must also tolerate duplicate keys; both
            // protections are necessary (see healDuplicatePinnedTabRows).
            healDuplicatePinnedTabRows()
        case .failure(let error):
            compatibilityStatus = .failed(error.localizedDescription)
            container = nil
            writeActor = nil
            writeJobContinuation = nil
            if presentsCompatibilityAlerts {
                Self.runOpenFailedAlertOnce(forStoreAt: userStorageURL)
            }
        }
    }

    static func makeModelContainer(storeURL: URL) throws -> ModelContainer {
        try ModelContainer(
            for: TabDataModel.self,
            ProfileModel.self,
            SpaceModel.self,
            SpaceURLRule.self,
            BrowserDataSettingsModel.self,
            TabArchiveModel.self,
            TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: storeURL)
        )
    }

    /// True only when the store's Core Data metadata is readable and matches
    /// none of the schemas in `TabDataModelMigrationPlan`, such as a store
    /// written before `TabDataModelSchemaV1`. Unreadable metadata, or any
    /// schema that cannot be checked, returns false so the store is kept.
    /// SwiftData reports this case with different errors on different macOS
    /// versions, so the decision is made from the metadata, not the error.
    static func storeHasUnrecognisedSchema(at storeURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(
                type: .sqlite,
                at: storeURL
              ) else {
            return false
        }
        for schema in TabDataModelMigrationPlan.schemas {
            guard let model = NSManagedObjectModel.makeManagedObjectModel(for: schema.models) else {
                return false
            }
            if model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) {
                return false
            }
        }
        return true
    }

    @MainActor private static var storesWithOpenFailedAlert: Set<String> = []

    /// Each failed open builds a new LocalStore (Guest sign-in retries do), so
    /// the alert is shown once per store directory per launch.
    private static func runOpenFailedAlertOnce(forStoreAt storeDirectory: URL) {
        Task { @MainActor in
            guard storesWithOpenFailedAlert.insert(storeDirectory.standardizedFileURL.path).inserted else {
                return
            }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "localData.openFailedAlert.title",
                value: "Phi Couldn’t Open Local Browser Data",
                comment: "Local data alert - title when the local database on this Mac could not be opened"
            )
            alert.informativeText = NSLocalizedString(
                "localData.openFailedAlert.message",
                value: "Your Spaces, pinned tabs and bookmarks on this Mac can’t be shown or saved right now. Your data has not been changed. Quit and reopen Phi to try again.",
                comment: "Local data alert - body when the local database could not be opened; explains the effect and that the data was not changed"
            )
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString(
                "localData.openFailedAlert.dismissButton",
                value: "OK",
                comment: "Local data alert - button that dismisses the alert shown when the local database could not be opened"
            ))
            alert.runModal()
        }
    }

    private static func runRequiresNewerAppAlert() {
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("localData.compatibilityAlert.updateRequiredTitle", value: "Update Phi to Open Local Data",
                comment: "Local store compatibility alert - title when the local database was opened by a newer app version"
            )
            alert.informativeText = NSLocalizedString("localData.compatibilityAlert.newerVersionMessage", value: "This version of Phi cannot open local browser data that was updated by a newer version. Install the latest Phi version and try again.",
                comment: "Local store compatibility alert - body when a newer app is required to read local data"
            )
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("localData.compatibilityAlert.dismissButton", value: "OK", comment: "Local data compatibility alert - Dismiss button"))
            alert.runModal()
        }
    }
}

// MARK: - Database Migration
extension LocalStore {
    private static func migrateOldDatabaseIfNeeded(from oldDir: URL, to newDir: URL) {
        let fileManager = FileManager.default
        let oldDBFile = oldDir.appendingPathComponent("LocalStore.sqlite")
        
        guard fileManager.fileExists(atPath: oldDBFile.path) else {
            AppLogDebug("No old database found, skipping migration")
            return
        }
        
        let newDBFile = newDir.appendingPathComponent("LocalStore.sqlite")
        if fileManager.fileExists(atPath: newDBFile.path) {
            AppLogDebug("New database already exists, skipping migration")
            return
        }
        
        AppLogInfo("Migrating database from \(oldDir.path) to \(newDir.path)")
        
        do {
            try fileManager.createDirectory(at: newDir, withIntermediateDirectories: true)
            
            let filesToMigrate = [
                "LocalStore.sqlite",
                "LocalStore.sqlite-shm",
                "LocalStore.sqlite-wal",
            ]
            
            for fileName in filesToMigrate {
                let oldFile = oldDir.appendingPathComponent(fileName)
                let newFile = newDir.appendingPathComponent(fileName)
                
                if fileManager.fileExists(atPath: oldFile.path) {
                    try fileManager.moveItem(at: oldFile, to: newFile)
                    AppLogDebug("Migrated: \(fileName)")
                }
            }
            
            AppLogInfo("Database migration completed successfully")
        } catch {
            AppLogError("Failed to migrate database: \(error)")
        }
    }
}

// MARK: - Database Utilities
extension LocalStore {
    func backupDatabase() -> URL? {
        let dbURL = userStorageURL.appendingPathComponent("LocalStore.sqlite")
        let backupURL = userStorageURL.appendingPathComponent("LocalStore_backup_\(Date().timeIntervalSince1970).sqlite")
        
        do {
            try FileManager.default.copyItem(at: dbURL, to: backupURL)
            AppLogInfo("[LocalStore] Database backed up to: \(backupURL.path)")
            return backupURL
        } catch {
            AppLogError("[LocalStore] Failed to backup database: \(error)")
            return nil
        }
    }
}

extension LocalStore {
    @MainActor
    func getAllPinnedTabs(
        for profileId: String,
        spaceId: String = LocalStore.defaultSpaceId
    ) -> [TabDataModel] {
        guard let context = mainContext else { return [] }
        do {
            return try pinnedTabs(
                profileId: profileId,
                spaceId: spaceId,
                scope: pinnedTabScope(in: context),
                in: context
            )
        } catch {
            AppLogError("Failed to fetch pinned tabs for profile \(profileId), Space \(spaceId): \(error)")
            return []
        }
    }

    // Read operations use the main context.
    @MainActor
    func getAllTabs() -> [TabDataModel] {
        guard let context = mainContext else { return [] }
        do {
            let sortBy: [SortDescriptor<TabDataModel>] = [SortDescriptor(\.index)]
            let descriptor = FetchDescriptor<TabDataModel>(sortBy: sortBy)
            return try context.fetch(descriptor)
        } catch {
            AppLogError("Failed to fetch tabs: \(error)")
            return []
        }
    }
    
    @MainActor
    func getTab(by guid: String) -> TabDataModel? {
        guard let context = mainContext else { return nil }
        do {
            let predicate = #Predicate<TabDataModel> { $0.guid == guid }
            let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
            return try context.fetch(descriptor).first
        } catch {
            AppLogError("Failed to fetch tab with guid \(guid): \(error)")
            return nil
        }
    }
    
    @MainActor
    func getTabs(by url: URL) -> [TabDataModel] {
        guard let context = mainContext else { return [] }
        do {
            let predicate = #Predicate<TabDataModel> { $0.url == url }
            let sortBy: [SortDescriptor<TabDataModel>] = [SortDescriptor(\.index)]
            let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate, sortBy: sortBy)
            return try context.fetch(descriptor)
        } catch {
            AppLogError("Failed to fetch tabs with url \(url): \(error)")
            return []
        }
    }
    
    @MainActor
    func getOpenTabs() -> [TabDataModel] {
        guard let context = mainContext else { return [] }
        do {
            let predicate = #Predicate<TabDataModel> { $0.isOpenned == true }
            let sortBy: [SortDescriptor<TabDataModel>] = [SortDescriptor(\.index)]
            let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate, sortBy: sortBy)
            return try context.fetch(descriptor)
        } catch {
            AppLogError("Failed to fetch open tabs: \(error)")
            return []
        }
    }

    func updateTabURL(_ guid: String, url: URL) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tab = try context.fetch(descriptor).first {
                    tab.url = url
                    tab.needUpdateMetaData = true
                    tab.updatedDate = Date()
                }
            } catch {
                AppLogError("[LocalStore] Failed to update tab URL: \(error)")
            }
        }
    }

    /// Update tab URL by guid using a URL string.
    /// - Parameters:
    ///   - guid: The guid of the tab in local database.
    ///   - urlString: New URL string to set for the tab.
    func updateTabURL(_ guid: String, urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            return
        }
        updateTabURL(guid, url: url)
    }
    
    func updateTabTitle(_ guid: String, title: String) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tab = try context.fetch(descriptor).first {
                    tab.title = title
                    tab.updatedDate = Date()
                }
            } catch {
                AppLogError("[LocalStore] Failed to update tab title: \(error)")
            }
        }
    }

    /// Sets the persisted split-partner guid on a pinned tab record. Pass nil
    /// to clear it (called when a split is unpinned or one half is destroyed).
    /// Writes happen on the background actor, same as the other tab updates.
    func updateTabSplitPartner(_ guid: String, partnerGuid: String?) {
        performBackgroundWrite { context in
            do {
                try self.updateTabSplitPartnerBody(guid, partnerGuid: partnerGuid, in: context)
            } catch {
                AppLogError("[LocalStore] Failed to update split partner: \(error)")
            }
        }
    }

    /// Persists a pinned split's members and layout in one store transaction
    /// so subscribers never observe a linked row without the orientation that
    /// belongs to it. A pair is the reciprocal `splitPartnerGuid` link, which
    /// sync carries; a wider split is `splitPaneGuids` on every member, which
    /// sync carries as member lineages (`split_pane_uuids`).
    func updatePinnedSplit(guids: [String], layout: String) {
        guard guids.count >= 2 else { return }
        performBackgroundWrite { context in
            do {
                let rows = try guids.compactMap { guid -> TabDataModel? in
                    let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                    return try context.fetch(FetchDescriptor<TabDataModel>(predicate: predicate)).first
                }
                guard rows.count == guids.count,
                      rows.allSatisfy({ $0.dataType == .pinnedTab }) else {
                    AppLogWarn("[LocalStore] Pinned split rows not found for update")
                    return
                }
                let now = Date()
                for (index, row) in rows.enumerated() {
                    if guids.count == 2 {
                        row.splitPartnerGuid = guids[1 - index]
                        row.splitPaneGuids = nil
                    } else {
                        row.splitPartnerGuid = nil
                        row.decodedSplitPaneGuids = guids
                    }
                    row.layout = layout
                    row.updatedDate = now
                }
            } catch {
                AppLogError("[LocalStore] Failed to update pinned split: \(error)")
            }
        }
    }

    /// Drops the split link and layout from pinned rows, whichever form the
    /// link takes.
    func clearPinnedSplit(guids: [String]) {
        performBackgroundWrite { context in
            do {
                for guid in guids {
                    let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                    guard let row = try context.fetch(FetchDescriptor<TabDataModel>(predicate: predicate)).first,
                          row.dataType == .pinnedTab else { continue }
                    guard row.splitPartnerGuid != nil || row.splitPaneGuids != nil || row.layout != nil else {
                        continue
                    }
                    row.splitPartnerGuid = nil
                    row.splitPaneGuids = nil
                    row.layout = nil
                    row.updatedDate = Date()
                }
            } catch {
                AppLogError("[LocalStore] Failed to clear pinned split: \(error)")
            }
        }
    }

    /// Updates the layout of an existing pinned split without changing its
    /// persisted members.
    func updatePinnedSplitLayout(guids: [String], layout: String) {
        performBackgroundWrite { context in
            do {
                let rows = try guids.compactMap { guid -> TabDataModel? in
                    let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                    return try context.fetch(FetchDescriptor<TabDataModel>(predicate: predicate)).first
                }
                guard rows.count == guids.count,
                      rows.allSatisfy({ $0.dataType == .pinnedTab }) else {
                    AppLogWarn("[LocalStore] Pinned split rows not found for layout update")
                    return
                }
                guard rows.contains(where: { $0.layout != layout }) else { return }
                let now = Date()
                for row in rows {
                    row.layout = layout
                    row.updatedDate = now
                }
            } catch {
                AppLogError("[LocalStore] Failed to update pinned split layout: \(error)")
            }
        }
    }

    func updateLastSeen(_ guid: String, seenAt: Date = Date()) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                guard let tab = try context.fetch(descriptor).first else {
                    return
                }
                switch tab.dataType {
                case .pinnedTab, .bookmark:
                    tab.lastSeen = seenAt
                    tab.updatedDate = seenAt
                case .tab, .bookmarkFolder:
                    return
                }
            } catch {
                AppLogError("[LocalStore] Failed to update last seen date: \(error)")
            }
        }
    }

    /// `sourceURLString` names the page the bytes were fetched for: a row
    /// whose URL is no longer that page is left alone. `onlyIfMissing`
    /// leaves a row that already holds bytes alone. The favicon backfill
    /// writes with both: a fetched icon must never replace one a visit put
    /// on the row first, nor land on a row the user re-pointed while the
    /// fetch was out, and deciding that on the serial writer is what keeps
    /// a live-path write queued ahead of it from being overwritten.
    func updateTabFavicon(_ guid: String,
                          favicon: Data,
                          sourceURLString: String? = nil,
                          onlyIfMissing: Bool = false) {
        updateTabFavicon(
            guid,
            favicon: favicon,
            sourceURLString: sourceURLString,
            pinnedOnly: false,
            onlyIfMissing: onlyIfMissing
        )
    }

    func updatePinnedTabFavicon(_ guid: String,
                                favicon: Data,
                                sourceURLString: String) {
        updateTabFavicon(
            guid,
            favicon: favicon,
            sourceURLString: sourceURLString,
            pinnedOnly: true,
            onlyIfMissing: false
        )
    }

    private func updateTabFavicon(_ guid: String,
                                  favicon: Data,
                                  sourceURLString: String?,
                                  pinnedOnly: Bool,
                                  onlyIfMissing: Bool) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tab = try context.fetch(descriptor).first {
                    if pinnedOnly, tab.dataType != .pinnedTab {
                        return
                    }
                    if let sourceURLString {
                        guard let persistedURLString = canonicalFaviconURLString(tab.url.absoluteString),
                              canonicalFaviconURLString(sourceURLString) == persistedURLString else {
                            return
                        }
                    }
                    if onlyIfMissing, tab.favicon != nil {
                        return
                    }
                    if tab.favicon == favicon {
                        return
                    }
                    tab.favicon = favicon
                    tab.updatedDate = Date()
                }
            } catch {
                AppLogError("[LocalStore] Failed to update tab favicon: \(error)")
            }
        }
    }

    func updateTabIcon(_ guid: String, icon: String) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tab = try context.fetch(descriptor).first {
                    guard tab.icon != icon else { return }
                    tab.icon = icon
                    tab.updatedDate = Date()
                }
            } catch {
                AppLogError("[LocalStore] Failed to update tab icon: \(error)")
            }
        }
    }
    
    /// Coalesce one favicon-backfill round into one throwing background transaction (Phi sync M3-3 §8.2 / Task
    /// 10). Unlike updateTabFavicon, this avoids N transactions and reports success/failure to the queue. Skip
    /// identical bytes, including updatedDate, so repeated backfill does not falsely mark rows newly updated.
    func updateTabFaviconsThrowing(_ writes: [(guid: String, favicon: Data)]) async throws {
        guard !writes.isEmpty else { return }
        try await performBackgroundWriteAndWaitThrowing { context in
            for write in writes {
                let guid = write.guid
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                guard let tab = try context.fetch(descriptor).first else { continue }
                if tab.favicon == write.favicon { continue }
                tab.favicon = write.favicon
                tab.updatedDate = Date()
            }
        }
    }

    func deleteTab(_ tab: TabDataModel) {
        let guid = tab.guid
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tabToDelete = try context.fetch(descriptor).first {
                    context.delete(tabToDelete)
                }
            } catch {
                AppLogError("[LocalStore] Failed to delete tab: \(error)")
            }
        }
    }
    
    func deleteTab(by guid: String) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == guid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                if let tab = try context.fetch(descriptor).first {
                    context.delete(tab)
                }
            } catch {
                AppLogError("[LocalStore] Failed to delete tab with guid \(guid): \(error)")
            }
        }
    }
    
    @MainActor
    private func saveMainContext() {
        guard let context = mainContext else { return }
        do {
            try context.save()
        } catch {
            AppLogError("[LocalStore] Failed to save main context: \(error)")
        }
    }
    
    func performBackgroundWrite(_ block: @escaping (ModelContext) -> Void) {
        guard let writeActor, let writeJobContinuation else { return }
        postOmniboxNativeDataWillChange()
        writeJobContinuation.yield {
            await writeActor.beginOmniboxWriteJob()
            await writeActor.perform(block)
        }
    }

    /// `performBackgroundWrite(_:)` that rolls back everything the block wrote when it throws.
    func performBackgroundWriteRollingBack(_ block: @escaping (ModelContext) throws -> Void,
                                           onError: @escaping (Error) -> Void) {
        guard let writeActor, let writeJobContinuation else { return }
        postOmniboxNativeDataWillChange()
        writeJobContinuation.yield {
            await writeActor.beginOmniboxWriteJob()
            do {
                try await writeActor.performThrowing(block)
            } catch {
                onError(error)
            }
        }
    }

    private func postOmniboxNativeDataWillChange() {
        NotificationCenter.default.post(name: Self.omniboxNativeDataWillChangeNotification, object: self)
    }

    func performBackgroundWriteAndWait(_ block: @escaping (ModelContext) -> Void) async {
        guard let writeActor, let writeJobContinuation else { return }
        postOmniboxNativeDataWillChange()
        // Enqueue through the same FIFO stream so ordering relative to async
        // writes is preserved, then await this job's completion.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeJobContinuation.yield {
                await writeActor.beginOmniboxWriteJob()
                await writeActor.perform(block)
                continuation.resume()
            }
        }
    }

    func performBackgroundWriteAndWaitThrowing<Result: Sendable>(
        _ block: @escaping (ModelContext) throws -> Result
    ) async throws -> Result {
        guard let writeActor, let writeJobContinuation else {
            throw LocalStoreWriteError.storeUnavailable
        }
        postOmniboxNativeDataWillChange()
        return try await withCheckedThrowingContinuation { continuation in
            writeJobContinuation.yield {
                await writeActor.beginOmniboxWriteJob()
                do {
                    let result = try await writeActor.performThrowing(block)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `performBackgroundWriteAndWaitThrowing(_:)` with a main-actor `precondition` that runs inside
    /// the same FIFO job: after every write queued before it, immediately before the transaction. A
    /// throw skips the transaction and reaches the caller. For a refusal that must hold when the
    /// write runs, not only when it was queued.
    func performBackgroundWriteAndWaitThrowing<Result: Sendable>(
        precondition: @escaping @MainActor () throws -> Void,
        _ block: @escaping (ModelContext) throws -> Result
    ) async throws -> Result {
        guard let writeActor, let writeJobContinuation else {
            throw LocalStoreWriteError.storeUnavailable
        }
        postOmniboxNativeDataWillChange()
        return try await withCheckedThrowingContinuation { continuation in
            writeJobContinuation.yield {
                await writeActor.beginOmniboxWriteJob()
                do {
                    try await precondition()
                    let result = try await writeActor.performThrowing(block)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @MainActor
    func makeOmniboxQueryCoordinator<Value: Sendable>() -> OmniboxNativeQueryCoordinator<Value> {
        OmniboxNativeQueryCoordinator(admission: omniboxReadAdmission) { [weak self] job in
            self?.enqueueOmniboxJob(job) ?? false
        }
    }

    @MainActor
    private func enqueueOmniboxJob(_ job: @escaping @Sendable () async -> Void) -> Bool {
        guard !omniboxReadAdmission.isClosed, let writeJobContinuation else { return false }
        switch writeJobContinuation.yield(job) {
        case .enqueued: return true
        case .dropped, .terminated: return false
        @unknown default: return false
        }
    }

    // Only called inside the coordinator's admitted FIFO job. Unlike writer
    // methods this neither saves the context nor advances the mutation epoch.
    func readForOmnibox<Value: Sendable>(
        _ block: @escaping (ModelContext, UInt64) throws -> Value
    ) async throws -> Value {
        guard !omniboxReadAdmission.isClosed, let writeActor else {
            throw OmniboxNativeQueryError.unavailable
        }
        return try await writeActor.readForOmnibox(block)
    }

    @MainActor
    func performOmniboxSelection<Value: Sendable, Result: Sendable>(
        ticket: OmniboxQueryTicket,
        validate: @escaping @Sendable (ModelContext, UInt64) throws -> Value,
        dispatch: @escaping @MainActor @Sendable (Value) throws -> Result
    ) async throws -> Result {
        guard let writeActor, !omniboxReadAdmission.isClosed else {
            throw OmniboxNativeQueryError.unavailable
        }
        let admission = omniboxReadAdmission
        return try await withCheckedThrowingContinuation { continuation in
            let accepted = enqueueOmniboxJob {
                do {
                    if let error = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) {
                        throw error
                    }
                    guard !admission.isClosed else { throw OmniboxNativeQueryError.unavailable }
                    let value = try await writeActor.readForOmnibox(validate)
                    let result = try await MainActor.run {
                        if let error = ticket.failure(atUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) {
                            throw error
                        }
                        guard !admission.isClosed else { throw OmniboxNativeQueryError.unavailable }
                        return try dispatch(value)
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            if !accepted { continuation.resume(throwing: OmniboxNativeQueryError.unavailable) }
        }
    }

    /// Runs one final FIFO-ordered store operation and then makes this
    /// LocalStore terminal before returning its result.
    ///
    /// The continuation is detached before the final job is enqueued, so a
    /// caller cannot submit a write between a cleanup snapshot and container
    /// release. Existing queued writes still run before the final operation.
    @MainActor
    func performFinalBackgroundOperationAndClose<Result: Sendable>(
        _ block: @escaping (ModelContext) throws -> Result
    ) async throws -> Result {
        guard let writeActor, let continuation = writeJobContinuation else {
            throw LocalStoreWriteError.storeUnavailable
        }

        writeJobContinuation = nil
        omniboxReadAdmission.close()
        NotificationCenter.default.post(name: Self.willCloseNotification, object: self)
        let result: Result
        do {
            result = try await withCheckedThrowingContinuation {
                (resultContinuation: CheckedContinuation<Result, Error>) in
                continuation.yield {
                    await writeActor.beginOmniboxWriteJob()
                    do {
                        let value = try await writeActor.performThrowing(block)
                        resultContinuation.resume(returning: value)
                    } catch {
                        resultContinuation.resume(throwing: error)
                    }
                }
                continuation.finish()
            }
        } catch {
            releaseStoreForAccountDirectoryRemoval()
            throw error
        }

        releaseStoreForAccountDirectoryRemoval()
        return result
    }

    /// Drains all submitted writes and releases the SwiftData container before
    /// a verified account migration removes this store's directory.
    ///
    /// This is intentionally a terminal operation. Callers must freeze every
    /// consumer before closing and rebind them to another LocalStore before
    /// restoring interaction.
    @MainActor
    func closeForAccountDirectoryRemoval() async throws {
        guard writeActor != nil else { return }
        _ = try await performFinalBackgroundOperationAndClose { _ in () }
    }

    @MainActor
    private func releaseStoreForAccountDirectoryRemoval() {
        if let continuation = writeJobContinuation {
            continuation.finish()
        }
        writeJobContinuation = nil
        writeActor = nil
        cancellable?.cancel()
        cancellable = nil
        container = nil
        isClosedForAccountDirectoryRemoval = true
    }
    
    // Exposes the main context for UI-bound consumers.
    @MainActor
    func getMainContext() -> ModelContext? {
        return mainContext
    }
    
    /// Checks whether a `NSManagedObjectContextDidSave` notification contains
    /// any inserted/updated/deleted object satisfying `predicate`.
    static func notificationContainsChanges(
        _ notification: Notification,
        matching predicate: (NSManagedObject) -> Bool
    ) -> Bool {
        guard let userInfo = notification.userInfo else { return false }
        for key in [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey] {
            if let objects = userInfo[key] as? Set<NSManagedObject>,
               objects.contains(where: predicate) {
                return true
            }
        }
        return false
    }

    static func tabType(from object: NSManagedObject) -> Int? {
        guard object.entity.attributesByName["type"] != nil else {
            return nil
        }
        return object.value(forKey: "type") as? Int
    }

    /// Consumers that keep their pinned tabs in place can opt into stored-favicon
    /// deliveries on the main queue. Other consumers keep receiving snapshots.
    @MainActor
    func pinnedTabsPublisher(
        for profileID: String,
        spaceId: String = LocalStore.defaultSpaceId,
        onFaviconChange: (([TabDataModel]) -> Void)? = nil
    ) -> AnyPublisher<[TabDataModel], Never> {
        guard mainContext != nil else {
            return Just([]).eraseToAnyPublisher()
        }

        let subject = CurrentValueSubject<[TabDataModel], Never>([])

        let fetchPinnedTabs = {
            self.getAllPinnedTabs(for: profileID, spaceId: spaceId)
        }

        // Dedup must compare value snapshots, not the fetched objects: a
        // refetch returns the same registered instances refreshed in place by
        // the saving context, so an object-based `removeDuplicates` compared
        // every object against itself and swallowed field edits — pinned
        // URL/title edits never reached the per-space subscribers.
        let initialTabs = fetchPinnedTabs()
        var lastSnapshot = initialTabs.map(PinnedTabSnapshot.init)
        subject.send(initialTabs)

        let saveEvidence = PinnedTabSaveEvidence()
        let notificationCenter = NotificationCenter.default
        let cancellable = notificationCenter
            .publisher(for: .NSManagedObjectContextDidSave)
            // Read Core Data objects only on the saving queue; deliver value evidence to main.
            .compactMap { saveEvidence.consume($0) }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                if case .favicon(let guids) = change, let onFaviconChange {
                    let affected = lastSnapshot.map(\.guid).filter(guids.contains)
                    guard !affected.isEmpty else { return }
                    if let context = self?.mainContext {
                        do {
                            let pinnedRaw = TabDataType.pinnedTab.rawValue
                            // Read from this subscription's store, never from the notifying context:
                            // another account's store can contain the same GUID.
                            // Leave lastSnapshot alone: a fetched row can already carry a later
                            // non-favicon save, which must still reach the full path below.
                            let rows = try context.fetch(FetchDescriptor<TabDataModel>(predicate: #Predicate {
                                affected.contains($0.guid) && $0.type == pinnedRaw
                            }))
                            if !rows.isEmpty { onFaviconChange(rows) }
                            return
                        } catch {
                            AppLogError("Failed to fetch pinned tab favicons: \(error)")
                            // A failed fast path must not hide an update from the ordinary path.
                        }
                    }
                }
                let updatedTabs = fetchPinnedTabs()
                let snapshot = updatedTabs.map(PinnedTabSnapshot.init)
                guard snapshot != lastSnapshot else { return }
                lastSnapshot = snapshot
                subject.send(updatedTabs)
            }

        return subject
            .handleEvents(receiveCancel: {
                cancellable.cancel()
            })
            .eraseToAnyPublisher()
    }

    // MARK: - Account-wide change signals (M3-3 §5.7)
    //
    // These are separate from per-window pinnedTabsPublisher/bookmarksPublisher(profileId:spaceId:). UI
    // publishers carry current model arrays per profile/Space and emit initially. These account-wide signals
    // carry Void for engine snapshot reads and emit only changes; initial emission would enqueue a needless
    // push. Preserve existing UI publisher behavior.
    //
    // Deduplicate value snapshot arrays, never model objects: SwiftData refreshes the same instances in place,
    // so object comparisons can swallow real field edits. spacesPublisher and PinnedTabSnapshot document the
    // same trap.
    //
    // Snapshots intentionally form a superset of sync's domain: no canonical-root filter for bookmarks, no
    // scope filter for pins. Extra signals yield empty pushes, while narrower or divergent predicates miss
    // real edits (§4.8). Sort by GUID to avoid false changes from unstable fetch order.
    //
    // Order stages as save-field evidence → 2 s debounce → one projection → deduplication (§5.7 item 1). Debouncing
    // after projection reduces emissions but still performs a main-actor full fetch/map/sort for every save
    // during imports or multi-row drags. Keep deduplication too: favicon backfill may start the timer but
    // leave an equal snapshot after the quiet period. Only sync-visible successful saves invalidate status
    // immediately; a later equal projection must still drain that invalidation after an edit-and-revert.

    /// Default debounce window, equal to PhiChromiumCoordinator.phiSyncPushDebounce but intentionally stored
    /// here to avoid a LocalStorage-to-coordinator dependency. The coordinator must not debounce these signals
    /// again, which would double latency to 4 s.
    ///
    /// Both publishers accept debounceWindow for tests: use the default when measuring the window itself;
    /// shorten it for unrelated filtering/deduplication/scope assertions. Production always uses the default.
    static let changeSignalDebounce: TimeInterval = 2

    /// Account-wide bookmark/folder change signal (§5.7), with no initial emission. Debounce here before any
    /// projection, not in the coordinator.
    ///
    /// Subscribe on the main thread (enforced in Deferred), since the initial baseline reads mainContext.
    /// Off-main concurrent reads may silently return partial data; coordinator and tests subscribe on the main
    /// actor.
    ///
    /// Exclude favicon, lastSeen and updatedDate: their writes can start the timer but yield identical
    /// snapshots and no signal, preventing Task 10 backfill from triggering redundant pushes.
    ///
    /// Deferred gives each subscription its own baseline captured at subscription time. Shared baselines would
    /// starve later subscribers, including coordinator resubscription after stopPhiSync().
    @MainActor
    func bookmarkChangesPublisher(
        debounceWindow: TimeInterval = LocalStore.changeSignalDebounce,
        onChangeDetected: @escaping () -> Void = {}
    ) -> AnyPublisher<Void, Never> {
        guard mainContext != nil else {
            return Empty(completeImmediately: true).eraseToAnyPublisher()
        }

        return Deferred { [weak self] () -> AnyPublisher<Void, Never> in
            dispatchPrecondition(condition: .onQueue(.main))
            guard let self else {
                return Empty(completeImmediately: true).eraseToAnyPublisher()
            }
            // Capture the baseline at subscription without emitting: it is the previous state, not a change.
            var lastSnapshot = self.bookmarkChangeSnapshot()
            var pendingInvalidation = false
            let saveEvidence = SyncSaveEvidence { object in
                guard object.entity.name == TabDataModel.entityName,
                      let type = LocalStore.tabType(from: object),
                      type == TabDataType.bookmark.rawValue || type == TabDataType.bookmarkFolder.rawValue else { return nil }
                return SyncSaveEvidence.bookmarkFields
            }

            return NotificationCenter.default
                .publisher(for: .NSManagedObjectContextDidSave)
                // Read save evidence on the saving context's queue, then deliver immutable flags.
                .compactMap { saveEvidence.consume($0) }
                .receive(on: DispatchQueue.main)
                .handleEvents(receiveOutput: { syncVisible in
                    guard syncVisible else { return }
                    pendingInvalidation = true
                    onChangeDetected()
                })
                .debounce(for: .seconds(debounceWindow), scheduler: DispatchQueue.main)
                .compactMap { [weak self] _ -> Void? in
                    // On read failure emit no signal, never interpret it as empty: downstream diff would
                    // tombstone every cursor (§4.7).
                    guard let self else { return nil }
                    guard let snapshot = self.bookmarkChangeSnapshot() else { return nil }
                    // A real edit followed by a revert still needs a round to settle its early
                    // invalidation (and reconcile any round that saw the intermediate value).
                    guard snapshot != lastSnapshot || pendingInvalidation else { return nil }
                    pendingInvalidation = false
                    lastSnapshot = snapshot
                    return ()
                }
                .eraseToAnyPublisher()
        }
        .eraseToAnyPublisher()
    }

    /// Account-wide pin change signal (§5.7). No initial emission; each subscription has its own baseline and
    /// must start on the main thread, as above. Include BrowserDataSettingsModel in the filter, matching
    /// pinnedTabsPublisher: scope changes alter claimed rows without touching TabDataModel. Include scope in
    /// the snapshot too, since a pure scope change leaves physical rows unchanged.
    @MainActor
    func pinnedTabChangesPublisher(
        debounceWindow: TimeInterval = LocalStore.changeSignalDebounce,
        onChangeDetected: @escaping () -> Void = {}
    ) -> AnyPublisher<Void, Never> {
        guard mainContext != nil else {
            return Empty(completeImmediately: true).eraseToAnyPublisher()
        }

        return Deferred { [weak self] () -> AnyPublisher<Void, Never> in
            dispatchPrecondition(condition: .onQueue(.main))
            guard let self else {
                return Empty(completeImmediately: true).eraseToAnyPublisher()
            }
            var lastSnapshot = self.pinnedTabChangeSnapshot()
            var pendingInvalidation = false
            let saveEvidence = SyncSaveEvidence { object in
                if object.entity.name == BrowserDataSettingsModel.entityName {
                    return ["id", "pinnedTabScopeRawValue"]
                }
                guard object.entity.name == TabDataModel.entityName,
                      LocalStore.tabType(from: object) == TabDataType.pinnedTab.rawValue else { return nil }
                return SyncSaveEvidence.pinFields
            }

            return NotificationCenter.default
                .publisher(for: .NSManagedObjectContextDidSave)
                // Read save evidence on the saving context's queue, then deliver immutable flags.
                .compactMap { saveEvidence.consume($0) }
                .receive(on: DispatchQueue.main)
                .handleEvents(receiveOutput: { syncVisible in
                    guard syncVisible else { return }
                    pendingInvalidation = true
                    onChangeDetected()
                })
                .debounce(for: .seconds(debounceWindow), scheduler: DispatchQueue.main)
                .compactMap { [weak self] _ -> Void? in
                    guard let self else { return nil }
                    guard let snapshot = self.pinnedTabChangeSnapshot() else { return nil }
                    // A real edit followed by a revert still needs a round to settle its early
                    // invalidation (and reconcile any round that saw the intermediate value).
                    guard snapshot != lastSnapshot || pendingInvalidation else { return nil }
                    pendingInvalidation = false
                    lastSnapshot = snapshot
                    return ()
                }
                .eraseToAnyPublisher()
        }
        .eraseToAnyPublisher()
    }

    /// Account-wide URL Rule change signal (§6.5). No initial emission; Deferred supplies a per-subscription
    /// baseline, and subscription must start on the main thread, as for bookmarks.
    ///
    /// Do not derive from UI urlRulesPublisher(), which passes mutable SwiftData models and deduplicates by
    /// IDs; SpaceManager already consumes it. Snapshot the domain including soft-deleted rows (R-M3-4a-51),
    /// matching diff: soft deletion carries local deletion intent and must emit.
    ///
    /// Keep debounce here. §6.5 describes the overall throttle/snapshot-deduplication/2 s debounce pipeline;
    /// adding another coordinator debounce doubles latency to 4 s.
    @MainActor
    func urlRuleChangesPublisher(
        debounceWindow: TimeInterval = LocalStore.changeSignalDebounce,
        onChangeDetected: @escaping () -> Void = {}
    ) -> AnyPublisher<Void, Never> {
        guard mainContext != nil else {
            return Empty(completeImmediately: true).eraseToAnyPublisher()
        }

        return Deferred { [weak self] () -> AnyPublisher<Void, Never> in
            dispatchPrecondition(condition: .onQueue(.main))
            guard let self else {
                return Empty(completeImmediately: true).eraseToAnyPublisher()
            }
            // Capture the baseline at subscription without emitting: it is the previous state, not a change.
            var lastSnapshot = self.urlRuleChangeSnapshot()
            var pendingInvalidation = false
            let saveEvidence = SyncSaveEvidence { object in
                guard object.entity.name == SpaceURLRule.entityName else { return nil }
                return SyncSaveEvidence.ruleFields
            }

            return NotificationCenter.default
                .publisher(for: .NSManagedObjectContextDidSave)
                // Read save evidence on the saving context's queue, then deliver immutable flags.
                .compactMap { saveEvidence.consume($0) }
                .receive(on: DispatchQueue.main)
                .handleEvents(receiveOutput: { syncVisible in
                    guard syncVisible else { return }
                    pendingInvalidation = true
                    onChangeDetected()
                })
                .debounce(for: .seconds(debounceWindow), scheduler: DispatchQueue.main)
                .compactMap { [weak self] _ -> Void? in
                    // On read failure emit no signal; never interpret it as all rows deleted.
                    guard let self else { return nil }
                    guard let snapshot = self.urlRuleChangeSnapshot() else { return nil }
                    // A real edit followed by a revert still needs a round to settle its early
                    // invalidation (and reconcile any round that saw the intermediate value).
                    guard snapshot != lastSnapshot || pendingInvalidation else { return nil }
                    pendingInvalidation = false
                    lastSnapshot = snapshot
                    return ()
                }
                .eraseToAnyPublisher()
        }
        .eraseToAnyPublisher()
    }

    /// nil means unreadable now. Include soft-deleted rows (R-M3-4a-51): soft deletion is a change.
    @MainActor
    private func urlRuleChangeSnapshot() -> [URLRuleChangeSnapshot]? {
        guard let context = mainContext else { return nil }
        do {
            return try allURLRuleModelsIncludingDeleted(in: context)
                .map(URLRuleChangeSnapshot.init)
                .sorted { $0.id < $1.id }
        } catch {
            // R12: log only type and domain/code, never row content.
            AppLogError("[phi-sync] url rule change snapshot failed: \(PhiSyncLog.describe(error))")
            return nil
        }
    }

    /// nil means unreadable now: unknown, not an empty collection.
    @MainActor
    private func bookmarkChangeSnapshot() -> [BookmarkChangeSnapshot]? {
        guard let context = mainContext else { return nil }
        do {
            let models = try allBookmarkModels(in: context)
            let parents = BookmarkParentResolver(models)
            return models
                .map { BookmarkChangeSnapshot($0, parentGuid: parents.parentGuid(of: $0)) }
                .sorted { $0.guid < $1.guid }
        } catch {
            // R12: log only type and domain/code, never row content.
            AppLogError("[phi-sync] bookmark change snapshot failed: \(PhiSyncLog.describe(error))")
            return nil
        }
    }

    /// Likewise, failed scope reads mean unknown; defaulting to profile would fabricate a scope change on a
    /// Space-scoped device. Avoid pinSyncFetch(in:), which rereads scope and sorts active rows by
    /// owner/index/GUID with repeated owner derivation. This snapshot needs the unfiltered domain only: read
    /// scope once and use shared nonDormantPinModels(in:) so both predicates stay identical.
    @MainActor
    private func pinnedTabChangeSnapshot() -> PinnedTabChangeSnapshot? {
        guard let context = mainContext else { return nil }
        do {
            let scope = try pinnedTabScope(in: context)
            let rows = try nonDormantPinModels(in: context)
                .map(PinnedTabRowChangeSnapshot.init)
                .sorted { $0.guid < $1.guid }
            return PinnedTabChangeSnapshot(scope: scope, rows: rows)
        } catch {
            AppLogError("[phi-sync] pin change snapshot failed: \(PhiSyncLog.describe(error))")
            return nil
        }
    }
}

/// Sync-visible bookmark/folder value snapshot (§5.7), matching PhiLocalBookmark fields: would the engine's
/// next outbound bytes change? Deliberately exclude favicon/lastSeen (not content edits) and updatedDate (also
/// advanced by those non-edit writes).
private struct BookmarkChangeSnapshot: Equatable {
    let syncId: String?
    let guid: String
    let spaceId: String?
    let profileId: String?
    let parentGuid: String?
    let index: Int
    let type: Int
    let title: String
    let url: URL
    let secondaryUrl: URL?
    let secondaryTitle: String?
    let source: Int
    let createdDate: Date
    let contentUpdatedDate: Date?
    let locationUpdatedDate: Date?

    init(_ model: TabDataModel, parentGuid: String?) {
        syncId = model.syncId
        guid = model.guid
        spaceId = model.spaceId
        profileId = model.profileId ?? model.profile?.profileId
        self.parentGuid = parentGuid
        index = model.index
        type = model.type
        title = model.title
        url = model.url
        secondaryUrl = model.secondaryUrl
        secondaryTitle = model.secondaryTitle
        source = model.source
        createdDate = model.createdDate
        contentUpdatedDate = model.contentUpdatedDate
        locationUpdatedDate = model.locationUpdatedDate
    }
}

/// Pin value snapshot matching PhiLocalPin. Keep splitPartnerGuid rather than resolving partner lineage
/// through another index: the partner row is also in this array, so its lineage change already changes the
/// snapshot. This superset misses no changes.
private struct PinnedTabRowChangeSnapshot: Equatable {
    let lineageId: String?
    let guid: String
    let spaceId: String?
    let profileId: String?
    let index: Int
    let title: String
    let url: URL
    let splitPartnerGuid: String?
    let source: Int
    let createdDate: Date
    let contentUpdatedDate: Date?
    let isDormant: Bool

    init(_ model: TabDataModel) {
        lineageId = model.pinLineageId
        guid = model.guid
        spaceId = model.spaceId
        profileId = model.profileId ?? model.profile?.profileId
        index = model.index
        title = model.title
        url = model.url
        splitPartnerGuid = model.splitPartnerGuid
        source = model.source
        createdDate = model.createdDate
        contentUpdatedDate = model.contentUpdatedDate
        isDormant = model.isPinnedTabDormant
    }
}

/// Pin snapshots compare scope plus rows. A scope change can alter every claimed row without changing any
/// physical row, so scope belongs in the snapshot.
private struct PinnedTabChangeSnapshot: Equatable {
    let scope: PinnedTabScope
    let rows: [PinnedTabRowChangeSnapshot]
}

/// Ten-column sync-visible rule snapshot (§6.5). Exclude local-only pendingLocalEdit and mergePartnerSyncId,
/// which never affect entity bytes (R-M3-4a-71). Include deletedDate: soft deletion carries local deletion
/// intent for next round's tombstone diff.
private struct URLRuleChangeSnapshot: Equatable {
    let id: String
    let syncId: String?
    let spaceId: String
    let host: String
    let pathPrefix: String?
    let askBeforeRouting: Bool
    let sortOrder: Int
    let contentUpdatedDate: Date?
    let targetUpdatedDate: Date?
    let deletedDate: Date?

    init(_ model: SpaceURLRule) {
        id = model.id
        syncId = model.syncId
        spaceId = model.spaceId
        host = model.host
        pathPrefix = model.pathPrefix
        askBeforeRouting = model.askBeforeRouting
        sortOrder = model.sortOrder
        contentUpdatedDate = model.contentUpdatedDate
        targetUpdatedDate = model.targetUpdatedDate
        deletedDate = model.deletedDate
    }
}

/// Value snapshot of a pinned-tab row used by `pinnedTabsPublisher` for
/// change detection across saves.
private struct PinnedTabSnapshot: Equatable {
    let guid: String
    let icon: String
    let title: String
    let url: URL
    let index: Int
    let lastSeen: Date?
    let updatedDate: Date
    let splitPartnerGuid: String?
    let layout: String?
    let lineageId: String?
    let profileId: String?
    let spaceId: String?

    init(_ model: TabDataModel) {
        guid = model.guid
        icon = model.icon
        title = model.title
        url = model.url
        index = model.index
        lastSeen = model.lastSeen
        updatedDate = model.updatedDate
        splitPartnerGuid = model.splitPartnerGuid
        layout = model.layout
        lineageId = model.pinLineageId
        profileId = model.profileId
        spaceId = model.spaceId
    }
}

/// Capture changed keys before Core Data clears them at didSave, so stored-favicon
/// writes on pinned rows skip the full refetch in every Space. Any other pinned-row
/// or scope change reloads. Never passes managed objects across queues.
private final class PinnedTabSaveEvidence {
    enum Change {
        case reload
        case favicon(Set<String>)
    }

    private struct Row {
        let previousType: Int?
        let keys: Set<String>
    }
    private final class Capture {
        var rows: [NSManagedObjectID: Row] = [:]
    }
    private static let faviconKeys: Set<String> = ["favicon", "updatedDate"]
    private let lock = NSLock()
    private let captures = NSMapTable<NSManagedObjectContext, Capture>(
        keyOptions: .weakMemory, valueOptions: .strongMemory)
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextWillSave, object: nil, queue: nil
        ) { [weak self] notification in
            guard let self, let context = notification.object as? NSManagedObjectContext else { return }
            let capture = Capture()
            for object in context.updatedObjects.union(context.deletedObjects) where object.entity.name == TabDataModel.entityName {
                capture.rows[object.objectID] = Row(
                    previousType: object.committedValues(forKeys: ["type"])["type"] as? Int,
                    keys: Set(object.changedValues().keys))
            }
            self.lock.lock()
            self.captures.setObject(capture, forKey: context)
            self.lock.unlock()
        }
    }

    func consume(_ notification: Notification) -> Change? {
        guard let context = notification.object as? NSManagedObjectContext else { return .reload }
        lock.lock()
        let capture = captures.object(forKey: context)
        captures.removeObject(forKey: context)
        lock.unlock()
        let pinnedRaw = TabDataType.pinnedTab.rawValue
        var faviconRows = Set<String>()
        for key in [NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey] {
            for object in notification.userInfo?[key] as? Set<NSManagedObject> ?? [] {
                if object.entity.name == BrowserDataSettingsModel.entityName { return .reload }
                guard object.entity.name == TabDataModel.entityName else { continue }
                let row = capture?.rows[object.objectID]
                guard LocalStore.tabType(from: object) == pinnedRaw || row?.previousType == pinnedRaw else { continue }
                guard key == NSUpdatedObjectsKey, let row, row.keys.contains("favicon"),
                      row.keys.isSubset(of: Self.faviconKeys),
                      let guid = object.value(forKey: "guid") as? String else { return .reload }
                faviconRows.insert(guid)
            }
        }
        return faviconRows.isEmpty ? nil : .favicon(faviconRows)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

extension LocalStore {
    /// Removes what a deleted Chromium Profile leaves in this store, in one save: the remotely
    /// soft-deleted Spaces still bound to it (`hiddenSpaceIds`, already deleted on the account,
    /// with their content, as a retention purge would), its Profile-scoped pinned rows
    /// (`profileId` set, `spaceId` nil) and its `ProfileModel` row. Idempotent. Used by Profile
    /// deletion (docs/sync.md, "Profile deletion and rename").
    func deleteProfileRowCascadeThrowing(profileId: String, hiddenSpaceIds: [String]) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try Self.deleteTabArchiveData(profileId: profileId, in: context)
            for spaceId in hiddenSpaceIds {
                try self.deleteSpaceCascadeBody(spaceId: spaceId, origin: .retentionPurge, in: context)
            }
            let owner: String? = profileId
            for row in try context.fetch(FetchDescriptor<TabDataModel>(
                predicate: #Predicate { $0.profileId == owner && $0.spaceId == nil }
            )) {
                context.delete(row)
            }
            for profile in try context.fetch(FetchDescriptor<ProfileModel>(
                predicate: #Predicate { $0.profileId == profileId }
            )) {
                context.delete(profile)
            }
        }
    }

    @MainActor
    func profile(with profileId: String, createIfNeeded: Bool = true) throws -> ProfileModel? {
        guard let context = mainContext else { return nil }
        return try profile(with: profileId, in: context, createIfNeeded: createIfNeeded)
    }

    @MainActor
    func upsertProfileDisplayNames(_ displayNamesByProfileId: [String: String]) {
        guard let context = mainContext, !displayNamesByProfileId.isEmpty else { return }

        do {
            var didChange = false
            for (profileId, rawDisplayName) in displayNamesByProfileId {
                let displayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !profileId.isEmpty, !displayName.isEmpty,
                      let profile = try profile(with: profileId, in: context, createIfNeeded: true) else {
                    continue
                }
                if profile.displayName != displayName {
                    profile.displayName = displayName
                    didChange = true
                }
            }
            if didChange {
                try context.save()
            }
        } catch {
            AppLogError("[LocalStore] Failed to upsert profile display names: \(error)")
        }
    }

    func removePinnedTab(
        _ tab: Tab,
        profileId: String,
        spaceId: String = LocalStore.defaultSpaceId
    ) {
        guard let guid = tab.guidInLocalDB else { return }
        performBackgroundWrite { context in
            do {
                guard let activeTab = try self.activePinnedTab(
                    resolving: guid,
                    profileId: profileId,
                    spaceId: spaceId,
                    in: context
                ) else {
                    AppLogWarn("[LocalStore] Active pinned tab not found for removal: \(guid)")
                    return
                }
                context.delete(activeTab)
            } catch {
                AppLogError("[LocalStore] Failed to remove pinned tab: \(error)")
            }
        }
    }
    
    func deleteTab(_ localGuid: String) {
        performBackgroundWrite { context in
            do {
                let predicate = #Predicate<TabDataModel> { $0.guid == localGuid }
                let descriptor = FetchDescriptor<TabDataModel>(predicate: predicate)
                let results = try context.fetch(descriptor)
                results.forEach { model in
                    context.delete(model)
                }
            } catch {
                AppLogError("[LocalStore] failed to delete tab: \(error.localizedDescription)")
            }
        }
    }
    
    /// Creates a pinned-tab record directly from a URL — the headless
    /// counterpart of `moveOrCreatePinnedTab`, which needs a live `Tab`.
    /// The record lands at `index` (clamped; appended when nil) in the active
    /// pinned-tab scope and reaches every covered window through
    /// `pinnedTabsPublisher`, where it shows as a closed pinned tab.
    ///
    /// A caller that writes one source entry once per owner passes the same
    /// `lineageId` for every copy, so widening the scope later collapses them
    /// back into one entry; the row's own guid is its lineage when it is nil.
    ///
    /// Returns false when the URL cannot be parsed, in which case no row was
    /// created. True means the write was accepted onto the store's queue; it
    /// runs asynchronously from there and logs its own failures.
    @discardableResult
    func createPinnedTab(guid: String,
                         url: String,
                         title: String,
                         profileId: String,
                         spaceId: String = LocalStore.defaultSpaceId,
                         index: Int? = nil,
                         lineageId: String? = nil) -> Bool {
        guard let parsedURL = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            AppLogWarn("[LocalStore] createPinnedTab: invalid URL \(url)")
            return false
        }
        performBackgroundWrite { context in
            do {
                try self.createPinnedTabBody(guid: guid,
                                             url: parsedURL,
                                             title: title,
                                             profileId: profileId,
                                             spaceId: spaceId,
                                             index: index,
                                             lineageId: lineageId,
                                             createdDate: nil,
                                             // Preserve existing behavior: TabDataModel.source defaults to 0
                                             // and this path never sets it.
                                             source: 0,
                                             in: context)
            } catch {
                AppLogError("[LocalStore] Failed to create pinned tab: \(error)")
            }
        }
        return true
    }

    func moveOrCreatePinnedTab(_ tab: Tab,
                               after afterGuid: String?,
                               profileId: String,
                               spaceId: String = LocalStore.defaultSpaceId,
                               newGuid: String? = nil) {
        let tabGuid = tab.guidInLocalDB ?? UUID().uuidString
        let tabLineageId = tab.pinnedLineageId
        let tabTitle = tab.title
        let tabIcon = tab.customIcon
        // Keep URL validation on the shared body's create branch: moving an existing row must still succeed
        // with an invalid URL. This conversion has no side effects.
        let tabURL = tab.url.flatMap { URL(string: $0) }
        performBackgroundWrite { context in
            do {
                try self.moveOrCreatePinnedTabBody(guid: tabGuid,
                                                   lineageId: tabLineageId,
                                                   title: tabTitle,
                                                   url: tabURL,
                                                   after: afterGuid,
                                                   profileId: profileId,
                                                   spaceId: spaceId,
                                                   newGuid: newGuid,
                                                   icon: tabIcon,
                                                   in: context)
            } catch {
                AppLogError("[LocalStore] Failed to move tab: \(error)")
            }
        }
    }

    func profile(with profileId: String, in context: ModelContext, createIfNeeded: Bool) throws -> ProfileModel? {
        let descriptor = FetchDescriptor<ProfileModel>(
            predicate: #Predicate<ProfileModel> { $0.profileId == profileId }
        )
        let profiles: [ProfileModel] = try context.fetch(descriptor)
        if let existingProfile = profiles.first {
            return existingProfile
        }
        guard createIfNeeded else {
            return nil
        }
        let profile = ProfileModel(profileId: profileId)
        // The Profile entity's `created_at_ms` (docs/sync.md, "Profile entity"). Rows created
        // before this was recorded keep nil, which publishes 0, "unknown".
        profile.createdDate = Date()
        context.insert(profile)
        return profile
    }
}

/// Core Data clears changedValues before didSave. Capture only field-name evidence on
/// the saving context's queue during willSave, and consume it after a successful save.
/// No model crosses queues and no table projection runs before the publisher debounce.
private final class SyncSaveEvidence {
    // Keep these aligned with the value snapshots above, including relationship-derived owners.
    static let bookmarkFields: Set<String> = [
        "syncId", "guid", "spaceId", "profileId", "profile", "parent", "index", "type", "title", "url",
        "secondaryUrl", "secondaryTitle", "source", "createdDate", "contentUpdatedDate", "locationUpdatedDate"
    ]
    static let pinFields: Set<String> = [
        "pinLineageId", "guid", "spaceId", "profileId", "profile", "index", "type", "title", "url",
        "splitPartnerGuid", "source", "createdDate", "contentUpdatedDate", "isPinnedTabDormant"
    ]
    static let ruleFields: Set<String> = [
        "id", "syncId", "spaceId", "host", "pathPrefix", "askBeforeRouting", "sortOrder",
        "contentUpdatedDate", "targetUpdatedDate", "deletedDate"
    ]

    private let fields: (NSManagedObject) -> Set<String>?
    private let lock = NSLock()
    private let evidence = NSMapTable<NSManagedObjectContext, NSNumber>(keyOptions: .weakMemory,
                                                                      valueOptions: .strongMemory)
    private var observer: NSObjectProtocol?

    init(fields: @escaping (NSManagedObject) -> Set<String>?) {
        self.fields = fields
        observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextWillSave, object: nil, queue: nil
        ) { [weak self] notification in
            guard let self, let context = notification.object as? NSManagedObjectContext else { return }
            let changed = context.insertedObjects.contains { fields($0) != nil }
                || context.deletedObjects.contains { fields($0) != nil }
                || context.updatedObjects.contains { object in
                    guard let relevant = fields(object) else { return false }
                    return !relevant.isDisjoint(with: object.changedValues().keys)
                }
            self.lock.lock()
            self.evidence.setObject(NSNumber(value: changed), forKey: context)
            self.lock.unlock()
        }
    }

    /// nil means no row in this publisher's domain changed; false is a local-only save.
    func consume(_ notification: Notification) -> Bool? {
        guard let context = notification.object as? NSManagedObjectContext else { return nil }
        lock.lock()
        let captured = evidence.object(forKey: context)?.boolValue
        evidence.removeObject(forKey: context)
        lock.unlock()
        guard LocalStore.notificationContainsChanges(notification, matching: { fields($0) != nil }) else { return nil }
        // Missing willSave evidence must fail toward scheduling, never hide a real edit.
        return captured ?? true
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
