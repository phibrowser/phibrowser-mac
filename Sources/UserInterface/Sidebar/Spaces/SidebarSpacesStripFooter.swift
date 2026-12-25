// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SnapKit
import SwiftUI

/// The bottom mount shared by docked and floating sidebars. Keeping it in the
/// vertical stack lets notification and media cards reserve their own space
/// above the switcher rather than overlap it.
final class SidebarSpacesStripFooter: NSView {
    // The selection background already leaves 3 pt inside the row.
    private static let bottomBarGap: CGFloat = 5
    private lazy var rowHeight = heightAnchor.constraint(equalToConstant: 0)
    private var switcher: SidebarSpaceSwitcherView?
    private(set) var isActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rowHeight.isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func bind(slot: SpaceWindowSlot, resolveOwnerController: @escaping () -> BrowserWindowController?) {
        guard switcher == nil else { return }
        let switcher = SidebarSpaceSwitcherView(slot: slot, resolveOwnerController: resolveOwnerController)
        addSubview(switcher)
        switcher.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.equalTo(SpacesStripRowView.height)
        }
        self.switcher = switcher
        updateVisibility()
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        updateVisibility()
    }

    func updateVisibility() {
        let visible = isActive && switcher != nil
            && PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
            && SpaceManager.shared.spaces.count > 1
        rowHeight.constant = visible ? SpacesStripRowView.height + Self.bottomBarGap : 0
        switcher?.isHidden = !visible
    }
}

/// Resolve hover and clicks against the fixed Space centers because
/// neighboring item views can overlap in a compact row.
final class SidebarSpaceSwitcherView: NSView, NSMenuDelegate {
    private typealias Layout = SidebarSpacePagination

    private static let transitionDuration: TimeInterval = 0.15
    private static let hoverCardDelay: TimeInterval = 0.3
    /// Matches the header strip's peek: half an icon plus the gap.
    private static let edgeFadeWidth: CGFloat = 16

    private struct Reorder {
        let spaceId: String
        let storeIdentifier: UUID
        var order: SpacesStripOrder
    }

    private let slot: SpaceWindowSlot
    private let manager: SpaceManager
    private let resolveOwnerController: () -> BrowserWindowController?
    private let viewport = SpacesStripReorderView()
    private let selectionLayer = CALayer()
    private let edgeFadeMask = CAGradientLayer()
    private let tooltipController = SpaceHoverTooltipController()

    private var items: [SidebarSpaceSwitcherItemView] = []
    private var activeSpaceId: String?
    private var hoveredSpaceId: String?
    private var isTrackingPipMenu = false
    private var reorder: Reorder?
    /// Shared through the slot so the docked and floating switchers keep the
    /// active Space at the same place.
    private var scrollOffset: CGFloat {
        get { slot.bottomSwitcherScrollOffset }
        set { slot.bottomSwitcherScrollOffset = newValue }
    }
    private var appliedScrollOffset: CGFloat?
    private var laidOutSize: NSSize = .zero
    private var needsReload = true
    private var pendingTooltipWork: DispatchWorkItem?
    private var iconPopover: NSPopover?
    private var trackingArea: NSTrackingArea?
    private var cancellables: Set<AnyCancellable> = []
    private var themeSubscription: AnyObject?

    init(manager: SpaceManager = .shared, slot: SpaceWindowSlot,
         resolveOwnerController: @escaping () -> BrowserWindowController?) {
        self.manager = manager
        self.slot = slot
        self.resolveOwnerController = resolveOwnerController
        super.init(frame: .zero)
        wantsLayer = true
        viewport.wantsLayer = true
        viewport.layer?.masksToBounds = true
        viewport.slot = slot
        viewport.onActivate = { [weak self] in self?.activate($0) }
        viewport.onDragBegan = { [weak self] in self?.beginReorder($0) }
        viewport.onDragEnded = { [weak self] in self?.endReorder($0, didDrop: $1) }
        viewport.dragIcon = { [weak self] id in self?.items.first { $0.spaceId == id }?.icon }
        addSubview(viewport)
        registerForDraggedTypes([SpacesStripReorderView.pasteboardType])
        // Same chip as the header strip's selection.
        selectionLayer.cornerRadius = SidebarSpaceSwitcherItemView.backgroundCornerRadius
        selectionLayer.cornerCurve = .continuous
        selectionLayer.shadowColor = NSColor.black.cgColor
        selectionLayer.shadowOpacity = 0.15
        selectionLayer.shadowRadius = 1
        selectionLayer.shadowOffset = CGSize(width: 0, height: -1)
        selectionLayer.zPosition = -1
        selectionLayer.opacity = 0
        viewport.layer?.addSublayer(selectionLayer)
        edgeFadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        viewport.layer?.mask = edgeFadeMask
        bindModel()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Every resident Space keeps its sidebar, and so this switcher, in the
    /// shell window, hidden through an ancestor. Those stay idle and catch up,
    /// without animation, when shown again.
    private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    override func viewDidHide() {
        super.viewDidHide()
        isTrackingPipMenu = false
        setHoveredSpace(nil, animated: false)
        iconPopover?.performClose(nil)
        iconPopover = nil
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUpIfShown()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        catchUpIfShown()
    }

    private func catchUpIfShown() {
        guard isShown else { return }
        if needsReload {
            reload(relayout: true)
        } else if appliedScrollOffset != scrollOffset {
            applyLayout(animated: false)
        }
    }

    private func bindModel() {
        // @Published fires before the store changes; read on the next turn.
        manager.objectWillChange
            .merge(with: AgentSpaceManager.shared.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        slot.$activeSpaceId
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.activeSpaceChanged() }
            .store(in: &cancellables)
        slot.$iconPickerRequestToken
            .dropFirst()
            .sink { [weak self] _ in self?.presentIconPicker() }
            .store(in: &cancellables)
        themeSubscription = subscribe { [weak self] _, _ in
            self?.updateSelectionColor()
            self?.refreshIcons()
        }
    }

    private var displayedSpaces: [Space] {
        let presented = slot.presentedSpaces
        return reorder?.order.displaying(presented) ?? presented
    }

    private func reload(relayout: Bool = false, animatingReorder: Bool = false) {
        guard isShown else {
            needsReload = true
            return
        }
        needsReload = false
        let invalidated = reorder.map {
            $0.storeIdentifier != manager.storeIdentifier || liveSpace($0.spaceId) == nil
        } ?? false
        if invalidated { reorder = nil }
        let spaces = displayedSpaces
        let ids = spaces.map(\.spaceId)
        // Most publishes change nothing here; relaying out would cut short a
        // running hover transition. Selection changes animate separately.
        let structureChanged = ids != items.map(\.spaceId)
        if structureChanged {
            var reusable = Dictionary(uniqueKeysWithValues: items.map { ($0.spaceId, $0) })
            items = ids.map { id in
                if let item = reusable.removeValue(forKey: id) { return item }
                let item = SidebarSpaceSwitcherItemView(spaceId: id)
                item.onPress = { [weak self] in self?.activate(id) }
                viewport.addSubview(item)
                return item
            }
            reusable.values.forEach { $0.removeFromSuperview() }
            viewport.subviews = items
            viewport.orderedSpaceIds = ids
            viewport.visibleRange = items.indices
            viewport.allowsReordering = items.count > 1
        }
        if let hovered = hoveredSpaceId, !ids.contains(hovered) {
            setHoveredSpace(nil, animated: false)
        }
        tooltipController.dismissIfOwnerMissing(liveSpaceIds: ids)
        let needsLayout = structureChanged || relayout || invalidated
        if needsLayout { activeSpaceId = slot.activeSpaceId }
        updateAccessibility(spaces: spaces)
        refreshIcons()
        guard needsLayout else { return }
        if reorder == nil && !animatingReorder { revealActiveSpace() }
        applyLayout(animated: animatingReorder, reordering: animatingReorder)
    }

    private func activeSpaceChanged() {
        guard isShown else {
            needsReload = true
            return
        }
        activeSpaceId = slot.activeSpaceId
        updateAccessibility(spaces: displayedSpaces)
        revealActiveSpace()
        applyLayout(animated: true)
    }

    private func liveSpace(_ spaceId: String) -> Space? {
        slot.presentedSpaces.first { $0.spaceId == spaceId }
    }

    private func updateAccessibility(spaces: [Space]) {
        let format = NSLocalizedString("sidebar.spacesStrip.pageAccessibilityValue", value: "Page %1$ld of %2$ld",
            comment: "Sidebar Space dot accessibility value; the current dot's one-based position, then the total number of Spaces")
        for (index, space) in spaces.enumerated() where items.indices.contains(index) {
            let item = items[index]
            item.setAccessibilityLabel(space.name)
            item.setAccessibilityValue(String.localizedStringWithFormat(format, index + 1, spaces.count))
            item.setAccessibilitySelected(space.spaceId == activeSpaceId)
        }
    }

    private func refreshIcons() {
        guard isShown else {
            needsReload = true
            return
        }
        let isDark = currentAppearance.isDark
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let tasks = AgentSpaceManager.shared.tasksBySpaceId
        for space in slot.presentedSpaces {
            guard let item = items.first(where: { $0.spaceId == space.spaceId }) else { continue }
            let badge = tasks[space.spaceId].map { AgentDriverBadge.make(agentName: $0.agentName, origin: $0.origin) }
            let key = SidebarSpaceSwitcherItemView.IconKey(
                iconName: space.iconName, agentAsset: badge?.assetName, agentSymbol: badge?.symbol,
                isDark: isDark, scale: scale)
            guard item.iconKey != key else { continue }
            let image = badge.flatMap { Self.badgeImage($0, isDark: isDark) }
                ?? SpaceIconView.rasterizedImage(for: space.iconName, canvasSize: SidebarSpaceSwitcherItemView.iconCanvasSize,
                                                 scale: scale, isDark: isDark, tint: isDark ? .white : .black)
            item.setIcon(image, key: key, scale: scale)
        }
    }

    /// Matches the header pip: brand assets carry padding around their ink, so
    /// they draw larger to line up with SF Symbols.
    private static func badgeImage(_ badge: AgentDriverBadge, isDark: Bool) -> NSImage? {
        let canvas = SidebarSpaceSwitcherItemView.iconCanvasSize
        let glyphSize: CGFloat = 14
        let image: NSImage?
        let drawSize: NSSize
        if let asset = badge.assetName {
            image = NSImage(named: asset)
            let side = glyphSize / AgentDriverBadge.assetInkRatio
            drawSize = NSSize(width: side, height: side)
        } else {
            image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: glyphSize, weight: .semibold))
            drawSize = image?.size ?? .zero
        }
        guard let image else { return nil }
        let tint = isDark ? NSColor.white : NSColor.black
        return NSImage(size: NSSize(width: canvas, height: canvas), flipped: false) { rect in
            let target = NSRect(x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
                                width: drawSize.width, height: drawSize.height)
            image.draw(in: target)
            tint.set()
            target.fill(using: .sourceAtop)
            return true
        }
    }

    override func layout() {
        super.layout()
        // A hidden switcher's active Space may be stale; revealing it would
        // move the shared offset under the shown one. Forget the size so the
        // first layout once shown lays out again.
        guard isShown else {
            needsReload = true
            laidOutSize = .zero
            return
        }
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        if needsReload {
            reload(relayout: true)
            return
        }
        revealActiveSpace()
        applyLayout(animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshIcons()
    }

    private var pagination: Layout { Layout(count: items.count, rowWidth: bounds.width) }

    private func index(of spaceId: String?) -> Int? {
        guard let spaceId else { return nil }
        return items.firstIndex { $0.spaceId == spaceId }
    }

    /// Only the active Space scrolls into view. Hovering never moves the row.
    private func revealActiveSpace() {
        scrollOffset = pagination.scrollOffset(revealing: index(of: activeSpaceId), current: scrollOffset)
    }

    private var animatesTransitions: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && window?.occlusionState.contains(.visible) == true
    }

    private func updateSelectionColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selectionLayer.backgroundColor = NSColor(resource: .sidebarTabSelected).cgColor
        }
    }

    private func applyLayout(animated: Bool, reordering: Bool = false) {
        let layout = pagination
        viewport.frame = NSRect(x: Layout.edgeInset, y: 0, width: layout.viewport, height: bounds.height)
        scrollOffset = min(scrollOffset, layout.maxScrollOffset)
        appliedScrollOffset = scrollOffset
        viewport.bottomLayout = (layout, scrollOffset)
        let itemWidth = SidebarSpaceSwitcherItemView.width
        let backgroundSize = Layout.backgroundSize(
            forSlotWidth: Layout.iconSlotWidth(count: items.count, rowWidth: bounds.width))
        let hoveredIndex = index(of: hoveredSpaceId)
        let activeIndex = index(of: activeSpaceId)
        let expandedIndex = Layout.expandedIndex(hovered: hoveredIndex, active: activeIndex)
        let animate = animated && animatesTransitions
        let timing = CAMediaTimingFunction(name: reordering ? .easeInEaseOut : .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(!animate)
        CATransaction.setAnimationDuration(Self.transitionDuration)
        CATransaction.setAnimationTimingFunction(timing)
        selectionLayer.bounds = CGRect(origin: .zero, size: backgroundSize)
        if let activeIndex {
            let frame = layout.frame(at: activeIndex, scrollOffset: scrollOffset, height: bounds.height)
            selectionLayer.position = CGPoint(x: frame.midX, y: frame.midY)
        }
        selectionLayer.opacity = layout.mode == .icons && activeIndex != nil && reorder?.spaceId != activeSpaceId ? 1 : 0
        updateEdgeFades(maxScrollOffset: layout.maxScrollOffset)
        CATransaction.commit()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? Self.transitionDuration : 0
            context.timingFunction = timing
            context.allowsImplicitAnimation = animate
            for (index, item) in items.enumerated() {
                let center = layout.frame(at: index, scrollOffset: scrollOffset, height: bounds.height).midX
                let frame = viewport.backingAlignedRect(
                    NSRect(x: center - itemWidth / 2, y: 0, width: itemWidth, height: bounds.height),
                    options: .alignAllEdgesNearest)
                let target = animate ? item.animator() : item
                target.frame = frame
                target.alphaValue = item.spaceId == reorder?.spaceId ? 0 : 1
                let state: SidebarSpaceSwitcherItemView.State
                switch layout.mode {
                case .icons:
                    let isEmphasized = index == hoveredIndex || item.spaceId == activeSpaceId
                    state = isEmphasized
                        ? .icon(hoverBackground: index == hoveredIndex && index != activeIndex)
                        : .mutedIcon
                case .dots:
                    state = index == expandedIndex ? .icon(hoverBackground: false) : .dot
                }
                item.apply(state, backgroundSize: backgroundSize, animated: animate, duration: Self.transitionDuration)
            }
        }
    }

    /// Fades an edge only while Spaces are scrolled out past it.
    private func updateEdgeFades(maxScrollOffset: CGFloat) {
        let width = viewport.bounds.width
        edgeFadeMask.frame = viewport.bounds
        guard width > 0 else { return }
        let fade = min(Self.edgeFadeWidth, width / 2) / width
        let opaque = NSColor.black.cgColor
        let clear = NSColor.clear.cgColor
        edgeFadeMask.colors = [scrollOffset > 0.5 ? clear : opaque, opaque, opaque,
                               scrollOffset < maxScrollOffset - 0.5 ? clear : opaque]
        edgeFadeMask.locations = [0, fade, 1 - fade, 1].map { NSNumber(value: Double($0)) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    private func spaceId(at event: NSEvent) -> String? {
        spaceId(atWindowPoint: event.locationInWindow)
    }

    private func spaceId(atWindowPoint location: NSPoint) -> String? {
        let point = viewport.convert(location, from: nil)
        guard viewport.bounds.contains(point) else { return nil }
        guard let index = pagination.index(at: point.x, scrollOffset: scrollOffset) else { return nil }
        return items[index].spaceId
    }

    override func mouseEntered(with event: NSEvent) {
        setHoveredSpace(spaceId(at: event), animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        setHoveredSpace(spaceId(at: event), animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredSpace(nil, animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        if ContextMenuEvent.isControlClick(event), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isShown, reorder == nil, let window, let id = spaceId(at: event),
              let space = liveSpace(id) else { return super.menu(for: event) }
        return AppController.shared?.makeSpacePipMenu(
            for: space, in: slot, manager: manager,
            triggerScreenPoint: window.convertPoint(toScreen: event.locationInWindow), delegate: self
        ) { [weak self] in
            self?.presentIconPicker(for: id)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        // Keep the clicked icon expanded without showing its hover card.
        isTrackingPipMenu = true
        if let hoveredSpaceId { hoverEnded(hoveredSpaceId) }
        tooltipController.dismissImmediately()
        hoveredSpaceId = menu.identifier?.rawValue
        applyLayout(animated: false)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard isTrackingPipMenu else { return }
        isTrackingPipMenu = false
        let id = window.flatMap { spaceId(atWindowPoint: $0.mouseLocationOutsideOfEventStream) }
        setHoveredSpace(id, animated: true)
    }

    override func scrollWheel(with event: NSEvent) {
        guard reorder == nil else { return }
        let maxOffset = pagination.maxScrollOffset
        guard maxOffset > 0 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        let step = event.hasPreciseScrollingDeltas ? delta : delta * Layout.minDotSlotWidth
        scrollOffset = min(max(0, scrollOffset - step), maxOffset)
        applyLayout(animated: false)
        setHoveredSpace(spaceId(at: event), animated: true)
    }

    private func setHoveredSpace(_ spaceId: String?, animated: Bool) {
        guard !isTrackingPipMenu, hoveredSpaceId != spaceId, reorder == nil || spaceId == nil else { return }
        if let old = hoveredSpaceId { hoverEnded(old) }
        hoveredSpaceId = spaceId
        if let spaceId { hoverBegan(spaceId) }
        applyLayout(animated: animated)
    }

    /// Same rules as the header strip: moving onto another Space, or back onto
    /// the clicked one after the hand-off window, lifts the click suppression.
    private func hoverBegan(_ spaceId: String) {
        if let suppressed = slot.hoverCardSuppressedSpaceId,
           suppressed != spaceId || slot.isHoverCardSuppressionStale {
            slot.hoverCardSuppressedSpaceId = nil
        }
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        if tooltipController.isWarm {
            presentHoverCard(for: spaceId)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingTooltipWork = nil
            self?.presentHoverCard(for: spaceId)
        }
        pendingTooltipWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverCardDelay, execute: work)
    }

    /// Only the visible window may lift the click suppression: the leaving
    /// window's switcher also sees an exit when it orders out after the swap.
    private func hoverEnded(_ spaceId: String) {
        if slot.hoverCardSuppressedSpaceId == spaceId {
            let owner = resolveOwnerController()
            if owner == nil || owner === slot.visibleController {
                slot.hoverCardSuppressedSpaceId = nil
            }
        }
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        tooltipController.dismiss(spaceId: spaceId)
    }

    private func presentHoverCard(for spaceId: String) {
        guard hoveredSpaceId == spaceId, iconPopover?.isShown != true,
              slot.hoverCardSuppressedSpaceId != spaceId,
              let window,
              let space = liveSpace(spaceId),
              let index = index(of: spaceId) else { return }
        let slotRect = pagination.frame(at: index, scrollOffset: scrollOffset, height: viewport.bounds.height)
            .intersection(viewport.bounds)
        let screenRect = window.convertToScreen(viewport.convert(slotRect, to: nil))
        let provider = themeStateProvider
        let card = SpaceHoverCard(space: space, manager: manager,
                                  theme: provider.currentTheme, appearance: provider.currentAppearance)
        tooltipController.present(spaceId: spaceId, card: AnyView(card), anchorScreenRect: screenRect,
                                  screen: window.screen)
    }

    /// Answers the menus' "Change Icon…" while the switcher sits at the bottom;
    /// the header strip, detached then, answers it at the top.
    private func presentIconPicker(for pipId: String? = nil) {
        guard isShown else { return }
        if let owner = resolveOwnerController(), let visible = slot.visibleController, visible !== owner { return }
        guard let spaceId = pipId ?? slot.activeSpaceId, let space = liveSpace(spaceId) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 262, height: IconPicker.preferredHeight)
        popover.contentViewController = NSHostingController(rootView: IconPicker(
            selected: IconPickerSelection.fromStorageValue(space.iconName),
            showsGroups: true
        ) { [weak self, weak popover] selection in
            self?.manager.changeIcon(spaceId: space.spaceId, iconName: selection.storageValue,
                                     expectedStoreIdentifier: space.storeIdentifier)
            popover?.performClose(nil)
        })
        iconPopover?.performClose(nil)
        iconPopover = popover
        // The request arrives while the menu is still tracking.
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak popover] in
            guard let self, let popover, self.iconPopover === popover,
                  self.isShown, pipId != nil || self.slot.activeSpaceId == spaceId,
                  self.manager.acceptsStoreAction(from: space.storeIdentifier),
                  let window = self.window,
                  let index = self.index(of: spaceId) else { return }
            self.setHoveredSpace(nil, animated: false)
            let slotRect = self.pagination.frame(at: index, scrollOffset: self.scrollOffset,
                                                 height: self.viewport.bounds.height)
                .intersection(self.viewport.bounds)
            guard !slotRect.isNull, !slotRect.isEmpty else { return }
            HoverShield.cover(window, until: popover)
            popover.show(relativeTo: slotRect, of: self.viewport, preferredEdge: .maxY)
        }
    }

    // MARK: - Reorder

    private func beginReorder(_ spaceId: String) {
        guard !slot.isCreatingSpace, let store = manager.storeIdentifier,
              manager.acceptsStoreAction(from: store), liveSpace(spaceId) != nil else { return }
        reorder = Reorder(spaceId: spaceId, storeIdentifier: store, order: SpacesStripOrder(manager.spaces))
        if hoveredSpaceId != nil {
            setHoveredSpace(nil, animated: false)
        } else {
            applyLayout(animated: false)
        }
        tooltipController.dismissImmediately()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? SpacesStripReorderView === viewport,
              let dragging = reorder?.spaceId, !slot.isCreatingSpace else { return [] }
        let point = viewport.convert(sender.draggingLocation, from: nil)
        if let index = pagination.index(at: point.x, scrollOffset: scrollOffset),
           reorder?.order.move(dragging, over: items[index].spaceId) == true {
            reload(animatingReorder: true)
        }
        return .move
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard draggingUpdated(sender) == .move, let reorder,
              manager.acceptsStoreAction(from: reorder.storeIdentifier),
              let index = index(of: reorder.spaceId) else { return false }
        let current = manager.spaces.map(\.spaceId)
        guard Set(reorder.order.ids) == Set(current) else { return false }
        if reorder.order.ids != current {
            manager.reorder(spaceIds: reorder.order.ids, expectedStoreIdentifier: reorder.storeIdentifier)
        }
        let frame = convert(viewport.slotRect(at: index), from: viewport)
        SpacesStripReorderView.animateDrop(sender, into: frame, in: self)
        return true
    }

    private func endReorder(_ spaceId: String, didDrop: Bool) {
        guard reorder?.spaceId == spaceId else { return }
        reorder = nil
        // Keep the landed order while the background store write publishes.
        // A cancelled drag restores the original slots without moving the viewport.
        if didDrop {
            applyLayout(animated: true, reordering: true)
        } else {
            reload(relayout: true, animatingReorder: true)
        }
    }

    private func activate(_ spaceId: String) {
        guard let space = liveSpace(spaceId),
              manager.acceptsStoreAction(from: space.storeIdentifier),
              // The create form keeps the switcher visible for reference only.
              !slot.isCreatingSpace else { return }
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        tooltipController.dismiss(spaceId: spaceId)
        // Keep the card down across the window swap until the pointer leaves.
        slot.suppressHoverCard(spaceId: spaceId)
        slot.activate(spaceId: spaceId, userInitiated: true)
    }
}

private final class SidebarSpaceSwitcherItemView: NSView {
    struct IconKey: Equatable {
        let iconName: String
        let agentAsset: String?
        let agentSymbol: String?
        let isDark: Bool
        let scale: CGFloat
    }

    enum State: Equatable {
        case dot
        case icon(hoverBackground: Bool)
        case mutedIcon
    }

    static let iconCanvasSize: CGFloat = 18
    private static let dotDiameter: CGFloat = 5
    private static let dotOpacity: Float = 0.4
    private static let mutedIconOpacity: Float = 0.4
    /// Slots narrower than this overlap; the switcher hit-tests by slot.
    static let width = SidebarSpacePagination.maxIconSlotWidth
    static let backgroundCornerRadius: CGFloat = 8

    let spaceId: String
    private(set) var iconKey: IconKey?
    private(set) var icon: NSImage?
    var onPress: (() -> Void)?

    private let hoverLayer = CALayer()
    private let dotLayer = CALayer()
    private let iconLayer = CALayer()

    init(spaceId: String) {
        self.spaceId = spaceId
        super.init(frame: .zero)
        wantsLayer = true
        hoverLayer.cornerRadius = Self.backgroundCornerRadius
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        hoverLayer.phi(source: self).setBackgroundColor(.sidebarTabHoveredBackground)
        dotLayer.cornerRadius = Self.dotDiameter / 2
        dotLayer.phi(source: self).setBackgroundColor(.textPrimary)
        iconLayer.contentsGravity = .resizeAspect
        iconLayer.opacity = 0
        layer?.addSublayer(hoverLayer)
        layer?.addSublayer(dotLayer)
        layer?.addSublayer(iconLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        hoverLayer.position = center
        dotLayer.bounds = CGRect(x: 0, y: 0, width: Self.dotDiameter, height: Self.dotDiameter)
        dotLayer.position = center
        iconLayer.bounds = CGRect(x: 0, y: 0, width: Self.iconCanvasSize, height: Self.iconCanvasSize)
        iconLayer.position = center
        CATransaction.commit()
    }

    func setIcon(_ image: NSImage?, key: IconKey, scale: CGFloat) {
        iconKey = key
        icon = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contentsScale = image?.recommendedLayerContentsScale(scale) ?? scale
        iconLayer.contents = image?.layerContents(forContentsScale: iconLayer.contentsScale)
        CATransaction.commit()
    }

    func apply(_ state: State, backgroundSize: CGSize, animated: Bool, duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        hoverLayer.bounds = CGRect(origin: .zero, size: backgroundSize)
        switch state {
        case .dot:
            dotLayer.opacity = Self.dotOpacity
            iconLayer.opacity = 0
            hoverLayer.opacity = 0
        case .icon(let hoverBackground):
            dotLayer.opacity = 0
            iconLayer.opacity = 1
            hoverLayer.opacity = hoverBackground ? 1 : 0
        case .mutedIcon:
            dotLayer.opacity = 0
            iconLayer.opacity = Self.mutedIconOpacity
            hoverLayer.opacity = 0
        }
        CATransaction.commit()
    }
}
