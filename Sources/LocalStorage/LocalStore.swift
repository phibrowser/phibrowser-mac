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
    /// Says whether the rows of this store are no longer the app's to change
    /// (`refuseWrites`); nil for a store that nothing retired.
    private var isRetired: (@Sendable () -> Bool)?
    /// The rows that a retired store still saves (`refuseWrites`).
    private var keeps: (@Sendable (any PersistentModel) -> Bool)?

    /// From now on a writer job that changed rows is refused while `isRetired`
    /// says so, unless every changed row is one that `keeps` names: the rows
    /// of an account whose store is the data core's are the M6 import source,
    /// and nothing reads a row that is written there (docs/phi-data-core.md,
    /// "The legacy store's writers"). The account's legacy-format shell keeps
    /// the rows of the tab archive (`DataCoreDataGuards.shellKeepsWrites`).
    func refuseWrites(while isRetired: @escaping @Sendable () -> Bool,
                      keeping keeps: (@Sendable (any PersistentModel) -> Bool)? = nil) {
        self.isRetired = isRetired
        self.keeps = keeps
    }

    /// Saves what a writer job changed, or throws `legacyStoreRetired` for a
    /// retired store; the callers roll back. A job that changed nothing, as
    /// the jobs that only order the core's commands, passes, and so does a
    /// job that changed only rows that the store keeps.
    private func save() throws {
        if modelContext.hasChanges, isRetired?() == true {
            let changed = modelContext.insertedModelsArray + modelContext.changedModelsArray
                + modelContext.deletedModelsArray
            guard let keeps, !changed.isEmpty, changed.allSatisfy(keeps) else {
                throw LocalStoreWriteError.legacyStoreRetired
            }
        }
        try modelContext.save()
    }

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
            try save()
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
            try save()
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
    /// The account's bookmarks as the core delivered them (step B2), which the
    /// omnibox's snapshot reads instead of the legacy bookmark rows
    /// (`LocalStore+Omnibox.swift`). Set once when the account creates the
    /// store, in every build; nil only in the harnesses.
    var omniboxBookmarks: OmniboxBookmarkSource?
    /// The same for the Pins (step P2): the omnibox reads the core's Pins and
    /// their scope here, and with both sources set it reads no legacy row.
    var omniboxPins: OmniboxPinSource?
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
            // The Pins are the data core's in every build: no legacy Pin repair runs at the open
            // (decision H of open point 51; `healDuplicatePinnedTabRowsBody` stays for the tests).
            // The account's own store refuses a writer job that changes its rows once the data
            // core has claimed the account. The first job of the queue, so it is in force before
            // any write; a store at another place (a test's, a migration's) is not the account's.
            // The account's legacy-format shell (`Account.localStorage` since M6-6) refuses the
            // same way, so a legacy write path fails loudly instead of writing where nobody reads,
            // except for the rows of the tab archive, whose device-local store the shell is.
            let isShell = storeDirectoryURL?.standardizedFileURL
                == DataCoreAdmission.legacyShellDirectory(in: userDir).standardizedFileURL
            if storeDirectoryURL == nil || isShell {
                let isRetired: @Sendable () -> Bool = { DataCoreDataGuards.coreOwns(accountDirectory: userDir) }
                let keeps: (@Sendable (any PersistentModel) -> Bool)?
                if isShell {
                    keeps = { model in DataCoreDataGuards.shellKeepsWrites(of: model) }
                } else {
                    keeps = nil
                }
                continuation.yield {
                    await actor.refuseWrites(while: isRetired, keeping: keeps)
                }
            }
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

extension LocalStore {

    // Read operations use the main context.
    
    func performBackgroundWrite(_ block: @escaping (ModelContext) -> Void) {
        guard let writeActor, let writeJobContinuation else { return }
        postOmniboxNativeDataWillChange()
        writeJobContinuation.yield {
            await writeActor.beginOmniboxWriteJob()
            await writeActor.perform(block)
        }
    }

    /// Enqueues `block` on the FIFO writer at once, as `performBackgroundWrite` does, and hands its
    /// result to `completion` on the writer once it ran. A throw rolls the transaction back, as
    /// `performBackgroundWriteAndWaitThrowing` does. The bookmark and Pin facades submit through it,
    /// so the order of submission is the order of the writes. Like every writer job it tells the
    /// omnibox snapshot that the store is about to change and advances its epoch.
    func enqueueBackgroundWrite<Result: Sendable>(_ block: @escaping (ModelContext) throws -> Result,
                                                  completion: @escaping (Swift.Result<Result, Error>) -> Void) {
        guard let writeActor, let writeJobContinuation else {
            completion(.failure(LocalStoreWriteError.storeUnavailable))
            return
        }
        postOmniboxNativeDataWillChange()
        writeJobContinuation.yield {
            await writeActor.beginOmniboxWriteJob()
            do {
                completion(.success(try await writeActor.performThrowing(block)))
            } catch {
                completion(.failure(error))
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
    
}

extension LocalStore {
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

