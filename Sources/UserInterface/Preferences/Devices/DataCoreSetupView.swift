// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PhiDataCore
import SwiftUI

/// The pages of the setup over the core (steps A3 and A5, docs/phi-data-core.md,
/// "The first-time setup" and "Joining an account"). The wording is the legacy
/// key layer's and pairing wizard's where a page means the same (their catalog
/// keys); the legacy views and view models are not used. The recovery code of
/// new keys is only in the `.recoveryCode` page of `DataCoreSetupFlow` and in
/// this view's `Text` while that page shows; a typed code is in `typed` until
/// it is sent, cleared at Submit, Back and Cancel.
struct DataCoreSetupView: View {
    @ObservedObject var flow: DataCoreSetupFlow
    let onClose: () -> Void

    @State private var typed = ""
    @State private var justCopied = false

    var body: some View {
        VStack(spacing: 20) {
            content
            HStack {
                Spacer()
                if flow.page == .done || Self.isCancelled(flow.page) {
                    Button(NSLocalizedString("sync.core.setup.close", value: "Done",
                                             comment: "Sync setup - button that closes the finished setup")) {
                        onClose()
                    }
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button(NSLocalizedString("sync.core.setup.cancel", value: "Cancel",
                                             comment: "Sync setup - button that leaves the setup")) {
                        typed = ""
                        Task { if await flow.cancel() { onClose() } }
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(32)
        .frame(width: 560)
    }

    private static func isCancelled(_ page: DataCoreSetupPage) -> Bool {
        if case .cancelled = page { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch flow.page {
        case .checking, .working:
            ProgressView().padding(32)
        case .introduction:
            page(NSLocalizedString("sync.setup.title", value: "Set up sync", comment: "Sync setup introduction title"),
                 NSLocalizedString("sync.core.setup.introduction",
                                   value: "Bring your Spaces, bookmarks, pinned tabs and settings to your other devices. First you save a recovery code.",
                                   comment: "Sync setup - introduction of the setup of an account without sync keys")) {
                Button(NSLocalizedString("sync.setup.continue", value: "Continue", comment: "Start sync setup")) {
                    Task { await flow.begin() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        case .recoveryCode(let code):
            recoveryCodePage(code)
        case .confirmCode(let wrongCode, let canShowAgain):
            confirmPage(wrongCode: wrongCode, canShowAgain: canShowAgain)
        case .joinNotice:
            page(NSLocalizedString("sync.core.join.notice.title", value: "This is a pre-release version",
                                   comment: "Sync setup - title of the notice before this Mac joins an account"),
                 NSLocalizedString("sync.core.join.notice.message",
                                   value: "Your account is already set up for sync on another device. This version of Phi is a pre-release: use it only with a test account, not with the account that holds your everyday data.",
                                   comment: "Sync setup - notice before this Mac joins an account; removed at the release")) {
                Button(NSLocalizedString("sync.setup.continue", value: "Continue", comment: "Start sync setup")) {
                    flow.noticeAccepted()
                }
                .buttonStyle(.borderedProminent)
            }
        case .joinCode(let wrongCode):
            joinPage(wrongCode: wrongCode)
        case .pairing(let step, let note):
            if let draft = flow.pairing {
                DataCorePairingPages(flow: flow, draft: draft, step: step, note: note)
            } else {
                ProgressView().padding(32)
            }
        case .done:
            page(NSLocalizedString("sync.core.setup.done.title", value: "Sync is set up",
                                   comment: "Sync setup - title when this Mac's setup is finished"),
                 NSLocalizedString("sync.core.setup.done.message",
                                   value: "This Mac now syncs with your account.",
                                   comment: "Sync setup - message when this Mac's setup is finished")) { EmptyView() }
        case .cancelled(let deviceStays):
            page(NSLocalizedString("sync.core.join.cancelled.title", value: "Setup was cancelled",
                                   comment: "Sync setup - title after this Mac's join was cancelled"),
                 deviceStays
                 ? NSLocalizedString("sync.core.join.cancelled.deviceStays",
                                     value: "This Mac doesn’t sync. It still appears in your account’s list of devices; this version can’t remove it from there yet.",
                                     comment: "Sync setup - after a cancelled join whose device the service keeps")
                 : NSLocalizedString("sync.core.join.cancelled.message",
                                     value: "This Mac doesn’t sync. Nothing was changed in your account.",
                                     comment: "Sync setup - after a cancelled join that left nothing at the service")) { EmptyView() }
        case .stop(let stop):
            page(NSLocalizedString("sync.core.setup.stop.title", value: "This Mac can’t be set up in this version yet",
                                   comment: "Sync setup - title when the setup needs a later version"),
                 Self.message(stop)) { EmptyView() }
        case .problem(let problem):
            page(NSLocalizedString("sync.setup.error.title", value: "Something went wrong",
                                   comment: "Sync setup - title of the error page"),
                 Self.message(problem)) {
                Button(NSLocalizedString("sync.setup.tryAgain", value: "Try again", comment: "Sync setup - retry button")) {
                    Task { await flow.retry() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func page<Actions: View>(_ title: String, _ message: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 20) {
            Text(title).font(.title2.bold()).themedForeground(.textPrimaryStrong)
            Text(message).font(.body).themedForeground(.textPrimary).multilineTextAlignment(.center)
            actions()
        }
    }

    private func recoveryCodePage(_ code: String) -> some View {
        VStack(spacing: 20) {
            Text(NSLocalizedString("sync.recovery.save.title", value: "Save your recovery code",
                                   comment: "Sync setup - title of the page that shows a new recovery code"))
                .font(.title2.bold())
                .themedForeground(.textPrimaryStrong)
            Text(NSLocalizedString("sync.recovery.save.oneTimeNotice",
                value: "This recovery code is shown only once. Save it somewhere safe. On the next screen, enter it to confirm you saved it before continuing sync setup.",
                comment: "Recovery code display - one-time visibility warning and required next-step verification"))
                .font(.body).themedForeground(.textPrimary).multilineTextAlignment(.center)
            Text(NSLocalizedString("sync.recovery.save.lossWarning",
                value: "If you lose this code and no Mac is still set up for sync, the sync data in your account cannot be recovered. You would have to reset sync and start over.",
                comment: "Recovery code display - warning about the consequence of losing the recovery code"))
                .font(.body).themedForeground(.textPrimaryStrong).multilineTextAlignment(.center)
            // Not selectable, as on the legacy page (its NSTextView tracking hang).
            Text(code)
                .font(.system(.title3, design: .monospaced))
                .padding()
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(8)
            // The user's own copy, as the legacy page offers it.
            Button(justCopied
                   ? NSLocalizedString("sync.recovery.save.copied", value: "Copied",
                                       comment: "Sync setup - copy button title right after the recovery code was copied")
                   : NSLocalizedString("sync.recovery.save.copy", value: "Copy",
                                       comment: "Sync setup - button that copies the recovery code")) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(code, forType: .string)
                justCopied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { justCopied = false }
            }
            .buttonStyle(.bordered)
            Button(NSLocalizedString("sync.recovery.save.confirm", value: "I've saved it",
                                     comment: "Sync setup - button confirming the user saved the recovery code")) {
                flow.codeSaved()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func codeField() -> some View {
        TextField(NSLocalizedString("sync.recovery.entry.placeholder", value: "Recovery code",
                                    comment: "Sync setup - placeholder of the recovery code text field"),
                  text: $typed)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .disableAutocorrection(true)
    }

    private var wrongCodeText: some View {
        Text(NSLocalizedString("sync.setup.invalidRecoveryCode", value: "Check your recovery code and try again.",
                               comment: "Sync recovery input rejected"))
            .font(.callout)
            .foregroundColor(.red)
    }

    private func confirmPage(wrongCode: Bool, canShowAgain: Bool) -> some View {
        VStack(spacing: 20) {
            Text(NSLocalizedString("sync.recovery.entry.confirmTitle", value: "Confirm your recovery code",
                                   comment: "Sync setup - title requiring re-entry of the saved recovery code"))
                .font(.title2.bold())
                .themedForeground(.textPrimaryStrong)
            Text(NSLocalizedString("sync.recovery.entry.confirmExplanation",
                value: "Enter the recovery code you just saved. Sync will stay off until you confirm the code and finish setup.",
                comment: "Sync setup - explanation of required recovery code verification"))
                .font(.body).themedForeground(.textPrimary).multilineTextAlignment(.center)
            codeField()
            if wrongCode { wrongCodeText }
            if canShowAgain {
                Text(NSLocalizedString("sync.recovery.entry.backHint",
                    value: "Didn’t save it? Go back and save it now. The code can’t be shown after this window is closed.",
                    comment: "Sync setup - hint on the recovery code confirmation page while the Back button can still re-display the code"))
                    .font(.callout).themedForeground(.textSecondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                if canShowAgain {
                    Button(NSLocalizedString("sync.recovery.entry.back", value: "Back",
                                             comment: "Sync setup - button on the recovery code confirmation page that returns to the recovery code display")) {
                        typed = ""
                        Task { await flow.showCodeAgain() }
                    }
                    .buttonStyle(.bordered)
                }
                Button(NSLocalizedString("sync.recovery.entry.submit", value: "Submit",
                                         comment: "Sync setup - button that submits the entered recovery code")) {
                    let code = typed
                    typed = ""
                    Task { await flow.confirm(code) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(typed.isEmpty)
            }
        }
    }

    private func joinPage(wrongCode: Bool) -> some View {
        VStack(spacing: 20) {
            Text(NSLocalizedString("sync.recovery.entry.title", value: "Enter your recovery code",
                                   comment: "Sync setup - title of the page for entering a recovery code"))
                .font(.title2.bold())
                .themedForeground(.textPrimaryStrong)
            Text(NSLocalizedString("sync.recovery.entry.explanation",
                value: "Enter the recovery code you saved when you set up sync on another device.",
                comment: "Sync setup - explanation on the page for entering a recovery code"))
                .font(.body).themedForeground(.textPrimary).multilineTextAlignment(.center)
            codeField()
            if wrongCode { wrongCodeText }
            Button(NSLocalizedString("sync.recovery.entry.submit", value: "Submit",
                                     comment: "Sync setup - button that submits the entered recovery code")) {
                let code = typed
                typed = ""
                Task { await flow.join(code) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(typed.isEmpty)
        }
    }

    private static func message(_ stop: DataCoreSetupStop) -> String {
        switch stop {
        case .revoked:
            NSLocalizedString("sync.core.setup.stop.revoked",
                value: "This Mac was removed from your account’s sync. This version can’t add it again yet. Nothing was changed.",
                comment: "Sync setup - stop page when the service removed this Mac from the account")
        }
    }

    private static func message(_ problem: DataCoreSetupProblem) -> String {
        switch problem {
        case .notSignedIn:
            NSLocalizedString("sync.setup.signInRequired", value: "Sign in again to continue setting up sync.",
                              comment: "Sync setup authentication expired")
        case .unavailable:
            NSLocalizedString("sync.setup.connectionFailed", value: "Couldn’t connect to sync. Check your connection and try again.",
                              comment: "Sync setup request failed")
        case .deviceKeyMissing, .deviceKeyChanged:
            NSLocalizedString("sync.core.setup.problem.deviceKey",
                value: "This Mac’s sync key isn’t available. Try again; if it keeps failing, restart Phi.",
                comment: "Sync setup - error when this Mac's private sync key is missing or changed")
        case .busy:
            NSLocalizedString("sync.core.setup.problem.busy", value: "Setup is still busy with an earlier step. Try again in a moment.",
                              comment: "Sync setup - error when another step of the setup still runs")
        case .profilesUnavailable:
            NSLocalizedString("sync.core.setup.problem.profiles", value: "Phi couldn’t read this Mac’s profiles yet. Try again in a moment.",
                              comment: "Sync setup - error when the profile list could not be read")
        case .profileUnresolved:
            NSLocalizedString("sync.core.setup.problem.profileUnresolved",
                value: "Phi couldn’t tell yet whether a new profile for your account was made on this Mac. Try again.",
                comment: "Sync setup - error when the outcome of a profile creation for the pairing is not known yet")
        case .failed:
            NSLocalizedString("sync.setup.saveFailed", value: "Couldn’t save sync setup on this device. Try again.",
                              comment: "Sync setup - local enrollment or recovery confirmation could not be saved")
        }
    }
}

/// The pages of a pairing with choices: Profiles, Spaces and the review of
/// what the chosen Spaces of the account overwrite. Each change of a row asks
/// the core to evaluate the choices (`DataCoreSetupFlow.choose`); Finish sends
/// exactly the rows.
private struct DataCorePairingPages: View {
    @ObservedObject var flow: DataCoreSetupFlow
    let draft: DataCorePairingDraft
    let step: DataCorePairingStep
    let note: DataCorePairingNote?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold()).themedForeground(.textPrimaryStrong)
            if let note { Text(Self.text(note)).font(.callout).foregroundColor(.orange) }
            if draft.view.skippedEntities > 0 {
                Text(NSLocalizedString("sync.core.pairing.skipped",
                    value: "Some of your account’s data couldn’t be read, so it isn’t listed here.",
                    comment: "Sync setup pairing - note when entities of the account could not be read"))
                    .font(.callout).themedForeground(.textSecondary)
            }
            ScrollView { rows.frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 280)
            HStack {
                if step != .profiles {
                    Button(NSLocalizedString("sync.recovery.entry.back", value: "Back",
                                             comment: "Sync setup - button on the recovery code confirmation page that returns to the recovery code display")) {
                        flow.pairingBack()
                    }
                }
                Spacer()
                if step == .review {
                    Button(NSLocalizedString("sync.pairing.finish", value: "Finish",
                                             comment: "Sync setup - button that applies the chosen matches")) {
                        Task { await flow.confirmPairing() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.options?.complete != true)
                } else {
                    Button(NSLocalizedString("sync.pairing.continue", value: "Continue",
                                             comment: "Sync setup - button that moves from profile matching to Space matching")) {
                        flow.pairingContinue()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var title: String {
        switch step {
        case .profiles:
            NSLocalizedString("sync.pairing.profiles.title", value: "Match your profiles",
                              comment: "Sync setup - title of the profile matching step")
        case .spaces:
            NSLocalizedString("sync.pairing.spaces.title", value: "Match your Spaces",
                              comment: "Sync setup - title of the Space matching step")
        case .review:
            NSLocalizedString("sync.core.pairing.review.title", value: "Review and finish",
                              comment: "Sync setup - title of the last pairing step")
        }
    }

    @ViewBuilder
    private var rows: some View {
        switch step {
        case .profiles: profileRows
        case .spaces: spaceRows
        case .review: reviewRows
        }
    }

    private func accountProfileName(_ id: String) -> String {
        guard let profile = draft.view.accountProfiles.first(where: { $0.id == id }), profile.hasName else {
            return NSLocalizedString("sync.core.pairing.unnamedProfile", value: "A profile this Mac can’t read",
                                     comment: "Sync setup pairing - an account profile whose name this Mac cannot read")
        }
        return profile.name
    }

    private var registerAsNew: String {
        NSLocalizedString("sync.pairing.profiles.registerAsNew", value: "Register as new",
                          comment: "Sync setup profile matching - option that adds a profile on this Mac to the account as a new profile")
    }

    private var profileRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(draft.view.profiles, id: \.id) { profile in
                let options = draft.options?.profiles.first { $0.profile == profile.id }
                let selection = draft.profiles[profile.id]
                HStack {
                    Text(profile.name)
                    Spacer()
                    Menu(selection.map(label) ?? registerAsNew) {
                        Button(registerAsNew) { Task { await flow.choose(profile: profile.id, .registerNew) } }
                        ForEach(options?.options ?? [], id: \.self) { account in
                            Button(accountProfileName(account)) {
                                Task { await flow.choose(profile: profile.id, .accountProfile(account)) }
                            }
                        }
                    }
                    .frame(width: 220)
                    .disabled(profile.fixed || options?.fixed == true)
                }
            }
            ForEach(draft.options?.accountProfiles ?? [], id: \.accountProfile) { row in
                HStack {
                    Text(accountProfileName(row.accountProfile))
                    Spacer()
                    Menu(accountTargetLabel(draft.accountProfiles[row.accountProfile])) {
                        Button(NSLocalizedString("sync.core.pairing.notOnThisMac", value: "Not on this Mac",
                                                 comment: "Sync setup pairing - an account profile that no profile of this Mac stands for")) {
                            Task { await flow.choose(accountProfile: row.accountProfile, nil) }
                        }
                        if row.creatable {
                            Button(NSLocalizedString("sync.core.pairing.createProfile", value: "Add to this Mac",
                                                     comment: "Sync setup pairing - make a new profile on this Mac for an account profile")) {
                                Task { await flow.choose(accountProfile: row.accountProfile, .create) }
                            }
                        }
                        ForEach(row.adopters, id: \.self) { local in
                            Button(localProfileName(local)) {
                                Task { await flow.choose(accountProfile: row.accountProfile, .adoptedBy(local)) }
                            }
                        }
                    }
                    .frame(width: 220)
                }
            }
        }
    }

    private func label(_ target: DataCorePairingDraft.ProfileTarget) -> String {
        switch target {
        case .registerNew: registerAsNew
        case .accountProfile(let id): accountProfileName(id)
        }
    }

    private func localProfileName(_ id: String) -> String {
        draft.view.profiles.first { $0.id == id }?.name ?? id
    }

    private func accountTargetLabel(_ target: DataCorePairingDraft.AccountProfileTarget?) -> String {
        switch target {
        case nil:
            NSLocalizedString("sync.core.pairing.notOnThisMac", value: "Not on this Mac",
                              comment: "Sync setup pairing - an account profile that no profile of this Mac stands for")
        case .create?:
            NSLocalizedString("sync.core.pairing.createProfile", value: "Add to this Mac",
                              comment: "Sync setup pairing - make a new profile on this Mac for an account profile")
        case .adoptedBy(let local)?: localProfileName(local)
        }
    }

    private var addAsNew: String {
        NSLocalizedString("sync.core.pairing.addSpaceAsNew", value: "Add as new",
                          comment: "Sync setup Space matching - a Space of this Mac becomes a new Space of the account")
    }

    private func accountSpaceName(_ id: String) -> String {
        draft.view.accountSpaces.first { $0.id == id }?.name ?? id
    }

    private var spaceRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(NSLocalizedString("sync.pairing.spaces.localColumn", value: "This Mac",
                                       comment: "Sync setup Space matching - header of the column listing Spaces on this Mac"))
                Spacer()
                Text(NSLocalizedString("sync.pairing.spaces.accountColumn", value: "Account",
                                       comment: "Sync setup Space matching - header of the column listing account Spaces"))
                    .frame(width: 220, alignment: .leading)
            }
            .font(.callout).themedForeground(.textSecondary)
            ForEach(draft.view.spaces, id: \.id) { space in
                let options = draft.options?.spaces.first { $0.space == space.id }
                HStack {
                    Text(space.name)
                    Spacer()
                    Menu(spaceLabel(draft.spaces[space.id])) {
                        Button(addAsNew) { Task { await flow.choose(space: space.id, .addAsNew) } }
                        ForEach(options?.options ?? [], id: \.self) { account in
                            Button(accountSpaceName(account)) {
                                Task { await flow.choose(space: space.id, .accountSpace(account)) }
                            }
                        }
                    }
                    .frame(width: 220)
                }
            }
        }
    }

    private func spaceLabel(_ target: DataCorePairingDraft.SpaceTarget?) -> String {
        switch target {
        case nil:
            NSLocalizedString("sync.pairing.spaces.choosePlaceholder", value: "Choose…",
                              comment: "Sync setup Space matching - picker placeholder before a choice is made")
        case .addAsNew?: addAsNew
        case .accountSpace(let id)?: accountSpaceName(id)
        }
    }

    private var reviewRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            let overwrites = draft.options?.overwrites ?? []
            if overwrites.isEmpty {
                Text(NSLocalizedString("sync.core.pairing.review.nothingOverwritten",
                    value: "Your choices replace nothing on this Mac. Finish to start syncing.",
                    comment: "Sync setup - last pairing step when no Space of this Mac is overwritten"))
            } else {
                Text(NSLocalizedString("sync.core.pairing.review.overwritten",
                    value: "These Spaces of this Mac take the account’s values. Their bookmarks, pinned tabs and rules are replaced by the account’s Space.",
                    comment: "Sync setup - last pairing step listing what the chosen account Spaces overwrite"))
                ForEach(overwrites, id: \.space) { overwrite in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(overwrite.name).bold()
                        ForEach(Array(overwrite.changes.enumerated()), id: \.offset) { _, change in
                            Text("\(Self.fieldName(change.field)): \(Self.value(change.local)) → \(Self.value(change.account))")
                                .font(.callout).themedForeground(.textSecondary)
                        }
                    }
                }
            }
            if let unassigned = draft.options?.unassignedAccountSpaces, !unassigned.isEmpty {
                Text(String(format: NSLocalizedString("sync.core.pairing.review.accountSpaces",
                    value: "%lld Spaces of your account come to this Mac with the first sync.",
                    comment: "Sync setup - last pairing step: account Spaces that come to this Mac"), unassigned.count))
                    .font(.callout).themedForeground(.textSecondary)
            }
        }
    }

    private static func fieldName(_ field: Phi_Host_V1_PairingSpaceField) -> String {
        switch field {
        case .name: NSLocalizedString("sync.pairing.overwrite.field.name", value: "Name",
                                      comment: "Sync setup review - Space field name: the Space name")
        case .icon: NSLocalizedString("sync.pairing.overwrite.field.icon", value: "Icon",
                                      comment: "Sync setup review - Space field name: the Space icon")
        case .color: NSLocalizedString("sync.pairing.overwrite.field.color", value: "Color",
                                       comment: "Sync setup review - Space field name: the Space color")
        case .theme: NSLocalizedString("sync.pairing.overwrite.field.theme", value: "Theme",
                                       comment: "Sync setup review - Space field name: the Space theme")
        case .opacityLight, .opacityDark:
            NSLocalizedString("sync.core.pairing.overwrite.field.opacity", value: "Opacity",
                              comment: "Sync setup review - Space field name: the Space opacity")
        case .unspecified, .UNRECOGNIZED(_): ""
        }
    }

    private static func value(_ value: Phi_Host_V1_PairingSpaceValue) -> String {
        switch value.kind {
        case .text(let text)?: text
        case .icon(let icon)?: icon
        case .percent(let percent)?: "\(percent)%"
        case .defaultValue?, nil:
            NSLocalizedString("sync.core.pairing.overwrite.default", value: "Default",
                              comment: "Sync setup review - the default value of a Space field")
        }
    }

    private static func text(_ note: DataCorePairingNote) -> String {
        switch note {
        case .incomplete:
            NSLocalizedString("sync.core.pairing.note.incomplete", value: "Choose a match for every row to finish.",
                              comment: "Sync setup pairing - note when the choices are not complete")
        case .refused:
            NSLocalizedString("sync.core.pairing.note.refused", value: "That choice isn’t possible. Choose another one.",
                              comment: "Sync setup pairing - note when the core refused a choice")
        case .reviewedAgain:
            NSLocalizedString("sync.core.pairing.note.reviewedAgain",
                value: "Your account changed while you chose. Here is what it holds now; check your choices again.",
                comment: "Sync setup pairing - note after the account changed and was reviewed again")
        case .profileNotCreated:
            NSLocalizedString("sync.core.pairing.note.profileNotCreated",
                value: "A profile for your account couldn’t be made on this Mac. Check your choices and try again.",
                comment: "Sync setup pairing - note after a profile the pairing asked for was not made")
        }
    }
}
