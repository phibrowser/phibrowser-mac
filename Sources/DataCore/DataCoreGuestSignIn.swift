// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation
import PhiDataCore
import PostHog

/// The app's side of the move of a guest's data into the account
/// (`DataCoreGuestTransfer`; docs/phi-data-core.md, "The guest's data at a
/// sign-in"): it mounts the account's store before the account is published,
/// moves the guest's screenshots, and goes on later with what a sign-in could
/// not do. No failure here holds a sign-in back.
@MainActor
enum DataCoreGuestSignIn {
    /// The work that uses the guest's store; the next one waits for it.
    private static var running: Task<Void, Never>?
    /// The works of a sign-in or of Guest Mode's entry that run.
    private static var steps = 0
    /// Whether any of this works on the data folder now, so that no copy of
    /// it is made and it is not replaced (`PhiUserDataFolder`). Between the
    /// steps the record says it.
    static var isWorking: Bool { running != nil || steps > 0 }

    /// Runs a step while no backup or import holds the data folder: it would
    /// mount a store in a folder that is being copied, or write its record
    /// into the folder that an import put in place. After an import the
    /// process only quits.
    private static func step<T>(_ work: () async -> T) async -> T {
        while AccountDataCore.folderIsHeld { try? await Task.sleep(for: .milliseconds(100)) }
        steps += 1
        defer { steps -= 1 }
        return await work()
    }

    /// Whether the guest's legacy-format shell was closed for the removal of
    /// its directory.
    private static var guestIsClosed = false
    /// Why the guest's data stays with the guest, until the user is told.
    private static var kept: DataCoreGuestKept?
    /// Whether the last `move` answered where the rows are, so that the
    /// windows follow them and the core may discard the mappings.
    private static var mappingsAreKnown = false

    private static var guestDirectory: URL { AccountController.defaultAccount.dataCore.accountDirectory }
    private static var dataDirectory: URL {
        guestDirectory.deletingLastPathComponent().deletingLastPathComponent()
    }
    private static var records: DataCoreGuestTransferRecords {
        DataCoreGuestTransferRecords(dataDirectory: dataDirectory)
    }
    private static var journals: DataCoreLegacyGuestJournals {
        DataCoreLegacyGuestJournals(dataDirectory: dataDirectory)
    }

    /// Whether an unfinished guest import of an earlier version lets Guest
    /// Mode open the guest's directory.
    static func guestAccess() throws -> DataCoreLegacyGuestJournals.GuestAccess {
        try journals.guestAccess(guestDirectory: guestDirectory)
    }

    /// Whether a bind may open the guest's store. The first bind of a launch
    /// comes before the launch looked at an interrupted sign-in
    /// (`LoginController.prepareGuestMigrationRecoveryBeforeChromiumLaunch`),
    /// and the store may not change before that is settled.
    static var guestMayOpen: Bool {
        guard !launchDecided, PhiBuildCapabilities.supportsAuthentication else { return true }
        if records.holdsGuest { return false }
        guard let access = try? guestAccess() else { return false }
        if case .requiresTargetRecovery = access { return false }
        return true
    }
    /// Set once the launch decided about an interrupted sign-in; the browser
    /// access state holds the guest from then on.
    static var launchDecided = false

    /// Guest Mode begins again: the transfer that has to be settled first
    /// (`settleBeforeGuest`), if any.
    static func guestReturns() -> DataCoreGuestTransferRecord? {
        records.guestReturns()
    }

    // MARK: - The sign-in

    /// Moves the guest's data into the store of `account`, which is not
    /// published yet, and answers where the rows are now. The guest's mount
    /// is closed when this returns, and the account's as well: the bind that
    /// follows opens it with the data in it. What could not move is owed
    /// (`resumeOwed`).
    ///
    /// Nil when the guest's last writes do not end: a close would lose them.
    /// Nothing changed then and the guest is still open, so the sign-in is
    /// given up.
    static func move(to account: Account) async -> DataCoreGuestMappings? {
        await step { await moveNow(to: account) }
    }

    private static func moveNow(to account: Account) async -> DataCoreGuestMappings? {
        mappingsAreKnown = false
        await running?.value
        guard await AccountController.defaultAccount.dataCore.closeAfterWrites(stall: writeStall) else {
            AppLogError("[GuestTransfer] the guest's last writes did not end")
            return nil
        }
        await AccountDataCore.closeAndWait(accountID: account.userID)
        do {
            try records.remember(accountID: account.userID)
        } catch {
            return take(.later(error.guestTransferReason))
        }
        let session: AccountSession
        do {
            session = try await mount(accountID: account.userID, directory: account.dataCore.accountDirectory)
        } catch {
            return take(.later(error.guestTransferReason))
        }
        let step = await move(into: session, of: account)
        _ = try? await session.close()
        return take(step)
    }

    private static func move(into session: AccountSession, of account: Account) async -> DataCoreGuestTransfer.Step {
        do {
            // The first rows need the device's Profiles and settings, not the
            // bound account.
            if let rows = SpaceManager.dataCoreFirstRows(owner: LocalStore.defaultProfileId) {
                _ = try await rows.write(to: session)
            }
        } catch {
            return .later(error.guestTransferReason)
        }
        return await transfer(to: account).move(into: session, folderTitle: folderTitle)
    }

    /// How long a sign-in waits for the guest's writes while none ends.
    private static let writeStall: Duration = .seconds(10)

    /// Whether the transfer into `account` goes on after the sign-in, so that
    /// the windows keep what they need to follow it.
    static func stillOwes(_ account: Account) -> Bool {
        guard !mappingsAreKnown, let record = records.read() else { return false }
        return record.accountID == account.userID && record.phase != .reopened
    }

    /// Ends the transfer of a sign-in, once the account is bound and every
    /// window follows it. Without the mappings the windows follow nothing yet:
    /// the transfer goes on in `resumeOwed`.
    static func finish(for account: Account) async {
        await step { await finishNow(for: account) }
    }

    private static func finishNow(for account: Account) async {
        guard mappingsAreKnown, records.read()?.phase == .sent,
              let session = try? await account.dataCore.session() else { return }
        mappingsAreKnown = false
        await end(transfer(to: account), in: session)
    }

    /// Goes on with what is owed to the signed-in account, when its store is
    /// mounted with its first rows: after a sign-in that could not move the
    /// data, and after a quit.
    static func resumeOwed(accountID: String) {
        guard running == nil, ApplicationState.shared.isAuthenticated,
              !LoginController.shared.isCompletingAccountTransition,
              let account = AccountController.shared.account, account.userID == accountID,
              account.dataCore.readModel != nil,
              records.read()?.accountID == accountID || (try? journals.read())??.targetUserID == accountID
        else { return }
        running = Task { @MainActor in
            defer { running = nil }
            await AccountDataCore.closeAndWait(accountID: DataCoreMountOwner.guestStorageID)
            guard let session = try? await account.dataCore.session(),
                  let strip = try? await session.refresh(.spaces), !strip.spaces.spaces.isEmpty else { return }
            let work = transfer(to: account)
            let step = await work.move(into: session, folderTitle: folderTitle)
            let mappings = take(step)
            // The windows of an account that is no longer shown follow nothing.
            guard AccountController.shared.account === account else { return }
            let windows = BrowserWindowControllersManager.shared
            switch step {
            case .moved:
                // A rebuilt window checks its bindings against the lists, so
                // these show the moved rows first; and a window that is still
                // being restored would miss the mappings.
                await account.dataCore.readModel?.reloadLoaded()
                await account.dataCore.bookmarkStore.caughtUp()
                await account.dataCore.pinStore.caughtUp()
                for _ in 0..<120 where SpaceManager.shared.isSessionRestoreInFlight {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard AccountController.shared.account === account else { return }
                windows.settleGuestReferences(in: account, mappings: mappings)
                await end(work, in: session)
            case .later:
                windows.showGuestWindows(in: account)
            case .nothingOwed, .kept:
                windows.settleGuestReferences(in: account, mappings: nil)
            }
            tellIfKept()
        }
    }

    /// Settles a transfer that began before Guest Mode opens the guest's
    /// store again. The account is not signed in, so its store is mounted for
    /// this alone. Answers whether Guest Mode may open.
    static func settleBeforeGuest() async -> Bool {
        await step { await settleBeforeGuestNow() }
    }

    private static func settleBeforeGuestNow() async -> Bool {
        await running?.value
        guard let record = records.guestReturns() else { return true }
        await AccountDataCore.closeAndWait(accountID: DataCoreMountOwner.guestStorageID)
        await AccountDataCore.closeAndWait(accountID: record.accountID)
        let directory = guestDirectory.deletingLastPathComponent()
            .appendingPathComponent(record.accountID, isDirectory: true)
        // Without it the account's data was deleted from this device: nothing
        // is mounted or moved there. A guest that the core retired is removed
        // all the same, because its store never opens again.
        let isHere = FileManager.default.fileExists(atPath: directory.path)
        let session = isHere ? try? await mount(accountID: record.accountID, directory: directory) : nil
        let mayOpen = await transfer(accountID: record.accountID, moveFiles: {
            guard isHere else { return }
            try ScreenshotMediaStore.moveItems(from: media(in: $0), to: media(in: directory))
        }).settleBeforeGuest(account: session)
        _ = try? await session?.close()
        renewGuest()
        return mayOpen
    }

    // MARK: - The parts

    private static func take(_ step: DataCoreGuestTransfer.Step) -> DataCoreGuestMappings {
        switch step {
        case .nothingOwed:
            AppLogInfo("[GuestTransfer] nothing to move")
        case .moved(let mappings):
            AppLogInfo("[GuestTransfer] in the account: \(mappings.spaceIDs.count) Spaces, "
                + "\(mappings.bookmarkIDs.count) bookmarks, \(mappings.pins.count) Pins to rebind")
            mappingsAreKnown = true
            return mappings
        case .later(let reason):
            AppLogWarn("[GuestTransfer] the guest's data is not moved yet: \(reason)")
        case .kept(let reason):
            AppLogError("[GuestTransfer] the guest's data stays with the guest: \(reason)")
            kept = reason
        }
        renewGuest()
        return .empty
    }

    private static func end(_ work: DataCoreGuestTransfer, in session: AccountSession) async {
        switch await work.finish(in: session) {
        case .retired: AppLogInfo("[GuestTransfer] the guest's directory is deleted")
        case .nothingMoved: break
        case .later(let reason): AppLogWarn("[GuestTransfer] not finished yet: \(reason)")
        case .kept(let reason):
            AppLogError("[GuestTransfer] what the guest holds stays with it: \(reason)")
            kept = reason
        }
        renewGuest()
    }

    private static func transfer(to account: Account) -> DataCoreGuestTransfer {
        transfer(accountID: account.userID, moveFiles: {
            try ScreenshotMediaStore.takeItems(from: media(in: $0), for: account)
        })
    }

    private static func transfer(accountID: String,
                                 moveFiles: @escaping @MainActor (URL) throws -> Void) -> DataCoreGuestTransfer {
        DataCoreGuestTransfer(
            accountID: accountID, guestDirectory: guestDirectory, records: records, journals: journals,
            owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId),
            closeGuest: { @MainActor in
                await AccountDataCore.closeAndWait(accountID: DataCoreMountOwner.guestStorageID)
                guestIsClosed = true
                try await AccountController.defaultAccount.localStorage.closeForAccountDirectoryRemoval()
            },
            moveFiles: moveFiles,
            onImportReport: { report in
                PostHogSDK.shared.capture(DataCoreImportReport.eventName,
                                          properties: report.properties(isGuest: true, core: try? CoreClient.info()))
            },
            note: { AppLogInfo($0) })
    }

    /// The screenshots of the user in `directory` (`ScreenshotMediaStore`).
    nonisolated private static func media(in directory: URL) -> URL {
        directory.appendingPathComponent("Media", isDirectory: true)
    }

    /// The objects of a guest whose legacy-format shell was closed are of no
    /// further use: the next guest gets new ones.
    private static func renewGuest() {
        guard guestIsClosed else { return }
        guestIsClosed = false
        AccountController.defaultAccount = Account.defaultAccount
        AccountDataCore.forgetGuest()
    }

    /// Mounts an account's store for this work alone. It never syncs: nothing
    /// asks the core for a round, and only the effects about this device's
    /// Profiles are answered.
    private static func mount(accountID: String, directory: URL) async throws -> AccountSession {
        guard !DataCoreAccountRemovalMarker(accountDirectory: directory).isRecorded else {
            throw AccountDataCore.Unavailable.directory("removal pending")
        }
        let owner = DataCoreMountOwner(accountID: accountID, accountBackend: DataCoreSyncBackend.identity)
        let request = try DataCoreAdmission.request(owner: owner, accountDirectory: directory,
                                                    startOverRequests: DataCoreSyncBackend.offersStartOver)
        // As before every mount (`DataCoreRestoredProfiles`).
        try await DataCoreChromiumProfiles.restored.run()
        let relay = DataCoreEffectRelay()
        let session = try await AccountSession.open(request, onEffect: { relay.handle($0) })
        let guest = DataCoreMountOwner.guest
        let effects = DataCoreEffects(
            answers: session, endpoint: guest.endpoint { preconditionFailure("the guest has its own") },
            transport: DataCoreURLSessionTransport(), deviceKeys: DataCoreNoDeviceKey(),
            streamTransport: DataCoreURLSessionStreams(),
            profiles: DataCoreProfiles(record: DataCoreChromiumProfiles.record,
                                       bridge: DataCoreChromiumProfiles(accountID: accountID),
                                       store: session.mounted.store),
            note: { AppLogInfo("[GuestTransfer] \($0)") })
        relay.attach { [weak session] effect in
            switch effect.kind {
            case .http?, .readDeviceKey?, .createDeviceKey?:
                // Not "no key": this mount did not look.
                try? session?.completeEffect(effect.declined())
            default:
                effects.handle(effect)
            }
        }
        return session
    }

    private static var folderTitle: String {
        NSLocalizedString("localData.bookmarks.importedFromGuestFolderTitle",
                          value: "Imported from Guest",
                          comment: "Bookmark folder - Container created when Guest bookmarks are moved into a signed-in account")
    }

    // MARK: - What the user is told

    /// Tells the user, once, that data stayed in Guest Mode.
    static func tellIfKept() {
        guard kept != nil else { return }
        kept = nil
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "oobe.guestTransfer.kept.title",
            value: "Your Guest data wasn’t moved",
            comment: "Guest transfer - Alert title after a sign-in from Guest Mode whose Guest data could not be moved into the account")
        alert.informativeText = NSLocalizedString(
            "oobe.guestTransfer.kept.message",
            value: "Phi couldn’t move all of your Guest data into this account. What wasn’t moved is still on this Mac, and you can see it in Guest Mode.",
            comment: "Guest transfer - Alert message after a sign-in from Guest Mode whose Guest data could not be moved into the account; the data stays available in Guest Mode")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString(
            "oobe.guestTransfer.kept.dismissButton",
            value: "OK",
            comment: "Guest transfer - Button that dismisses the alert about Guest data that was not moved"))
        alert.runModal()
    }
}
