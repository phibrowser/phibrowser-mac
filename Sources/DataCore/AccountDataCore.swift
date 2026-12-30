// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import CryptoKit
import Foundation
import PhiDataCore
import PostHog
import Security

/// The data core of one account on the integration branch
/// (docs/phi-data-core.md).
///
/// It decides once whether the account may use the core, mounts the account's
/// store, gives an empty account its first rows and closes the mount. It keeps
/// no account data: readers use the snapshots of the session, and every write
/// is a command of the session. The guest (Guest Mode) has one too: its store
/// never syncs (`DataCoreMountOwner`).
///
/// One object exists for each account ID, so every `Account` object of one
/// user shares one mount. The members are thread-safe.
final class AccountDataCore: @unchecked Sendable {
    /// Why an account has no mounted core.
    enum Unavailable: Error, Equatable {
        /// Files of the legacy store or of the legacy sync engine exist, and
        /// the account was never claimed for the core: the import of its data
        /// runs (M6-6) and the account mounts when it activates.
        case legacyData
        /// The account's core directory could not be prepared.
        case directory(String)
        /// The mount was refused or failed.
        case mount(String)
        /// The data folder is being copied or replaced (`closeAndHoldAll`).
        case held
    }

    /// The directory of the core inside the account directory. It holds the
    /// claim and the store directory.
    static let directoryName = DataCoreAdmission.directoryName
    /// The control directory that the core is mounted on.
    static let storeDirectoryName = DataCoreAdmission.storeDirectoryName
    static let dataFileName = DataCoreAdmission.dataFileName
    /// The app's durable record that its discovery found no legacy data when
    /// it first gave this account to the core.
    static let claimFileName = DataCoreAdmission.claimFileName

    private static let registryLock = NSLock()
    private static var registry: [String: AccountDataCore] = [:]
    /// Whether this process took (or found) the device-level seal of the
    /// device's defaults; guarded by `registryLock`.
    private static var deviceSealChecked = false

    /// While the data folder is copied or replaced: no mount opens
    /// (`closeAndHoldAll`). `replaced` stays until the process ends: the
    /// folder is another one, and what this process still has in memory of
    /// the old one must not be written into it (`AccountUserDefaults`).
    private enum FolderHold { case none, held, replaced }
    private static let holdLock = NSLock()
    private static var folderHold = FolderHold.none
    static var folderWasReplaced: Bool { holdLock.withLock { folderHold == .replaced } }
    /// Also for a mount that is not one of this class (`DataCoreGuestSignIn`).
    static var folderIsHeld: Bool { holdLock.withLock { folderHold != .none } }

    /// The object of the account's ID.
    static func shared(for account: Account) -> AccountDataCore {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[account.userID] {
            return existing
        }
        // In a process that hosts XCTest the directory is a temporary one
        // (step T, `DataCoreTestIsolation`).
        let directory = DataCoreTestIsolation.accountDirectory(account.userDataStorage, accountID: account.userID)
        // Before any store of this process mounts, and so before the
        // settings mirror can write the device's defaults: the device-level
        // seal that the import of a synced account takes its device's
        // settings from (M6-4, the coordinator's ruling of 2026-12-03). It is
        // written once per data root and never rewritten.
        if !deviceSealChecked {
            deviceSealChecked = true
            let root = DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: directory)
            if DataCoreDeviceDefaultsSeal.ensure(dataRoot: root,
                                                 persistentDomain: DataCoreDeviceDefaultsSeal.appPersistentDomain) {
                let trusted = DataCoreDeviceDefaultsSeal.read(dataRoot: root).trusted
                AppLogInfo("[PhiDataCore] sealed the device's defaults for the import (trusted: \(trusted))")
            }
        }
        let created = AccountDataCore(accountID: account.userID, accountDirectory: directory)
        registry[account.userID] = created
        return created
    }

    private let accountID: String
    /// The account's directory that holds the core's claim and store
    /// (`users/<ID>`, or its stand-in in a test run).
    let accountDirectory: URL
    private let lock = NSLock()
    private var opening: Task<AccountSession, Error>?
    /// The hand-over of the running mount's first data (`DataCoreColdStart`).
    private var handoff: DataCoreMountHandoff<DataCoreFirstData>?
    /// Counts the mounts, so that a failed one clears only itself.
    private var mountNumber = 0
    /// The number of the mount that runs, nil after its close: only its first
    /// data becomes the read model.
    private var liveMount: Int?
    private var closing: Task<Void, Never>?
    /// Whether the last close of a mounted store ended with the core's clean
    /// report, so that nothing holds the store's files.
    private var closedClean = true
    /// This account was open, or was asked for, while the folder is held:
    /// `releaseHold` opens it again.
    private var opensAfterHold = false
    /// The import of the account's legacy data (M6-6): whether one runs,
    /// and its task, kept after a close stopped it so that the next import or
    /// mount waits for its end.
    private var importTurn = DataCoreImportTurn()
    private var importTask: Task<Void, Never>?
    /// The account's legacy-format shell (`Account.localStorage`), the
    /// host's device-local store of the tab archive, once it exists.
    private weak var legacyShell: LocalStore?
    /// Whether the carry-over of the imported tab archives runs.
    private var carryingArchives = false
    private var sendsFirstRows = false
    /// The effect executors of the mount (`DataCoreEffects`).
    private var effects: DataCoreEffects?
    /// The session of the mount with the lock of its native Profile list
    /// (`DataCoreProfileListGate`), for the conversion of a Profile to an
    /// agent Profile; set with `effects` and cleared with them.
    private var profileConversion: (session: AccountSession, gate: DataCoreProfileListGate)?
    /// The hints of the mount for Chromium's own sync.
    private var hints: DataCoreChromiumHintForwarder?
    /// The read model of the mount (`DataCoreReadModel`), created with it and
    /// ended with it.
    private var mountedReadModel: DataCoreReadModel?
    /// The read model of the current mount as it changes: the model when it is
    /// installed (on the main thread), nil when the mount closes. `SpaceManager`
    /// takes its Spaces from it (`DataCoreSpaceRows.updates`).
    let readModels = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
    /// Where the core's sync of the current mount stands (docs/phi-data-core.md,
    /// "The sync status"); `notStarted` without a mount and for a store that is
    /// not paired.
    let syncStatus = DataCoreSyncStatusFeed()
    /// The core's reduced report of the current mount's sync (step A7a).
    let syncReport = DataCoreSyncReportFeed()
    /// Why the account's store is not in use, when it is not: a refused
    /// admission or a failed mount, until a mount delivers its first data.
    /// The Sync pane shows it and offers `open()` again.
    let storeProblem = DataCoreStoreProblemFeed()
    /// Whether a mount of this run was already opened again by itself after
    /// its runtime ended without a close (`runtimeEnded`); guarded by `lock`.
    private var remountedAfterEnd = false
    /// The account's bookmarks (docs/phi-data-core.md, "The Bookmarks family"):
    /// the bookmark facade over the mounted store, following `readModels`.
    /// `LocalStore.bookmarkStore` answers it.
    let bookmarkStore: DataCoreBookmarkStore
    /// The omnibox's copy of the account's bookmarks (`OmniboxBookmarkSource`),
    /// replaced at each delivery of `bookmarkStore`'s trees.
    let omniboxBookmarks = OmniboxBookmarkSource()
    private var omniboxBookmarksFollow: AnyCancellable?
    /// The account's Pins (docs/phi-data-core.md, "The Pins family"): the Pin
    /// facade over the mounted store, following `readModels`.
    /// `LocalStore.pinStore` answers it.
    let pinStore: DataCorePinStore
    /// The omnibox's copy of the account's Pins, replaced at each delivery of
    /// `pinStore`'s lists, and the omnibox's view of it.
    private let pinSearch: DataCorePinSearchSource
    let omniboxPins: OmniboxPinSource
    private var omniboxPinsFollow: AnyCancellable?
    /// The launch snapshot's mirror of the sync state (C1,
    /// `DataCoreLaunchAnalytics`).
    private var launchMirror: DataCoreSyncStatusObservation?
    /// The Chromium passphrases of this account's mount (step A6), in memory
    /// only; `getPhiProfileSyncInfo` reads them.
    let chromiumKeys = DataCoreChromiumKeys(
        notify: { DispatchQueue.main.async { ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?() } },
        note: { AppLogInfo($0) })
    /// The shared device item that Athena reads (docs/sync.md, "Shared device
    /// item"); nil for a store that never syncs, and in a process that hosts
    /// XCTest, which must not write the user's Keychain.
    @MainActor var sharedDevice: DataCoreSharedDevice? {
        if let madeSharedDevice { return madeSharedDevice }
        guard syncAllowed, !DataCoreTestIsolation.isHostingTests else { return nil }
        let accountID = accountID
        // The signed-in account's own defaults, where the earlier versions
        // kept the epoch: another `Account` object of the same user would
        // write its own copy of the file.
        let signedIn = { () -> Account? in
            AccountController.shared.account.flatMap { $0.userID == accountID ? $0 : nil }
        }
        let made = DataCoreSharedDevice(
            store: SharedDeviceItemStore(accountId: accountID, failureLog: .app),
            keys: DataCoreKeychainDeviceKeys(accountID: accountID),
            readEpoch: { signedIn()?.userDefaults.data(forKey: SharedDeviceEpoch.defaultsKey) },
            writeEpoch: { signedIn()?.userDefaults.set($0, forKey: SharedDeviceEpoch.defaultsKey) ?? false },
            isCurrentAccount: { signedIn() != nil },
            failureLog: .app)
        madeSharedDevice = made
        return made
    }
    @MainActor private var madeSharedDevice: DataCoreSharedDevice?
    /// Feed the item from the sync status and the sync report.
    private var sharedDeviceFollow: [DataCoreSyncStatusObservation] = []
    /// The key-service works of this account's mount, one at a time.
    @MainActor let keyServiceWorks = DataCoreKeyServiceWorks()
    /// Another device's request to start sync over: the "Was that you?" alert
    /// and the banner of Settings → Sync (docs/phi-data-core.md, "Starting
    /// sync over"). Nil for a store that never syncs, and in a process that
    /// hosts XCTest, which must show no alert.
    @MainActor var startOverRequests: DataCoreStartOverCenter? {
        if let madeStartOverRequests { return madeStartOverRequests }
        guard DataCoreStartOverCenter.isOffered(owner, buildSupportsAuthentication: PhiBuildCapabilities.supportsAuthentication,
                                                offersStartOver: DataCoreSyncBackend.offersStartOver),
              !DataCoreTestIsolation.isHostingTests else { return nil }
        let accountID = accountID
        let made = DataCoreStartOverCenter(
            source: self, works: keyServiceWorks,
            presenter: DataCoreStartOverAlertPresenter(openAccountPage: {
                NSWorkspace.shared.open(DataCoreStartOverText.accountPageURL)
            }),
            isCurrentAccount: { AccountController.shared.account?.userID == accountID },
            note: { AppLogInfo("[DataCoreSync] start over: \($0)") })
        madeStartOverRequests = made
        return made
    }
    @MainActor private var madeStartOverRequests: DataCoreStartOverCenter?
    /// Whether the setup sheet of Settings → Sync shows for this account, on
    /// any page. Its flow keeps the mount's session, so the folder is not at
    /// rest (`workOnFolder`), and no start-over alert covers it.
    @MainActor var setupOnScreen = false {
        didSet { startOverRequests?.setupOnScreen = setupOnScreen }
    }
    /// Feed it from the sync status and the ends of the rounds.
    private var startOverFollow: [DataCoreSyncStatusObservation] = []
    /// Asks for the passphrases again when the unlock reaches `ready`.
    private var keysOnReady: DataCoreSyncStatusObservation?
    /// What the current mount's store holds (step M8): read again after each
    /// sync report, for the Sync pane and a feedback report.
    let heldInput = DataCoreHeldInputCache()
    private var heldOnReport: DataCoreSyncStatusObservation?
    /// Shows `presentStoreProblem` for a store that is not in use.
    private var storeAlert: DataCoreSyncStatusObservation?
    /// Whether this run already told the user about the store; guarded by
    /// `lock`. "Try Again" of the alert clears it, and so does the alert of an
    /// import that closes by itself (`DataCoreStoreAlertChange`).
    private var storeAlertShown = false
    /// The alert that the window shows about the store, with the problem it
    /// tells, while it is shown: it closes by itself when the problem changes
    /// (an import that ends, a store that opens).
    @MainActor private var storeSheet: (alert: NSAlert, window: NSWindow, problem: DataCoreStoreProblem)?
    /// The app's durable record of a cleanup of this store (step A7b): the
    /// barrier of `quiesceSync`, the artifact receipts and a pending work.
    let cleanupRecord: DataCoreCleanupRecord
    /// The cleanup steps and the unavailable device-key answers of this
    /// account's mounts, by which a cleanup's `pending` answer is judged
    /// (`DataCoreCleanupWork`).
    private let effectTally = DataCoreEffectTally()
    /// Every cleanup of this store goes through it (step A7b, core ABI 1.67).
    var cleanupWork: DataCoreCleanupWork {
        DataCoreCleanupWork(record: cleanupRecord, tally: effectTally)
    }
    /// The app's durable record of "use your account's data" at the pairing:
    /// the operation and the Profiles of the work until the pairing after it.
    let replaceRecord: DataCoreReplaceRecord
    /// The app's durable record that it removes this account's directory
    /// (the account deletion through the core, ABI 1.50).
    var removalMarker: DataCoreAccountRemovalMarker {
        DataCoreAccountRemovalMarker(accountDirectory: accountDirectory)
    }

    init(accountID: String, accountDirectory: URL) {
        self.accountID = accountID
        self.accountDirectory = accountDirectory
        cleanupRecord = DataCoreCleanupRecord(fileURL: accountDirectory
            .appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(DataCoreCleanupRecord.fileName))
        replaceRecord = DataCoreReplaceRecord(fileURL: accountDirectory
            .appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(DataCoreReplaceRecord.fileName))
        bookmarkStore = DataCoreBookmarkStore(models: readModels.eraseToAnyPublisher(),
                                              configuration: Self.bookmarkConfiguration)
        pinStore = DataCorePinStore(models: readModels.eraseToAnyPublisher(), configuration: Self.pinConfiguration)
        let pinSearch = DataCorePinSearchSource()
        self.pinSearch = pinSearch
        let omniboxPins = OmniboxPinSource { profileID, spaceID in
            let read = pinSearch.read(PinPlace(profileId: profileID, spaceId: spaceID))
            return OmniboxPinSource.Read(epoch: read.epoch, scope: read.scope?.rawValue,
                                         entities: read.candidates?.compactMap {
                OmniboxNativeSnapshotReader.pinEntity(id: $0.id, title: $0.title, url: $0.url, panes: $0.panes,
                                                      lastSeen: $0.lastSeen, icon: $0.icon)
            })
        }
        self.omniboxPins = omniboxPins
        omniboxBookmarksFollow = bookmarkStore.trees.sink { [omniboxBookmarks] trees in
            omniboxBookmarks.replace(trees)
        }
        omniboxPinsFollow = pinStore.forests.sink { forest in
            pinSearch.replace(forest)
            omniboxPins.didReplace()
        }
        // Step M8: a report means a round ended or a problem changed; what the
        // store holds may have changed with it.
        heldOnReport = syncReport.observe { [weak self] report in
            guard report != nil, let self else { return }
            Task.detached { _ = await self.refreshHeldInput() }
        }
        // The owner's decision of 2026-12-01: the window says why it is empty.
        // A moment later, so that a mount that is opened again at once (a
        // runtime that ended) says nothing. An alert whose problem no longer
        // holds closes at once.
        storeAlert = storeProblem.observe { [weak self] problem in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.storeProblemChanged(problem) }
            }
        }
        // On the main queue, in the order of the core's events.
        sharedDeviceFollow = [
            syncStatus.observe { [weak self] state in
                guard state != .notStarted else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.sharedDevice?.take(state) } }
            },
            syncReport.observe { [weak self] report in
                guard let report else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.sharedDevice?.take(report) } }
            },
        ]
        startOverFollow = [
            syncStatus.observe { [weak self] state in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.startOverRequests?.take(state) } }
            },
            // While the stream is down no notice comes: the ends of the
            // core's own polls ask instead.
            syncReport.observe { [weak self] report in
                guard let self, let report, !report.roundRunning,
                      let effects = self.lock.withLock({ self.effects }), !effects.streamIsOpen else { return }
                self.checkStartOverRequests(.fallback)
            },
        ]
        launchMirror = syncStatus.observe { state in
            if let paired = DataCoreLaunchAnalytics.paired(state) { DataCoreLaunchAnalytics.record(paired: paired) }
        }
        keysOnReady = syncStatus.observe { [weak self] state in
            guard state == .ready, let self else { return }
            // A new enrollment reached ready: a barrier of an earlier cleanup
            // ends here (step A7b).
            if self.cleanupRecord.barrierHeld {
                try? self.cleanupRecord.update { $0.barrier = nil; $0.receipts = [] }
                AppLogInfo("[PhiDataCore] account \(self.accountID): cleanup barrier released at ready")
            }
            Task { @MainActor in self.refreshChromiumKeys() }
        }
        // Step A4: the app's activation and the Mac's wake ask the mount for a
        // round (`.foreground`, which also lets an unlock that waits try again),
        // as the legacy engine's foreground and wake catch-ups did. Without a
        // mount that may sync they ask nothing.
        syncTriggers = [
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.requestSync(.foreground, reason: "activation")
                    if let self { DataCoreGuestSignIn.resumeOwed(accountID: self.accountID) }
                }
            },
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestSync(.foreground, reason: "wake") }
                self?.checkStartOverRequests(.wake)
            },
        ]
    }

    /// Reads another device's request to start sync over, on the main actor.
    private func checkStartOverRequests(_ trigger: DataCoreStartOverCenter.Trigger) {
        Task { @MainActor [weak self] in await self?.startOverRequests?.check(trigger) }
    }

    /// The observers of `init`'s sync triggers.
    private var syncTriggers: [NSObjectProtocol] = []

    /// Whether this account's store may set up and unlock the core's sync
    /// (step A4, `DataCoreSyncStart.allowed`): an account's store in a build
    /// with sign-in, never the guest's and never the open-source build.
    var syncAllowed: Bool {
        DataCoreSyncStart.allowed(owner, buildSupportsAuthentication: PhiBuildCapabilities.supportsAuthentication)
    }

    /// The works of the first-time setup of the current mount (step A3); nil
    /// without a mount or for a store that never syncs.
    @MainActor
    var setupWorks: DataCoreSetupWorks? {
        guard syncAllowed else { return nil }
        return readModel?.session
    }

    /// The core's notices about requests to start sync over (ABI 1.62), on
    /// the main thread; they name nothing and can come when nothing changed.
    /// The setup's waiting page reads its own request again on each, beside
    /// its 3-second reads; `startOverRequests` reads those of other devices.
    let startOverNotices = PassthroughSubject<Void, Never>()

    /// Asking to start sync over (ABI 1.64) in the setup of the current mount:
    /// only in builds that offer it (`DataCoreSyncBackend.offersStartOver`,
    /// which also sets `OpenRequest.start_over_requests`), with the user's
    /// fresh sign-in. Nil otherwise: the setup offers no "Start over"
    /// (docs/phi-data-core.md, "Starting sync over").
    @MainActor
    var startOverContext: DataCoreStartOverContext? {
        guard syncAllowed, DataCoreSyncBackend.offersStartOver, let works = readModel?.session else { return nil }
        return DataCoreStartOverContext(works: works,
                                        signIn: { await AuthManager.shared.reauthenticateInteractively() },
                                        cancelSignIn: { AuthManager.shared.cancelOngoingWebAuthentication() })
    }

    /// Asks the mount to unlock the core's sync (step A4): after each mount and
    /// after a setup paired this Mac. A store that is not paired answers
    /// `notEnrolled` and asks nothing; a paired one reports its progress
    /// through `syncStatus`, and once it is ready the core syncs in rounds by
    /// itself. Nothing for the guest or the open-source build.
    @MainActor
    func startSync(reason: String) {
        guard syncAllowed, let session = readModel?.session else { return }
        let accountID = accountID
        Task.detached { [weak self] in
            do {
                let start = try await session.unlockSync()
                AppLogInfo("[PhiDataCore] account \(accountID) unlock (\(reason)): \(start)")
                if let paired = DataCoreLaunchAnalytics.paired(start) { DataCoreLaunchAnalytics.record(paired: paired) }
                await self?.followSharedDevice(of: session) { $0.take(start) }
            } catch {
                AppLogWarn("[PhiDataCore] account \(accountID) could not ask to unlock (\(reason)): \(error)")
            }
        }
    }

    /// Asks the mount for the Chromium passphrases of the device's Profiles
    /// again (step A6): when the unlock reaches `ready` and whenever the core
    /// says that what the app may hold changed. Never for the guest or the
    /// open-source build.
    @MainActor
    func refreshChromiumKeys() {
        guard syncAllowed, !cleanupRecord.barrierHeld, let model = readModel else { return }
        chromiumKeys.refresh(model.session) { [weak model] in
            model?.profiles?.profiles.map(\.id) ?? []
        }
    }

    /// The barrier of `quiesceSync` (step A7b): drops the Chromium
    /// passphrases, which tells Chromium, and closes the invalidation stream
    /// of this mount. The record's barrier keeps them stopped.
    private func quiesceSync() {
        chromiumKeys.dropAll()
        lock.withLock { effects }?.closeStreams()
    }

    /// The account's devices (ABI 1.42); nil without a mount that may sync.
    /// The Sync pane reads it through `DataCoreDevicePaneWork`, one work at a
    /// time.
    func listDevices() async -> Phi_Host_V1_AccountDevices? {
        guard syncAllowed, let session = try? await session() else { return nil }
        return try? await session.listDevices()
    }

    /// The requests of other devices that wait for an approval (ABI 1.60);
    /// nil without a mount that may sync. Like the two decisions below it
    /// takes the mount that stands and never opens one: the core's notice and
    /// the user's answer can come while the mount closes.
    func listJoinRequests() async -> Phi_Host_V1_JoinRequests? {
        guard syncAllowed, let session = readModel?.session else { return nil }
        return try? await session.listJoinRequests()
    }

    /// Approves a request after the user compared `code` (ABI 1.60); the
    /// account key never leaves the core. nil when the work did not run.
    func approveJoinRequest(_ id: String, code: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome? {
        guard syncAllowed, let session = readModel?.session else { return nil }
        return try? await session.approveJoinRequest(id, verificationCode: code)
    }

    /// Denies a request (ABI 1.60). nil when the work did not run.
    func denyJoinRequest(_ id: String) async -> Phi_Host_V1_JoinRequestDecisionOutcome? {
        guard syncAllowed, let session = readModel?.session else { return nil }
        return try? await session.denyJoinRequest(id)
    }

    /// Sends a cleanup work (ABI 1.43) through `cleanupWork`, which keeps a
    /// `pending` answer's mode in the record, so that the next mount sends the
    /// same work again; any other answer of that mode clears it, and a
    /// removal or reset that the core never began keeps nothing. Nil without
    /// a mount that may sync.
    func runCleanup(_ mode: Phi_Host_V1_SyncCleanupMode) async -> Phi_Host_V1_SyncCleanup? {
        try? await runCleanupResult(mode).get()
    }

    /// `runCleanup` with the reason of a work that gave no answer: the
    /// store's refusal for now (`blocked`) apart from everything else.
    func runCleanupResult(_ mode: Phi_Host_V1_SyncCleanupMode) async
        -> Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure> {
        guard syncAllowed, let session = try? await session() else { return .failure(.unavailable) }
        let result = await cleanupWork.run(mode, on: session)
        switch result {
        case .success(let answer):
            AppLogInfo("[PhiDataCore] account \(accountID) cleanup \(mode): \(answer.outcome)")
            await followSharedDevice(of: session) { $0.take(answer.outcome) }
        case .failure(.deviceKeyUnavailable):
            AppLogWarn("[PhiDataCore] account \(accountID) cleanup \(mode): the Keychain could not be read; nothing kept")
        case .failure(.unavailable):
            AppLogWarn("[PhiDataCore] account \(accountID) cleanup \(mode) gave no answer or was not begun; nothing kept")
        case .failure(let failure):
            AppLogWarn("[PhiDataCore] account \(accountID) cleanup \(mode) gave no answer: \(failure)")
        }
        return result
    }

    /// Deletes this device's data of the account through the core (ABI
    /// 1.50), after the app deleted the account at the service: the core
    /// seals the store, has the app remove the account's device-key items and
    /// prove their absence, and asks once for the removal of the account's
    /// directory, which the app records (`removalMarker`) and performs when
    /// the mount is closed. Nil without a mount that may sync, or when the
    /// work could not be sent. `pending` stays journaled in the store.
    func deleteAccountData() async -> Phi_Host_V1_AccountDataDeletionOutcome? {
        guard syncAllowed, let session = try? await session() else { return nil }
        do {
            let outcome = try await session.deleteAccountData()
            AppLogInfo("[PhiDataCore] account \(accountID) data deletion: \(outcome)")
            return outcome
        } catch {
            AppLogWarn("[PhiDataCore] account \(accountID) data deletion could not be sent: \(type(of: error))")
            return nil
        }
    }

    /// `deleteAccountData` for the account `accountID`, when this process
    /// holds its core; nil otherwise. The account deletion's finalize calls
    /// it before it closes the mounts.
    static func deleteAccountData(accountID: String) async -> Phi_Host_V1_AccountDataDeletionOutcome? {
        guard let core = registryLock.withLock({ registry[accountID] }) else { return nil }
        return await core.deleteAccountData()
    }

    /// An answer of `session` for the shared device item; not of a mount that
    /// closed meanwhile.
    @MainActor
    private func followSharedDevice(of session: AccountSession, _ take: @MainActor (DataCoreSharedDevice) -> Void) {
        guard readModel?.session === session, let sharedDevice else { return }
        take(sharedDevice)
    }

    /// A cleanup step of mount `number` for the shared device item.
    @MainActor
    private func followSharedDevice(_ step: DataCoreCleanupStep, mount number: Int) {
        guard lock.withLock({ liveMount == number }) else { return }
        sharedDevice?.take(step)
    }

    /// Deletes the shared device item of the deleted account `accountID` and
    /// keeps this process from writing it again. The account deletion's
    /// finalize calls it with the removal of the device key that it mirrors.
    @MainActor
    static func removeSharedDeviceItem(accountID: String) {
        if let mirror = registryLock.withLock({ registry[accountID] })?.sharedDevice {
            mirror.retire()
        } else {
            SharedDeviceItemStore(accountId: accountID, failureLog: .app).delete()
        }
    }

    /// Reads what the mount's store holds (core ABI 1.47) and keeps the
    /// summary for the Sync pane and a feedback report. Counts and reason
    /// names only. Nil without a mount that may sync, or when the read
    /// failed; the kept summary is then left as it is. It takes the session
    /// of the mount that stands and never opens one, so a report that comes
    /// while the mount closes cannot mount the store again.
    @discardableResult
    func refreshHeldInput() async -> DataCoreHeldInputSummary? {
        guard syncAllowed, let session = readModel?.session,
              let held = try? await session.readHeldInput() else { return nil }
        let summary = DataCoreHeldInputSummary.make(held)
        heldInput.set(summary)
        return summary
    }

    /// The cleanup that the record keeps as pending, sent again.
    func resumePendingCleanup() {
        guard syncAllowed, let mode = cleanupWork.pendingMode else { return }
        Task.detached { [weak self] in _ = await self?.runCleanup(mode) }
    }

    /// Asks the mount for a round now (step A4): `.user` for Sync now,
    /// `.foreground` at the app's activation and the Mac's wake. The answer
    /// says only whether the rounds run. Nothing for the guest or the
    /// open-source build.
    @MainActor
    func requestSync(_ demand: Phi_Host_V1_SyncDemand, reason: String) {
        guard syncAllowed, !cleanupRecord.barrierHeld, let session = readModel?.session else { return }
        let accountID = accountID
        Task.detached {
            do {
                let outcome = try await session.requestSync(demand)
                AppLogInfo("[PhiDataCore] account \(accountID) round asked (\(reason)): \(outcome)")
            } catch {
                AppLogWarn("[PhiDataCore] account \(accountID) could not ask for a round (\(reason)): \(error)")
            }
        }
    }

    /// The Pin adapter's configuration from the app.
    private static let pinConfiguration = DataCorePinStore.Configuration(
        owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId),
        bookmarkOwners: DataCoreBookmarkOwners(defaultSpace: LocalStore.defaultSpaceId),
        canonicalURL: { canonicalFaviconURLString($0) },
        note: { AppLogWarn($0) })

    /// Asks the mounted store to follow the device's native Profiles now (ABI
    /// 1.36, `followNativeProfiles()`): when Chromium's Profile list becomes
    /// complete or changes, and after the user's deletion of a Profile, which
    /// is legacy until step R5. Without an installed read model nothing is
    /// asked (a mount asks for the list itself right after `Ready`), and it
    /// never starts a mount. `held` and `unavailable` are logged only: the core
    /// asks for the list again by itself.
    @MainActor
    func followNativeProfiles(reason: String) {
        guard let session = readModel?.session else { return }
        let accountID = accountID
        Task.detached {
            do {
                let followed = try await session.followNativeProfiles()
                switch followed.outcome {
                case .changed, .unchanged:
                    break
                default:
                    AppLogInfo("[PhiDataCore] account \(accountID) did not follow the native Profiles "
                        + "(\(reason)): \(followed.outcome), \(followed.hold)")
                }
            } catch {
                AppLogWarn("[PhiDataCore] account \(accountID) could not ask to follow the native Profiles: \(error)")
            }
        }
    }

    /// Makes the native Profile `profile` device-only in the mounted store
    /// (core ABI 1.71, `MakeProfileDeviceOnly`) and writes the app's agent
    /// mark with `mark` when the store keeps it so, both under the mount's
    /// list lock (`DataCoreProfileConversion.makeDeviceOnly`). Without a
    /// mounted store it refuses with `profile_syncing`. The caller follows
    /// the native Profiles afterwards.
    func makeProfileDeviceOnly(_ profile: String, removeFromAccount: Bool,
                               mark: @escaping @Sendable () async -> Void) async -> DataCoreProfileConversion.Result {
        let mounted = lock.withLock { profileConversion }
        let result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: profile, removeFromAccount: removeFromAccount,
            works: mounted?.session, gate: mounted?.gate, mark: mark)
        AppLogInfo("[PhiDataCore] account \(accountID): conversion of a Profile to an agent Profile "
            + "(remove from account: \(removeFromAccount)): \(result)")
        return result
    }

    /// The mounted store's row of the native Profile `profile`, from the read
    /// model; nil without a mounted store or a row.
    @MainActor
    func profileRow(_ profile: String) -> DataCoreProfileValue? {
        readModel?.profiles?.profiles.first { $0.id == profile }
    }

    /// The bookmark adapter's configuration from the app: the facade's name
    /// of the default Space, the legacy import's localized landing titles, the
    /// canonical page match of the image guard, and the log.
    private static let bookmarkConfiguration = DataCoreBookmarkStore.Configuration(
        owners: DataCoreBookmarkOwners(defaultSpace: LocalStore.defaultSpaceId),
        importedFolders: DataCoreImportedFolders(arcTitle: LocalStore.importedFromArcFolderTitle,
                                                 diaTitle: LocalStore.importedFromDiaFolderTitle),
        canonicalURL: { canonicalFaviconURLString($0) },
        note: { AppLogWarn($0) })

    /// Whose store this is: the guest's never syncs. An account's backend is
    /// read at each admission, as before.
    private var owner: DataCoreMountOwner {
        // The hostless package names the guest without the app's types.
        assert(DataCoreMountOwner.guestStorageID == Account.defaultUid)
        return DataCoreMountOwner(accountID: accountID,
                                  accountBackend: DataCoreSyncBackend.identity)
    }

    /// What only the legacy store and the legacy sync engine write in an
    /// account directory (`DataCoreAdmission.legacySources`).
    static func legacySources(in accountDirectory: URL,
                              fileManager: FileManager = .default) -> [URL] {
        DataCoreAdmission.legacySources(in: accountDirectory, fileManager: fileManager)
    }

    /// Starts the mount unless one runs, and returns it.
    ///
    /// The first call for an account decides whether the core may take it, so
    /// it must come before anything creates the legacy store's files. An
    /// account without legacy data is claimed durably; a claimed account is
    /// mounted again without a new discovery.
    @discardableResult
    func open() -> Task<AccountSession, Error> {
        start().task
    }

    /// Opens as `open` does and waits on the main thread at most `timeout`
    /// for the mount's first data, which then is the read model's when this
    /// returns `.loaded` (docs/phi-data-core.md, "The bounded wait"). A
    /// refused store returns at once. On a timeout the read model takes the
    /// data when it comes.
    @MainActor
    func openWithinDeadline(_ timeout: DispatchTimeInterval = DataCoreColdStart.deadline) -> DataCoreFirstWait {
        let started = DispatchTime.now()
        let outcome = start().mount.waitForFirstData(timeout)
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        AppLogInfo("[PhiDataCore] first data of account \(accountID) at bind: \(outcome) after \(elapsed) ms")
        return outcome
    }

    private func start() -> (task: Task<AccountSession, Error>, mount: DataCoreMountStart<DataCoreFirstData>) {
        lock.lock()
        defer { lock.unlock() }
        if let opening, let handoff {
            return (opening, .mounting(handoff))
        }
        if importTurn.runs {
            return (Task<AccountSession, Error> { throw Unavailable.legacyData }, .refused)
        }
        guard Self.holdLock.withLock({ Self.folderHold == .none }) else {
            opensAfterHold = true
            return (Task<AccountSession, Error> { throw Unavailable.held }, .refused)
        }
        // A removal of the account's directory that the core asked for and
        // the app recorded is finished before the account is mounted again:
        // after an interruption between the record and the removal the
        // deleted account's sealed store must not come back. Never while an
        // earlier mount of this process still closes.
        if removalMarker.isRecorded {
            guard closing == nil else {
                return (Task<AccountSession, Error> { throw Unavailable.directory("removal pending") }, .refused)
            }
            do {
                try removalMarker.finishRemoval()
                AppLogInfo("[PhiDataCore] account \(accountID): finished the recorded removal of its directory")
            } catch {
                AppLogError("[PhiDataCore] account \(accountID): the recorded removal failed: \(type(of: error))")
                return (Task<AccountSession, Error> { throw Unavailable.directory("removal failed") }, .refused)
            }
        }
        let owner = self.owner
        let request: Phi_Host_V1_OpenRequest
        let admissionStarted = DispatchTime.now()
        let attempt = storeProblem.begin()
        do {
            request = try admit(owner)
        } catch {
            AppLogError("[PhiDataCore] account \(accountID) does not use the core: \(error)")
            if let stable = error as? Unavailable, stable == .legacyData {
                startImport(owner: owner, attempt: attempt)
            } else {
                storeProblem.set(.refused, attempt: attempt)
            }
            return (Task<AccountSession, Error> { throw error }, .refused)
        }
        mountNumber += 1
        let number = mountNumber
        liveMount = number
        syncStatus.begin(mount: number)
        syncReport.begin(mount: number)
        let previousClose = closing
        let previousImport = importTask
        let accountID = accountID
        let handover = DataCoreMountHandoff<DataCoreFirstData> { [weak self] first in
            self?.install(first, mount: number)
        }
        // The main thread can wait for this task in `openWithinDeadline`, so
        // nothing in it waits for the main actor (`DataCoreColdStart`): the
        // previous close, the mount, the wiring and the first reads run here,
        // and the read model is built on the main actor from the result.
        let admitted = DispatchTime.now()
        let task = Task<AccountSession, Error>.detached { [self] in
            // The phases of a mount, logged once it has delivered its first
            // data: what the bounded wait at a launch is spent on.
            let taskStarted = DispatchTime.now()
            // The account lock is free only after the previous mount, and an
            // import that a close stopped, have ended.
            await previousClose?.value
            await previousImport?.value
            let previousClosed = DispatchTime.now()
            do {
                // The effect handler is in place before the session takes its
                // first event (ABI 1.36, `open(_:onEffect:)`): since ABI 1.34 the
                // mount asks for the native Profile list right after `Ready`.
                // The executors need the session, so the relay keeps an effect
                // that comes before they are attached and hands it to them; the
                // first ask is answered at once. Only the executors are built
                // in between, synchronously, with no wait and no hop to the
                // main actor (`DataCoreColdStart`).
                let relay = DataCoreEffectRelay()
                // Only after an import of a backup that the app ended before
                // its end does this do anything.
                try await DataCoreChromiumProfiles.restored.run()
                let session = try await AccountSession.open(request, onEffect: { relay.handle($0) })
                let opened = DispatchTime.now()
                // The app answers the requests to the sync service, the device
                // key, the invalidation stream, the native Profiles and the
                // windows of a Space, and passes the hints for Chromium on.
                // The setup (step A3) and the unlock and rounds of a paired
                // account's store (step A4) ask for the sync service and the
                // device key; every mount asks for its native Profile list,
                // and the app's own works for the Profile effects of a new
                // Profile and of the user's rename and the Space effects of a
                // deletion (docs/phi-data-core.md). The guest's store never
                // syncs: its endpoint has no token and asks the app for none,
                // and it has no device key.
                let profiles = DataCoreProfiles(record: DataCoreChromiumProfiles.record,
                                                bridge: DataCoreChromiumProfiles(accountID: accountID),
                                                store: session.mounted.store)
                let followCleanup: @Sendable (DataCoreCleanupStep) async -> Void = { [weak self] step in
                    await self?.followSharedDevice(step, mount: number)
                }
                let effects = DataCoreEffects(answers: session,
                                              endpoint: owner.endpoint { Self.endpoint(accountID: accountID) },
                                              transport: DataCoreURLSessionTransport(),
                                              deviceKeys: owner.deviceKeys {
                                                  DataCoreKeychainDeviceKeys(accountID: accountID)
                                              },
                                              streamTransport: DataCoreURLSessionStreams(),
                                              profiles: profiles,
                                              spaces: DataCoreSpaceEffects(
                                                  windows: DataCoreAppSpaceWindows(accountID: accountID)),
                                              cleanup: owner.syncs ? DataCoreCleanupEffects(
                                                  record: cleanupRecord,
                                                  artifacts: DataCoreBranchSyncArtifacts(keys: chromiumKeys),
                                                  keys: DataCoreKeychainDeviceKeys(accountID: accountID),
                                                  handover: session,
                                                  quiesce: { [weak self] in self?.quiesceSync() },
                                                  note: { AppLogInfo($0) }) : nil,
                                              deletion: owner.syncs ? DataCoreAccountDeletionEffects(
                                                  keys: DataCoreKeychainDeviceKeys(accountID: accountID),
                                                  marker: removalMarker,
                                                  note: { AppLogInfo($0) }) : nil,
                                              tally: effectTally,
                                              cleanupStep: owner.syncs ? followCleanup : nil,
                                              note: { AppLogInfo("[PhiDataCore] account \(accountID): \($0)") })
                relay.attach { effects.handle($0) }
                let syncStatus = syncStatus
                session.onSyncStatus { syncStatus.take($0, mount: number) }
                if let status = session.syncStatus { syncStatus.take(status, mount: number) }
                let syncReport = syncReport
                // The start and the end of every round, for the times of the log.
                let rounds = DataCoreRoundLog { AppLogInfo("[PhiDataCore] account \(accountID): \($0)") }
                session.onSyncReport {
                    rounds.take($0)
                    syncReport.take($0, mount: number)
                }
                if let report = session.syncReport {
                    rounds.take(report)
                    syncReport.take(report, mount: number)
                }
                // Step A6: what the app may hold changed; ask again.
                session.onChromiumKeysChanged { [weak self] in
                    Task { @MainActor in self?.refreshChromiumKeys() }
                }
                // A request to start sync over was made or ended, or the
                // stream connected anew (ABI 1.62; only where the mount
                // offers starting over): the pending request is read again.
                session.onStartOverNotice { [weak self] in
                    DispatchQueue.main.async { self?.startOverNotices.send() }
                    self?.checkStartOverRequests(.notice)
                }
                AppLogInfo("[PhiDataCore] mounted account \(accountID) at revision \(session.mounted.revision)")
                // A runtime that ends without the app's close (it was
                // poisoned by a panic, or its handle died) leaves a store
                // that is not mounted any more.
                session.onEnded { [weak self] end in
                    guard case .withoutClose(let report) = end else { return }
                    DispatchQueue.main.async {
                        self?.runtimeEnded(mount: number, attempt: attempt,
                                           report: report.map { "\($0)" } ?? "a dead handle")
                    }
                }
                session.onStreamClosed { effects.streamClosed($0) }
                let hints = DataCoreChromiumHintForwarder(accountID: accountID, sink: DataCoreAppChromiumHints())
                session.onChromiumInvalidation { hints.take($0) }
                let current = lock.withLock { () -> Bool in
                    guard mountNumber == number else { return false }
                    self.effects = effects
                    self.profileConversion = (session, profiles.listGate)
                    self.hints = hints
                    return true
                }
                if !current {
                    effects.closeStreams()
                    hints.finish()
                }
                // The subscription to the changes comes before the first
                // reads; the main thread builds the read model from them.
                let wired = DispatchTime.now()
                let first = await DataCoreFirstData.read(session)
                let firstRead = DispatchTime.now()
                handover.deliver(.success(first))
                storeProblem.set(nil, attempt: attempt)
                AppLogInfo("[PhiDataCore] mount phases of account \(accountID): "
                    + "admission \(DataCoreTiming.milliseconds(admissionStarted, admitted)) ms, "
                    + "task start \(DataCoreTiming.milliseconds(admitted, taskStarted)) ms, "
                    + "previous close \(DataCoreTiming.milliseconds(taskStarted, previousClosed)) ms, "
                    + "open \(DataCoreTiming.milliseconds(previousClosed, opened)) ms, "
                    + "wiring \(DataCoreTiming.milliseconds(opened, wired)) ms, "
                    + "first reads \(DataCoreTiming.milliseconds(wired, firstRead)) ms")
                if current {
                    Self.resumeOpenAdditions(session, accountID: accountID)
                }
                return session
            } catch {
                AppLogError("[PhiDataCore] mount of account \(accountID) failed: \(error)")
                storeProblem.set(.mountFailed, attempt: attempt)
                // A later `open` tries again.
                lock.withLock {
                    if mountNumber == number {
                        opening = nil
                        self.handoff = nil
                    }
                }
                handover.deliver(.failure(error))
                throw Unavailable.mount(String(describing: error))
            }
        }
        opening = task
        handoff = handover
        return (task, .mounting(handover))
    }

    /// Takes forward, after the mount's first data, the new Profiles that an
    /// earlier mount left open (`ProfileManager.addProfile`,
    /// docs/phi-data-core.md, "Profiles"). Nobody waits for them: a Profile
    /// that the core adds now shows in the native list, one that it does not
    /// stays out, and one that stays open is taken forward at the next mount.
    private static func resumeOpenAdditions(_ session: AccountSession, accountID: String) {
        Task.detached {
            let outcomes = await DataCoreProfileWriter(session: session).resumeOpenAdditions()
            guard !outcomes.isEmpty else { return }
            AppLogInfo("[PhiDataCore] open new Profiles of account \(accountID) taken forward: "
                + outcomes.map(\.logDescription).joined(separator: ", "))
            await MainActor.run { _ = ProfileManager.shared.refresh() }
        }
    }

    /// Makes a mount's first data its read model, once, on the main actor. A
    /// mount that closed meanwhile gets none.
    @MainActor
    private func install(_ first: DataCoreFirstData, mount number: Int) {
        let model = DataCoreReadModel(session: first.session)
        let current = lock.withLock { () -> Bool in
            guard liveMount == number else { return false }
            mountedReadModel = model
            return true
        }
        guard current else { return }
        model.start(first: first)
        readModels.send(model)
        // A store that never syncs (the guest's, the open-source build's) is
        // not paired, for the launch snapshot (C1).
        if !syncAllowed { DataCoreLaunchAnalytics.record(paired: false) }
        // Step A4: a paired store starts its sync; any other answers
        // `notEnrolled` and asks nothing.
        startSync(reason: "mount")
        // Step A7b: a cleanup that answered `pending` resumes at each mount.
        resumePendingCleanup()
        // "Use your account's data": a replace that the core has not answered
        // `REPLACED` for resumes at each mount (the removal of its native
        // Profiles goes on without the setup sheet).
        resumePendingReplace()
        // The tab archives of an imported legacy store go to the shell at
        // each mount until they are there, beside the mount.
        resumeArchiveCarryOver()
        // Step R5: the user's deletions of Profiles that are open resume at
        // each mount, also for the guest's store and the open-source build
        // (the deletion is local work).
        let deletions = profileDeletions
        let session = first.session
        Task { @MainActor in await deletions.resume(works: session) }
        // A guest's data that a sign-in from Guest Mode owes this account.
        DataCoreGuestSignIn.resumeOwed(accountID: accountID)
    }

    /// The user's deletions of Profiles of this account's store (step R5): the
    /// open ones and the app's record `core/profile-deletions.json`.
    @MainActor
    var profileDeletions: DataCoreProfileDeletions {
        if let made = madeProfileDeletions { return made }
        let accountID = accountID
        let made = DataCoreProfileDeletions(
            record: DataCoreProfileDeletionRecord(fileURL: accountDirectory
                .appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
                .appendingPathComponent(DataCoreProfileDeletionRecord.fileName)),
            note: { AppLogInfo("[PhiDataCore] account \(accountID): \($0)") })
        madeProfileDeletions = made
        return made
    }

    @MainActor private var madeProfileDeletions: DataCoreProfileDeletions?

    /// The host duties and the record of "use your account's data" for the
    /// setup flow of this account's mount.
    var replaceContext: DataCoreReplaceContext {
        DataCoreReplaceContext(host: DataCoreAppReplaceHost(accountID: accountID), record: replaceRecord)
    }

    /// The replace that the record keeps unfinished, sent again with the same
    /// operation and Profiles (docs/phi-data-core.md, "Use your account's
    /// data"). Never for a store that never syncs.
    func resumePendingReplace() {
        guard syncAllowed, (try? replaceRecord.read())?.replaced == false else { return }
        let record = replaceRecord
        let accountID = accountID
        Task.detached { [weak self] in
            guard let session = try? await self?.session() else { return }
            _ = await DataCoreReplaceWork.resume(works: session, record: record) {
                AppLogInfo("[PhiDataCore] account \(accountID): \($0)")
            }
        }
    }

    /// The read model of the current mount, or nil before it is mounted and
    /// after it closed.
    var readModel: DataCoreReadModel? {
        lock.withLock { mountedReadModel }
    }

    /// The mounted session. It throws `Unavailable` when the account has none.
    func session() async throws -> AccountSession {
        try await open().value
    }

    /// Gives an empty account its first rows (`DataCoreFirstRows`). It does
    /// nothing for a store that has a Profile or a Space.
    func ensureFirstRows(_ rows: DataCoreFirstRows) {
        lock.lock()
        guard !sendsFirstRows else {
            lock.unlock()
            return
        }
        sendsFirstRows = true
        lock.unlock()
        let accountID = accountID
        Task.detached { [self] in
            defer {
                lock.withLock { sendsFirstRows = false }
            }
            do {
                guard let outcome = try await rows.write(to: try await session()) else { return }
                switch outcome.kind {
                case .changed?:
                    AppLogInfo("[PhiDataCore] first rows of account \(accountID) written at revision \(outcome.revision)")
                    await DataCoreGuestSignIn.resumeOwed(accountID: accountID)
                case .rejected(let rejection)?:
                    AppLogWarn("[PhiDataCore] first rows of account \(accountID) rejected: \(rejection.code)")
                default:
                    AppLogWarn("[PhiDataCore] first rows of account \(accountID): unexpected answer")
                }
            } catch {
                AppLogError("[PhiDataCore] first rows of account \(accountID) not sent: \(error)")
            }
        }
    }

    /// The runtime of mount `number` ended without the app's close: the
    /// mount is closed, which releases its handle and ends its read model,
    /// and the Sync pane is told. The first time in a run the account is
    /// mounted again at once; a mount that ends this way again stays closed
    /// until someone asks (the pane's "Try Again", or any caller of `open`),
    /// so that a store that poisons every runtime does not mount in a loop.
    /// A mount that is no longer the live one changes nothing. Main thread.
    private func runtimeEnded(mount number: Int, attempt: Int, report: String) {
        let again = lock.withLock { () -> Bool? in
            guard liveMount == number else { return nil }
            defer { remountedAfterEnd = true }
            return !remountedAfterEnd
        }
        guard let again else { return }
        AppLogError("[PhiDataCore] the runtime of account \(accountID) ended without a close (\(report)); "
            + (again ? "mounting again" : "left closed"))
        close()
        storeProblem.set(.runtimeEnded, attempt: attempt)
        if again { open() }
    }

    /// The store problem changed: an alert that tells another problem closes
    /// (`DataCoreStoreAlertChange`), and a problem is told a moment later.
    @MainActor
    private func storeProblemChanged(_ problem: DataCoreStoreProblem?) {
        if let shown = storeSheet,
           case .close(let tellNext) = DataCoreStoreAlertChange.of(shown: shown.problem, current: problem) {
            storeSheet = nil
            if tellNext { lock.withLock { storeAlertShown = false } }
            AppLogInfo("[PhiDataCore] account \(accountID): the window's alert about the store closes "
                + "(\(shown.problem) -> \(problem.map { "\($0)" } ?? "in use"))")
            shown.window.endSheet(shown.alert.window, returnCode: .abort)
        }
        guard let problem else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Not while an import runs, and not for a store that is
                // already open again.
                if problem != .importing, self.storeProblem.problem == problem {
                    self.sharedDevice?.storeCannotBeUsed()
                }
                self.presentStoreProblem(problem, tries: 5)
            }
        }
    }

    /// Tells the user, on the browser's window, that the account's data is
    /// not in use, once in a run: the window shows no Space, Pin or bookmark
    /// then, and nothing else says why. "Try Again" opens the store again and
    /// lets a new failure be told. Without a window yet it waits and tries
    /// again a few times; it never blocks the launch with a modal alert.
    @MainActor
    private func presentStoreProblem(_ problem: DataCoreStoreProblem, tries: Int) {
        guard storeProblem.problem == problem else { return }
        guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            guard tries > 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated { self?.presentStoreProblem(problem, tries: tries - 1) }
            }
            return
        }
        let first = lock.withLock { () -> Bool in
            defer { storeAlertShown = true }
            return !storeAlertShown
        }
        guard first else { return }
        AppLogInfo("[PhiDataCore] account \(accountID): the window says that the store is not in use (\(problem))")
        let alert = NSAlert()
        alert.messageText = problem.message
        alert.informativeText = NSLocalizedString(
            "sync.core.store.alert.detail",
            value: "Your Spaces, pinned tabs and bookmarks aren’t shown until it can be opened. Nothing was deleted.",
            comment: "Alert on the browser window - the account's local data is not in use")
        alert.addButton(withTitle: NSLocalizedString("sync.core.store.retry", value: "Try Again",
                                                     comment: "Sync settings - opens the account's local data again"))
        alert.addButton(withTitle: NSLocalizedString("sync.core.store.alert.later", value: "Not Now",
                                                     comment: "Alert on the browser window - leaves the store as it is"))
        storeSheet = (alert, window, problem)
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            guard let self else { return }
            if self.storeSheet?.alert === alert { self.storeSheet = nil }
            // `.abort`: the alert closed by itself (`storeProblemChanged`).
            // "Try Again" while the import runs or after the store opened
            // starts nothing new: `start` refuses while an import runs, or
            // returns the mount that runs.
            guard response == .alertFirstButtonReturn else { return }
            self.lock.withLock { self.storeAlertShown = false }
            self.open()
        }
    }

    /// Closes the mount. Accepted work still runs. A later `open` mounts again.
    @discardableResult
    func close() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        // A superseded bind stops the import at its next step; its session
        // closes and the journal resumes at the next bind.
        importTask?.cancel()
        importTurn.stop()
        let mount = opening
        opening = nil
        opensAfterHold = false
        handoff = nil
        liveMount = nil
        let mountEffects = effects
        effects = nil
        profileConversion = nil
        let mountHints = hints
        hints = nil
        // The read model publishes nothing of a mount that closes. Its end
        // needs no main actor, so a close never holds a waiting bind
        // (`DataCoreColdStart`).
        mountedReadModel?.end()
        mountedReadModel = nil
        readModels.send(nil)
        syncStatus.end()
        syncReport.end()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.madeSharedDevice?.mountEnded() }
        }
        heldInput.set(nil)
        // Step A6: no passphrase outlives its mount.
        chromiumKeys.dropAll()
        let previousClose = closing
        let accountID = accountID
        let task = Task<Void, Never>.detached { [self] in
            await previousClose?.value
            // No further hint goes to Chromium.
            mountHints?.finish()
            guard let mount, let session = try? await mount.value else { return }
            // The stream's connection ends before the session.
            mountEffects?.closeStreams()
            var clean = false
            do {
                let report = try await session.close()
                clean = report == .clean
                AppLogInfo("[PhiDataCore] closed account \(accountID): \(report)")
            } catch {
                AppLogError("[PhiDataCore] close of account \(accountID) failed: \(error)")
            }
            lock.withLock { closedClean = clean }
        }
        closing = task
        return task
    }

    /// Closes the mount and waits until it and a running import have let go of
    /// the store.
    func closeAndWait() async {
        await close().value
        await lock.withLock({ importTask })?.value
    }

    /// Closes the mount as `closeAndWait` does, once the writes that the app
    /// made are in the store. When none ended for `stall` and some are still
    /// pending, it answers false and leaves the mount open: a close would
    /// refuse them.
    @MainActor
    func closeAfterWrites(stall: Duration) async -> Bool {
        if let model = readModel {
            guard await DataCoreWriteQuiet.wait(stall: stall, pending: {
                model.writesUnderWay + bookmarkStore.pendingWrites + pinStore.pendingWrites
            }) else { return false }
        }
        // On the main actor, where the app writes: nothing comes between.
        _ = close()
        await closeAndWait()
        return true
    }

    /// Closes the mount of `accountID`, when this process has one, as
    /// `closeAndWait` does.
    static func closeAndWait(accountID: String) async {
        await registryLock.withLock({ registry[accountID] })?.closeAndWait()
    }

    /// Lets go of the closed core of a guest whose directory is gone, so that
    /// the next guest gets one that holds nothing of it.
    static func forgetGuest() {
        registryLock.withLock { registry[DataCoreMountOwner.guestStorageID] = nil }
    }

    /// The termination's close (docs/phi-data-core.md, "Closing at
    /// termination"): every mount, of every account and of the guest, starts
    /// its close on the calling thread (the main thread in
    /// `applicationWillTerminate`), and the caller waits at most `timeout`, the
    /// bound of the clear-data path, for the closes to end. Whether they ended.
    static func closeAllAtTermination(within timeout: Duration) -> Bool {
        let cores = registryLock.withLock { Array(registry.values) }
        let closes = cores.map { $0.close() }
        return DataCoreBlockingWait.wait(within: timeout) {
            for close in closes { await close.value }
        }
    }

    /// Closes the mount of every account and waits at most `timeout` for the
    /// closes. Returns whether they ended in time; a close that did not goes
    /// on in the background. Called before the app moves its data directory
    /// aside (`AccountDeletionLocalDataRemoval.removeAll`). With `imports` it
    /// waits as well for an import that a close stopped to reach its end.
    static func closeAll(within timeout: Duration, imports: Bool = false) async -> Bool {
        let cores = registryLock.withLock { Array(registry.values) }
        var closes = cores.map { $0.close() }
        if imports { closes += cores.compactMap { core in core.lock.withLock { core.importTask } } }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for close in closes {
                    await close.value
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Whether a mount or an import of this process has work on the data
    /// folder that a copy or a replacement must not cut (`DataCoreFolderRest`):
    /// an import that runs, an open setup sheet, or a setup that is under way
    /// in a mounted store. It throws when a mounted store does not say how its
    /// setup stands.
    static func workOnFolder() async throws -> DataCoreFolderRest.Busy? {
        for core in registryLock.withLock({ Array(registry.values) }) {
            let (importing, mount) = core.lock.withLock { (core.importTurn.runs, core.opening) }
            if importing { return .importing }
            if await core.setupOnScreen { return .settingUp }
            // A store that does not open has no setup that runs.
            guard core.syncAllowed, let session = try? await mount?.value else { continue }
            if let busy = try await DataCoreFolderRest.settingUp(inspect: { try await session.inspectSetup() }) { return busy }
        }
        return nil
    }

    /// The accounts of the data folder that this Mac has a sync key of, for a
    /// backup's manifest.
    static func syncDevices(in dataRoot: URL) -> [DataCoreBackupManifest.SyncDevice] {
        DataCoreBackupManifest.syncDevices(in: dataRoot) { DataCoreOwnDevice(DataCoreKeychainDeviceKeys(accountID: $0)) }
    }

    /// This Mac's own key of the account `accountID`, and whether its mounted
    /// store syncs.
    static func syncHere(_ accountID: String) async -> DataCoreRestoreDevices.Here {
        let mount = registryLock.withLock { registry[accountID] }.flatMap { core in core.lock.withLock { core.opening } }
        let setup = try? await mount?.value.inspectSetup()
        return .init(own: DataCoreOwnDevice(DataCoreKeychainDeviceKeys(accountID: accountID)),
                     syncs: setup?.stage == .paired)
    }

    /// Closes every mount and lets none open again until `releaseHold`, for a
    /// copy or a replacement of the data folder. Whether every mount, and
    /// every import that a close stopped, ended within `timeout` with a clean
    /// close, so that nothing holds a store's files; the hold stands either
    /// way.
    static func closeAndHoldAll(within timeout: Duration) async -> Bool {
        holdLock.withLock { folderHold = .held }
        let cores = registryLock.withLock { Array(registry.values) }
        let open = cores.filter { core in core.lock.withLock { core.opening != nil } }
        let ended = await closeAll(within: timeout, imports: true)
        for core in open { core.lock.withLock { core.opensAfterHold = true } }
        guard ended else { return false }
        return cores.allSatisfy { core in core.lock.withLock { core.closedClean } }
    }

    /// Ends the hold and opens the accounts that were open before it.
    static func releaseHold() {
        holdLock.withLock { folderHold = .none }
        for core in registryLock.withLock({ Array(registry.values) })
        where core.lock.withLock({ core.opensAfterHold }) {
            core.lock.withLock { core.opensAfterHold = false }
            core.open()
        }
    }

    /// The held data folder is replaced next: the hold stays for the rest of
    /// the process, which only quits. `releaseHold` takes it back when the
    /// replacement failed.
    static func retireFolder() { holdLock.withLock { folderHold = .replaced } }

    /// The sync host and the bearer token of this account. The token is the
    /// signed-in account's only while that account is this one
    /// (`DataCoreSyncBackend.boundToken`, the legacy key client's rule): a request of
    /// a mount whose account is no longer signed in gets no token and is not
    /// sent.
    private static func endpoint(accountID: String) -> DataCoreEndpoint {
        DataCoreEndpoint(baseURL: DataCoreSyncBackend.baseURL, token: {
            await MainActor.run {
                DataCoreSyncBackend.boundToken(stackAccountId: accountID,
                                        currentAccountId: AccountController.shared.account?.userID,
                                        token: AuthManager.shared.getAccessTokenSyncly())
            }
        })
    }

    /// Takes the account's legacy-format shell and resumes the carry-over of
    /// the imported tab archives into it (`Account.localStorage`).
    func attachLegacyShell(_ store: LocalStore) {
        lock.withLock { legacyShell = store }
        resumeArchiveCarryOver()
    }

    /// Carries the tab archives of the account's imported legacy store into
    /// its shell, off the main thread, unless a carry-over runs or the shell
    /// does not exist yet (docs/phi-data-core.md, "The tab archives after an
    /// import"). It only acts once the claim names an import and stops for
    /// good once the shell holds its completion mark; the mount never waits
    /// for it, and a failure is tried again at the next attach or mount.
    func resumeArchiveCarryOver() {
        let store: LocalStore? = lock.withLock {
            guard !carryingArchives, let shell = legacyShell else { return nil }
            carryingArchives = true
            return shell
        }
        guard let store else { return }
        let directory = accountDirectory
        let accountID = accountID
        let writer = store.legacyArchiveCarryOverWriter
        Task.detached(priority: .utility) { [weak self] in
            let outcome = await DataCoreArchiveCarryOver.run(
                accountDirectory: directory, writer: writer,
                note: { AppLogInfo("[PhiDataCore] account \(accountID): \($0)") })
            if case .failed = outcome {
                AppLogError("[PhiDataCore] account \(accountID): the tab archives were not carried yet")
            }
            guard let self else { return }
            self.lock.withLock { self.carryingArchives = false }
        }
    }

    /// Runs the import of the account's legacy data off the main thread
    /// (`DataCoreMigrationDriver`); caller holds `lock`. An activation mounts;
    /// any other outcome keeps the account unavailable with the outcome's
    /// problem and the legacy files untouched, until someone opens it again
    /// ("Try Again", the next bind), which runs the import again. Each attempt
    /// is reported once (`DataCoreImportReport`).
    private func startImport(owner: DataCoreMountOwner, attempt: Int) {
        guard let number = importTurn.begin() else { return }
        storeProblem.set(.importing, attempt: attempt)
        let directory = accountDirectory
        let build = DataCoreMigrationDriver.buildIdentity
        let isGuest = owner == .guest
        let previousImport = importTask
        let previousClose = closing
        importTask = Task.detached(priority: .utility) { [weak self] in
            // The account lock is free only after they have ended.
            await previousClose?.value
            await previousImport?.value
            let outcome = DataCoreMigrationDriver(
                accountDirectory: directory, backend: owner.backend, storageID: owner.storageID,
                appBuild: build, note: { AppLogInfo($0) },
                onReport: { report in
                    PostHogSDK.shared.capture(
                        DataCoreImportReport.eventName,
                        properties: report.properties(isGuest: isGuest, core: try? CoreClient.info()))
                }).run()
            // An import that a close stopped changes nothing of the account.
            guard let self, self.lock.withLock({ self.importTurn.end(number) }) else { return }
            if outcome == .activated {
                self.open()
            } else if let problem = outcome.problem {
                self.storeProblem.set(problem, attempt: attempt)
            }
        }
    }

    /// Decides whether the core may mount this account's or the guest's
    /// store and builds the request (`DataCoreAdmission`).
    private func admit(_ owner: DataCoreMountOwner) throws -> Phi_Host_V1_OpenRequest {
        guard DataCoreAdmission.admits(owner,
                                       buildSupportsAuthentication: PhiBuildCapabilities.supportsAuthentication) else {
            throw Unavailable.mount("a build without sign-in mounts only the guest's store")
        }
        do {
            return try DataCoreAdmission.request(owner: owner, accountDirectory: accountDirectory,
                                                 startOverRequests: DataCoreSyncBackend.offersStartOver)
        } catch DataCoreAdmission.Refusal.legacyData {
            throw Unavailable.legacyData
        } catch DataCoreAdmission.Refusal.directory(let reason) {
            throw Unavailable.directory(reason)
        }
    }
}

extension AccountDataCore: DataCoreDevicePaneSource, DataCoreStartOverSource {}

/// The device key of an account in the Keychain (`DeviceKeyStore`), with the
/// replacement of ABI 1.43: the candidate and the replaced key are items of
/// the same service, class and access as the active one, under the account
/// `device-x25519-v1:<account>:candidate:<reference>` and
/// `…:old:<reference>`. No key bytes leave this type except into the
/// Keychain and the core's secret calls.
struct DataCoreKeychainDeviceKeys: DataCoreDeviceKeyStore {
    let accountID: String
    private static let service = "com.phibrowser.sync.device-key"

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        let store = DeviceKeyStore(accountId: accountID)
        return create ? try store.loadOrCreatePrivateKey() : try store.loadPrivateKey()
    }

    private var active: String { "device-x25519-v1:\(accountID)" }
    private func candidateItem(_ reference: String) -> String { "\(active):candidate:\(reference)" }
    private func oldItem(_ reference: String) -> String { "\(active):old:\(reference)" }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: false]
    }

    private func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw DeviceKeyStoreError.keychainFailure(status) }
        return data
    }

    private func write(_ account: String, _ raw: Data) throws {
        var attributes = query(account)
        attributes[kSecValueData as String] = raw
        attributes[kSecAttrAccessible as String] = DeviceKeyStore.accessibility
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw DeviceKeyStoreError.keychainFailure(status) }
    }

    private func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DeviceKeyStoreError.keychainFailure(status)
        }
    }

    /// Whether an item exists, without reading its data.
    private func exists(_ account: String) throws -> Bool {
        var query = query(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw DeviceKeyStoreError.keychainFailure(status) }
        return true
    }

    func accountItems(references: [String]) throws -> (accountItemAbsent: Bool, absentReferences: [String]) {
        (try !exists(active), try references.filter { try !exists(candidateItem($0)) })
    }

    func removeAccountItems(references: [String]) throws {
        try delete(active)
        for reference in references { try delete(candidateItem(reference)) }
    }

    func candidate(reference: String) throws -> Curve25519.KeyAgreement.PrivateKey? {
        try read(candidateItem(reference)).map { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
    }

    func stage(reference: String, raw: Data) throws {
        guard try read(candidateItem(reference)) == nil else { return }
        try write(candidateItem(reference), raw)
    }

    func activate(reference: String) throws {
        guard var candidate = try read(candidateItem(reference)) else { throw DeviceKeyStoreError.keychainFailure(errSecItemNotFound) }
        defer { candidate.resetBytes(in: 0..<candidate.count) }
        if var current = try read(active) {
            defer { current.resetBytes(in: 0..<current.count) }
            if current == candidate { return }
            if try read(oldItem(reference)) == nil { try write(oldItem(reference), current) }
        }
        try delete(active)
        try write(active, candidate)
    }

    func hasOld(reference: String) throws -> Bool {
        try read(oldItem(reference)) != nil
    }

    func retire(reference: String) throws {
        try delete(oldItem(reference))
    }

    @discardableResult
    func removeRotationItems() throws -> Int {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.service,
                                    kSecUseDataProtectionKeychain as String: true,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        query[kSecAttrSynchronizable as String] = false
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess, let items = out as? [[String: Any]] else {
            throw DeviceKeyStoreError.keychainFailure(status)
        }
        let rotation = items.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix("\(active):candidate:") || $0.hasPrefix("\(active):old:") }
        for account in rotation { try delete(account) }
        return rotation.count
    }
}

extension SharedDeviceFailureLog {
    /// One per process, so each kind of failure is logged once per launch.
    static let app = SharedDeviceFailureLog(sink: { AppLogWarn($0) })
}

extension Account {
    /// The data core of this account. See `AccountDataCore`.
    var dataCore: AccountDataCore {
        AccountDataCore.shared(for: self)
    }
}

extension LocalStore {
    /// The bookmark facade of this store's account: the core's adapter of the
    /// account (`AccountDataCore.bookmarkStore`), the guest's as an account's,
    /// in every build. Nothing reachable reads or writes a legacy bookmark row.
    var bookmarkStore: BookmarkStore {
        account.dataCore.bookmarkStore
    }

    /// The Pin facade of this store's account: the core's adapter of the
    /// account (`AccountDataCore.pinStore`), the guest's as an account's, in
    /// every build. Nothing reachable reads or writes a legacy Pin row.
    var pinStore: PinStore {
        account.dataCore.pinStore
    }
}
