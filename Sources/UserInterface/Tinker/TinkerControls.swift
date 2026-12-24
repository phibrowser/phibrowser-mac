// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// Slider over whole points. It snaps to each one with a light tap and marks
/// the default. Drawn here because a system slider turns gray whenever the
/// browser window, whose changes the user is watching, is the key window.
struct TinkerSlider: View {
    private static let height: CGFloat = 24
    private static let trackHeight: CGFloat = 4
    private static let thumbDiameter: CGFloat = 16

    let title: String
    let value: Int
    let defaultValue: Int
    let range: ClosedRange<Int>
    let valueText: String
    let onChange: (Int) -> Void

    @State private var isHovering = false
    @GestureState private var isDragging = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let travel = max(proxy.size.width - Self.thumbDiameter, 1)
            let thumbX = Self.thumbDiameter / 2 + travel * fraction(value)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(height: Self.trackHeight)
                Capsule()
                    .themedFill(.themeColor)
                    .frame(width: thumbX, height: Self.trackHeight)
                Capsule()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 2, height: 10)
                    .position(x: Self.thumbDiameter / 2 + travel * fraction(defaultValue), y: Self.height / 2)
                Circle()
                    .fill(.white)
                    .overlay { Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5) }
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                    .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                    .scaleEffect(isDragging ? 1.18 : isHovering ? 1.08 : 1)
                    .background {
                        if isFocused {
                            Circle().inset(by: -3).themedFill(.themeColor).opacity(0.3)
                        }
                    }
                    .position(x: thumbX, y: Self.height / 2)
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.14), value: value)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isDragging)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, dragging, _ in dragging = true }
                    .onChanged { drag in
                        isFocused = true
                        let position = (drag.location.x - Self.thumbDiameter / 2) / travel
                        let span = CGFloat(range.upperBound - range.lowerBound)
                        change(to: range.lowerBound + Int((position * span).rounded()))
                    }
            )
        }
        .frame(height: Self.height)
        .onHover { isHovering = $0 }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { change(to: value - 1); return .handled }
        .onKeyPress(.rightArrow) { change(to: value + 1); return .handled }
        .accessibilityRepresentation {
            Slider(
                value: Binding(get: { Double(value) }, set: { change(to: Int($0.rounded())) }),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            ) {
                Text(title)
            }
            .accessibilityValue(valueText)
        }
    }

    private func fraction(_ value: Int) -> CGFloat {
        CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
    }

    private func change(to proposed: Int) {
        let newValue = min(max(proposed, range.lowerBound), range.upperBound)
        guard newValue != value else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(
            newValue == defaultValue ? .alignment : .levelChange, performanceTime: .drawCompleted)
        onChange(newValue)
    }
}

/// A miniature of the Balanced page header, each button in its real place.
/// Clicking one hides it from the header or brings it back.
struct TinkerHeaderButtonsEditor: View {
    private struct Item {
        let item: BalancedHeaderItems
        let icon: MoreMenuItemIcon
        let title: String
        var needsCollapsedSidebar = false
    }

    let hiddenItems: BalancedHeaderItems
    let onChange: (BalancedHeaderItems) -> Void

    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue
    @State private var hoveredItem: BalancedHeaderItems?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                group(Self.leadingItems)
                HStack(spacing: 0) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                        .frame(height: 4)
                        .frame(maxWidth: 40)
                        .padding(.leading, 10)
                    Spacer(minLength: 4)
                    group(Self.addressBarItems)
                }
                .frame(height: 26)
                .background { Capsule().fill(Color.primary.opacity(0.06)) }
                group(Self.trailingItems)
            }
            Text(caption)
                .font(.system(size: 11))
                .themedForeground(.textTertiary)
                .lineLimit(1)
        }
        .padding(.vertical, 12)
    }

    private func group(_ items: [Item]) -> some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.item) { button($0) }
        }
    }

    private func button(_ item: Item) -> some View {
        let isShown = !hiddenItems.contains(item.item)
        let toggle = Binding(
            get: { isShown },
            set: { shows in
                var hidden = hiddenItems
                if shows { hidden.remove(item.item) } else { hidden.insert(item.item) }
                onChange(hidden)
            }
        )
        return Button {
            toggle.wrappedValue.toggle()
        } label: {
            icon(item.icon)
                .frame(width: 14, height: 14)
                .opacity(isShown ? 1 : 0.28)
                .overlay {
                    if !isShown {
                        Capsule()
                            .themedFill(.textSecondary)
                            .frame(width: 18, height: 1.5)
                            .rotationEffect(.degrees(-45))
                    }
                }
                .frame(width: 25, height: 26)
                .background {
                    Circle().themedFill(hoveredItem == item.item ? .hover : .clear)
                }
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isShown)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredItem = item.item
            } else if hoveredItem == item.item {
                hoveredItem = nil
            }
        }
        .accessibilityRepresentation { Toggle(item.title, isOn: toggle) }
    }

    @ViewBuilder
    private func icon(_ icon: MoreMenuItemIcon) -> some View {
        switch icon {
        case .system(let name):
            Image(systemName: name)
                .font(.system(size: 12, weight: .medium))
                .themedForeground(.textPrimary)
        case .image(let image):
            image
                .resizable()
                .scaledToFit()
                .themedForeground(.textPrimary)
        }
    }

    /// Names the button under the pointer; the icons carry no labels.
    private var caption: String {
        let items = Self.leadingItems + Self.addressBarItems + Self.trailingItems
        if let item = items.first(where: { $0.item == hoveredItem }) {
            guard item.needsCollapsedSidebar else { return item.title }
            return String(
                format: NSLocalizedString("tinker.header.collapsedSidebarCaption", value: "%@ (only while the sidebar is collapsed)", comment: "Tinker panel - Caption naming the header button under the pointer when that button is in the header only while the sidebar is collapsed; %@ is the button's name, such as Downloads"),
                item.title
            )
        }
        return layoutModeRawValue == LayoutMode.balanced.rawValue
            ? NSLocalizedString("tinker.header.hint", value: "Click a button to hide it or bring it back.", comment: "Tinker panel - Hint under the miniature of the page header, whose buttons can be clicked to hide or show them")
            : NSLocalizedString("tinker.header.otherLayoutHint", value: "You’ll see these changes in the Balanced layout.", comment: "Tinker panel - Hint under the miniature of the page header while another layout is in use, where the changes have no effect")
    }

    private static var leadingItems: [Item] {
        [
            Item(item: .back, icon: .system("chevron.left"),
                 title: NSLocalizedString("tinker.header.back", value: "Back", comment: "Tinker panel - Name of the page header's Back button")),
            Item(item: .forward, icon: .system("chevron.right"),
                 title: NSLocalizedString("tinker.header.forward", value: "Forward", comment: "Tinker panel - Name of the page header's Forward button")),
            Item(item: .reload, icon: .system("arrow.clockwise"),
                 title: NSLocalizedString("tinker.header.refresh", value: "Refresh", comment: "Tinker panel - Name of the page header's Refresh button")),
        ]
    }

    private static var addressBarItems: [Item] {
        [
            Item(item: .reader, icon: .system("doc.plaintext"),
                 title: NSLocalizedString("tinker.header.readerView", value: "Reader View", comment: "Tinker panel - Name of the Reader View button in the page header's address bar")),
            Item(item: .siteMemories, icon: .image(Image("memory-manage-icon").renderingMode(.template)),
                 title: NSLocalizedString("tinker.header.siteMemories", value: "Site Memories", comment: "Tinker panel - Name of the Manage Site Memories button in the page header's address bar")),
            Item(item: .copyURL, icon: .system("link"),
                 title: NSLocalizedString("tinker.header.copyURL", value: "Copy URL", comment: "Tinker panel - Name of the Copy URL button in the page header's address bar")),
        ]
    }

    private static var trailingItems: [Item] {
        [
            Item(item: .extensions, icon: .system("puzzlepiece.extension"),
                 title: NSLocalizedString("tinker.header.extensions", value: "Extensions", comment: "Tinker panel - Name of the extension buttons in the page header")),
            Item(item: .memory, icon: .image(Image(.memoryIcon).renderingMode(.original)),
                 title: NSLocalizedString("tinker.header.memory", value: "Browser Memory", comment: "Tinker panel - Name of the page header's Browser Memory button"),
                 needsCollapsedSidebar: true),
            Item(item: .downloads, icon: .system("arrow.down.circle"),
                 title: NSLocalizedString("tinker.header.downloads", value: "Downloads", comment: "Tinker panel - Name of the page header's Downloads button"),
                 needsCollapsedSidebar: true),
            Item(item: .feedback, icon: .image(Image(.sidebarFeedback)),
                 title: NSLocalizedString("tinker.header.feedback", value: "Feedback", comment: "Tinker panel - Name of the page header's Feedback button"),
                 needsCollapsedSidebar: true),
            Item(item: .chat, icon: .image(Image(.sidebarChat).renderingMode(.template)),
                 title: NSLocalizedString("tinker.header.chat", value: "Chat", comment: "Tinker panel - Name of the page header's AI Chat button")),
        ]
    }
}
