// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

/// A row of buttons of one width around one item that takes what is left.
struct TinkerStrip<Item: Hashable> {
    let order: [Item]
    let flexibleItem: Item
    let width: CGFloat
    let buttonWidth: CGFloat

    func itemWidth(_ item: Item) -> CGFloat {
        item == flexibleItem ? max(0, width - CGFloat(order.count - 1) * buttonWidth) : buttonWidth
    }

    func minX(of item: Item) -> CGFloat {
        order.prefix { $0 != item }.reduce(0) { $0 + itemWidth($1) }
    }

    private func midX(of item: Item) -> CGFloat {
        minX(of: item) + itemWidth(item) / 2
    }

    func item(at x: CGFloat) -> Item? {
        order.first { (minX(of: $0)..<minX(of: $0) + itemWidth($0)).contains(x) }
    }

    /// The order once `item`, dragged to `minX`, has pushed aside each
    /// neighbor whose middle it covers.
    func order(dragging item: Item, to minX: CGFloat) -> [Item] {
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
            strip = TinkerStrip(order: order, flexibleItem: flexibleItem, width: width, buttonWidth: buttonWidth)
        }
        return strip.order
    }
}

/// What a press in the miniature header takes hold of. The address bar's text
/// and the blank around its buttons stand for the whole address bar.
enum TinkerHeaderTarget: Hashable {
    case header(HeaderItem)
    case addressBar(AddressBarItem)

    /// What hides the target; nil for one that is always shown.
    var button: HeaderButtons? {
        switch self {
        case .header(let item): return item.button
        case .addressBar(let item): return item.button
        }
    }
}

/// Where the miniature header's items sit. The address bar is a strip of its
/// own inside the header's.
struct TinkerHeaderGeometry {
    static let addressBarInset: CGFloat = 8

    let arrangement: HeaderArrangement
    let width: CGFloat

    var header: TinkerStrip<HeaderItem> {
        TinkerStrip(order: arrangement.order, flexibleItem: .addressBar, width: width, buttonWidth: 24)
    }

    var addressBar: TinkerStrip<AddressBarItem> {
        TinkerStrip(
            order: arrangement.addressBarOrder, flexibleItem: .text,
            width: max(0, header.itemWidth(.addressBar) - 2 * Self.addressBarInset), buttonWidth: 22
        )
    }

    func target(at x: CGFloat) -> TinkerHeaderTarget? {
        guard let item = header.item(at: x) else { return nil }
        if item == .addressBar,
           let inner = addressBar.item(at: x - header.minX(of: .addressBar) - Self.addressBarInset), inner != .text {
            return .addressBar(inner)
        }
        return .header(item)
    }

    /// In the target's own strip.
    func minX(of target: TinkerHeaderTarget) -> CGFloat {
        switch target {
        case .header(let item): return header.minX(of: item)
        case .addressBar(let item): return addressBar.minX(of: item)
        }
    }

    /// The farthest a drag may take the target: address bar buttons stay in the address bar.
    func maxMinX(of target: TinkerHeaderTarget) -> CGFloat {
        switch target {
        case .header(let item): return header.width - header.itemWidth(item)
        case .addressBar(let item): return addressBar.width - addressBar.itemWidth(item)
        }
    }

    func arrangement(dragging target: TinkerHeaderTarget, to minX: CGFloat) -> HeaderArrangement {
        var arrangement = arrangement
        switch target {
        case .header(let item): arrangement.order = header.order(dragging: item, to: minX)
        case .addressBar(let item): arrangement.addressBarOrder = addressBar.order(dragging: item, to: minX)
        }
        return arrangement
    }
}

extension HeaderItem {
    /// What hides the item; nil for the address bar, which always stays.
    var button: HeaderButtons? {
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

extension AddressBarItem {
    /// What hides the item; nil for the text and the menu, which always stay.
    var button: HeaderButtons? {
        switch self {
        case .text, .menu: return nil
        case .reader: return .reader
        case .siteMemories: return .siteMemories
        case .copyURL: return .copyURL
        case .adaptiveTint: return .adaptiveTint
        }
    }
}

/// A miniature of a layout's page header. Clicking a button hides it from
/// the header or brings it back; dragging an item moves it, an address bar
/// button only within the address bar.
struct TinkerHeaderEditor: View {
    private static let height: CGFloat = 28
    private static let dragThreshold: CGFloat = 4

    private struct Drag {
        let target: TinkerHeaderTarget
        let startX: CGFloat
        var minX: CGFloat
        var arrangement: HeaderArrangement
    }

    let layout: LayoutMode
    let arrangement: HeaderArrangement
    let onChange: (HeaderArrangement) -> Void

    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue
    @State private var drag: Drag?
    @State private var hoverX: CGFloat?
    @State private var width: CGFloat = 0
    @GestureState private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var geometry: TinkerHeaderGeometry {
        TinkerHeaderGeometry(arrangement: drag?.arrangement ?? arrangement, width: width)
    }

    private var hoveredTarget: TinkerHeaderTarget? {
        drag?.target ?? hoverX.flatMap(geometry.target(at:))
    }

    private var moveAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(geometry.header.order, id: \.self) { item in
                    arranged(.header(item)) {
                        if item == .addressBar {
                            addressBar
                        } else {
                            button(.header(item), width: geometry.header.buttonWidth, height: Self.height)
                        }
                    }
                }
            }
            .frame(height: Self.height)
            .contentShape(Rectangle())
            .gesture(pressGesture)
            .onContinuousHover { phase in
                if case .active(let location) = phase { hoverX = location.x } else { hoverX = nil }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // A drag the system cancelled changes nothing.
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
                          let target = geometry.target(at: value.startLocation.x) else { return }
                    let minX = geometry.minX(of: target)
                    drag = Drag(target: target, startX: minX, minX: minX, arrangement: arrangement)
                }
                moveDrag(by: value.translation.width)
            }
            .onEnded { value in
                if let drag {
                    // The real header follows once the item is dropped.
                    if drag.arrangement != arrangement { onChange(drag.arrangement) }
                    withAnimation(moveAnimation) { self.drag = nil }
                    return
                }
                let target = geometry.target(at: value.startLocation.x)
                guard let button = target?.button, target == geometry.target(at: value.location.x),
                      (0...Self.height).contains(value.location.y) else { return }
                toggle(button)
            }
    }

    private func moveDrag(by translation: CGFloat) {
        guard var drag else { return }
        let minX = min(max(drag.startX + translation, 0), geometry.maxMinX(of: drag.target))
        let newArrangement = geometry.arrangement(dragging: drag.target, to: minX)
        let isMoved = newArrangement != drag.arrangement
        drag.minX = minX
        drag.arrangement = newArrangement
        self.drag = drag
        if isMoved {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
        }
    }

    private func toggle(_ button: HeaderButtons) {
        var arrangement = arrangement
        arrangement.hidden.formSymmetricDifference(button)
        onChange(arrangement)
    }

    private func move(_ target: TinkerHeaderTarget, by step: Int) {
        func moved<Item: Equatable>(_ item: Item, in order: [Item]) -> [Item] {
            var order = order
            guard let index = order.firstIndex(of: item), order.indices.contains(index + step) else { return order }
            order.swapAt(index, index + step)
            return order
        }
        var newArrangement = arrangement
        switch target {
        case .header(let item): newArrangement.order = moved(item, in: arrangement.order)
        case .addressBar(let item): newArrangement.addressBarOrder = moved(item, in: arrangement.addressBarOrder)
        }
        if newArrangement != arrangement { onChange(newArrangement) }
    }

    // MARK: Items

    /// Puts an item in its place and lets the keyboard and VoiceOver work it.
    private func arranged(_ target: TinkerHeaderTarget, @ViewBuilder content: () -> some View) -> some View {
        let isDragged = drag?.target == target
        return content()
            .contentShape(.focusEffect, Capsule())
            .focusable(interactions: .activate)
            .onKeyPress(.space) {
                guard let button = target.button else { return .ignored }
                toggle(button)
                return .handled
            }
            .onKeyPress(.leftArrow) { move(target, by: -1); return .handled }
            .onKeyPress(.rightArrow) { move(target, by: 1); return .handled }
            .accessibilityAction(named: NSLocalizedString("tinker.header.moveLeftAction", value: "Move Left", comment: "Tinker panel - Accessibility action that moves an item of the page header one place to the left")) {
                move(target, by: -1)
            }
            .accessibilityAction(named: NSLocalizedString("tinker.header.moveRightAction", value: "Move Right", comment: "Tinker panel - Accessibility action that moves an item of the page header one place to the right")) {
                move(target, by: 1)
            }
            .scaleEffect(isDragged && !reduceMotion ? 1.06 : 1)
            .offset(x: isDragged ? drag?.minX ?? 0 : geometry.minX(of: target))
            .animation(isDragged ? nil : moveAnimation, value: geometry.arrangement.order)
            .animation(isDragged ? nil : moveAnimation, value: geometry.arrangement.addressBarOrder)
            .zIndex(isDragged ? 1 : 0)
    }

    private func button(_ target: TinkerHeaderTarget, width: CGFloat, height: CGFloat) -> some View {
        let title = Self.title(of: target)
        return buttonIcon(Self.icon(of: target), isShown: target.button.map { !arrangement.hidden.contains($0) } ?? true)
            .frame(width: width, height: height)
            .background {
                itemBackground(Circle(), isDragged: drag?.target == target,
                               fill: drag == nil && hoveredTarget == target && target.button != nil ? .hover : .clear)
            }
            .accessibilityRepresentation {
                if let button = target.button {
                    Toggle(title, isOn: visibility(of: button))
                } else {
                    Text(title)
                }
            }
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

    private var addressBar: some View {
        let strip = geometry.addressBar
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(0.12))
                .frame(width: max(0, strip.itemWidth(.text) - 12), height: 4)
                .offset(x: strip.minX(of: .text) + 6)
                .animation(moveAnimation, value: strip.order)
            ForEach(strip.order.filter { $0 != .text }, id: \.self) { item in
                arranged(.addressBar(item)) {
                    button(.addressBar(item), width: strip.buttonWidth, height: Self.height - 6)
                }
            }
        }
        .frame(width: strip.width, height: Self.height, alignment: .leading)
        .padding(.horizontal, TinkerHeaderGeometry.addressBarInset / 2)
        .background {
            itemBackground(Capsule(), isDragged: drag?.target == .header(.addressBar), fill: .clear)
            Capsule().fill(Color.primary.opacity(0.06))
        }
        .padding(.horizontal, TinkerHeaderGeometry.addressBarInset / 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title(of: .header(.addressBar)))
    }

    private func visibility(of button: HeaderButtons) -> Binding<Bool> {
        Binding(get: { !arrangement.hidden.contains(button) }, set: { _ in toggle(button) })
    }

    private func buttonIcon(_ icon: MoreMenuItemIcon, isShown: Bool) -> some View {
        Group {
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
        if let target = hoveredTarget {
            guard target.button == nil else { return Self.title(of: target) }
            return String(
                format: NSLocalizedString("tinker.header.alwaysShownCaption", value: "%@ (always shown)", comment: "Tinker panel - Caption naming the part of the page header under the pointer when it can be moved but not hidden; %@ is its name, such as Address bar"),
                Self.title(of: target)
            )
        }
        return layoutModeRawValue == layout.rawValue
            ? NSLocalizedString("tinker.header.hint", value: "Click a button to hide or show it. Drag to rearrange.", comment: "Tinker panel - Hint under the miniature of the page header, whose buttons can be clicked to hide or show them and dragged to change their order")
            : String(
                format: NSLocalizedString("tinker.header.otherLayoutHint", value: "You’ll see these changes in the %@ layout.", comment: "Tinker panel - Hint under the miniature of a layout's page header while another layout is in use, where the changes have no effect; %@ is the layout's name, such as Balanced"),
                layout.displayName
            )
    }

    private static func title(of target: TinkerHeaderTarget) -> String {
        switch target {
        case .header(let item): return title(of: item)
        case .addressBar(let item): return title(of: item)
        }
    }

    private static func icon(of target: TinkerHeaderTarget) -> MoreMenuItemIcon {
        switch target {
        case .header(let item): return icon(of: item)
        case .addressBar(let item): return icon(of: item)
        }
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

    private static func title(of item: AddressBarItem) -> String {
        switch item {
        case .text: return TinkerView.addressBarTitle
        case .reader: return NSLocalizedString("tinker.header.readerView", value: "Reader View", comment: "Tinker panel - Name of the Reader View button in the page header's address bar")
        case .siteMemories: return NSLocalizedString("tinker.header.siteMemories", value: "Site Memories", comment: "Tinker panel - Name of the Manage Site Memories button in the page header's address bar")
        case .copyURL: return NSLocalizedString("tinker.header.copyURL", value: "Copy URL", comment: "Tinker panel - Name of the Copy URL button in the page header's address bar")
        case .menu: return NSLocalizedString("tinker.header.siteMenu", value: "Site Menu", comment: "Tinker panel - Name of the button in the page header's address bar that opens a menu for the current website, with items such as Share and Site Settings")
        case .adaptiveTint: return WebContentAddressBarMenuPresenter.adaptiveDarkModeTitle
        }
    }

    private static func icon(of item: AddressBarItem) -> MoreMenuItemIcon {
        switch item {
        case .text: return .system("magnifyingglass")
        case .reader: return .system("doc.plaintext")
        case .siteMemories: return .image(Image("memory-manage-icon").renderingMode(.template))
        case .copyURL: return .system("link")
        case .menu: return .image(menuIcon)
        case .adaptiveTint:
            return AdaptiveDarkModePageState.icon(isDark: true).map { .image(Image(nsImage: $0)) } ?? .system("moon")
        }
    }

    /// The two sliders the address bar's button animates.
    private static let menuIcon = Image(size: CGSize(width: 24, height: 24)) { context in
        var path = Path()
        path.addEllipse(in: CGRect(x: 2, y: 4, width: 6, height: 6))
        path.move(to: CGPoint(x: 11, y: 7))
        path.addLine(to: CGPoint(x: 23, y: 7))
        path.addEllipse(in: CGRect(x: 16, y: 15, width: 6, height: 6))
        path.move(to: CGPoint(x: 1, y: 18))
        path.addLine(to: CGPoint(x: 13, y: 18))
        context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }
}
