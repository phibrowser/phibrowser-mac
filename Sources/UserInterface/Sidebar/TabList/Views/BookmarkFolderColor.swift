// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// A color the user picked for one bookmark folder, stored as "#RRGGBB".
struct BookmarkFolderColor: Hashable, Identifiable, Sendable {
    let hex: Int

    var id: Int { hex }
    var storedValue: String { String(format: "#%06X", hex) }
    var nsColor: NSColor { NSColor(hex: hex) }

    init(hex: Int) {
        self.hex = hex
    }

    /// Nil for a missing or unreadable value, which follows the theme.
    init?(storedValue: String?) {
        guard let storedValue, storedValue.count == 7, storedValue.hasPrefix("#"),
              let hex = Int(storedValue.dropFirst(), radix: 16), hex >= 0 else { return nil }
        self.hex = hex
    }

    /// The theme editor's solid swatches without the grays, whose accent is the default blue.
    static let presets = SpaceThemeEditorView.solidPresetColors
        .map(BookmarkFolderColor.init(hex:))
        .filter { !$0.isGray }

    private var isGray: Bool { hex >> 16 == hex & 0xFF && hex >> 8 & 0xFF == hex & 0xFF }
}

/// A folder's icon and color, edited in one popover.
struct BookmarkFolderAppearancePicker: View {
    let icon: BookmarkFolderIcon
    let color: BookmarkFolderColor?
    let onSelectIcon: (BookmarkFolderIcon) -> Void
    /// Nil resets the folder to the theme color.
    let onSelectColor: (BookmarkFolderColor?) -> Void

    var body: some View {
        VStack(spacing: 8) {
            BookmarkFolderIconGrid(selected: icon, onSelect: onSelectIcon)
            Divider()
            BookmarkFolderColorGrid(selected: color, onSelect: onSelectColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .fixedSize()
    }
}

private struct BookmarkFolderColorGrid: View {
    let selected: BookmarkFolderColor?
    let onSelect: (BookmarkFolderColor?) -> Void

    private static let slotSize: CGFloat = 24
    /// Lines the outer columns up with those of the icon grid.
    private static let columnSpacing: CGFloat = 11
    private static let rowSpacing: CGFloat = 4
    private static let columnCount = 7

    private var columns: [GridItem] {
        Array(repeating: GridItem(.fixed(Self.slotSize), spacing: Self.columnSpacing), count: Self.columnCount)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: Self.rowSpacing) {
            BookmarkFolderColorSwatch(color: nil, isSelected: selected == nil) { onSelect(nil) }
            ForEach(BookmarkFolderColor.presets) { color in
                BookmarkFolderColorSwatch(color: color, isSelected: color == selected) { onSelect(color) }
            }
        }
    }
}

private struct BookmarkFolderColorSwatch: View {
    /// Nil is the option that follows the theme color.
    let color: BookmarkFolderColor?
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    private var label: String {
        if color == nil {
            NSLocalizedString(
                "sidebar.bookmarkCell.folderColor.resetAction",
                value: "Reset to Theme Color",
                comment: "Bookmark folder color picker - Accessibility label and help text of the option that removes the folder's own color so it follows the theme again"
            )
        } else {
            NSLocalizedString(
                "sidebar.bookmarkCell.folderColor.changeAction",
                value: "Change Folder Color",
                comment: "Bookmark folder color picker - Accessibility label and help text of a color swatch"
            )
        }
    }

    var body: some View {
        Button(action: action) {
            swatch
                .frame(width: 24, height: 24)
                .overlay {
                    Circle().strokeBorder(Color.primary.opacity(isSelected ? 0.5 : (isHovering ? 0.15 : 0)), lineWidth: 1.5)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(Text(verbatim: color?.storedValue ?? ""))
        .accessibilityIdentifier("bookmarkFolderColor.\(color?.storedValue ?? "reset")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var swatch: some View {
        if let color {
            Circle()
                .fill(Color(nsColor: color.nsColor))
                .overlay { Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1) }
                .frame(width: 18, height: 18)
        } else {
            Image(BookmarkFolderIcon.standard.resources.pickerAssetName, bundle: .main)
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .frame(width: 20, height: 20)
        }
    }
}
