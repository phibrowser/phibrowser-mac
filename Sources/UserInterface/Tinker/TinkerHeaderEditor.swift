// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

/// Where the miniature header's items sit: buttons share one width and the
/// address bar takes what is left.
struct TinkerHeaderStrip {
    static let buttonWidth: CGFloat = 24
    static let addressBarInset: CGFloat = 4
    static let addressBarButtonWidth: CGFloat = 22
    static let addressBarButtons: [BalancedHeaderItems] = [.reader, .siteMemories, .copyURL]

    let order: [HeaderItem]
    let width: CGFloat

    func itemWidth(_ item: HeaderItem) -> CGFloat {
        item == .addressBar ? max(0, width - CGFloat(order.count - 1) * Self.buttonWidth) : Self.buttonWidth
    }

    func minX(of item: HeaderItem) -> CGFloat {
        order.prefix { $0 != item }.reduce(0) { $0 + itemWidth($1) }
    }

    private func midX(of item: HeaderItem) -> CGFloat {
        minX(of: item) + itemWidth(item) / 2
    }

    func item(at x: CGFloat) -> HeaderItem? {
        order.first { (minX(of: $0)..<minX(of: $0) + itemWidth($0)).contains(x) }
    }

    /// The button at `x`; nil on the address bar's own text.
    func button(at x: CGFloat) -> BalancedHeaderItems? {
        guard let item = item(at: x) else { return nil }
        guard item == .addressBar else { return item.button }
        let buttons = Self.addressBarButtons
        let end = minX(of: item) + itemWidth(item) - 2 * Self.addressBarInset
        let index = ((x - end) / Self.addressBarButtonWidth).rounded(.down) + CGFloat(buttons.count)
        return index >= 0 && index < CGFloat(buttons.count) ? buttons[Int(index)] : nil
    }

    /// The order once `item`, dragged to `minX`, has pushed aside each
    /// neighbor whose middle it covers.
    func order(dragging item: HeaderItem, to minX: CGFloat) -> [HeaderItem] {
        var strip = self
        let maxX = minX + itemWidth(item)
        while let index = strip.order.firstIndex(of: item) {
            var order = strip.order
            if index + 1 < order.count, maxX > strip.midX(of: order[index + 1]) {
                order.swapAt(index, index + 1)
            } else if index > 0, minX < strip.midX(of: order[index - 1]) {
                order.swapAt(index, index - 1)
            } else {
                break
            }
            strip = TinkerHeaderStrip(order: order, width: width)
        }
        return strip.order
    }
}

extension HeaderItem {
    /// What hides the item in Balanced; nil for the address bar, which always stays.
    var button: BalancedHeaderItems? {
        switch self {
        case .back: return .back
        case .forward: return .forward
        case .reload: return .reload
        case .addressBar: return nil
        case .extensions: return .extensions
        case .memory: return .memory
        case .library: return .library
        case .archive: return .archive
        case .downloads: return .downloads
        case .feedback: return .feedback
        case .chat: return .chat
        }
    }
}

/// A miniature of the Balanced page header. Clicking a button hides it from
/// the header or brings it back; dragging an item moves it.
struct TinkerHeaderEditor: View {
    private static let height: CGFloat = 28
    private static let dragThreshold: CGFloat = 4

    private struct Drag {
        let item: HeaderItem
        let startX: CGFloat
        var minX: CGFloat
        var order: [HeaderItem]
    }

    let hiddenItems: BalancedHeaderItems
    let order: [HeaderItem]
    let onHiddenItemsChange: (BalancedHeaderItems) -> Void
    let onOrderChange: ([HeaderItem]) -> Void

    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue
    @State private var drag: Drag?
    @State private var hoverX: CGFloat?
    @State private var width: CGFloat = 0
    @GestureState private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var strip: TinkerHeaderStrip {
        TinkerHeaderStrip(order: drag?.order ?? order, width: width)
    }

    private var hoveredButton: BalancedHeaderItems? {
        drag == nil ? hoverX.flatMap(strip.button(at:)) : nil
    }

    private var moveAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(strip.order, id: \.self) { item in
                    itemView(item)
                }
            }
            .frame(height: Self.height)
            .contentShape(Rectangle())
            .gesture(pressGesture)
            .onContinuousHover { phase in
                if case .active(let location) = phase { hoverX = location.x } else { hoverX = nil }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // Also ends a drag the system cancelled.
            .onChange(of: isPressed) {
                if !isPressed { withAnimation(moveAnimation) { drag = nil } }
            }
            Text(caption)
                .font(.system(size: 11))
                .themedForeground(.textTertiary)
                .lineLimit(1)
        }
        .padding(.vertical, 12)
    }

    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isPressed) { _, pressed, _ in pressed = true }
            .onChanged { value in
                if drag == nil {
                    guard abs(value.translation.width) >= Self.dragThreshold,
                          let item = strip.item(at: value.startLocation.x) else { return }
                    let minX = strip.minX(of: item)
                    drag = Drag(item: item, startX: minX, minX: minX, order: order)
                }
                moveDrag(by: value.translation.width)
            }
            .onEnded { value in
                guard drag == nil, let button = strip.button(at: value.startLocation.x),
                      button == strip.button(at: value.location.x),
                      (0...Self.height).contains(value.location.y) else { return }
                toggle(button)
            }
    }

    private func moveDrag(by translation: CGFloat) {
        guard var drag else { return }
        let minX = min(max(drag.startX + translation, 0), width - strip.itemWidth(drag.item))
        let newOrder = strip.order(dragging: drag.item, to: minX)
        let isMoved = newOrder != drag.order
        drag.minX = minX
        drag.order = newOrder
        self.drag = drag
        if isMoved {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
            onOrderChange(newOrder)
        }
    }

    private func toggle(_ button: BalancedHeaderItems) {
        onHiddenItemsChange(hiddenItems.symmetricDifference(button))
    }

    private func move(_ item: HeaderItem, by step: Int) {
        guard let index = order.firstIndex(of: item), order.indices.contains(index + step) else { return }
        var newOrder = order
        newOrder.swapAt(index, index + step)
        onOrderChange(newOrder)
    }

    // MARK: Items

    private func itemView(_ item: HeaderItem) -> some View {
        let isDragged = drag?.item == item
        let title = Self.title(of: item)
        return Group {
            if let button = item.button {
                buttonIcon(button, icon: Self.icon(of: item))
                    .frame(width: TinkerHeaderStrip.buttonWidth, height: Self.height)
                    .background { itemBackground(Circle(), isDragged: isDragged, fill: hoveredButton == button ? .hover : .clear) }
                    .accessibilityRepresentation { Toggle(title, isOn: visibility(of: button)) }
            } else {
                addressBar(isDragged: isDragged)
            }
        }
        .contentShape(.focusEffect, Capsule())
        .focusable(interactions: .activate)
        .onKeyPress(.space) {
            guard let button = item.button else { return .ignored }
            toggle(button)
            return .handled
        }
        .onKeyPress(.leftArrow) { move(item, by: -1); return .handled }
        .onKeyPress(.rightArrow) { move(item, by: 1); return .handled }
        .accessibilityAction(named: NSLocalizedString("tinker.header.moveLeftAction", value: "Move Left", comment: "Tinker panel - Accessibility action that moves an item of the page header one place to the left")) {
            move(item, by: -1)
        }
        .accessibilityAction(named: NSLocalizedString("tinker.header.moveRightAction", value: "Move Right", comment: "Tinker panel - Accessibility action that moves an item of the page header one place to the right")) {
            move(item, by: 1)
        }
        .scaleEffect(isDragged && !reduceMotion ? 1.06 : 1)
        .offset(x: isDragged ? drag?.minX ?? 0 : strip.minX(of: item))
        .animation(isDragged ? nil : moveAnimation, value: strip.order)
        .zIndex(isDragged ? 1 : 0)
    }

    private func itemBackground(_ shape: some Shape, isDragged: Bool, fill: ThemedColor) -> some View {
        ZStack {
            if isDragged {
                shape
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            }
            shape.themedFill(fill)
        }
    }

    private func addressBar(isDragged: Bool) -> some View {
        HStack(spacing: 0) {
            Capsule()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 4)
                .padding(.horizontal, 8)
            ForEach(TinkerHeaderStrip.addressBarButtons, id: \.self) { button in
                buttonIcon(button, icon: Self.addressBarIcon(of: button))
                    .frame(width: TinkerHeaderStrip.addressBarButtonWidth, height: Self.height - 2)
                    .background { Circle().themedFill(hoveredButton == button ? .hover : .clear) }
                    .accessibilityRepresentation {
                        Toggle(Self.addressBarTitle(of: button), isOn: visibility(of: button))
                    }
            }
        }
        .padding(.trailing, TinkerHeaderStrip.addressBarInset)
        .background {
            itemBackground(Capsule(), isDragged: isDragged, fill: .clear)
            Capsule().fill(Color.primary.opacity(0.06))
        }
        .padding(.horizontal, TinkerHeaderStrip.addressBarInset)
        .frame(width: strip.itemWidth(.addressBar), height: Self.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title(of: .addressBar))
    }

    private func visibility(of button: BalancedHeaderItems) -> Binding<Bool> {
        Binding(get: { !hiddenItems.contains(button) }, set: { _ in toggle(button) })
    }

    private func buttonIcon(_ button: BalancedHeaderItems, icon: MoreMenuItemIcon) -> some View {
        let isShown = !hiddenItems.contains(button)
        return Group {
            switch icon {
            case .system(let name):
                Image(systemName: name)
                    .font(.system(size: 12, weight: .medium))
            case .image(let image):
                image
                    .resizable()
                    .scaledToFit()
            }
        }
        .themedForeground(.textPrimary)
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
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isShown)
    }

    // MARK: Names

    /// Names the item under the pointer; the icons carry no labels.
    private var caption: String {
        if let item = drag?.item ?? hoverX.flatMap(strip.item(at:)) {
            if item == .addressBar {
                if let hoveredButton { return Self.addressBarTitle(of: hoveredButton) }
                return NSLocalizedString("tinker.header.addressBarCaption", value: "Address bar (always shown)", comment: "Tinker panel - Caption naming the address bar while the pointer is on it in the miniature of the page header; unlike the buttons it can be moved but not hidden")
            }
            // Balanced shows these in the sidebar while it is open.
            let needsCollapsedSidebar: [HeaderItem] = [.memory, .library, .archive, .downloads, .feedback]
            guard needsCollapsedSidebar.contains(item) else { return Self.title(of: item) }
            return String(
                format: NSLocalizedString("tinker.header.collapsedSidebarCaption", value: "%@ (only while the sidebar is collapsed)", comment: "Tinker panel - Caption naming the header button under the pointer when that button is in the header only while the sidebar is collapsed; %@ is the button's name, such as Downloads"),
                Self.title(of: item)
            )
        }
        return layoutModeRawValue == LayoutMode.balanced.rawValue
            ? NSLocalizedString("tinker.header.hint", value: "Click a button to hide or show it. Drag to rearrange.", comment: "Tinker panel - Hint under the miniature of the page header, whose buttons can be clicked to hide or show them and dragged to change their order")
            : NSLocalizedString("tinker.header.otherLayoutHint", value: "You’ll see these changes in the Balanced layout.", comment: "Tinker panel - Hint under the miniature of the page header while another layout is in use, where the changes have no effect")
    }

    private static func title(of item: HeaderItem) -> String {
        switch item {
        case .back: return NSLocalizedString("tinker.header.back", value: "Back", comment: "Tinker panel - Name of the page header's Back button")
        case .forward: return NSLocalizedString("tinker.header.forward", value: "Forward", comment: "Tinker panel - Name of the page header's Forward button")
        case .reload: return NSLocalizedString("tinker.header.refresh", value: "Refresh", comment: "Tinker panel - Name of the page header's Refresh button")
        case .addressBar: return TinkerView.addressBarTitle
        case .extensions: return NSLocalizedString("tinker.header.extensions", value: "Extensions", comment: "Tinker panel - Name of the extension buttons in the page header")
        case .memory: return NSLocalizedString("tinker.header.memory", value: "Browser Memory", comment: "Tinker panel - Name of the page header's Browser Memory button")
        case .library: return LibraryViewModule.title
        case .archive: return SidebarArchiveButton.title
        case .downloads: return NSLocalizedString("tinker.header.downloads", value: "Downloads", comment: "Tinker panel - Name of the page header's Downloads button")
        case .feedback: return NSLocalizedString("tinker.header.feedback", value: "Feedback", comment: "Tinker panel - Name of the page header's Feedback button")
        case .chat: return NSLocalizedString("tinker.header.chat", value: "Chat", comment: "Tinker panel - Name of the page header's AI Chat button")
        }
    }

    private static func icon(of item: HeaderItem) -> MoreMenuItemIcon {
        switch item {
        case .back: return .system("chevron.left")
        case .forward: return .system("chevron.right")
        case .reload: return .system("arrow.clockwise")
        case .addressBar: return .system("magnifyingglass")
        case .extensions: return .system("puzzlepiece.extension")
        case .memory: return .image(Image(.memoryIcon).renderingMode(.original))
        case .library: return .system("gift")
        case .archive: return .system("archivebox")
        case .downloads: return .system("arrow.down.circle")
        case .feedback: return .image(Image(.sidebarFeedback))
        case .chat: return .image(Image(.sidebarChat).renderingMode(.template))
        }
    }

    private static func addressBarTitle(of button: BalancedHeaderItems) -> String {
        switch button {
        case .reader: return NSLocalizedString("tinker.header.readerView", value: "Reader View", comment: "Tinker panel - Name of the Reader View button in the page header's address bar")
        case .siteMemories: return NSLocalizedString("tinker.header.siteMemories", value: "Site Memories", comment: "Tinker panel - Name of the Manage Site Memories button in the page header's address bar")
        default: return NSLocalizedString("tinker.header.copyURL", value: "Copy URL", comment: "Tinker panel - Name of the Copy URL button in the page header's address bar")
        }
    }

    private static func addressBarIcon(of button: BalancedHeaderItems) -> MoreMenuItemIcon {
        switch button {
        case .reader: return .system("doc.plaintext")
        case .siteMemories: return .image(Image("memory-manage-icon").renderingMode(.template))
        default: return .system("link")
        }
    }
}
