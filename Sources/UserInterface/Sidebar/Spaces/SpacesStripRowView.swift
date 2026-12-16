// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

/// The sidebar's Space switcher row: one icon pip per Space, a chip behind
/// the active one, and a trailing "+" (or "…" once pips overflow).
///
/// A Space switch costs the main thread one model update and one layout. The
/// chip, the viewport shift and the edge fades then move as Core Animation
/// animations, which keep playing in the render server while the switch
/// blocks the main thread. Pips sit on a fixed grid inside `content`; the
/// viewport scrolls by moving `content`, so the chip rides the row.
///
/// Every resident Space keeps its own row in the shell window, hidden. A row
/// follows its models only while shown, and catches up without animation when
/// it is shown again, so the entering row is at rest when a switch reveals it.
final class SpacesStripRowView: NSView {
    static let height: CGFloat = 32

    private typealias Layout = SpacesStripRowLayout

    /// Matches the sidebar's address bar and pinned tabs.
    private static let horizontalPadding = WebContentConstant.edgesSpacing
    private static let hoverCardDelay: TimeInterval = 0.3
    /// Room above and below the row for the placeholder's entrance outline.
    private static let verticalBleed: CGFloat = 6
    private static let slideKey = "phi.spacesStrip.slide"

    private enum Motion {
        case switchSpace(TimeInterval)
        case creationShift
        case reorder
        case wheel

        var duration: TimeInterval {
            switch self {
            case .switchSpace(let duration): return duration
            case .creationShift: return 0.2
            case .reorder, .wheel: return 0.15
            }
        }

        var timing: CAMediaTimingFunction {
            switch self {
            case .switchSpace, .reorder: return CAMediaTimingFunction(name: .easeInEaseOut)
            case .creationShift: return CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1)
            case .wheel: return CAMediaTimingFunction(name: .easeOut)
            }
        }
    }

    private let slot: SpaceWindowSlot
    private let manager: SpaceManager
    private let resolveOwnerController: () -> BrowserWindowController?

    private let viewport = SpacesStripPassiveView()
    private let content = SpacesStripPassiveView()
    private let chipLayer = CALayer()
    private let fadeMask = CAGradientLayer()
    private let placeholder = SpacesStripPlaceholderView()
    private let trailingButton = SpacesStripTrailingButton()
    private let tooltipController = SpaceHoverTooltipController()
    private let wheelTracker = SpacesStripWheelTracker()
    let reorderView = SpacesStripReorderView()

    private var pips: [SpacesStripPipView] = []
    /// Every Space in strip order, rearranged live while a pip is dragged.
    private var orderedIds: [String] = []
    private var activeSpaceId: String?
    private var heldSelection: (source: String, target: String)?
    private var swipe: (source: String, target: String, progress: CGFloat)?
    private var isCreating = false
    private var draggingId: String?
    private var isRowHovered = false
    /// Index of the first pip in the sliding viewport.
    private var startIndex = 0
    private var geometry = Layout.Viewport(width: 0, contentX: 0, leadingFade: 0, trailingFade: 0,
                                           hasOverflow: false, wholePips: 0..<0)
    private var isChipShown = false
    private var hoveredSpaceId: String?
    private var pressedSpaceId: String?
    private var pendingTooltipWork: DispatchWorkItem?
    private var iconPopover: NSPopover?
    private var storeIdentifier: UUID?
    private var iconsAreDark: Bool?
    private var laidOutSize: NSSize = .zero
    private var needsReload = true
    private var trackingArea: NSTrackingArea?
    private var cancellables: Set<AnyCancellable> = []
    private var themeSubscription: AnyObject?

    /// The footer switcher stands in for this row, which is out of the header.
    private(set) var showsPagination = false

    /// The row sits in the header's control row: pips line up beside the
    /// trailing slot, slide continuously with the width, and "+" stays shown.
    var sitsInControlRow = false {
        didSet {
            guard oldValue != sitsInControlRow else { return }
            updateTrailingButton(animated: false)
            relayoutAtRest()
        }
    }

    init(manager: SpaceManager = .shared, slot: SpaceWindowSlot,
         resolveOwnerController: @escaping () -> BrowserWindowController?) {
        self.manager = manager
        self.slot = slot
        self.resolveOwnerController = resolveOwnerController
        storeIdentifier = manager.storeIdentifier
        super.init(frame: .zero)
        wantsLayer = true
        viewport.wantsLayer = true
        content.wantsLayer = true
        addSubview(viewport)
        viewport.addSubview(content)
        content.addSubview(placeholder)
        content.addSubview(reorderView)
        addSubview(trailingButton)

        chipLayer.cornerRadius = 8
        chipLayer.cornerCurve = .continuous
        chipLayer.shadowColor = NSColor.black.cgColor
        chipLayer.shadowOpacity = 0.15
        chipLayer.shadowRadius = 1
        chipLayer.shadowOffset = CGSize(width: 0, height: 1)
        chipLayer.zPosition = -1
        chipLayer.opacity = 0
        content.layer?.addSublayer(chipLayer)

        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        viewport.layer?.mask = fadeMask

        placeholder.isHidden = true
        trailingButton.onPress = { [weak self] in self?.trailingButtonPressed() }
        reorderView.slot = slot
        reorderView.onActivate = { [weak self] in self?.activate($0) }
        reorderView.onDragBegan = { [weak self] in self?.slot.stripReorderDraggingId = $0 }
        reorderView.onDragEnded = { [weak self] in self?.reorderDragEnded(spaceId: $0, didDrop: $1) }
        reorderView.dragImage = { [weak self] in self?.dragImage(for: $0) }
        reorderView.isSlotVisible = { [weak self] x in
            guard let self else { return false }
            let viewportX = self.geometry.contentX + x
            return viewportX >= 0 && viewportX <= self.geometry.width
        }
        registerForDraggedTypes([.string])
        bindModel()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// The window moves by its background; a drag over the row must not.
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: - Visibility

    private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    /// Shown, and not faded out by an ancestor: a band slide fades the
    /// entering sidebar's header to alpha 0 while its band slides in.
    private var isOnScreen: Bool {
        guard isShown else { return false }
        var ancestor: NSView? = self
        while let view = ancestor {
            if view.alphaValue <= 0 { return false }
            ancestor = view.superview
        }
        return true
    }

    /// Motion plays only for the row the user sees. A model change that
    /// arrives inside a transaction whose caller turned actions off lands at
    /// rest (a swipe landing where its preview already travelled); a caller
    /// that asks for the motion by name gets it whatever its transaction says.
    private func resolved(_ motion: Motion, honoringTransaction: Bool = true) -> Motion? {
        guard isOnScreen, !(honoringTransaction && CATransaction.disableActions()) else { return nil }
        if case .creationShift = motion, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            return nil
        }
        return motion
    }

    /// The header hides the row while there is a single Space. Its width is
    /// unchanged when it comes back, so no layout re-anchors the viewport.
    override var isHidden: Bool {
        didSet {
            guard oldValue, !isHidden, !needsReload else { return }
            relayoutAtRest()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        clearTransientState()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUpIfShown()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clearTransientState() }
        catchUpIfShown()
    }

    private func catchUpIfShown() {
        guard needsReload, isShown else { return }
        activeSpaceId = slot.activeSpaceId
        isCreating = slot.isCreatingSpace
        draggingId = slot.stripReorderDraggingId
        isRowHovered = slot.isStripRowHovered
        swipe = nil
        // A row that joins a drag begun elsewhere previews from the store.
        orderedIds = manager.spaces.map(\.spaceId)
        updateColors()
        reload()
        applyDragDim(animated: false)
        updatePlaceholder(animated: false)
        updateTrailingButton(animated: false)
    }

    private func clearTransientState() {
        setHoveredSpace(nil)
        pressedSpaceId = nil
        tooltipController.dismissImmediately()
        iconPopover?.performClose(nil)
        iconPopover = nil
    }

    // MARK: - Model

    private func bindModel() {
        // @Published fires before the store changes; read on the next turn.
        manager.objectWillChange
            .merge(with: AgentSpaceManager.shared.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        // The slot's own values are taken as published, in the turn that
        // changes them: a switch can block the main thread right after.
        slot.$activeSpaceId
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.activeSpaceChanged(to: $0) }
            .store(in: &cancellables)
        slot.$isCreatingSpace
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.creatingChanged(to: $0) }
            .store(in: &cancellables)
        slot.$creatingSpaceIconValue
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.updatePlaceholderIcon($0) }
            .store(in: &cancellables)
        slot.$stripReorderDraggingId
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.draggingChanged(to: $0) }
            .store(in: &cancellables)
        slot.$isStripRowHovered
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] hovered in
                guard let self else { return }
                guard self.isShown else {
                    self.needsReload = true
                    return
                }
                self.isRowHovered = hovered
                self.updateTrailingButton(animated: true)
            }
            .store(in: &cancellables)
        slot.$iconPickerRequestToken
            .dropFirst()
            .sink { [weak self] _ in self?.presentIconPicker() }
            .store(in: &cancellables)
        wheelTracker.pipSteps
            .sink { [weak self] in self?.stepViewport(by: $0) }
            .store(in: &cancellables)
        // A switch ramps the theme every frame; the icons only depend on
        // whether it is dark.
        themeSubscription = subscribe { [weak self] _, appearance in
            guard let self else { return }
            self.updateColors()
            if appearance.isDark != self.iconsAreDark { self.refreshIcons() }
        }
    }

    private var selectedSpaceId: String? { heldSelection?.source ?? activeSpaceId }

    private func index(of spaceId: String?) -> Int? {
        guard let spaceId else { return nil }
        return pips.firstIndex { $0.spaceId == spaceId }
    }

    private func liveSpace(_ spaceId: String) -> Space? {
        slot.presentedSpaces.first { $0.spaceId == spaceId }
    }

    /// Presented Spaces in `orderedIds` order, with any the snapshot doesn't
    /// know yet appended. Agent Spaces hosted by other windows are not
    /// presented here.
    private func displayedSpaces() -> [Space] {
        let presented = slot.presentedSpaces
        guard !orderedIds.isEmpty else { return presented }
        let byId = Dictionary(presented.map { ($0.spaceId, $0) }, uniquingKeysWith: { first, _ in first })
        var result = orderedIds.compactMap { byId[$0] }
        let known = Set(orderedIds)
        result.append(contentsOf: presented.filter { !known.contains($0.spaceId) })
        return result
    }

    private func reload() {
        guard isShown else {
            needsReload = true
            return
        }
        let caughtUp = needsReload
        needsReload = false
        if storeIdentifier != manager.storeIdentifier {
            storeIdentifier = manager.storeIdentifier
            clearTransientState()
            if draggingId != nil { slot.stripReorderDraggingId = nil }
            draggingId = nil
        }
        // An in-flight drag keeps its own arrangement; its drop commits it.
        if draggingId == nil { orderedIds = manager.spaces.map(\.spaceId) }
        let spaces = displayedSpaces()
        let structureChanged = syncPips(to: spaces)
        let ids = spaces.map(\.spaceId)
        if let hovered = hoveredSpaceId, !ids.contains(hovered) { setHoveredSpace(nil) }
        if let pressed = pressedSpaceId, !ids.contains(pressed) { pressedSpaceId = nil }
        tooltipController.dismissIfOwnerMissing(liveSpaceIds: ids)
        // A rename or an agent task changes a pip without changing the row.
        if !structureChanged { configurePips(spaces: spaces) }
        refreshIcons()
        // Most publishes change nothing here, and a layout at rest would cut
        // a running switch short.
        guard structureChanged || caughtUp else { return }
        if draggingId == nil { reanchor() }
        applyLayout(nil)
    }

    private func syncPips(to spaces: [Space]) -> Bool {
        let ids = spaces.map(\.spaceId)
        guard ids != pips.map(\.spaceId) else { return false }
        var reusable = Dictionary(pips.map { ($0.spaceId, $0) }, uniquingKeysWith: { first, _ in first })
        pips = ids.map { id in
            if let pip = reusable.removeValue(forKey: id) { return pip }
            let pip = SpacesStripPipView(spaceId: id)
            pip.onPress = { [weak self] in self?.activate(id) }
            content.addSubview(pip, positioned: .below, relativeTo: reorderView)
            return pip
        }
        reusable.values.forEach { $0.removeFromSuperview() }
        // Accessibility lists the pips in subview order.
        content.subviews = [placeholder] + pips + [reorderView]
        configurePips(spaces: spaces)
        return true
    }

    private func configurePips(spaces: [Space]) {
        let tasks = AgentSpaceManager.shared.tasksBySpaceId
        let pageFormat = NSLocalizedString("sidebar.spacesStrip.pageAccessibilityValue", value: "Page %1$ld of %2$ld",
            comment: "Sidebar Space dot accessibility value; the current dot's one-based position, then the total number of Spaces")
        for (index, space) in spaces.enumerated() where pips.indices.contains(index) {
            let pip = pips[index]
            pip.setAccessibilityLabel(space.name)
            pip.setAccessibilityValue(String.localizedStringWithFormat(pageFormat, index + 1, spaces.count))
            pip.setAccessibilitySelected(space.spaceId == selectedSpaceId)
            pip.setBadge(tasks[space.spaceId].map(SpacesStripPipView.Badge.init(task:)))
            pip.showsGroupDivider = index > 0 && space.isAnyAgentSpace && !spaces[index - 1].isAnyAgentSpace
        }
    }

    private func refreshIcons() {
        guard isShown else {
            needsReload = true
            return
        }
        let isDark = currentAppearance.isDark
        iconsAreDark = isDark
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let tasks = AgentSpaceManager.shared.tasksBySpaceId
        for space in slot.presentedSpaces {
            guard let pip = pips.first(where: { $0.spaceId == space.spaceId }) else { continue }
            let badge = tasks[space.spaceId].map { AgentDriverBadge.make(agentName: $0.agentName, origin: $0.origin) }
            let key = SpacesStripIcon.Key(iconName: space.iconName, agentAsset: badge?.assetName,
                                          agentSymbol: badge?.symbol, isDark: isDark, scale: scale)
            guard pip.iconKey != key else { continue }
            pip.setIcon(SpacesStripIcon.image(for: key), key: key)
        }
        pips.forEach { $0.refreshBadge(scale: scale) }
        if isCreating { updatePlaceholderIcon(slot.creatingSpaceIconValue) }
    }

    private func activeSpaceChanged(to spaceId: String?) {
        guard isShown else {
            needsReload = true
            return
        }
        // A Space created and activated in one turn has no pip yet.
        if let spaceId, index(of: spaceId) == nil { reload() }
        activeSpaceId = spaceId
        guard heldSelection == nil else { return }
        selectionChanged(.switchSpace(PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()))
    }

    private func selectionChanged(_ motion: Motion?, honoringTransaction: Bool = true) {
        reanchor()
        applyLayout(swipe == nil ? motion.flatMap { resolved($0, honoringTransaction: honoringTransaction) } : nil)
        for pip in pips { pip.setAccessibilitySelected(pip.spaceId == selectedSpaceId) }
        updateHoverWash()
    }

    private func creatingChanged(to creating: Bool) {
        guard isShown else {
            needsReload = true
            return
        }
        isCreating = creating
        if creating {
            // The create form's row is read-only.
            if draggingId != nil { slot.stripReorderDraggingId = nil }
            orderedIds = manager.spaces.map(\.spaceId)
            _ = syncPips(to: displayedSpaces())
        }
        reanchor()
        let motion = resolved(.creationShift)
        applyLayout(motion)
        updatePlaceholder(animated: motion != nil)
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        guard bounds.size != laidOutSize else { return }
        relayoutAtRest()
    }

    private func relayoutAtRest() {
        guard isShown else {
            needsReload = true
            return
        }
        // The control row positions its middle slot continuously as the width
        // changes. Keep that slot anchored when another whole pip fits.
        if sitsInControlRow, laidOutSize.width > 0, laidOutSize.width != bounds.width {
            let oldWidth = laidOutSize.width - 2 * Self.horizontalPadding
            let oldCount = Layout.visiblePipCount(pipCount: pipCount, availableWidth: oldWidth)
            let newCount = Layout.visiblePipCount(pipCount: pipCount, availableWidth: rowWidth)
            startIndex = max(0, startIndex + oldCount / 2 - newCount / 2)
        }
        reanchor()
        applyLayout(nil)
    }

    private var rowWidth: CGFloat { bounds.width - 2 * Self.horizontalPadding }

    /// The placeholder takes a real slot right after the source Space, so
    /// overflow, clipping and peeks use the same grid.
    private var placeholderIndex: Int? {
        guard isCreating else { return nil }
        return index(of: selectedSpaceId).map { $0 + 1 } ?? pips.count
    }

    private var pipCount: Int { pips.count + (isCreating ? 1 : 0) }

    /// Reveal the selection without disturbing a viewport the user has scrolled.
    private func reanchor() {
        guard rowWidth > 0, let selected = index(of: selectedSpaceId) else { return }
        startIndex = startRevealing(placeholderIndex ?? selected)
    }

    private func startRevealing(_ index: Int) -> Int {
        Layout.start(revealing: index, from: startIndex, pipCount: pipCount,
                     rowWidth: rowWidth, sitsInControlRow: sitsInControlRow)
    }

    /// Puts every piece at its place for the current state. With `motion`
    /// the pieces travel there from where they are shown now; without, they
    /// snap and any running travel stops.
    private func applyLayout(_ motion: Motion?) {
        guard rowWidth > 0 else { return }
        laidOutSize = bounds.size
        let height = bounds.height
        let count = pipCount
        let visibleCount = Layout.visiblePipCount(pipCount: count, availableWidth: rowWidth)
        startIndex = min(startIndex, max(0, count - visibleCount))
        var target: Int?
        if let swipe, let targetIndex = index(of: swipe.target) {
            target = startRevealing(targetIndex)
        }
        geometry = Layout.viewport(rowWidth: rowWidth, pipCount: count, start: startIndex, target: target,
                                   progress: swipe?.progress ?? 0, sitsInControlRow: sitsInControlRow)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewport.frame = NSRect(x: Self.horizontalPadding, y: 0, width: geometry.width, height: height)
        trailingButton.frame = NSRect(x: bounds.width - Self.horizontalPadding - Layout.itemWidth, y: 0,
                                      width: Layout.itemWidth, height: height)
        trailingButton.mode = geometry.hasOverflow ? .more : .add
        place(content, x: geometry.contentX, width: max(Layout.pipRowWidth(count), 1), motion: motion)
        reorderView.frame = content.bounds

        let insertion = placeholderIndex
        let viewportBounds = NSRect(x: 0, y: 0, width: geometry.width, height: height)
        for (index, pip) in pips.enumerated() {
            let slotIndex = index + (insertion.map { index >= $0 } == true ? 1 : 0)
            let x = CGFloat(slotIndex) * Layout.step
            place(pip, x: x, width: Layout.itemWidth, motion: motion)
            let shown = NSRect(x: x + geometry.contentX, y: 0, width: Layout.itemWidth, height: height)
                .intersection(viewportBounds)
            pip.accessibilityVisibleRect = shown.isNull || shown.isEmpty
                ? .zero : shown.offsetBy(dx: -(x + geometry.contentX), dy: 0)
        }
        if let insertion {
            placeholder.frame = NSRect(x: CGFloat(insertion) * Layout.step, y: 0,
                                       width: Layout.itemWidth, height: height)
        }
        placeChip(motion: motion)
        fadeMask.frame = viewportBounds.insetBy(dx: 0, dy: -Self.verticalBleed)
        updateFades(motion: motion)

        reorderView.orderedSpaceIds = pips.map(\.spaceId)
        reorderView.visibleRange = sitsInControlRow
            ? 0..<pips.count : geometry.wholePips.clamped(to: 0..<pips.count)
        reorderView.allowsReordering = !isCreating && pips.count > 1
        CATransaction.commit()
        updateTrailingButton(animated: false)
    }

    /// Moves a column of the row to `x`. The view's frame lands at once; an
    /// additive animation carries the travel from where the view is shown.
    private func place(_ view: NSView, x: CGFloat, width: CGFloat, motion: Motion?) {
        let frame = NSRect(x: x, y: 0, width: width, height: bounds.height)
        let shownX = view.frame.minX + (view.layer.map(Self.slideOffset(of:)) ?? 0)
        if view.frame != frame { view.frame = frame }
        guard let layer = view.layer else { return }
        Self.slide(layer, by: shownX - x, motion: motion)
    }

    /// How far a running slide currently shows `layer` from its model.
    private static func slideOffset(of layer: CALayer) -> CGFloat {
        guard layer.animation(forKey: slideKey) != nil, let shown = layer.presentation() else { return 0 }
        return shown.position.x - layer.position.x
    }

    private static func slide(_ layer: CALayer, by distance: CGFloat, motion: Motion?) {
        layer.removeAnimation(forKey: slideKey)
        guard let motion, abs(distance) > 0.01 else { return }
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.isAdditive = true
        slide.fromValue = distance
        slide.toValue = 0
        slide.duration = motion.duration
        slide.timingFunction = motion.timing
        layer.add(slide, forKey: slideKey)
    }

    /// The chip sits behind the selected pip, or between two while a swipe
    /// previews the next Space. It is hidden while a Space is being created:
    /// the dashed placeholder marks the pending Space instead, and while its
    /// pip is dragged, so the drop slot stays empty.
    private func placeChip(motion: Motion?) {
        let selected = index(of: selectedSpaceId)
        let shows = selected != nil && !isCreating && draggingId != selectedSpaceId
        chipLayer.opacity = shows ? 1 : 0
        defer { isChipShown = shows }
        guard let selected else { return }
        var x = CGFloat(selected) * Layout.step
        if let swipe, let source = index(of: swipe.source), let target = index(of: swipe.target) {
            x += CGFloat(target - source) * Layout.step * swipe.progress
        }
        let frame = CGRect(x: x, y: (bounds.height - Layout.itemHeight) / 2,
                           width: Layout.itemWidth, height: Layout.itemHeight)
        let shownX = chipLayer.position.x + Self.slideOffset(of: chipLayer)
        chipLayer.frame = frame
        chipLayer.shadowPath = CGPath(roundedRect: chipLayer.bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
        // A chip that was hidden appears in place.
        Self.slide(chipLayer, by: shownX - frame.midX, motion: isChipShown && shows ? motion : nil)
    }

    /// Fades an edge only while pips run past it.
    private func updateFades(motion: Motion?) {
        let width = geometry.width
        guard width > 0 else { return }
        let leading = min(geometry.leadingFade, width) / width
        let trailing = min(geometry.trailingFade, width) / width
        let opaque = NSColor.black.cgColor
        let clear = NSColor.clear.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(motion == nil)
        if let motion {
            CATransaction.setAnimationDuration(motion.duration)
            CATransaction.setAnimationTimingFunction(motion.timing)
        }
        fadeMask.colors = [leading > 0 ? clear : opaque, opaque, opaque, trailing > 0 ? clear : opaque]
        fadeMask.locations = [0, leading, 1 - trailing, 1].map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            chipLayer.backgroundColor = NSColor(resource: .sidebarTabSelected).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshIcons()
    }

    /// Where the row's pieces rest, in the row's coordinates. Read by tests.
    struct Snapshot {
        var pipFrames: [String: CGRect]
        /// Nil while the chip is hidden.
        var chipFrame: CGRect?
        var isChipSliding: Bool
        var viewportFrame: CGRect
        var showsMoreButton: Bool
        var hasIconPicker: Bool
    }

    var snapshot: Snapshot {
        let origin = CGPoint(x: viewport.frame.minX + content.frame.minX, y: 0)
        return Snapshot(
            pipFrames: Dictionary(pips.map { ($0.spaceId, $0.frame.offsetBy(dx: origin.x, dy: 0)) },
                                  uniquingKeysWith: { first, _ in first }),
            chipFrame: isChipShown ? chipLayer.frame.offsetBy(dx: origin.x, dy: 0) : nil,
            isChipSliding: chipLayer.animation(forKey: Self.slideKey) != nil,
            viewportFrame: viewport.frame,
            showsMoreButton: trailingButton.mode == .more,
            hasIconPicker: iconPopover != nil)
    }

    // MARK: - Switch choreography

    /// Shows a Space created in this turn while the selection stays on
    /// `sourceSpaceId`, and submits it before the switch can block the main
    /// thread. The selection moves when `releaseHeldSelection` is called.
    func holdSelection(on sourceSpaceId: String, until targetSpaceId: String) {
        heldSelection = (sourceSpaceId, targetSpaceId)
        guard isShown else { return }
        reload()
        layoutSubtreeIfNeeded()
        CATransaction.flush()
    }

    /// Lets the selection held for `targetSpaceId` go: over `duration` on the
    /// band's clock, or at once when the switch failed or was forced to
    /// settle. A hold a newer switch has replaced is left alone.
    func releaseHeldSelection(for targetSpaceId: String, duration: TimeInterval? = nil) {
        guard heldSelection?.target == targetSpaceId else { return }
        heldSelection = nil
        guard isShown else {
            needsReload = true
            return
        }
        // The band starts its own motion inside an actions-off transaction.
        selectionChanged(duration.map { Motion.switchSpace($0) }, honoringTransaction: false)
    }

    /// Follows a swipe that previews `targetSpaceId` while `sourceSpaceId`
    /// stays active. The gesture is already on the main thread, so each
    /// update lands directly.
    func setSwipeSelection(source sourceSpaceId: String, target targetSpaceId: String, progress: CGFloat) {
        swipe = (sourceSpaceId, targetSpaceId, progress)
        guard isShown else { return }
        applyLayout(nil)
    }

    func clearSwipeSelection() {
        guard swipe != nil else { return }
        swipe = nil
        guard isShown else { return }
        applyLayout(nil)
    }

    func place(in header: SidebarHeaderView, footer: SidebarSpacesStripFooter,
               position: SidebarSpaceStripPosition) {
        if position == .bottom {
            guard !footer.isActive else { return }
            heldSelection = nil
            header.unmountSpaceSwitch()
            showsPagination = true
            footer.setActive(true)
        } else {
            guard superview !== header else { return }
            footer.setActive(false)
            showsPagination = false
            header.mountSpaceSwitch(self)
        }
    }

    // MARK: - Creation placeholder

    private func updatePlaceholder(animated: Bool) {
        guard let insertion = placeholderIndex else {
            placeholder.isHidden = true
            return
        }
        guard placeholder.isHidden else { return }
        updatePlaceholderIcon(slot.creatingSpaceIconValue)
        placeholder.isHidden = false
        // Let the following pips make room before the outline arrives.
        placeholder.appear(after: animated && insertion < pips.count ? Motion.creationShift.duration : 0,
                           animated: animated)
    }

    private func updatePlaceholderIcon(_ storedValue: String?) {
        guard isShown, isCreating else { return }
        let scale = window?.backingScaleFactor ?? 2
        let key = SpacesStripIcon.Key(iconName: storedValue, isDark: currentAppearance.isDark, scale: scale)
        placeholder.setIcon(SpacesStripIcon.image(for: key), scale: scale)
    }

    // MARK: - Trailing slot

    /// "+" shows only while the pointer is over the row, keeping its slot so
    /// the pips never reflow. "…" and the control row's "+" always show.
    private func updateTrailingButton(animated: Bool) {
        let shows = trailingButton.mode == .more || isRowHovered || sitsInControlRow
        trailingButton.setShown(shows, animated: animated && isOnScreen)
    }

    private func trailingButtonPressed() {
        switch trailingButton.mode {
        case .add:
            let profileId = slot.activeSpaceId.flatMap { id in manager.spaces.first { $0.spaceId == id } }?.profileId
            CreateSpacePanel.requestCreation(initialProfileId: profileId)
        case .more:
            let menu = NSMenu()
            AppController.shared?.populateSpaceSwitcherMenu(menu)
            guard menu.numberOfItems > 0 else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: trailingButton.bounds.maxY), in: trailingButton)
        }
    }

    // MARK: - Hit testing

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let hit = trailingButton.hitTest(local) { return hit }
        if let hit = reorderView.hitTest(content.convert(local, from: self)) { return hit }
        return self
    }

    /// The pip showing at `point`, whole or peeking past the viewport's edge.
    private func pipIndex(at point: NSPoint) -> Int? {
        let inViewport = viewport.convert(point, from: self)
        guard viewport.bounds.contains(inViewport) else { return nil }
        let x = inViewport.x - geometry.contentX
        return pips.firstIndex { $0.frame.minX <= x && x < $0.frame.maxX }
    }

    private func spaceId(at event: NSEvent) -> String? {
        pipIndex(at: convert(event.locationInWindow, from: nil)).map { pips[$0].spaceId }
    }

    /// The part of pip `index` the viewport shows, in screen coordinates.
    private func shownScreenRect(ofPip index: Int) -> NSRect? {
        guard let window else { return nil }
        let rect = viewport.convert(pips[index].frame, from: content).intersection(viewport.bounds)
        guard !rect.isNull, !rect.isEmpty else { return nil }
        return window.convertToScreen(viewport.convert(rect, to: nil))
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        rowHoverChanged(true)
        setHoveredSpace(spaceId(at: event))
    }

    override func mouseMoved(with event: NSEvent) {
        setHoveredSpace(spaceId(at: event))
    }

    override func mouseExited(with event: NSEvent) {
        rowHoverChanged(false)
        setHoveredSpace(nil)
    }

    /// Whole pips press through `reorderView`. What reaches the row is a
    /// peeking pip, or any pip while reordering is off; those switch on
    /// release.
    override func mouseDown(with event: NSEvent) {
        if ContextMenuEvent.isControlClick(event), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        pressedSpaceId = spaceId(at: event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedSpaceId = nil }
        guard let pressed = pressedSpaceId, spaceId(at: event) == pressed else { return }
        activate(pressed)
    }

    /// Vertical scrolling steps an overflowing row; a sideways swipe goes on
    /// to the sidebar's swipe-to-switch handler.
    override func scrollWheel(with event: NSEvent) {
        if wheelTracker.handle(event) { return }
        super.scrollWheel(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let spaceId = spaceId(at: event),
              let task = AgentSpaceManager.shared.tasksBySpaceId[spaceId] else { return super.menu(for: event) }
        let menu = NSMenu()
        let item = NSMenuItem(
            title: NSLocalizedString("sidebar.agentContextMenu.showTranscriptAction", value: "Show Transcript",
                comment: "Agent pip context menu - open the agent console for this task"),
            action: #selector(showAgentTranscript(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = task.taskId
        menu.addItem(item)
        return menu
    }

    @objc private func showAgentTranscript(_ sender: NSMenuItem) {
        guard let taskId = sender.representedObject as? String else { return }
        AgentTranscriptPanelController.shared.show(focusTaskId: taskId)
    }

    private func activate(_ spaceId: String) {
        guard let space = liveSpace(spaceId),
              manager.acceptsStoreAction(from: space.storeIdentifier),
              // The create form keeps the row visible for reference only.
              !slot.isCreatingSpace else { return }
        pendingTooltipWork?.cancel()
        pendingTooltipWork = nil
        tooltipController.dismiss(spaceId: spaceId)
        // Keep the card down across the swap until the pointer leaves.
        slot.suppressHoverCard(spaceId: spaceId)
        slot.activate(spaceId: spaceId, userInitiated: true)
    }

    /// Slides the viewport by whole pips, even past the selection.
    private func stepViewport(by step: Int) {
        guard step != 0, draggingId == nil, isShown, rowWidth > 0 else { return }
        let count = pipCount
        let maxStart = max(0, count - Layout.visiblePipCount(pipCount: count, availableWidth: rowWidth))
        guard maxStart > 0 else { return }
        let next = max(0, min(min(startIndex, maxStart) + step, maxStart))
        guard next != startIndex else { return }
        startIndex = next
        applyLayout(resolved(.wheel))
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            setHoveredSpace(bounds.contains(point) ? pipIndex(at: point).map { pips[$0].spaceId } : nil)
        }
    }

    // MARK: - Hover

    /// The add button's reveal lives on the slot so it survives a switch.
    /// An exit is trusted only from the row on screen, and only once the
    /// pointer has really left: the leaving row also sees one when it is
    /// hidden at the end of a swap. The slot's watchdog covers the rest.
    private func rowHoverChanged(_ hovering: Bool) {
        if hovering {
            if !slot.isStripRowHovered { slot.isStripRowHovered = true }
            return
        }
        if slot.stripRowContainsPointer() == true { return }
        let owner = resolveOwnerController()
        guard owner == nil || owner === slot.visibleController, slot.isStripRowHovered else { return }
        slot.isStripRowHovered = false
    }

    private func setHoveredSpace(_ spaceId: String?) {
        guard hoveredSpaceId != spaceId else { return }
        if let old = hoveredSpaceId { hoverEnded(old) }
        hoveredSpaceId = spaceId
        if let spaceId { hoverBegan(spaceId) }
        updateHoverWash()
    }

    private func updateHoverWash() {
        let selected = selectedSpaceId
        for pip in pips {
            pip.showsHoverWash = pip.spaceId == hoveredSpaceId && pip.spaceId != selected
        }
    }

    /// Moving onto another pip, or back onto the clicked one after the
    /// hand-off window, lifts the click suppression.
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

    /// Only the row on screen may lift the click suppression: the leaving
    /// row also sees an exit when it is hidden after the swap.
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
        guard hoveredSpaceId == spaceId, draggingId == nil, iconPopover?.isShown != true,
              slot.hoverCardSuppressedSpaceId != spaceId,
              let window,
              let space = liveSpace(spaceId),
              let index = index(of: spaceId),
              let screenRect = shownScreenRect(ofPip: index) else { return }
        let provider = themeStateProvider
        let card = SpaceHoverCard(space: space, manager: manager,
                                  theme: provider.currentTheme, appearance: provider.currentAppearance)
        tooltipController.present(spaceId: spaceId, card: AnyView(card), anchorScreenRect: screenRect,
                                  screen: window.screen)
    }

    // MARK: - Icon picker

    /// Answers the menus' "Change Icon…" for the active Space. The request
    /// reaches every Space's row in the window; only the one on screen opens.
    private func presentIconPicker() {
        guard isShown, !showsPagination else { return }
        if let owner = resolveOwnerController(), let visible = slot.visibleController, visible !== owner { return }
        guard let spaceId = slot.activeSpaceId, let space = liveSpace(spaceId) else { return }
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
                  self.isShown, self.slot.activeSpaceId == spaceId,
                  let window = self.window,
                  let index = self.index(of: spaceId) else { return }
            // Wheel scrolling may have moved the active pip out of view.
            self.reanchor()
            self.applyLayout(nil)
            let rect = self.viewport.convert(self.pips[index].frame, from: self.content)
                .intersection(self.viewport.bounds)
            guard !rect.isNull, !rect.isEmpty else { return }
            self.setHoveredSpace(nil)
            HoverShield.cover(window, until: popover)
            popover.show(relativeTo: rect, of: self.viewport, preferredEdge: .maxY)
        }
    }

    // MARK: - Reorder

    private func draggingChanged(to spaceId: String?) {
        guard isShown else {
            needsReload = true
            return
        }
        draggingId = spaceId
        if spaceId != nil {
            setHoveredSpace(nil)
            tooltipController.dismissImmediately()
        } else {
            // A drag that ended elsewhere: the preview goes back to the
            // model, which a committed drop has already updated.
            let ids = manager.spaces.map(\.spaceId)
            if ids != orderedIds {
                orderedIds = ids
                if syncPips(to: displayedSpaces()) { applyLayout(resolved(.reorder)) }
            }
        }
        applyDragDim(animated: spaceId == nil && isOnScreen)
    }

    /// The lifted pip leaves an empty slot in the row, marking where it will
    /// land, while its drag image travels.
    private func applyDragDim(animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? Motion.reorder.duration : 0
            context.timingFunction = Motion.reorder.timing
            for pip in pips {
                pip.animator().alphaValue = pip.spaceId == draggingId ? 0 : 1
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(Motion.reorder.duration)
        CATransaction.setAnimationTimingFunction(Motion.reorder.timing)
        placeChip(motion: nil)
        CATransaction.commit()
    }

    private func dragImage(for spaceId: String) -> NSImage? {
        guard let icon = pips.first(where: { $0.spaceId == spaceId })?.icon else { return nil }
        // The drag frame is a whole slot; center the icon in it unscaled.
        let size = NSSize(width: Layout.itemWidth, height: bounds.height)
        return NSImage(size: size, flipped: false) { rect in
            icon.draw(in: NSRect(x: rect.midX - icon.size.width / 2, y: rect.midY - icon.size.height / 2,
                                 width: icon.size.width, height: icon.size.height))
            return true
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        reorderDragMoved(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        reorderDragMoved(sender)
    }

    /// Opens the gap under the pointer. Only the preview moves; the store is
    /// written once, on drop.
    private func reorderDragMoved(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let dragging = draggingId, !isCreating else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        if let index = pipIndex(at: point), pips[index].spaceId != dragging,
           let from = orderedIds.firstIndex(of: dragging),
           let to = orderedIds.firstIndex(of: pips[index].spaceId) {
            orderedIds.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
            if syncPips(to: displayedSpaces()) { applyLayout(resolved(.reorder)) }
        }
        return .move
    }

    /// Commits the previewed order and flies the drag image into the empty
    /// slot; the pip shows again once the session ends.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let dragging = draggingId else { return false }
        if !slot.isCreatingSpace {
            manager.reorder(spaceIds: orderedIds, expectedStoreIdentifier: storeIdentifier)
        }
        if let pip = pips.first(where: { $0.spaceId == dragging }) {
            let destination = convert(pip.frame, from: content)
            sender.animatesToDestination = true
            sender.enumerateDraggingItems(options: [], for: self, classes: [NSPasteboardItem.self],
                                          searchOptions: [:]) { item, _, _ in
                item.draggingFrame = destination
            }
        }
        return true
    }

    /// Called once the drag image has landed, in its slot after a drop or
    /// back at its start otherwise. A drag that ends without a drop (Esc, a
    /// release off the row) never moved the model, so its preview arrangement
    /// is put back.
    private func reorderDragEnded(spaceId: String, didDrop: Bool) {
        if !didDrop {
            orderedIds = manager.spaces.map(\.spaceId)
            if syncPips(to: displayedSpaces()) { applyLayout(resolved(.reorder)) }
        }
        guard slot.stripReorderDraggingId == spaceId else { return }
        slot.stripReorderDraggingId = nil
    }
}

/// A container the row hit-tests through: the row resolves hover, clicks
/// and drops against its own slot grid.
private final class SpacesStripPassiveView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// One Space's icon in the row. Carries the hover wash, the agent badge and
/// the agent group divider; the row owns its position and its events.
final class SpacesStripPipView: NSView {
    /// The corner badge of an agent Space.
    struct Badge: Equatable {
        let symbol: String
        let color: NSColor

        /// Error and completion come first; otherwise the three live states:
        /// the user holds control, the agent is between steps, or it works.
        init(task: AgentTask) {
            let look: (String, NSColor)
            if case .failed = task.status {
                look = ("exclamationmark.circle.fill", .systemRed)
            } else if task.hasUnseenError {
                look = ("exclamationmark.circle.fill", .systemRed)
            } else if case .completed = task.status {
                look = ("checkmark.circle.fill", .systemGreen)
            } else if task.ownership == .user {
                look = ("hand.raised.fill", .systemOrange)
            } else if case .idle = task.status {
                look = ("circle.fill", .systemGray)
            } else {
                look = ("circle.fill", .systemGreen)
            }
            symbol = look.0
            color = look.1
        }
    }

    private static let cornerRadius: CGFloat = 8
    private static let badgePointSize: CGFloat = 8
    private static let badgeInset: CGFloat = 2

    let spaceId: String
    var onPress: (() -> Void)?
    private(set) var iconKey: SpacesStripIcon.Key?
    private(set) var icon: NSImage?
    /// The part of the pip the row shows, in the pip's coordinates.
    var accessibilityVisibleRect: NSRect = .zero

    private let hoverLayer = CALayer()
    private let iconLayer = CALayer()
    private let badgeLayer = CALayer()
    private let dividerLayer = CALayer()
    private var badge: Badge?
    private var renderedBadge: (badge: Badge, isDark: Bool, scale: CGFloat)?

    var showsHoverWash = false {
        didSet {
            guard oldValue != showsHoverWash else { return }
            setLayer(hoverLayer, shown: showsHoverWash)
        }
    }

    /// The rule between the user Spaces and the agent Spaces, drawn in the
    /// gap before the first agent pip so the slot grid is untouched.
    var showsGroupDivider = false {
        didSet {
            guard oldValue != showsGroupDivider else { return }
            setLayer(dividerLayer, shown: showsGroupDivider)
        }
    }

    init(spaceId: String) {
        self.spaceId = spaceId
        super.init(frame: .zero)
        wantsLayer = true
        hoverLayer.cornerRadius = Self.cornerRadius
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        dividerLayer.cornerRadius = 0.5
        dividerLayer.opacity = 0
        iconLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(hoverLayer)
        layer?.addSublayer(iconLayer)
        layer?.addSublayer(badgeLayer)
        layer?.addSublayer(dividerLayer)
        updateColors()
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { !accessibilityVisibleRect.isEmpty }

    /// A pip clipped by the viewport reports only what shows, so it never
    /// covers the "+" or "…" beside the row for accessibility clients.
    override func accessibilityFrame() -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(accessibilityVisibleRect, to: nil))
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let item = CGRect(x: 0, y: (bounds.height - SpacesStripRowLayout.itemHeight) / 2,
                          width: SpacesStripRowLayout.itemWidth, height: SpacesStripRowLayout.itemHeight)
        hoverLayer.frame = item
        iconLayer.frame = item
        dividerLayer.frame = CGRect(x: -(SpacesStripRowLayout.spacing + 1) / 2, y: bounds.midY - 7,
                                    width: 1, height: 14)
        layoutBadge()
        CATransaction.commit()
    }

    private func layoutBadge() {
        let size = badgeLayer.bounds.size
        badgeLayer.frame = CGRect(
            x: SpacesStripRowLayout.itemWidth - Self.badgeInset - size.width,
            y: (bounds.height - SpacesStripRowLayout.itemHeight) / 2 + Self.badgeInset,
            width: size.width, height: size.height)
    }

    private func setLayer(_ layer: CALayer, shown: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = shown ? 1 : 0
        CATransaction.commit()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverLayer.backgroundColor = NSColor(resource: .sidebarTabHovered).cgColor
            dividerLayer.backgroundColor = NSColor.separatorColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func setIcon(_ image: NSImage?, key: SpacesStripIcon.Key) {
        iconKey = key
        icon = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contentsScale = image?.recommendedLayerContentsScale(key.scale) ?? key.scale
        iconLayer.contents = image?.layerContents(forContentsScale: iconLayer.contentsScale)
        CATransaction.commit()
    }

    func setBadge(_ badge: Badge?) {
        guard self.badge != badge else { return }
        self.badge = badge
        renderedBadge = nil
    }

    /// Draws the badge for the pip's current appearance and backing scale.
    func refreshBadge(scale: CGFloat) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let badge, let rendered = renderedBadge,
           rendered.badge == badge, rendered.isDark == isDark, rendered.scale == scale { return }
        if badge == nil, badgeLayer.contents == nil { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let badge else {
            badgeLayer.contents = nil
            return
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: Self.badgePointSize, weight: .regular)
            .applying(.init(paletteColors: [badge.color]))
        let image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            badgeLayer.contentsScale = scale
            badgeLayer.contents = image?.layerContents(forContentsScale: scale)
        }
        badgeLayer.bounds = CGRect(origin: .zero, size: image?.size ?? .zero)
        layoutBadge()
        renderedBadge = (badge, isDark, scale)
    }
}

/// The dashed stand-in for the Space being created, showing the icon the
/// create form has selected where the new Space will land in the row.
private final class SpacesStripPlaceholderView: NSView {
    private static let entranceKey = "phi.spacesStrip.placeholderEntrance"

    private let outline = CAShapeLayer()
    private let iconLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        outline.fillColor = nil
        outline.lineWidth = 1.5
        outline.lineDashPattern = [3, 3]
        iconLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(outline)
        layer?.addSublayer(iconLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let item = CGRect(x: 0, y: (bounds.height - SpacesStripRowLayout.itemHeight) / 2,
                          width: SpacesStripRowLayout.itemWidth, height: SpacesStripRowLayout.itemHeight)
        outline.frame = item
        // The stroke stays inside the item, like the chip it previews.
        outline.path = CGPath(roundedRect: outline.bounds.insetBy(dx: 0.75, dy: 0.75),
                              cornerWidth: 7.25, cornerHeight: 7.25, transform: nil)
        iconLayer.frame = item
        CATransaction.commit()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.secondaryLabelColor.cgColor
            outline.strokeColor = color.copy(alpha: color.alpha * 0.65)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func setIcon(_ image: NSImage?, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contentsScale = image?.recommendedLayerContentsScale(scale) ?? scale
        iconLayer.contents = image?.layerContents(forContentsScale: iconLayer.contentsScale)
        CATransaction.commit()
    }

    /// The outline settles in from a larger, clear ring once `delay` has
    /// passed; the icon arrives with it.
    func appear(after delay: TimeInterval, animated: Bool) {
        outline.removeAnimation(forKey: Self.entranceKey)
        iconLayer.removeAnimation(forKey: Self.entranceKey)
        guard animated else { return }
        let begin = outline.convertTime(CACurrentMediaTime(), from: nil) + delay
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.4
        scale.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let entrance = CAAnimationGroup()
        entrance.animations = [scale, fade]
        entrance.duration = 0.4
        entrance.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1)
        entrance.beginTime = begin
        entrance.fillMode = .backwards
        outline.add(entrance, forKey: Self.entranceKey)
        guard delay > 0 else { return }
        let hold = CABasicAnimation(keyPath: "opacity")
        hold.fromValue = 0
        hold.toValue = 0
        hold.duration = delay
        iconLayer.add(hold, forKey: Self.entranceKey)
    }
}

/// The row's trailing slot: "+" creates a Space; "…" replaces it once pips
/// overflow and opens the full switcher menu.
private final class SpacesStripTrailingButton: NSView {
    enum Mode {
        case add
        case more
    }

    private static let glyphPointSize: CGFloat = 14

    var onPress: (() -> Void)?
    var mode: Mode = .add {
        didSet {
            guard oldValue != mode else { return }
            configure()
        }
    }

    private let hoverLayer = CALayer()
    private let glyphLayer = CALayer()
    private var isShown = true
    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverLayer.opacity = isHovered ? 1 : 0
            CATransaction.commit()
        }
    }
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        hoverLayer.cornerRadius = 6
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        glyphLayer.contentsGravity = .center
        layer?.addSublayer(hoverLayer)
        layer?.addSublayer(glyphLayer)
        setAccessibilityRole(.button)
        configure()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isShown ? super.hitTest(point) : nil
    }

    override func isAccessibilityElement() -> Bool { isShown }

    override func accessibilityPerformPress() -> Bool {
        guard isShown else { return false }
        onPress?()
        return true
    }

    func setShown(_ shown: Bool, animated: Bool) {
        guard isShown != shown else { return }
        isShown = shown
        if !shown { isHovered = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.15 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = shown ? 1 : 0
        }
    }

    private func configure() {
        let title: String
        switch mode {
        case .add:
            title = NSLocalizedString("sidebar.spacesStrip.addSpaceButtonTooltip", value: "New Space",
                comment: "Tooltip for the add-Space button in the sidebar Spaces strip")
        case .more:
            title = NSLocalizedString("sidebar.spacesOverflowButtonTooltip", value: "More Spaces",
                comment: "Tooltip for the overflow button that opens the full Spaces list")
        }
        toolTip = title
        setAccessibilityLabel(title)
        updateGlyph()
    }

    private func updateGlyph() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let configuration = NSImage.SymbolConfiguration(pointSize: Self.glyphPointSize, weight: .semibold)
            .applying(.init(paletteColors: [.secondaryLabelColor]))
        let image = NSImage(systemSymbolName: mode == .add ? "plus" : "ellipsis", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverLayer.backgroundColor = NSColor(resource: .sidebarTabHovered).cgColor
            glyphLayer.contentsScale = scale
            glyphLayer.contents = image?.layerContents(forContentsScale: scale)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let item = CGRect(x: 0, y: (bounds.height - SpacesStripRowLayout.itemHeight) / 2,
                          width: SpacesStripRowLayout.itemWidth, height: SpacesStripRowLayout.itemHeight)
        hoverLayer.frame = item
        glyphLayer.frame = item
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateGlyph()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateGlyph()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = isShown
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { isPressed = false }
        guard isPressed, isShown, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }
}

/// A Space's icon as the switchers draw it, rendered once per look and
/// shared by every row: each resident Space keeps its own row, and a row
/// shown again needs every icon at once.
enum SpacesStripIcon {
    struct Key: Hashable {
        var iconName: String?
        /// The driving agent's brand asset or SF Symbol, shown in place of
        /// the Space's own icon while an agent task is live.
        var agentAsset: String?
        var agentSymbol: String?
        /// Tint of a symbol icon; nil draws it in the label color.
        var tint: NSColor?
        var canvasSize: CGFloat = SpacesStripRowLayout.itemWidth
        var isDark: Bool
        var scale: CGFloat
    }

    @MainActor private static var cache: [Key: NSImage] = [:]

    @MainActor
    static func image(for key: Key) -> NSImage? {
        if let cached = cache[key] { return cached }
        let renderer = ImageRenderer(content: SpacesStripIconContent(key: key)
            .frame(width: key.canvasSize, height: key.canvasSize)
            .environment(\.colorScheme, key.isDark ? .dark : .light))
        renderer.scale = key.scale
        guard let image = renderer.nsImage else { return nil }
        if cache.count >= 512 { cache.removeAll() }
        cache[key] = image
        return image
    }
}

private struct SpacesStripIconContent: View {
    let key: SpacesStripIcon.Key

    private static let glyphSize: CGFloat = 14
    private static let phiIconSize: CGFloat = 20
    /// Produces an approximately 15pt visible emoji.
    private static let emojiFontSize: CGFloat = 13
    private static let emojiContainerSize: CGFloat = 18

    private var tint: Color { key.tint.map { Color(nsColor: $0) } ?? Color.primary }

    var body: some View {
        if let asset = key.agentAsset {
            // Brand assets carry padding around their ink; widen the frame so
            // the ink matches a symbol glyph.
            let side = Self.glyphSize / AgentDriverBadge.assetInkRatio
            Image(asset).renderingMode(.template).resizable().scaledToFit()
                .frame(width: side, height: side)
                .foregroundStyle(tint)
        } else if let symbol = key.agentSymbol {
            Image(systemName: symbol).resizable().scaledToFit()
                .frame(width: Self.glyphSize, height: Self.glyphSize)
                .foregroundStyle(tint)
        } else if let stored = key.iconName, let selection = IconPickerSelection.fromStorageValue(stored) {
            switch selection {
            case .phiIcon:
                IconPickerSelectionView(selection: selection, size: Self.phiIconSize)
                    .frame(width: Self.phiIconSize, height: Self.phiIconSize)
            case .emoji(_, let text):
                Text(text)
                    .font(.system(size: Self.emojiFontSize))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: Self.emojiContainerSize, height: Self.emojiContainerSize)
            }
        } else {
            SpaceIconView(storedValue: key.iconName, size: Self.glyphSize, symbolWeight: .semibold, tint: tint)
        }
    }
}
