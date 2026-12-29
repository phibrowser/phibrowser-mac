// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

/// The Comfortable layout's Space switch: the active Space's icon beside the
/// traffic lights. Hovering shows the Space's card, a click drops the
/// switcher menu, a right-click shows `menu`, and a switch rolls the icon
/// like a ticker.
///
/// Every resident Space keeps its own tab strip, and so its own chip, hidden
/// in the shell window. A chip follows its models only while shown and
/// catches up without animation when it is shown again.
final class SpaceChipView: NSView, TitlebarAwareHitTestable {
    static var height: CGFloat { TabStripMetrics.isCompact ? 26 : 30 }

    private static let iconSize: CGFloat = 22
    /// The bar keeps the chip's outer edge after the traffic lights; this
    /// only pads the icon inside the chip.
    private static let horizontalPadding: CGFloat = 2
    private static let hoverCardDelay: TimeInterval = 0.3
    /// How long a dropped switcher stays open before it closes itself.
    private static let menuAutoCloseAfter: TimeInterval = 10
    private static let rollKey = "phi.spaceChip.roll"

    /// Dropped on left-click.
    var primaryMenu: NSMenu?

    private let slot: SpaceWindowSlot
    private let manager: SpaceManager
    private let resolveOwnerController: () -> BrowserWindowController?
    private let iconLayer = CALayer()
    private let tooltipController = SpaceHoverTooltipController()

    private var displayedSpaceId: String?
    private var iconKey: SpacesStripIcon.Key?
    private var hoveredSpaceId: String?
    private var pendingTooltipWork: DispatchWorkItem?
    private var iconPopover: NSPopover?
    private var needsReload = true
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
        layer?.masksToBounds = true
        iconLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(iconLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(NSLocalizedString("sidebar.spacesPicker.accessibilityLabel", value: "Spaces",
            comment: "Accessibility label for the Spaces picker affordance"))
        bindModel()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.iconSize + 2 * Self.horizontalPadding, height: NSView.noIntrinsicMetric)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.frame = iconFrame
        CATransaction.commit()
    }

    private var iconFrame: CGRect {
        CGRect(x: Self.horizontalPadding, y: (bounds.height - Self.iconSize) / 2,
               width: Self.iconSize, height: Self.iconSize)
    }

    // MARK: - Visibility

    private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    private var isOnScreen: Bool {
        guard isShown else { return false }
        var ancestor: NSView? = self
        while let view = ancestor {
            if view.alphaValue <= 0 { return false }
            ancestor = view.superview
        }
        return true
    }

    override func viewDidHide() {
        super.viewDidHide()
        clearHover()
        closeIconPicker()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUpIfShown()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clearHover()
            closeIconPicker()
        }
        catchUpIfShown()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshIcon()
    }

    private func catchUpIfShown() {
        guard needsReload, isShown else { return }
        needsReload = false
        displayedSpaceId = slot.activeSpaceId
        iconLayer.removeAnimation(forKey: Self.rollKey)
        refreshIcon()
    }

    // MARK: - Model

    private func bindModel() {
        // @Published fires before the store changes; read on the next turn.
        manager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)
        slot.$activeSpaceId
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.activeSpaceChanged(to: $0) }
            .store(in: &cancellables)
        slot.$iconPickerRequestToken
            .dropFirst()
            .sink { [weak self] _ in self?.presentIconPicker() }
            .store(in: &cancellables)
        // A switch ramps the theme every frame; the icon only depends on
        // whether it is dark.
        themeSubscription = subscribe { [weak self] _, appearance in
            guard let self, appearance.isDark != self.iconKey?.isDark else { return }
            self.refreshIcon()
        }
    }

    private func space(_ spaceId: String?) -> Space? {
        guard let spaceId else { return nil }
        return manager.spaces.first { $0.spaceId == spaceId }
    }

    /// A symbol icon takes the Space's own text color, previewing what the
    /// window looks like in that Space.
    private func iconKey(for spaceId: String?) -> SpacesStripIcon.Key {
        let appearance = currentAppearance
        let tint = space(spaceId).map {
            manager.resolvedTheme(forSpaceId: $0.spaceId).color(for: .textPrimary, appearance: appearance)
        } ?? .secondaryLabelColor
        return SpacesStripIcon.Key(iconName: space(spaceId)?.iconName, tint: tint, canvasSize: Self.iconSize,
                                   isDark: appearance.isDark,
                                   scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func setIcon(_ key: SpacesStripIcon.Key) {
        iconKey = key
        let image = SpacesStripIcon.image(for: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contentsScale = image?.recommendedLayerContentsScale(key.scale) ?? key.scale
        iconLayer.contents = image?.layerContents(forContentsScale: iconLayer.contentsScale)
        CATransaction.commit()
    }

    private func refreshIcon() {
        guard isShown else {
            needsReload = true
            return
        }
        let key = iconKey(for: displayedSpaceId)
        guard key != iconKey else { return }
        setIcon(key)
    }

    private func activeSpaceChanged(to spaceId: String?) {
        guard isShown else {
            needsReload = true
            return
        }
        // The card, the hover state and an open icon picker belong to the
        // Space just left, and the pointer may never move to clear them.
        clearHover()
        closeIconPicker()
        let spaces = manager.spaces
        let oldIndex = spaces.firstIndex { $0.spaceId == displayedSpaceId } ?? 0
        let newIndex = spaces.firstIndex { $0.spaceId == spaceId } ?? 0
        let animated = isOnScreen && !CATransaction.disableActions() && iconLayer.contents != nil
        displayedSpaceId = spaceId
        guard animated else {
            iconLayer.removeAnimation(forKey: Self.rollKey)
            setIcon(iconKey(for: spaceId))
            return
        }
        roll(to: iconKey(for: spaceId), upward: newIndex >= oldIndex)
    }

    /// Rolls the leaving icon out one edge while the new one comes in from
    /// the other: a later Space rolls up, an earlier one down. Same curve and
    /// duration as the page slide, so both land together.
    private func roll(to key: SpacesStripIcon.Key, upward: Bool) {
        let duration = PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        let travel = Self.iconSize * (upward ? 1 : -1)
        let leaving = CALayer()
        leaving.frame = iconLayer.frame
        leaving.contentsGravity = iconLayer.contentsGravity
        leaving.contentsScale = iconLayer.contentsScale
        leaving.contents = iconLayer.contents
        leaving.opacity = 0

        func motion(from offset: CGFloat, to end: CGFloat, fading opacity: (Float, Float)) -> CAAnimationGroup {
            let slide = CABasicAnimation(keyPath: "position.y")
            slide.isAdditive = true
            slide.fromValue = offset
            slide.toValue = end
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = opacity.0
            fade.toValue = opacity.1
            let group = CAAnimationGroup()
            group.animations = [slide, fade]
            group.duration = duration
            group.timingFunction = timing
            return group
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { leaving.removeFromSuperlayer() }
        layer?.addSublayer(leaving)
        leaving.add(motion(from: 0, to: -travel, fading: (1, 0)), forKey: Self.rollKey)
        setIcon(key)
        iconLayer.add(motion(from: travel, to: 0, fading: (0, 1)), forKey: Self.rollKey)
        CATransaction.commit()
    }

    // MARK: - Hit testing

    func shouldConsumeHitTest(at point: NSPoint) -> Bool {
        // A left-click here is always meant for the chip, unlike the empty
        // bar around it, where it must reach the titlebar to drag the window.
        let event = NSApp.currentEvent
        return event?.type == .leftMouseDown || ContextMenuEvent.isMouseDown(event) || event?.type == .scrollWheel
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        if ContextMenuEvent.isControlClick(event), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        dropPrimaryMenu()
    }

    override func accessibilityPerformPress() -> Bool {
        dropPrimaryMenu()
        return true
    }

    private func dropPrimaryMenu() {
        guard let primaryMenu else { return }
        // Opening the switcher is a click, not a hover. The menu's tracking
        // loop holds the main queue, so the card goes down now, and stays
        // down under the resting pointer after the menu closes or the picked
        // Space swaps in.
        if let activeId = slot.activeSpaceId { slot.suppressHoverCard(spaceId: activeId) }
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        tooltipController.dismissImmediately()

        let autoClose = Timer(timeInterval: Self.menuAutoCloseAfter, repeats: false) { [weak primaryMenu] _ in
            primaryMenu?.cancelTracking()
        }
        RunLoop.main.add(autoClose, forMode: .eventTracking)
        RunLoop.main.add(autoClose, forMode: .common)
        primaryMenu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bounds.maxY), in: self)
        autoClose.invalidate()
    }

    // MARK: - Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard let activeId = slot.activeSpaceId else { return }
        hoverBegan(activeId)
    }

    override func mouseExited(with event: NSEvent) {
        guard let hovered = hoveredSpaceId else { return }
        hoverEnded(hovered)
    }

    private func closeIconPicker() {
        iconPopover?.performClose(nil)
        iconPopover = nil
    }

    private func clearHover() {
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        hoveredSpaceId = nil
        tooltipController.dismissImmediately()
    }

    /// The chip stands in for the active Space's pip, with the pips' rules:
    /// coming back to it after the hand-off window lifts the click
    /// suppression.
    private func hoverBegan(_ spaceId: String) {
        hoveredSpaceId = spaceId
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

    /// Only the chip on screen may lift the click suppression: the leaving
    /// one also sees an exit when it is hidden after the swap.
    private func hoverEnded(_ spaceId: String) {
        hoveredSpaceId = nil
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
              let window, let space = space(spaceId) else { return }
        let provider = themeStateProvider
        let card = SpaceHoverCard(space: space, manager: manager,
                                  theme: provider.currentTheme, appearance: provider.currentAppearance)
        tooltipController.present(spaceId: spaceId, card: AnyView(card),
                                  anchorScreenRect: window.convertToScreen(convert(bounds, to: nil)),
                                  screen: window.screen)
    }

    // MARK: - Icon picker

    /// Answers the menus' "Change Icon…" for the active Space. The request
    /// reaches every Space's chip in the window; only the one on screen opens.
    private func presentIconPicker() {
        guard isShown else { return }
        if let owner = resolveOwnerController(), let visible = slot.visibleController, visible !== owner { return }
        guard let space = space(slot.activeSpaceId) else { return }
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
            guard let self, let popover, self.iconPopover === popover, self.isShown,
                  self.slot.activeSpaceId == space.spaceId, let window = self.window else { return }
            self.clearHover()
            HoverShield.cover(window, until: popover)
            popover.show(relativeTo: self.iconFrame, of: self, preferredEdge: .maxY)
        }
    }
}
