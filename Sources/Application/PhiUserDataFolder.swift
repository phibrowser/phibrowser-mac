// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation
import PhiDataCore

/// Why a backup or an import of the data folder did not run. Nothing changed.
enum PhiUserDataFolderFailure: LocalizedError {
    case busy(DataCoreFolderRest.Busy)
    case notClosed
    case archive(DataCoreBackupArchive.Refusal)
    case profiles([DataCoreRestoreProfiles.Mismatch])
    case devices(DataCoreRestoreDevices.Refusal)

    var errorDescription: String? {
        switch self {
        case .busy(.importing):
            NSLocalizedString("app.userData.busy.importingMessage",
                value: "Phi is still importing data. Try again when the import has finished.",
                comment: "User data export and import - Error when an import of browser data, or of the data of an earlier Phi version, is still running")
        case .busy(.settingUp):
            NSLocalizedString("app.userData.busy.settingUpSyncMessage",
                value: "Sync is being set up on this Mac. Finish or cancel the setup in Settings, then try again.",
                comment: "User data export and import - Error while the sync setup of this Mac is under way")
        case .busy(.unfinished):
            NSLocalizedString("app.userData.busy.unfinishedChangeMessage",
                value: "Phi hasn’t finished an earlier change, such as removing this Mac from sync or deleting a Profile. Try again when it has finished.",
                comment: "User data export and import - Error while a removal from sync, a sync reset or a Profile deletion is unfinished")
        case .notClosed:
            NSLocalizedString("app.userData.busy.inUseMessage",
                value: "Phi’s data is in use and couldn’t be closed. Nothing was changed. Try again, or restart Phi first.",
                comment: "User data export and import - Error when the app could not close its own data for the copy")
        case .archive(.noDataFolder):
            NSLocalizedString("app.userDataImport.invalidArchive.missingTopLevelFolder",
                value: "The archive does not contain a top-level Phi folder.",
                comment: "User data import - Error message when zip does not include the expected Phi directory at archive root")
        case .archive(.damaged):
            NSLocalizedString("app.userDataImport.invalidArchive.damagedMessage",
                value: "This file is damaged or isn’t a complete Phi backup. Nothing was changed.",
                comment: "User data import - Error when the chosen archive is torn or was not made by Phi's backup")
        case .archive(.newerVersion):
            NSLocalizedString("app.userDataImport.invalidArchive.newerVersionMessage",
                value: "This backup was made by a newer version of Phi. Update Phi, then try again. Nothing was changed.",
                comment: "User data import - Error when the backup's data format is newer than this app can read")
        case .archive(.otherEdition):
            NSLocalizedString("app.userDataImport.invalidArchive.otherEditionMessage",
                value: "This backup was made by a different edition of Phi and can’t be imported into this one. Nothing was changed.",
                comment: "User data import - Error when the backup comes from another release channel of the app")
        case .devices(.otherMac):
            NSLocalizedString("app.userDataImport.syncDevice.otherMacMessage",
                value: "This backup was made on another Mac that syncs your account. This Mac already syncs that account, so your Spaces, bookmarks and pinned tabs arrive through sync, and the backup can’t be imported here. Nothing was changed.",
                comment: "User data import - Error when the backup comes from another Mac that syncs an account that this Mac syncs as well")
        case .devices(.otherKey):
            NSLocalizedString("app.userDataImport.syncDevice.otherKeyMessage",
                value: "This backup was made on another Mac, or before sync was set up again on this Mac, and Phi couldn’t sync after importing it here. Set up sync on this Mac instead: your Spaces, bookmarks and pinned tabs arrive through sync. Nothing was changed.",
                comment: "User data import - Error when the backup's account syncs with a private sync key that this Mac does not have, so that sync could never work after the import")
        case .devices(.keyUnreadable):
            NSLocalizedString("app.userDataImport.syncDevice.keyUnavailableMessage",
                value: "Phi can’t read this Mac’s sync key right now, so it can’t tell whether this backup can be imported here. Nothing was changed. Unlock your keychain and try again.",
                comment: "User data import - Error when this Mac's private sync key could not be read for now, for example because the keychain is locked; the user can try the import again")
        case .profiles(let mismatches) where mismatches.contains(.otherInstallation):
            NSLocalizedString("app.userDataImport.profiles.otherInstallationMessage",
                value: "This backup was made on another Mac, or before Phi’s data on this Mac was cleared, and can’t be imported here. Nothing was changed.",
                comment: "User data import - Error when the backup belongs to another installation of the app and lacks what is needed to import it here")
        case .profiles(let mismatches):
            ([NSLocalizedString("app.userDataImport.profiles.refusedMessage",
                value: "The Profiles in this backup aren’t the ones on this Mac, so it can’t be imported as it is. Nothing was changed.",
                comment: "User data import - Error when the Profiles of this Mac are not those of the backup. One line per Profile follows")]
                + mismatches.map(Self.line)).joined(separator: "\n\n")
        }
    }

    private static func line(_ mismatch: DataCoreRestoreProfiles.Mismatch) -> String {
        switch mismatch {
        case .otherInstallation: ""
        case .missing(let name):
            String(format: NSLocalizedString("app.userDataImport.profiles.missingMessage",
                value: "The backup has a Profile “%@” that is no longer on this Mac. A new Profile with the same name isn’t the same Profile.",
                comment: "User data import - One line per Profile of the backup that this Mac does not have. The placeholder is the Profile name"), name)
        case .added(let name):
            String(format: NSLocalizedString("app.userDataImport.profiles.addedMessage",
                value: "The Profile “%@” is on this Mac but not in the backup.",
                comment: "User data import - One line per Profile of this Mac that the backup does not have. The placeholder is the Profile name"), name)
        case .replaced(let name, let native):
            String(format: NSLocalizedString("app.userDataImport.profiles.replacedMessage",
                value: "The Profile “%1$@” in the backup and the Profile “%2$@” on this Mac are different Profiles, and one can’t take the place of the other.",
                comment: "User data import - One line per Profile of the backup whose place on this Mac belongs to another Profile, when the backup is refused. The first placeholder is the backup's Profile name, the second the name of this Mac's Profile"), name, native)
        case .converted(let name):
            String(format: NSLocalizedString("app.userDataImport.profiles.convertedMessage",
                value: "The Profile “%@” was changed to or from an agent Profile after the backup.",
                comment: "User data import - One line per Profile that was marked as an agent Profile, or changed back, after the backup. The placeholder is the Profile name"), name)
        }
    }
}

/// The app's side of a copy or a replacement of the data folder
/// (docs/phi-data-core.md, "Backup and restore of the data folder").
@MainActor
enum PhiUserDataFolder {
    static var url: URL { URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(), isDirectory: true) }
    /// Chromium's user data directory, which holds the folder: the working
    /// directories and the safety copy stand here, on the folder's volume.
    static var parent: URL { URL(fileURLWithPath: FileSystemUtils.applicationSupportDirctory(), isDirectory: true) }

    /// How long the closes may take; the user sees a progress panel.
    private static let closeTimeout: Duration = .seconds(30)

    static func workingDirectory(_ prefix: String) throws -> URL {
        let directory = parent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// Removes what an interrupted backup or import left. At the launch,
    /// before either can run.
    static func removeLeftovers() {
        let leftovers = DataCoreFolderSwap.leftovers(in: parent)
        guard !leftovers.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for url in leftovers { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Throws while the folder holds work that is under way.
    static func requireRest() async throws {
        if ImportTargetLock.shared.isImporting { throw PhiUserDataFolderFailure.busy(.importing) }
        let work: DataCoreFolderRest.Busy?
        do {
            work = try await AccountDataCore.workOnFolder()
        } catch {
            AppLogWarn("[Manage User Data] a store does not say how its setup stands: \(error)")
            throw PhiUserDataFolderFailure.notClosed
        }
        if let work { throw PhiUserDataFolderFailure.busy(work) }
        if let busy = unfinished { throw PhiUserDataFolderFailure.busy(busy) }
    }

    /// What the folder's records say, and the move of a guest's data, which
    /// mounts stores of its own and ends an earlier version's journal.
    private static var unfinished: DataCoreFolderRest.Busy? {
        DataCoreGuestSignIn.isWorking ? .unfinished : DataCoreFolderRest.recorded(dataRoot: url)
    }

    /// Closes every mount and keeps it closed. When it returns, nothing holds
    /// a core store and the caller ends the hold (`AccountDataCore.releaseHold`);
    /// when it throws, the accounts are open again. The records are read again
    /// after the close, because accepted work still runs until then.
    static func closeAtRest() async throws {
        try await requireRest()
        let closed = await AccountDataCore.closeAndHoldAll(within: closeTimeout)
        AppLogInfo("[Manage User Data] data core mounts closed and held: \(closed)")
        do {
            guard closed else { throw PhiUserDataFolderFailure.notClosed }
            if let busy = unfinished { throw PhiUserDataFolderFailure.busy(busy) }
        } catch {
            AccountDataCore.releaseHold()
            throw error
        }
    }

    static func manifest() async throws -> DataCoreBackupManifest {
        let core = try CoreClient.info()
        let profiles = try await nativeProfiles()
        let known = (try? await DataCoreChromiumProfiles.record.read().profiles.map(\.basename)) ?? []
        return DataCoreBackupManifest(
            appVersion: SystemUtils.appVersion, appBuild: SystemUtils.buildNumber, createdAt: Date(),
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
            coreVersion: core.coreVersion, dataSchema: core.dataSchema,
            profiles: profiles,
            highestProfileNumber: (profiles.map(\.id) + known).compactMap(DataCoreRestoreProfiles.number).max(),
            syncDevices: await AccountDataCore.syncDevices(in: url))
    }

    /// Chromium's whole list; without it nothing can be said about a Profile
    /// that seems to be missing. `Default` and the agents' Profiles have no
    /// incarnation when the record of native Profiles cannot be used.
    static func nativeProfiles() async throws -> [DataCoreBackupManifest.Profile] {
        guard let profiles = ProfileManager.readProfiles() else { throw CocoaError(.featureUnsupported) }
        var list = profiles.map {
            DataCoreBackupManifest.Profile(
                id: $0.profileId, name: $0.displayName,
                agentOnly: DataCoreChromiumProfiles.deviceOnly(id: $0.profileId, name: $0.displayName),
                birthNanoseconds: birth($0.profileId))
        }
        for index in list.indices where list[index].agentOnly || list[index].id == LocalStore.defaultProfileId {
            do {
                list[index].incarnation = try await DataCoreRestoredProfiles.incarnation(
                    of: list[index].id, record: DataCoreChromiumProfiles.record,
                    bridge: DataCoreChromiumProfiles(accountID: ""))
            } catch {
                AppLogWarn("[Manage User Data] no recorded identity of a native Profile: \(error)")
            }
        }
        return list
    }

    /// Throws while the Profiles of this Mac are not those of the backup, or
    /// when another `Default` has to become the backup's and the record that
    /// this needs cannot be used. Answers the Profiles of this Mac.
    @discardableResult
    static func requireProfiles(of manifest: DataCoreBackupManifest) async throws -> [DataCoreBackupManifest.Profile] {
        let native = try await nativeProfiles()
        let mismatches = DataCoreRestoreProfiles.mismatches(backup: manifest.profiles, native: native)
        guard mismatches.isEmpty else {
            AppLogWarn("[Manage User Data] the backup's Profiles are not this Mac's: \(mismatches.count) differences")
            throw PhiUserDataFolderFailure.profiles(mismatches)
        }
        if let taken = DataCoreRestoreProfiles.takenDefault(backup: manifest.profiles, native: native),
           taken.native.incarnation == nil { throw CocoaError(.fileWriteUnknown) }
        return native
    }

    /// Throws while the unpacked `folder` holds an account that could not sync
    /// on this Mac (`DataCoreRestoreDevices`).
    static func requireDevices(of manifest: DataCoreBackupManifest, in folder: URL,
                               native: [DataCoreBackupManifest.Profile]) async throws {
        do {
            try await DataCoreRestoreDevices.require(
                manifest.syncDevices, in: folder,
                sameInstallation: DataCoreRestoreProfiles.sameInstallation(backup: manifest.profiles, native: native),
                here: AccountDataCore.syncHere)
        } catch let refusal as DataCoreRestoreDevices.Refusal {
            AppLogWarn("[Manage User Data] the backup is refused for its sync device: \(refusal)")
            throw PhiUserDataFolderFailure.devices(refusal)
        }
    }

    private static func birth(_ profileID: String) -> Int64? {
        DataCoreDirectoryIdentity.read(parent.appendingPathComponent(profileID, isDirectory: true))?.birthNanoseconds
    }

    /// Runs `work` behind a small app-modal panel, so that nothing is written
    /// or clicked meanwhile, and answers its result. Call it from an event's
    /// action, never from a main-actor task: the work runs on the main actor
    /// while this waits.
    static func run<Value>(_ title: String, _ work: @escaping @MainActor () async throws -> Value) throws -> Value {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 90),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let stack = NSStackView(views: [label, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        bar.widthAnchor.constraint(equalToConstant: 312).isActive = true
        panel.contentView = stack
        panel.center()

        var result: Result<Value, Error>?
        Task { @MainActor in
            do { result = .success(try await work()) } catch { result = .failure(error) }
            NSApp.stopModal()
            // A stop from outside an event takes effect with the next event.
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                             data1: 0, data2: 0) {
                NSApp.postEvent(wake, atStart: false)
            }
        }
        while result == nil { NSApp.runModal(for: panel) }
        panel.orderOut(nil)
        return try result!.get()
    }
}
