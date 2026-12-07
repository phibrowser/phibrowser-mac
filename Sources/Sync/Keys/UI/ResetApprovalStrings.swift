// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The user-facing copy for answering another Mac's request to start sync over, on a Mac that is
/// set up for sync (docs/sync.md, "Answering a request to start over on a Mac that is set up for
/// sync"). The "Was that you?" alert, its follow-ups and the Settings → Sync banner all read it.
/// Dates go through `ResetRequestStrings.formatted`, the requesting Mac's side's formatter.
enum ResetApprovalStrings {
    // MARK: "Was that you?" alert

    static let promptTitle = NSLocalizedString("sync.resetApproval.prompt.title",
        value: "Was that you?",
        comment: "Alert title on a Mac set up for sync when another Mac has asked to delete the account's sync data and start sync over")

    /// The alert's text: who asked, when, and from when that Mac can delete the data (nothing is
    /// deleted at that date by itself: the requesting Mac must press Continue then).
    static func promptMessage(name: String, platform: String, requestedAt: Date, deletesAt: Date) -> String {
        String(format: NSLocalizedString("sync.resetApproval.prompt.message",
            value: "“%1$@” (%2$@) asked on %3$@ to delete the sync data stored for this account and start sync over. That Mac can delete it from %4$@.\n\nChoose Yes only if you asked for this on that Mac: that Mac then gets access to your synced data, and nothing is deleted. If you don’t recognize this Mac, choose No.",
            comment: "Alert text on a Mac set up for sync when another Mac asked to start sync over; %1$@ is the requesting Mac's name, %2$@ its platform such as macOS, %3$@ the date and time it asked, %4$@ the date and time from which that Mac can delete the account's sync data"),
            name, platform, ResetRequestStrings.formatted(requestedAt), ResetRequestStrings.formatted(deletesAt))
    }

    /// The alert's text after the request's date, when this Mac can no longer let that Mac join
    /// (review finding 4).
    static func promptMessageAfterDate(name: String) -> String {
        String(format: NSLocalizedString("sync.resetApproval.prompt.messageAfterDate",
            value: "“%@” asked to start sync over, and the time to let it join from this Mac has passed. If that was not you, decline now to keep your synced data. If it was you and you want to keep your data, cancel the request on that Mac, then set up sync there again and approve it in Settings → Sync on this Mac.",
            comment: "Alert text on a Mac set up for sync when another Mac's request to start sync over is past its date and can no longer be approved; %@ is the requesting Mac's name"),
            name)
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

    // MARK: Code step after Yes

    static let codeTitle = NSLocalizedString("sync.resetApproval.code.title",
        value: "Check the code",
        comment: "Title of the step after Yes on another Mac's request to start sync over: compare the verification code with the one that Mac shows")

    static func codeMessage(name: String) -> String {
        String(format: NSLocalizedString("sync.resetApproval.code.message",
            value: "“%@” shows this code on its start-over page or in Settings → Sync. Let it join only if it shows the same code. If the codes are different, cancel, then decline the request in Settings → Sync.",
            comment: "Text of the code step after Yes on another Mac's request to start sync over; %@ is the requesting Mac's name; the code is shown below the text"),
            name)
    }

    static let codeConfirm = NSLocalizedString("sync.resetApproval.code.confirm",
        value: "Same code, let it join",
        comment: "Button of the code step: the requesting Mac shows the same code; lets that Mac join sync")

    static let codeCancel = NSLocalizedString("sync.resetApproval.code.cancel",
        value: "Cancel",
        comment: "Button of the code step that closes it without answering; the request stays in Settings → Sync")

    // MARK: Outcomes

    static let approvedMessage = NSLocalizedString("sync.resetApproval.approved",
        value: "That Mac can now set up sync. Nothing was deleted.",
        comment: "Shown after the user approved another Mac's request to start sync over")

    static let compromiseTitle = NSLocalizedString("sync.resetApproval.compromise.title",
        value: "Someone may have access to your account.",
        comment: "Shown after the user declined a request to start sync over that they did not make")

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

    // The approval error copy the Settings → Sync pane already shows (same keys, values and
    // comments as `DevicesSettingViewModel`), so an answer that failed reads the same everywhere.

    static let lockedError = NSLocalizedString("sync.devices.error.locked",
        value: "This device isn’t unlocked yet.",
        comment: "Devices settings - error shown when approving a device before this device is unlocked")

    static let requestExpiredError = NSLocalizedString("sync.devices.error.requestExpired",
        value: "That request already expired.",
        comment: "Devices settings - error shown when approving a request that already expired")

    static let requestFailedError = NSLocalizedString("sync.settings.requestFailed",
        value: "Couldn’t load sync information. Check your connection and retry.",
        comment: "Sync settings request failed")

    // MARK: Settings → Sync banner

    static let bannerTitle = NSLocalizedString("sync.resetApproval.banner.title",
        value: "A Mac asked to start sync over",
        comment: "Settings → Sync - title of the banner shown while another Mac's request to delete the account's sync data and start over is pending")

    static func bannerDetail(name: String, platform: String, requestedAt: Date, deletesAt: Date) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detail",
            value: "“%1$@” (%2$@) asked on %3$@ to delete this account’s sync data and start over. That Mac can delete it from %4$@. Approve only if you asked for this on that Mac: that Mac then gets access to your synced data.",
            comment: "Settings → Sync - detail of the start over request banner; %1$@ is the requesting Mac's name, %2$@ its platform such as macOS, %3$@ the date and time it asked, %4$@ the date and time from which that Mac can delete the account's sync data"),
            name, platform, ResetRequestStrings.formatted(requestedAt), ResetRequestStrings.formatted(deletesAt))
    }

    /// The banner's text after the request's date: decline only (review finding 4).
    static func bannerDetailAfterDate(name: String) -> String {
        String(format: NSLocalizedString("sync.resetApproval.banner.detailAfterDate",
            value: "“%@” asked to start sync over. It can no longer join from here. Decline if this was not you.",
            comment: "Settings → Sync - detail of the start over request banner once the request is past its date and can only be declined; %@ is the requesting Mac's name"),
            name)
    }

    static let bannerApprove = NSLocalizedString("sync.resetApproval.banner.approve",
        value: "Approve",
        comment: "Settings → Sync - banner button that lets the Mac that asked to start sync over join instead; nothing is deleted")

    static let bannerDecline = NSLocalizedString("sync.resetApproval.banner.decline",
        value: "Decline",
        comment: "Settings → Sync - banner button that declines another Mac's request to start sync over")

    /// Shown in the waiting-for-approval list on the request's own join row, in place of the
    /// verification code the requesting Mac does not display.
    static let listRowHint = NSLocalizedString("sync.resetApproval.listRow.hint",
        value: "Asked to start sync over. Answer above.",
        comment: "Settings → Sync - note on the waiting-for-approval row of a Mac that asked to start sync over; the banner above has the Approve and Decline buttons")
}
