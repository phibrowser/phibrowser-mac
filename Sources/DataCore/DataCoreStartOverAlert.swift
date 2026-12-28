// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PhiDataCore

/// The app's `DataCoreStartOverPresenting`: app-modal alerts, as the
/// development line's `SyncResetApprovalAlertPresenter`
/// (docs/phi-data-core.md, "Starting sync over").
///
/// A modal session is entered from a run-loop callout, never from a main-actor
/// task: a modal loop inside a main-queue block would hold every main-actor
/// continuation until it returns, and the answer itself is one. The callout is
/// scheduled in the default mode only, so an alert never stacks on another
/// modal session; it waits for that one to end.
@MainActor
final class DataCoreStartOverAlertPresenter: DataCoreStartOverPresenting {
    private let scheduler: @MainActor (@escaping () -> Void) -> Void
    private let openAccountPage: @MainActor () -> Void
    /// The alert or the code step on screen.
    private var showing: (request: String, window: NSWindow)?

    init(scheduler: @escaping @MainActor (@escaping () -> Void) -> Void = { block in
             RunLoop.main.perform(inModes: [.default]) { block() }
         },
         openAccountPage: @escaping @MainActor () -> Void) {
        self.scheduler = scheduler
        self.openAccountPage = openAccountPage
    }

    func presentPrompt(_ request: Phi_Host_V1_StartOverRequest, canApprove: @escaping @MainActor () -> Bool,
                       isCurrent: @escaping @MainActor () -> Bool,
                       answer: @escaping @MainActor (DataCoreStartOverChoice) -> Void) {
        scheduler {
            MainActor.assumeIsolated {
                // Answered, withdrawn, or the account went away meanwhile.
                guard isCurrent() else { return }
                let approvable = canApprove()
                let alert = Self.promptAlert(for: request, canApprove: approvable)
                NSApp.requestUserAttention(.informationalRequest)
                answer(Self.choice(for: self.run(alert, for: request), canApprove: approvable))
            }
        }
    }

    func presentCode(_ request: Phi_Host_V1_StartOverRequest, isCurrent: @escaping @MainActor () -> Bool,
                     confirm: @escaping @MainActor (Bool) -> Void) {
        scheduler {
            MainActor.assumeIsolated {
                guard isCurrent() else { return confirm(false) }
                confirm(self.run(Self.codeAlert(for: request), for: request) == .alertFirstButtonReturn)
            }
        }
    }

    func presentAnswer(_ answer: DataCoreStartOverAnswer) {
        scheduler {
            MainActor.assumeIsolated {
                let response = Self.answerAlert(for: answer).runModal()
                if answer == .declined, response == .alertFirstButtonReturn { self.openAccountPage() }
            }
        }
    }

    private func run(_ alert: NSAlert, for request: Phi_Host_V1_StartOverRequest) -> NSApplication.ModalResponse {
        showing = (request.joinRequestID, alert.window)
        defer { showing = nil }
        return alert.runModal()
    }

    /// It runs inside the alert's own modal loop (the main queue is served
    /// there). `stopModal` is seen only after the next event, so one is
    /// posted; `abortModal` would throw through the main queue's callout.
    func close(_ joinRequestID: String) {
        guard let showing, showing.request == joinRequestID, NSApp.modalWindow === showing.window else { return }
        NSApp.stopModal(withCode: .abort)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
        }
    }

    /// "Was that you?". Yes gives the asking device access to the account's
    /// data, so Return does not press it; Escape is Not Now, which decides
    /// nothing. Without Yes (`canApprove` false) the text says that the time
    /// to let that device join has passed.
    static func promptAlert(for request: Phi_Host_V1_StartOverRequest, canApprove: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = DataCoreStartOverText.promptTitle
        guard canApprove else {
            alert.informativeText = DataCoreStartOverText.promptMessageAfterDate(request)
            alert.addButton(withTitle: DataCoreStartOverText.promptDecline).keyEquivalent = ""
            alert.addButton(withTitle: DataCoreStartOverText.promptNotNow).keyEquivalent = "\u{1b}"
            return alert
        }
        alert.informativeText = DataCoreStartOverText.promptMessage(request)
        alert.addButton(withTitle: DataCoreStartOverText.promptApprove).keyEquivalent = ""
        alert.addButton(withTitle: DataCoreStartOverText.promptDecline)
        alert.addButton(withTitle: DataCoreStartOverText.promptNotNow).keyEquivalent = "\u{1b}"
        return alert
    }

    static func choice(for response: NSApplication.ModalResponse, canApprove: Bool) -> DataCoreStartOverChoice {
        switch response {
        case .alertFirstButtonReturn: canApprove ? .approve : .decline
        case .alertSecondButtonReturn: canApprove ? .decline : .dismiss
        default: .dismiss
        }
    }

    /// The code step: the code alone below the text. The confirming button
    /// has no key equivalent; Escape is Cancel, which decides nothing.
    static func codeAlert(for request: Phi_Host_V1_StartOverRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = DataCoreStartOverText.codeTitle
        alert.informativeText = DataCoreStartOverText.codeMessage(request)
        let label = NSTextField(labelWithString: request.verificationCode)
        label.font = .monospacedSystemFont(ofSize: 22, weight: .regular)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 260, height: 32)
        alert.accessoryView = label
        alert.addButton(withTitle: DataCoreStartOverText.codeConfirm).keyEquivalent = ""
        alert.addButton(withTitle: DataCoreStartOverText.codeCancel).keyEquivalent = "\u{1b}"
        return alert
    }

    static func answerAlert(for answer: DataCoreStartOverAnswer) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = DataCoreStartOverText.answerTitle(answer)
        switch answer {
        case .approved:
            alert.alertStyle = .informational
            alert.addButton(withTitle: DataCoreStartOverText.ok)
        case .declined:
            alert.alertStyle = .warning
            alert.informativeText = DataCoreStartOverText.compromiseMessage
            alert.addButton(withTitle: DataCoreStartOverText.openAccountPage)
            alert.addButton(withTitle: DataCoreStartOverText.close).keyEquivalent = "\u{1b}"
        case .failed:
            alert.alertStyle = .warning
            alert.addButton(withTitle: DataCoreStartOverText.ok)
        }
        return alert
    }
}
