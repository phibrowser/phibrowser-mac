// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Darwin
import Foundation
import PhiDataCore
import SwiftData
import UniformTypeIdentifiers

struct PhiUserDataExportSelection: Equatable {
    var includeBrowserData: Bool
    var includeAIData: Bool

    var isExportable: Bool {
        includeBrowserData || includeAIData
    }
}

@MainActor
private final class PhiUserDataExportSelectionBox {
    var selection: PhiUserDataExportSelection
    var readState: (() -> PhiUserDataExportSelection)?

    init(browserDataAvailable: Bool) {
        selection = PhiUserDataExportSelection(
            includeBrowserData: browserDataAvailable,
            includeAIData: true
        )
    }
}

extension AppController {
    private enum PhiUserDataBackupPromptResult {
        case cancel
        case skipBackup
        case performBackup
    }

    /// An unpacked and judged archive. Nothing of the running data was touched.
    private struct PhiUserDataImport {
        let staging: URL
        let archive: DataCoreBackupArchive
        /// The Profiles that the archive's stores name.
        let expected: [DataCoreBackupManifest.Profile]
        let profiles: DataCoreRestoreProfiles

        /// A legacy archive has none: its models can take another ID.
        var unavailable: [DataCoreBackupManifest.Profile] {
            if case .core = archive { profiles.unavailable } else { [] }
        }

        var folder: URL { staging.appendingPathComponent(DataCoreBackupArchive.folderName, isDirectory: true) }

        func cleanup() {
            try? FileManager.default.removeItem(at: staging)
        }
    }

    @MainActor
    @objc func clearAllUserData(_ sender: Any?) {
        beginClearUserDataFlow(includeAuthReset: true)
    }

    @MainActor
    @objc func exportUserData(_ sender: Any?) {
        _ = performPhiUserDataBackupExport()
    }

    @MainActor
    @objc func importUserDataFromBackup(_ sender: Any?) {
        let confirm = NSAlert()
        confirm.messageText = NSLocalizedString("app.userDataImport.confirmation.title", value: "Import Phi User Data?", comment: "User data import - Confirmation alert title before replacing Phi user data from zip")
        confirm.informativeText = String(format: NSLocalizedString("app.userDataImport.confirmation.replaceAllMessage",
            value: "Everything in Phi’s data on this Mac, for all accounts, is replaced by the backup, and Phi restarts. Save your work first.\n\nYour current data is kept as a safety copy, “Phi Data Before Import” with today’s date, in %@.\n\nIf an account syncs, sync continues. Items that were deleted on your devices after the backup was made won’t come back.",
            comment: "User data import - Confirmation alert body. The quoted name is a folder name and stays in English. The placeholder is the path of the folder that holds the safety copy"),
            (PhiUserDataFolder.parent.path as NSString).abbreviatingWithTildeInPath)
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: NSLocalizedString("app.userDataImport.confirmation.importButton", value: "Import...", comment: "User data import - Alert button to open file picker for zip backup"))
        confirm.addButton(withTitle: NSLocalizedString("app.userDataImport.confirmation.cancelButton", value: "Cancel", comment: "User data import - Alert button to cancel importing user data"))
        guard confirm.runModal() == .alertFirstButtonReturn else {
            return
        }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.zip]
        panel.title = NSLocalizedString("app.userDataImport.filePicker.title", value: "Select Phi User Data Backup", comment: "User data import - NSOpenPanel title for choosing a Phi user data zip")

        guard panel.runModal() == .OK, let zipURL = panel.url else {
            return
        }

        let title = NSLocalizedString("app.userDataImport.progress.title", value: "Importing User Data",
            comment: "User data import - Title of the progress panel while a backup is checked and put in place")
        do {
            let prepared = try PhiUserDataFolder.run(title) {
                try await PhiUserDataFolder.requireRest()
                return try await Self.prepareImport(from: zipURL)
            }
            guard Self.confirmProfileMismatches(taken: prepared.profiles.taken,
                                                unavailable: prepared.unavailable, canCancel: true) else {
                prepared.cleanup()
                return
            }
            let late = try PhiUserDataFolder.run(title) { try await Self.apply(prepared) }
            AppLogInfo("[Manage User Data] user data imported, relaunching")
            if !late.isEmpty { _ = Self.confirmProfileMismatches(taken: [], unavailable: late, canCancel: false) }
            Self.relaunchPhiApplication()
        } catch {
            presentPhiUserDataImportFailure(error)
        }
    }

    /// Says which Profiles of the backup do not find their own browsing data
    /// here. Whether to go on; nothing to say goes on.
    @MainActor
    private static func confirmProfileMismatches(taken: [DataCoreRestoreProfiles.Taken],
                                                 unavailable: [DataCoreBackupManifest.Profile],
                                                 canCancel: Bool) -> Bool {
        guard !taken.isEmpty || !unavailable.isEmpty else { return true }
        var lines = taken.map {
            String(format: NSLocalizedString("app.userDataImport.profiles.usesOtherDataMessage",
                value: "The Profile “%1$@” from the backup will use the browsing data, such as history and sign-ins, of the Profile “%2$@” on this Mac.",
                comment: "User data import - One line per Profile of the backup whose place on this Mac belongs to another Profile. The first placeholder is the backup's Profile name, the second the name of this Mac's Profile"),
                $0.expected.name, $0.native.name)
        }
        lines += unavailable.map {
            String(format: NSLocalizedString("app.userDataImport.profiles.unavailableMessage",
                value: "The Profile “%@” isn’t on this Mac and can’t be created here. Its Spaces stay hidden; their data is kept.",
                comment: "User data import - One line per Profile of the backup that this Mac does not have and cannot make. The placeholder is the Profile name"),
                $0.name)
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("app.userDataImport.profiles.title",
            value: "Some Profiles in the Backup Don’t Match This Mac",
            comment: "User data import - Alert title before an import whose Profiles do not all have their own browsing data on this Mac")
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.alertStyle = .warning
        if canCancel {
            alert.addButton(withTitle: NSLocalizedString("app.userDataImport.confirmation.cancelButton", value: "Cancel", comment: "User data import - Alert button to cancel importing user data"))
            alert.addButton(withTitle: NSLocalizedString("app.userDataImport.profiles.continueButton", value: "Import Anyway",
                comment: "User data import - Alert button that imports the backup although some Profiles do not match"))
            return alert.runModal() == .alertSecondButtonReturn
        }
        alert.runModal()
        return true
    }

    @MainActor
    private func beginClearUserDataFlow(includeAuthReset: Bool) {
        guard showQuitAlert() else {
            return
        }

        switch promptBackupBeforeClearingPhiUserData() {
        case .cancel:
            return
        case .skipBackup:
            break
        case .performBackup:
            guard performPhiUserDataBackupExport() else {
                return
            }
        }

        if includeAuthReset {
            AuthManager.shared.clearLocalCredentials()
            LoginController.shared.phase = .login
        }
        // The data core's mounts close first, with a bounded wait, as the
        // account deletion closes them (guard C1, docs/phi-data-core.md,
        // "The data folder guards (G)"); a close that takes longer goes on
        // and writes into the folder that is moved aside.
        Task { @MainActor in
            let closed = await AccountDataCore.closeAll(within: DataCoreDataGuards.closeBeforeClearing)
            AppLogInfo("[Manage User Data] data core mounts closed before clearing: \(closed)")
            // Last step before terminating: any defaults write after the
            // preferences domain is dropped would resurrect it in cfprefsd.
            UserDataRemoval.beginRemoval(of: .currentProduct)
            NSApp.terminate(nil)
        }
    }

    @MainActor
    private func promptBackupBeforeClearingPhiUserData() -> PhiUserDataBackupPromptResult {
        let alert = NSAlert()
        alert.messageText = "Back Up User Data First?"
        alert.informativeText = "You can save a zip of your browser and AI data before local files are removed and the app quits."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Backup...")
        alert.addButton(withTitle: "Skip Backup")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .performBackup
        case .alertSecondButtonReturn:
            return .skipBackup
        default:
            return .cancel
        }
    }

    @MainActor
    private func makeExportAccessoryView(
        box: PhiUserDataExportSelectionBox,
        browserDataAvailable: Bool
    ) -> NSView {
        let browserCheckbox = NSButton(
            checkboxWithTitle: NSLocalizedString(
                "app.userDataExport.category.browserDataLabel",
                value: "Browser data",
                comment: "User data export - Checkbox label for including browser data in the backup"
            ),
            target: nil,
            action: nil
        )
        browserCheckbox.state = box.selection.includeBrowserData ? .on : .off
        browserCheckbox.isEnabled = browserDataAvailable

        let aiCheckbox = NSButton(
            checkboxWithTitle: NSLocalizedString(
                "app.userDataExport.category.aiDataLabel",
                value: "AI data",
                comment: "User data export - Checkbox label for including AI data in the backup"
            ),
            target: nil,
            action: nil
        )
        aiCheckbox.state = box.selection.includeAIData ? .on : .off

        box.readState = {
            PhiUserDataExportSelection(
                includeBrowserData: browserCheckbox.state == .on,
                includeAIData: aiCheckbox.state == .on
            )
        }

        let stack = NSStackView(views: [browserCheckbox, aiCheckbox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 64))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])
        return container
    }

    @MainActor
    private func performPhiUserDataBackupExport() -> Bool {
        let fm = FileManager.default
        let browserDataAvailable = Self.isDirectory(at: PhiUserDataFolder.url)

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = defaultPhiUserDataBackupFileName()
        panel.title = NSLocalizedString("app.userDataExport.savePanel.title", value: "Back Up Phi User Data", comment: "User data export - NSSavePanel title for saving Phi user data directory as zip")
        panel.prompt = NSLocalizedString("app.userDataExport.savePanel.saveButton", value: "Save", comment: "User data export - NSSavePanel confirm button title when saving Phi user data backup zip")

        let selectionBox = PhiUserDataExportSelectionBox(
            browserDataAvailable: browserDataAvailable
        )
        panel.accessoryView = makeExportAccessoryView(
            box: selectionBox,
            browserDataAvailable: browserDataAvailable
        )

        guard panel.runModal() == .OK, let destinationZIP = panel.url else {
            return false
        }

        let selection = selectionBox.readState?() ?? selectionBox.selection
        guard selection.isExportable else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "app.userDataExport.categorySelection.requiredMessage",
                value: "Select at least one category to back up.",
                comment: "User data export - Message when no backup category is selected"
            )
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString(
                "app.userDataExport.categorySelection.dismissButton",
                value: "OK",
                comment: "User data export - Button dismissing the message that requires a backup category"
            ))
            alert.runModal()
            return false
        }

        let stagingDirectory = fm.temporaryDirectory.appendingPathComponent(
            "PhiDataExport-\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedZIP = stagingDirectory.appendingPathComponent(
            "Phi-data.zip",
            isDirectory: false
        )

        do {
            try fm.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer {
                try? fm.removeItem(at: stagingDirectory)
            }

            if selection.includeBrowserData {
                guard browserDataAvailable else {
                    throw NSError(
                        domain: "PhiUserDataBackup",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey: NSLocalizedString(
                                "app.userDataExport.browserDataUnavailable.message",
                                value: "The Phi browser data folder is no longer available.",
                                comment: "User data export - Error when browser data disappears before the backup starts"
                            )
                        ]
                    )
                }
                try PhiUserDataFolder.run(NSLocalizedString("app.userDataExport.browserDataProgress.title",
                    value: "Backing Up Browser Data",
                    comment: "User data export - Title of the progress panel while the browser data is copied and compressed")) {
                    try await Self.archiveBrowserData(to: stagedZIP)
                }
            }

            if selection.includeAIData {
                let aiResult = coordinateAIDataExport()
                switch aiResult.result {
                case .packed(let tarURL):
                    do {
                        try Self.appendAIDataArchive(tarURL, to: stagedZIP)
                        aiResult.session?.cleanup()
                    } catch {
                        aiResult.session?.cleanup()
                        AppLogWarn("[Manage User Data] Failed to add AI data to backup: \(error.localizedDescription)")
                        warnAIDataDegraded(
                            reason: .exportFailed,
                            browserDataIncluded: selection.includeBrowserData
                        )
                        guard selection.includeBrowserData else {
                            return false
                        }
                    }
                case .skipped(let reason):
                    if reason.shouldRetainSessionForLateWrite {
                        aiResult.session?.scheduleCleanup()
                    } else {
                        aiResult.session?.cleanup()
                    }
                    warnAIDataDegraded(
                        reason: reason,
                        browserDataIncluded: selection.includeBrowserData
                    )
                    guard selection.includeBrowserData else {
                        return false
                    }
                }
            }

            try Self.publishBackup(from: stagedZIP, to: destinationZIP)
            AppLogInfo("[Debug] Phi user data backup saved to \(destinationZIP.path)")
            return true
        } catch {
            AppLogWarn("[Debug] Phi user data backup failed: \(error.localizedDescription)")
            let errorAlert = NSAlert()
            errorAlert.messageText = NSLocalizedString("app.userDataExport.failure.title", value: "Backup Failed", comment: "User data export - Alert title when the requested backup cannot be created")
            errorAlert.informativeText = error.localizedDescription
            errorAlert.alertStyle = .warning
            errorAlert.addButton(withTitle: NSLocalizedString("app.userDataExport.failure.dismissButton", value: "OK", comment: "User data export - Failure alert dismiss button"))
            errorAlert.runModal()
            return false
        }
    }

    @MainActor
    private func coordinateAIDataExport() -> (
        result: AIDataExportCoordinator.Result,
        session: SentinelAIDataExportSession?
    ) {
        let service = SentinelAIDataExportService()
        let session: SentinelAIDataExportSession
        do {
            session = try service.prepareSession()
        } catch {
            AppLogWarn("[Manage User Data] Cannot prepare AI data export: \(error.localizedDescription)")
            return (.skipped(reason: .exportFailed), nil)
        }

        let cancellation = SentinelExportCancellation()
        let result = presentAIDataExportProgress(cancelBox: cancellation) {
            await service.coordinate(
                session: session,
                isCancelled: {
                    cancellation.isCancelled
                }
            )
        }
        return (result, session)
    }

    @MainActor
    private func presentAIDataExportProgress(
        cancelBox: SentinelExportCancellation,
        _ work: @escaping () async -> AIDataExportCoordinator.Result
    ) -> AIDataExportCoordinator.Result {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "app.userDataExport.aiDataProgress.title",
            value: "Backing Up AI Data",
            comment: "User data export - Progress alert title while AI data is being prepared"
        )
        alert.addButton(withTitle: NSLocalizedString(
            "app.userDataExport.aiDataProgress.cancelButton",
            value: "Cancel",
            comment: "User data export - Button cancelling AI data backup preparation"
        ))

        let progress = NSProgressIndicator(
            frame: NSRect(x: 0, y: 0, width: 300, height: 20)
        )
        progress.style = .bar
        progress.isIndeterminate = true
        progress.startAnimation(nil)
        alert.accessoryView = progress

        var workResult: AIDataExportCoordinator.Result?
        let task = Task { @MainActor in
            let result = await work()
            guard !Task.isCancelled else {
                return
            }
            workResult = result
            NSApp.stopModal()
        }

        let response = alert.runModal()
        if response == .stop, let workResult {
            return workResult
        }

        cancelBox.cancel()
        task.cancel()
        return .skipped(reason: .cancelled)
    }

    @MainActor
    private func warnAIDataDegraded(
        reason: AIDataExportCoordinator.SkipReason,
        browserDataIncluded: Bool
    ) {
        let detail: String
        switch (browserDataIncluded, reason) {
        case (true, .sentinelUnavailable):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.serviceUnavailableMessage",
                value: "AI data was not included because Sentinel could not be started. Only browser data was backed up.",
                comment: "User data export - Warning when AI data cannot be prepared but browser data was backed up"
            )
        case (true, .timedOut):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.timeoutMessage",
                value: "AI data was not included because Sentinel did not respond in time. Only browser data was backed up.",
                comment: "User data export - Warning when AI data preparation times out but browser data was backed up"
            )
        case (true, .exportFailed):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.exportFailureMessage",
                value: "AI data was not included because Sentinel could not export it. Only browser data was backed up.",
                comment: "User data export - Warning when AI data preparation fails but browser data was backed up"
            )
        case (true, .invalidResponsePath):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.invalidArchiveMessage",
                value: "AI data was not included because Sentinel returned an unexpected file. Only browser data was backed up.",
                comment: "User data export - Warning when the prepared AI data archive is invalid but browser data was backed up"
            )
        case (true, .cancelled):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.cancelledMessage",
                value: "AI data backup was cancelled. Only browser data was backed up.",
                comment: "User data export - Warning when AI data backup is cancelled but browser data was backed up"
            )
        case (false, .sentinelUnavailable):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.failure.serviceUnavailableMessage",
                value: "AI data could not be backed up because Sentinel could not be started. No backup was created.",
                comment: "User data export - Failure when AI data cannot be prepared and no browser data was selected"
            )
        case (false, .timedOut):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.failure.timeoutMessage",
                value: "AI data could not be backed up because Sentinel did not respond in time. No backup was created.",
                comment: "User data export - Failure when AI data preparation times out and no browser data was selected"
            )
        case (false, .exportFailed):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.failure.exportFailureMessage",
                value: "AI data could not be backed up because Sentinel could not export it. No backup was created.",
                comment: "User data export - Failure when AI data preparation fails and no browser data was selected"
            )
        case (false, .invalidResponsePath):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.failure.invalidArchiveMessage",
                value: "AI data could not be backed up because Sentinel returned an unexpected file. No backup was created.",
                comment: "User data export - Failure when the prepared AI data archive is invalid and no browser data was selected"
            )
        case (false, .cancelled):
            detail = NSLocalizedString(
                "app.userDataExport.aiData.failure.cancelledMessage",
                value: "AI data backup was cancelled. No backup was created.",
                comment: "User data export - Failure when AI data backup is cancelled and no browser data was selected"
            )
        }

        let alert = NSAlert()
        alert.messageText = browserDataIncluded
            ? NSLocalizedString(
                "app.userDataExport.aiData.partialFailure.title",
                value: "AI Data Not Backed Up",
                comment: "User data export - Alert title when browser data succeeds but AI data is not backed up"
            )
            : NSLocalizedString(
                "app.userDataExport.failure.title",
                value: "Backup Failed",
                comment: "User data export - Alert title when the requested backup cannot be created"
            )
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString(
            "app.userDataExport.aiData.result.dismissButton",
            value: "OK",
            comment: "User data export - Button dismissing an AI data backup result alert"
        ))
        alert.runModal()
    }

    private func defaultPhiUserDataBackupFileName() -> String {
        let rawBase: String
        if let account = AccountController.shared.account {
            if let name = account.userInfo?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                rawBase = name
            } else if let email = account.userInfo?.email,
                      let localPart = email.split(separator: "@").first.map(String.init),
                      !localPart.isEmpty {
                rawBase = localPart
            } else {
                rawBase = account.userID
            }
        } else {
            rawBase = "Phi"
        }
        let sanitized = Self.sanitizedBackupFileNameComponent(rawBase)
        let fallbackSlug = "Phi"
        let resolvedSlug: String
        if sanitized.isEmpty {
            resolvedSlug = fallbackSlug
        } else {
            resolvedSlug = sanitized
        }
        let userSegment: String?
        if resolvedSlug.caseInsensitiveCompare("Phi") == .orderedSame {
            userSegment = nil
        } else {
            userSegment = resolvedSlug
        }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd"
        let dateString = formatter.string(from: Date())
        if let userSegment {
            return "Phi-\(userSegment)-data-\(dateString).zip"
        }
        return "Phi-data-\(dateString).zip"
    }

    private static func sanitizedBackupFileNameComponent(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed.components(separatedBy: invalid).joined(separator: "-")
        return replaced.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// Writes the data folder and its manifest into `archive`
    /// (docs/phi-data-core.md, "Backup and restore of the data folder"): the
    /// stores are closed only while the folder is copied beside itself, and
    /// open again while the copy is compressed.
    @MainActor
    private static func archiveBrowserData(to archive: URL) async throws {
        try await PhiUserDataFolder.closeAtRest()
        let source = PhiUserDataFolder.url
        let staging: URL
        do {
            defer { AccountDataCore.releaseHold() }
            staging = try PhiUserDataFolder.workingDirectory(DataCoreFolderSwap.backupPrefix)
            do {
                try PhiUserDataFolder.manifest().write(to: staging)
                try await Task.detached {
                    try DataCoreFolderCopy.copy(
                        from: source,
                        to: staging.appendingPathComponent(DataCoreBackupArchive.folderName, isDirectory: true))
                }.value
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }
        try await Task.detached {
            defer { try? FileManager.default.removeItem(at: staging) }
            try runZip(arguments: ["-r", "-y", "-q", archive.path, DataCoreBackupManifest.fileName,
                                   DataCoreBackupArchive.folderName],
                       currentDirectoryURL: staging)
        }.value
    }

    static func appendAIDataArchive(_ tarURL: URL, to destinationZIP: URL) throws {
        let fm = FileManager.default
        let entryName = SentinelAIDataExportSession.archiveFileName
        let stagingParent = fm.temporaryDirectory.appendingPathComponent(
            "PhiAIDataZip-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(
            at: stagingParent,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            try? fm.removeItem(at: stagingParent)
        }

        try copyOpenedRegularFile(
            from: tarURL,
            to: stagingParent.appendingPathComponent(entryName)
        )
        try runZip(
            arguments: ["-q", destinationZIP.path, entryName],
            currentDirectoryURL: stagingParent
        )
    }

    private static func copyOpenedRegularFile(
        from sourceURL: URL,
        to destinationURL: URL
    ) throws {
        let sourceDescriptor = sourceURL.withUnsafeFileSystemRepresentation {
            guard let fileSystemPath = $0 else {
                return Int32(-1)
            }
            return Darwin.open(
                fileSystemPath,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }
        guard sourceDescriptor >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString(
                        "app.userDataExport.aiData.archive.openFailureMessage",
                        value: "Could not safely open the AI data archive.",
                        comment: "User data export - Error when the prepared AI data archive cannot be opened safely"
                    )
                ]
            )
        }

        let sourceHandle = FileHandle(
            fileDescriptor: sourceDescriptor,
            closeOnDealloc: true
        )
        defer {
            try? sourceHandle.close()
        }

        var fileStatus = stat()
        guard Darwin.fstat(sourceDescriptor, &fileStatus) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString(
                        "app.userDataExport.aiData.archive.inspectionFailureMessage",
                        value: "Could not inspect the AI data archive.",
                        comment: "User data export - Error when the prepared AI data archive cannot be inspected"
                    )
                ]
            )
        }
        guard fileStatus.st_mode & S_IFMT == S_IFREG else {
            throw NSError(
                domain: "PhiUserDataBackup",
                code: 5,
                userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString(
                        "app.userDataExport.aiData.archive.invalidFileMessage",
                        value: "The AI data archive is not a regular file.",
                        comment: "User data export - Error when the prepared AI data archive is not a regular file"
                    )
                ]
            )
        }

        guard FileManager.default.createFile(
            atPath: destinationURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw NSError(
                domain: "PhiUserDataBackup",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString(
                        "app.userDataExport.aiData.archive.stagingFailureMessage",
                        value: "Could not stage the AI data archive.",
                        comment: "User data export - Error when the prepared AI data archive cannot be staged for backup"
                    )
                ]
            )
        }

        let destinationHandle = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? destinationHandle.close()
        }
        while let chunk = try sourceHandle.read(upToCount: 1024 * 1024),
              !chunk.isEmpty {
            try destinationHandle.write(contentsOf: chunk)
        }
        try destinationHandle.synchronize()
    }

    private static func runZip(
        arguments: [String],
        currentDirectoryURL: URL
    ) throws {
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(
                data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = errText.isEmpty
                ? "zip exited with status \(process.terminationStatus)."
                : errText
            throw NSError(
                domain: "PhiUserDataBackup",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: detail]
            )
        }
    }

    private static func publishBackup(
        from stagedZIP: URL,
        to destinationZIP: URL
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedZIP.path) else {
            throw NSError(
                domain: "PhiUserDataBackup",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString(
                        "app.userDataExport.archive.missingOutputMessage",
                        value: "No backup archive was produced.",
                        comment: "User data export - Error when the requested backup produces no archive"
                    )
                ]
            )
        }

        let temporaryDestination = destinationZIP
            .deletingLastPathComponent()
            .appendingPathComponent(
                ".\(destinationZIP.lastPathComponent).\(UUID().uuidString).tmp"
            )
        defer {
            try? fm.removeItem(at: temporaryDestination)
        }

        try fm.copyItem(at: stagedZIP, to: temporaryDestination)
        if fm.fileExists(atPath: destinationZIP.path) {
            _ = try fm.replaceItemAt(
                destinationZIP,
                withItemAt: temporaryDestination
            )
        } else {
            try fm.moveItem(at: temporaryDestination, to: destinationZIP)
        }
    }

    @MainActor
    private func presentPhiUserDataImportFailure(_ error: Error) {
        AppLogWarn("[Debug] Phi user data import failed: \(error.localizedDescription)")
        let errorAlert = NSAlert()
        errorAlert.messageText = NSLocalizedString("app.userDataImport.failure.title", value: "Import Failed", comment: "User data import - Alert title when extracting or applying backup fails")
        errorAlert.informativeText = error.localizedDescription
        errorAlert.alertStyle = .warning
        errorAlert.addButton(withTitle: NSLocalizedString("app.userDataImport.failure.dismissButton", value: "OK", comment: "User data import - Failure alert dismiss button"))
        errorAlert.runModal()
    }

    /// Unpacks the archive beside the data folder and judges it.
    @MainActor
    private static func prepareImport(from zipURL: URL) async throws -> PhiUserDataImport {
        let schema = try CoreClient.info().dataSchema
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        let running = PhiUserDataFolder.url
        let staging = try PhiUserDataFolder.workingDirectory(DataCoreFolderSwap.importPrefix)
        do {
            let (archive, expected) = try await Task.detached {
                do {
                    try runUnzip(archive: zipURL, destination: staging)
                } catch {
                    AppLogWarn("[Manage User Data] the archive cannot be unpacked: \(error.localizedDescription)")
                    throw PhiUserDataFolderFailure.archive(.damaged)
                }
                let archive: DataCoreBackupArchive
                do {
                    archive = try DataCoreBackupArchive.inspect(staging, dataSchema: schema,
                                                                bundleIdentifier: bundleIdentifier)
                } catch let refusal as DataCoreBackupArchive.Refusal {
                    throw PhiUserDataFolderFailure.archive(refusal)
                }
                let folder = staging.appendingPathComponent(DataCoreBackupArchive.folderName, isDirectory: true)
                try DataCoreDeviceDefaultsSeal.distrust(restored: folder, running: running,
                                                        persistentDomain: DataCoreDeviceDefaultsSeal.appPersistentDomain)
                switch archive {
                case .core(let manifest):
                    return (archive, manifest.profiles)
                case .legacy:
                    let names = try importedProfileDisplayNames(in: folder)
                    return (archive, try importedProfileIds(in: folder).sorted(by: importedProfileRestoreSort).map {
                        DataCoreBackupManifest.Profile(id: $0, name: names[$0] ?? "", agentOnly: false)
                    })
                }
            }.value
            let used = (try? await DataCoreChromiumProfiles.record.read().profiles.map(\.basename)) ?? []
            return PhiUserDataImport(
                staging: staging, archive: archive, expected: expected,
                profiles: DataCoreRestoreProfiles(expected: expected, native: try PhiUserDataFolder.nativeProfiles(),
                                                  usedIDs: Set(used)))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Closes the stores, makes the native Profiles that the folder needs and
    /// puts it in place. On success the stores stay closed and the app must
    /// quit; it answers the Profiles that turned out not to be possible. On a
    /// failure the running data is as it was and open again.
    @MainActor
    private static func apply(_ prepared: PhiUserDataImport) async throws -> [DataCoreBackupManifest.Profile] {
        defer { prepared.cleanup() }
        try await PhiUserDataFolder.closeAtRest()
        // Defer Chromium-side extension preinstall for the profiles we
        // create here: this flow relaunches before an async install can
        // finish, so let the next launch run it. Read through the bridge by
        // both the default-apps (preinstalled) path and the iCloud
        // Passwords auto-install (PhiICloudPasswordsExternalLoader).
        PhiChromiumCoordinator.shared.isBackupImportInProgress = true
        BrowserWindowControllersManager.shared.revokeOmniboxContexts(reason: "store_closed")
        var created: [String] = []
        do {
            // While the hold stands: a store that is mounted would take a new
            // native Profile in and register it in its account.
            var late: [DataCoreBackupManifest.Profile] = []
            switch prepared.archive {
            case .core:
                late = try await createMissingProfiles(prepared.profiles.missing, created: &created)
            case .legacy:
                let remaps = try await repairLegacyProfiles(prepared.expected, created: &created)
                AppLogInfo("[Manage User Data] user data import applying profile remaps: \(formatProfileIdRemaps(remaps))")
                try applyImportedProfileIdRemaps(remaps, in: prepared.folder)
            }
            let (current, folder) = (PhiUserDataFolder.url, prepared.folder)
            let safety = PhiUserDataFolder.parent.appendingPathComponent(DataCoreFolderSwap.safetyName(Date()),
                                                                         isDirectory: true)
            AccountDataCore.retireFolder()
            try await Task.detached { try DataCoreFolderSwap.replace(current, with: folder, safety: safety) }.value
            // Chromium's session files are outside `Phi` and keep
            // this process's windows; the next cold start retires
            // the ones the imported Spaces cannot claim.
            SpaceManager.markChromiumSessionPredatesImport()
            return late
        } catch {
            await rollbackCreatedProfiles(created)
            PhiChromiumCoordinator.shared.isBackupImportInProgress = false
            AccountDataCore.releaseHold()
            throw error
        }
    }

    private static func isDirectory(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func importedProfileIds(in phiDataURL: URL) throws -> Set<String> {
        var profileIds = Set<String>()
        for storeDirectoryURL in try importedLocalStoreDirectoryURLs(in: phiDataURL) {
            profileIds.formUnion(try profileIdsReferencedBySpaces(inStoreDirectory: storeDirectoryURL))
        }
        return profileIds
    }

    private static func importedProfileDisplayNames(in phiDataURL: URL) throws -> [String: String] {
        var displayNames: [String: String] = [:]
        for storeDirectoryURL in try importedLocalStoreDirectoryURLs(in: phiDataURL) {
            // A Chromium profileId should represent the same global profile
            // across imported user stores. If snapshots disagree, keep the
            // first value; the mismatch belongs to profile snapshot drift,
            // not restore-time arbitration.
            displayNames.merge(
                try profileDisplayNames(inStoreDirectory: storeDirectoryURL),
                uniquingKeysWith: { existing, _ in existing }
            )
        }
        return displayNames
    }

    private static func importedLocalStoreDirectoryURLs(in phiDataURL: URL) throws -> [URL] {
        let fm = FileManager.default
        let usersURL = phiDataURL.appendingPathComponent("users", isDirectory: true)
        guard fm.fileExists(atPath: usersURL.path) else {
            return []
        }

        return try fm.contentsOfDirectory(
            at: usersURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).compactMap { userURL in
            let values = try? userURL.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else {
                return nil
            }
            let storeDirectoryURL = userURL.appendingPathComponent("localDB", isDirectory: true)
            let storeURL = storeDirectoryURL.appendingPathComponent(LocalStore.compatibilityConfiguration.storeFilename)
            guard fm.fileExists(atPath: storeURL.path) else {
                return nil
            }
            return storeDirectoryURL
        }
    }

    private static func profileIdsReferencedBySpaces(inStoreDirectory storeDirectoryURL: URL) throws -> Set<String> {
        let container = try openImportedLocalStoreContainer(at: storeDirectoryURL)
        let context = ModelContext(container)
        let spaces = try context.fetch(FetchDescriptor<SpaceModel>())
        return Set(spaces.map(\.profileId))
    }

    private static func profileDisplayNames(inStoreDirectory storeDirectoryURL: URL) throws -> [String: String] {
        let container = try openImportedLocalStoreContainer(at: storeDirectoryURL)
        let context = ModelContext(container)
        let profiles = try context.fetch(FetchDescriptor<ProfileModel>())
        var displayNames: [String: String] = [:]
        for profile in profiles {
            guard let displayName = profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !displayName.isEmpty else {
                continue
            }
            displayNames[profile.profileId] = displayName
        }
        return displayNames
    }

    private static func openImportedLocalStoreContainer(at storeDirectoryURL: URL) throws -> ModelContainer {
        let compatibilityController = LocalStoreCompatibilityController(
            configuration: LocalStore.compatibilityConfiguration
        )
        let compatibilityResult = try compatibilityController.prepareStore(at: storeDirectoryURL)
        let openPlan: LocalStoreOpenPlan
        switch compatibilityResult {
        case .ready(let plan):
            openPlan = plan
        case .requiresNewerApp(let issue):
            throw NSError(
                domain: "PhiUserDataImport",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "The imported local store at \(storeDirectoryURL.path) requires a newer Phi data format (\(issue.activeStoreFormatVersion))."
                ]
            )
        }

        let container = try LocalStore.makeModelContainer(
            storeURL: storeDirectoryURL.appendingPathComponent(LocalStore.compatibilityConfiguration.storeFilename)
        )
        try compatibilityController.markStoreOpenedSuccessfully(openPlan, at: storeDirectoryURL)
        return container
    }

    /// Makes the Profiles of a core store under the IDs that it names, in the
    /// order of their numbers: Chromium gives the next number, so a Profile
    /// that came too early is deleted again. Answers those that cannot be made
    /// because their numbers were given before.
    @MainActor
    private static func createMissingProfiles(_ missing: [DataCoreBackupManifest.Profile],
                                              created: inout [String]) async throws -> [DataCoreBackupManifest.Profile] {
        for (index, profile) in missing.enumerated() {
            for _ in 0...DataCoreRestoreProfiles.maximumSkipped {
                let made = try await createProfile(profile)
                switch DataCoreRestoreProfiles.made(made, wanted: profile.id) {
                case .wanted:
                    created.append(made)
                case .tooEarly:
                    await rollbackCreatedProfiles([made])
                    continue
                case .passed:
                    // Its number is used up now, so what it passed is lost too.
                    await rollbackCreatedProfiles([made])
                    let lost = missing[index...].filter {
                        DataCoreRestoreProfiles.made(made, wanted: $0.id) != .tooEarly
                    }
                    let rest = missing[index...].filter { DataCoreRestoreProfiles.made(made, wanted: $0.id) == .tooEarly }
                    return lost + (try await createMissingProfiles(rest, created: &created))
                }
                break
            }
        }
        return missing.filter { !created.contains($0.id) }
    }

    /// Makes a native Profile for each Profile of a legacy archive that this
    /// device does not have. Its models can be rewritten, so a Profile that
    /// got another ID is mapped to it: the answer is the map.
    @MainActor
    private static func repairLegacyProfiles(_ expected: [DataCoreBackupManifest.Profile],
                                             created: inout [String]) async throws -> [String: String] {
        ProfileManager.shared.refresh()
        let existing = Set(ProfileManager.shared.profiles.map(\.profileId))
        var pending = expected.filter { $0.id != LocalStore.defaultProfileId && !existing.contains($0.id) }
        var remaps: [String: String] = [:]
        while let profile = pending.first {
            let made = try await createProfile(profile)
            created.append(made)
            if made != profile.id, let satisfied = pending.firstIndex(where: { $0.id == made }) {
                // Another missing Profile's ID: it is that one, and this one
                // is asked for again.
                pending.remove(at: satisfied)
                continue
            }
            if made != profile.id { remaps[profile.id] = made }
            pending.removeFirst()
        }
        return remaps
    }

    /// Chromium's creation, not the core's `AddProfile`: no store may be
    /// mounted meanwhile.
    @MainActor
    private static func createProfile(_ profile: DataCoreBackupManifest.Profile) async throws -> String {
        let name = restoredProfileDisplayName(for: profile)
        let made: String?? = await chromiumAnswer { answer in
            ProfileManager.shared.createProfile(displayName: name, agentOnly: profile.agentOnly) { answer($0) }
        }
        guard let made, let made else {
            throw profileRepairError("Failed to create Chromium profile for imported profile \(profile.id).")
        }
        AppLogInfo("[Manage User Data] user data import created Chromium profile \(made) for \(profile.id)")
        return made
    }

    @MainActor
    private static func restoredProfileDisplayName(for profile: DataCoreBackupManifest.Profile) -> String {
        let profileManager = ProfileManager.shared
        profileManager.refresh()
        func exists(_ name: String) -> Bool {
            profileManager.displayNameExists(name, includingAgentProfiles: profile.agentOnly)
        }
        let preferredName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = preferredName.isEmpty ? profile.id : preferredName
        if !exists(baseName) {
            return baseName
        }

        let restoredName = "Restored \(baseName)"
        if !exists(restoredName) {
            return restoredName
        }

        var suffix = 2
        while exists("\(restoredName) \(suffix)") {
            suffix += 1
        }
        return "\(restoredName) \(suffix)"
    }

    /// Deletes native Profiles that this import made, the last one first.
    @MainActor
    private static func rollbackCreatedProfiles(_ profileIds: [String]) async {
        for profileId in profileIds.reversed() {
            let deleted: Bool? = await chromiumAnswer { answer in
                ProfileManager.shared.deleteProfile(profileId, removeMemories: false, archiveConversations: false) { success, _ in
                    answer(success)
                }
            }
            AppLogInfo("[Manage User Data] user data import deleted its Chromium profile \(profileId): \(deleted ?? false)")
        }
    }

    /// Chromium's answer to `ask`, or nil after a minute without one: the user
    /// waits behind a panel that has no way out.
    @MainActor
    private static func chromiumAnswer<Value>(_ ask: (@escaping (Value) -> Void) -> Void) async -> Value? {
        await withCheckedContinuation { continuation in
            let once = DataCoreOnce()
            ask { if once.take() { continuation.resume(returning: $0) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                if once.take() { continuation.resume(returning: nil) }
            }
        }
    }

    private static func formatProfileIdRemaps(_ profileIdRemaps: [String: String]) -> String {
        guard !profileIdRemaps.isEmpty else {
            return "none"
        }
        return profileIdRemaps
            .sorted { lhs, rhs in importedProfileRestoreSort(lhs.key, rhs.key) }
            .map { "\($0.key)->\($0.value)" }
            .joined(separator: ",")
    }

    private static func importedProfileRestoreSort(_ lhs: String, _ rhs: String) -> Bool {
        let lhsProfileNumber = chromiumGeneratedProfileNumber(lhs)
        let rhsProfileNumber = chromiumGeneratedProfileNumber(rhs)
        switch (lhsProfileNumber, rhsProfileNumber) {
        case let (lhs?, rhs?):
            return lhs < rhs
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private static func chromiumGeneratedProfileNumber(_ profileId: String) -> Int? {
        let prefix = "Profile "
        guard profileId.hasPrefix(prefix) else {
            return nil
        }
        return Int(profileId.dropFirst(prefix.count))
    }

    private static func applyImportedProfileIdRemaps(_ profileIdRemaps: [String: String], in phiDataURL: URL) throws {
        let effectiveRemaps = profileIdRemaps.filter { $0.key != $0.value }
        guard !effectiveRemaps.isEmpty else {
            return
        }

        for storeDirectoryURL in try importedLocalStoreDirectoryURLs(in: phiDataURL) {
            try applyImportedProfileIdRemaps(effectiveRemaps, inStoreDirectory: storeDirectoryURL)
        }
    }

    private static func applyImportedProfileIdRemaps(_ profileIdRemaps: [String: String], inStoreDirectory storeDirectoryURL: URL) throws {
        let container = try openImportedLocalStoreContainer(at: storeDirectoryURL)
        let context = ModelContext(container)
        var didChange = false

        let spaces = try context.fetch(FetchDescriptor<SpaceModel>())
        for space in spaces {
            guard let newProfileId = profileIdRemaps[space.profileId] else {
                continue
            }
            space.profileId = newProfileId
            space.updatedDate = Date()
            didChange = true
        }

        let tabs = try context.fetch(FetchDescriptor<TabDataModel>())
        for tab in tabs {
            guard let oldProfileId = tab.profileId,
                  let newProfileId = profileIdRemaps[oldProfileId] else {
                continue
            }
            tab.profileId = newProfileId
            tab.updatedDate = Date()
            didChange = true
        }

        let profiles = try context.fetch(FetchDescriptor<ProfileModel>())
        var profilesById: [String: ProfileModel] = Dictionary(
            uniqueKeysWithValues: profiles.map { ($0.profileId, $0) }
        )
        for profile in profiles {
            guard let newProfileId = profileIdRemaps[profile.profileId] else {
                continue
            }
            if let targetProfile = profilesById[newProfileId], targetProfile !== profile {
                for tab in profile.tabs {
                    tab.profile = targetProfile
                    tab.profileId = newProfileId
                }
                if targetProfile.bookmarkRoot == nil {
                    targetProfile.bookmarkRoot = profile.bookmarkRoot
                }
                if targetProfile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    targetProfile.displayName = profile.displayName
                }
                context.delete(profile)
            } else {
                profilesById.removeValue(forKey: profile.profileId)
                profile.profileId = newProfileId
                profilesById[newProfileId] = profile
            }
            didChange = true
        }

        if didChange {
            try context.save()
        }
    }

    private static func profileRepairError(_ message: String) -> NSError {
        NSError(
            domain: "PhiUserDataImport",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private static func runUnzip(archive: URL, destination: URL) throws {
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", archive.path, "-d", destination.path]
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = errText.isEmpty ? "unzip exited with status \(process.terminationStatus)." : errText
            throw NSError(domain: "PhiUserDataImport", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }

    @MainActor
    static func relaunchPhiApplication() {
        let bundlePath = Bundle.main.bundleURL.path
        let quoted = shellSingleQuotedForSh(bundlePath)
        let processIdentifier = ProcessInfo.processInfo.processIdentifier
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c",
            "( while /bin/kill -0 \(processIdentifier) 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open -n \(quoted) ) &",
        ]
        do {
            try relaunch.run()
            relaunch.waitUntilExit()
        } catch {
            AppLogError("Failed to schedule Phi relaunch: \(error.localizedDescription)")
            return
        }

        SentinelWatchdog.shared.stop()
        SentinelHelper.requestTerminationForBrowserUpdate()
        NSApp.terminate(nil)
    }

    private static func shellSingleQuotedForSh(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
