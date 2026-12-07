// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Red dot in a Gmail pinned tab's corner while unread inbox mail has arrived
/// in the last hour. Hidden for every other URL. Binding also registers the item with
/// `SitePreviewStore.watch`, which keeps its preview polled.
final class SitePreviewUnreadDot: NSView {
    static let diameter: CGFloat = 6

    private let sidebarWatch = SitePreviewSidebarWatch()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemRed.cgColor
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    @MainActor
    func bind(url: String?, browserState: BrowserState?) {
        sidebarWatch.bind(url: url, browserState: browserState) { [weak self] entry in
            guard case .recentUnreadMail = SitePreviewActivity(entry?.preview, now: Date()) else {
                self?.isHidden = true
                return
            }
            self?.isHidden = false
        }
    }
}
