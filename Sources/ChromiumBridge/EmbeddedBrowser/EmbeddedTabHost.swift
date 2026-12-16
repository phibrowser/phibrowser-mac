// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

struct EmbeddedViewRequest: Decodable {
    let selectionId: String?
    let attachmentId: UUID
    let targetId: String
    let profileId: String
    let runnerPid: Int32?
    let driverPid: Int32?
    let serviceName: String?
    let width: Int32?
    let height: Int32?

    var expectedService: String { "com.phibrowser.athena.view." + attachmentId.uuidString.lowercased() }

    var size: (Int32, Int32)? {
        guard let width, let height, (1...4096).contains(width), (1...4096).contains(height) else { return nil }
        return (width, height)
    }

    var identity: [String: Any] {
        ["attachmentId": attachmentId.uuidString.lowercased(), "targetId": targetId, "profileId": profileId]
    }

    func matches(_ other: Self) -> Bool {
        attachmentId == other.attachmentId && targetId.utf8.elementsEqual(other.targetId.utf8)
            && profileId.utf8.elementsEqual(other.profileId.utf8)
    }

    func result(_ phase: String) -> String {
        var payload = identity
        payload["phase"] = phase
        if let size, phase != "returned" {
            payload["width"] = size.0
            payload["height"] = size.1
        }
        return SidebarCommand.encode(payload)
    }
}

#if !EMBEDDED_BROWSER_TEST
import AppKit

// Each authenticated Athena socket may host a single existing target.
// Keep UI references weak. A tab close must never be undone by a return.
@MainActor
final class EmbeddedTabHost {
    let request: EmbeddedViewRequest
    let requester: String
    let driver: String
    let session: AnyObject
    let lease: WebContentHostView.RemotePresentation
    weak var tab: Tab?
    weak var container: WebContentHostView?
    weak var view: NSView?
    weak var window: NSWindow?

    init?(request: EmbeddedViewRequest, requester: String, driver: String, tab: Tab) {
        guard let size = request.size, let service = request.serviceName,
              service == request.expectedService, let view = tab.webContentView,
              let container = view.superview as? WebContentHostView, !container.isFrameSyncPaused,
              let window = view.window, view.translatesAutoresizingMaskIntoConstraints,
              !view.isHidden, let lease = container.beginRemotePresentation(of: view)
        else { return nil }
        guard let session = PhiAttachPairedView(view, service, size.0, size.1) else {
            lease.finish(restore: true)
            return nil
        }
        self.lease = lease
        self.request = request
        self.requester = requester
        self.driver = driver
        self.session = session as AnyObject
        self.tab = tab
        self.container = container
        self.view = view
        self.window = window
        if let current = window.firstResponder as? NSView, current.isDescendant(of: view) {
            window.makeFirstResponder(nil)
        }
        view.isHidden = true
    }

    func matches(_ tab: Tab?) -> Bool {
        guard let tab, let view, let container, let window else { return false }
        return self.tab === tab && tab.webContentView === view &&
            view.superview === container && view.window === window && lease.matches(view) && PhiPairedViewConnected(session)
    }

    func restore(sameTab: Bool, activate: Bool) -> Bool {
        let valid = sameTab && tab?.webContentView === view
        let success = lease.finish(restore: valid) { PhiDetachGuest(session) }
        guard let view, let window else { return false }
        if activate && success {
            guard ApplicationState.promoteAthenaBrowser() else { return false }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.makeFirstResponder(view)
        }
        return success && view.window === window
    }

}
#endif
