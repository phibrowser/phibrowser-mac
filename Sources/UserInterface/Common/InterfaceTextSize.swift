// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Text size of the browser chrome: sidebar tabs and bookmarks, the tab
/// strip, the bookmark bar, the address bar and the omnibox. Page zoom is
/// separate and unaffected.
///
/// The user picks the title font size (`titleSize`, 13-20 pt); everything
/// else follows from it:
/// - Fonts: every base size is multiplied by `fontScale` and rounded to whole
///   points (13 -> 15 / 17 / 20, 12 -> 14 / 16 / 18).
/// - Rows: a text row keeps its vertical padding and grows by `rowGrowth` per
///   stacked line, the growth of the title line rounded up to an even value so
///   content stays pixel-centered on 1x displays.
/// - Favicons scale like the text, rounded to even sizes (16 -> 18 / 20 / 24).
///   Other icons, buttons and widths keep their base sizes.
/// - The Omnibox input has its own size (`omniboxInputFontSize`), shared by
///   typed text and placeholder.
struct InterfaceTextSize: RawRepresentable, Hashable, CaseIterable {
    static let titleSizeRange: ClosedRange<Int> = 13...20

    static let standard = InterfaceTextSize(titleSize: titleSizeRange.lowerBound)

    static let allCases = titleSizeRange.map(InterfaceTextSize.init(titleSize:))

    /// Posted after the user picks another size, for the whole browser or in Tinker. SwiftUI views can instead
    /// read `PhiPreferences.GeneralSettings.interfaceTextSizeKey` through `@AppStorage`.
    static let didChangeNotification = Notification.Name("PhiInterfaceTextSizeDidChange")

    static var current: InterfaceTextSize {
        PhiPreferences.GeneralSettings.loadInterfaceTextSize()
    }

    /// The sidebar's rows and its address bar; Tinker can set it apart.
    static var sidebar: InterfaceTextSize { Tinker.sidebarTextSize() ?? current }

    /// The address bar in the page header, which the Performance layout does
    /// not have; Tinker can set it apart.
    static var addressBar: InterfaceTextSize { Tinker.addressBarTextSize() ?? current }

    /// The Omnibox; Tinker can set it apart.
    static var omnibox: InterfaceTextSize { Tinker.omniboxTextSize() ?? current }

    let titleSize: Int

    init(titleSize: Int) {
        self.titleSize = min(max(titleSize, Self.titleSizeRange.lowerBound), Self.titleSizeRange.upperBound)
    }

    init?(rawValue: Int) {
        guard Self.titleSizeRange.contains(rawValue) else { return nil }
        self.init(titleSize: rawValue)
    }

    var rawValue: Int { titleSize }

    var fontScale: CGFloat {
        CGFloat(titleSize) / Base.Font.title
    }

    var rowGrowth: CGFloat {
        let growth = lineHeight(Base.Font.title) - Self.standard.lineHeight(Base.Font.title)
        return (growth / 2).rounded(.up) * 2
    }

    var omniboxInputFontSize: CGFloat {
        (Base.Font.omniboxInput + (CGFloat(titleSize) - Base.Font.title) * 1.25).rounded()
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

    func faviconSize(_ base: CGFloat) -> CGFloat {
        (base * fontScale / 2).rounded() * 2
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
            static let omniboxInput: CGFloat = 14
        }

        enum Icon {
            static let favicon: CGFloat = 16
        }

        enum Height {
            static let sidebarRow: CGFloat = 36
            static let sidebarTabGroupHeader: CGFloat = 32
            static let sidebarBookmarkTitleArea: CGFloat = 30
            static let inlineRenameField: CGFloat = 22
            static let sidebarAddressBar: CGFloat = 32
            static let tabStripTab: CGFloat = 32
            static let compactTabStripTab: CGFloat = 28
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
