// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import PostHog
import SwiftUI
import UniformTypeIdentifiers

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
/// sliding when the active Space changes. The strip's AppKit hosting view
/// (SpacesStripHostingView) feeds every wheel event through `handle(_:)`;
/// consumed events emit steps on `pipSteps`, which the SwiftUI strip receives
/// to slide its clipped pip window (see `SpacesStripView.stepViewport`).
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
    private static let stepDistance: CGFloat =
        SpacesStripView.stripItemWidth + SpacesStripView.stripSpacing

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

/// Live geometry the sidebar Spaces strip publishes for the chip-flight
/// stand-in (see `SpacesStripHostingView.beginSpacesChipFlight`): each pip's
/// frame and the pip viewport's clip frame, in the strip root's coordinate
/// space (== the hosting view's bounds; the hosting view is flipped, so the
/// rects are directly usable as layer frames there).
///
/// The frame stores are deliberately NOT `@Published`: layout writes them on
/// every pass and must not re-render the strip. Selection preparation and
/// `isChipConcealed` publish only at switch boundaries.
final class SpacesStripGeometry: ObservableObject {
    struct PendingSelection: Equatable {
        let source: String
        let target: String
    }

    struct SwipeSelection {
        let source: String
        let target: String
        let progress: CGFloat
    }
    @Published var swipeSelection: SwipeSelection?

    /// The row sits in the sidebar header's control row
    /// (`SidebarHeaderView.spaceSwitchSitsInControlRow`): the pips line up at
    /// the trailing edge, and the "+" stays shown so no gap opens beside them.
    /// Stays false for a row the header starts at the left there
    /// (`SidebarHeaderView.spaceSwitchAlignsLeading`), which keeps its own
    /// row's layout: the pips at the left, the "+" at the far end on hover.
    @Published var sitsInControlRow = false
    /// A left-aligned row in the mirrored header
    /// (`SidebarHeaderView.spaceSwitchKeepsAddButtonBesidePips`): the "+"
    /// stays shown right after the pips instead of at the far end.
    @Published var keepsAddButtonBesidePips = false
    @Published var showsPagination = false

    /// Keep the leaving selection visible while a newly created Space's
    /// icon is rendered and its content is prepared for the band slide.
    @Published var pendingSelection: PendingSelection?
    /// Each pip's frame keyed by its spaceId, written by the pip's layout.
    /// Entries are only added or refreshed — nothing prunes a deleted
    /// Space's entry, and that residue is memory-only by an invariant the
    /// CALLERS maintain: both flight endpoints are live-Space ids (activate
    /// guards its target against the Space list, and every `activeSpaceId`
    /// write point holds a live Space or nil, with the delete path's
    /// retreat running before the row is cascaded away). A stale entry
    /// therefore has no consumer. Revisit if a flight is ever started
    /// outside the activate path.
    var pipFrames: [String: CGRect] = [:]
    /// The sliding pip viewport's clip frame. The stand-in layer is not
    /// subject to SwiftUI's `.clipped()`, so a flight is only allowed
    /// between pips wholly inside this rect.
    var viewportFrame: CGRect = .zero
    /// The pip row's measured width (see `SpacesStripView.iconStrip`).
    var rowWidth: CGFloat = 0
    /// Hides the SwiftUI glass chip while the CA stand-in stands in for it.
    @Published var isChipConcealed = false
    /// Fires when the hosting view is unhidden (the header hides the row
    /// while there is a single Space), so the strip re-anchors its viewport
    /// at the width it has on screen again.
    let revealed = PassthroughSubject<Void, Never>()
}

/// Compact active-Space header that sits between the pinned-tab strip and
/// the regular tab list. Shows the active Space's icon + name on the left
/// and an ellipsis affordance on the right that opens a popover listing
/// every Space (with its bound profile) plus a "+" row to create a new one.
///
/// Per-Space actions (rename / icon / theme / URL rules / delete) live on
/// each popover row's context menu — the picker is also the place to edit
/// existing Spaces, so the user never has to leave it once it's open.
struct SpacesStripView: View {
    @ObservedObject var manager: SpaceManager
    /// Per-window slot driving the active-Space highlight and the destination
    /// of activations. Each window's sidebar gets its own slot, so clicks here
    /// only affect this window.
    @ObservedObject var slot: SpaceWindowSlot
    /// Row height. The sidebar mounts a slimmer row than the horizontal
    /// toolbar; this also sizes the scrolling-label clip window.
    var rowHeight: CGFloat = SpacesStripView.height
    /// When false (horizontal tab strip), the switch is a compact icon+name
    /// chip with no trailing ellipsis — tapping the chip opens the picker.
    /// When true (sidebar), the label sits left with a trailing ellipsis
    /// affordance and a spacer between them.
    var showsEllipsisAffordance: Bool = true
    /// Resolves the window controller that hosts this strip, evaluated lazily so
    /// it stays correct even if the controller finishes wiring up after the strip
    /// is built. `iconPickerRequestToken` is slot-wide, so every Space-window in a
    /// slot observes the same bump; this lets `openActiveIconPicker` honor the
    /// request only in the window currently on screen. Nil (previews) means the
    /// strip always treats itself as the owner. See `openActiveIconPicker`.
    var resolveOwnerController: () -> SpaceSessionController? = { nil }
    /// Wheel-to-pip-step feed from the strip's AppKit hosting view (see
    /// SpacesStripWheelTracker), letting the user scroll an overflowing row
    /// directly. Nil for the horizontal chip, which renders no pip row.
    var wheelTracker: SpacesStripWheelTracker? = nil
    /// Pip/viewport geometry shared with the hosting view's chip flight, and
    /// the flag concealing the SwiftUI chip while the CA stand-in flies.
    /// Injected by both sidebar variants; previews/horizontal chip keep the
    /// default idle instance.
    @ObservedObject var stripGeometry: SpacesStripGeometry = SpacesStripGeometry()
    @ObservedObject private var profileManager: ProfileManager = .shared
    @ObservedObject private var agentSpaceManager: AgentSpaceManager = .shared
    @Environment(\.phiAppearance) private var windowAppearance: Appearance
    @Environment(\.phiTheme) private var windowTheme: Theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isPickerOpen: Bool = false
    @State private var isIconPickerOpen: Bool = false
    @State private var isAddButtonHovered: Bool = false
    @State private var isMoreButtonHovered: Bool = false
    @State private var hasCreatingSpaceOutlineAppeared = false

    /// Drag-reorder state for the sidebar icon strip. `stripOrderedIds` is the
    /// live arrangement shown while a pip is dragged across its siblings, and
    /// `stripDraggingId` marks the pip under the cursor. Mirrors the popover's
    /// picker (SpacePickerPopup) so the commit path through `manager.reorder`
    /// is identical.
    ///
    /// The dragging id lives on the slot, shared by every Space's strip in
    /// the window: a pip press switches Spaces at once, so a drag that goes
    /// on from that press is sourced by the strip of the Space just left
    /// (hidden by then, still tracking the mouse) and dropped on the strip
    /// of the Space now shown. Both have to agree on what is being dragged.
    private var stripDraggingId: String? {
        get { slot.stripReorderDraggingId }
        nonmutating set { slot.stripReorderDraggingId = newValue }
    }
    @State private var stripOrderedIds: [String] = []
    /// How many whole pips the row fits at its measured width. The width
    /// itself lives in `stripGeometry.rowWidth`, outside SwiftUI state, and
    /// only this count re-renders the row: a sidebar divider drag changes the
    /// width every frame while the count changes a handful of times.
    @State private var fittedPipCount = 0
    /// The pips the header's control row shows in full at its measured
    /// width. That row slides continuously as the width changes, so this
    /// re-renders it (as `fittedPipCount` does) whenever a pip crosses an
    /// edge, keeping a clipped pip's accessibility element from covering the
    /// "+" or "…" beside it.
    @State private var controlRowShownPips: Range<Int> = 0..<0

    /// Index of the first pip inside the strip's sliding viewport. The row
    /// slides to keep the active Space's pip centered in the visible window,
    /// clamped at the list's ends (see `ensureActivePipVisible`).
    /// Always read through `clampedStripStart`, so a shrinking Space list or
    /// a widening sidebar can never leave the window hanging past the end.
    ///
    /// Lives on the slot, like the dragging id: every Space's strip in the
    /// window shows the same viewport, so the strip revealed when a switch
    /// lands sits exactly where the leaving strip's slide ended.
    private var stripStartIndex: Int {
        get { slot.stripViewportStart }
        nonmutating set { slot.stripViewportStart = newValue }
    }

    /// Whether this strip is the one on screen. A switch flips the slot's
    /// active Space for every strip in the window at once; only the strip
    /// the user sees (the leaving Space's, during the band slide) animates
    /// the chip and viewport to the new pip, and the others snap, so the
    /// entering strip is already at rest when the landing reveals it. A
    /// strip that animated while hidden was caught mid-motion, or replayed
    /// its motion, at the reveal.
    var presence: SpacesStripPresence? = nil

    private var animatesOnScreen: Bool { presence?.isOnScreen ?? true }

    private var swipeChipOffset: CGFloat {
        guard let swipe = stripGeometry.swipeSelection,
              let source = stripOrderedSpaces.firstIndex(where: { $0.spaceId == swipe.source }),
              let target = stripOrderedSpaces.firstIndex(where: { $0.spaceId == swipe.target }) else { return 0 }
        return CGFloat(target - source) * (Self.stripItemWidth + Self.stripSpacing) * swipe.progress
    }

    private var stripSelectedSpaceId: String? {
        stripGeometry.pendingSelection?.source ?? slot.activeSpaceId
    }

    /// The Space-switch animation for this strip, or nil while off screen.
    private var switchAnimation: Animation? {
        animatesOnScreen && stripGeometry.swipeSelection == nil
            ? .easeInOut(duration: PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration())
            : nil
    }

    /// The pip currently under the cursor — or the active Space while the
    /// horizontal chip is hovered — driving its hover tooltip (Space name,
    /// bound profile, and keyboard shortcut). Only one pip is hovered at a
    /// time. Set `hoverCardDelay` after the cursor lands (see `hoverBegan`),
    /// so a cursor just passing across the strip doesn't flash cards.
    @State private var hoveredSpaceId: String?

    /// The pip whose hover card is scheduled but not yet shown, plus the work
    /// item that will promote it to `hoveredSpaceId` once `hoverCardDelay`
    /// elapses. Keyed by spaceId because enter/exit order between neighboring
    /// pips is undefined — a pip's exit must only cancel its own pending
    /// schedule, never a sibling's fresh one.
    @State private var pendingHoverSpaceId: String?
    @State private var pendingHoverWork: DispatchWorkItem?

    /// The pip under the cursor, driving its dim hover wash. Kept separate
    /// from `hoveredSpaceId` (the hover-card owner): that one is promoted only
    /// after `hoverCardDelay`, and the card's watchdog / auto-close can drop
    /// it while the cursor is still on the pip — either would make the wash
    /// lag in or flick off mid-hover.
    @State private var highlightedPipId: String?

    /// Pairs the strip-level glass chip with the active pip's frame anchor.
    /// The chip is ONE persistent view that re-targets the new active pip's
    /// anchor on switch, so its frame change animates as a slide — an
    /// insert/remove chip per pip appeared instantly at the target while the
    /// removed one slid over, doubling the highlight.
    @Namespace private var pipGlassNamespace

    /// The pip whose icon/emoji picker is open, presented from its right-click
    /// "Change Icon…" entry. Only one picker is open at a time.
    @State private var iconEditSpaceId: String?

    /// Externally owned tooltip controller for the horizontal chip, injected by
    /// TabStripBarController so the chip's AppKit hosting view can dismiss the
    /// card synchronously before popping the switcher menu — the menu's modal
    /// tracking loop stops the main queue, so a deferred SwiftUI-driven
    /// dismissal would land only after the menu closes. Nil in the sidebar,
    /// which uses the view-owned controller below.
    var chipTooltipController: SpaceHoverTooltipController?

    /// Owns the click-through floating panel that renders a pip's hover card.
    /// A transient `.popover` consumed the next click (its own dismissal), so the
    /// pip's switch never fired; this passthrough panel lets the click fall
    /// straight through to the pip. Mirrors TabStrip's drag-image panel — the
    /// codebase's existing `ignoresMouseEvents` floating-window pattern.
    @StateObject private var ownedTooltipController = SpaceHoverTooltipController()

    /// The controller actually driving this strip's hover card: the injected
    /// chip controller in the horizontal layout, the view-owned one in the
    /// sidebar.
    private var tooltipController: SpaceHoverTooltipController {
        chipTooltipController ?? ownedTooltipController
    }

    /// The Space whose icon + name are currently shown. Lags `slot.activeSpaceId`
    /// by one animated step so the label can scroll the outgoing Space out and
    /// the incoming one in. `scrollEdge` is set just before the animated change
    /// so the motion direction matches the Space order (later Space → scroll up).
    @State private var displayedSpaceId: String?
    @State private var scrollEdge: Edge = .bottom

    /// Single-row height — matches the visual rhythm of pinned-tab rows above.
    static let height: CGFloat = 30
    /// Sidebar row height, leaving 4pt above and below each 24pt item.
    static let sidebarHeight: CGFloat = 32
    /// Matches the sidebar's address bar and pinned tabs, so the first pip and
    /// the trailing "+" / "…" line up with their edges.
    private static let horizontalPadding: CGFloat = WebContentConstant.edgesSpacing
    /// Tighter horizontal padding for the lone horizontal-layout chip, so the
    /// single Space icon hugs its glyph instead of floating in a wide chip.
    /// The horizontal bar keeps the chip's outer edge 10pt after the native
    /// traffic lights; this padding controls only the content inside the chip.
    private static let compactChipHorizontalPadding: CGFloat = 2
    private static let iconSize: CGFloat = 14
    /// Phi icon canvas and container size in the strip.
    private static let phiIconSize: CGFloat = 20
    /// Produces an approximately 15pt visible emoji inside the strip item.
    private static let emojiFontSize: CGFloat = 13
    private static let emojiContainerSize: CGFloat = 18
    private static let iconHitSize: CGFloat = 22
    /// Uniform hit-target width of every item in the single-row strip — pips,
    /// the "…" overflow affordance, and the add button — and the gap between
    /// them. Drives the fit arithmetic in `visiblePipCount` and the wheel
    /// tracker's per-pip scroll distance (hence fileprivate).
    fileprivate static let stripItemWidth: CGFloat = 24
    fileprivate static let stripItemHeight: CGFloat = 24
    fileprivate static let stripSpacing: CGFloat = 4
    /// How long a pip must stay hovered before its card appears, so brushing
    /// the cursor across the strip doesn't flash cards.
    private static let hoverCardDelay: TimeInterval = 0.3

    /// Preset palette used for new-Space creation. Ordered so successive new
    /// Spaces are visually distinct without forcing the user into a color
    /// picker on creation.
    static let colorPalette: [(hex: String, name: String)] = [
        ("#3A6FF8", "Blue"),
        ("#E5484D", "Red"),
        ("#46A758", "Green"),
        ("#F76B15", "Orange"),
        ("#8E4EC6", "Purple"),
        ("#0091FF", "Cyan")
    ]

    var body: some View {
        // Height is set by the caller (SnapKit constraint in the sidebar,
        // SwiftUI frame in the horizontal toolbar) so the picker can adapt
        // to whichever row it's plugged into.
        Group {
            if showsEllipsisAffordance {
                iconStrip
            } else {
                compactChip
            }
        }
        .padding(.horizontal, showsEllipsisAffordance ? Self.horizontalPadding : Self.compactChipHorizontalPadding)
        .contentShape(Rectangle())
        // Root coordinate space for the geometry published to the hosting
        // view's chip flight — outermost, so the frames include the strip's
        // own padding and match the hosting view's bounds.
        .coordinateSpace(name: Self.stripRootSpaceName)
        .onChange(of: manager.storeIdentifier) { _, _ in
            isPickerOpen = false
            isIconPickerOpen = false
            iconEditSpaceId = nil
            hoveredSpaceId = nil
            highlightedPipId = nil
            stripDraggingId = nil
            stripOrderedIds = []
            stripGeometry.pipFrames = [:]
            tooltipController.dismissImmediately()
        }
        .onChange(of: stripGeometry.showsPagination) { _, _ in
            pendingHoverWork?.cancel()
            pendingHoverWork = nil
            pendingHoverSpaceId = nil
            hoveredSpaceId = nil
            highlightedPipId = nil
            tooltipController.dismissImmediately()
            isPickerOpen = false
            iconEditSpaceId = nil
        }
        .onChange(of: slot.iconPickerRequestToken) { _, _ in
            openActiveIconPicker()
        }
    }

    /// Name of the strip-root coordinate space the pip/viewport geometry is
    /// measured in (see `SpacesStripGeometry`).
    private static let stripRootSpaceName = "phiSpacesStripRoot"

    /// Publishes a measured frame into the shared strip geometry. Layout-time
    /// writes into plain (non-published) storage — deliberately no SwiftUI
    /// state, so publishing can never re-render the strip (see
    /// `SpacesStripGeometry`).
    private func publishGeometry(_ write: @escaping (SpacesStripGeometry, CGRect) -> Void) -> some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .named(Self.stripRootSpaceName))
            Color.clear
                .onAppear { write(stripGeometry, frame) }
                .onChange(of: frame) { _, newFrame in write(stripGeometry, newFrame) }
        }
    }

    /// Opens the icon/emoji picker for the active Space anchored below its icon —
    /// the active pip in the sidebar, or the chip's icon in the tab strip — in
    /// response to the tab-area menu's "Change Icon…" request.
    private func openActiveIconPicker() {
        // The token is slot-wide, so every Space-window's strip in this slot
        // observes the same bump. Only the on-screen window should open the
        // picker: a hidden Space-window that also opened it would set picker
        // state (`iconEditSpaceId` / `isIconPickerOpen`) that never clears and
        // resurfaces the popup when the user later switches to that Space.
        // Ignore the request when this strip is positively identified as a
        // window other than the slot's currently visible one.
        if let owner = resolveOwnerController(),
           let visible = slot.visibleController,
           visible !== owner {
            return
        }
        // At the bottom the footer switcher presents it; this strip is detached.
        guard !stripGeometry.showsPagination, let activeId = slot.activeSpaceId else { return }
        if showsEllipsisAffordance {
            iconEditSpaceId = activeId
        } else {
            isPickerOpen = false
            isIconPickerOpen = true
        }
    }

    /// Compact affordance for the horizontal tab strip: just the active Space's
    /// icon. Hovering it shows the same hover card as the sidebar pips (Space
    /// name, bound profile, switch shortcut); left-clicking it drops the
    /// Space-switcher menu (one item per Space, plus "New Space");
    /// right-clicking it shows the tab strip's context menu (the active-Space
    /// controls). Both menus are AppKit NSMenus attached to the chip's hosting
    /// view in TabStripBarController — the switcher on left-click, the context
    /// menu on right-click — so the chip intentionally has no SwiftUI
    /// `.contextMenu` or popover of its own. The hover card rides the injected
    /// `chipTooltipController`, which the hosting view dismisses synchronously
    /// (and click-suppresses) before popping the switcher.
    private var compactChip: some View {
        // The label is kept for VoiceOver only — it doesn't render a badge.
        activeLabel
            .accessibilityLabel(NSLocalizedString("sidebar.spacesPicker.accessibilityLabel", value: "Spaces", comment: "Accessibility label for the Spaces picker affordance"))
            .onHover { hovering in
                guard let activeId = slot.activeSpaceId else { return }
                if hovering {
                    hoverBegan(activeId)
                } else {
                    hoverEnded(activeId)
                }
            }
            .background(chipTooltipAnchor)
            .onAppear { wireTooltipPointerWatchdog() }
            .onChange(of: slot.activeSpaceId) { newId in
                // The chip's card is keyed to the ACTIVE Space, which can
                // change under a resting cursor (⌃-number, menu-bar switch, a
                // swipe over the chip, active-Space delete). The hover state
                // and any presented card still belong to the OLD Space — and
                // nothing else can reach them: the anchor only dismisses its
                // CURRENT spaceId, the hover-exit resolves the NEW active id,
                // and the pointer watchdog needs the cursor to leave the chip.
                // Drop both here. No linger: the card's content is stale the
                // moment the switch lands.
                if let pending = pendingHoverSpaceId, pending != newId {
                    pendingHoverWork?.cancel()
                    pendingHoverWork = nil
                    pendingHoverSpaceId = nil
                }
                if let hovered = hoveredSpaceId, hovered != newId {
                    hoveredSpaceId = nil
                }
                tooltipController.dismissIfOwnerMissing(liveSpaceIds: newId.map { [$0] } ?? [])
            }
    }

    /// Bridges the chip's hover state to its hover card — the active Space's
    /// card, gated like a pip's (click suppression) plus the chip's own
    /// icon-picker popover, which anchors to the same icon and would fight the
    /// card.
    @ViewBuilder
    private var chipTooltipAnchor: some View {
        if let space = spaceModel(slot.activeSpaceId) {
            SpaceTooltipAnchor(
                isPresented: hoveredSpaceId == space.spaceId && !isIconPickerOpen
                    && slot.hoverCardSuppressedSpaceId != space.spaceId,
                spaceId: space.spaceId,
                card: { AnyView(hoverCard(for: space)) },
                controller: tooltipController
            )
        }
    }

    /// The active Space's icon, shown in the horizontal tab strip.
    @ViewBuilder
    private var activeLabel: some View {
        scrollingLabel
        .contentShape(Rectangle())
    }

    /// The active Space's icon, scrolling vertically when the active Space
    /// changes: the outgoing Space's icon slides off one edge while the incoming
    /// one slides in from the other (later Space → scroll up, earlier → scroll
    /// down), clipped to the row height so it reads as a ticker.
    private var scrollingLabel: some View {
        // The clip + fixed frame live on the STABLE container (the ZStack), not
        // on the transitioning label — otherwise the clip travels out with the
        // outgoing icon and the old icon lingers above/below the row.
        ZStack(alignment: .leading) {
            label(for: spaceModel(displayedSpaceId))
                .id(displayedSpaceId ?? "none")
                .transition(.asymmetric(
                    insertion: .move(edge: scrollEdge).combined(with: .opacity),
                    removal: .move(edge: scrollEdge == .bottom ? .top : .bottom).combined(with: .opacity)
                ))
        }
        .frame(height: rowHeight, alignment: .leading)
        .clipped()
        .onAppear {
            if displayedSpaceId == nil { displayedSpaceId = slot.activeSpaceId }
        }
        .onChange(of: slot.activeSpaceId) { newId in
            let oldIndex = manager.spaces.firstIndex { $0.spaceId == displayedSpaceId }
            let newIndex = manager.spaces.firstIndex { $0.spaceId == newId }
            scrollEdge = (newIndex ?? 0) >= (oldIndex ?? 0) ? .bottom : .top
            // Match the band push-in exactly (same curve + duration) so the
            // icon scroll and the slide move together.
            withAnimation(.easeInOut(duration: PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration())) {
                displayedSpaceId = newId
            }
        }
    }

    private func spaceModel(_ id: String?) -> Space? {
        guard let id else { return nil }
        return manager.spaces.first { $0.spaceId == id }
    }

    private func label(for space: Space?) -> some View {
        activeIcon(for: space)
    }

    @ViewBuilder
    private func stripIcon(storedValue: String?,
                           symbolWeight: Font.Weight,
                           tint: Color) -> some View {
        if let storedValue,
           let selection = IconPickerSelection.fromStorageValue(storedValue) {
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
            SpaceIconView(
                storedValue: storedValue,
                size: Self.iconSize,
                symbolWeight: symbolWeight,
                tint: tint
            )
        }
    }

    /// The active Space's icon. Clicking the chip opens the Space-switcher menu
    /// (popped by the hosting view), not the icon picker — but this view still
    /// hosts the icon-picker popover that the menu's / tab-area "Change Icon…"
    /// entry anchors to.
    private func activeIcon(for space: Space?) -> some View {
        stripIcon(
            storedValue: space?.iconName,
            symbolWeight: .semibold,
            tint: space.map(iconColor(for:)) ?? Color.secondary
        )
        .frame(width: Self.iconHitSize, height: Self.iconHitSize)
        .contentShape(Rectangle())
        .popover(isPresented: $isIconPickerOpen, arrowEdge: .bottom) {
            iconPicker(for: space)
        }
    }

    @ViewBuilder
    private func iconPicker(for space: Space?) -> some View {
        if let space {
            IconPicker(
                selected: IconPickerSelection.fromStorageValue(space.iconName),
                showsGroups: true,
                onSelect: { selection in
                    manager.changeIcon(spaceId: space.spaceId, iconName: selection.storageValue, expectedStoreIdentifier: space.storeIdentifier)
                    isIconPickerOpen = false
                }
            )
        }
    }

    /// Sidebar chooser: one tappable icon per Space (the active one carries its
    /// theme tint, the rest read muted) followed by a trailing "+" that creates
    /// a new Space. A large number of Spaces can overflow the row; the
    /// common handful fit within the sidebar width.
    private var iconStrip: some View {
        // Single row that never wraps: a clipped viewport slides along the
        // full pip row to keep the active pip in view. The trailing slot
        // (pinned right) holds the add button — or, once any
        // pips are hidden, a "…" affordance in its place that opens the full
        // switcher menu.
        // Measured with `onGeometryChange` rather than a `GeometryReader`: a
        // reader rebuilds its content on every size change, which rebuilt
        // every pip on every frame of a sidebar divider drag. The width lives
        // outside SwiftUI state; `fittedPipCount` is what re-renders the row,
        // and only when the number of pips that fit changes.
        _ = fittedPipCount
        _ = controlRowShownPips
        let visibleCount = visiblePipCount(availableWidth: measuredRowWidth)
        let hasOverflow = visibleCount < stripPipCount
        let sitsInControlRow = stripGeometry.sitsInControlRow
        return HStack(spacing: Self.stripSpacing) {
            pipsViewport(visibleCount: visibleCount)
            if !hasOverflow, !sitsInControlRow, !stripGeometry.keepsAddButtonBesidePips { Spacer(minLength: 4) }
            if hasOverflow {
                moreButton
            } else {
                addButton
            }
        }
        // `minWidth: 0` makes the measured width the row's own, never its
        // content's: without it a row that lays out every pip (a fresh
        // mount, or a sidebar narrowed after a wide one) is as wide as
        // those pips, measures as fitting them all, and never overflows.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        // The whole row is the add button's hover region, so the "+" is
        // already visible by the time the cursor could reach its
        // far-right slot.
        .contentShape(Rectangle())
        .onHover { stripRowHoverChanged($0) }
        // Slide the glass chip (and cross-fade the pips' dim/brighten
        // swap) to the new active pip on every switch source — click,
        // ⌃-number, menu, swipe. Match the band push-in exactly (same
        // curve + duration) so the chip lands with the slide. The
        // viewport shift rides its own `withAnimation` with the same
        // curve (see `ensureActivePipVisible`), so both slides move
        // together.
        .animation(switchAnimation, value: stripSelectedSpaceId)
        .onAppear {
            reanchorViewport(animated: false)
        }
        .onChange(of: stripSelectedSpaceId) { _ in
            reanchorViewport(animated: animatesOnScreen)
        }
        .onChange(of: slot.isCreatingSpace) { _ in
            reanchorViewport(animated: animatesOnScreen && !reduceMotion)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            stripGeometry.rowWidth = newWidth
            let count = visiblePipCount(availableWidth: measuredRowWidth)
            if count != fittedPipCount {
                fittedPipCount = count
            }
            reanchorViewport(animated: false)
            if stripGeometry.sitsInControlRow {
                let centeredPip = clampedStripStart(visibleCount: count) + count / 2
                let shown = fullyShownControlRowPips(rowWidth: measuredRowWidth,
                                                     centeredPip: CGFloat(centeredPip),
                                                     pipCount: stripPipCount)
                if shown != controlRowShownPips {
                    controlRowShownPips = shown
                }
            }
        }
        .onChange(of: stripOrderedSpaces.map(\.spaceId)) { _ in
            // A delete/reorder can push the active pip out of the window
            // (e.g. removing a pip ahead of it). Re-anchor — but never
            // mid-drag, where the live rearrangement is transient.
            guard stripDraggingId == nil else { return }
            reanchorViewport(animated: false)
        }
        .onReceive(stripGeometry.revealed) { _ in
            reanchorViewport(animated: false)
        }
        .onReceive(wheelStepPublisher) { step in
            guard stripGeometry.rowWidth > 0 else { return }
            stepViewport(by: step, availableWidth: stripGeometry.rowWidth)
        }
        .frame(height: rowHeight)
        // Reset a drag that ends off every pip (Spacer / add button / "…" /
        // padding) so the lifted pip doesn't stay dimmed and `stripOrderedIds`
        // re-sync doesn't stay frozen until the next drag. See the delegate doc.
        .onDrop(of: [.text], delegate: SpaceListResetDropDelegate(
            draggingSpaceId: $slot.stripReorderDraggingId,
            orderedIds: $stripOrderedIds,
            commit: { [storeIdentifier = manager.storeIdentifier] ids in
                guard !slot.isCreatingSpace else { return }
                manager.reorder(spaceIds: ids, expectedStoreIdentifier: storeIdentifier)
            }
        ))
        .onAppear {
            stripOrderedIds = manager.spaces.map(\.spaceId)
            wireTooltipPointerWatchdog()
        }
        .onChange(of: slot.isCreatingSpace) { isCreating in
            guard isCreating else { return }
            stripDraggingId = nil
            stripOrderedIds = manager.spaces.map(\.spaceId)
        }
        .onChange(of: manager.spaces.map(\.spaceId)) { ids in
            // A deleted Space's pip leaves the ForEach with no mouse-exit, so
            // its `.onHover(false)` never fires and `hoveredSpaceId` /
            // `iconEditSpaceId` stay pinned to a Space that no longer exists.
            // Prune that stale state, and — because `dismiss(spaceId:)` is a
            // no-op unless the caller already knows the exact owner id — have
            // the controller authoritatively drop any card whose owner Space is
            // gone (covers the active-Space delete, whose strip rides the
            // leaving window's header through the push-in). This runs ahead of
            // the drag guard so it self-heals regardless of drag state and never
            // depends on SpaceTooltipAnchor.dismantleNSView firing.
            if let hovered = hoveredSpaceId, !ids.contains(hovered) { hoveredSpaceId = nil }
            if let highlighted = highlightedPipId, !ids.contains(highlighted) { highlightedPipId = nil }
            if let pending = pendingHoverSpaceId, !ids.contains(pending) {
                pendingHoverWork?.cancel()
                pendingHoverWork = nil
                pendingHoverSpaceId = nil
            }
            if let editing = iconEditSpaceId, !ids.contains(editing) { iconEditSpaceId = nil }
            tooltipController.dismissIfOwnerMissing(liveSpaceIds: ids)
            // Leave an in-flight drag's local rearrangement alone; the drop's
            // commit writes through and re-syncs on the next pass.
            guard stripDraggingId == nil else { return }
            stripOrderedIds = ids
        }
        .onChange(of: slot.stripReorderDraggingId) { id in
            // A drag sourced by another Space's strip has ended (dropped or
            // not): this strip's preview arrangement goes back to the model,
            // which a committed drop has already updated.
            guard id == nil else { return }
            let ids = manager.spaces.map(\.spaceId)
            guard ids != stripOrderedIds else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                stripOrderedIds = ids
            }
        }
    }

    /// The row's measured width, or unbounded before the first measurement
    /// (every pip fits), so a freshly mounted row starts with its full set
    /// rather than an overflow it corrects a pass later.
    private var measuredRowWidth: CGFloat {
        stripGeometry.rowWidth > 0 ? stripGeometry.rowWidth : .greatestFiniteMagnitude
    }

    /// `ensureActivePipVisible` at the on-screen row's width. A no-op before
    /// the row's first layout, whose geometry action re-anchors it: the
    /// viewport start is shared by every Space's strip in the window, so an
    /// unmeasured strip must not move it. Every strip re-anchors on a switch,
    /// so all of them compute at the width last measured on screen
    /// (`SpaceWindowSlot.stripViewportWidth`): a hidden strip's own width
    /// can be anything (the hidden floating panel's strip lays out 28pt
    /// wide), and the last strip to re-anchor wins. The strip on screen
    /// computes at its own width and refreshes the shared one with it, so
    /// a row that was hidden (a single Space) while the sidebar resized
    /// corrects the shared width the first time it re-anchors.
    private func reanchorViewport(animated: Bool) {
        guard stripGeometry.rowWidth > 0 else { return }
        let width: CGFloat
        if animatesOnScreen {
            width = stripGeometry.rowWidth
            slot.stripViewportWidth = width
        } else {
            width = slot.stripViewportWidth > 0 ? slot.stripViewportWidth : stripGeometry.rowWidth
        }
        ensureActivePipVisible(availableWidth: width, animated: animated)
    }

    /// The placeholder occupies a real viewport slot immediately after the
    /// source Space, so overflow, clipping, and peeks use the same row geometry.
    private var creatingSpaceInsertionIndex: Int {
        guard let index = stripOrderedSpaces.firstIndex(where: { $0.spaceId == stripSelectedSpaceId }) else {
            return stripOrderedSpaces.count
        }
        return index + 1
    }

    private var stripPipCount: Int {
        stripOrderedSpaces.count + (slot.isCreatingSpace ? 1 : 0)
    }

    private static let creatingSpaceShiftDuration: TimeInterval = 0.2

    private var creatingSpaceShiftAnimation: Animation? {
        reduceMotion || !animatesOnScreen
            ? nil
            : .timingCurve(0.25, 1, 0.5, 1, duration: Self.creatingSpaceShiftDuration)
    }

    /// Clipped sliding window onto the FULL pip row. Every pip stays in the
    /// tree — the ones outside the window sit beyond the clip with hit
    /// testing off — so both the window shift and the glass chip are plain
    /// frame animations, and the chip can slide to a pip that is itself
    /// still sliding into view.
    @ViewBuilder
    private func pipsViewport(visibleCount: Int) -> some View {
        let spaces = stripOrderedSpaces
        let isCreating = slot.isCreatingSpace
        let selectedIndex = spaces.firstIndex { $0.spaceId == stripSelectedSpaceId }
        let insertion = selectedIndex.map { $0 + 1 } ?? spaces.count
        let pipCount = spaces.count + (isCreating ? 1 : 0)
        let start = min(stripStartIndex, max(0, pipCount - visibleCount))
        let hasOverflow = visibleCount < pipCount
        let step = Self.stripItemWidth + Self.stripSpacing
        // Leave a half-icon peek when earlier pips are hidden. The flexible
        // trailing edge reveals neighbors up to the menu and fades them out.
        // Overflow pips keep their own hit testing off; `peekHitTarget`
        // covers only their visible intersections with the viewport.
        let peek = Self.stripItemWidth / 2 + Self.stripSpacing
        let sitsInControlRow = stripGeometry.sitsInControlRow
        let swipe = stripGeometry.swipeSelection
        let targetIndex = swipe.flatMap { swipe in spaces.firstIndex { $0.spaceId == swipe.target } }
        let targetStart = targetIndex.map { max(0, min($0 - visibleCount / 2, pipCount - visibleCount)) } ?? start
        let progress = swipe?.progress ?? 0
        let viewportStart = CGFloat(start) + CGFloat(targetStart - start) * progress
        let leadingPeek = (start > 0 ? peek : 0) * (1 - progress) + (targetStart > 0 ? peek : 0) * progress
        let trailingPeek = (start + visibleCount < pipCount ? peek : 0) * (1 - progress)
            + (targetStart + visibleCount < pipCount ? peek : 0) * progress
        // In the header's control row the row slides continuously instead
        // of by whole pips: `SpacesStripCenteringLayout` centers the window's
        // middle pip, within the row's ends, at whatever width layout gives
        // it. The window is the shared one `ensureActivePipVisible` centers
        // on the active pip and wheel scrolling steps, so both keep working
        // here, and a swipe slides it with the gesture.
        let centersActive = sitsInControlRow
        let centeredPip = viewportStart + CGFloat(visibleCount / 2)
        let activeCenter = centeredPip * step + Self.stripItemWidth / 2
        let rowWidth = pipRowWidth(pipCount)
        // Accessibility sees only the pips the row shows in full: a clipped
        // pip's element keeps its whole frame, which would cover the "+" or
        // "…" for VoiceOver and other hit-testing clients. The peeking
        // neighbors keep their `peekHitTarget` stand-ins, sized to what shows.
        let accessiblePips = centersActive
            ? fullyShownControlRowPips(rowWidth: measuredRowWidth, centeredPip: centeredPip, pipCount: pipCount)
            : start..<min(start + visibleCount, pipCount)
        HStack(spacing: Self.stripSpacing) {
            ForEach(Array(spaces.enumerated()), id: \.element.spaceId) { index, space in
                if isCreating && index == insertion {
                    creatingSpacePlaceholderPip
                }
                let pipIndex = index + (isCreating && index >= insertion ? 1 : 0)
                spacePip(for: space)
                    .transition(.identity)
                    .overlay(alignment: .topTrailing) {
                        agentBadge(for: space.spaceId)
                            .offset(y: max(0, (rowHeight - Self.stripItemHeight) / 2))
                    }
                    .overlay(alignment: .leading) {
                        if index > 0, space.isAnyAgentSpace, !spaces[index - 1].isAnyAgentSpace {
                            agentGroupDivider
                        }
                    }
                    .opacity(stripDraggingId == space.spaceId ? 0.5 : 1)
                    .accessibilityHidden(!accessiblePips.contains(pipIndex))
                    // `.clipped()` below is visual only — pips beyond the
                    // window would still swallow clicks/hovers aimed at the
                    // Spacer and the trailing button without this.
                    .allowsHitTesting(centersActive || (pipIndex >= start && pipIndex < start + visibleCount))
                    .onDrop(of: [.text], delegate: SpaceRowDropDelegate(
                        targetSpaceId: space.spaceId,
                        draggingSpaceId: $slot.stripReorderDraggingId,
                        orderedIds: $stripOrderedIds,
                        commit: { [storeIdentifier = manager.storeIdentifier] ids in
                            guard !slot.isCreatingSpace else { return }
                            manager.reorder(spaceIds: ids, expectedStoreIdentifier: storeIdentifier)
                        }
                    ))
            }
            if isCreating && insertion == spaces.count {
                creatingSpacePlaceholderPip
            }
        }
        // Reorder drags start here, not from a SwiftUI `.onDrag` on the pip —
        // see SpacesStripReorderSurface. Overlaid on the pip row (inside the
        // viewport's offset) so its slot grid is simply `index * step`, and
        // the surface only claims slots the sliding window actually shows.
        .overlay {
            SpacesStripReorderSurface(
                slot: slot,
                orderedSpaceIds: spaces.map(\.spaceId),
                visibleRange: centersActive ? 0..<spaces.count : start..<min(start + visibleCount, spaces.count),
                // The create form's strip is read-only: it must not vend a
                // reorder payload, and leaving the slots unclaimed keeps the
                // pips' hover cards and their click guard exactly as they are.
                allowsReordering: !isCreating && spaces.count > 1,
                onActivate: { id in
                    guard let space = spaces.first(where: { $0.spaceId == id }) else { return }
                    activatePip(space)
                },
                onDragBegan: { id in stripDraggingId = id },
                onDragEnded: { id, didDrop in endStripReorderDrag(spaceId: id, didDrop: didDrop) },
                dragPreview: { id in
                    guard let space = spaces.first(where: { $0.spaceId == id }) else {
                        return AnyView(EmptyView())
                    }
                    return AnyView(pipIcon(for: space)
                        .frame(width: Self.stripItemWidth, height: Self.stripItemHeight))
                }
            )
        }
        // The active pip's liquid-glass chip — the selected-tab-row treatment
        // (translucent white fill + soft drop shadow). One persistent view
        // behind the row that adopts the active pip's published frame, so a
        // switch animates it as a slide. It rides inside the viewport so it
        // shifts and clips with the row.
        .background {
            // Concealed while the hosting view's CA stand-in flies a
            // switch (the only animation kind that plays through the
            // switch's main-thread blocks). `.identity` on both
            // edges: the concealment flips in the same update pass as the
            // `activeSpaceId` switch, whose row-level animation would
            // otherwise fade the removal — a doubled chip beside the
            // stand-in. Hidden while creating: the dashed placeholder marks
            // the pending Space instead of the source Space's selection chip.
            if !stripGeometry.isChipConcealed,
               !isCreating,
               let activeId = stripSelectedSpaceId,
               spaces.contains(where: { $0.spaceId == activeId }) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.sidebarTabSelected)
                    .shadow(color: Color.black.opacity(0.15), radius: 1, x: 0, y: 1)
                    // Offset the drawing inside the matched frame. An outer
                    // offset is cancelled by matched geometry aligning the chip
                    // back to the still-active source pip during a swipe.
                    .offset(x: swipeChipOffset)
                    .matchedGeometryEffect(id: activeId, in: pipGlassNamespace, isSource: false)
                    .allowsHitTesting(false)
                    .transition(.identity)
            }
        }
        .modifier(SpacesStripViewportPlacement(
            centeredOn: centersActive ? activeCenter : nil,
            // Fill the space up to the menu so overflowing icons fade beside
            // it instead of stopping before a flexible blank gap.
            offset: -viewportStart * step + leadingPeek,
            width: hasOverflow ? nil : pipRowWidth(visibleCount),
            fillsRow: hasOverflow
        ))
        // Leave vertical room for the expanded entrance outline.
        .padding(.vertical, Self.stripItemHeight * 0.2)
        .clipped()
        .mask {
            if centersActive {
                SpacesStripEdgeFadeMask(activeCenter: activeCenter, rowWidth: rowWidth, fadeWidth: peek)
            } else {
                // Both edges fade only the peeking neighbors, never a pip the
                // row shows in full.
                HStack(spacing: 0) {
                    if leadingPeek > 0 || trailingPeek > 0 {
                        if leadingPeek > 0 {
                            LinearGradient(colors: [.clear, .black],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: leadingPeek)
                        }
                        Color.black
                            .frame(width: pipRowWidth(visibleCount))
                        if trailingPeek > 0 {
                            LinearGradient(colors: [.black, .clear],
                                           startPoint: .leading, endPoint: .trailing)
                        } else {
                            Color.black
                        }
                    } else {
                        Color.black
                    }
                }
            }
        }
        .padding(.vertical, -Self.stripItemHeight * 0.2)
        // The control row's pips all keep hit testing (it slides by fractions
        // of a pip, so no whole-pip range says which show), and `.clipped()`
        // is visual only: bound hover, clicks, and drops to the viewport so
        // the pips past its edge leave the "+" and "…" beside it alone.
        .modifier(SpacesStripViewportHitClip(isEnabled: centersActive))
        // The clip frame bounds where the chip flight may fly (its layer is
        // not subject to the `.clipped()` above).
        .background(publishGeometry { geometry, frame in
            geometry.viewportFrame = frame
        })
        // The flexible viewport can reveal more than half a neighboring pip.
        // Match each stand-in to its actual visible intersection, keeping all
        // hit regions inside the viewport and clear of the trailing menu.
        .overlay(alignment: .leading) {
            GeometryReader { proxy in
                if swipe == nil, !centersActive {
                    // Only edge pips need stand-ins; avoid walking every Space
                    // again whenever SwiftUI lays out the sliding viewport.
                    let first = max(0, start - 1)
                    let end = min(pipCount, start + Int(ceil(proxy.size.width / step)) + 1)
                    ForEach(first..<max(first, end), id: \.self) { index in
                        let x = CGFloat(index) * step - CGFloat(start) * step + leadingPeek
                        let lower = max(0, x)
                        let upper = min(proxy.size.width, x + Self.stripItemWidth)
                        let spaceIndex = index - (isCreating && index > insertion ? 1 : 0)
                        if (index < start || index >= start + visibleCount),
                           upper > lower, !(isCreating && index == insertion),
                           spaces.indices.contains(spaceIndex) {
                            peekHitTarget(for: spaces[spaceIndex], width: upper - lower)
                                .offset(x: lower)
                        }
                    }
                }
            }
        }
        .animation(creatingSpaceShiftAnimation, value: isCreating)
    }

    /// Width of `count` uniform strip items plus the gaps between them.
    private func pipRowWidth(_ count: Int) -> CGFloat {
        count <= 0 ? 0 : CGFloat(count) * Self.stripItemWidth + CGFloat(count - 1) * Self.stripSpacing
    }

    /// The pips the header's control row shows in full, by pip index, when
    /// the row is `rowWidth` wide and `SpacesStripCenteringLayout` centers
    /// pip `centeredPip`. The viewport is the row less the trailing "+" or
    /// "…" and the gap before it.
    private func fullyShownControlRowPips(rowWidth: CGFloat, centeredPip: CGFloat, pipCount: Int) -> Range<Int> {
        guard pipCount > 0 else { return 0..<0 }
        let viewportWidth = rowWidth - Self.stripItemWidth - Self.stripSpacing
        let pipsWidth = pipRowWidth(pipCount)
        // Every pip fits (this also covers the unmeasured, unbounded width).
        guard pipsWidth > viewportWidth else { return 0..<pipCount }
        let step = Self.stripItemWidth + Self.stripSpacing
        let x = SpacesStripCenteringLayout.offset(
            rowWidth: pipsWidth, viewportWidth: viewportWidth,
            activeCenter: centeredPip * step + Self.stripItemWidth / 2)
        let first = max(0, Int(((-x - 0.5) / step).rounded(.up)))
        let last = min(pipCount - 1, Int(((viewportWidth + 0.5 - Self.stripItemWidth - x) / step).rounded(.down)))
        return first <= last ? first..<(last + 1) : 0..<0
    }

    /// Thin vertical rule splitting the strip into the user-Space and
    /// agent-Space groups. Decorative only, drawn centered in the 4pt inter-pip
    /// gap on the first agent pip's leading side — so the row's uniform-slot
    /// arithmetic (`visiblePipCount`, viewport offsets, wheel steps) is
    /// untouched.
    private var agentGroupDivider: some View {
        RoundedRectangle(cornerRadius: 0.5, style: .continuous)
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1, height: 14)
            .offset(x: -(Self.stripSpacing + 1) / 2)
            .allowsHitTesting(false)
    }

    /// `stripStartIndex` clamped so the window never runs past the end of the
    /// pip list (after a delete, or a sidebar resize that fits more pips).
    private func clampedStripStart(visibleCount: Int) -> Int {
        min(stripStartIndex, max(0, stripPipCount - visibleCount))
    }

    /// Slides the viewport so the active pip sits centered in the window —
    /// clamped at the list's ends, so the first/last few pips still fill the
    /// window rather than leaving blank slots. Animated for user switches
    /// (matching the glass chip's slide); instant for layout events (first
    /// appearance, sidebar resize, list changes).
    ///
    /// The pip count is derived HERE, from the live Space list — never passed
    /// in from the body's `visibleCount`. An `onChange(of:perform:)` action
    /// runs before the view re-renders, so a count captured in the body is
    /// one update stale; on cold launch (strip mounts before the store's
    /// first spaces emission, `activeSpaceId` already set at slot init and
    /// never changing) the list-arrival re-anchor would then run with the
    /// empty list's count of 0, bail, and leave the restored active pip
    /// stranded outside the window with no later event to fix it.
    private func ensureActivePipVisible(availableWidth: CGFloat, animated: Bool) {
        let visibleCount = visiblePipCount(availableWidth: availableWidth)
        guard visibleCount > 0,
              let activeId = stripSelectedSpaceId,
              let index = stripOrderedSpaces.firstIndex(where: { $0.spaceId == activeId }) else { return }
        let start: Int
        if slot.isCreatingSpace {
            // Keep the source in place while its neighbors make room. Scroll
            // only when the new slot would otherwise be outside the viewport.
            let current = clampedStripStart(visibleCount: visibleCount)
            let insertion = creatingSpaceInsertionIndex
            start = max(0, min(current, insertion), insertion - visibleCount + 1)
        } else {
            start = max(0, min(index - visibleCount / 2, stripPipCount - visibleCount))
        }
        guard start != stripStartIndex else { return }
        if animated {
            let animation = slot.isCreatingSpace
                ? creatingSpaceShiftAnimation
                : .easeInOut(duration: PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration())
            withAnimation(animation) {
                stripStartIndex = start
            }
        } else {
            stripStartIndex = start
        }
    }

    /// The hosting view's wheel-step feed, or a never-firing publisher for the
    /// horizontal chip and previews, which have no wheel tracker.
    private var wheelStepPublisher: AnyPublisher<Int, Never> {
        wheelTracker?.pipSteps.eraseToAnyPublisher() ?? Empty<Int, Never>().eraseToAnyPublisher()
    }

    /// Slides the viewport by whole pips in response to wheel scrolling over
    /// the strip (see SpacesStripWheelTracker), clamped at the row's ends.
    /// Purely a manual peek at off-screen pips: the next Space switch
    /// re-anchors the window on the active pip via `ensureActivePipVisible`.
    /// Ignored mid-drag, where the row's arrangement is transient and sliding
    /// it under the drop targets would scramble the reorder.
    private func stepViewport(by step: Int, availableWidth: CGFloat) {
        guard step != 0, stripDraggingId == nil else { return }
        let visibleCount = visiblePipCount(availableWidth: availableWidth)
        let maxStart = max(0, stripPipCount - visibleCount)
        guard maxStart > 0 else { return }
        let next = max(0, min(clampedStripStart(visibleCount: visibleCount) + step, maxStart))
        guard next != stripStartIndex else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            stripStartIndex = next
        }
    }

    /// Dashed-outline stand-in pip for the Space being created: sits after
    /// the source pip while the create form is up, showing the form's currently
    /// selected icon (mirrored via `slot.creatingSpaceIconValue`) — a preview
    /// of where the new Space will land in the row. Same chip shape and icon
    /// treatment as a real pip, with the dashed border marking it as pending.
    private var creatingSpacePlaceholderPip: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.65),
                              style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                .frame(width: Self.stripItemWidth, height: Self.stripItemHeight)
                .scaleEffect(hasCreatingSpaceOutlineAppeared ? 1 : 1.4)
                .opacity(hasCreatingSpaceOutlineAppeared ? 1 : 0)
                .animation(
                    reduceMotion || !animatesOnScreen
                        ? nil
                        : .timingCurve(0.25, 1, 0.5, 1, duration: 0.4),
                    value: hasCreatingSpaceOutlineAppeared
                )
            stripIcon(
                storedValue: slot.creatingSpaceIconValue,
                symbolWeight: .semibold,
                tint: Color.primary
            )
            .opacity(hasCreatingSpaceOutlineAppeared ? 1 : 0)
        }
        .frame(width: Self.stripItemWidth, height: rowHeight)
        .allowsHitTesting(false)
        .transition(.identity)
        .task {
            // Let the following pips make room before revealing the outline.
            if creatingSpaceInsertionIndex < stripOrderedSpaces.count,
               !reduceMotion, animatesOnScreen {
                do {
                    try await Task.sleep(for: .seconds(Self.creatingSpaceShiftDuration))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            hasCreatingSpaceOutlineAppeared = true
        }
        .onDisappear { hasCreatingSpaceOutlineAppeared = false }
    }

    /// Fits whole pips while reserving the trailing button and overflow peeks.
    private func visiblePipCount(availableWidth: CGFloat) -> Int {
        let total = stripPipCount
        guard total > 0 else { return 0 }
        let item = Self.stripItemWidth
        let spacing = Self.stripSpacing
        func width(_ items: Int) -> CGFloat {
            items <= 0 ? 0 : CGFloat(items) * item + CGFloat(items - 1) * spacing
        }
        // Room left of the trailing slot (which keeps a small gap before it).
        let budget = availableWidth - item - spacing
        if Self.allPipsFit(count: total, availableWidth: availableWidth) { return total }
        // Overflowing: the "…" takes the trailing slot, and BOTH edge peeks
        // are reserved regardless of the window's position, so the whole-pip
        // count never reflows while the row slides.
        let peekAllowance = item + 2 * spacing
        var count = total - 1
        while count > 1, width(count) + peekAllowance > budget { count -= 1 }
        return count
    }

    /// Whether `count` pips all fit in a row `availableWidth` wide, with the
    /// "+" trailing — the row then shows every pip and never slides.
    static func allPipsFit(count: Int, availableWidth: CGFloat) -> Bool {
        let width = count <= 0 ? 0 : CGFloat(count) * stripItemWidth + CGFloat(count - 1) * stripSpacing
        return width <= availableWidth - stripItemWidth - stripSpacing
    }

    /// Pips in drag order: the local `stripOrderedIds` snapshot (rearranged live
    /// while a drag hovers across pips), with any Space the snapshot doesn't know
    /// yet appended in the manager's order. Mirrors SpacePickerPopup.orderedSpaces.
    /// Drawn from `slot.presentedSpaces`, not `manager.spaces`: an agent Space
    /// is offered only by the window hosting it, so this strip skips the agent
    /// pips that belong to other windows (`SpaceWindowSlot.presents`).
    private var stripOrderedSpaces: [Space] {
        let presented = slot.presentedSpaces
        guard !stripOrderedIds.isEmpty else { return presented }
        let byId = Dictionary(uniqueKeysWithValues: presented.map { ($0.spaceId, $0) })
        var result = stripOrderedIds.compactMap { byId[$0] }
        let known = Set(stripOrderedIds)
        result.append(contentsOf: presented.filter { !known.contains($0.spaceId) })
        return result
    }

    /// A single Space's icon, rendered through `SpaceIconView` so phi-icons,
    /// emoji, and legacy SF Symbols all display correctly. Tapping switches this
    /// window to that Space; the active pip stays at full strength while the rest
    /// dim, so the difference is only brightness — never a different icon style.
    /// Small badge in the agent Space pip's top-trailing corner: a green dot
    /// while the agent is working, a grey dot while it's idle between steps, a
    /// hand while the user holds control, a red mark on error, and a check when a
    /// completed task hasn't been visited yet.
    @ViewBuilder
    private func agentBadge(for spaceId: String) -> some View {
        if let task = agentSpaceManager.tasksBySpaceId[spaceId] {
            // Corner badge for the agent Space's state. Error/completed take
            // precedence; otherwise it reads the three live states: the user
            // holds control (hand), the agent is working (green dot), or the
            // agent is between steps (grey dot).
            let badge: (String, Color)? = {
                if case .failed = task.status { return ("exclamationmark.circle.fill", .red) }
                if task.hasUnseenError { return ("exclamationmark.circle.fill", .red) }
                if case .completed = task.status { return ("checkmark.circle.fill", .green) }
                if task.ownership == .user { return ("hand.raised.fill", .orange) }
                if case .idle = task.status { return ("circle.fill", .gray) }
                return ("circle.fill", .green)
            }()
            if let (symbol, color) = badge {
                // No outward offset: the pip row clips hard at its bounds
                // (`pipsViewport`'s `.clipped()` — load-bearing for the
                // sliding window), so a badge nudged past the pip frame
                // loses its top/right arc. Inside the frame it still reads
                // as a corner badge — the glyph is only `iconSize` centered
                // in the wider pip, so the dot lands on the glyph's corner.
                Image(systemName: symbol)
                    .font(.system(size: 8))
                    .foregroundStyle(color)
                    .padding(2)
            }
        }
    }

    /// The pip's icon. For a Space with a live agent task, draw the driving
    /// agent's brand icon (Claude, Codex, Pi, …) so the pip identifies who is
    /// working — a render-time override only: the Space keeps its stored robot
    /// signature (the agent-Space detection/orphan-sweep depend on it), and
    /// these icons are never added to the user's icon picker. Falls back to the
    /// stored icon when no task is live (e.g. a persistent agent Space between
    /// rounds).
    @ViewBuilder
    private func pipIcon(for space: Space) -> some View {
        if let task = agentSpaceManager.tasksBySpaceId[space.spaceId] {
            let badge = AgentDriverBadge.make(agentName: task.agentName, origin: task.origin)
            Group {
                if let asset = badge.assetName {
                    // Brand assets carry padding around their ink (see
                    // `assetInkRatio`); widen the frame so the INK matches the
                    // neighboring pips' SF Symbol glyphs at `iconSize`.
                    Image(asset).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: Self.iconSize / AgentDriverBadge.assetInkRatio,
                               height: Self.iconSize / AgentDriverBadge.assetInkRatio)
                } else {
                    Image(systemName: badge.symbol).resizable().scaledToFit()
                        .frame(width: Self.iconSize, height: Self.iconSize)
                }
            }
            .foregroundStyle(Color.primary)
        } else {
            stripIcon(
                storedValue: space.iconName,
                symbolWeight: .semibold,
                tint: Color.primary
            )
        }
    }

    private func spacePip(for space: Space) -> some View {
        // The highlight follows `activeSpaceId` (matching the Spaces menu).
        // `activate` normally flips it to the target up front — before the vertical
        // push-in animation starts — so the active pip moves to the new Space
        // immediately on switch, while the leaving Space's content slides out
        // beneath it (the strip lives in the leaving window's header, which
        // stays on screen for the animation). A newly created Incognito
        // Space holds the source selection until the band is ready to move.
        let isActive = space.spaceId == stripSelectedSpaceId
        return Button {
            activatePip(space)
        } label: {
            pipIcon(for: space)
            .frame(width: Self.stripItemWidth, height: Self.stripItemHeight)
            // Publishes this pip's frame under its spaceId, for the
            // strip-level glass chip to target (see `iconStrip`).
            .matchedGeometryEffect(id: space.spaceId, in: pipGlassNamespace)
            // Same frame again, measured for the hosting view's chip flight
            // (matchedGeometryEffect anchors are SwiftUI-internal).
            // Layout callbacks can outlive the Guest store during migration.
            // Capture the ID now, while the model's backing data is valid.
            .background(publishGeometry { [spaceId = space.spaceId] geometry, frame in
                geometry.pipFrames[spaceId] = frame
            })
            .background {
                // A hovered inactive pip gets the sidebar's dim hover wash,
                // which stays flat (no shadow). The active pip's liquid-glass
                // chip is NOT drawn here — it's a single strip-level view
                // (see `iconStrip`) so a switch slides it between pips.
                if !isActive, highlightedPipId == space.spaceId {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.sidebarTabHovered)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .frame(width: Self.stripItemWidth, height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(space.name)
        // Agent pips only: a shortcut into the session console, filtered to
        // this task. Left-click must stay "switch Space", and the hover card
        // renders in a passthrough panel that can't host buttons — so the
        // context menu is the pip's one interactive extra.
        .contextMenu {
            if let task = agentSpaceManager.tasksBySpaceId[space.spaceId] {
                Button(NSLocalizedString("sidebar.agentContextMenu.showTranscriptAction", value: "Show Transcript",
                    comment: "Agent pip context menu - open the agent console for this task")) {
                    AgentTranscriptPanelController.shared.show(focusTaskId: task.taskId)
                }
            }
        }
        .onHover { hovering in
            if hovering {
                highlightedPipId = space.spaceId
                hoverBegan(space.spaceId)
            } else {
                if highlightedPipId == space.spaceId { highlightedPipId = nil }
                hoverEnded(space.spaceId)
            }
        }
        .background(
            SpaceTooltipAnchor(
                isPresented: isHoverCardPresented(for: space),
                spaceId: space.spaceId,
                card: { AnyView(hoverCard(for: space)) },
                controller: tooltipController
            )
        )
        .popover(isPresented: iconEditBinding(for: space), arrowEdge: .bottom) {
            IconPicker(
                selected: IconPickerSelection.fromStorageValue(space.iconName),
                showsGroups: true,
                onSelect: { selection in
                    manager.changeIcon(spaceId: space.spaceId, iconName: selection.storageValue, expectedStoreIdentifier: space.storeIdentifier)
                    iconEditSpaceId = nil
                }
            )
        }
    }

    /// Shared click handling for a pip and its peek stand-in.
    private func activatePip(_ space: Space) {
        guard manager.acceptsStoreAction(from: space.storeIdentifier) else { return }
        // While the Create-a-Space overlay is open the strip stays visible
        // for reference only: a click must NOT switch Spaces (that swaps
        // away the very window hosting the form). Hover still shows the
        // pip's info card — see `isHoverCardPresented`. Guarding the action
        // (rather than `.disabled`) keeps `.onHover` live so the card works.
        guard !slot.isCreatingSpace else { return }
        // A click means "switch", not "hover": drop this pip's hover card
        // and keep it down — across the window swap, in the target Space
        // window's strip too — until the pointer leaves the pip. Without
        // this the target strip's fresh hover re-presents the card right
        // after the swap (a disappear-then-reappear blink).
        slot.suppressHoverCard(spaceId: space.spaceId)
        slot.activate(spaceId: space.spaceId, userInitiated: true)
    }

    /// Clears the strip's reorder state when the AppKit dragging session ends
    /// — the signal SwiftUI's `.onDrag` never gave us. A completed drop has
    /// already scheduled the same clear in `SpaceRowDropDelegate.performDrop`,
    /// so this is a no-op there (the id guard fails). A drag that ends without
    /// a drop — Esc, a release outside every row — is cleared only here, and
    /// its uncommitted preview arrangement is put back: the model never moved,
    /// so the committed order is the truth. Both paths wait out
    /// `dragImageSettle` for the reason that constant documents, so the lifted
    /// pip doesn't flash back beside the drag image still fading onto it.
    private func endStripReorderDrag(spaceId: String, didDrop: Bool) {
        if !didDrop {
            withAnimation(.easeInOut(duration: 0.15)) {
                stripOrderedIds = manager.spaces.map(\.spaceId)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SpaceRowDropDelegate.dragImageSettle) {
            guard stripDraggingId == spaceId else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                stripDraggingId = nil
            }
        }
    }

    /// Transparent hit target over an overflow pip's visible portion, so
    /// it hovers and clicks like a full pip. The pip itself stays
    /// hit-testing-off past the window (see `pipsViewport`): its full-width hit
    /// region would leak past the clip into the padding / Spacer, while this
    /// stand-in covers only what the user can see. Visuals come from the real
    /// pip underneath — the shared `highlightedPipId` draws its hover wash
    /// (clipped to the same sliver) and `hoverBegan` presents its hover card.
    private func peekHitTarget(for space: Space, width: CGFloat) -> some View {
        Button {
            activatePip(space)
        } label: {
            Color.clear
                .frame(width: width, height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(space.name)
        .onHover { hovering in
            if hovering {
                highlightedPipId = space.spaceId
                hoverBegan(space.spaceId)
            } else {
                if highlightedPipId == space.spaceId { highlightedPipId = nil }
                hoverEnded(space.spaceId)
            }
        }
    }

    /// A pip's hover card shows while it (and only it) is hovered, and never
    /// during a reorder drag, while its icon picker is open, or while the pip is
    /// click-suppressed (the user just clicked it to switch Spaces) — so the
    /// card doesn't trail the cursor, fight the picker, or blink back after a
    /// switch. It DOES show while the Create-a-Space overlay is open: the strip
    /// stays visible beside the form there and its clicks are disabled, so the
    /// hover card is the only way to read a pip's info. `.onHover` drives
    /// `hoveredSpaceId`.
    private func isHoverCardPresented(for space: Space) -> Bool {
        hoveredSpaceId == space.spaceId && stripDraggingId == nil && iconEditSpaceId == nil
            && slot.hoverCardSuppressedSpaceId != space.spaceId
    }

    /// Wires the controller's pointer-watchdog callback to this strip's hover
    /// state: when the watchdog tears a card down (the cursor left with no
    /// delivered `.onHover` exit), the hover state must drop too, or the next
    /// SwiftUI pass would immediately re-present the card the cursor already
    /// left. Called from both variants' `onAppear` — the sidebar strip and the
    /// horizontal chip each own their controller instance.
    private func wireTooltipPointerWatchdog() {
        let hovered = $hoveredSpaceId
        tooltipController.onPointerLeftOwner = { id in
            if hovered.wrappedValue == id { hovered.wrappedValue = nil }
        }
    }

    /// Shared hover-enter handling for the sidebar pips and the horizontal
    /// chip (which acts as a pip for the active Space). A pointer genuinely
    /// moving onto a DIFFERENT pip voids any click suppression — it only means
    /// "while the cursor stays on the clicked pip". An enter on the clicked
    /// pip itself lifts a STALE suppression too: past the hand-off window it
    /// can only be the user coming back, and without this a pointer that left
    /// the pip with no delivered exit (moved away mid-animation, or `.onHover`
    /// dropped it) would strand the suppression and swallow this pip's next
    /// hover card.
    private func hoverBegan(_ spaceId: String) {
        if let suppressed = slot.hoverCardSuppressedSpaceId,
           suppressed != spaceId || slot.isHoverCardSuppressionStale {
            slot.hoverCardSuppressedSpaceId = nil
        }
        pendingHoverWork?.cancel()
        if tooltipController.isWarm {
            // A card is already up — or just went down as the cursor hands off
            // between pips — so re-present instantly, matching system
            // tooltips' already-warm behavior.
            pendingHoverSpaceId = nil
            pendingHoverWork = nil
            hoveredSpaceId = spaceId
        } else {
            // Show the card only after the cursor settles on the pip. If the
            // scheduled work fires after `.onHover` dropped its exit (the
            // cursor is long gone), the controller's pointer watchdog tears
            // the stray card down within a tick.
            let work = DispatchWorkItem {
                pendingHoverSpaceId = nil
                pendingHoverWork = nil
                hoveredSpaceId = spaceId
            }
            pendingHoverSpaceId = spaceId
            pendingHoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverCardDelay, execute: work)
        }
    }

    /// Shared hover-exit handling. Only the visible window's strip may lift
    /// the click suppression: the leaving window's strip also receives a
    /// hover-exit when it orders out at the end of the swap, and clearing
    /// there would re-arm the card the click just dismissed. Same
    /// owner-vs-visible identification as `openActiveIconPicker`; nil owner
    /// (previews) counts as visible.
    private func hoverEnded(_ spaceId: String) {
        if slot.hoverCardSuppressedSpaceId == spaceId {
            let owner = resolveOwnerController()
            if owner == nil || owner === slot.visibleController {
                slot.hoverCardSuppressedSpaceId = nil
            }
        }
        if pendingHoverSpaceId == spaceId {
            pendingHoverWork?.cancel()
            pendingHoverWork = nil
            pendingHoverSpaceId = nil
        }
        if hoveredSpaceId == spaceId {
            hoveredSpaceId = nil
        }
    }

    /// Row-level hover driving the add button's reveal. Kept on the slot — not
    /// view state — so the "+" survives a Space switch: the target window's
    /// strip is a fresh view instance whose local state would start hidden and
    /// blink the button off and back on while the pointer never left the row.
    ///
    /// Exits are graded by how much their verdict can be trusted:
    /// - pointer verifiably still in the row → ignore (the order-out exit of a
    ///   swap's leaving window; the pointer never moved);
    /// - "outside"/no-authority from the VISIBLE window's strip → clear now
    ///   (a genuine move-off; its layout is settled). Nil owner (previews)
    ///   counts as visible;
    /// - "outside" from a leaving window's strip → defer to the slot's pointer
    ///   watchdog. During a spawn hand-off that exit lands while the row rect
    ///   is a mid-surfacing transient (~17.5pt low), and trusting it stranded
    ///   the "+" hidden under a stationary pointer; the watchdog re-checks
    ///   against settled geometry and also covers dropped exits.
    /// The flip animates via the add button's `.animation(_:value:)`.
    private func stripRowHoverChanged(_ hovering: Bool) {
        if hovering {
            guard !slot.isStripRowHovered else { return }
            slot.isStripRowHovered = true
            return
        }
        if slot.stripRowContainsPointer() == true { return }
        let owner = resolveOwnerController()
        guard owner == nil || owner === slot.visibleController else { return }
        guard slot.isStripRowHovered else { return }
        slot.isStripRowHovered = false
    }

    /// Presents the icon/emoji picker anchored to a pip when its right-click
    /// "Change Icon…" entry has targeted that Space.
    private func iconEditBinding(for space: Space) -> Binding<Bool> {
        Binding(
            get: { iconEditSpaceId == space.spaceId },
            set: { presented in
                if presented {
                    iconEditSpaceId = space.spaceId
                } else if iconEditSpaceId == space.spaceId {
                    iconEditSpaceId = nil
                }
            }
        )
    }

    /// Builds a pip's hover card from its name, bound profile, and switch
    /// shortcut, tinted with the window theme. Rendered in a passthrough floating panel (see
    /// `SpaceHoverTooltipController`) so it can't swallow the click that switches
    /// Spaces. The shortcut is empty for Spaces past the ninth, which have no
    /// ⌃-number binding.
    private func hoverCard(for space: Space) -> SpaceHoverCard {
        SpaceHoverCard(space: space, manager: manager, theme: windowTheme, appearance: windowAppearance)
    }

    /// Trailing affordance that opens the create-Space flow, seeding the new
    /// Space with the active Space's profile so it lands in the same context.
    /// Shown only while the pointer is over the strip's row — hidden via
    /// opacity rather than removed, so it keeps the slot `visiblePipCount`
    /// reserves for it and the pips never reflow on hover. In the header's
    /// control row it stays shown: the pips sit right beside it there.
    private var showsAddButton: Bool {
        slot.isStripRowHovered || stripGeometry.sitsInControlRow || stripGeometry.keepsAddButtonBesidePips
    }

    private var addButton: some View {
        Button {
            CreateSpacePanel.requestCreation(initialProfileId: activeSpace?.profileId)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: Self.iconSize, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: Self.stripItemWidth, height: Self.stripItemHeight)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isAddButtonHovered ? Color.sidebarTabHovered : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(width: Self.stripItemWidth, height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(showsAddButton ? 1 : 0)
        .disabled(!showsAddButton)
        .allowsHitTesting(showsAddButton)
        .accessibilityHidden(!showsAddButton)
        // Hover fades it; the header moving the row in or out of the control
        // row shows or hides it at once. A row moved for full screen moves
        // as the transition starts, and a fade still running then would sit
        // in AppKit's capture of the window for the whole animation.
        .animation(.easeInOut(duration: 0.15), value: slot.isStripRowHovered)
//        .offset(x: -2)
        .onHover { isAddButtonHovered = $0 }
        .help(NSLocalizedString("sidebar.spacesStrip.addSpaceButtonTooltip", value: "New Space", comment: "Tooltip for the add-Space button in the sidebar Spaces strip"))
    }

    /// Overflow affordance shown in the add button's trailing slot when the row
    /// can't fit every Space. Drops the exact switcher menu the horizontal chip
    /// uses — every Space plus a "New Space" row, which also carries creation
    /// while the "+" it replaces is off screen.
    private var moreButton: some View {
        Button {
            isIconPickerOpen = false
            isPickerOpen = true
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: Self.iconSize, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: Self.stripItemWidth, height: Self.stripItemHeight)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isMoreButtonHovered ? Color.sidebarTabHovered : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(width: Self.stripItemWidth, height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isMoreButtonHovered = $0 }
        .help(NSLocalizedString("sidebar.spacesOverflowButtonTooltip", value: "More Spaces", comment: "Tooltip for the overflow button that opens the full Spaces list"))
        .background(SpaceSwitcherMenuAnchor(isPresented: $isPickerOpen) { menu in
            AppController.shared?.populateSpaceSwitcherMenu(menu)
        })
    }

    /// The Space-switcher popover content. The horizontal chip lists every Space
    /// with a "New Space" row; the sidebar's "…" overflow popover passes the
    /// already-shown pip ids to `excludedSpaceIds` and `showsCreate: false`, so it
    /// only surfaces the Spaces that didn't fit and leaves creation to the strip's
    /// own "+" button.
    @ViewBuilder
    private func pickerPopup(excludedSpaceIds: Set<String> = [], showsCreate: Bool = true) -> some View {
        SpacePickerPopup(
            manager: manager,
            slot: slot,
            profileManager: profileManager,
            windowAppearance: windowAppearance,
            onActivate: { [storeIdentifier = manager.storeIdentifier] spaceId in
                guard manager.acceptsStoreAction(from: storeIdentifier) else { return }
                slot.activate(spaceId: spaceId, userInitiated: true)
                isPickerOpen = false
            },
            onRename: { space in
                isPickerOpen = false
                promptRename(for: space)
            },
            onChangeIcon: { [storeIdentifier = manager.storeIdentifier] in
                manager.changeIcon(spaceId: $0, iconName: $1, expectedStoreIdentifier: storeIdentifier)
            },
            onSetTheme: { [storeIdentifier = manager.storeIdentifier] in
                manager.setTheme(forSpaceId: $0, themeId: $1, expectedStoreIdentifier: storeIdentifier)
            },
            currentThemeId: { manager.resolvedThemeId(forSpaceId: $0) },
            onDelete: { space in
                isPickerOpen = false
                confirmDelete(space)
            },
            onCreate: {
                isPickerOpen = false
                CreateSpacePanel.requestCreation(initialProfileId: activeSpace?.profileId)
            },
            excludedSpaceIds: excludedSpaceIds,
            showsCreate: showsCreate
        )
    }

    private var activeSpace: Space? {
        if let id = slot.activeSpaceId {
            return manager.spaces.first { $0.spaceId == id }
        }
        return nil
    }

    /// A Space's effective theme, resolved through the single source of
    /// truth (pinned theme + custom overlay opacity).
    private func theme(for space: Space) -> Theme {
        manager.resolvedTheme(forSpaceId: space.spaceId)
    }

    /// Each Space's accent comes from its resolved theme, so the
    /// active-Space icon previews what the window currently looks like.
    fileprivate func iconColor(for space: Space) -> Color {
        Color(nsColor: theme(for: space).color(for: .textPrimary, appearance: windowAppearance))
    }

    private func promptRename(for space: Space) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("sidebar.renameSpaceDialog.title", value: "Rename Space", comment: "Title of the rename-Space dialog")
        alert.informativeText = NSLocalizedString("sidebar.renameSpaceDialog.message", value: "Enter a new name for this Space.", comment: "Body of the rename-Space dialog")
        alert.addButton(withTitle: NSLocalizedString("sidebar.renameSpaceDialog.renameButton", value: "Rename", comment: "Rename button"))
        alert.addButton(withTitle: NSLocalizedString("sidebar.renameSpaceDialog.cancelButton", value: "Cancel", comment: "Cancel button"))
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        textField.stringValue = space.name
        textField.placeholderString = space.name
        alert.accessoryView = textField
        DispatchQueue.main.async {
            textField.window?.makeFirstResponder(textField)
            textField.selectText(nil)
        }
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let trimmed = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != space.name else { return }
        manager.renameSpace(spaceId: space.spaceId, to: trimmed, expectedStoreIdentifier: space.storeIdentifier)
    }

    private func confirmDelete(_ space: Space) {
        guard SpaceDeletionConfirmation.run(space: space) else { return }
        manager.deleteSpace(spaceId: space.spaceId, expectedStoreIdentifier: space.storeIdentifier)
        PostHogSDK.shared.capture("space_deleted")
    }
}

/// Popover content shown by the ellipsis button. Lists every Space with its
/// bound profile label, plus a footer row for creating a new one. Each row
/// is clickable to activate and right-clickable to edit / delete.
private struct SpacePickerPopup: View {
    @ObservedObject var manager: SpaceManager
    @ObservedObject var slot: SpaceWindowSlot
    @ObservedObject var profileManager: ProfileManager
    let windowAppearance: Appearance
    let onActivate: (String) -> Void
    let onRename: (Space) -> Void
    let onChangeIcon: (String, String) -> Void
    let onSetTheme: (String, String) -> Void
    let currentThemeId: (String) -> String
    let onDelete: (Space) -> Void
    let onCreate: () -> Void
    /// Spaces already shown as pips in the strip, hidden from this list so the
    /// overflow popover only surfaces the Spaces that didn't fit. Empty for the
    /// horizontal chip, which lists every Space.
    var excludedSpaceIds: Set<String> = []
    /// Whether to show the trailing "New Space" row. Off for the sidebar overflow
    /// popover, which sits next to the strip's own "+" button.
    var showsCreate: Bool = true

    private static let popoverWidth: CGFloat = 240

    @State private var draggingSpaceId: String?
    @State private var orderedIds: [String] = []
    @State private var isCreateHovering: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(orderedSpaces, id: \.spaceId) { space in
                        SpacePickerRow(
                            space: space,
                            isActive: space.spaceId == slot.activeSpaceId,
                            // The last user Space and Incognito Spaces can't
                            // be deleted; an Incognito Space's name is
                            // derived ("Incognito" / "Incognito N"; it ends
                            // via Close Incognito Space instead). Its theme
                            // remains user-changeable; its icon is editable
                            // when multiple Spaces exist.
                            isDeletable: manager.canDeleteSpace(spaceId: space.spaceId),
                            showsIconAction: manager.spaces.count > 1,
                            isRenamable: !SpaceManager.isIncognitoSpaceId(space.spaceId),
                            tint: iconColor(for: space),
                            profileName: profileDisplayName(for: space.profileId),
                            onActivate: { onActivate(space.spaceId) },
                            onRename: { onRename(space) },
                            onChangeIcon: { onChangeIcon(space.spaceId, $0) },
                            onSetTheme: { onSetTheme(space.spaceId, $0) },
                            currentThemeId: { currentThemeId(space.spaceId) },
                            onDelete: { onDelete(space) }
                        )
                        .opacity(draggingSpaceId == space.spaceId ? 0.5 : 1)
                        .onDrag {
                            draggingSpaceId = space.spaceId
                            return NSItemProvider(object: space.spaceId as NSString)
                        }
                        .onDrop(of: [.text], delegate: SpaceRowDropDelegate(
                            targetSpaceId: space.spaceId,
                            draggingSpaceId: $draggingSpaceId,
                            orderedIds: $orderedIds,
                            commit: { [storeIdentifier = manager.storeIdentifier] in
                                manager.reorder(spaceIds: $0, expectedStoreIdentifier: storeIdentifier)
                            }
                        ))
                    }
                }
                .padding(.vertical, 6)
            }

            if showsCreate {
                Divider()

                Button(action: onCreate) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 16)
                        Text(NSLocalizedString("sidebar.spacesPicker.newSpaceAction", value: "New Space", comment: "Spaces picker - create a new Space"))
                            .font(.system(size: 13))
                        Spacer(minLength: 8)
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isCreateHovering ? Color.primary.opacity(0.08) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isCreateHovering = $0 }
            }
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: 320)
        // Reset a drag that ends off every row (the create row / list padding)
        // so the lifted row doesn't stay dimmed and `orderedIds` re-sync doesn't
        // stay frozen until the next drag. See the delegate doc.
        .onDrop(of: [.text], delegate: SpaceListResetDropDelegate(
            draggingSpaceId: $draggingSpaceId,
            orderedIds: $orderedIds,
            commit: { [storeIdentifier = manager.storeIdentifier] in
                manager.reorder(spaceIds: $0, expectedStoreIdentifier: storeIdentifier)
            }
        ))
        .onAppear { orderedIds = manager.spaces.map(\.spaceId) }
        .onChange(of: manager.spaces.map(\.spaceId)) { ids in
            // Don't fight an in-flight drag's local rearrangement; the
            // commit on drop writes through and re-syncs on the next pass.
            guard draggingSpaceId == nil else { return }
            orderedIds = ids
        }
    }

    /// Rows in drag order: the local `orderedIds` snapshot (rearranged live
    /// while a drag hovers across rows), with any Space the snapshot doesn't
    /// know yet appended in strip order. Drawn from `slot.presentedSpaces` for
    /// the same reason as the strip: agent Spaces hosted by other windows are
    /// not offered here.
    private var orderedSpaces: [Space] {
        let presented = slot.presentedSpaces
        let ordered: [Space]
        if orderedIds.isEmpty {
            ordered = presented
        } else {
            let byId = Dictionary(uniqueKeysWithValues: presented.map { ($0.spaceId, $0) })
            var result = orderedIds.compactMap { byId[$0] }
            let known = Set(orderedIds)
            result.append(contentsOf: presented.filter { !known.contains($0.spaceId) })
            ordered = result
        }
        guard !excludedSpaceIds.isEmpty else { return ordered }
        return ordered.filter { !excludedSpaceIds.contains($0.spaceId) }
    }

    private func iconColor(for space: Space) -> Color {
        let theme = manager.resolvedTheme(forSpaceId: space.spaceId)
        return Color(nsColor: theme.color(for: .textPrimary, appearance: windowAppearance))
    }

    /// Falls back to the raw profileId so the row still shows *something*
    /// useful if ProfileManager hasn't refreshed yet (e.g. very early after
    /// bridge bring-up).
    private func profileDisplayName(for profileId: String) -> String {
        if let p = ProfileManager.shared.profile(for: profileId) {
            return p.displayName
        }
        return profileId
    }
}

/// Reorders Space rows live while a row drag hovers over siblings and commits
/// the arrangement on drop. Movement happens in the view's local `orderedIds`
/// (not the persisted list), so SwiftData is written once — when the drop lands
/// — rather than on every row crossing. Shared by the sidebar Space picker and
/// the Spaces settings pane.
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
/// that lands on the surrounding chrome (the strip's Spacer / add button / "…"
/// affordance / padding, or the picker's create row and list padding). Without
/// it `draggingSpaceId` would never reset there, leaving the lifted row dimmed
/// and freezing the local `orderedIds` re-sync until the next drag. It does no
/// reordering of its own — it just clears the drag and commits the order the row
/// delegates already arranged. (A hard Esc-cancel or a drop fully outside the
/// container still self-heals on the next drag's `onDrag`, which has no SwiftUI
/// cancel hook.) Shared by the sidebar strip, the picker popover, and the
/// Spaces settings list.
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

/// AppKit click-vs-drag surface over the sidebar strip's Space pips.
///
/// SwiftUI's `.onDrag` does not start a drag for these pips on macOS 15.
/// Measured on 15.6 with a hit-test probe: 375 left-drag events across the two
/// pips produced zero `.onDrag` calls, while the window-background drag
/// heuristic was already out of the way — `SpacesStripHostingView` is the view
/// AppKit hit-tests and it answers `mouseDownCanMoveWindow = false`, so the
/// window stayed put and the drag was delivered to the application. SwiftUI
/// simply declined it; the pip's `Button` is the likeliest claimant, but the
/// remedy does not depend on which. `HeaderExtensionReorderView` reached the
/// same dead end on the pinned-extension row and took the same way out: own
/// the mouse in AppKit and open the dragging session explicitly.
///
/// Drag INITIATION only. The drop side stays with `SpaceRowDropDelegate`,
/// shared with the picker popover and the Spaces settings list, so there is
/// still one reorder-and-preview implementation — the session opened here is
/// an ordinary pasteboard drag those delegates already accept. Claiming the
/// mouse does mean owning the plain click, which is what `onActivate` is for:
/// the SwiftUI `Button` beneath never sees a left-mouseDown on a claimed pip.
private struct SpacesStripReorderSurface: NSViewRepresentable {
    let slot: SpaceWindowSlot
    let orderedSpaceIds: [String]
    let visibleRange: Range<Int>
    let allowsReordering: Bool
    let onActivate: (String) -> Void
    let onDragBegan: (String) -> Void
    let onDragEnded: (String, Bool) -> Void
    let dragPreview: (String) -> AnyView

    func makeNSView(context: Context) -> SpacesStripReorderView { SpacesStripReorderView() }

    func updateNSView(_ nsView: SpacesStripReorderView, context: Context) {
        nsView.slot = slot
        nsView.orderedSpaceIds = orderedSpaceIds
        nsView.visibleRange = visibleRange
        nsView.allowsReordering = allowsReordering
        nsView.onActivate = onActivate
        nsView.onDragBegan = onDragBegan
        nsView.onDragEnded = onDragEnded
        nsView.dragPreview = dragPreview
    }
}

final class SpacesStripReorderView: NSView {
    weak var slot: SpaceWindowSlot?
    var orderedSpaceIds: [String] = []
    var visibleRange: Range<Int> = 0..<0
    var allowsReordering = false
    var onActivate: (String) -> Void = { _ in }
    var onDragBegan: (String) -> Void = { _ in }
    var onDragEnded: (String, Bool) -> Void = { _, _ in }
    var dragPreview: (String) -> AnyView = { _ in AnyView(EmptyView()) }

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

    /// This surface overlays the pip row itself — inside the viewport's offset,
    /// outside its clip — so a slot is just its index on the row's uniform
    /// grid, with no scroll position to fold in. `visibleRange` is what keeps
    /// the clipped-away slots out of reach.
    private static let slotStride = SpacesStripView.stripItemWidth + SpacesStripView.stripSpacing

    private func slotIndex(atX x: CGFloat) -> Int? {
        guard x >= 0 else { return nil }
        let index = Int(x / Self.slotStride)
        guard index < orderedSpaceIds.count,
              x - CGFloat(index) * Self.slotStride <= SpacesStripView.stripItemWidth else {
            return nil
        }
        return index
    }

    private func slotRect(at index: Int) -> NSRect {
        NSRect(x: CGFloat(index) * Self.slotStride, y: 0,
               width: SpacesStripView.stripItemWidth, height: bounds.height)
    }

    private func claimableIndex(atX x: CGFloat) -> Int? {
        guard allowsReordering, let index = slotIndex(atX: x), visibleRange.contains(index) else {
            return nil
        }
        return index
    }

    // MARK: - Click-vs-drag ownership

    /// The main window sets `isMovableByWindowBackground`, and AppKit asks the
    /// view it hit-tests whether a drag there moves the window. Over a claimed
    /// pip that view is this one (TabItemView precedent for the pairing).
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    /// Claim left-mouse over reorderable pips only. Hover, right-clicks (the
    /// agent pip's context menu), the peeked half-pips' stand-ins, the "+" and
    /// "…" affordances and the read-only create-form strip all fall through to
    /// the SwiftUI row underneath. Drop-destination discovery does not consult
    /// `hitTest`, so returning nil never blocks an in-flight reorder drop.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil, isInsideViewport(point) else { return nil }
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return claimableIndex(atX: convert(point, from: superview).x) == nil ? nil : self
        default:
            return nil
        }
    }

    /// Whether `point` (in the superview's coordinates) falls inside the
    /// pip viewport's clip. This view spans the whole pip row, and the clip
    /// is SwiftUI's alone, so a slot past the clip can sit under the "+" or
    /// "…" beside it; `visibleRange` excludes those slots only for a window
    /// that slides by whole pips, not for the header's control-row row,
    /// which slides continuously. Strips outside a sidebar hosting view
    /// publish no viewport and keep the range check alone.
    private func isInsideViewport(_ point: NSPoint) -> Bool {
        guard let superview else { return true }
        var ancestor: NSView? = superview
        while let view = ancestor, !(view is SpacesStripHostingView) {
            ancestor = view.superview
        }
        guard let host = ancestor as? SpacesStripHostingView,
              let viewport = host.stripGeometry?.viewportFrame,
              !viewport.isEmpty else { return true }
        // The viewport frame is in the strip's root space, which matches the
        // hosting view's bounds; only x matters, and flipping leaves it alone.
        let x = superview.convert(point, to: host).x
        return x >= viewport.minX && x <= viewport.maxX
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        mouseDownPoint = local
        pressedIndex = claimableIndex(atX: local.x)
        hasCrossedHysteresis = false
        // A plain press switches at once, not on release: the press-to-
        // release of a click is 60–100 ms, which would all be dead time
        // before the switch's first frame. Same rule as tab rows
        // (`HoverableView.shouldClickOnMouseDown`): single click, no
        // modifiers; a drag past the hysteresis still reorders.
        activatedOnMouseDown = false
        if event.clickCount == 1,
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
                source.beginReorderDrag(spaceId: spaceId, at: index, with: event)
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
        // view can open a dragging session and whose SwiftUI row takes the
        // drop; the pip grid is the same in every strip, so the index and
        // the slot rect carry over.
        let source = (activatedOnMouseDown ? slot?.presentedSpacesStripReorderView() : nil) ?? self
        source.beginReorderDrag(spaceId: orderedSpaceIds[index], at: index, with: event)
    }

    /// The reorder surface inside `stripRow`'s SwiftUI hierarchy.
    static func first(in stripRow: NSView) -> SpacesStripReorderView? {
        if let view = stripRow as? SpacesStripReorderView { return view }
        for subview in stripRow.subviews {
            if let found = first(in: subview) { return found }
        }
        return nil
    }

    override func mouseUp(with event: NSEvent) {
        if !hasCrossedHysteresis, !activatedOnMouseDown,
           let index = pressedIndex,
           orderedSpaceIds.indices.contains(index),
           slotRect(at: index).contains(convert(event.locationInWindow, from: nil)) {
            onActivate(orderedSpaceIds[index])
        }
        mouseDownPoint = nil
        pressedIndex = nil
        hasCrossedHysteresis = false
        activatedOnMouseDown = false
        endPressContinuation()
    }

    // MARK: - Dragging session

    fileprivate func beginReorderDrag(spaceId: String, at index: Int, with event: NSEvent) {
        let item = NSPasteboardItem()
        // `SpaceRowDropDelegate` accepts `.text`; a string item is what
        // SwiftUI's own `NSItemProvider(object:)` vended before.
        item.setString(spaceId, forType: .string)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        draggingItem.setDraggingFrame(slotRect(at: index), contents: dragImage(for: spaceId))
        draggedSpaceId = spaceId
        // Publish the dragged id before the session opens: the first
        // `dropEntered` can land immediately, and it reads that id to decide
        // which gap to open.
        onDragBegan(spaceId)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    /// Renders the pip offscreen rather than snapshotting the live row, so the
    /// drag image carries neither the hover wash nor the active pip's glass
    /// chip — both of which sit behind the icon in the strip.
    private func dragImage(for spaceId: String) -> NSImage {
        let hosting = NSHostingView(rootView: dragPreview(spaceId))
        hosting.appearance = effectiveAppearance
        hosting.frame = NSRect(x: 0, y: 0,
                               width: SpacesStripView.stripItemWidth,
                               height: SpacesStripView.stripItemHeight)
        hosting.layoutSubtreeIfNeeded()
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return NSImage(size: hosting.bounds.size)
        }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let image = NSImage(size: hosting.bounds.size)
        image.addRepresentation(bitmap)
        return image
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

/// Drops the native Space-switcher menu anchored to a SwiftUI button when
/// `isPresented` flips true, then resets it. Lets the sidebar's "…" overflow
/// affordance show the same AppKit menu as the horizontal active-Space chip
/// (built by `AppController.populateSpaceSwitcherMenu`) instead of a SwiftUI
/// popover, so both layouts share one switcher UI.
private struct SpaceSwitcherMenuAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    /// Fills the menu just before it pops, so each caller chooses what it lists.
    let populate: (NSMenu) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard isPresented, !context.coordinator.isShowing else { return }
        context.coordinator.isShowing = true
        // Pop on the next runloop so the menu drops after this view update and
        // mutating `isPresented` happens outside it. `isShowing` guards against a
        // second update re-scheduling while the (modal) menu is open.
        DispatchQueue.main.async {
            defer {
                context.coordinator.isShowing = false
                isPresented = false
            }
            let menu = NSMenu()
            populate(menu)
            guard menu.numberOfItems > 0 else { return }
            let bottomLeading = NSPoint(
                x: nsView.bounds.minX,
                y: nsView.isFlipped ? nsView.bounds.maxY : nsView.bounds.minY
            )
            menu.popUp(positioning: nil, at: bottomLeading, in: nsView)
        }
    }

    final class Coordinator {
        var isShowing = false
    }
}

private struct SpacePickerRow: View {
    @ObservedObject var space: Space
    let isActive: Bool
    let isDeletable: Bool
    let showsIconAction: Bool
    /// False for Incognito Spaces, whose NAME is derived ("Incognito" /
    /// "Incognito N" — a rename would be a silent store no-op on their
    /// runtime-only ids). Themes stay editable everywhere; the contextual icon
    /// action is available when multiple Spaces exist. Both choices are kept
    /// outside SwiftData by `SpaceManager.changeIcon`/`setTheme`.
    var isRenamable: Bool = true
    let tint: Color
    let profileName: String
    let onActivate: () -> Void
    let onRename: () -> Void
    let onChangeIcon: (String) -> Void
    let onSetTheme: (String) -> Void
    let currentThemeId: () -> String
    let onDelete: () -> Void

    @State private var isHovering: Bool = false
    @State private var showsIconPicker: Bool = false

    /// Drives the Change-Theme picker with the Space's resolved theme id —
    /// every Space owns a theme, so the picker always has a concrete
    /// selection.
    private var themeSelection: Binding<String> {
        Binding(
            get: { currentThemeId() },
            set: { onSetTheme($0) }
        )
    }

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: 8) {
                SpaceIconView(
                    storedValue: space.iconName,
                    size: 13,
                    symbolWeight: .semibold,
                    tint: isActive ? Color.white : tint
                )
                Text(space.name)
                    .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(isActive ? Color.white : Color.primary)
                Spacer(minLength: 8)
                Text(profileName)
                    .font(.system(size: 11))
                    .foregroundStyle(isActive ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .popover(isPresented: $showsIconPicker, arrowEdge: .trailing) {
            IconPicker(
                selected: IconPickerSelection.fromStorageValue(space.iconName),
                showsGroups: true,
                onSelect: { selection in
                    showsIconPicker = false
                    onChangeIcon(selection.storageValue)
                }
            )
        }
        .contextMenu {
            if isRenamable {
                Button(NSLocalizedString("sidebar.spacesContextMenu.renameAction", value: "Rename\u{2026}", comment: "Spaces context menu - Rename Space action")) { onRename() }
            }
            if showsIconAction {
                Button(NSLocalizedString("sidebar.spacesContextMenu.changeIconAction", value: "Change Icon\u{2026}", comment: "Opens the icon/emoji picker for a Space")) {
                    showsIconPicker = true
                }
            }
            Menu(NSLocalizedString("sidebar.spacesContextMenu.themeSubmenuTitle", value: "Change Theme", comment: "Spaces context menu - Change Theme submenu title")) {
                Picker(NSLocalizedString("sidebar.spacesContextMenu.themePickerLabel", value: "Change Theme", comment: "Spaces context menu - Theme picker accessibility label"), selection: themeSelection) {
                    ForEach(ThemeManager.shared.orderedThemes, id: \.id) { theme in
                        Label {
                            Text(theme.name)
                        } icon: {
                            Image(nsImage: .themeColorSwatch(for: theme))
                                .renderingMode(.original)
                        }
                        .tag(theme.id)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            if isDeletable {
                Divider()
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Text(NSLocalizedString("sidebar.spacesContextMenu.deleteAction", value: "Delete", comment: "Destructive menu item"))
                }
            }
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        if isActive {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor)
                .padding(.horizontal, 6)
        } else if isHovering {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .padding(.horizontal, 6)
        } else {
            Color.clear
        }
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

/// Invisible SwiftUI ↔ AppKit bridge placed behind a pip. It reports the pip's
/// screen frame to `SpaceHoverTooltipController` and shows/hides the card as the
/// pip's hover state changes — without participating in event handling itself.
private struct SpaceTooltipAnchor: NSViewRepresentable {
    let isPresented: Bool
    let spaceId: String
    // Resolve profile/theme/shortcut content only when the panel is presented.
    // Every hidden session also owns a strip and receives selection updates.
    let card: () -> AnyView
    let controller: SpaceHoverTooltipController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller, spaceId: spaceId) }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.controller = controller
        context.coordinator.spaceId = spaceId
        guard isPresented, let window = nsView.window else {
            controller.dismiss(spaceId: spaceId)
            return
        }
        let rectInWindow = nsView.convert(nsView.bounds, to: nil)
        let screenRect = window.convertToScreen(rectInWindow)
        controller.present(spaceId: spaceId, card: card(), anchorScreenRect: screenRect, screen: window.screen)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        // The pip left the hierarchy (e.g. overflow recompute) while its card was
        // up; tear the card down so it can't linger.
        coordinator.controller.dismiss(spaceId: coordinator.spaceId)
    }

    final class Coordinator {
        var controller: SpaceHoverTooltipController
        var spaceId: String
        init(controller: SpaceHoverTooltipController, spaceId: String) {
            self.controller = controller
            self.spaceId = spaceId
        }
    }
}


/// Where a strip's hosting view is, for the strip's animation decisions.
/// Set by the sidebar that mounts the strip; nil (previews, the horizontal
/// chip) means "always on screen".
final class SpacesStripPresence {
    weak var view: NSView?

    /// On screen: in a window, not hidden, and not faded out by any ancestor
    /// (a band slide fades the entering sidebar's header to alpha 0 while
    /// its band slides in).
    var isOnScreen: Bool {
        guard let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return false }
        var ancestor: NSView? = view
        while let current = ancestor {
            if current.alphaValue <= 0 { return false }
            ancestor = current.superview
        }
        return true
    }
}

/// Places the Spaces strip's pip row in the sidebar header's control row:
/// flush right while every pip fits, otherwise centered on the middle pip of
/// the shared viewport window (the active pip, unless the user has scrolled)
/// but never past either end of the row. It reads the width layout gives it
/// on every pass, so the row slides continuously as the sidebar is resized,
/// without re-rendering the pips.
struct SpacesStripCenteringLayout: Layout {
    /// The centered pip's center, from the row's leading edge.
    var activeCenter: CGFloat

    /// A Space switch slides the row along with the selection chip.
    var animatableData: CGFloat {
        get { activeCenter }
        set { activeCenter = newValue }
    }

    /// The row's leading edge, from the viewport's.
    static func offset(rowWidth: CGFloat, viewportWidth: CGFloat, activeCenter: CGFloat) -> CGFloat {
        guard rowWidth > viewportWidth else { return viewportWidth - rowWidth }
        return min(0, max(viewportWidth - rowWidth, viewportWidth / 2 - activeCenter))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let row = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: proposal.width ?? row.width, height: row.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let row = subviews.first else { return }
        let size = row.sizeThatFits(.unspecified)
        let x = Self.offset(rowWidth: size.width, viewportWidth: bounds.width, activeCenter: activeCenter)
        row.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .leading,
                  proposal: ProposedViewSize(size))
    }
}

/// Positions the pip row inside the strip's viewport: by whole-pip window in
/// the strip's own row, or by `SpacesStripCenteringLayout` in the header's
/// control row.
private struct SpacesStripViewportPlacement: ViewModifier {
    let centeredOn: CGFloat?
    let offset: CGFloat
    let width: CGFloat?
    let fillsRow: Bool

    func body(content: Content) -> some View {
        if let centeredOn {
            SpacesStripCenteringLayout(activeCenter: centeredOn) { content }
                .frame(minWidth: 0, maxWidth: .infinity)
        } else {
            content
                .offset(x: offset)
                .frame(width: width, alignment: .leading)
                .frame(minWidth: 0, maxWidth: fillsRow ? .infinity : nil, alignment: .leading)
        }
    }
}

/// Limits the viewport's hit testing to its own frame, which `.clipped()`
/// does not. Only the control row needs it: the strip's own row turns hit
/// testing off for every pip outside its whole-pip window instead.
private struct SpacesStripViewportHitClip: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.contentShape(Rectangle())
        } else {
            content
        }
    }
}

/// The control row's viewport mask: fades each edge only while pips run
/// past it, so a row resting against an end never dims the pip there.
/// Animates `activeCenter` as `SpacesStripCenteringLayout` does, so the
/// fades follow the row through a Space switch instead of jumping to where
/// it lands.
private struct SpacesStripEdgeFadeMask: View, Animatable {
    var activeCenter: CGFloat
    let rowWidth: CGFloat
    let fadeWidth: CGFloat

    var animatableData: CGFloat {
        get { activeCenter }
        set { activeCenter = newValue }
    }

    var body: some View {
        GeometryReader { proxy in
            let x = SpacesStripCenteringLayout.offset(
                rowWidth: rowWidth, viewportWidth: proxy.size.width, activeCenter: activeCenter)
            HStack(spacing: 0) {
                if x < -0.5 {
                    LinearGradient(colors: [.clear, .black],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: fadeWidth)
                }
                Color.black
                if x + rowWidth > proxy.size.width + 0.5 {
                    LinearGradient(colors: [.black, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: fadeWidth)
                }
            }
        }
    }
}
