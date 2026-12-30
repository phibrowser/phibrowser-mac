// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// What a decision on another device's request to join says (ABI 1.60); nil
/// when it needs no words.
enum DataCoreJoinRequestText {
    static func message(_ outcome: Phi_Host_V1_JoinRequestDecisionOutcome?) -> String? {
        switch outcome {
        case .approved?, .denied?, .alreadyResolved?: nil
        // The decline of a request to start sync over (ABI 1.61): its warning
        // is an alert of its own (`DataCoreStartOverAnswer.declined`).
        case .declinedStartOver?: nil
        case .expired?:
            NSLocalizedString("sync.devices.error.requestExpired", value: "That request already expired.",
                              comment: "Devices settings - error shown when approving a request that already expired")
        case .changed?:
            NSLocalizedString("sync.core.devices.requestChanged",
                              value: "This request changed. Compare the code on the other device again.",
                              comment: "Devices settings - the request to join no longer matches the code that was shown")
        case .notReady?:
            NSLocalizedString("sync.core.devices.notReady", value: "Sync on this Mac isn’t ready yet. Try again in a moment.",
                              comment: "Devices settings - a request to join cannot be approved before this Mac's sync is ready")
        case .notEnrolled?:
            NSLocalizedString("sync.core.devices.notEnrolled", value: "This Mac can’t approve devices for this account.",
                              comment: "Devices settings - the sync service does not take this Mac as an approver")
        case .notSignedIn?:
            NSLocalizedString("sync.status.pause.failure.signInExpired", value: "Your sign-in needs to be renewed.",
                              comment: "Sync status - the sync service refused the sign-in")
        case .unavailable?, .busy?, .unspecified?, .UNRECOGNIZED(_)?, nil:
            NSLocalizedString("sync.settings.requestFailed",
                              value: "Couldn’t load sync information. Check your connection and retry.",
                              comment: "Sync settings request failed")
        }
    }
}

/// The copy of answering another device's request to start sync over: the
/// development line's `ResetApprovalStrings` at `3d5863f2`, with its catalog
/// keys and wording ("Mac" as there).
enum DataCoreStartOverText {
    static let promptTitle = NSLocalizedString("sync.resetApproval.prompt.title",
        value: "Was that you?",
        comment: "Alert title on a Mac set up for sync when another Mac has asked to delete the account's sync data and start sync over")

    /// The alert's text: who asked, when, and from when that device can
    /// delete the data. Nothing is deleted at that date by itself.
    static func promptMessage(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.prompt.message",
            value: "“%1$@” (%2$@) asked on %3$@ to delete the sync data stored for this account and start sync over. That Mac can delete it from %4$@.\n\nChoose Yes only if you asked for this on that Mac: that Mac then gets access to your synced data, and nothing is deleted. If you don’t recognize this Mac, choose No.",
            comment: "Alert text on a Mac set up for sync when another Mac asked to start sync over; %1$@ is the requesting Mac's name, %2$@ its platform such as macOS, %3$@ the date and time it asked, %4$@ the date and time from which that Mac can delete the account's sync data"),
            request.name, platformName(request.platform), formatted(ms: request.createdMs),
            formatted(ms: request.executeAfterMs))
    }

    /// The alert's text once this Mac can no longer let that device join.
    static func promptMessageAfterDate(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.prompt.messageAfterDate",
            value: "“%@” asked to start sync over, and the time to let it join from this Mac has passed. If that was not you, decline now to keep your synced data. If it was you and you want to keep your data, cancel the request on that Mac, then set up sync there again and approve it in Settings → Sync on this Mac.",
            comment: "Alert text on a Mac set up for sync when another Mac's request to start sync over is past its date and can no longer be approved; %@ is the requesting Mac's name"),
            request.name)
    }

    static let promptApprove = NSLocalizedString("sync.resetApproval.prompt.approve",
        value: "Yes, let that Mac join",
        comment: "Alert button: the request to start sync over was the user's own; approves the requesting Mac so it joins sync and nothing is deleted")

    static let promptDecline = NSLocalizedString("sync.resetApproval.prompt.decline",
        value: "No, it wasn’t me",
        comment: "Alert button: the user did not ask to start sync over; declines the request")

    static let promptNotNow = NSLocalizedString("sync.resetApproval.prompt.notNow",
        value: "Not Now",
        comment: "Alert button that closes the start over alert without answering; the request stays in Settings → Sync")

    static let bannerTitle = NSLocalizedString("sync.resetApproval.banner.title",
        value: "A Mac asked to start sync over",
        comment: "Settings → Sync - title of the banner shown while another Mac's request to delete the account's sync data and start over is pending")

    static func bannerDetail(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detail",
            value: "“%1$@” (%2$@) asked on %3$@ to delete this account’s sync data and start over. That Mac can delete it from %4$@. Approve only if you asked for this on that Mac: that Mac then gets access to your synced data.",
            comment: "Settings → Sync - detail of the start over request banner; %1$@ is the requesting Mac's name, %2$@ its platform such as macOS, %3$@ the date and time it asked, %4$@ the date and time from which that Mac can delete the account's sync data"),
            request.name, platformName(request.platform), formatted(ms: request.createdMs),
            formatted(ms: request.executeAfterMs))
    }

    static func bannerDetailAfterDate(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detailAfterDate",
            value: "“%@” asked to start sync over. It can no longer join from here. Decline if this was not you.",
            comment: "Settings → Sync - detail of the start over request banner once the request is past its date and can only be declined; %@ is the requesting Mac's name"),
            request.name)
    }

    static let bannerApprove = NSLocalizedString("sync.resetApproval.banner.approve",
        value: "Approve",
        comment: "Settings → Sync - banner button that lets the Mac that asked to start sync over join instead; nothing is deleted")

    static let bannerDecline = NSLocalizedString("sync.resetApproval.banner.decline",
        value: "Decline",
        comment: "Settings → Sync - banner button that declines another Mac's request to start sync over")

    static let codeTitle = NSLocalizedString("sync.resetApproval.code.title",
        value: "Check the code",
        comment: "Title of the step after Yes on another Mac's request to start sync over: compare the verification code with the one that Mac shows")

    /// The step's text; the alert shows the code below it.
    static func codeMessage(_ request: Phi_Host_V1_StartOverRequest) -> String {
        String(format: NSLocalizedString("sync.resetApproval.code.message",
            value: "“%@” shows this code on its start-over page or in Settings → Sync. Let it join only if it shows the same code. If the codes are different, cancel, then decline the request in Settings → Sync.",
            comment: "Text of the code step after Yes on another Mac's request to start sync over; %@ is the requesting Mac's name; the code is shown below the text"),
            request.name)
    }

    static let codeConfirm = NSLocalizedString("sync.resetApproval.code.confirm",
        value: "Same code, let it join",
        comment: "Button of the code step: the requesting Mac shows the same code; lets that Mac join sync")

    static let codeCancel = NSLocalizedString("sync.resetApproval.code.cancel",
        value: "Cancel",
        comment: "Button of the code step that closes it without answering; the request stays in Settings → Sync")

    static func answerTitle(_ answer: DataCoreStartOverAnswer?) -> String {
        switch answer {
        case .approved?:
            NSLocalizedString("sync.resetApproval.approved",
                value: "That Mac can now set up sync. Nothing was deleted.",
                comment: "Shown after the user approved another Mac's request to start sync over")
        case .declined?:
            NSLocalizedString("sync.resetApproval.compromise.title",
                value: "Someone may have access to your account.",
                comment: "Shown after the user declined a request to start sync over that they did not make")
        case .failed(let outcome)?:
            DataCoreJoinRequestText.message(outcome)
                ?? DataCoreJoinRequestText.message(.unavailable) ?? ""
        case nil:
            ""
        }
    }

    static let compromiseMessage = NSLocalizedString("sync.resetApproval.compromise.message",
        value: "Change your password and review your signed-in devices.",
        comment: "Text under the warning shown after the user declined a request to start sync over that they did not make")

    static let openAccountPage = NSLocalizedString("sync.resetApproval.compromise.openAccount",
        value: "Open Account Page",
        comment: "Button on the warning shown after declining a request to start sync over; opens the Phi account web page")

    static let close = NSLocalizedString("sync.resetApproval.close",
        value: "Close",
        comment: "Button that closes an alert about another Mac's request to start sync over")

    static let ok = NSLocalizedString("sync.resetApproval.ok",
        value: "OK",
        comment: "Button that closes the message shown after answering another Mac's request to start sync over")

    /// A date of the service, in milliseconds since 1970, in the user's
    /// locale (medium date, short time, as the development line shows it).
    static func formatted(ms: Int64) -> String {
        DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000),
                                      dateStyle: .medium, timeStyle: .short)
    }

    /// The service keeps a device's platform in lowercase (`macos`); it is
    /// shown as the product's name, which is not translated. An unknown
    /// platform is shown unchanged.
    static func platformName(_ platform: String) -> String {
        switch platform.lowercased() {
        case "macos": "macOS"
        case "ios": "iOS"
        case "ipados": "iPadOS"
        case "windows": "Windows"
        case "linux": "Linux"
        case "android": "Android"
        case "chromeos": "ChromeOS"
        default: platform
        }
    }
}
