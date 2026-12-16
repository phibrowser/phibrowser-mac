// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

enum IconPickerSelection: Hashable, Identifiable {
    case phiIcon(id: String)
    case emoji(id: String, text: String)

    /// The grid artwork the implicit "Default" Space has carried since first
    /// launch (`LocalStore.defaultSpaceIconName`), so a newly created Space
    /// opens looking like the Space the user already has rather than like the
    /// picker's first asset.
    static let defaultPhiIconId = "phi-icon-view-grid-add"
    static let defaultSelection = IconPickerSelection.phiIcon(id: defaultPhiIconId)

    private static let phiIconPrefix = "phi:"
    private static let emojiPrefix = "emoji:"

    var id: String {
        storageValue
    }

    var storageValue: String {
        switch self {
        case .phiIcon(let id):
            return Self.phiIconPrefix + id
        case .emoji(let id, _):
            return Self.emojiPrefix + id
        }
    }

    var isEmoji: Bool {
        if case .emoji = self { return true }
        return false
    }

    /// Rasterize the same artwork as the sidebar at twice the NTP row size.
    @MainActor
    func pngDataURL() -> String? {
        let size = NSSize(width: 32, height: 32)
        guard let image = image(size: size.width) else { return nil }
        let canvas = NSImage(size: size, flipped: false) { bounds in
            image.draw(in: bounds)
            return true
        }
        guard let data = canvas.pngData() else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }

    static func fromStorageValue(_ value: String,
                                 emojiCatalog: EmojiCatalog? = nil) -> IconPickerSelection? {
        if value.hasPrefix(Self.phiIconPrefix) {
            let storedId = String(value.dropFirst(Self.phiIconPrefix.count))
            guard let canonicalId = PhiIconCatalog.canonicalId(for: storedId) else { return nil }
            return .phiIcon(id: canonicalId)
        }

        if value.hasPrefix(Self.emojiPrefix) {
            let id = String(value.dropFirst(Self.emojiPrefix.count))
            let catalog = emojiCatalog ?? .shared
            guard let text = catalog.text(for: id) else { return nil }
            return .emoji(id: id, text: text)
        }

        return nil
    }
}
