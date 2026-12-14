// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftUI
import AppKit
import WebKit
private final class DebugWindowDelegate: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

private enum DebugWindowStore {
    #if DEBUG
    static var cardWindow: NSWindow?
    static var cardDelegate: DebugWindowDelegate?
    #endif
    static var sentryWindow: NSWindow?
    static var sentryDelegate: DebugWindowDelegate?

    // Associated object keys for extension message debug panel
    nonisolated(unsafe) static var typeFieldKey: UInt8 = 0
    nonisolated(unsafe) static var requestIdFieldKey: UInt8 = 0
    nonisolated(unsafe) static var payloadTextViewKey: UInt8 = 0
    nonisolated(unsafe) static var panelKey: UInt8 = 0
}

#if DEBUG
/// State for the debug operating-mask preview toggle: which tab wears the
/// mask, and the theme observers held while the preview is on.
private enum OperatingMaskPreviewStore {
    static var masked: (tabId: Int, windowId: Int)?
    static var observers: [NSObjectProtocol] = []
}

private enum ImagePreviewDebugSamples {
    private static let repoRootURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func demoItems() -> [ImagePreviewItem] {
        localItems() + remoteItems()
    }

    private static func localItems() -> [ImagePreviewItem] {
        let localFiles: [(path: String, title: String)] = [
            ("build-scripts/background@2x.png", "Local Debug Background"),
            ("Resources/Assets.xcassets/AppIconCanary.appiconset/512@2x.png", "Local App Icon 512@2x"),
            ("Resources/Assets.xcassets/oobe-pre-animation-frames/oobe-pre-1.imageset/oobe-pre-1.jpg", "Local OOBE Frame")
        ]

        return localFiles.compactMap { sample in
            let fileURL = repoRootURL.appendingPathComponent(sample.path)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return nil
            }

            return ImagePreviewItem(
                id: "debug-local-\(sample.title)",
                source: .localFile(fileURL),
                title: sample.title,
                mimeType: nil,
                suggestedFilename: fileURL.lastPathComponent
            )
        }
    }

    private static func remoteItems() -> [ImagePreviewItem] {
        let remoteFiles: [(url: String, title: String, mimeType: String?)] = [
            ("https://httpbin.org/image/png", "Remote PNG", "image/png"),
            ("https://httpbin.org/image/jpeg", "Remote JPEG", "image/jpeg"),
            ("https://www.gstatic.com/webp/gallery/1.webp", "Remote WebP", "image/webp")
        ]

        return remoteFiles.compactMap { sample in
            guard let url = URL(string: sample.url) else { return nil }
            return ImagePreviewItem(
                id: "debug-remote-\(sample.title)",
                source: .remoteURL(url),
                title: sample.title,
                mimeType: sample.mimeType,
                suggestedFilename: url.lastPathComponent
            )
        }
    }
}
#endif

extension AppController {
    private static let debugMenuThemes: [Theme] = Theme.builtInThemes

    func buildDebugMenuItem() -> NSMenuItem {
        let debugMenu = NSMenu(title: "*DEBUG*")
        let debugMenuItem = NSMenuItem(title: "*DEBUG*", action: nil, keyEquivalent: "")
        debugMenuItem.tag = AppController.debugMenuItemTag
        debugMenuItem.submenu = debugMenu

        let debugSentryItem = NSMenuItem(title: "Debug Sentry",
                                         action: #selector(showSentryDebugWindow(_:)),
                                         keyEquivalent: "")
        debugSentryItem.target = self
        debugMenu.addItem(debugSentryItem)
        #if DEBUG
        let cardItem = NSMenuItem(title: "Holographic Card…", action: #selector(showHolographicCardDebugWindow(_:)), keyEquivalent: "")
        cardItem.target = self
        debugMenu.addItem(cardItem)
        #endif
        
        let deeplinkItem = NSMenuItem(title: "Trigger Deeplink...",
                                      action: #selector(triggerDeeplink(_:)),
                                      keyEquivalent: "")
        deeplinkItem.target = self
        debugMenu.addItem(deeplinkItem)
        
        let clearDataMenuItem = NSMenuItem(title: "Clear Data", action: nil, keyEquivalent: "")
        let clearDataSubmenu = NSMenu(title: "ClearData")
        
        let clearUserDataItem = NSMenuItem(title: "User Data", action: #selector(clearAllUserData(_:)), keyEquivalent: "")
        clearUserDataItem.target = self
        clearDataSubmenu.addItem(clearUserDataItem)
        
        let clearLoginStatusItem = NSMenuItem(title: "Login Status", action: #selector(clearLoginStatus(_:)), keyEquivalent: "")
        clearLoginStatusItem.target = self
        clearDataSubmenu.addItem(clearLoginStatusItem)
        
        clearDataMenuItem.submenu = clearDataSubmenu
        debugMenu.addItem(clearDataMenuItem)

        #if DEBUG && !PHI_OSS_BUILD // destructive server call: internal debug builds only
        let resetSyncItem = NSMenuItem(title: "Force Reset Account Sync Data…",
                                       action: #selector(debugForceResetAccountSync(_:)),
                                       keyEquivalent: "")
        resetSyncItem.target = self
        debugMenu.addItem(resetSyncItem)
        #endif
        
        let sendCardItem = NSMenuItem(
            title: "Send Test Notification Card",
            action: #selector(sendTestNotificationCard(_:)),
            keyEquivalent: ""
        )
        sendCardItem.target = self
        debugMenu.addItem(sendCardItem)

        let sendWorkingCardItem = NSMenuItem(
            title: "Send Test Working Card",
            action: #selector(sendTestWorkingCard(_:)),
            keyEquivalent: ""
        )
        sendWorkingCardItem.target = self
        debugMenu.addItem(sendWorkingCardItem)

        let sendExtMsgItem = NSMenuItem(
            title: "Send Extension Message...",
            action: #selector(showExtensionMessageDialog(_:)),
            keyEquivalent: ""
        )
        sendExtMsgItem.target = self
        debugMenu.addItem(sendExtMsgItem)

#if DEBUG
        let imagePreviewDemoItem = NSMenuItem(
            title: "Open Image Preview Demo",
            action: #selector(openImagePreviewDemo(_:)),
            keyEquivalent: ""
        )
        imagePreviewDemoItem.target = self
        debugMenu.addItem(imagePreviewDemoItem)

        let simulateAgentItem = NSMenuItem(
            title: "Simulate Agent Space Task",
            action: #selector(simulateAgentTask(_:)),
            keyEquivalent: ""
        )
        simulateAgentItem.target = self
        debugMenu.addItem(simulateAgentItem)

        let maskPreviewItem = NSMenuItem(
            title: "Preview Agent Operating Mask",
            action: #selector(toggleOperatingMaskPreview(_:)),
            keyEquivalent: ""
        )
        maskPreviewItem.target = self
        debugMenu.addItem(maskPreviewItem)

        let frameRateItem = NSMenuItem(
            title: "Show FPS Monitor",
            action: #selector(toggleFrameRateMonitor(_:)),
            keyEquivalent: ""
        )
        frameRateItem.target = self
        debugMenu.addItem(frameRateItem)

        let fakeDeletionItem = NSMenuItem(
            title: "Account Deletion Fake Responses",
            action: nil,
            keyEquivalent: ""
        )
        let fakeDeletionMenu = NSMenu(title: "Account Deletion Fake Responses")

        let fakeDeletionOffItem = NSMenuItem(
            title: "Off (Real Network)",
            action: #selector(selectAccountDeletionFakeScenario(_:)),
            keyEquivalent: ""
        )
        fakeDeletionOffItem.target = self
        fakeDeletionOffItem.state = .on
        fakeDeletionMenu.addItem(fakeDeletionOffItem)
        fakeDeletionMenu.addItem(.separator())

        for scenario in AccountDeletionFakeScenario.allCases {
            let item = NSMenuItem(
                title: scenario.menuTitle,
                action: #selector(selectAccountDeletionFakeScenario(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = scenario
            fakeDeletionMenu.addItem(item)
        }

        fakeDeletionItem.submenu = fakeDeletionMenu
        debugMenu.addItem(fakeDeletionItem)

        let credentialPromptItem = NSMenuItem(title: "Credential Prompts", action: nil, keyEquivalent: "")
        let credentialPromptSubmenu = NSMenu(title: "Credential Prompts")
        for (title, kind) in [("Approval — Fill", "fill"),
                              ("Approval — Run", "run"),
                              ("Approval — Reveal", "reveal"),
                              ("Vault Unlock", "unlock")] {
            let item = NSMenuItem(title: title,
                                  action: #selector(debugShowCredentialPrompt(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = kind
            credentialPromptSubmenu.addItem(item)
        }
        credentialPromptItem.submenu = credentialPromptSubmenu
        debugMenu.addItem(credentialPromptItem)
#endif
        
        let themeMenuItem = NSMenuItem(title: "Debug Theme", action: nil, keyEquivalent: "")
        let themeSubmenu = NSMenu(title: "Debug Theme")
        themeSubmenu.delegate = self
        
        let themsTitle = NSMenuItem(title: "Themes", action: nil, keyEquivalent: "")
        themsTitle.isEnabled = false
        themeSubmenu.addItem(themsTitle)

        for theme in Self.debugMenuThemes {
            let item = NSMenuItem(title: theme.name, action: #selector(switchToTheme(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.id
            themeSubmenu.addItem(item)
        }
        
        themeSubmenu.addItem(NSMenuItem.separator())
        let appearance = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        appearance.isEnabled = false
        themeSubmenu.addItem(appearance)
        
        let system = NSMenuItem(title: "System", action: #selector(switchAppearance(_:)), keyEquivalent: "")
        system.representedObject = "system"
        system.target = self
        themeSubmenu.addItem(system)
        
        let light = NSMenuItem(title: "Light", action: #selector(switchAppearance(_:)), keyEquivalent: "")
        light.representedObject = "light"
        light.target = self
        themeSubmenu.addItem(light)
        
        let dark = NSMenuItem(title: "Dark", action: #selector(switchAppearance(_:)), keyEquivalent: "")
        dark.representedObject = "dark"
        dark.target = self
        themeSubmenu.addItem(dark)
        
        themeMenuItem.submenu = themeSubmenu
        debugMenu.addItem(themeMenuItem)
        
        debugMenu.addItem(NSMenuItem.separator())
        
        let openUserDirItem = NSMenuItem(
            title: "Open User Data Directory",
            action: #selector(openUserDataDirectory(_:)),
            keyEquivalent: ""
        )
        openUserDirItem.target = self
        debugMenu.addItem(openUserDirItem)
        
        return debugMenuItem
    }
    
    // MARK: - Theme Switching Actions
    
    private var activeBrowserThemeContext: BrowserThemeContext? {
        NSApp.keyWindow?.browserThemeContext
    }
    
    private var activeBrowserState: BrowserState? {
        (NSApp.keyWindow?.windowController as? BrowserWindowController)?.browserState
    }
    
    private var activeBrowserIsIncognito: Bool {
        activeBrowserState?.isIncognito == true
    }
    
    private func resolvedDebugTheme(for themeId: String) -> Theme {
        Theme.builtInThemes.first(where: { $0.id == themeId }) ?? .default
    }
    
    @objc func switchToTheme(_ sender: NSMenuItem) {
        guard let themeId = sender.representedObject as? String else { return }
        let theme = resolvedDebugTheme(for: themeId)
        
        ThemeManager.shared.registerTheme(theme)
        
        if let context = activeBrowserThemeContext {
            context.setTheme(theme)
            return
        }
    }
    
    
    @objc func switchAppearance(_ sender: NSMenuItem) {
        guard let appearance = sender.representedObject as? String else { return }
        let choice: UserAppearanceChoice
        switch appearance {
        case "dark":
            choice = .dark
        case "light":
            choice = .light
        default:
            choice = .system
        }
        
        if let context = activeBrowserThemeContext {
            if activeBrowserIsIncognito {
                context.setUserAppearanceChoice(.dark)
            } else {
                context.setUserAppearanceChoice(choice)
            }
            return
        }
        
        ThemeManager.shared.setUserAppearanceChoice(choice)
    }
    
    @objc func sendTestNotificationCard(_ sender: Any?) {
        func sendTestMessage(title: String, buttonTitle: String, description: String) {
            let messageId = "debug-\(UUID().uuidString)"
            
            let innerPayload: [String: Any] = [
                "type": "agent_task_request",
                "task_id": messageId,
                "task_type": "research",
                "timestamp": Int64(Date().timeIntervalSince1970 * 1000),
                "title": title,
                "description": description,
                "expires_at": Int64((Date().timeIntervalSince1970 + 60) * 1000),
                "button_title": buttonTitle
            ]
            
            let envelope: [String: Any] = [
                "action": "notification.card.request",
                "messageId": messageId,
                "payload": innerPayload
            ]
            
            guard let jsonData = try? JSONSerialization.data(withJSONObject: envelope),
                  let jsonString = String(data: jsonData, encoding: .utf8) else {
                return
            }
            
            let requestId = "debug-request-\(messageId)"
            _ = PhiChromiumCoordinator.shared.handleExtensionMessage(
                "notification",
                payload: jsonString,
                requestId: requestId,
                senderId: "debug-extension"
            )
        }
        
        sendTestMessage(
            title: "Debug Notification 1",
            buttonTitle: "Run",
            description: "This is a test notification card for debugging purposes 1."
        )
        
        sendTestMessage(
            title: "Debug Notification 2",
            buttonTitle: "Search XXXXXXXXXXXXXXXXXXXXX",
            description: "This is a test notification card for debugging purposes. Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text Long Text"
        )
        
        sendTestMessage(
            title: "Debug Notification 3",
            buttonTitle: "Go",
            description: "This is a test notification card for debugging purposes."
        )
    }

    /// Walks one task through a working card's life: shown, updated twice in
    /// place, then replaced by its result card under the same `task_id`.
    @objc func sendTestWorkingCard(_ sender: Any?) {
        let taskId = "debug-working-\(UUID().uuidString)"
        func send(_ payload: [String: Any], messageId: String) {
            var payload = payload
            payload["task_id"] = taskId
            payload["timestamp"] = Int64(Date().timeIntervalSince1970 * 1000)
            payload["expires_at"] = Int64((Date().timeIntervalSince1970 + 120) * 1000)
            let envelope: [String: Any] = [
                "action": "notification.card.request",
                "messageId": messageId,
                "payload": payload,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: envelope),
                  let json = String(data: data, encoding: .utf8) else { return }
            _ = PhiChromiumCoordinator.shared.handleExtensionMessage(
                "notification", payload: json,
                requestId: "debug-request-\(UUID().uuidString)", senderId: "debug-extension")
        }
        let title = "Search web comments and reviews about the Phi Browser"
        let steps = [
            "Opening search results",
            "Reading 12 reviews on product forums",
            "Comparing what people liked and disliked",
        ]
        for (index, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(index * 4)) {
                send(["kind": "working", "title": title, "description": step],
                     messageId: "\(taskId):working")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(steps.count * 4)) {
            send([
                "kind": "action",
                "task_type": "research",
                "title": title,
                "description": "The comments I found lean positive, but there isn't enough here to call it a broad consensus.",
                "button_title": "View details",
            ], messageId: "\(taskId):report")
        }
    }

#if DEBUG
    @MainActor
    @objc func openImagePreviewDemo(_ sender: Any?) {
        let controller = ImagePreviewWindowController(
            items: ImagePreviewDebugSamples.demoItems(),
            currentIndex: 0
        )
        controller.showWindow(sender)
    }
#endif
    
    @MainActor
    @objc func triggerDeeplink(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Trigger Deeplink"
        alert.informativeText = "Enter the full deeplink URL to handle."
        alert.addButton(withTitle: "Handle")
        alert.addButton(withTitle: "Cancel")

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        textField.stringValue = "phi://native/openpage?page=settings"
        textField.placeholderString = "Input deeplink to trigger"
        alert.accessoryView = textField
        
        if alert.runModal() == .alertFirstButtonReturn {
            let urlString = textField.stringValue
            guard !urlString.isEmpty, let url = URL(string: urlString) else {
                let errorAlert = NSAlert()
                errorAlert.messageText = "Invalid URL"
                errorAlert.informativeText = "The entered text could not be parsed as a valid URL."
                errorAlert.alertStyle = .critical
                errorAlert.addButton(withTitle: "OK")
                errorAlert.runModal()
                return
            }

            let _ = DeeplinkHandler.handle(url)
        }
    }
    
    #if DEBUG
    @MainActor @objc func showHolographicCardDebugWindow(_ sender: Any?) {
        if let window = DebugWindowStore.cardWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Holographic Card Debug"
        window.isReleasedWhenClosed = false
        window.contentViewController = HolographicCardDebugViewController()
        let delegate = DebugWindowDelegate()
        delegate.onClose = {
            DebugWindowStore.cardWindow = nil
            DebugWindowStore.cardDelegate = nil
        }
        window.delegate = delegate
        DebugWindowStore.cardWindow = window
        DebugWindowStore.cardDelegate = delegate
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
    #endif

    @MainActor @objc func showSentryDebugWindow(_ sender: Any?) {
        if let window = DebugWindowStore.sentryWindow {
            window.makeKeyAndOrderFront(nil)
            window.center()
            return
        }

        let hostingController = ThemedHostingController(rootView: CrashSampleView())
        let windowSize = NSSize(width: 560, height: 680)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sentry Crash Samples"
        window.contentViewController = hostingController
        window.isReleasedWhenClosed = false
        window.setContentSize(windowSize)
        window.minSize = NSSize(width: 400, height: 480)

        let delegate = DebugWindowDelegate()
        delegate.onClose = {
            DebugWindowStore.sentryWindow = nil
            DebugWindowStore.sentryDelegate = nil
        }
        window.delegate = delegate

        DebugWindowStore.sentryWindow = window
        DebugWindowStore.sentryDelegate = delegate

        window.center()
        window.makeKeyAndOrderFront(nil)
    }
    
    @MainActor
    @objc func showExtensionMessageDialog(_ sender: Any?) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Send Extension Message"
        panel.isFloatingPanel = true

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 420))
        let margin: CGFloat = 16
        let labelWidth: CGFloat = 70
        let fieldX = margin + labelWidth + 8
        let fieldWidth = 520 - fieldX - margin
        var y: CGFloat = 380

        func addLabel(_ text: String, at yPos: CGFloat) {
            let label = NSTextField(labelWithString: text)
            label.frame = NSRect(x: margin, y: yPos, width: labelWidth, height: 20)
            label.alignment = .right
            container.addSubview(label)
        }

        func addTextField(placeholder: String, value: String, at yPos: CGFloat) -> NSTextField {
            let field = NSTextField(frame: NSRect(x: fieldX, y: yPos, width: fieldWidth, height: 24))
            field.placeholderString = placeholder
            field.stringValue = value
            container.addSubview(field)
            return field
        }

        addLabel("Type:", at: y)
        let typeField = addTextField(placeholder: "showDialog / notification / imagePreview", value: "showDialog", at: y)

        y -= 36
        addLabel("Request ID:", at: y)
        let requestIdField = addTextField(placeholder: "auto-generated if empty", value: "", at: y)

        y -= 30
        addLabel("Payload:", at: y)

        let scrollView = NSScrollView(frame: NSRect(x: fieldX, y: 60, width: fieldWidth, height: y - 50))
        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.autoresizingMask = [.width, .height]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false

        let windowId = BrowserWindowControllersManager.shared.activeWindowController?.windowId ?? 0
        let samplePayload = """
        {
          "sessionId": "debug-\(UUID().uuidString.prefix(8))",
          "windowId": \(windowId),
          "content": {
            "html": "<!DOCTYPE html><html><head><meta charset=\\"utf-8\\"><style>*{margin:0;padding:0;box-sizing:border-box}body{font-family:-apple-system,sans-serif;padding:20px}h2{font-size:16px;margin-bottom:16px}input{width:100%;padding:8px 12px;border:1px solid #ccc;border-radius:6px;font-size:14px;margin-bottom:20px}.actions{display:flex;justify-content:flex-end;gap:8px}button{padding:6px 16px;border-radius:6px;font-size:14px;cursor:pointer;border:none}.cancel{background:#E5E5EA;color:#333}.confirm{background:#007AFF;color:#fff}</style></head><body><h2>Enter your name</h2><input id=\\"nameInput\\" type=\\"text\\" placeholder=\\"Your name...\\"><div class=\\"actions\\"><button class=\\"cancel\\" onclick=\\"phiMacClient.close()\\">Cancel</button><button class=\\"confirm\\" onclick=\\"phiMacClient.postMessage({name:document.getElementById('nameInput').value});phiMacClient.close()\\">OK</button></div></body></html>",
            "title": "Debug Dialog",
            "width": 400,
            "height": 200
          }
        }
        """
        textView.string = samplePayload

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        container.addSubview(scrollView)

        let sendButton = NSButton(title: "Send", target: nil, action: nil)
        sendButton.bezelStyle = .rounded
        sendButton.keyEquivalent = "\r"
        sendButton.frame = NSRect(x: 520 - margin - 80, y: 16, width: 80, height: 28)
        container.addSubview(sendButton)

        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 520 - margin - 80 - 88, y: 16, width: 80, height: 28)
        container.addSubview(cancelButton)

        panel.contentView = container

        sendButton.target = self
        sendButton.action = #selector(debugSendExtensionMessage(_:))
        sendButton.tag = 1

        cancelButton.target = self
        cancelButton.action = #selector(debugSendExtensionMessage(_:))
        cancelButton.tag = 0

        panel.center()
        panel.makeKeyAndOrderFront(nil)

        objc_setAssociatedObject(panel, &DebugWindowStore.typeFieldKey, typeField, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(panel, &DebugWindowStore.requestIdFieldKey, requestIdField, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(panel, &DebugWindowStore.payloadTextViewKey, textView, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(sendButton, &DebugWindowStore.panelKey, panel, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(cancelButton, &DebugWindowStore.panelKey, panel, .OBJC_ASSOCIATION_RETAIN)
    }

    @objc private func debugSendExtensionMessage(_ sender: NSButton) {
        guard let panel = objc_getAssociatedObject(sender, &DebugWindowStore.panelKey) as? NSPanel else { return }

        defer { panel.close() }
        guard sender.tag == 1 else { return }

        guard let typeField = objc_getAssociatedObject(panel, &DebugWindowStore.typeFieldKey) as? NSTextField,
              let requestIdField = objc_getAssociatedObject(panel, &DebugWindowStore.requestIdFieldKey) as? NSTextField,
              let textView = objc_getAssociatedObject(panel, &DebugWindowStore.payloadTextViewKey) as? NSTextView else { return }

        let type = typeField.stringValue
        let payload = textView.string
        let requestId = requestIdField.stringValue.isEmpty
            ? "debug-request-\(UUID().uuidString)"
            : requestIdField.stringValue

        guard !type.isEmpty else { return }

        AppLogInfo("[Debug] Sending extension message - type: \(type), requestId: \(requestId)")
        _ = PhiChromiumCoordinator.shared.handleExtensionMessage(
            type,
            payload: payload,
            requestId: requestId,
            senderId: "debug-extension"
        )
    }

    @objc func openUserDataDirectory(_ sender: Any?) {
        guard let url = AccountController.shared.account?.userDataStorage else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
    }

    #if DEBUG
    /// Routes the account deletion flow through the selected fake scenario
    /// (or back to the real network) and moves the checkmark to the pick.
    /// The selection is in-memory only, so every launch starts on Off.
    @MainActor
    @objc func selectAccountDeletionFakeScenario(_ sender: NSMenuItem) {
        let scenario = sender.representedObject as? AccountDeletionFakeScenario
        AccountDeletionFakeResponses.scenario = scenario
        for item in sender.menu?.items ?? [] {
            item.state = item == sender ? .on : .off
        }
        AppLogInfo("🗑️ [AccountDeletion] Fake responses: \(scenario.map { "\($0)" } ?? "off")")
    }
    #endif

    #if DEBUG
    /// Test harness: spawns a hidden agent Space for the first available profile
    /// and drives AgentSpaceManager directly (no phi-agent / Kensington backend),
    /// so the hidden-spawn, pip badge, and overlay can be exercised locally.
    @MainActor
    @objc func simulateAgentTask(_ sender: Any?) {
        let profileName = ProfileManager.shared.profiles.first?.profileId ?? "Default"
        let taskId = "debug-\(UUID().uuidString)"
        AgentSpaceManager.shared.createAgentSpace(taskId: taskId, profileName: profileName) { spaceId, windowId in
            guard let spaceId, windowId != nil else {
                AppLogWarn("[AgentSpace][debug] simulate failed to spawn")
                return
            }
            AppLogInfo("[AgentSpace][debug] simulated agent Space \(spaceId); switch to its pip to watch")
            AgentSpaceManager.shared.setStatusCaption(taskId: taskId, caption: "Reading the page…")
        }
    }

    @MainActor
    @objc func toggleFrameRateMonitor(_ sender: NSMenuItem) {
        DebugFrameRateMonitor.shared.toggle()
        sender.state = DebugFrameRateMonitor.shared.isRunning ? .on : .off
    }

    /// Test harness for the operating-mask design: wears the real mask — the
    /// native wash with edge lights, and the injected page recolor — on the
    /// key window's active tab without spawning an agent Space, so the style
    /// can be inspected on any page. While on, the preview follows theme and
    /// appearance changes the same way a real task's mask does; note the mask
    /// is also the input barrier, so the page is uninteractable until toggled
    /// off.
    @MainActor
    @objc func toggleOperatingMaskPreview(_ sender: NSMenuItem) {
        if let masked = OperatingMaskPreviewStore.masked {
            AgentAnimationManager.shared.setActive(false, for: masked.tabId)
            AgentPageTheme.shared.clear(windowId: masked.windowId)
            OperatingMaskPreviewStore.observers
                .forEach(NotificationCenter.default.removeObserver)
            OperatingMaskPreviewStore.observers = []
            OperatingMaskPreviewStore.masked = nil
            sender.state = .off
            return
        }

        guard let browserState = activeBrowserState,
              let tabId = browserState.focusingTab?.guid else { return }
        let windowId = browserState.windowId
        AgentAnimationManager.shared.setActive(true, for: tabId)
        Self.applyOperatingMaskPreviewPageTheme(windowId: windowId)
        for name: Notification.Name in
            [.themeDidChange, .appearanceDidChange, .spaceThemeDidChange] {
            let observer = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard let windowId = OperatingMaskPreviewStore.masked?.windowId
                    else { return }
                    AppController.applyOperatingMaskPreviewPageTheme(windowId: windowId)
                }
            }
            OperatingMaskPreviewStore.observers.append(observer)
        }
        OperatingMaskPreviewStore.masked = (tabId, windowId)
        sender.state = .on
    }

    /// Layer 2 of the debug preview, resolved the same way
    /// `AgentSpaceManager.refreshOperatingPageTheme` resolves it for a task.
    /// Static so the theme observers need not capture the controller.
    @MainActor
    private static func applyOperatingMaskPreviewPageTheme(windowId: Int) {
        guard let themeContext = BrowserWindowControllersManager.shared
                .getBrowserState(for: windowId)?.themeContext else { return }
        let appearance = themeContext.currentAppearance
        let color = themeContext.currentTheme.color(
            for: .themeColor, appearance: appearance)
        AgentPageTheme.shared.apply(
            windowId: windowId, themeColor: color, appearance: appearance)
    }

    /// Test harness for the credential dialogs: runs the real coordinator flow
    /// (so a remembered debug grant shows up — and is revocable — in Settings)
    /// without needing an agent connection or a configured provider.
    @MainActor
    @objc func debugShowCredentialPrompt(_ sender: NSMenuItem) {
        switch sender.representedObject as? String {
        case "fill":
            let approved = CredentialAccessCoordinator.shared.requestApproval(
                agentName: "claude", scope: "github.com", kind: .fill,
                purpose: "fill the password field on the GitHub sign-in page")
            AppLogInfo("[Credentials][debug] fill prompt approved=\(approved)")
        case "run":
            let approved = CredentialAccessCoordinator.shared.requestApproval(
                agentName: "deploy-bot", scope: "registry.npmjs.org", kind: .run,
                purpose: "publish the package with npm publish")
            AppLogInfo("[Credentials][debug] run prompt approved=\(approved)")
        case "reveal":
            let approved = CredentialAccessCoordinator.shared.requestApproval(
                agentName: "An agent", scope: "github.com", kind: .reveal, purpose: nil)
            AppLogInfo("[Credentials][debug] reveal prompt approved=\(approved)")
        case "unlock":
            let entered = CredentialAccessCoordinator.shared.promptForUnlock(
                agentName: "claude", scope: "github.com")
            AppLogInfo("[Credentials][debug] unlock prompt entered=\(entered != nil)")
        default:
            break
        }
    }
    #endif
    
    @MainActor
    @objc func clearLoginStatus(_ sender: Any?) {
        guard showQuitAlert() else {
            return
        }
        let dataStore = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()

       
        dataStore.fetchDataRecords(ofTypes: dataTypes) { records in
            WKWebsiteDataStore.default().removeData(ofTypes: dataTypes, for: records) {
                AppLogDebug("✅ All WKWebView cookies, cache, and website data cleared.")
            }
            AuthManager.shared.clearLocalCredentials()
            NSApp.terminate(nil)
        }
        
        LoginController.shared.phase = .login
    }

    @MainActor
    func showQuitAlert() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Please confirm this operation"
        alert.informativeText = " The app will quit immediately after the operation"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Confirm")
        return alert.runModal() == .alertSecondButtonReturn
    }
}

// MARK: - NSMenuDelegate for Theme Menu

extension AppController {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Debug Theme" else { return }
        
        let context = NSApp.keyWindow?.browserThemeContext
        let isIncognito = activeBrowserIsIncognito
        let currentThemeId = context?.currentTheme.id ?? ThemeManager.shared.currentTheme.id
        let appearance = context?.userAppearanceChoice ?? ThemeManager.shared.userAppearanceChoice
        for item in menu.items {
            guard let themeId = item.representedObject as? String else { continue }
            item.state = (themeId == currentThemeId) ? .on : .off
            if ["system", "light", "dark"].contains(themeId) {
                item.state = (themeId == appearance.identifier) ? .on : .off
                if isIncognito {
                    item.isEnabled = (themeId == UserAppearanceChoice.dark.identifier)
                } else {
                    item.isEnabled = true
                }
            } else {
                item.isEnabled = true
            }
        }
    }
}
extension UserAppearanceChoice {
    var identifier: String {
        switch self {
        case .system:
            return "system"
        case .light:
            return "light"
        case .dark:
            return "dark"
        }
    }
}

#if DEBUG && !PHI_OSS_BUILD

/// Debug-only escape hatch for a test account whose last active sync device is
/// gone (an erased VM, a lost Mac), so nobody can reach **Reset sync** and the
/// recovery code is lost. `PUT /keys/v1/reset-operations/{op}` authorizes by the
/// signed-in account (JWT `sub`) and only checks that `device_key_id` is the
/// account's single active device, so this Mac names that device itself:
/// revoke every active device but one, then reset with the remaining one.
/// Server side only; this Mac's local sync state is left as it is.
///
/// Compiled into internal debug builds only (Debug, Debug-Canary). Release,
/// Release-Canary and OpenSource (`PHI_OSS_BUILD`) builds do not contain it.
extension AppController {
    @MainActor @objc func debugForceResetAccountSync(_ sender: Any?) {
        guard AccountController.shared.account != nil else {
            Self.debugSyncResetAlert("Sign in first", "Force reset needs the account's sign-in.")
            return
        }
        let api = KeyEnvelopeAPIClient(tokenProvider: { AuthManager.shared.getAccessTokenSyncly() })
        Task { @MainActor in
            do {
                let active = try await api.listDevices().filter { $0.status == "active" && $0.revokedAt == nil }
                let names = active
                    .map { "• \($0.name) (\($0.platform), \($0.deviceKeyID.prefix(8)))" }
                    .joined(separator: "\n")
                let confirm = NSAlert()
                confirm.alertStyle = .critical
                confirm.messageText = "Delete all sync data for this account?"
                confirm.informativeText = """
                    Server: \(KeyEnvelopeAPIClient.syncBaseURL)
                    Active devices (\(active.count)):
                    \(names.isEmpty ? "none" : names)

                    Every device is removed and all sync data stored on the server for \
                    this account is deleted. This cannot be undone.
                    """
                confirm.addButton(withTitle: "Delete All Sync Data")
                confirm.buttons.first?.hasDestructiveAction = true
                confirm.addButton(withTitle: "Cancel")
                guard confirm.runModal() == .alertFirstButtonReturn else { return }

                for device in active.dropLast() {
                    try await api.revokeDevice(deviceKeyId: device.deviceKeyID)
                }
                // No active device: the server still answers `reset` when the account
                // has no key state either, and 404 `device_not_found` when it does.
                let target = active.last?.deviceKeyID ?? "none"
                let operation = UUID()
                try await api.resetAccount(operationId: operation, deviceKeyId: target)
                AppLogInfo("[debug-sync-reset] reset operation=\(operation) device=\(target) revoked=\(max(active.count - 1, 0))")
                Self.debugSyncResetAlert("Sync data deleted",
                                         "The account's sync data is gone. Quit and relaunch Phi, then set up sync on this Mac as the first device.")
            } catch {
                AppLogError("[debug-sync-reset] failed: \(error)")
                Self.debugSyncResetAlert("Force reset failed", "\(error)")
            }
        }
    }

    @MainActor
    private static func debugSyncResetAlert(_ title: String, _ body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.runModal()
    }
}
#endif
