// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PhiDataCore

/// Whether a delete confirmation must say that the deletion also reaches the
/// user's other synced devices (docs/phi-data-core.md, "The synced-deletion
/// notice"): the mounted store is an account's that syncs and is enrolled, as
/// its sync status says (`DataCoreDeletionNotice`), and the object syncs: a
/// Profile that the store maps to a Profile of the account, or a Space that is
/// neither an agent nor an Incognito Space. Before this, the legacy pairing gate answered, which is never
/// configured on this branch, so the sentence never showed.
@MainActor
enum SyncedDeletionNotice {
    static func appliesToSpace(_ spaceId: String) -> Bool {
        guard let core = AccountController.shared.localDataAccount?.dataCore else { return false }
        let agent = SpaceManager.shared.spaces.first { $0.spaceId == spaceId }?.isAnyAgentSpace ?? false
        return DataCoreDeletionNotice.reachesOtherDevices(state: core.syncStatus.state, syncs: core.syncAllowed)
            && !SpaceManager.isIncognitoSpaceId(spaceId) && !agent
    }

    static func appliesToProfile(_ profileId: String) -> Bool {
        guard let core = AccountController.shared.localDataAccount?.dataCore else { return false }
        return DataCoreDeletionNotice.reachesOtherDevices(profile: core.profileRow(profileId),
                                                          state: core.syncStatus.state, syncs: core.syncAllowed)
    }

    /// `syncIdentity` maps a local id to its account uuid; nil means no sync
    /// engine has installed the lookup.
    static func applies(isPaired: Bool, syncIdentity: ((String) -> String?)?, localId: String) -> Bool {
        isPaired && syncIdentity?(localId) != nil
    }
}

/// Shared by Settings, the sidebar strip, the app menu and Redo.
@MainActor
enum SpaceDeletionConfirmation {
    static func run(space: Space) -> Bool {
        NSApp.runPhiAlert(configuration(space: space)) == .alertFirstButtonReturn
    }

    static func configuration(space: Space) -> PhiAlertAppKitConfiguration {
        PhiAlertAppKitConfiguration(
            title: String(
                format: NSLocalizedString("settings.spaces.deleteConfirmation.title", value: "Delete \u{201C}%@\u{201D}?", comment: "Title of the delete-Space confirmation"),
                space.name
            ),
            message: informativeText(
                pinnedTabScope: AccountController.shared.localDataAccount?.localStorage.pinStore.displayedScope,
                showsSyncedDevicesNote: SyncedDeletionNotice.appliesToSpace(space.spaceId)
            ),
            style: .critical,
            secondaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.spaces.deleteConfirmation.cancelButton", value: "Cancel", comment: "Cancel button"),
                response: .alertSecondButtonReturn
            ),
            primaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.spaces.deleteConfirmation.deleteButton", value: "Delete", comment: "Destructive button"),
                role: .primary,
                response: .alertFirstButtonReturn
            )
        )
    }

    static func informativeText(pinnedTabScope: PinnedTabScope?, showsSyncedDevicesNote: Bool) -> String {
        var text: String
        if pinnedTabScope == .space {
            text = NSLocalizedString("settings.spaces.deleteConfirmation.bookmarksPinsAndUndoLimit", value: "Bookmarks and pinned tabs belonging to this Space will also be removed. Undoing this action won’t restore open tabs.",
                comment: "Delete-Space confirmation when pinned tabs belong to the Space. Undo does not reopen pages."
            )
        } else {
            text = NSLocalizedString("settings.spaces.deleteConfirmation.bookmarksAndUndoLimit", value: "Bookmarks belonging to this Space will also be removed. Undoing this action won’t restore open tabs.",
                comment: "Delete-Space confirmation when pinned tabs are shared. Undo does not reopen pages."
            )
        }
        if showsSyncedDevicesNote {
            text += "\n\n" + NSLocalizedString("settings.spaces.deleteConfirmation.syncedDevicesNote", value: "This Space will also be deleted from your other synced devices.",
                comment: "Delete-Space confirmation - Extra sentence shown when sync is on and the Space syncs to the user's other devices"
            )
        }
        return text
    }
}

/// The single delete-Profile flow shared by Settings and the app menu (step R5,
/// docs/phi-data-core.md, "The user's deletion of a Profile (R5)"): the core's
/// preview, a refusal known then with its reason or the one confirmation that
/// lists the Profile's Spaces and what each holds, then the core's deletion
/// (`DataCoreProfileDeletions`), which deletes the Spaces first and the native
/// Profile last through the app's effect executors. Nothing here deletes a
/// native Profile.
@MainActor
enum ProfileDeletionFlow {
    /// Whether the Profile has an open deletion in the mounted store.
    static func isBeingDeleted(_ profileId: String) -> Bool {
        AccountController.shared.localDataAccount?.dataCore.profileDeletions.open.contains(profileId) ?? false
    }

    static var beingDeletedLabel: String {
        NSLocalizedString("settings.profiles.beingDeletedStatus", value: "Being deleted",
                          comment: "Profiles settings - tag for a profile whose deletion is open")
    }

    static func confirmAndDelete(_ profile: PhiBrowserProfile) {
        guard profile.profileId != LocalStore.defaultProfileId else { return }
        guard let core = AccountController.shared.localDataAccount?.dataCore,
              let session = core.readModel?.session else {
            presentFailure(DataCoreProfileDeletionText.message(.unavailable, spaceName: { $0 }) ?? "")
            return
        }
        let deletions = core.profileDeletions
        Task { @MainActor in
            let preview: Phi_Host_V1_ProfileDeletionPreview
            do {
                preview = try await deletions.preview(profile.profileId, works: session)
            } catch {
                presentFailure(DataCoreProfileDeletionText.message(.failed, spaceName: { $0 }) ?? "")
                return
            }
            let names = Dictionary(preview.spaces.map { ($0.space, $0.name) }, uniquingKeysWith: { first, _ in first })
            let spaceName = { (id: String) in names[id].flatMap { $0.isEmpty ? nil : $0 } ?? id }
            // A refusal that the core knows now is shown instead of the
            // confirmation.
            guard preview.refusal == .unspecified else {
                presentFailure(DataCoreProfileDeletionText.refusal(
                    preview.refusal, space: preview.refusedSpace.isEmpty ? nil : spaceName(preview.refusedSpace)))
                return
            }
            let alert = NSAlert()
            alert.messageText = String(
                format: NSLocalizedString("settings.profiles.deleteConfirmation.title", value: "Delete profile \u{201C}%@\u{201D}?", comment: "Title of the delete-profile confirmation"),
                profile.displayName
            )
            alert.informativeText = DataCoreProfileDeletionText.summary(preview) + "\n\n"
                + informativeText(showsSyncedDevicesNote: SyncedDeletionNotice.appliesToProfile(profile.profileId),
                                  showsNotDrainedWarning: false)
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("settings.profiles.deleteConfirmation.deleteButton", value: "Delete", comment: "Destructive button"))
            alert.addButton(withTitle: NSLocalizedString("settings.profiles.deleteConfirmation.cancelButton", value: "Cancel", comment: "Cancel button"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            var answer = await deletions.delete(profile.profileId, spaces: preview.spaces.map(\.space),
                                                open: preview.hasOpen ? preview.open : nil, works: session)
            // "Still open": Try again sends the same work.
            while answer == .unresolved || answer == .unavailable,
                  retry(DataCoreProfileDeletionText.message(answer, spaceName: spaceName) ?? "") {
                answer = await deletions.retry(profile.profileId, works: session)
            }
            if answer != .unresolved, answer != .unavailable,
               let message = DataCoreProfileDeletionText.message(answer, spaceName: spaceName) {
                presentFailure(message)
            }
            ProfileManager.shared.refresh()
        }
    }

    /// The alert of an open deletion with Try again; whether the user chose it.
    private static func retry(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("settings.profiles.deleteFailure.title", value: "Couldn't delete profile", comment: "Title of the profile-delete error")
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("sync.setup.tryAgain", value: "Try again", comment: "Sync setup - retry button"))
        alert.addButton(withTitle: NSLocalizedString("settings.profiles.deleteConfirmation.cancelButton", value: "Cancel", comment: "Cancel button"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The not-yet-drained warning (§9.4) is about this Mac's view of the account's
    /// Spaces, so it needs the Mac to be syncing them: the Spaces feature on, an
    /// account, and this Mac paired. `paired` stays true while the key is merely
    /// locked or the Mac is offline, so the fail-open warning still shows there.
    static func showsNotDrainedWarning(spacesEnabled: Bool, loggedIn: Bool, paired: Bool, drained: Bool) -> Bool {
        spacesEnabled && loggedIn && paired && !drained
    }

    static func informativeText(showsSyncedDevicesNote: Bool, showsNotDrainedWarning: Bool) -> String {
        var text = NSLocalizedString("settings.profiles.deleteConfirmation.browserDataAndChats", value: "Cookies, history, extensions, and other browser data in this profile will be permanently removed. Conversations will be kept in Phi Chat under Uncategorized. If AI is disabled or unavailable, conversations will be moved when AI is enabled and available again.",
            comment: "Profiles settings - Profile deletion confirmation distinguishing permanently removed browser data from retained conversations and explaining deferred organization while AI is unavailable"
        )
        if showsSyncedDevicesNote {
            text += "\n\n" + NSLocalizedString("settings.profiles.deleteConfirmation.syncedDevicesNote", value: "This profile will also be deleted from your other synced devices.",
                comment: "Delete-profile confirmation - Extra sentence shown when sync is on and the profile syncs to the user's other devices"
            )
        }
        if showsNotDrainedWarning {
            text += "\n\n" + NSLocalizedString(
                "This Mac hasn’t finished syncing the Spaces in your account yet. After you delete this profile, Spaces on your other devices that use it may not open.",
                comment: "Extra warning shown when the account's Spaces have not been synced yet"
            )
        }
        return text
    }

    /// Failure reason shown when the deletion cannot be recorded for sync, so
    /// the other devices would never learn about it. `ProfileManager` reports it
    /// as `ProfileDeletionFailure.sync(.intentNotSaved)`.
    static var syncRecordFailedMessage: String {
        NSLocalizedString("profiles.delete.syncRecordFailed", value: "Could not save the sync deletion record. Please try again.",
            comment: "Delete-profile error - Reason shown when the profile could not be deleted because its deletion could not be saved for sync to the user's other devices"
        )
    }

    private static func presentFailure(_ reason: String) {
        let configuration = PhiAlertAppKitConfiguration(
            title: NSLocalizedString("settings.profiles.deleteFailure.title", value: "Couldn't delete profile", comment: "Title of the profile-delete error"),
            message: reason,
            icon: .phiAlertIcon,
            primaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.profiles.deleteFailure.dismissButton", value: "OK", comment: "Profiles settings - Button dismissing the error shown when a profile couldn't be deleted"),
                role: .primary,
                response: .alertFirstButtonReturn
            )
        )
        _ = NSApp.runPhiAlert(configuration)
    }
}
