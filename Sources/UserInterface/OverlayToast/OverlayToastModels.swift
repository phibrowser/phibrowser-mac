// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

enum OverlayToastPlacement: String, CaseIterable, Equatable {
    case topCenter
    case topTrailing
}

enum OverlayToastTarget: Equatable {
    case activeWindow
    case windowId(Int)
}

/// One optional action on a toast ("Undo", "Show in Finder", or the whole card).
/// Excluded from equality: the closure has no identity, and two toasts with
/// the same id are the same toast.
struct OverlayToastAction {
    let title: String
    var isBordered: Bool = false
    var usesWholeToast: Bool = false
    let handler: @MainActor () -> Void
}

struct OverlayToastItem: Identifiable, Equatable {
    let id: UUID
    let title: String
    let message: String?
    let duration: TimeInterval
    let placement: OverlayToastPlacement
    var shareURLs: [URL] = []
    var action: OverlayToastAction?
    /// Shown before `action`; used when a toast asks the user to choose.
    var secondaryAction: OverlayToastAction?
    var messageKeycap: String? = nil
    /// Overrides the window's appearance. Liquid Glass on macOS follows the
    /// appearance, not the content below it, so a toast over a page of the
    /// opposite lightness has to match the page itself.
    var colorScheme: ColorScheme? = nil

    static func == (lhs: OverlayToastItem, rhs: OverlayToastItem) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.message == rhs.message
            && lhs.messageKeycap == rhs.messageKeycap
            && lhs.colorScheme == rhs.colorScheme
            && lhs.duration == rhs.duration
            && lhs.placement == rhs.placement
            && lhs.shareURLs == rhs.shareURLs
            && (lhs.action == nil) == (rhs.action == nil)
            && (lhs.secondaryAction == nil) == (rhs.secondaryAction == nil)
            && lhs.action?.usesWholeToast == rhs.action?.usesWholeToast
    }
}
