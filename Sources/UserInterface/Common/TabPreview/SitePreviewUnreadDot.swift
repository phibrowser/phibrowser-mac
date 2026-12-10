// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Red dot in a pinned tab's corner while Gmail has unread inbox mail from the
/// last hour or Google Calendar has an event starting in the next hour, unless
/// the dot is turned off in settings. Hidden for every other URL.
/// Binding also registers the item with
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
            let showsDot = switch SitePreviewActivity(entry?.preview, now: Date()) {
            case .recentUnreadMail, .upcomingEvents: SitePreviewStore.shared.showsDot
            default: false
            }
            self?.isHidden = !showsDot
        }
    }
}
