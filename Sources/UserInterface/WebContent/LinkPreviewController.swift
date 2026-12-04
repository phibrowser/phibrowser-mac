// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import WebKit

/// Shows a small preview of the page behind a link while the pointer rests on
/// it and Option is held.
///
/// Chromium reports the hovered link through `targetURLChanged`; this
/// controller turns that into a floating, mouse-transparent panel. The page is
/// loaded by WebKit in a non-persistent data store, so a preview never sends
/// the user's cookies and leaves nothing behind. Private windows get no
/// preview.
@MainActor
final class LinkPreviewController {
    static let shared = LinkPreviewController()

    /// UserDefaults key; the preview is on unless this is set to false.
    static let enabledDefaultsKey = "phi.linkPreview.enabled"

    private static let size = CGSize(width: 420, height: 280)
    private static let dwell: TimeInterval = 0.6

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var pendingShow: DispatchWorkItem?
    private var shownURL: String?
    private var resignObserver: NSObjectProtocol?

    private init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    /// Called whenever the hovered link of a window changes; an empty `url`
    /// means the pointer left the link.
    func hoveredLinkChanged(to url: String, isIncognito: Bool) {
        pendingShow?.cancel()
        pendingShow = nil
        guard !url.isEmpty else {
            hide()
            return
        }
        guard Self.isEnabled, !isIncognito, Self.isWebURL(url) else {
            hide()
            return
        }
        guard url != shownURL else { return }
        hide()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                // Option is checked when the dwell ends, so holding it a moment
                // after the pointer arrives still works.
                guard NSEvent.modifierFlags.contains(.option) else { return }
                self?.show(url)
            }
        }
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwell, execute: work)
    }

    private static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    private static func isWebURL(_ urlString: String) -> Bool {
        guard let scheme = URL(string: urlString)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func show(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(origin: .zero, size: Self.size), configuration: configuration)
        webView.pageZoom = 0.5
        webView.load(URLRequest(url: url))

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        webView.wantsLayer = true
        webView.layer?.cornerRadius = 10
        webView.layer?.masksToBounds = true
        panel.contentView = webView
        panel.setFrameOrigin(Self.origin(for: Self.size))
        panel.orderFrontRegardless()

        self.panel = panel
        self.webView = webView
        shownURL = urlString
    }

    func hide() {
        pendingShow?.cancel()
        pendingShow = nil
        panel?.orderOut(nil)
        webView?.stopLoading()
        panel = nil
        webView = nil
        shownURL = nil
    }

    /// Below and to the right of the pointer, moved back inside the screen.
    private static func origin(for size: CGSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        var origin = NSPoint(x: mouse.x + 16, y: mouse.y - size.height - 20)
        if let frame = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.visibleFrame {
            origin.x = min(max(origin.x, frame.minX + 8), frame.maxX - size.width - 8)
            if origin.y < frame.minY + 8 { origin.y = mouse.y + 20 }
            origin.y = min(origin.y, frame.maxY - size.height - 8)
        }
        return origin
    }
}
