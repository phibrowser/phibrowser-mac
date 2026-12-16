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
                } else if flow.page != .replacing {
                    // Not while the replace runs, as the legacy wizard refuses
                    // closing then. On the pages of a request to start sync
                    // over it is Close: the request stays (the legacy page's
                    // button).
                    Button(Self.keepsRequest(flow.page)
                           ? DataCoreStartOverRequestText.close
                           : NSLocalizedString("sync.core.setup.cancel", value: "Cancel",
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

    private static func keepsRequest(_ page: DataCoreSetupPage) -> Bool {
        switch page {
        case .startOverWaiting, .startOverReady: true
        default: false
        }
    }

    /// The explanation of starting over (the legacy page's five statements),
    /// with Back and Continue, which starts the fresh sign-in.
    private func startOverExplanationPage(_ note: DataCoreStartOverNote?) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(DataCoreStartOverRequestText.explanationTitle)
                .font(.title2.bold())
                .themedForeground(.textPrimaryStrong)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(DataCoreStartOverRequestText.explanationStatements.enumerated()), id: \.offset) { _, statement in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                        Text(statement).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.body)
                    .themedForeground(.textPrimary)
                }
            }
            if let note {
                Text(DataCoreStartOverRequestText.note(note)).font(.callout).foregroundColor(.red)
            }
            HStack(spacing: 12) {
                Button(DataCoreStartOverRequestText.back) { flow.leaveStartOver() }
                    .buttonStyle(.bordered)
                Button(DataCoreStartOverRequestText.explanationContinue) {
                    Task { await flow.continueStartOver() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// The code of this Mac's request, which a device of the account shows
    /// before it lets this Mac join; nothing while the core has not said it.
    @ViewBuilder
    private func startOverCode(_ code: String) -> some View {
        if !code.isEmpty {
            Text(DataCoreStartOverRequestText.verificationCodeHint)
                .font(.body).themedForeground(.textPrimary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            // Not selectable, as the join's waiting page: the poll can
            // replace the page mid-drag.
            Text(code)
                .font(.system(.title, design: .monospaced))
                .padding()
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(8)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch flow.page {
        case .checking, .working:
            ProgressView().padding(32)
        case .introduction:
            page(NSLocalizedString("sync.setup.title", value: "Set up sync", comment: "Sync setup introduction title"),
                 NSLocalizedString("sync.core.setup.introduction",
                                   value: "Bring your Spaces, bookmarks, pinned tabs and settings to your other devices. If your account doesn’t sync yet, you save a recovery code first.",
                                   comment: "Sync setup - introduction of the setup, shown before Phi knows whether the account already syncs on another device")) {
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
        case .joinMethod:
            page(NSLocalizedString("sync.setup.joinMethod.title", value: "Add this device to your account",
                                   comment: "Sync setup - title of the page that asks how this device joins the account"),
                 NSLocalizedString("sync.setup.joinMethod.explanation", value: "Choose how to set up sync on this device.",
                                   comment: "Sync setup - explanation under the join method title")) {
                Button(NSLocalizedString("sync.setup.joinMethod.requestApproval", value: "Request approval from another device",
                                         comment: "Sync setup - option that asks another signed-in device to approve this one")) {
                    Task { await flow.requestApproval() }
                }
                .buttonStyle(.borderedProminent)
                Button(NSLocalizedString("sync.setup.joinMethod.useRecoveryCode", value: "Enter a recovery code",
                                         comment: "Sync setup - option that joins this device with a saved recovery code")) {
                    flow.chooseRecoveryCode()
                }
                .buttonStyle(.bordered)
                if flow.offersStartOver {
                    Button(DataCoreStartOverRequestText.joinMethodChoice) { flow.showStartOver() }
                        .buttonStyle(.bordered)
                }
            }
        case .startOverExplanation(let note):
            startOverExplanationPage(note)
        case .startOverSigningIn:
            page(DataCoreStartOverRequestText.signInTitle, DataCoreStartOverRequestText.signInMessage) {
                ProgressView().controlSize(.small)
                Button(DataCoreStartOverRequestText.signInCancel) { flow.cancelStartOverSignIn() }
                    .buttonStyle(.bordered)
            }
        case .startOverWaiting(let executeAfterMs, let code):
            page(DataCoreStartOverRequestText.waitingTitle,
                 DataCoreStartOverRequestText.waitingMessage(executeAfterMs: executeAfterMs)) {
                startOverCode(code)
                Button(DataCoreStartOverRequestText.cancelRequest) { Task { await flow.cancelStartOverRequest() } }
                    .buttonStyle(.bordered)
            }
        case .startOverReady(let code):
            // Continue deletes the account's synced data: never the default
            // button, and sent once for each press.
            page(DataCoreStartOverRequestText.readyTitle, DataCoreStartOverRequestText.readyDetail) {
                startOverCode(code)
                HStack(spacing: 12) {
                    Button(DataCoreStartOverRequestText.cancelRequest) { Task { await flow.cancelStartOverRequest() } }
                        .buttonStyle(.bordered)
                    Button(DataCoreStartOverRequestText.continueAction) { Task { await flow.finishStartOver() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        case .startOverEnded(let end):
            page(DataCoreStartOverRequestText.title(end), DataCoreStartOverRequestText.message(end)) {
                if end == .expired {
                    Button(DataCoreStartOverRequestText.startOverAgain) { flow.startOverAgain() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(DataCoreStartOverRequestText.back) { flow.leaveStartOver() }
                        .buttonStyle(.borderedProminent)
                }
            }
        case .waitingForApproval(let code, let expiresMs):
            waitingPage(code: code, expiresMs: expiresMs)
        case .approvalDenied:
            requestEndedPage(NSLocalizedString("sync.setup.joinDenied.title", value: "Request denied",
                                               comment: "Sync setup - title shown when another device denied this device's join request"),
                             NSLocalizedString("sync.setup.joinDenied.message", value: "The other device denied this request.",
                                               comment: "Sync setup - message shown when another device denied this device's join request"))
        case .approvalExpired:
            requestEndedPage(NSLocalizedString("sync.setup.joinExpired.title", value: "Request expired",
                                               comment: "Sync setup - title shown when this device's join request timed out"),
                             NSLocalizedString("sync.setup.joinExpired.message", value: "This request timed out. You can try again.",
                                               comment: "Sync setup - message shown when this device's join request timed out"))
        case .pairing(let step, let note):
            if let draft = flow.pairing {
                DataCorePairingPages(flow: flow, draft: draft, step: step, note: note)
            } else {
                ProgressView().padding(32)
            }
        case .method(let offer):
            DataCoreReplaceMethodPage(flow: flow, offer: offer)
        case .confirmReplace(let offer, let planChanged):
            DataCoreReplaceConfirmPage(flow: flow, offer: offer, planChanged: planChanged)
        case .replacing:
            page(NSLocalizedString("sync.pairing.replacing.local", value: "Replacing this Mac’s data…",
                                   comment: "Sync setup - progress title while this Mac's data is removed and replaced with the account's"),
                 NSLocalizedString("sync.pairing.replacing.detail", value: "Keep Phi open. This can take a few minutes.",
                                   comment: "Sync setup - detail shown while this Mac's data is being replaced with the account's")) {
                ProgressView()
            }
        case .replaceRetry:
            page(NSLocalizedString("sync.setup.error.title", value: "Something went wrong",
                                   comment: "Sync setup - title of the error page"),
                 NSLocalizedString("sync.pairing.error.replaceLocalFailed",
                                   value: "Couldn’t finish replacing this Mac’s data. Retry picks up where it stopped — nothing else changes until it’s done.",
                                   comment: "Sync setup - error shown when removing this Mac's data before downloading the account's data stopped part-way")) {
                Button(NSLocalizedString("sync.setup.tryAgain", value: "Try again", comment: "Sync setup - retry button")) {
                    Task { await flow.retryReplace() }
                }
                .buttonStyle(.borderedProminent)
            }
        case .replaceRefused(let refusal):
            page(NSLocalizedString("sync.core.replace.refused.title", value: "This Mac’s data wasn’t replaced",
                                   comment: "Sync setup - title when replacing this Mac's data with the account's did not start"),
                 Self.message(refusal)) {
                Button(NSLocalizedString("sync.pairing.back", value: "Back",
                                         comment: "Sync setup - button that returns to the previous step")) {
                    Task { await flow.backToMethod() }
                }
                .buttonStyle(.borderedProminent)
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

    /// The request waits for another device (the legacy client's page): the
    /// code to compare there, when the request stops waiting, and the
    /// recovery code instead. Its one Cancel is the sheet's (`flow.cancel()`),
    /// which withdraws the request; the page has no second one (device run of
    /// 2026-12-07).
    private func waitingPage(code: String, expiresMs: Int64) -> some View {
        page(NSLocalizedString("sync.setup.waiting.title", value: "Waiting for approval",
                               comment: "Sync setup - title while waiting for another device to approve this one"),
             NSLocalizedString("sync.setup.approvalInstructions",
                               value: "On an authorized device, open Settings → Sync and approve this request. Make sure this code matches:",
                               comment: "Instructions for approving another device")) {
            // Not selectable, as in the legacy page: the polled page change
            // can tear the view down mid-drag. The code is compared by eye.
            Text(code)
                .font(.system(.title, design: .monospaced))
                .padding()
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(8)
            if expiresMs > 0 {
                Text(String(format: NSLocalizedString("sync.devices.expiresAt", value: "Expires: %@",
                                                      comment: "Devices settings - when a pending join request expires; %@ is the time"),
                            Date(timeIntervalSince1970: Double(expiresMs) / 1000)
                                .formatted(date: .omitted, time: .shortened)))
                    .font(.callout)
                    .themedForeground(.textPrimary)
            }
            ProgressView().controlSize(.small)
            Button(NSLocalizedString("sync.setup.useRecovery", value: "Use a recovery code",
                                     comment: "Switch from approval to recovery code")) {
                Task { await flow.useRecoveryCode() }
            }
        }
    }

    /// A request that another device denied, or that expired.
    private func requestEndedPage(_ title: String, _ message: String) -> some View {
        page(title, message) {
            Button(NSLocalizedString("sync.setup.tryAgain", value: "Try again", comment: "Sync setup - retry button")) {
                Task { await flow.requestApproval() }
            }
            .buttonStyle(.borderedProminent)
            Button(NSLocalizedString("sync.setup.joinMethod.useRecoveryCode", value: "Enter a recovery code",
                                     comment: "Sync setup - option that joins this device with a saved recovery code")) {
                flow.chooseRecoveryCode()
            }
            .buttonStyle(.bordered)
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

    private static func message(_ refusal: DataCoreReplaceRefusal) -> String {
        switch refusal {
        case .notCurrent:
            NSLocalizedString("sync.core.replace.refused.notCurrent",
                value: "Another account is signed in now. Nothing was changed.",
                comment: "Sync setup - replace not started because another account is signed in")
        case .importing:
            NSLocalizedString("sync.core.replace.refused.importing",
                value: "An import into this Mac’s Spaces is still running. Try again when it’s finished. Nothing was changed.",
                comment: "Sync setup - replace not started because an import runs")
        case .agentRunning:
            NSLocalizedString("sync.core.replace.refused.agent",
                value: "An agent task is still running in a Space that would be removed. Try again when it’s finished. Nothing was changed.",
                comment: "Sync setup - replace not started because an agent task runs in an affected Space")
        case .defaultSpace:
            NSLocalizedString("sync.core.replace.refused.defaultSpace",
                value: "This Mac’s default Space isn’t on a profile that stays, so this version can’t replace this Mac’s data. Choose Merge instead. Nothing was changed.",
                comment: "Sync setup - replace not started because the default Space is missing or on a profile that would be removed")
        case .windowsStayed:
            NSLocalizedString("sync.core.replace.refused.windows",
                value: "Some windows of the Spaces that would be removed couldn’t be closed. Close them and try again. Nothing was changed.",
                comment: "Sync setup - replace not started because windows of affected Spaces could not be closed")
        case .unknown:
            NSLocalizedString("sync.core.replace.refused.unknown",
                value: "Phi couldn’t check this Mac’s Spaces yet. Try again in a moment. Nothing was changed.",
                comment: "Sync setup - replace not started because the app could not check imports, agents or Spaces")
        case .history:
            NSLocalizedString("sync.core.replace.refused.history",
                value: "This Mac has already synced, or its pairing was begun, so its data can’t be replaced. To use your account’s data, remove this Mac from your account and set up sync again. Nothing was changed.",
                comment: "Sync setup - the core refused the replace because the store has sync history")
        case .pendingWork:
            NSLocalizedString("sync.core.replace.refused.pendingWork",
                value: "Phi is still finishing other work on this Mac’s data. Try again in a moment. Nothing was changed.",
                comment: "Sync setup - the core refused the replace because work of the store is unfinished")
        case .importedData:
            NSLocalizedString("sync.core.replace.refused.importedData",
                value: "This Mac holds data imported from an earlier version of Phi, which this version can’t replace. Choose Merge instead. Nothing was changed.",
                comment: "Sync setup - the core refused the replace because the store holds imported legacy data")
        case .profileNotDeletable:
            NSLocalizedString("sync.core.replace.refused.profile",
                value: "A profile that would be removed is already being deleted. Try again in a moment. Nothing was changed.",
                comment: "Sync setup - the core refused the replace because a profile to remove cannot be removed")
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
        case .deviceKeyUnavailable:
            NSLocalizedString("sync.core.setup.problem.deviceKeyUnavailable",
                value: "Phi can’t read this Mac’s sync key right now. Unlock your keychain and try again.",
                comment: "Sync setup - error when this Mac's private sync key could not be read for now, for example because the keychain is locked; nothing was changed")
        case .busy:
            NSLocalizedString("sync.core.setup.problem.busy", value: "Setup is still busy with an earlier step. Try again in a moment.",
                              comment: "Sync setup - error when another step of the setup still runs")
        case .tooManyPending:
            NSLocalizedString("sync.setup.tooManyJoinRequests",
                              value: "Too many pending requests. Try again later or use a recovery code.",
                              comment: "Sync setup error shown when the account already has too many pending requests to join from a new device")
        case .notJoinable:
            NSLocalizedString("sync.core.setup.problem.notJoinable",
                value: "This Mac couldn’t join your account’s sync. Try again later.",
                comment: "Sync setup - error when this Mac's join of the account by recovery code was not admitted")
        case .startOverNotSent:
            DataCoreStartOverRequestText.requestFailed
        case .startOverNotCancelled:
            DataCoreStartOverRequestText.cancelFailed
        case .staleSignIn:
            DataCoreStartOverRequestText.staleSignIn
        case .startOverNotFinished:
            DataCoreStartOverRequestText.executeFailed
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

/// The counts of "use your account's data" in the legacy wizard's words
/// (`PairingDataSummary`'s catalog keys; that legacy type is not used).
private enum DataCoreReplaceText {
    enum Kind { case profiles, spaces, bookmarks, pinnedTabs, urlRules }

    static func phrase(_ kind: Kind, _ count: UInt64?) -> String {
        guard let count else { return name(kind) }
        return String.localizedStringWithFormat(format(kind), Int(clamping: count))
    }

    /// One line of the comparison: the label, then every kind, joined.
    static func line(_ label: String, _ counts: [(Kind, UInt64?)]) -> String {
        counts.map { phrase($0.0, $0.1) }.reduce(label) {
            String(format: NSLocalizedString("sync.pairing.method.compare.join", value: "%1$@ · %2$@",
                comment: "Sync setup method step - joins two parts of a comparison line, such as \"This Mac\" and \"2 profiles\"; %1$@ is the text so far, %2$@ the next part"),
                   $0, $1)
        }
    }

    static func device(_ plan: Phi_Host_V1_ReplacePlan) -> [(Kind, UInt64?)] {
        [(.profiles, plan.device.profiles), (.spaces, plan.device.spaces), (.bookmarks, plan.device.bookmarks),
         (.pinnedTabs, plan.device.pins), (.urlRules, plan.device.rules)]
    }

    static func account(_ plan: Phi_Host_V1_ReplacePlan) -> [(Kind, UInt64?)] {
        let items: Phi_Host_V1_ReplaceItemCounts? = plan.account.hasItems ? plan.account.items : nil
        return [(.profiles, plan.account.profiles), (.spaces, plan.account.spaces), (.bookmarks, items?.bookmarks),
                (.pinnedTabs, items?.pins), (.urlRules, items?.rules)]
    }

    static var syncedSettings: String {
        NSLocalizedString("sync.pairing.kind.syncedSettings", value: "Synced settings",
            comment: "Sync setup - row naming the synced browser settings that are replaced or downloaded when this Mac uses the account's data")
    }

    private static func format(_ kind: Kind) -> String {
        switch kind {
        case .profiles:
            NSLocalizedString("sync.pairing.count.profiles", value: "%lld profiles",
                comment: "Sync setup - number of browser profiles on this Mac or in the account; %lld is the number")
        case .spaces:
            NSLocalizedString("sync.pairing.count.spaces", value: "%lld Spaces",
                comment: "Sync setup - number of Spaces on this Mac or in the account; %lld is the number")
        case .bookmarks:
            NSLocalizedString("sync.pairing.count.bookmarks", value: "%lld bookmarks",
                comment: "Sync setup - number of bookmarks on this Mac or in the account; %lld is the number")
        case .pinnedTabs:
            NSLocalizedString("sync.pairing.count.pinnedTabs", value: "%lld pinned tabs",
                comment: "Sync setup - number of pinned tabs on this Mac or in the account; %lld is the number")
        case .urlRules:
            NSLocalizedString("sync.pairing.count.urlRules", value: "%lld URL rules",
                comment: "Sync setup - number of URL rules on this Mac or in the account; %lld is the number")
        }
    }

    private static func name(_ kind: Kind) -> String {
        switch kind {
        case .profiles, .spaces: ""
        case .bookmarks:
            NSLocalizedString("sync.pairing.kind.bookmarks", value: "Bookmarks",
                comment: "Sync setup - names bookmarks when their number in the account is not known")
        case .pinnedTabs:
            NSLocalizedString("sync.pairing.kind.pinnedTabs", value: "Pinned tabs",
                comment: "Sync setup - names pinned tabs when their number in the account is not known")
        case .urlRules:
            NSLocalizedString("sync.pairing.kind.urlRules", value: "URL rules",
                comment: "Sync setup - names URL rules when their number in the account is not known")
        }
    }
}

/// The sync method page (the legacy `SyncMethodStepView`'s wording): what each
/// side holds, then Merge (recommended) or "Use your account's data".
private struct DataCoreReplaceMethodPage: View {
    @ObservedObject var flow: DataCoreSetupFlow
    let offer: DataCoreReplaceOffer

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("sync.pairing.method.title", value: "How should this Mac sync?",
                comment: "Sync setup method step - title of the page that chooses between merging this Mac with the account and using the account's data"))
                .font(.title2.bold()).themedForeground(.textPrimaryStrong)
            Text(NSLocalizedString("sync.pairing.method.explanation",
                value: "Choose how to combine your account’s data with what’s on this Mac.",
                comment: "Sync setup method step - one-line explanation under the title"))
                .font(.body).themedForeground(.textPrimary)
            VStack(alignment: .leading, spacing: 0) {
                Text(DataCoreReplaceText.line(NSLocalizedString("sync.pairing.method.compare.thisMac", value: "This Mac",
                    comment: "Sync setup method step - label starting the line that counts the data on this Mac"),
                                              DataCoreReplaceText.device(offer.plan)))
                    .padding(.vertical, 8)
                SettingsRowDivider()
                Text(DataCoreReplaceText.line(NSLocalizedString("sync.pairing.method.compare.account", value: "Your account",
                    comment: "Sync setup method step - label starting the line that counts the data in the sync account"),
                                              DataCoreReplaceText.account(offer.plan)))
                    .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .settingsCardChrome()
            card(NSLocalizedString("sync.pairing.method.merge.title", value: "Merge this Mac with your account",
                    comment: "Sync setup method step - title of the option that keeps this Mac's data and combines it with the account's"),
                 NSLocalizedString("sync.pairing.method.merge.detail",
                    value: "Match profiles and Spaces one by one. Bookmarks, pinned tabs and URL rules from both sides are kept.",
                    comment: "Sync setup method step - explanation under the merge option"),
                 recommended: true) { Task { await flow.chooseMerge() } }
            card(NSLocalizedString("sync.pairing.method.useAccount.title", value: "Use your account’s data",
                    comment: "Sync setup method step - title of the option that replaces this Mac's data with the account's"),
                 NSLocalizedString("sync.pairing.method.useAccount.detail",
                    value: "Replace this Mac’s Spaces, bookmarks, pinned tabs, URL rules and synced settings with your account’s. Only this Mac changes.",
                    comment: "Sync setup method step - explanation under the option that replaces this Mac's data with the account's"),
                 recommended: false) { flow.chooseAccountData() }
        }
    }

    private func card(_ title: String, _ detail: String, recommended: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title).font(.body.bold()).themedForeground(.textPrimaryStrong)
                    if recommended {
                        SettingsBadge(text: NSLocalizedString("sync.pairing.method.recommended", value: "Recommended",
                            comment: "Sync setup method step - pill on the merge option marking it as the recommended choice"))
                    }
                }
                Text(detail).font(.callout).themedForeground(.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsCardChrome()
    }
}

/// The confirmation of "use your account's data" (the legacy
/// `ReplaceLocalConfirmView`'s wording): what leaves this Mac, with the
/// Profiles that the core removes by name, and what the account brings.
/// Replace (no key equivalent) sits left of Back, as on the legacy page. The
/// legacy hint to export first is left out: this branch cannot back up browser
/// data ("The data folder guards (G)").
private struct DataCoreReplaceConfirmPage: View {
    @ObservedObject var flow: DataCoreSetupFlow
    let offer: DataCoreReplaceOffer
    let planChanged: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("sync.pairing.replaceLocal.title", value: "Replace what’s on this Mac?",
                comment: "Sync setup - title of the page confirming that this Mac's data is replaced with the account's"))
                .font(.title2.bold()).themedForeground(.textPrimaryStrong)
            if planChanged {
                Text(NSLocalizedString("sync.core.replace.planChanged",
                    value: "What’s on this Mac or in your account changed. Here is what replacing does now.",
                    comment: "Sync setup - note on the replace confirmation after the plan changed"))
                    .font(.callout).foregroundColor(.orange)
            }
            Text(NSLocalizedString("sync.pairing.replaceLocal.explanation",
                value: "Phi deletes this Mac’s Spaces, bookmarks, pinned tabs, URL rules, synced settings and the Profiles your account doesn’t have, then downloads your account’s. This can’t be undone. Your other devices aren’t affected.",
                comment: "Sync setup - explanation on the page confirming that this Mac's data is replaced with the account's"))
                .font(.body).themedForeground(.textPrimary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    removedCard
                    downloadedCard
                }
            }
            .frame(maxHeight: 300)
            if offer.plan.admission == .defaultUnavailable {
                Text(NSLocalizedString("sync.pairing.replaceLocal.defaultUnavailable",
                    value: "Your account’s default profile can’t be read on this Mac, so this Mac’s data can’t be replaced right now. Choose Merge to match profiles yourself, or choose Finish later and try again.",
                    comment: "Sync setup replace confirmation - shown instead of allowing the replacement when the account's default profile cannot be read on this Mac"))
                    .font(.callout).themedForeground(.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            Text(NSLocalizedString("sync.pairing.replaceLocal.untouched",
                value: "Profiles that match one in your account stay as they are, with their tabs, history, extensions and site data.",
                comment: "Sync setup replace confirmation - note on what the replacement does not change"))
                .font(.callout).themedForeground(.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(NSLocalizedString("sync.pairing.replaceLocal.apply", value: "Replace this Mac’s data",
                    comment: "Sync setup replace confirmation - button that deletes this Mac's data and downloads the account's")) {
                    Task { await flow.confirmReplace() }
                }
                .buttonStyle(.bordered)
                .disabled(!offer.replaceable)
                Button(NSLocalizedString("sync.pairing.back", value: "Back",
                    comment: "Sync setup - button that returns to the previous step")) {
                    Task { await flow.backToMethod() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// The Spaces other than the default one, as the legacy page counts them:
    /// the default Space is seeded anew and its windows stay.
    private var removedCard: some View {
        let device = offer.plan.device
        let rows: [(DataCoreReplaceText.Kind, UInt64?)] = [
            (.spaces, device.spaces > 0 ? device.spaces - 1 : 0), (.bookmarks, device.bookmarks),
            (.pinnedTabs, device.pins), (.urlRules, device.rules)]
        return card(NSLocalizedString("sync.pairing.replaceLocal.removedHeader", value: "Removed from this Mac",
                        comment: "Sync setup replace confirmation - header of the card listing the data deleted from this Mac"),
                    rows: rows, profiles: offer.removedNames,
                    spacesCaption: NSLocalizedString("sync.pairing.replaceLocal.spacesCloseTabs", value: "Open tabs in them will close",
                        comment: "Sync setup replace confirmation - caption under the number of Spaces deleted from this Mac"))
    }

    private var downloadedCard: some View {
        card(NSLocalizedString("sync.pairing.replaceLocal.downloadedHeader", value: "Downloaded from your account",
                 comment: "Sync setup replace confirmation - header of the card listing the data downloaded from the account"),
             rows: DataCoreReplaceText.account(offer.plan), profiles: [], spacesCaption: nil)
    }

    private func card(_ header: String, rows: [(DataCoreReplaceText.Kind, UInt64?)], profiles: [String],
                      spacesCaption: String?) -> some View {
        // Counted kinds above zero, and kinds that cannot be counted by name.
        let listed = rows.filter { $0.1.map { $0 > 0 } ?? true }
        return VStack(alignment: .leading, spacing: 0) {
            Text(header).font(.headline).themedForeground(.textPrimaryStrong).padding(.vertical, 10)
            ForEach(Array(listed.enumerated()), id: \.offset) { _, row in
                SettingsRowDivider()
                line(DataCoreReplaceText.phrase(row.0, row.1), caption: row.0 == .spaces ? spacesCaption : nil)
            }
            SettingsRowDivider()
            line(DataCoreReplaceText.syncedSettings, caption: nil)
            if !profiles.isEmpty {
                SettingsRowDivider()
                line(Self.profilesText(profiles), caption: profiles.count == 1
                     ? NSLocalizedString("sync.pairing.replaceLocal.removedProfileData",
                           value: "Its history, extensions and site data on this Mac are deleted too.",
                           comment: "Sync setup replace confirmation - caption under the row naming the one profile deleted from this Mac")
                     : NSLocalizedString("sync.pairing.replaceLocal.removedProfilesData",
                           value: "Their history, extensions and site data on this Mac are deleted too.",
                           comment: "Sync setup replace confirmation - caption under the row naming the profiles deleted from this Mac"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .settingsCardChrome()
    }

    private func line(_ text: String, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text).font(.body).themedForeground(.textPrimary)
            if let caption { Text(caption).font(.caption).themedForeground(.textSecondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    /// "1 profile: Scratch" or "2 profiles: Scratch, Work2".
    static func profilesText(_ names: [String]) -> String {
        let joined = names.joined(separator: ", ")
        if names.count == 1 {
            return String(format: NSLocalizedString("sync.pairing.replaceLocal.removedProfile", value: "1 profile: %@",
                comment: "Sync setup replace confirmation - row naming the one profile deleted from this Mac because the account has no profile for it; %@ is the profile's name"),
                          joined)
        }
        return String(format: NSLocalizedString("sync.pairing.replaceLocal.removedProfiles", value: "%1$d profiles: %2$@",
            comment: "Sync setup replace confirmation - row naming the profiles deleted from this Mac because the account has no profile for them; %1$d is their number (2 or more), %2$@ their names separated by commas"),
                      names.count, joined)
    }
}

/// The copy of asking to start sync over from a Mac that is not set up: the
/// development line's `ResetRequestStrings` at `3d5863f2`, with its catalog
/// keys and wording ("Mac" as there). The rules it states (30 days unused,
/// 48 hours, 7 days) are the service's, in the app's words; the dates shown
/// are the ones the core answers.
enum DataCoreStartOverRequestText {
    static let joinMethodChoice = NSLocalizedString("sync.resetRequest.joinMethod.startOver",
        value: "Start over without the old data",
        comment: "Sync setup - third option on the page that asks how this Mac joins the account, shown when the account exists but no Mac can approve this one; opens the explanation of deleting the account's sync data")

    static let explanationTitle = NSLocalizedString("sync.resetRequest.explanation.title",
        value: "Start over without the old data?",
        comment: "Sync setup - title of the page that explains deleting the account's sync data so sync can start over from this Mac")

    static let explanationStatements: [String] = [
        NSLocalizedString("sync.resetRequest.explanation.dataDeleted",
            value: "The data stored for this account on the sync server will be deleted. It can’t be recovered.",
            comment: "Sync setup - start over explanation, first statement: what is deleted and that it is permanent"),
        NSLocalizedString("sync.resetRequest.explanation.inactivity",
            value: "This is only possible when every Mac set up for sync has been unused for 30 days.",
            comment: "Sync setup - start over explanation, second statement: the inactivity condition"),
        NSLocalizedString("sync.resetRequest.explanation.signIn",
            value: "You’ll sign in again to confirm it’s you.",
            comment: "Sync setup - start over explanation, third statement: a fresh sign-in is required"),
        NSLocalizedString("sync.resetRequest.explanation.delay",
            value: "Nothing is deleted for 48 hours after you ask. After that, you finish starting over on this Mac.",
            comment: "Sync setup - start over explanation, fourth statement: the waiting period before deletion, and that the user comes back to this Mac to finish"),
        NSLocalizedString("sync.resetRequest.explanation.otherMacsAsked",
            value: "If a Mac set up for sync comes online before then, it’s asked whether this was you.",
            comment: "Sync setup - start over explanation, fifth statement: other Macs are asked first"),
    ]

    static let explanationContinue = NSLocalizedString("sync.resetRequest.explanation.continue",
        value: "Continue",
        comment: "Sync setup - button on the start over explanation page that starts the fresh sign-in")

    static let back = NSLocalizedString("sync.resetRequest.back",
        value: "Back",
        comment: "Sync setup - button on the start over pages that returns to the choice of how this Mac joins the account")

    static let signInTitle = NSLocalizedString("sync.resetRequest.signIn.title",
        value: "Sign in to continue",
        comment: "Sync setup - title shown while the user completes a fresh sign-in in the browser before asking to start over")

    static let signInMessage = NSLocalizedString("sync.resetRequest.signIn.message",
        value: "Finish signing in in your browser. This window continues when you’re done.",
        comment: "Sync setup - message shown while the user completes a fresh sign-in in the browser before asking to start over")

    static let signInCancel = NSLocalizedString("sync.resetRequest.signIn.cancel",
        value: "Cancel",
        comment: "Sync setup - button that stops waiting for the fresh sign-in and returns to the start over explanation")

    static func note(_ note: DataCoreStartOverNote) -> String {
        switch note {
        case .signInFailed:
            NSLocalizedString("sync.resetRequest.signIn.failed",
                value: "Couldn’t confirm your sign-in. Try again.",
                comment: "Sync setup - error on the start over explanation page when the fresh sign-in did not complete")
        case .wrongAccount:
            NSLocalizedString("sync.resetRequest.signIn.wrongAccount",
                value: "Sign in with the account you’re setting up sync for.",
                comment: "Sync setup - error on the start over explanation page when the fresh sign-in used a different account")
        }
    }

    static let staleSignIn = NSLocalizedString("sync.resetRequest.error.staleSignIn",
        value: "Couldn’t confirm a recent sign-in. Try again in a few minutes.",
        comment: "Sync setup - error shown when the sync server still did not accept the fresh sign-in after signing in twice")

    static let waitingTitle = NSLocalizedString("sync.resetRequest.waiting.title",
        value: "Start over requested",
        comment: "Sync setup - title of the page shown while a request to start sync over waits for its date")

    static func waitingMessage(executeAfterMs: Int64) -> String {
        String(format: NSLocalizedString("sync.resetRequest.waiting.message",
            value: "You can finish starting over on this Mac from %@. Nothing is deleted until you do. Any Mac set up for sync that comes online before then is asked whether this was you.",
            comment: "Sync setup - message on the page shown while a request to start sync over waits; %@ is the date and time from which the user can come back and confirm deleting the account's sync data"),
            DataCoreStartOverText.formatted(ms: executeAfterMs))
    }

    static let cancelRequest = NSLocalizedString("sync.resetRequest.cancelRequest",
        value: "Cancel request",
        comment: "Button that withdraws this Mac's pending request to start sync over, on the setup waiting page and in Settings → Sync")

    static let close = NSLocalizedString("sync.resetRequest.waiting.close",
        value: "Close",
        comment: "Sync setup - button that closes the window and keeps the pending request to start sync over")

    static let cancelFailed = NSLocalizedString("sync.resetRequest.cancelFailed",
        value: "Couldn’t cancel the request. Check your connection and try again.",
        comment: "Error shown when withdrawing this Mac's pending request to start sync over failed, on the setup waiting page and in Settings → Sync")

    static let readyTitle = NSLocalizedString("sync.resetRequest.settings.readyTitle",
        value: "Ready to start over",
        comment: "Settings → Sync - title of the row shown once the waiting period of this Mac's request to start sync over has ended")

    static let readyDetail = NSLocalizedString("sync.resetRequest.settings.readyDetail",
        value: "The waiting period is over. Continue to delete the old sync data and set up sync on this Mac.",
        comment: "Settings → Sync - detail of the ready to start over row; Continue opens sync setup, which deletes the account's sync data and then sets up sync on this Mac")

    static let continueAction = NSLocalizedString("sync.resetRequest.settings.continue",
        value: "Continue",
        comment: "Settings → Sync - button on the ready to start over row; opens sync setup, which deletes the account's old sync data and continues with setting up sync on this Mac")

    static let verificationCodeHint = NSLocalizedString("sync.resetRequest.verificationCode.hint",
        value: "A Mac set up for sync will ask whether this was you and show this code. Let this Mac join there only if the codes are the same.",
        comment: "Shown above the verification code of this Mac's pending request to start sync over, on the setup waiting and ready pages and in Settings → Sync")

    static let startOverAgain = NSLocalizedString("sync.resetRequest.expired.startOverAgain",
        value: "Start over again",
        comment: "Sync setup - button on the expired start over request page that returns to the start over explanation")

    static let requestFailed = NSLocalizedString("sync.resetRequest.error.requestFailed",
        value: "Couldn’t send the request to start over. Try again.",
        comment: "Sync setup - error shown when the request to start sync over could not be sent or was not accepted")

    static let executeFailed = NSLocalizedString("sync.resetRequest.error.executeFailed",
        value: "Couldn’t start sync over. Try again.",
        comment: "Sync setup - error shown when deleting the account's sync data at the end of the waiting period failed")

    /// How long after its date a request that nobody finished runs out (the
    /// service's `PendingExpiry`, as the development line states it).
    static let pendingExpiryMs: Int64 = 7 * 24 * 60 * 60 * 1000

    static func title(_ end: DataCoreStartOverEnd) -> String {
        switch end {
        case .devicesActive, .blocked:
            NSLocalizedString("sync.resetRequest.devicesActive.title",
                value: "A Mac set up for sync is still in use",
                comment: "Sync setup - title shown when the request to start over was refused because a Mac set up for sync was used recently")
        case .requestExists:
            NSLocalizedString("sync.resetRequest.requestExists.title",
                value: "Another Mac already asked",
                comment: "Sync setup - title shown when another Mac already asked to start sync over for this account")
        case .denied:
            NSLocalizedString("sync.resetRequest.denied.title",
                value: "Request declined",
                comment: "Sync setup - title shown when a Mac set up for sync declined this Mac's request to start over")
        case .expired:
            NSLocalizedString("sync.resetRequest.expired.title",
                value: "Request ran out",
                comment: "Sync setup - title shown when this Mac's request to start over expired before it was finished")
        }
    }

    static func message(_ end: DataCoreStartOverEnd) -> String {
        switch end {
        case .devicesActive(let lastActiveMs), .blocked(let lastActiveMs):
            guard lastActiveMs > 0 else {
                return NSLocalizedString("sync.resetRequest.devicesActive.messageNoDate",
                    value: "A Mac set up for sync was used recently. Use that Mac to approve this one, or remove it there.",
                    comment: "Sync setup - shown when the request to start over was refused because a Mac set up for sync was used recently and the time is unknown")
            }
            return String(format: NSLocalizedString("sync.resetRequest.devicesActive.message",
                value: "A Mac set up for sync was used on %@. Use that Mac to approve this one, or remove it there.",
                comment: "Sync setup - shown when the request to start over was refused because a Mac set up for sync was used recently; %@ is the date and time it was last used"),
                DataCoreStartOverText.formatted(ms: lastActiveMs))
        case .requestExists(let executeAfterMs):
            guard executeAfterMs > 0 else {
                return NSLocalizedString("sync.resetRequest.requestExists.messageNoDate",
                    value: "Another Mac already asked to start over. Try again later.",
                    comment: "Sync setup - shown when another Mac already asked to start sync over and its date is unknown")
            }
            return String(format: NSLocalizedString("sync.resetRequest.requestExists.message",
                value: "Another Mac already asked to start over. It can finish from %1$@; if it never does, you can ask again from %2$@.",
                comment: "Sync setup - shown when another Mac already asked to start sync over; %1$@ is when that Mac can finish, %2$@ is when this Mac can ask again (7 days later)"),
                DataCoreStartOverText.formatted(ms: executeAfterMs),
                DataCoreStartOverText.formatted(ms: executeAfterMs + pendingExpiryMs))
        case .denied:
            return NSLocalizedString("sync.resetRequest.denied.message",
                value: "Another Mac declined this request.",
                comment: "Sync setup - shown when a Mac set up for sync declined this Mac's request to start over")
        case .expired:
            return NSLocalizedString("sync.resetRequest.expired.message",
                value: "This request ran out. You can start over again.",
                comment: "Sync setup - shown when this Mac's request to start over expired before it was finished")
        }
    }
}
