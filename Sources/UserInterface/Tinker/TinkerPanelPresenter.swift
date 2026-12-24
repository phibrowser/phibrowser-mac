// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

private final class TinkerPanel: NSPanel {
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1b}" {
            performClose(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    /// Close Tab would otherwise reach the browser window behind the panel.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ShortcutsKey.eventKeys(for: event)?.matches(Shortcuts.key(for: .IDC_CLOSE_TAB)) == true {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The browser is often the key window while the user tries things out.
    /// Becoming key first lets the click that returns here act on a control.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isKeyWindow {
            makeKey()
        }
        super.sendEvent(event)
    }
}

/// Shows the Tinker panel, which floats beside the browser so every change is
/// seen as it is made.
@MainActor
final class TinkerPanelPresenter {
    static let shared = TinkerPanelPresenter()

    private static let frameName = "Tinker"

    private var panel: NSPanel?

    func show() {
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        // Settings would cover the page whose changes the user is about to watch.
        let browserWindow = BrowserWindowControllersManager.shared.activeWindowController?.window
        browserWindow?.orderFront(nil)
        let panel = makePanel()
        if !panel.setFrameUsingName(Self.frameName),
           let visibleFrame = (browserWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(
                x: visibleFrame.maxX - panel.frame.width - 24,
                y: visibleFrame.maxY - 24
            ))
        }
        panel.setFrameAutosaveName(Self.frameName)
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        // No slider should look picked before the user touches one.
        panel.makeFirstResponder(nil)
    }

    func makePanel() -> NSPanel {
        let panel = TinkerPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = NSLocalizedString("tinker.title", value: "Tinker", comment: "Tinker panel - Window title; the name of the feature that adjusts small interface details")
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // Stays beside the browser when its window enters full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let hostingController = ThemedHostingController(rootView: TinkerView())
        panel.contentViewController = hostingController
        panel.setContentSize(hostingController.view.fittingSize)
        return panel
    }
}
