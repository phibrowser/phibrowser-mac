// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// The production `SyncResetApprovalPresenting`: app-modal `NSAlert`s (docs/sync.md, "Answering a
/// request to start over on a Mac that is set up for sync").
///
/// Each alert's modal session is ENTERED from a run-loop-native callout
/// (`RunLoop.main.perform(inModes:)`), never from inside a main-actor task: the invariant
/// `AppModalPairingHost` documents. A nested modal loop started from a main-queue block starves
/// every main-actor continuation until it returns, and the approval itself is one of those.
///
/// Unlike the setup window, these alerts are scheduled in `.default` mode only, so one never
/// stacks on top of another modal session (the setup window, another alert): it waits until that
/// session has ended, and the Settings banner carries the request meanwhile.
@MainActor
final class SyncResetApprovalAlertPresenter: SyncResetApprovalPresenting {
    static let presentationModes: [RunLoop.Mode] = [.default]

    private let scheduler: @MainActor (@escaping () -> Void) -> Void
    private let openAccountPage: @MainActor () -> Void

    init(scheduler: @escaping @MainActor (@escaping () -> Void) -> Void = { block in
             RunLoop.main.perform(inModes: SyncResetApprovalAlertPresenter.presentationModes) { block() }
         },
         openAccountPage: @escaping @MainActor () -> Void = { SyncHelpLinks.openAccountPage() }) {
        self.scheduler = scheduler
        self.openAccountPage = openAccountPage
    }

    func presentPrompt(_ request: PendingResetRequestDTO, canApprove: @escaping @MainActor () -> Bool,
                       isCurrent: @escaping @MainActor () -> Bool,
                       answer: @escaping @MainActor (SyncResetPromptChoice) -> Void) {
        scheduler {
            MainActor.assumeIsolated {
                // Answered elsewhere, withdrawn, or the account went away while this waited.
                guard isCurrent() else { return }
                let approvable = canApprove()
                let alert = Self.promptAlert(for: request, canApprove: approvable)
                NSApp.requestUserAttention(.informationalRequest)
                answer(Self.choice(for: alert.runModal(), canApprove: approvable))
            }
        }
    }

    func presentCodeConfirmation(_ request: PendingResetRequestDTO, code: String,
                                 isCurrent: @escaping @MainActor () -> Bool,
                                 confirm: @escaping @MainActor (Bool) -> Void) {
        scheduler {
            MainActor.assumeIsolated {
                guard isCurrent() else { confirm(false); return }
                let alert = Self.codeAlert(for: request, code: code)
                confirm(alert.runModal() == .alertFirstButtonReturn)
            }
        }
    }

    /// The code step after **Yes**: only the code, the requesting Mac's name, where that Mac
    /// shows its code, and what to do when they differ. The confirming button hands over the
    /// account key, so Return does not press it; Escape is **Cancel**, which decides nothing.
    static func codeAlert(for request: PendingResetRequestDTO, code: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ResetApprovalStrings.codeTitle
        alert.informativeText = ResetApprovalStrings.codeMessage(name: request.requestingName)
        let label = NSTextField(labelWithString: code)
        label.font = .monospacedSystemFont(ofSize: 22, weight: .regular)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 260, height: 32)
        alert.accessoryView = label
        let confirm = alert.addButton(withTitle: ResetApprovalStrings.codeConfirm)
        confirm.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: ResetApprovalStrings.codeCancel)
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    func presentOutcome(_ outcome: SyncResetAnswerOutcome) {
        let openAccountPage = self.openAccountPage
        scheduler {
            MainActor.assumeIsolated {
                let alert = Self.outcomeAlert(for: outcome)
                let response = alert.runModal()
                if outcome == .declined, response == .alertFirstButtonReturn { openAccountPage() }
            }
        }
    }

    /// "Was that you?" with the requesting Mac's name and platform, the request date and the
    /// date from which that Mac can delete the data. **Yes** hands that Mac the account key, so Return does not press it;
    /// Escape is **Not Now**, which decides nothing.
    ///
    /// After the request's date (`canApprove` false, review finding 4) there is no **Yes**: the
    /// text says the time to let that Mac join from here has passed, and the buttons are the
    /// decline (no key equivalent) and **Not Now** (Escape).
    static func promptAlert(for request: PendingResetRequestDTO, canApprove: Bool = true) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ResetApprovalStrings.promptTitle
        guard canApprove else {
            alert.informativeText = ResetApprovalStrings.promptMessageAfterDate(name: request.requestingName)
            alert.addButton(withTitle: ResetApprovalStrings.promptDecline).keyEquivalent = ""
            alert.addButton(withTitle: ResetApprovalStrings.promptNotNow).keyEquivalent = "\u{1b}"
            return alert
        }
        alert.informativeText = ResetApprovalStrings.promptMessage(
            name: request.requestingName, platform: DevicesSettingView.platformName(request.requestingPlatform),
            requestedAt: request.createdAt, deletesAt: request.executeAfter)
        let approve = alert.addButton(withTitle: ResetApprovalStrings.promptApprove)
        approve.keyEquivalent = ""
        alert.addButton(withTitle: ResetApprovalStrings.promptDecline)
        let later = alert.addButton(withTitle: ResetApprovalStrings.promptNotNow)
        later.keyEquivalent = "\u{1b}"
        return alert
    }

    static func choice(for response: NSApplication.ModalResponse, canApprove: Bool = true) -> SyncResetPromptChoice {
        guard canApprove else { return response == .alertFirstButtonReturn ? .decline : .dismiss }
        switch response {
        case .alertFirstButtonReturn: return .approve
        case .alertSecondButtonReturn: return .decline
        default: return .dismiss
        }
    }

    static func outcomeAlert(for outcome: SyncResetAnswerOutcome) -> NSAlert {
        let alert = NSAlert()
        switch outcome {
        case .approved:
            alert.alertStyle = .informational
            alert.messageText = ResetApprovalStrings.approvedMessage
            alert.addButton(withTitle: ResetApprovalStrings.ok)
        case .declined:
            alert.alertStyle = .warning
            alert.messageText = ResetApprovalStrings.compromiseTitle
            alert.informativeText = ResetApprovalStrings.compromiseMessage
            alert.addButton(withTitle: ResetApprovalStrings.openAccountPage)
            alert.addButton(withTitle: ResetApprovalStrings.close).keyEquivalent = "\u{1b}"
        case .failed(let message):
            alert.alertStyle = .warning
            alert.messageText = message
            alert.addButton(withTitle: ResetApprovalStrings.ok)
        }
        return alert
    }
}
