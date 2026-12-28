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

    /// Closes Settings, so a control in it calls this on the next run loop
    /// turn.
    func show() {
        // The page whose changes the user is about to watch: its window is the
        // main one from here on, as the panel never is, and looks active.
        let browserWindow = BrowserWindowControllersManager.shared.activeWindowController?.window
        browserWindow?.makeKeyAndOrderFront(nil)
        AppController.shared.settingsWindowController?.close()
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = makePanel()
        if !panel.setFrameUsingName(Self.frameName),
           let visibleFrame = (browserWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(
                x: visibleFrame.maxX - panel.frame.width - 24,
                y: visibleFrame.maxY - 24
            ))
        }
        if let visibleFrame = (panel.screen ?? browserWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrame(Self.fitting(panel.frame, in: visibleFrame), display: false)
        }
        panel.setFrameAutosaveName(Self.frameName)
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        // No slider should look picked before the user touches one.
        panel.makeFirstResponder(nil)
    }

    /// `frame`, shortened from its bottom to stay within `visibleFrame`.
    static func fitting(_ frame: NSRect, in visibleFrame: NSRect) -> NSRect {
        let top = min(frame.maxY, visibleFrame.maxY)
        let height = min(frame.height, max(top - visibleFrame.minY, TinkerView.minHeight))
        return NSRect(x: frame.minX, y: top - height, width: frame.width, height: height)
    }

    func makePanel() -> NSPanel {
        let panel = TinkerPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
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
