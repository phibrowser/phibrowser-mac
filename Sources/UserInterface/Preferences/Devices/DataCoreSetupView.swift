// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// The pages of the first-time setup over the core (step A3,
/// docs/phi-data-core.md, "The first-time setup"). The wording is the legacy
/// key layer's where a page means the same (its catalog keys); the legacy views
/// and view models are not used. The recovery code is only in the
/// `.recoveryCode` page of `DataCoreSetupFlow` and in this view's `Text` while
/// that page shows; the typed code is in `typed` until it is sent.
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
                Button(flow.page == .done
                       ? NSLocalizedString("sync.core.setup.close", value: "Done",
                                           comment: "Sync setup - button that closes the finished setup")
                       : NSLocalizedString("sync.core.setup.cancel", value: "Cancel",
                                           comment: "Sync setup - button that leaves the setup")) {
                    typed = ""
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(32)
        .frame(width: 520)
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
        case .done:
            page(NSLocalizedString("sync.core.setup.done.title", value: "Sync is set up",
                                   comment: "Sync setup - title when this Mac's setup is finished"),
                 NSLocalizedString("sync.core.setup.done.message",
                                   value: "This Mac now syncs with your account.",
                                   comment: "Sync setup - message when this Mac's setup is finished")) { EmptyView() }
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
            TextField(NSLocalizedString("sync.recovery.entry.placeholder", value: "Recovery code",
                                        comment: "Sync setup - placeholder of the recovery code text field"),
                      text: $typed)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .disableAutocorrection(true)
            if wrongCode {
                Text(NSLocalizedString("sync.setup.invalidRecoveryCode", value: "Check your recovery code and try again.",
                                       comment: "Sync recovery input rejected"))
                    .font(.callout)
                    .foregroundColor(.red)
            }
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

    private static func message(_ stop: DataCoreSetupStop) -> String {
        switch stop {
        case .joinRequired:
            NSLocalizedString("sync.core.setup.stop.joinRequired",
                value: "Your account is already set up for sync on another device. This version can’t add this Mac to it yet. Nothing was changed.",
                comment: "Sync setup - stop page when another device made the account's sync keys")
        case .joined:
            NSLocalizedString("sync.core.setup.stop.joined",
                value: "This Mac began to join your account’s sync earlier. This version can’t finish that yet. Nothing was changed.",
                comment: "Sync setup - stop page when an earlier join of this Mac was not finished")
        case .revoked:
            NSLocalizedString("sync.core.setup.stop.revoked",
                value: "This Mac was removed from your account’s sync. This version can’t add it again yet. Nothing was changed.",
                comment: "Sync setup - stop page when the service removed this Mac from the account")
        case .accountHoldsData:
            NSLocalizedString("sync.core.setup.stop.accountHoldsData",
                value: "Your account already holds data from another device. This version can’t combine it with this Mac’s data yet. Nothing was changed.",
                comment: "Sync setup - stop page when the account holds data of another device")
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
        case .failed:
            NSLocalizedString("sync.setup.saveFailed", value: "Couldn’t save sync setup on this device. Try again.",
                              comment: "Sync setup - local enrollment or recovery confirmation could not be saved")
        }
    }
}
