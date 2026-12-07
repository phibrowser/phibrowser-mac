// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine

/// Red dot on a Gmail pinned tab or bookmark favicon while its account has
/// unread inbox mail. Hidden for every other URL. Binding also registers the
/// item with `SitePreviewStore.watch`, which keeps its preview polled.
final class SitePreviewUnreadDot: NSView {
    static let diameter: CGFloat = 8

    private var key: SitePreviewStore.Key?
    private var watch: AnyCancellable?
    private var entriesSubscription: AnyCancellable?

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
        let key = url.flatMap { url in
            browserState.map { SitePreviewStore.Key(profileID: $0.profileId, url: url) }
        }
        guard key != self.key else { return }
        self.key = key
        watch = nil
        entriesSubscription = nil
        isHidden = true
        guard let key, let browserState else { return }
        let store = SitePreviewStore.shared
        watch = store.watch(key: key, windowID: browserState.windowId)
        entriesSubscription = store.$entries
            .map { SitePreviewStore.hasUnreadMail($0[key]) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasUnread in
                MainActor.assumeIsolated {
                    guard let self, self.key == key else { return }
                    self.isHidden = !hasUnread
                }
            }
    }
}
