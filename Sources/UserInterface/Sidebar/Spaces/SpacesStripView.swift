// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

/// State machine for the trackpad swipe-to-switch-Space gesture, shared by
/// the sidebar (vertical layouts) and the tab strip bar (traditional
/// layout). The gesture's axis is latched on the first directional delta and
/// holds for the rest of the gesture (including momentum), so a swipe that
/// drifts diagonally doesn't alternate between scrolling and switching.
/// Horizontal-dominant gestures are consumed entirely; callers forward
/// `.passthrough` events to `super.scrollWheel`.
final class SpaceSwipeTracker {
    enum Outcome {
        case passthrough
        case consumed
        case update(distance: CGFloat, velocity: CGFloat, began: Bool)
        case end(distance: CGFloat, velocity: CGFloat, cancelled: Bool)
    }

    private enum Axis { case undecided, horizontal, vertical }
    private var axis: Axis = .undecided
    private var accumulatedX: CGFloat = 0
    private var lastTime: TimeInterval?
    private var velocity: CGFloat = 0
    private var ended = false

    var consumesHorizontalGesture: Bool { axis == .horizontal }

    func reset() {
        axis = .undecided
        accumulatedX = 0
        velocity = 0
        lastTime = nil
        ended = false
    }

    func handle(_ event: NSEvent) -> Outcome {
        handle(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
               phase: event.phase, momentum: event.momentumPhase, timestamp: event.timestamp)
    }

    /// Kept independent of NSEvent construction so phase sequences can be tested.
    func handle(deltaX: CGFloat, deltaY: CGFloat, phase: NSEvent.Phase,
                momentum: NSEvent.Phase, timestamp: TimeInterval) -> Outcome {
        guard phase != [] || momentum != [] else { return .passthrough }
        if phase.contains(.began) || phase.contains(.mayBegin) {
            reset()
            lastTime = timestamp
        }
        // Momentum belongs to the completed gesture. It never starts or
        // commits another Space switch after the fingers have lifted.
        if (momentum != [] && !phase.contains(.ended) && !phase.contains(.cancelled)) || ended {
            return axis == .horizontal ? .consumed : .passthrough
        }
        accumulatedX += deltaX
        let wasUndecided = axis == .undecided
        if wasUndecided {
            // Match the child scroll views' axis latch: delaying this choice
            // could turn their vertical scroll into a Space swipe mid-gesture.
            if abs(deltaX) > abs(deltaY) { axis = .horizontal }
            else if abs(deltaY) > abs(deltaX) { axis = .vertical }
        }
        if deltaX != 0 {
            if let lastTime, timestamp > lastTime {
                velocity = deltaX / CGFloat(max(1.0 / 240, timestamp - lastTime))
            }
            lastTime = timestamp
        }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            ended = true
            guard axis == .horizontal else { return .passthrough }
            if timestamp - (lastTime ?? timestamp) > 0.1 { velocity = 0 }
            return .end(distance: accumulatedX, velocity: velocity,
                        cancelled: phase.contains(.cancelled))
        }
        guard axis == .horizontal else { return .passthrough }
        return .update(distance: accumulatedX, velocity: velocity, began: wasUndecided)
    }

    static func shouldComplete(distance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0 else { return false }
        // A deliberate reversal before release cancels even a long drag.
        if distance * velocity < 0, abs(velocity) > 250 { return false }
        return abs(distance) / width >= 0.35
            || (abs(distance) >= 12 && distance * velocity > 0 && abs(velocity) >= 650)
    }

    static func settlingDuration(progress: CGFloat, completes: Bool,
                                 velocity: CGFloat, width: CGFloat) -> TimeInterval {
        let remaining = completes ? 1 - progress : progress
        return min(0.24, max(0.08, Double(remaining * width / max(abs(velocity), 900))))
    }
}

/// Turns wheel scrolling over the sidebar Spaces strip into whole-pip viewport
/// steps, so an overflowing row can be scrolled directly instead of only
/// sliding when the active Space changes. `SpacesStripRowView` feeds every
/// wheel event through `handle(_:)`; consumed events emit steps on `pipSteps`,
/// which the row applies to its viewport.
///
/// Axis handling mirrors `SpaceSwipeTracker`: a trackpad gesture latches its
/// axis on the first non-zero delta and holds it through momentum, and
/// horizontal gestures are NOT consumed here — they bubble up the responder
/// chain to the sidebar's swipe-to-switch-Space handler.
final class SpacesStripWheelTracker {
    /// Emits viewport steps: positive slides toward the end of the row.
    let pipSteps = PassthroughSubject<Int, Never>()

    private enum Axis { case undecided, horizontal, vertical }
    private var axis: Axis = .undecided
    private var accumulated: CGFloat = 0
    /// Scroll travel per pip for precise deltas — one strip item plus its gap,
    /// so the row tracks the gesture roughly 1:1.
    private static let stepDistance = SpacesStripRowLayout.step

    /// Routes one wheel event. Returns true when the event was consumed (the
    /// caller must not forward it to super), false when it should continue up
    /// the responder chain.
    func handle(_ event: NSEvent) -> Bool {
        // Legacy wheel events (a physical mouse wheel — no gesture phases).
        // The row is horizontal, so a tilt wheel's sideways notches mean the
        // same thing as vertical ones: scroll toward the row's end.
        guard event.phase != [] || event.momentumPhase != [] else {
            let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
                ? event.scrollingDeltaY : event.scrollingDeltaX
            guard delta != 0 else { return false }
            if event.hasPreciseScrollingDeltas {
                // Continuous phase-less scrolling (Magic Mouse style):
                // accumulate real travel like a trackpad gesture.
                accumulate(delta)
            } else {
                // A classic wheel notch is a discrete event whose delta unit
                // varies by device/acceleration — step exactly one pip per
                // notch, in the direction a vertical list would scroll.
                pipSteps.send(delta < 0 ? 1 : -1)
            }
            return true
        }

        // Trackpad gesture: latch the axis once and hold it through momentum
        // (see SpaceSwipeTracker); only vertical gestures scroll the row.
        if event.phase == .mayBegin || event.phase == .began {
            axis = .undecided
            accumulated = 0
        }
        if axis == .undecided {
            let dx = abs(event.scrollingDeltaX)
            let dy = abs(event.scrollingDeltaY)
            if dx > dy {
                axis = .horizontal
            } else if dy > dx {
                axis = .vertical
            }
        }
        guard axis == .vertical else { return false }
        accumulate(event.scrollingDeltaY)
        return true
    }

    /// Adds precise scroll travel and emits one viewport step per
    /// `stepDistance` points, keeping the sub-step remainder. Positive travel
    /// (scroll up / left) reveals earlier pips, so steps are sent negated.
    private func accumulate(_ delta: CGFloat) {
        accumulated += delta
        let steps = Int((accumulated / Self.stepDistance).rounded(.towardZero))
        guard steps != 0 else { return }
        accumulated -= CGFloat(steps) * Self.stepDistance
        pipSteps.send(-steps)
    }
}

/// Reorders Space rows live while a row drag hovers over siblings and commits
/// the arrangement on drop. Movement happens in the view's local `orderedIds`
/// (not the persisted list), so SwiftData is written once — when the drop lands
/// — rather than on every row crossing. Used by the Spaces settings pane; the
/// sidebar strip takes its drops in AppKit (`SpacesStripRowView`).
struct SpaceRowDropDelegate: DropDelegate {
    let targetSpaceId: String
    @Binding var draggingSpaceId: String?
    @Binding var orderedIds: [String]
    let commit: ([String]) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging = draggingSpaceId,
              dragging != targetSpaceId,
              let from = orderedIds.firstIndex(of: dragging),
              let to = orderedIds.firstIndex(of: targetSpaceId) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            orderedIds.move(
                fromOffsets: IndexSet(integer: from),
                toOffset: to > from ? to + 1 : to
            )
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    /// How long to keep the lifted row hidden after a drop, covering the beat
    /// during which the system fades out its floating drag image. Revealing the
    /// row before the snapshot is gone shows the item twice -- the settling
    /// snapshot and the row reappearing beneath it. Tuned by eye: a touch long
    /// is harmless (the open slot just waits a moment longer), too short lets the
    /// double flash back.
    static let dragImageSettle: TimeInterval = 0.2

    func performDrop(info: DropInfo) -> Bool {
        // Persist the new order now. The model republish re-syncs each view's
        // orderedIds to the identical committed order (a no-op) and is gated by
        // its `draggingSpaceId == nil` onChange guard -- which still holds here
        // because the reveal below is deferred, so the in-flight order is kept.
        let dropped = draggingSpaceId
        commit(orderedIds)
        // Defer un-hiding the lifted row until the system's floating drag image
        // has faded. The `.opacity` modifier reveals the row the instant
        // `draggingSpaceId` clears; doing that immediately (as before) dropped
        // the row back into its slot while the snapshot was still settling onto
        // the same spot, so the item briefly appeared twice. Holding it hidden
        // lets the snapshot fade into the open slot first, then the row eases in
        // where it landed, with the same 0.15s curve dropEntered opened the gap
        // with (0 -> 1 in the settings list, 0.5 -> 1 in the strip/picker).
        // Guard on the captured id so a fresh drag begun within the delay keeps
        // its own hidden-source state instead of being cleared from under it.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dragImageSettle) {
            guard draggingSpaceId == dropped else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                draggingSpaceId = nil
            }
        }
        return true
    }
}

/// Catch-all reset for a Space drag that ends off every row. The per-row
/// `SpaceRowDropDelegate`s own reordering and take precedence within their
/// bounds; this fallback, attached to the enclosing container, catches a drop
/// that lands on the surrounding chrome (the list's padding). Without
/// it `draggingSpaceId` would never reset there, leaving the lifted row dimmed
/// and freezing the local `orderedIds` re-sync until the next drag. It does no
/// reordering of its own — it just clears the drag and commits the order the row
/// delegates already arranged. (A hard Esc-cancel or a drop fully outside the
/// container still self-heals on the next drag's `onDrag`, which has no SwiftUI
/// cancel hook.) Used by the Spaces settings list.
struct SpaceListResetDropDelegate: DropDelegate {
    @Binding var draggingSpaceId: String?
    @Binding var orderedIds: [String]
    let commit: ([String]) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        // Match SpaceRowDropDelegate: commit now, then hold the lifted row
        // hidden until the system's floating drag image has faded so a drop that
        // lands off every row -- the dragged row's own open slot, the area below
        // the last row, or surrounding chrome -- doesn't flash the row beside the
        // settling snapshot. Guarded on the captured id for the same reason.
        let dropped = draggingSpaceId
        commit(orderedIds)
        DispatchQueue.main.asyncAfter(deadline: .now() + SpaceRowDropDelegate.dragImageSettle) {
            guard draggingSpaceId == dropped else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                draggingSpaceId = nil
            }
        }
        return true
    }
}

/// Both strips preview the full order, including agent Spaces hosted by
/// other windows. Only the presented Spaces get a slot in this window.
struct SpacesStripOrder {
    private(set) var ids: [String]

    init(_ spaces: [Space] = []) {
        ids = spaces.map(\.spaceId)
    }

    func displaying(_ presented: [Space]) -> [Space] {
        guard !ids.isEmpty else { return presented }
        let byId = Dictionary(presented.map { ($0.spaceId, $0) }, uniquingKeysWith: { first, _ in first })
        var result = ids.compactMap { byId[$0] }
        let known = Set(ids)
        result.append(contentsOf: presented.filter { !known.contains($0.spaceId) })
        return result
    }

    mutating func move(_ spaceId: String, over target: String) -> Bool {
        guard spaceId != target, let from = ids.firstIndex(of: spaceId),
              let to = ids.firstIndex(of: target) else { return false }
        ids.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        return true
    }
}

/// Shared click and drag source for the header grid and footer viewport.
/// The header switches on press. The footer switches on release, so dragging
/// an inactive Space there keeps the current Space selected.
final class SpacesStripReorderView: NSView {
    // A cancelled drag must not drop an internal Space ID into a text field.
    static let pasteboardType = NSPasteboard.PasteboardType("com.phibrowser.spaceReorder")

    weak var slot: SpaceWindowSlot?
    var orderedSpaceIds: [String] = [] {
        didSet {
            if oldValue != orderedSpaceIds { pressedIndex = nil }
        }
    }
    var bottomLayout: (pagination: SidebarSpacePagination, scrollOffset: CGFloat)?
    var visibleRange: Range<Int> = 0..<0
    var allowsReordering = false
    var onActivate: (String) -> Void = { _ in }
    var onDragBegan: (String) -> Void = { _ in }
    var onDragEnded: (String, Bool) -> Void = { _, _ in }
    var dragIcon: (String) -> NSImage? = { _ in nil }
    /// Whether the row's viewport shows the point at `x` on the pip grid.
    var isSlotVisible: (CGFloat) -> Bool = { _ in true }

    private var mouseDownPoint: CGPoint?
    private var pressedIndex: Int?
    private var hasCrossedHysteresis = false
    private var activatedOnMouseDown = false
    private var draggedSpaceId: String?
    private let dragThreshold: CGFloat = 4
    /// Follows a press that switched Spaces until it ends. The switch hides
    /// this view (its Space's strip) once it lands, and AppKit stops routing
    /// the press's drags to a hidden view — so the drags are watched at the
    /// event level instead, and the drag they turn into is sourced by the
    /// strip on screen.
    private var pressContinuationMonitor: Any?

    // MARK: - Slot geometry

    /// The header surface moves with its grid while the footer surface stays
    /// fixed and resolves hits against the scrolled Space centers.
    private static let slotStride = SpacesStripRowLayout.step

    private func slotIndex(atX x: CGFloat) -> Int? {
        if let bottomLayout {
            return bottomLayout.pagination.index(at: x, scrollOffset: bottomLayout.scrollOffset)
        }
        guard x >= 0 else { return nil }
        let index = Int(x / Self.slotStride)
        guard index < orderedSpaceIds.count,
              x - CGFloat(index) * Self.slotStride <= SpacesStripRowLayout.itemWidth else {
            return nil
        }
        return index
    }

    func slotRect(at index: Int) -> NSRect {
        if let bottomLayout {
            return bottomLayout.pagination.frame(at: index, scrollOffset: bottomLayout.scrollOffset, height: bounds.height)
        }
        return NSRect(x: CGFloat(index) * Self.slotStride, y: 0,
                      width: SpacesStripRowLayout.itemWidth, height: bounds.height)
    }

    private func claimableIndex(atX x: CGFloat) -> Int? {
        guard allowsReordering, slot?.isCreatingSpace != true,
              let index = slotIndex(atX: x), visibleRange.contains(index) else {
            return nil
        }
        return index
    }

    // MARK: - Click-vs-drag ownership

    /// The main window sets `isMovableByWindowBackground`, and AppKit asks the
    /// view it hit-tests whether a drag there moves the window. Over a claimed
    /// pip that view is this one (TabItemView precedent for the pairing).
    override var mouseDownCanMoveWindow: Bool { false }

    // A footer drag keeps the current Space, so there is no switch to restore page focus.
    override var acceptsFirstResponder: Bool { bottomLayout == nil }

    /// Claim left-mouse over reorderable pips only. Hover, context clicks,
    /// the peeking pips, the "+" and "…"
    /// affordances and the read-only create-form strip are all left to the
    /// row. `visibleRange` excludes clipped slots only for a window that
    /// slides by whole pips; the control row slides continuously, so the
    /// viewport is checked too.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !ContextMenuEvent.isControlClick(NSApp.currentEvent),
              super.hitTest(point) != nil else { return nil }
        let x = convert(point, from: superview).x
        guard isSlotVisible(x) else { return nil }
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return claimableIndex(atX: x) == nil ? nil : self
        default:
            return nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        mouseDownPoint = local
        pressedIndex = claimableIndex(atX: local.x)
        hasCrossedHysteresis = false
        // A plain header press switches at once. The press-to-
        // release of a click is 60–100 ms, which would all be dead time
        // before the switch's first frame. Same rule as tab rows
        // (`HoverableView.shouldClickOnMouseDown`): single click, no
        // modifiers; a drag past the hysteresis still reorders.
        activatedOnMouseDown = false
        if bottomLayout == nil, event.clickCount == 1,
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           let index = pressedIndex, orderedSpaceIds.indices.contains(index) {
            activatedOnMouseDown = true
            AppLogDebug("[SpacesStrip] pip pressed; activating \(Int((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000))ms after the event")
            let spaceId = orderedSpaceIds[index]
            followPress(spaceId: spaceId, index: index, from: event.locationInWindow, in: event.window)
            onActivate(spaceId)
        }
    }

    /// Watches the rest of a switching press at the event level (see
    /// `pressContinuationMonitor`): past the hysteresis it becomes a reorder
    /// drag of `spaceId`, sourced by the strip on screen; a release ends it.
    private func followPress(spaceId: String, index: Int, from start: CGPoint, in window: NSWindow?) {
        endPressContinuation()
        let grab = grabOffset(at: convert(start, from: nil), in: index)
        pressContinuationMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            guard event.window === window else { return event }
            switch event.type {
            case .leftMouseUp:
                self.endPressContinuation()
            case .leftMouseDragged:
                guard !self.hasCrossedHysteresis else { return event }
                let current = event.locationInWindow
                guard abs(current.x - start.x) > self.dragThreshold
                        || abs(current.y - start.y) > self.dragThreshold else { return event }
                self.hasCrossedHysteresis = true
                self.endPressContinuation()
                let source = self.slot?.presentedSpacesStripReorderView() ?? self
                AppLogDebug("[SpacesStrip] press became a reorder drag of \(spaceId); source on screen=\(source !== self)")
                source.beginReorderDrag(spaceId: spaceId, at: index, grabbedAt: grab, with: event)
            default:
                break
            }
            return event
        }
    }

    private func endPressContinuation() {
        if let monitor = pressContinuationMonitor {
            NSEvent.removeMonitor(monitor)
            pressContinuationMonitor = nil
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !hasCrossedHysteresis else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard abs(current.x - start.x) > dragThreshold
                || abs(current.y - start.y) > dragThreshold else { return }
        // Crossing hysteresis consumes the gesture whether or not a session
        // starts (DraggableExtensionButton rule): an abandoned reorder attempt
        // must not fall back to a click and switch Spaces.
        hasCrossedHysteresis = true
        guard let index = pressedIndex, orderedSpaceIds.indices.contains(index) else { return }
        // A press that switched Spaces is still tracked by this view — the
        // strip of the Space just left, hidden once the switch landed. The
        // drag it turns into is sourced by the strip now on screen, whose
        // view can open a dragging session and whose row takes the drop.
        // That strip may be scrolled differently, so the drag image is placed
        // by where the pip was grabbed, not by its slot.
        let source = (activatedOnMouseDown ? slot?.presentedSpacesStripReorderView() : nil) ?? self
        source.beginReorderDrag(spaceId: orderedSpaceIds[index], at: index, grabbedAt: grabOffset(at: start, in: index), with: event)
    }

    /// Where a press at `point` landed within pip `index`.
    private func grabOffset(at point: CGPoint, in index: Int) -> CGPoint {
        let slot = slotRect(at: index)
        return CGPoint(x: point.x - slot.minX, y: point.y - slot.minY)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !hasCrossedHysteresis, !activatedOnMouseDown,
           let index = pressedIndex, bounds.contains(point), slotIndex(atX: point.x) == index {
            onActivate(orderedSpaceIds[index])
        }
        mouseDownPoint = nil
        pressedIndex = nil
        hasCrossedHysteresis = false
        activatedOnMouseDown = false
        endPressContinuation()
    }

    // MARK: - Dragging session

    static func animateDrop(_ sender: NSDraggingInfo, into destination: NSRect, in view: NSView) {
        sender.animatesToDestination = true
        sender.enumerateDraggingItems(options: [], for: view, classes: [NSPasteboardItem.self],
                                      searchOptions: [:]) { item, _, _ in
            item.draggingFrame = destination
        }
    }

    fileprivate func beginReorderDrag(spaceId: String, at index: Int, grabbedAt grab: CGPoint, with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(spaceId, forType: Self.pasteboardType)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        let pointer = convert(event.locationInWindow, from: nil)
        var frame = slotRect(at: index)
        frame.origin = CGPoint(x: pointer.x - grab.x, y: pointer.y - grab.y)
        // Center the icon at its natural size even in a narrow dot slot.
        let image = dragIcon(spaceId).map { icon in
            NSImage(size: frame.size, flipped: false) { rect in
                icon.draw(in: NSRect(x: rect.midX - icon.size.width / 2, y: rect.midY - icon.size.height / 2,
                                     width: icon.size.width, height: icon.size.height))
                return true
            }
        }
        draggingItem.setDraggingFrame(frame, contents: image)
        draggedSpaceId = spaceId
        // Publish the dragged id before the session opens: the row's first
        // `draggingEntered` can land immediately, and it reads that id to
        // decide which gap to open.
        onDragBegan(spaceId)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }
}

extension SpacesStripReorderView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // The payload is a Space id understood only by this app's own strips.
        context == .withinApplication ? .move : []
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        guard let spaceId = draggedSpaceId else { return }
        draggedSpaceId = nil
        onDragEnded(spaceId, operation.contains(.move))
    }
}

struct SpaceIconView: View {
    let storedValue: String?
    /// Base SF Symbol glyph size. Emoji render 2pt smaller for optical balance;
    /// Phi icons fill the item frame, which grows from this value using the same
    /// 20:16 canvas-to-glyph ratio as IconPicker.
    let size: CGFloat
    let symbolWeight: Font.Weight
    let tint: Color

    private static let phiIconCanvasScale: CGFloat = 1.25

    private var storedIconValue: String {
        guard let storedValue, !storedValue.isEmpty else { return "rectangle.stack" }
        return storedValue
    }

    var body: some View {
        Group {
            if let selection = IconPickerSelection.fromStorageValue(storedIconValue) {
                switch selection {
                case .phiIcon:
                    IconPickerSelectionView(selection: selection, size: contentFrameSize)
                case .emoji(_, let text):
                    Text(text)
                        .font(.system(size: size - 2))
                        .lineLimit(1)
                        .fixedSize()
                }
            } else if let symbol = systemSymbolName(for: storedIconValue) {
                Image(systemName: symbol)
                    .font(.system(size: size, weight: symbolWeight))
                    .foregroundStyle(tint)
            } else {
                Image(systemName: "rectangle.stack")
                    .font(.system(size: size, weight: symbolWeight))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: contentFrameSize, height: contentFrameSize)
    }

    private var phiIconCanvasSize: CGFloat {
        size * Self.phiIconCanvasScale
    }

    private var contentFrameSize: CGFloat {
        max(phiIconCanvasSize, size + 4)
    }

    /// A menu-ready icon for a Space's stored icon value, for use as an
    /// `NSMenuItem.image`. SF Symbols — including the empty-icon and legacy
    /// fallback — stay template images that invert with menu selection; phi-icons
    /// and emoji, which `NSImage(systemSymbolName:)` can't resolve, are rasterized
    /// from this view so they show in menus too. Call on the main thread (menu
    /// builds are synchronous on it); `ImageRenderer` is main-actor-bound.
    @MainActor
    static func menuImage(for storedValue: String, size: CGFloat = 16) -> NSImage? {
        let stored = storedValue.isEmpty ? "rectangle.stack" : storedValue
        if let symbolImage = NSImage(systemSymbolName: stored, accessibilityDescription: nil) {
            return symbolImage
        }
        return rasterizedImage(
            for: stored,
            canvasSize: size + 4,
            scale: NSScreen.main?.backingScaleFactor ?? 2
        )
    }

    @MainActor
    static func rasterizedImage(
        for storedValue: String,
        canvasSize: CGFloat,
        scale: CGFloat,
        isDark: Bool = appAppearance.isDark,
        tint: Color = Color(nsColor: .labelColor)
    ) -> NSImage? {
        let stored = storedValue.isEmpty ? "rectangle.stack" : storedValue
        // Match the menu's appearance so phi-icons pick their light/dark asset
        // variant — ImageRenderer defaults to light, which leaves dark-mode menus
        // showing the dark-ink variant on a dark background. Unlike the import
        // label (always dark) this follows the current system appearance.
        let icon = SpaceIconView(
            storedValue: stored,
            size: max(canvasSize - 4, 1),
            symbolWeight: .semibold,
            tint: tint
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
        .frame(width: canvasSize, height: canvasSize)
        let renderer = ImageRenderer(content: icon)
        renderer.scale = scale
        return renderer.nsImage
    }
}

/// Space.iconName may be either an IconPicker storage value or the legacy
/// SF Symbol id (e.g. "rectangle.stack"). Legacy symbols are resolved at view
/// time so old rows keep rendering without a data migration.
/// `stored` when it names a real SF Symbol, else nil so the caller draws the
/// placeholder — an unknown name (e.g. a stray value written by agent
/// tooling or a newer synced catalog) would otherwise render blank.
private func systemSymbolName(for stored: String) -> String? {
    guard !stored.isEmpty,
          NSImage(systemSymbolName: stored, accessibilityDescription: nil) != nil else { return nil }
    return stored
}

/// A pip's hover card, on one row: the Space name in a theme-tinted label, the
/// bound profile (icon + name), and the switch shortcut as keycaps.
/// Every label and keycap takes the window's theme color (`accent`).
///
/// Labels size to their text and truncate only past a per-label maximum, so the
/// card never wraps and never grows without bound. The profile label is omitted
/// when the caller passes `profileName == nil` (the user has a single profile).
///
/// Self-contained (plain data in) so it can be hosted in a standalone panel by
/// `SpaceHoverTooltipController` instead of a transient `.popover` — the popover
/// swallowed the next click (its own dismissal), so the pip's switch never ran.
extension SpaceHoverCard {
    init(space: Space, manager: SpaceManager, theme: Theme, appearance: Appearance) {
        let profileManager = ProfileManager.shared
        self.init(
            spaceName: space.name,
            profileName: Self.showsProfile(for: space, profileManager: profileManager)
                // Falls back to the raw profileId until ProfileManager refreshes.
                ? profileManager.profile(for: space.profileId)?.displayName ?? space.profileId
                : nil,
            shortcutTokens: Self.shortcut(for: space, manager: manager)?.keycapTokens ?? [],
            // The dark theme color is too dim on the card's black chrome, so dark
            // mode takes the theme's brighter hover variant instead.
            accent: (appearance.isDark ? ThemedColor.themeColorOnHover : ThemedColor.themeColor)
                .swiftUIColor(theme: theme, appearance: appearance),
            isDark: appearance.isDark
        )
    }

    /// The card names the profile only when it tells the user something: with
    /// a single user-assignable profile every Space is bound to it. A Space on
    /// any other profile (e.g. the agent fallback) still shows it, as does the
    /// card while the profile list has not been enumerated yet.
    private static func showsProfile(for space: Space, profileManager: ProfileManager) -> Bool {
        let profiles = profileManager.userAssignableProfiles
        return !(profiles.count == 1 && profiles[0].profileId == space.profileId)
    }

    /// The effective (remap-aware) switch shortcut, resolved from the Space's
    /// position in the manager's order — mirroring how the Spaces menu binds
    /// ⌃1…⌃9. Nil past the ninth Space or if the binding was cleared.
    private static func shortcut(for space: Space, manager: SpaceManager) -> ShortcutsKey? {
        guard let index = manager.spaces.firstIndex(where: { $0.spaceId == space.spaceId }),
              let command = CommandWrapper.spaceSelectionCommand(at: index) else { return nil }
        return Shortcuts.key(for: command)
    }
}

struct SpaceHoverCard: View {
    let spaceName: String
    /// Nil hides the profile label.
    let profileName: String?
    /// Per-keycap tokens (modifiers then key), or empty for Spaces without a
    /// ⌃-number binding.
    let shortcutTokens: [String]
    /// The window theme's accent, resolved for the window's appearance.
    let accent: Color
    /// The source window's appearance; drives the card's chrome (dark or light).
    let isDark: Bool

    /// Tint behind the Space label and keycaps. Doubled on the dark chrome,
    /// where 14% of the accent all but disappears and the Space label stops
    /// reading as distinct from the profile label.
    private var fillOpacity: Double { isDark ? 0.28 : 0.14 }

    private static let labelFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let labelHorizontalPadding: CGFloat = 6
    private static let labelHeight: CGFloat = 20
    private static let profileGlyphSize: CGFloat = 16
    private static let profileGlyphSpacing: CGFloat = 4
    /// Outer widths (padding included) past which a label truncates.
    private static let spaceLabelMaxWidth: CGFloat = 220
    private static let profileLabelMaxWidth: CGFloat = 120

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                labelText(spaceName, maxWidth: Self.spaceLabelMaxWidth - 2 * Self.labelHorizontalPadding)
                    .padding(.horizontal, Self.labelHorizontalPadding)
                    .frame(height: Self.labelHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(accent.opacity(fillOpacity))
                    )

                if let profileName {
                    HStack(spacing: Self.profileGlyphSpacing) {
                        Image(.settingProfileIcon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: Self.profileGlyphSize, height: Self.profileGlyphSize)
                            // The glyph occupies only 18 × 15 points of the 32-point asset.
                            .scaleEffect(1.5)
                            // Lines the glyph's center up with the label's cap height.
                            .offset(y: 1)
                            .accessibilityHidden(true)
                        labelText(
                            profileName,
                            maxWidth: Self.profileLabelMaxWidth - 2 * Self.labelHorizontalPadding
                                - Self.profileGlyphSize - Self.profileGlyphSpacing
                        )
                    }
                    .padding(.horizontal, Self.labelHorizontalPadding)
                    .frame(height: Self.labelHeight)
                }
            }

            if !shortcutTokens.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(shortcutTokens.enumerated()), id: \.offset) { _, token in
                        keycap(token)
                    }
                }
            }
        }
        .foregroundStyle(accent)
        .fixedSize()
        .padding(4)
        // The panel hosting this card is borderless and clear, so the card draws
        // its own popover-like chrome (the popover used to provide it).
        .background((isDark ? Color.black : Color.white).opacity(0.9),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
        )
        // The panel is its own window, so it does not inherit the source
        // window's appearance; pin the scheme to it explicitly.
        .environment(\.colorScheme, isDark ? .dark : .light)
    }

    /// A single-line label exactly as wide as its text, capped at `maxWidth`
    /// with a trailing ellipsis. The width is measured up front because the card
    /// is laid out at its ideal size (`fixedSize`), where a flexible
    /// `.frame(maxWidth:)` would not make the text truncate.
    private func labelText(_ text: String, maxWidth: CGFloat) -> some View {
        // +1 absorbs sub-point rounding differences between AppKit measurement
        // and SwiftUI layout, which would otherwise ellipsize a fitting name.
        let measured = ceil((text as NSString).size(withAttributes: [.font: Self.labelFont]).width) + 1
        return Text(text)
            .font(Font(Self.labelFont))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: min(measured, maxWidth), alignment: .leading)
    }

    /// A themed keycap badge that also accommodates remapped multi-character keys.
    /// Same shape as `CommandShortcutTooltipContent`'s keycap, with a heavier
    /// stroke and glyph for the Space card.
    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .padding(.horizontal, 4)
            .frame(minWidth: 20, minHeight: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(accent.opacity(fillOpacity))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(accent.opacity(0.7), lineWidth: 1.5)
            }
    }
}

/// Hosts a pip's hover card in a click-through floating `NSPanel`
/// (`ignoresMouseEvents`) placed at the lower right of the cursor where the
/// card first appears; it does not follow the cursor afterwards. Because it is a separate,
/// non-interactive window there is no transient-popover dismiss monitor to
/// consume the next click, so a click on the pip falls straight through to its
/// Button and switches the Space. Mirrors TabStrip's drag-image panel.
final class SpaceHoverTooltipController: ObservableObject {
    private static let shadowInset = TooltipCardShadow.inset
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    /// The spaceId currently shown, so a stale pip's `dismiss` can't tear down a
    /// card another pip just presented (update order between pips isn't defined).
    private var ownerId: String?

    /// When the card last went down, feeding `isWarm`'s grace window.
    private var lastHiddenAt: Date?
    private static let warmGrace: TimeInterval = 0.3

    /// True while a card is on screen, plus a short grace after it goes down.
    /// The strip skips `hoverCardDelay` while warm, so walking the cursor
    /// pip → pip re-presents each card instantly. The grace covers the hand-off
    /// gap between pips, where render ordering or the pointer watchdog may drop
    /// the old card before the next pip's hover-enter arrives.
    var isWarm: Bool {
        if ownerId != nil { return true }
        guard let lastHiddenAt else { return false }
        return Date().timeIntervalSince(lastHiddenAt) < Self.warmGrace
    }

    /// The owner pip's screen frame, expanded a hair so sub-pixel cursor jitter
    /// at the pip's edge doesn't read as "left". The pointer watchdog tears the
    /// card down once the real cursor leaves this rect.
    private var ownerAnchorRect: CGRect = .zero

    /// The cursor position captured when the current owner's card was first
    /// presented. Same-owner re-presents (any `manager` republish) reuse it, so
    /// the card stays put while the cursor moves within the pip.
    private var presentationCursor: CGPoint = .zero

    /// Polls the real cursor position (`NSEvent.mouseLocation`) while a card is
    /// up. SwiftUI's `.onHover` silently drops its exit callback when the pointer
    /// leaves the pip fast, crosses onto another window or app, or the strip
    /// relayouts under the cursor — pinning `hoveredSpaceId` and stranding the
    /// card on screen with no way to dismiss it. This watchdog is the
    /// authoritative "pointer left the pip" signal that `.onHover` is not.
    private var pointerWatchdog: Timer?

    /// Absolute safety cap: a card that somehow outlives both `.onHover` and the
    /// pointer watchdog still tears itself down after `autoCloseAfter`. Armed
    /// once per fresh presentation (not reset by same-owner re-renders), so a
    /// stranded card can never linger on screen indefinitely.
    private var autoCloseTimer: Timer?
    private static let autoCloseAfter: TimeInterval = 10

    /// Invoked with the stranded owner id when the watchdog tears a card down
    /// or `present` rejects a pip the cursor is not over, so the strip can
    /// clear its `hoveredSpaceId` — otherwise the next SwiftUI pass (any
    /// `manager` republish re-renders every pip) would immediately re-present
    /// the card the cursor already left.
    var onPointerLeftOwner: ((String) -> Void)?

    /// Pending deferred `orderOut`. Losing an owner hides the panel only after
    /// `hideLinger`, and a `present` in the meantime cancels it — so walking
    /// the cursor pip → pip reads as ONE card sliding along and swapping its
    /// content, never a hide/show blink (whichever order the old pip's dismiss
    /// and the new pip's present land in, and even when the watchdog fires
    /// mid-gap). Must stay below `warmGrace`, so a lingering panel always
    /// belongs to a warm hand-off.
    private var hideWork: DispatchWorkItem?
    private static let hideLinger: TimeInterval = 0.15

    deinit {
        pointerWatchdog?.invalidate()
        autoCloseTimer?.invalidate()
        hideWork?.cancel()
        panel?.orderOut(nil)
    }

    /// Shows `card` for `spaceId` at the lower right of the cursor. Idempotent:
    /// re-presenting the same pip refreshes the content without moving the card.
    /// Rejected when the real cursor is not inside the pip — see the guard.
    func present(spaceId: String, card: AnyView, anchorScreenRect: CGRect, screen: NSScreen?) {
        let panel = ensurePanel()
        let expandedAnchor = anchorScreenRect.insetBy(dx: -2, dy: -2)
        // The strip's show delay is scheduled purely off `.onHover(true)`, and
        // `.onHover` drops its exit when the pointer leaves fast (see
        // `pointerWatchdog`) — so the scheduled work can fire after the cursor
        // is long gone and would pop a ghost card here. Gate every presentation
        // on the real cursor being inside the pip (same authority and inset as
        // the watchdog), and hand the stale owner id back to the strip so its
        // pinned hover state can't re-present on the next render pass; deferred
        // because present() runs inside a SwiftUI view update.
        guard expandedAnchor.contains(NSEvent.mouseLocation) else {
            DispatchQueue.main.async { [weak self] in self?.onPointerLeftOwner?(spaceId) }
            return
        }
        cancelScheduledHide()
        // A genuine owner change re-arms the absolute timeout; a same-owner
        // re-present (any `manager` republish re-runs `updateNSView`) leaves the
        // running deadline alone so it can't be pushed out forever.
        let isNewPresentation = ownerId != spaceId
        ownerId = spaceId
        ownerAnchorRect = expandedAnchor
        if isNewPresentation { presentationCursor = NSEvent.mouseLocation }
        guard let hostingView else { return }
        hostingView.rootView = AnyView(card.tooltipCardShadow())
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let visible = (screen ?? panel.screen ?? NSScreen.main)?.visibleFrame
        let origin = Self.panelOrigin(cursor: presentationCursor, panelSize: size, visibleFrame: visible)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFront(nil)
        startPointerWatchdog()
        if isNewPresentation || autoCloseTimer == nil { startAutoCloseTimer() }
    }

    /// Visible-card offset from the cursor hot spot (screen points, y up): far
    /// enough right and down to clear the arrow cursor's glyph.
    static let cursorOffset = CGSize(width: 10, height: 22)
    /// Gap kept from the cursor when the card flips left of or above it.
    static let cursorFlipGap: CGFloat = 6
    static let screenMargin: CGFloat = 4

    /// Panel origin (screen coordinates) that puts the visible card at the lower
    /// right of `cursor`. Flips to the cursor's left when the card would cross
    /// the screen's right edge, and above it when it would cross the bottom; a
    /// final clamp keeps it on screen. `panelSize` includes the shadow inset.
    static func panelOrigin(cursor: CGPoint, panelSize: CGSize, visibleFrame: CGRect?) -> CGPoint {
        let inset = shadowInset
        let cardWidth = panelSize.width - 2 * inset
        let cardHeight = panelSize.height - 2 * inset

        var cardMinX = cursor.x + cursorOffset.width
        var cardMinY = cursor.y - cursorOffset.height - cardHeight
        if let visible = visibleFrame {
            if cardMinX + cardWidth > visible.maxX - screenMargin {
                cardMinX = cursor.x - cursorFlipGap - cardWidth
            }
            if cardMinY < visible.minY + screenMargin {
                cardMinY = cursor.y + cursorFlipGap
            }
            cardMinX = min(max(cardMinX, visible.minX + screenMargin), visible.maxX - screenMargin - cardWidth)
            cardMinY = min(max(cardMinY, visible.minY + screenMargin), visible.maxY - screenMargin - cardHeight)
        }
        return CGPoint(x: cardMinX - inset, y: cardMinY - inset)
    }

    /// Hides the card NOW — no linger, and no warmth left behind (a click-hide
    /// is not a pip hand-off). For the horizontal chip's AppKit hosting view,
    /// which must clear the card synchronously before popping the switcher
    /// menu: the menu's modal tracking loop stops the main queue, so the
    /// deferred linger hide (and any SwiftUI-driven dismissal) would land only
    /// after the menu closes.
    func dismissImmediately() {
        ownerId = nil
        lastHiddenAt = nil
        stopPointerWatchdog()
        stopAutoCloseTimer()
        cancelScheduledHide()
        panel?.orderOut(nil)
    }

    /// Hides the card (after `hideLinger`) iff `spaceId` is the one currently
    /// shown.
    func dismiss(spaceId: String) {
        guard ownerId == spaceId else { return }
        ownerId = nil
        lastHiddenAt = Date()
        stopPointerWatchdog()
        stopAutoCloseTimer()
        scheduleHide()
    }

    /// Tears the card down when the Space it shows is no longer live. The
    /// per-id `dismiss(spaceId:)` only fires for a caller that passes the exact
    /// owner id, so a deleted Space — whose pip leaves the strip with no
    /// mouse-exit and no `dismiss` keyed to its now-missing id — would never be
    /// cleared by it, and `dismantleNSView` is not guaranteed to run in time on
    /// ForEach removal or window teardown. The strip calls this on every
    /// `manager.spaces` change as the authoritative escape hatch. The
    /// `contains` check preserves the per-id guard's intent: a card still owned
    /// by a live Space (e.g. a sibling pip that just re-presented) is untouched.
    func dismissIfOwnerMissing(liveSpaceIds: [String]) {
        guard let ownerId, !liveSpaceIds.contains(ownerId) else { return }
        self.ownerId = nil
        lastHiddenAt = Date()
        stopPointerWatchdog()
        stopAutoCloseTimer()
        // No linger: the card shows a Space that no longer exists, so it must
        // not stay up a moment longer.
        cancelScheduledHide()
        panel?.orderOut(nil)
    }

    private func startPointerWatchdog() {
        guard pointerWatchdog == nil else { return }
        // `.common` mode so it keeps firing through scroll/resize tracking loops.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.dismissIfPointerLeftOwner()
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerWatchdog = timer
    }

    private func stopPointerWatchdog() {
        pointerWatchdog?.invalidate()
        pointerWatchdog = nil
    }

    private func startAutoCloseTimer() {
        autoCloseTimer?.invalidate()
        let timer = Timer(timeInterval: Self.autoCloseAfter, repeats: false) { [weak self] _ in
            self?.tearDown()
        }
        RunLoop.main.add(timer, forMode: .common)
        autoCloseTimer = timer
    }

    private func stopAutoCloseTimer() {
        autoCloseTimer?.invalidate()
        autoCloseTimer = nil
    }

    /// Tears the card down the moment the real cursor leaves the owner pip,
    /// independent of whether `.onHover` ever delivered its exit.
    private func dismissIfPointerLeftOwner() {
        guard ownerId != nil else { stopPointerWatchdog(); return }
        guard !ownerAnchorRect.contains(NSEvent.mouseLocation) else { return }
        tearDown()
    }

    /// Hides the card, stops both timers, and tells the strip to drop its hover
    /// state so a later SwiftUI pass can't re-present the card the cursor already
    /// left. Shared by the pointer watchdog and the absolute auto-close timeout.
    private func tearDown() {
        guard let owner = ownerId else { return }
        ownerId = nil
        lastHiddenAt = Date()
        stopPointerWatchdog()
        stopAutoCloseTimer()
        scheduleHide()
        onPointerLeftOwner?(owner)
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hideWork = nil
            self?.panel?.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideLinger, execute: work)
    }

    private func cancelScheduledHide() {
        hideWork?.cancel()
        hideWork = nil
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        panel.contentView = hosting

        self.panel = panel
        self.hostingView = hosting
        return panel
    }
}
