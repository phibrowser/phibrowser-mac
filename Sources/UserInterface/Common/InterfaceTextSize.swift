// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Text size of the browser chrome: sidebar tabs and bookmarks, the tab
/// strip, the bookmark bar, the address bar and the omnibox. Page zoom is
/// separate and unaffected.
///
/// Rules:
/// - Fonts: every base size is multiplied by `fontScale` and rounded to whole
///   points (13 -> 15 / 17, 12 -> 14 / 16, 11 -> 13 / 14, 10 -> 12 / 13).
/// - Rows: a text row keeps its vertical padding and grows by `rowGrowth` per
///   stacked line, the growth of the 13pt title line (16 -> 18 / 21) rounded
///   up to an even value so content stays pixel-centered on 1x displays.
/// - Icons, favicons, buttons and widths keep their base sizes.
/// - The Omnibox input has its own sizes (`omniboxInputFontSize`), shared by
///   typed text and placeholder.
enum InterfaceTextSize: String, CaseIterable {
    case standard
    case large
    case larger

    /// Posted after the user picks another size. SwiftUI views can instead
    /// read `PhiPreferences.GeneralSettings.interfaceTextSizeKey` through `@AppStorage`.
    static let didChangeNotification = Notification.Name("PhiInterfaceTextSizeDidChange")

    static var current: InterfaceTextSize {
        PhiPreferences.GeneralSettings.loadInterfaceTextSize()
    }

    var fontScale: CGFloat {
        switch self {
        case .standard: 1
        case .large: 1.15
        case .larger: 1.3
        }
    }

    var rowGrowth: CGFloat {
        switch self {
        case .standard: 0
        case .large: 2
        case .larger: 6
        }
    }

    var omniboxInputFontSize: CGFloat {
        switch self {
        case .standard: 14
        case .large: 17
        case .larger: 19
        }
    }

    func fontSize(_ base: CGFloat) -> CGFloat {
        (base * fontScale).rounded()
    }

    func font(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: fontSize(base), weight: weight)
    }

    func lineHeight(_ base: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        let font = font(base, weight: weight)
        return ceil(font.ascender - font.descender + font.leading)
    }

    func rowHeight(_ base: CGFloat, lines: Int = 1) -> CGFloat {
        base + rowGrowth * CGFloat(lines)
    }
}

extension InterfaceTextSize {
    /// Base values at `.standard`, equal to the sizes shipped before this setting.
    enum Base {
        enum Font {
            static let title: CGFloat = 13
            static let subtitle: CGFloat = 12
            static let caption: CGFloat = 11
            static let badge: CGFloat = 10
            static let sidebarBookmarkHint: CGFloat = 9
        }

        enum Height {
            static let sidebarRow: CGFloat = 36
            static let sidebarTabGroupHeader: CGFloat = 32
            static let sidebarBookmarkTitleArea: CGFloat = 30
            static let inlineRenameField: CGFloat = 22
            static let sidebarAddressBar: CGFloat = 32
            static let tabStripTab: CGFloat = 32
            static let bookmarkBar: CGFloat = 32
            static let bookmarkFolderPreviewHeader: CGFloat = 48
            /// Title over a "last opened" line.
            static let bookmarkFolderPreviewRow: CGFloat = 44
            static let bookmarkFolderPreviewEmptyState: CGFloat = 40
            static let addressBar: CGFloat = 26
            static let webContentHeader: CGFloat = 40
            static let omniboxInput: CGFloat = 57
            static let omniboxSuggestionRow: CGFloat = 44
            static let omniboxSearchEngineBadge: CGFloat = 24
        }
    }
}
