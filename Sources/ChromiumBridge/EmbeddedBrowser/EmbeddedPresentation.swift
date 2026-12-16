// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
#if !EMBEDDED_BROWSER_TEST
import AppKit
#endif
import Combine

/// The session owns both observers. A panel or menu never outlives its tab.
final class EmbeddedPresentation {
    private var menuObserver: NSObjectProtocol?
    private var filePanelObserver: NSObjectProtocol?

    init(_ session: EmbeddedBrowserSession) {
        filePanelObserver = NotificationCenter.default.addObserver(
            forName: .init("PhiPageFilePanelRequest"), object: nil, queue: nil
        ) { [weak session] notification in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { session?.requestSidebarPanel(notification) }
        }
        menuObserver = NotificationCenter.default.addObserver(
            forName: .init("PhiPageContextMenuRequest"), object: nil, queue: nil
        ) { [weak session] notification in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { session?.requestSidebarMenu(notification) }
        }
    }

    deinit {
        if let filePanelObserver { NotificationCenter.default.removeObserver(filePanelObserver) }
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
    }
}

// Both callbacks originate in the loaded Chromium framework. Only the
// inert menu ID and a bounded set of menu fields go over the socket.
final class SidebarMenu {
    typealias Claim = @convention(block) () -> Void
    typealias Perform = @convention(block) (NSString) -> Void
    static let allowed: Set<String> = [
        "undo", "redo", "cut", "copy", "paste", "pastePlain", "delete", "selectAll",
        "copyLink", "copyLinkText", "saveLink", "copyImage", "copyImageURL", "saveImage", "savePage"
    ]

    let id = UUID()
    let deadline = ContinuousClock.now + .seconds(30)
    let commands: Set<String>
    let perform: Perform
    weak var source: NSView?
    var invalidation: AnyCancellable?

    init(source: NSView, commands: Set<String>, perform: @escaping Perform) {
        self.source = source
        self.commands = commands
        self.perform = perform
    }

    // Foundation erases Objective-C block signatures in dictionaries.
    // Only cast objects from the native block class hierarchy, using
    // the exact signatures agreed with the in-process menu provider.
    static func block(_ value: Any?) -> AnyObject? {
        guard let object = value as? NSObject, let type = NSClassFromString("NSBlock"),
              object.isKind(of: type) else { return nil }
        return object
    }
}

// Both kinds of native request must still belong to the same document
// and the same user-controlled host when the callback runs.
@MainActor
private extension SidebarTab {
    func onPresentationChange(_ tab: Tab, cancel: @escaping () -> Void) -> AnyCancellable {
        let tabID = tab.guid
        return Publishers.Merge3(
            tab.$url.removeDuplicates().dropFirst().map { _ in () },
            tab.$isLoading.removeDuplicates().dropFirst().map { _ in () },
            AgentUserSpaceDriveRegistry.shared.driveStateChanged.filter { $0 == tabID }.map { _ in () }
        ).sink { _ in cancel() }
    }
}

extension EmbeddedBrowserSession {
    private func presentationTab(_ page: SidebarTab) -> Tab? {
        guard sidebarTabs[page.owner] === page, page.hosted != nil, page.permitted(),
              channel.isLive(connectionId: page.owner) else { return nil }
        return page.current()
    }

    fileprivate func requestSidebarPanel(_ notification: Notification) {
        guard let parent = notification.object as? NSWindow,
              let request = notification.userInfo?["request"] as? NSMutableDictionary,
              let panel = request["panel"] as? NSSavePanel else { return }
        let matches = sidebarTabs.values.filter { $0.hosted?.view?.window === parent }
        guard !matches.isEmpty else { return }
        request["cancel"] = true
        let drives = AgentUserSpaceDriveRegistry.shared
        guard matches.count == 1, let page = matches.first, let host = page.hosted,
              let tab = presentationTab(page), page.filePanel == nil,
              !drives.isDriven(tabId: tab.guid), let pid = channel.sidebarPeer(page.owner),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }

        page.filePanel = panel
        let tabID = tab.guid
        page.panelChanges = page.onPresentationChange(tab) { [weak page] in page?.cancelPanel() }

        // The original Chromium delegate retains the security checks and
        // file selection callback. Never send a file URL over the agent socket.
        let validate: @convention(block) () -> Bool = { [weak self, weak page, weak host, weak tab, weak panel] in
            guard let self, let page, let panel, page.filePanel === panel else { return false }
            page.filePanel = nil
            page.panelChanges = nil
            guard let host, let tab, page.hosted === host, self.channel.sidebarPeer(page.owner) == pid,
                  self.presentationTab(page) === tab, !drives.isDriven(tabId: tabID) else { return false }
            return true
        }
        request["validate"] = validate as AnyObject
        request["cancel"] = false
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        DispatchQueue.main.async { [weak self, weak page, weak panel, weak tab, weak host] in
            guard let panel, let page, page.filePanel === panel else { return }
            guard let self, let tab, let host, page.hosted === host, self.presentationTab(page) === tab,
                  self.channel.sidebarPeer(page.owner) == pid, !drives.isDriven(tabId: tabID) else {
                page.cancelPanel()
                return
            }
            panel.orderFrontRegardless()
            if let app = NSApp as? PhiBackgroundApplication {
                app.activateFilePanel(panel)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    fileprivate func requestSidebarMenu(_ notification: Notification) {
        guard let source = notification.object as? NSView,
              let request = notification.userInfo?["request"] as? [String: Any],
              let claim = SidebarMenu.block(request["claim"]) else { return }
        let matches = sidebarTabs.values.filter { $0.ownsMenuSource(source) }
        guard matches.count == 1, let page = matches.first, let tab = presentationTab(page) else { return }

        // Claim synchronously even if a drive just started. In particular,
        // never let a denied request pop a native menu on the hidden shell.
        unsafeBitCast(claim, to: SidebarMenu.Claim.self)()
        page.menu = nil
        let drives = AgentUserSpaceDriveRegistry.shared
        guard !drives.isDriven(tabId: tab.guid),
              let x = SidebarCommand.integer(request["x"]), x <= 4096,
              let y = SidebarCommand.integer(request["y"]), y <= 4096,
              let offered = request["commands"] as? [String],
              let editable = request["isEditable"] as? Bool,
              let raw = SidebarMenu.block(request["perform"]) else { return }
        let commands = offered.filter { SidebarMenu.allowed.contains($0) }
        let menu = SidebarMenu(source: source, commands: Set(commands),
                               perform: unsafeBitCast(raw, to: SidebarMenu.Perform.self))
        var payload: [String: Any] = [
            "attachmentId": page.id.uuidString.lowercased(), "menuId": menu.id.uuidString.lowercased(),
            "x": x, "y": y, "commands": commands, "isEditable": editable
        ]
        for key in ["linkURL", "imageURL"] {
            if let value = request[key] as? String, SidebarCommand.http(value) { payload[key] = value }
        }
        if let text = request["linkText"] as? String { payload["linkText"] = String(text.prefix(1024)) }
        if let selected = request["hasSelection"] as? Bool { payload["hasSelection"] = selected }

        page.menu = menu
        // A reload can commit the same URL. Likewise a drive can start and
        // stop while a menu is open. Invalidate on the transitions themselves.
        menu.invalidation = page.onPresentationChange(tab) { [weak page, weak menu] in
            if page?.menu === menu { page?.menu = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak page, weak menu] in
            if page?.menu === menu { page?.menu = nil }
        }
        if !channel.send(type: SidebarCommand.prefix + "contextMenu", payloadJson: SidebarCommand.encode(payload),
                 connectionId: page.owner) {
            page.menu = nil
        }
    }
}
