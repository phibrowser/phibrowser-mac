// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit
import Combine

/// Settings pane content for managing Chromium profiles, laid out master-detail:
/// the profile list on the left (with a +/−/✎ toolbar) and the selected
/// profile's browser settings on the right (`ProfileDetailSettingsView`).
/// Profile lifecycle routes through `ProfileManager`; `SpaceManager` is observed
/// for each profile's Space count and the delete guard. Renaming happens in the
/// row itself (`InlineRenameField`): the pencil, a double-click, or Enter on the
/// selected row starts it. Agent profiles (`ProfileManager.agentProfiles`) are
/// hidden until the eye button in the toolbar reveals them in their own
/// section; they can then be inspected, renamed, and deleted like any other.
struct ProfilesSettingsView: View {
    @ObservedObject private var spaceManager = SpaceManager.shared
    @ObservedObject private var profileManager = ProfileManager.shared

    @State private var selectedProfileId: String?
    /// Whether the list shows the agent profiles section. Off each time the
    /// pane opens: agent profiles are hidden unless the user asks.
    @State private var showsAgentProfiles = false
    @State private var conversionFailed = false
    @State private var conversionFailureMessage = ""
    /// The mounted store's Profile rows, so that a card redraws when its row
    /// changes (`inAccount` after a registration or a conversion).
    @StateObject private var coreRows = DataCoreProfileRowsWatch()
    /// The profile whose name is being edited in place, and the field's text.
    @State private var renamingProfileId: String?
    @State private var renameDraft = ""
    /// Gives the list the keyboard each time the pane is shown.
    @ObservedObject var listFocus: SettingsListFocus
    @FocusState private var focusedListGeneration: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            profileListPanel
                // Fixed, and narrower than the Spaces pane's 280 list: profile
                // rows carry less content, and the detail column needs the room.
                .frame(width: 240)
                .frame(maxHeight: .infinity)
            detailPanel
                .frame(maxHeight: .infinity, alignment: .top)
        }
        .padding(.vertical, 36)
        .padding(.horizontal, 36)
        .onAppear {
            coreRows.follow(AccountController.shared.localDataAccount?.dataCore)
            profileManager.refresh()
            if selectedProfileId == nil { selectInitialProfile() }
        }
        // Keep the selection valid as the profile list changes (create/delete,
        // or the agent section being hidden).
        .onChange(of: visibleProfiles.map(\.profileId)) { ids in
            if let sel = selectedProfileId, ids.contains(sel) { return }
            selectInitialProfile()
        }
    }

    // MARK: - Left: profile list

    private var profileListPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text(NSLocalizedString("settings.profiles.listTitle", value: "Your Profiles", comment: "Profiles settings - list header"))
                    .font(.system(size: 12))
                    .themedForeground(.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            SettingsRowDivider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(profileManager.userAssignableProfiles) { profile in
                            profileListRow(profile)
                                .id(profile.profileId)
                        }
                        if showsAgentProfiles, !profileManager.agentProfiles.isEmpty {
                            agentSectionHeader
                            ForEach(profileManager.agentProfiles) { profile in
                                profileListRow(profile)
                                    .id(profile.profileId)
                            }
                        }
                    }
                    .padding(6)
                }
                // Finder-style list keys: Enter renames the selected profile,
                // the arrows move the selection. The rename field consumes
                // these itself while it is editing.
                .focusable()
                .focusEffectDisabled()
                .focused($focusedListGeneration, equals: listFocus.generation)
                .onChange(of: listFocus.generation) { _, generation in
                    focusedListGeneration = generation
                }
                .onKeyPress(.return) {
                    guard renamingProfileId == nil, let profile = selectedProfile else { return .ignored }
                    beginRename(profile)
                    return .handled
                }
                .onKeyPress(.upArrow) { moveSelection(by: -1, proxy: proxy) }
                .onKeyPress(.downArrow) { moveSelection(by: 1, proxy: proxy) }
            }

            SettingsRowDivider()

            HStack(spacing: 0) {
                newProfileMenu
                toolbarDivider
                toolbarButton(systemName: "minus",
                              help: NSLocalizedString("settings.profiles.deleteButtonTooltip", value: "Delete selected profile", comment: "Profiles settings - delete profile tooltip"),
                              disabled: !canDeleteSelected,
                              action: deleteSelected)
                toolbarDivider
                toolbarButton(systemName: "pencil",
                              help: NSLocalizedString("settings.profiles.renameButtonTooltip", value: "Rename selected profile", comment: "Profiles settings - rename profile tooltip"),
                              disabled: selectedProfile == nil,
                              action: renameSelected)
                Spacer()
                toolbarDivider
                toolbarButton(systemName: showsAgentProfiles ? "eye.slash" : "eye",
                              help: agentProfilesToggleTitle,
                              disabled: profileManager.agentProfiles.isEmpty && !showsAgentProfiles,
                              action: { showsAgentProfiles.toggle() })
                    // The icon alone reads as "Show"/"Hide" to VoiceOver.
                    .accessibilityLabel(agentProfilesToggleTitle)
            }
            .frame(height: 34)
        }
        .settingsCardChrome()
    }

    private var agentProfilesToggleTitle: String {
        showsAgentProfiles
            ? NSLocalizedString("settings.profiles.hideAgentProfilesTooltip", value: "Hide agent profiles",
                                comment: "Profiles settings - tooltip of the toolbar button that hides the agent profiles section")
            : NSLocalizedString("settings.profiles.showAgentProfilesTooltip", value: "Show agent profiles",
                                comment: "Profiles settings - tooltip of the toolbar button that shows the profiles agents created for their own work")
    }

    private var agentSectionHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(NSLocalizedString("settings.profiles.agentSectionTitle", value: "Agent Profiles",
                                   comment: "Profiles settings - header of the list section with the profiles agents use, shown after the user's own profiles"))
                .font(.system(size: 12))
                .themedForeground(.textSecondary)
            Text(NSLocalizedString("settings.profiles.agentSectionHint", value: "Used by agents for their own browsing. Hidden from your profile lists.",
                                   comment: "Profiles settings - explanation under the Agent Profiles section header"))
                .font(.system(size: 11))
                .themedForeground(.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func profileListRow(_ profile: PhiBrowserProfile) -> some View {
        if renamingProfileId == profile.profileId {
            profileRenameRow(profile)
        } else {
            profileDisplayRow(profile)
        }
    }

    private func profileDisplayRow(_ profile: PhiBrowserProfile) -> some View {
        let isSelected = profile.profileId == selectedProfileId
        return Button {
            select(profile.profileId)
        } label: {
            HStack(spacing: 6) {
                Text(profile.displayName)
                    .font(.system(size: 13))
                    .themedForeground(.textPrimary)
                    .lineLimit(1)
                profileRowTrailing(profile)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Simultaneous, so the single click still selects at once with no
        // double-click delay.
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename(profile) })
    }

    private func profileRenameRow(_ profile: PhiBrowserProfile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                InlineRenameField(
                    initialText: profile.displayName,
                    onTextChange: { renameDraft = $0 },
                    onSubmit: { commitRename(profile, text: $0) },
                    onCancel: { endRename(profile.profileId) }
                )
                .frame(maxWidth: .infinity)
                profileRowTrailing(profile)
            }
            if let error = renameError(for: profile) {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func profileRowTrailing(_ profile: PhiBrowserProfile) -> some View {
        let count = spaceManager.spaces.filter { $0.profileId == profile.profileId }.count
        if profile.profileId == LocalStore.defaultProfileId {
            SettingsDefaultBadge()
        }
        Spacer(minLength: 4)
        Text(ProfileDeletionFlow.isBeingDeleted(profile.profileId)
             ? ProfileDeletionFlow.beingDeletedLabel
             : Self.spaceUsageLabel(count))
            .font(.system(size: 11))
            .themedForeground(.textSecondary)
    }

    private func toolbarButton(systemName: String,
                               help: String,
                               disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        // Deferred past SwiftUI's action dispatch: these actions run a
        // synchronous Phi alert, and SwiftUI holds back the alert's own button
        // actions until the action that opened it returns, which would leave
        // the alert unanswerable (PHI-2455).
        Button(action: { DispatchQueue.main.async(execute: action) }) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.primary.opacity(0.7))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    /// The "+" toolbar control. A profile created as an agent profile is
    /// marked before it is ever published as a user profile, so sync never
    /// registers it (PHI-2627).
    private var newProfileMenu: some View {
        // Actions deferred for the same reason as `toolbarButton` (PHI-2455).
        Menu {
            Button(NSLocalizedString("settings.profiles.newProfileMenuItem", value: "New Profile…", comment: "Profiles settings - new profile menu item that creates a profile for the user's Spaces")) {
                DispatchQueue.main.async { newProfile(agentOnly: false) }
            }
            Button(NSLocalizedString("settings.profiles.newAgentProfileMenuItem", value: "New Agent Profile…", comment: "Profiles settings - new profile menu item that creates a profile for agent browsing")) {
                DispatchQueue.main.async { newProfile(agentOnly: true) }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.7))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 34, height: 34)
        .help(NSLocalizedString("settings.profiles.newButtonTooltip", value: "New profile", comment: "Profiles settings - new profile tooltip"))
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color(.separatorColor))
            .frame(width: 1, height: 20)
    }

    // MARK: - Right: per-profile settings

    @ViewBuilder
    private var detailPanel: some View {
        if let profileId = selectedProfileId {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ProfileDetailSettingsView(profileId: profileId)
                    if let profile = selectedProfile,
                       profileId != LocalStore.defaultProfileId {
                        profileConversionCard(profile)
                    }
                }
                .alert(NSLocalizedString("settings.profiles.agentConversion.failedTitle", value: "Couldn't change profile type", comment: "Profiles settings - profile conversion failure title"),
                       isPresented: $conversionFailed) {
                    Button(NSLocalizedString("settings.profiles.agentConversion.dismissButton", value: "OK", comment: "Profiles settings - dismisses the profile conversion error"), role: .cancel) {}
                } message: {
                    Text(conversionFailureMessage)
                }
            }
        } else {
            Text(NSLocalizedString("settings.profiles.details.emptyPlaceholder", value: "Select a profile to view its settings.",
                                   comment: "Profiles settings - empty detail placeholder"))
                .font(.system(size: 13))
                .themedForeground(.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func profileConversionCard(_ profile: PhiBrowserProfile) -> some View {
        let agentOnly = isAgentProfile(profile)
        // A profile sync has registered becomes an agent profile only by
        // leaving the account; say so before the user clicks.
        let synced = !agentOnly && isSyncedProfile(profile)
        let description = agentOnly
            ? NSLocalizedString("settings.profiles.userConversion.description", value: "Show this profile in your profile lists and make it available for your Spaces.", comment: "Profiles settings - explanation of converting an agent profile to a user profile")
            : synced
            ? NSLocalizedString("settings.profiles.agentConversion.syncedDescription", value: "Hide this profile from your profile lists and use it for agent browsing. It will be removed from sync and deleted from your other synced devices.", comment: "Profiles settings - explanation of converting a synced profile to agent-only, which removes it from the user's other synced devices")
            : NSLocalizedString("settings.profiles.agentConversion.description", value: "Hide this profile from your profile lists and use it for agent browsing.", comment: "Profiles settings - explanation of converting a profile to agent-only")
        let title = agentOnly
            ? NSLocalizedString("settings.profiles.userConversion.button", value: "Mark as User Profile", comment: "Profiles settings - converts the selected agent profile to a user profile")
            : NSLocalizedString("settings.profiles.agentConversion.button", value: "Mark as Agent Profile", comment: "Profiles settings - converts the selected profile to agent-only")
        return SettingsDetailCard {
            SettingsDetailRow(description) {
                // Deferred: a synced profile asks for confirmation in a
                // synchronous Phi alert, which SwiftUI's action dispatch would
                // leave unanswerable (PHI-2455).
                Button(title) {
                    DispatchQueue.main.async { convert(profile, toAgentOnly: !agentOnly) }
                }
            }
        }
    }

    private func convert(_ profile: PhiBrowserProfile, toAgentOnly agentOnly: Bool) {
        Task { @MainActor in
            var error = await profileManager.setProfileAgentOnly(profile.profileId, agentOnly: agentOnly)
            if error == "profile_synced" {
                guard Self.confirmRemovalFromAccount(profile) else { return }
                error = await profileManager.setProfileAgentOnly(profile.profileId, agentOnly: agentOnly,
                                                                 removingFromAccount: true)
            }
            showConversionResult(error, toAgentOnly: agentOnly)
        }
    }

    private func showConversionResult(_ error: String?, toAgentOnly agentOnly: Bool) {
        guard let error else {
            if agentOnly { showsAgentProfiles = true }
            return
        }
        switch error {
        case "invalid_or_duplicate_name":
            conversionFailureMessage = NSLocalizedString("settings.profiles.userConversion.nameRequired", value: "Rename this profile to a unique, non-reserved name first.", comment: "Profiles settings - a converted user profile needs an available, non-reserved name")
        case "profile_in_use":
            conversionFailureMessage = NSLocalizedString("settings.profiles.conversion.inUse", value: "This profile is in use. Close agent windows and remove any Spaces using it before changing its type.", comment: "Profiles settings - conversion refused while a Space or agent window uses the profile")
        case "profile_syncing":
            conversionFailureMessage = NSLocalizedString("settings.profiles.conversion.syncing", value: "Sync is still updating this profile. Please try again in a moment.", comment: "Profiles settings - conversion refused while sync is still registering the profile, catching up with the account, or removing the profile from it")
        case "sync_record_failed":
            conversionFailureMessage = ProfileDeletionFlow.syncRecordFailedMessage
        default:
            conversionFailureMessage = NSLocalizedString("settings.profiles.conversion.unavailable", value: "The profile is unavailable. Please try again.", comment: "Profiles settings - profile conversion could not find an eligible profile")
        }
        conversionFailed = true
    }

    /// Asks before a synced profile leaves the account: its copies on the
    /// user's other synced devices are deleted.
    private static func confirmRemovalFromAccount(_ profile: PhiBrowserProfile) -> Bool {
        let configuration = PhiAlertAppKitConfiguration(
            title: String(
                format: NSLocalizedString("settings.profiles.agentConversion.removeFromSyncTitle", value: "Remove \u{201C}%@\u{201D} from sync?", comment: "Title of the confirmation shown before a synced profile is converted to an agent profile; the argument is the profile name"),
                profile.displayName
            ),
            message: NSLocalizedString("settings.profiles.agentConversion.removeFromSyncMessage", value: "Agent profiles don’t sync. This profile will be removed from your account and deleted from your other synced devices, including its browser data there. On this Mac, it stays as an agent profile with its data.", comment: "Body of the confirmation shown before a synced profile is converted to an agent profile"),
            style: .critical,
            secondaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.profiles.agentConversion.removeFromSyncCancelButton", value: "Cancel", comment: "Cancel button of the confirmation shown before a synced profile is converted to an agent profile"),
                response: .alertSecondButtonReturn
            ),
            primaryAction: PhiAlertAppKitAction(
                NSLocalizedString("settings.profiles.agentConversion.removeFromSyncConfirmButton", value: "Remove and Mark as Agent Profile", comment: "Confirm button that removes a synced profile from sync and converts it to an agent profile"),
                role: .primary,
                response: .alertFirstButtonReturn
            )
        )
        return NSApp.runPhiAlert(configuration) == .alertFirstButtonReturn
    }

    /// Whether the profile is in the account: the mounted store maps it to
    /// an account Profile (core ABI 1.71, `ProfileRow.in_account`), as the
    /// observed rows say. The guest's store and a store that is not mounted
    /// say no; the core's answer to the conversion decides in any case.
    private func isSyncedProfile(_ profile: PhiBrowserProfile) -> Bool {
        coreRows.rows[profile.profileId]?.inAccount == true
    }

    // MARK: - Selection

    /// The rows the list shows, in order: the user's profiles, then the agent
    /// profiles while their section is revealed.
    private var visibleProfiles: [PhiBrowserProfile] {
        showsAgentProfiles
            ? profileManager.userAssignableProfiles + profileManager.agentProfiles
            : profileManager.userAssignableProfiles
    }

    private var selectedProfile: PhiBrowserProfile? {
        guard let id = selectedProfileId else { return nil }
        return visibleProfiles.first(where: { $0.profileId == id })
    }

    private func isAgentProfile(_ profile: PhiBrowserProfile) -> Bool {
        PhiPreferences.AgentSpaces.isAgentProfile(profileId: profile.profileId,
                                                  displayName: profile.displayName)
    }

    private var canDeleteSelected: Bool {
        // Step R5 (docs/phi-data-core.md): the core deletes the Profile's
        // Spaces with it and names every refusal in the preview, so a Profile
        // in use by a Space is deletable; only the default Profile is not.
        guard let profile = selectedProfile,
              profile.profileId != LocalStore.defaultProfileId else { return false }
        // An agent profile can also back an open shadow window, which is not a
        // Space.
        if isAgentProfile(profile),
           AgentSpaceManager.shared.shadowWindowsByTaskId.values.contains(where: {
               $0.profileId == profile.profileId
           }) {
            return false
        }
        return true
    }

    private func selectInitialProfile() {
        let preferred = profileManager.userAssignableProfiles.first(where: { $0.profileId == LocalStore.defaultProfileId })
            ?? profileManager.userAssignableProfiles.first
        if let profile = preferred {
            select(profile.profileId)
        } else {
            selectedProfileId = nil
        }
    }

    private func select(_ profileId: String) {
        // Selecting another row cancels an edit in progress.
        if renamingProfileId != profileId { renamingProfileId = nil }
        selectedProfileId = profileId
        focusedListGeneration = listFocus.generation
    }

    private func moveSelection(by offset: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard renamingProfileId == nil else { return .ignored }
        let ids = visibleProfiles.map(\.profileId)
        guard !ids.isEmpty else { return .ignored }
        let current = selectedProfileId.flatMap { ids.firstIndex(of: $0) } ?? (offset > 0 ? -1 : ids.count)
        let next = min(max(current + offset, 0), ids.count - 1)
        select(ids[next])
        proxy.scrollTo(ids[next])
        return .handled
    }

    // MARK: - Helpers

    static func spaceUsageLabel(_ count: Int) -> String {
        count == 0
            ? NSLocalizedString("settings.profiles.unusedStatus", value: "Not used", comment: "Profiles settings - tag for a profile with no Spaces")
            : spaceCountLabel(count)
    }

    static func spaceCountLabel(_ count: Int, bundle: Bundle = .main) -> String {
        String.localizedStringWithFormat(
            NSLocalizedString(
                "settings.profiles.boundSpaceCount",
                bundle: bundle,
                value: "%d Spaces",
                comment: "Profiles settings - Number of Spaces bound to a profile; %d is the number of Spaces"
            ),
            count
        )
    }

    // MARK: - Actions

    private func deleteSelected() {
        guard let profile = selectedProfile else { return }
        deleteProfile(profile)
    }

    private func renameSelected() {
        guard let profile = selectedProfile else { return }
        beginRename(profile)
    }

    private func newProfile(agentOnly: Bool) {
        guard let name = ProfileNameFieldValidator.presentCreate(agentOnly: agentOnly) else { return }
        let created: (String?) -> Void = { newId in
            guard let newId else { return }
            // An agent profile is listed only while its section is revealed.
            if agentOnly { showsAgentProfiles = true }
            select(newId)
        }
        // A user's profile is made through the data core (`addProfile`); an
        // agent profile on the device, marked before it is published, so the
        // store keeps it device-only (docs/phi-data-core.md, "Device-only
        // Profiles").
        if agentOnly {
            profileManager.createProfile(displayName: name, agentOnly: true, completion: created)
        } else {
            profileManager.addProfile(displayName: name, completion: created)
        }
    }

    // MARK: - Rename in place

    private func beginRename(_ profile: PhiBrowserProfile) {
        // Pull the latest profile list before the duplicate check reads it (see
        // `ProfileNameFieldValidator.presentCreate`); refresh() is sync.
        profileManager.refresh()
        selectedProfileId = profile.profileId
        renameDraft = profile.displayName
        renamingProfileId = profile.profileId
    }

    /// Ends the edit of `profileId` only: a field torn down because another
    /// row started editing must not end that row's edit.
    private func endRename(_ profileId: String) {
        guard renamingProfileId == profileId else { return }
        renamingProfileId = nil
        focusedListGeneration = listFocus.generation
    }

    /// The inline red message under the field: only a duplicate shows one. An
    /// empty name shows nothing, it just can't be saved.
    private func renameError(for profile: PhiBrowserProfile) -> String? {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              profileManager.displayNameExists(trimmed, excluding: profile.profileId,
                                               includingAgentProfiles: isAgentProfile(profile)) else { return nil }
        return ProfileNameFieldValidator.duplicateNameMessage
    }

    /// Enter in the field. Returns false, keeping the field open, while the
    /// name is empty or a duplicate; `ProfileManager` re-checks uniqueness.
    private func commitRename(_ profile: PhiBrowserProfile, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !profileManager.displayNameExists(trimmed, excluding: profile.profileId,
                                                includingAgentProfiles: isAgentProfile(profile)) else { return false }
        endRename(profile.profileId)
        guard trimmed != profile.displayName else { return true }
        profileManager.renameLocalProfile(profile.profileId, to: trimmed) { success, error in
            if !success {
                let configuration = PhiAlertAppKitConfiguration(
                    title: NSLocalizedString("settings.profiles.renameFailure.title", value: "Couldn't rename profile", comment: "Title of the profile-rename error"),
                    message: error ?? NSLocalizedString("settings.profiles.renameFailure.unknownError", value: "Unknown error", comment: "Fallback profile-rename error reason"),
                    icon: .phiAlertIcon,
                    primaryAction: PhiAlertAppKitAction(
                        NSLocalizedString("settings.profiles.renameFailure.dismissButton", value: "OK", comment: "Profiles settings - Button dismissing the error shown when a profile couldn't be renamed"),
                        role: .primary,
                        response: .alertFirstButtonReturn
                    )
                )
                _ = NSApp.runPhiAlert(configuration)
            }
        }
        return true
    }

    private func deleteProfile(_ profile: PhiBrowserProfile) {
        ProfileDeletionFlow.confirmAndDelete(profile)
    }
}

/// The new-profile name prompt shared by every create entry point (Phi menu /
/// Profiles settings / create-Space); renaming happens in place in the Profiles
/// settings list. The confirm button stays disabled until the trimmed name is
/// non-empty and unique, and a duplicate shows an inline message under the
/// field. An empty field just disables confirm — no message until the user
/// types a duplicate.
@MainActor
enum ProfileNameFieldValidator {
    /// The inline message for a name another profile already uses — shown by
    /// this prompt and by the in-place rename in Profiles settings.
    static var duplicateNameMessage: String {
        NSLocalizedString("settings.profiles.nameField.duplicateError", value: "A profile with this name already exists.",
            comment: "Validation shown when a new or renamed profile name duplicates an existing profile")
    }

    /// Presents the new-profile name alert modally and returns the confirmed,
    /// trimmed name — or nil if the user cancelled. `ProfileManager` re-checks
    /// uniqueness at submit time.
    /// `agentOnly` names a new agent profile: its name must be unique among
    /// agent profiles too, matching `ProfileManager.createProfile`.
    static func presentCreate(agentOnly: Bool = false) -> String? {
        // Pull the latest profile list before the live validation reads it: the
        // singleton can still be empty if it was first touched before the
        // Chromium bridge came up, which would let an existing name pass the
        // inline check and then fail silently at submit time. refresh() is sync.
        ProfileManager.shared.refresh()
        let title = agentOnly
            ? NSLocalizedString("settings.profiles.createAgentDialog.title", value: "New Agent Profile", comment: "Title of the create-agent-profile dialog")
            : NSLocalizedString("settings.profiles.createDialog.title", value: "New Profile", comment: "Title of the create-profile dialog")
        let message = agentOnly
            ? NSLocalizedString("settings.profiles.createAgentDialog.message", value: "Enter a name for the new agent profile. Agents use it for their own browsing. It is hidden from your profile lists and does not sync.",
                comment: "Body of the create-agent-profile dialog")
            : NSLocalizedString("settings.profiles.createDialog.message", value: "Enter a name for the new profile. Each profile has its own cookies, history, and extensions.",
                comment: "Body of the create-profile dialog")
        let name = NSApp.runPhiTextInputAlert(
            title: title,
            message: message,
            placeholder: NSLocalizedString("settings.profiles.nameField.placeholder", value: "Profile name", comment: "Placeholder for the profile-name field"),
            confirmTitle: NSLocalizedString("settings.profiles.createDialog.createButton", value: "Create", comment: "Create button"),
            cancelTitle: NSLocalizedString("settings.profiles.createDialog.cancelButton", value: "Cancel", comment: "Cancel button"),
            validate: { validateNewName($0, agentOnly: agentOnly) }
        )
        return name?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validateNewName(_ text: String, agentOnly: Bool) -> PhiTextInputValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .invalid(message: nil)
        }
        if ProfileManager.shared.displayNameExists(trimmed, excluding: nil, includingAgentProfiles: agentOnly) {
            return .invalid(message: duplicateNameMessage)
        }
        return .valid
    }
}

/// The Profile rows of an account's mounted store for the Profiles pane
/// (`DataCoreProfileRows`): published on the main thread whenever the store's
/// Profiles change, empty without a mounted store.
final class DataCoreProfileRowsWatch: ObservableObject {
    @Published private(set) var rows: [String: DataCoreProfileValue] = [:]
    private weak var followed: AccountDataCore?
    private var subscription: AnyCancellable?

    /// Follows the read models of `core`, the bound account's; again only
    /// when the account changed.
    func follow(_ core: AccountDataCore?) {
        guard core !== followed || (core != nil) != (subscription != nil) else { return }
        followed = core
        guard let core else {
            subscription = nil
            rows = [:]
            return
        }
        // `readModels` and the models publish on the main thread, so the
        // current rows are here before the pane draws.
        subscription = DataCoreProfileRows.updates(models: core.readModels.eraseToAnyPublisher())
            .sink { [weak self] list in
                self?.rows = Dictionary((list?.profiles ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
    }
}
