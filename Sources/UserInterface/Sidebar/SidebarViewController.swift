// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import SnapKit
import SwiftUI
import Combine

final class SpacesStripHostingView: ThemedHostingView {
    /// Converts wheel scrolling over the strip row into pip viewport steps for
    /// the hosted SpacesStripView (see SpacesStripWheelTracker), assigned by
    /// the controller that builds the strip. Vertical scrolling is consumed
    /// here so an overflowing row can be scrolled in place; horizontal
    /// trackpad gestures fall through to the sidebar controller's
    /// swipe-to-switch-Space handler up the responder chain.
    var wheelTracker: SpacesStripWheelTracker?

    /// The hosted strip's live pip/viewport geometry and chip-concealment
    /// flag, assigned by the controller that builds the strip (same wiring
    /// shape as `wheelTracker`). Nil only if a builder skips it — every
    /// flight entry point guards.
    var stripGeometry: SpacesStripGeometry?

    /// The stand-in chip currently flying, nil when idle. One flight at a
    /// time: a new begin sweeps the previous one first.
    private var chipFlightLayer: CALayer?
    /// The Space the live flight is heading for.
    private var chipFlightTargetId: String?

    /// Keep AppKit's window-background drag off the strip row. The main window
    /// sets `isMovableByWindowBackground = true`
    /// (`SpaceSessionController.swift`), which makes a mouse-drag over the
    /// row a window move unless the view AppKit hit-tests vetoes it.
    ///
    /// This veto works and is what AppKit consults — measured on macOS 15.6
    /// with a hit-test probe over the pips: `hitTest` lands on this view, it
    /// answers false, the window stays put and the drag events go on to be
    /// delivered to the application. It is NOT, however, what made pip
    /// reordering fail there. In the same run 375 left-drag events across the
    /// pips produced zero SwiftUI `.onDrag` calls: the gesture reached SwiftUI
    /// and SwiftUI declined it. `SpacesStripReorderSurface` owns the reorder
    /// drag for that reason, and carries its own veto for the pip slots it
    /// claims. The hit view's answer is the one that decides: every ancestor
    /// here — `BackdropContainerView`, `_NSSplitViewItemViewWrapper`,
    /// `NSThemeFrame` — returns true, and the window still stayed put.
    override var mouseDownCanMoveWindow: Bool { false }

    func place(in header: SidebarHeaderView, footer: SidebarSpacesStripFooter,
               position: SidebarSpaceStripPosition) {
        if position == .bottom {
            guard !footer.isActive else { return }
            cancelSpacesChipFlight()
            header.unmountSpaceSwitch()
            stripGeometry?.showsPagination = true
            footer.setActive(true)
        } else {
            guard superview !== header else { return }
            footer.setActive(false)
            stripGeometry?.showsPagination = false
            header.mountSpaceSwitch(self)
        }
    }

    /// The header hides the row while there is a single Space. Coming back,
    /// its width is unchanged, so no geometry change re-anchors the viewport;
    /// tell the strip instead.
    override var isHidden: Bool {
        didSet {
            if oldValue, !isHidden { stripGeometry?.revealed.send() }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if wheelTracker?.handle(event) == true { return }
        super.scrollWheel(with: event)
    }

    /// On macOS 14 the hosting view still claims hits while hidden, taking
    /// clicks from the sidebar buttons and traffic lights in its row.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if #unavailable(macOS 15), isHiddenOrHasHiddenAncestor {
            return nil
        }
        return super.hitTest(point)
    }

    /// Publish the new icon with the old selection before preparation can
    /// block the main thread. Layout alone does not submit its pixels.
    func prepareSpacesSelection(fromSpaceId: String, toSpaceId: String) {
        cancelSpacesChipFlight()
        stripGeometry?.pendingSelection = .init(source: fromSpaceId, target: toSpaceId)
        needsLayout = true
        layoutSubtreeIfNeeded()
        displayIfNeeded()
        CATransaction.flush()
    }

    /// Called on the band's animation clock, after the incoming rows exist.
    /// Overflow keeps the SwiftUI selection/viewport animation instead.
    func beginPreparedSpacesChipFlight(toSpaceId: String, pipCount: Int,
                                      duration: TimeInterval) {
        guard let pending = stripGeometry?.pendingSelection,
              pending.target == toSpaceId else { return }
        stripGeometry?.pendingSelection = nil
        _ = beginSpacesChipFlight(fromSpaceId: pending.source, toSpaceId: toSpaceId,
                                  pipCount: pipCount, duration: duration)
    }

    /// Flies the glass chip from the source pip to the target pip as an
    /// EXPLICIT Core Animation layer animation — the one animation kind that
    /// keeps playing in the render server while the main thread is blocked
    /// (the dormant session's tree bind, the spawn's createBrowser, the
    /// materialize rebuild; SwiftUI and NSAnimationContext view animations
    /// all freeze there). Started by the slot in the same runloop turn as
    /// the `activeSpaceId` flip, and the SwiftUI chip is concealed here, so
    /// one CATransaction commits the swap — no doubled and no missing chip
    /// frame, and no SwiftUI chip that has already moved for the flight to
    /// restart behind. The stand-in sweeps itself when it lands (the SwiftUI
    /// chip is at the target by then), or when a new flight begins.
    ///
    /// Returns false — with zero side effects — when the flight can't run
    /// (the `pipCount` pips overflow the row, no geometry published yet,
    /// either pip not wholly inside the viewport's clip frame, degenerate
    /// input); the strip then behaves exactly as it did before this
    /// feature existed.
    func beginSpacesChipFlight(fromSpaceId: String,
                               toSpaceId: String,
                               pipCount: Int,
                               duration: TimeInterval) -> Bool {
        guard let geometry = stripGeometry, !geometry.showsPagination, let hostLayer = layer else { return false }
        // Only a row that shows every pip holds still. An overflowing row
        // re-centers on the new pip and slides under the stand-in, which is
        // not part of it; the SwiftUI chip, which rides the row, keeps those
        // switches.
        guard SpacesStripView.allPipsFit(count: pipCount,
                                         availableWidth: geometry.rowWidth) else { return false }
        // A Space created in this same turn (a new Incognito Space) has no
        // pip laid out yet; lay the strip out now so its frame is published.
        if geometry.pipFrames[toSpaceId] == nil {
            layoutSubtreeIfNeeded()
        }
        // Eligibility first, sweep second: an ineligible begin must leave a
        // flight already on this strip untouched, or "returns false with
        // zero side effects" would hold only while no flight is live.
        guard let endpoints = Self.chipFlightEndpoints(
            fromSpaceId: fromSpaceId,
            toSpaceId: toSpaceId,
            pipFrames: geometry.pipFrames,
            viewportFrame: geometry.viewportFrame,
            duration: duration) else { return false }
        cancelSpacesChipFlight()
        chipFlightTargetId = toSpaceId
        let from = Self.chipLayerRect(endpoints.from, boundsHeight: bounds.height,
                                      isFlipped: isFlipped)
        let to = Self.chipLayerRect(endpoints.to, boundsHeight: bounds.height,
                                    isFlipped: isFlipped)
        var fill = NSColor(resource: .sidebarTabSelected).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = NSColor(resource: .sidebarTabSelected).cgColor
        }
        // The completion block covers the slide added inside this group:
        // it sweeps the stand-in once it lands, unless a newer flight has
        // replaced it.
        weak var landing: CALayer?
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, let landing, self.chipFlightLayer === landing else { return }
            self.cancelSpacesChipFlight()
        }
        let chip = Self.makeChipFlightLayer(from: from, to: to, duration: duration,
                                            fillColor: fill)
        landing = chip
        // Below the SwiftUI content, like the chip it stands in for — the
        // pips draw on top of it (zPosition < 0 sublayers composite under
        // the hosting view's SwiftUI layers; probed for the design).
        hostLayer.insertSublayer(chip, at: 0)
        CATransaction.commit()
        chipFlightLayer = chip
        geometry.isChipConcealed = true
        return true
    }

    /// Sweeps the stand-in and restores the SwiftUI chip. Idempotent — run
    /// when the flight lands and ahead of every new flight.
    func cancelSpacesChipFlight() {
        if stripGeometry?.pendingSelection != nil {
            stripGeometry?.pendingSelection = nil
        }
        chipFlightLayer?.removeFromSuperlayer()
        chipFlightLayer = nil
        chipFlightTargetId = nil
        if let geometry = stripGeometry, geometry.isChipConcealed {
            geometry.isChipConcealed = false
        }
    }

    /// Sweeps the flight only while it is still heading for `toSpaceId`:
    /// a switch that fails or is forced to settle drops its own stand-in,
    /// never the one a newer switch has started since.
    func cancelSpacesChipFlight(toSpaceId: String) {
        if stripGeometry?.pendingSelection?.target == toSpaceId {
            stripGeometry?.pendingSelection = nil
        }
        guard chipFlightTargetId == toSpaceId else { return }
        cancelSpacesChipFlight()
    }

    /// Resolves a flight's endpoints, or nil ("don't fly") unless both pips
    /// have published frames lying ENTIRELY inside the viewport's clip
    /// frame. The stand-in layer is not subject to SwiftUI's `.clipped()`,
    /// so flying to or from a pip in the overflow region would show a chip
    /// floating outside the row; those switches keep today's behavior.
    static func chipFlightEndpoints(
        fromSpaceId: String,
        toSpaceId: String,
        pipFrames: [String: CGRect],
        viewportFrame: CGRect,
        duration: TimeInterval
    ) -> (from: CGRect, to: CGRect)? {
        guard duration > 0,
              fromSpaceId != toSpaceId,
              !viewportFrame.isEmpty,
              let from = pipFrames[fromSpaceId],
              let to = pipFrames[toSpaceId],
              viewportFrame.contains(from),
              viewportFrame.contains(to) else { return nil }
        return (from, to)
    }

    /// A frame measured in the strip root's SwiftUI coordinate space as this
    /// view's layer frame. NSHostingView is flipped (probed for the design),
    /// so the rect passes through; the y-flip branch guards a framework
    /// change, not a live path.
    static func chipLayerRect(_ rect: CGRect, boundsHeight: CGFloat,
                              isFlipped: Bool) -> CGRect {
        guard !isFlipped else { return rect }
        return CGRect(x: rect.minX, y: boundsHeight - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// Builds the stand-in: the glass chip's look (8pt continuous corners,
    /// sidebar-tab-selected fill, the SwiftUI shadow's black 0.15 / radius 1
    /// / 1pt-down offset), with its MODEL geometry already at the target —
    /// the explicit animation plays the travel, and when CA removes it on
    /// completion the settled model shows. A model left at the source would
    /// snap the chip back mid-block the moment the animation expired.
    static func makeChipFlightLayer(from: CGRect, to: CGRect,
                                    duration: TimeInterval,
                                    fillColor: CGColor) -> CALayer {
        let chip = CALayer()
        chip.frame = to
        chip.backgroundColor = fillColor
        chip.cornerRadius = 8
        chip.cornerCurve = .continuous
        chip.shadowColor = NSColor.black.cgColor
        chip.shadowOpacity = 0.15
        chip.shadowRadius = 1
        chip.shadowOffset = CGSize(width: 0, height: 1)
        chip.zPosition = -1
        let slide = CABasicAnimation(keyPath: "position")
        slide.fromValue = CGPoint(x: from.midX, y: from.midY)
        slide.toValue = CGPoint(x: to.midX, y: to.midY)
        slide.duration = duration
        slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        chip.add(slide, forKey: "phiSpacesChipFlight")
        return chip
    }

    // Native AppKit tab groups can temporarily adjust titlebar/safe-area metrics
    // while their NSTabView/NSTabBar accessory is created or hidden. The Space
    // row is already positioned by SidebarHeaderView's fixed constraints, so its
    // SwiftUI content should ignore those transient safe-area changes.
    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override var safeAreaRect: NSRect {
        bounds
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

class SidebarViewController: NSViewController, BrowserThemeContextProviding {
    /// Hosted mode moves this view into the shell's sidebar column, whose
    /// host answers with the presented session's theme. Every Space's sidebar
    /// is resident there, so answer with this Space's own context — as the
    /// floating sidebar does — or rows built while it is hidden take the
    /// theme of the Space on screen.
    var providedBrowserThemeContext: BrowserThemeContext? { state.themeContext }
    private static let defaultFavoriteHeight: CGFloat = 0
    private static let pinnedHeightPersistenceThreshold: CGFloat = 20
    private static let pinnedHeightCacheKey = "Sidebar.pinnedTabsContainerHeight.v1"

    /// Main vertical stack view for the sidebar layout.
    private lazy var mainStackView: NSStackView = {
        let stackView = NSStackView()
        // Retain the backing tree across switches. Toggling the parent layer
        // rebuilds and redraws every row even when resident content is unchanged.
        stackView.wantsLayer = true
        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 0
        stackView.distribution = .fill
        return stackView
    }()
    
    private lazy var headerView = SidebarHeaderView(state: state)
    /// The share of the page card's edge shadow that falls on the sidebar.
    private var pageEdgeShadowOnRight = false
    private lazy var pageEdgeShadowView = PageCardEdgeShadowView(cardPosition: .beyondTrailingEdge)
    private lazy var pinnedTabViewController = PinnedTabViewController(state: state, hostVC: self)
    /// See `SidebarTabListViewController.beginDraggingPaneAsTab(_:event:)`.
    func beginDraggingPaneAsTab(_ tab: Tab, event: NSEvent) -> Bool {
        tabList.beginDraggingPaneAsTab(tab, event: event)
    }

    /// See `SidebarTabListViewController.paneExitRect(for:)`.
    func paneExitRect(for tab: Tab) -> CGRect? {
        tabList.paneExitRect(for: tab)
    }

    private lazy var tabList: SidebarTabListViewController = {
        let controller = SidebarTabListViewController(state: state, hostVC: self)
        controller.setCleanupButtonsVisible(false)
        return controller
    }()
    private var state: BrowserState
    private var mediaController: SidebarMediaController
    private var mediaCancellables = Set<AnyCancellable>()
    private var mediaSurface: SidebarMediaController.Surface { .init(session: state, kind: .docked) }

    func useMediaController(_ controller: SidebarMediaController) {
        guard mediaController !== controller else { return }
        mediaController.setActive(false, on: mediaSurface)
        mediaCancellables.removeAll()
        mediaController = controller
        guard isViewLoaded else { return }
        mediaPlayerView.setThemedContent(SidebarMediaPlayerView(controller: controller, surface: mediaSurface))
        mediaPlayerView.mediaController = controller
        bindMediaPresentation()
        updateMediaActivation()
    }
    // The player's own 3pt bottom inset plus this gap leaves 8pt above the footer.
    private let mediaPlayerFooterGap: CGFloat = 5
    private let mediaPlayerTopGap: CGFloat = 5
    /// Both cards reserve their full height below the scrollable tab list.
    private let bottomContentContainerView = NSView()
    private let mediaPlayerContainerView = NSView()
    private var mediaPlayerContainerHeightConstraint: Constraint?
    private var bottomContentFooterConstraint: Constraint?
    private var messageCardTopConstraint: Constraint?
    private var measuredMessageCardWidth: CGFloat = 0
    private lazy var mediaPlayerView: SidebarMediaHostingView = {
        let hosting = SidebarMediaHostingView(
            rootView: SidebarMediaPlayerView(controller: mediaController, surface: mediaSurface),
            themeSource: state.themeContext
        )
        hosting.subtreeThemeSource = state.themeContext
        hosting.mediaController = mediaController
        hosting.mediaSurface = mediaSurface
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        return hosting
    }()
    /// Guards one-time download manager binding (see `bindDownloadsManagerIfNeeded`).
    private var didBindDownloadsManager = false
    /// SwiftUI-backed bottom toolbar.
    private(set) lazy var bottomBarSwiftUI: SidebarBottomBarSwiftUIView = {
        let view = SidebarBottomBarSwiftUIView()
        view.onFeedbackTap = { [weak self] in
            self?.state.windowController?.showFeedbackWindow()
        }
        view.onBookmarkTap = { [weak self] in
            let url = "phi://bookmarks"
            self?.state.openTab(URLProcessor.processUserInput(url))
        }
        view.onChatTap = { [weak self] in
            guard let self else { return }
            // Defense in depth: chat entry should be hidden in placeholder
            // mode. Early-return if a stale tap reaches this handler.
            guard self.state.isInPlaceholderMode == false,
                  self.state.groupOverviewState == nil else {
                NSSound.beep()
                return
            }
            FeatureEntryAnalytics.capture(.chat, surface: .sidebar)
            self.state.toggleAIChat()
        }
        view.onCardEntryTap = { [weak self] in
            self?.showMessageCardTemporarily()
        }
        view.onMemoryTap = {
            guard let state = BrowserState.currentState() else { return }
            FeatureEntryAnalytics.capture(.memory, surface: .sidebar)
            state.createTab(
                "chrome://memory/memory.html",
                focusAfterCreate: true
            )
            FirstTimeActionTracker.capture(.memoryOpened)
        }
        view.onDownloadTap = {
            FeatureEntryAnalytics.capture(.download, surface: .sidebar)
        }
        return view
    }()
    
    /// Wraps the pinned tab controller so its height can be adjusted independently.
    private lazy var pinnedTabContainerView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()

    /// Per-Space tint painted behind the tab area — the active Space's
    /// `colorHex` fading from the top of the sidebar to clear at the bottom.
    /// During a vertical-layout Space switch this gradient ramps to the new
    /// color in step with the content-band push-in (see
    /// `SpaceManager.performVerticalSidebarPushIn`); because it sits behind
    /// `mainStackView` it shows through the band's transparent snapshot as it
    /// slides. Re-resolved when the slot's `activeSpaceId` changes or the
    /// underlying Space is recolored.
    private let spaceTintGradientLayer: CAGradientLayer = {
        let layer = CAGradientLayer()
        layer.startPoint = CGPoint(x: 0.5, y: 0)
        layer.endPoint = CGPoint(x: 0.5, y: 1)
        return layer
    }()

    private lazy var spaceTintBackgroundView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(spaceTintGradientLayer)
        return view
    }()
    
    /// Container above the bottom bar for transient notification content.
    private lazy var notificationContainerView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.isHidden = true
        return view
    }()
    
    /// Container above the bottom bar for message cards.
    private lazy var messageCardContainerView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()

    /// Latest message-card visibility requested by the manager. The create-Space
    /// overlay temporarily hides the hosted controls without discarding this
    /// state, then reapplies it when the sidebar content becomes interactive.
    private var shouldShowMessageCard = false

    /// Prewarmed content has no owner yet. Bind once the real session is
    /// attached; borrowing the key slot would route clicks to another shell.
    private var spacesStripSlot: SpaceWindowSlot? { state.windowController?.slot }
    private var spacesStripHostingView: SpacesStripHostingView?
    private let spacesStripFooter = SidebarSpacesStripFooter()

    private func updateSpaceStripPlacement() {
        if let strip = spacesStripHostingView, createSpaceOverlay == nil {
            let position: SidebarSpaceStripPosition = state.layoutMode.isTraditional
                ? .top : PhiPreferences.GeneralSettings.loadSidebarSpaceStripPosition()
            strip.place(in: headerView, footer: spacesStripFooter, position: position)
        }
        headerView.updateSpaceSwitchVisibility()
        spacesStripFooter.updateVisibility()
        updateHeaderHeight()
    }

    /// Follows the active Space of the slot this sidebar belongs to. Mirrors
    /// the SpacesStripView fallback chain so the gradient still resolves
    /// before SpaceSessionController has wired up its slot — a prewarmed
    /// spare is built before it has one — and re-binds once it has, since the
    /// key window's slot it fell back to may be another window's.
    private func bindSpaceTintToSlot() {
        let slot = state.windowController?.slot ?? SpaceManager.shared.keySlot
        guard slot !== spaceTintSlot || spaceTintCancellable == nil else { return }
        spaceTintSlot = slot
        spaceTintCancellable = slot?.$activeSpaceId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateSpaceTintGradient() }
    }
    private weak var spaceTintSlot: SpaceWindowSlot?
    private var spaceTintCancellable: AnyCancellable?

    func bindSpaceStripToSession() {
        bindSpaceTintToSlot()
        guard state.participatesInSpaces, spacesStripHostingView == nil,
              let slot = spacesStripSlot else { return }
        let wheelTracker = SpacesStripWheelTracker()
        let stripGeometry = SpacesStripGeometry()
        let presence = SpacesStripPresence()
        let hostingView = SpacesStripHostingView(
            rootView: SpacesStripView(
                manager: SpaceManager.shared,
                slot: slot,
                rowHeight: SpacesStripView.sidebarHeight,
                resolveOwnerController: { [weak state] in state?.windowController },
                wheelTracker: wheelTracker,
                stripGeometry: stripGeometry,
                presence: presence
            ),
            themeSource: state.themeContext
        )
        presence.view = hostingView
        hostingView.wheelTracker = wheelTracker
        hostingView.stripGeometry = stripGeometry
        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = []
        }
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        spacesStripHostingView = hostingView
        headerView.onSpaceSwitchPlacementChanged = { [weak self, weak stripGeometry] sitsInControlRow in
            // A row the header starts at the left keeps its own row's layout.
            stripGeometry?.sitsInControlRow = sitsInControlRow
                && self?.headerView.spaceSwitchAlignsLeading == false
            stripGeometry?.keepsAddButtonBesidePips = self?.headerView.spaceSwitchKeepsAddButtonBesidePips == true
            self?.updateHeaderHeight()
        }
        spacesStripRowView = hostingView
        spacesStripFooter.bind(slot: slot, resolveOwnerController: { [weak state] in state?.windowController })
        updateSpaceStripPlacement()
    }

    /// The Spaces strip row's AppKit view, resolved live by the slot's
    /// pointer-vs-row test (`SpaceWindowSlot.stripRowContainsPointer()`) so
    /// the geometry always comes from the window actually consulted. Set at
    /// mount; stays nil for incognito windows and for windows that resolve no
    /// slot (see `spacesStripSlot`), neither of which mounts the strip.
    private(set) weak var spacesStripRowView: NSView?

    /// Hosting controller for the sidebar message card view.
    private let messageCardPresentation = NotificationCardPresentation(isPresented: false)

    private lazy var messageCardHostingController: ThemedHostingController<NotificationMessageCardView> = {
        let hostingController = ThemedHostingController(
            rootView: NotificationMessageCardView(
                manager: NotificationCardManager.shared,
                layoutMode: .sidebar,
                presentation: messageCardPresentation,
                onRun: { [weak self] card in
                    NotificationCardManager.shared.accept(card) { conversationId in
                        await self?.state.showCardConversationInAIChatPanel(conversationId) ?? false
                    }
                },
                onDismiss: { _ in
                    NotificationCardManager.shared.hideCard()
                },
                onDelete: { card in
                    NotificationCardManager.shared.decide(card: card, decision: .reject)
                }
            ),
            themeSource: state.themeContext
        )
        if #available(macOS 13.0, *) {
            hostingController.sizingOptions = []
        }
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.setContentHuggingPriority(.required, for: .vertical)
        hostingController.view.setContentCompressionResistancePriority(.required, for: .vertical)
        return hostingController
    }()
    
    // MARK: - Private Properties
    
    private var cancellables = Set<AnyCancellable>()
    private var contentCancellables = Set<AnyCancellable>()
    private var mediaWindowVisibilityCancellables = Set<AnyCancellable>()
    private weak var mediaObservedWindow: NSWindow?
    private var headerHeightConstraint: Constraint?
    private var headerSpacerHeightConstraint: Constraint?
    private var pinnedTabsHeightConstraint: Constraint?
    private var bottomBarHeightConstraint: Constraint?
    private var mediaPlayerHeightConstraint: Constraint?
    private var messageCardHeightConstraint: Constraint?
    private var hasSetupObservers = false
    private var hasSetupConfigObserver = false
    private var isSidebarContentActive = false
    private var lastPersistedFavoriteHeight: CGFloat?
    private var sidebarTrackingArea: NSTrackingArea?
    private var touchTapObserver: TouchTapObserver?
    private var pointerMotionObserver: PointerMotionObserver?
    private weak var touchRevealedCell: SidebarCellView?

    
    init(browserState: BrowserState, mediaController: SidebarMediaController) {
        self.state = browserState
        self.mediaController = mediaController
        super.init(nibName: nil, bundle: nil)
    }

    /// Whether this sidebar paints its own vibrancy backdrop and tint. A
    /// hosted session's sidebar sits on the shell column's backdrop
    /// (`ShellSidebarHostViewController`) and paints none; a standalone
    /// window's sidebar paints its own. Set once by `MainSplitViewController`.
    var paintsOwnBackdrop = true {
        didSet {
            guard isViewLoaded else { return }
            setSpaceSwitchBackdropHidden(false)
        }
    }
    
    
    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    // MARK: - Lifecycle
    
    override func loadView() {
        let view = SidebarFileDropView(paintsBackdrop: paintsOwnBackdrop)
        view.onOpenFiles = { [weak self] urls in
            guard let self else { return false }
            for (index, url) in urls.enumerated() {
                self.state.createTab(url.absoluteString, focusAfterCreate: index == 0)
            }
            return true
        }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        view.addTrackingArea(trackingArea)
        sidebarTrackingArea = trackingArea
        self.view = view
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        lastPersistedFavoriteHeight = loadCachedFavoriteHeight()
        setupStackView()
        setupPageEdgeShadow()
        if !paintsOwnBackdrop {
            setSpaceSwitchBackdropHidden(false)
        }
        setupObserversIfNeeded()
        setupConfigObserverIfNeeded()
        updateHeaderHeight()
        updateChatButtonVisibility()
        updateMemoryButtonVisibility()
        updateSidebarContentActivation()
        updateSpaceTintGradient()
        touchTapObserver = TouchTapObserver(
            view: view,
            onTouchBegan: { [weak self] in self?.touchRevealedCell?.touchWillBegin() },
            onTap: { [weak self] location in self?.handleTouch(at: location) }
        )
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let cardWidth = messageCardContainerView.bounds.width
        if cardWidth > 0, abs(cardWidth - measuredMessageCardWidth) > 0.5 {
            updateMessageCardHeight()
        }
        // CAGradientLayer is a sublayer (not the host layer), so it doesn't
        // pick up the host view's autoresizing — sync the frame each pass.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spaceTintGradientLayer.frame = spaceTintBackgroundView.bounds
        CATransaction.commit()
        updateHoverControlsForCurrentMouseLocation()
        updateMediaActivation()
    }
    
    override func viewWillAppear() {
        super.viewWillAppear()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        bindDownloadsManagerIfNeeded()
        updateHoverControlsForCurrentMouseLocation()
        updateMediaActivation()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        // Minimizing also lands here; the sidebar itself stays open.
        updateMediaActivation()
        // A concealed Space's sidebar keeps its hover state for its next reveal.
        guard view.window == nil else { return }
        endTouchReveal()
        setHoverControlsVisible(false, animated: false)
    }

    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === sidebarTrackingArea else {
            super.mouseEntered(with: event)
            return
        }
        setHoverControlsVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === sidebarTrackingArea else {
            super.mouseExited(with: event)
            return
        }
        // A Space switch swapping sessions under a still pointer sends the
        // leaving sidebar an exit; keep its controls for its next reveal.
        guard !view.isHiddenOrHasHiddenAncestor, !isPointerInside, !isTouchRevealActive else { return }
        setHoverControlsVisible(false)
    }

    private func setHoverControlsVisible(_ visible: Bool, animated: Bool = true) {
        headerView.setAddressBarButtonsVisible(visible, animated: animated)
        tabList.setCleanupButtonsVisible(visible)
    }

    /// Snaps rather than fades: a sidebar coming on screen (a Space switch
    /// reveals the entering session's sidebar under the pointer) must show
    /// its controls as they already were, not fade them in from nothing.
    private func updateHoverControlsForCurrentMouseLocation() {
        // A concealed session's sidebar keeps its state until it shows again.
        guard !view.isHiddenOrHasHiddenAncestor, !isTouchRevealActive else { return }
        setHoverControlsVisible(isPointerInside, animated: false)
    }

    private var isPointerInside: Bool {
        guard let window = view.window else { return false }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return view.visibleRect.contains(point)
    }

    // MARK: - Touch

    private var isTouchRevealActive: Bool { pointerMotionObserver != nil }

    /// Touch has no hover, so a tap in the sidebar reveals the controls the
    /// pointer would: the sidebar's hover controls plus the tapped row's own.
    /// They stay until the pointer moves again or the sidebar leaves the
    /// window. A touch outside the sidebar is not observed: a direct-touch
    /// recognizer on an ancestor of the web content stops AppKit's
    /// touch-to-mouse emulation for Chromium.
    private func handleTouch(at locationInWindow: NSPoint) {
        guard let contentView = view.window?.contentView else { return }
        let cell = sidebarCell(at: locationInWindow)
        if touchRevealedCell !== cell {
            touchRevealedCell?.setTouchRevealed(false)
            touchRevealedCell = cell
        }
        // A reused cell drops its reveal; set it on every tap.
        cell?.setTouchRevealed(true)
        setHoverControlsVisible(true)

        if let pointerMotionObserver {
            pointerMotionObserver.noteTouch(at: locationInWindow)
        } else {
            pointerMotionObserver = PointerMotionObserver(
                view: contentView,
                touchLocationInWindow: locationInWindow
            ) { [weak self] in
                self?.endTouchReveal()
            }
        }
    }

    private func endTouchReveal() {
        touchRevealedCell?.setTouchRevealed(false)
        touchRevealedCell = nil
        pointerMotionObserver?.invalidate()
        pointerMotionObserver = nil
        updateHoverControlsForCurrentMouseLocation()
    }

    private func sidebarCell(at locationInWindow: NSPoint) -> SidebarCellView? {
        guard let superview = view.superview else { return nil }
        var candidate = view.hitTest(superview.convert(locationInWindow, from: nil))
        while let current = candidate, current !== view {
            if let cell = current as? SidebarCellView {
                return cell
            }
            candidate = current.superview
        }
        return nil
    }

    /// Binds the bottom bar's download button to the downloads manager exactly
    /// once. A window created minimized never runs `viewDidAppear` for this
    /// tree, so the restore-from-minimized path drives this explicitly; the
    /// guard keeps it idempotent across repeated deminiaturize.
    func bindDownloadsManagerIfNeeded() {
        guard !didBindDownloadsManager else { return }
        didBindDownloadsManager = true
        bottomBarSwiftUI.bindDownloadsManager(state.downloadsManager)
    }

    // MARK: - Swipe to switch Space

    /// Catches trackpad gestures anywhere in the sidebar that no subview
    /// consumed — the tab list's scroll view routes horizontal-dominant
    /// gestures up the chain (see OverlayScrollView.scrollWheel), and the
    /// remaining sidebar views don't scroll at all. A sideways swipe switches
    /// this window's active Space.
    override func scrollWheel(with event: NSEvent) {
        // While the create-Space overlay is up it covers the sidebar; a swipe
        // there must not switch out from under the form, so skip the
        // space-swipe tracker entirely and let the event scroll as usual.
        guard createSpaceOverlay == nil else {
            super.scrollWheel(with: event)
            return
        }
        guard state.participatesInSpaces,
              let slot = state.windowController?.slot,
              slot.handleSpaceSwipe(event) else {
            super.scrollWheel(with: event)
            return
        }
    }

    /// Mouse back/forward side buttons over the sidebar switch Space.
    /// Skipped while the create-Space overlay is up, like the swipe.
    func handleSideButtonSpaceSwitch(_ event: NSEvent) -> Bool {
        guard createSpaceOverlay == nil, let step = sideButtonSpaceStep(for: event) else { return false }
        return activateAdjacentSpace(by: step, state: state)
    }

    /// Update chat button visibility based on configuration and current tab's aiChatEnabled
    private func updateChatButtonVisibility() {
        let navigationAtTop = PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
        let overviewActive = state.groupOverviewState != nil
        let focusedAIChat = state.focusingTab?.aiChatEnabled ?? false
        // Outside overview, split chat is shared across the split's panes.
        // Keep the button visible while any pane has chat enabled.
        let companionAIChat = focusingTabSplitCompanions().contains { $0.aiChatEnabled }
        let aiChatEnabled = focusedAIChat || companionAIChat
        let phiAIEnabled = UserDefaults.standard.bool(forKey: PhiPreferences.AISettings.phiAIEnabled.rawValue)
        let chatSlotReserved = !navigationAtTop && !state.isIncognito && phiAIEnabled
            && PhiPreferences.GeneralSettings.sidebarBottomBarShowsChat.loadValue()
        let shouldHideChat = !chatSlotReserved || overviewActive || !aiChatEnabled
        bottomBarSwiftUI.setChatSlotReserved(chatSlotReserved)
        bottomBarSwiftUI.setChatHidden(shouldHideChat)
    }

    /// The other panes of the focused tab's split, in slot order; empty
    /// when the focused tab is not in a split.
    private func focusingTabSplitCompanions() -> [Tab] {
        guard let tab = state.focusingTab,
              let group = state.splitGroup(forTabId: tab.guid) else {
            return []
        }
        return group.otherTabIds(of: tab.guid).compactMap { id in
            state.tabs.first { $0.guid == id }
        }
    }

    /// Hide the AI memory button when Phi AI is disabled or in incognito mode.
    private func updateMemoryButtonVisibility() {
        let phiAIEnabled = UserDefaults.standard.bool(forKey: PhiPreferences.AISettings.phiAIEnabled.rawValue)
        let shouldHideMemory = state.isIncognito || !phiAIEnabled
        bottomBarSwiftUI.setMemoryHidden(shouldHideMemory)
    }

    /// Update header height based on configuration. The header now also hosts
    /// the Spaces switch (below the nav row, above the address bar), so both
    /// heights include room for that row — see `SidebarHeaderView.mountSpaceSwitch`.
    private func updateHeaderHeight() {
        let addressInSidebar = !PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
        // The Spaces switch row is only shown when the feature is on, the window
        // is not incognito (see `setupView`), and more than one Space exists
        // (see `SidebarHeaderView.updateSpaceSwitchVisibility`). Reserve its
        // height under the exact same condition, or the header would keep an
        // empty 32pt gap below the address bar for a row that isn't shown.
        let spacesEnabled = PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
            && state.participatesInSpaces
            && (SpaceManager.shared.spaces.count > 1 || headerView.forcesSpaceSwitchVisible)
        // Base = nav row (+ address bar in sidebar layouts). The Spaces switch
        // adds its band (see SidebarHeaderView.spaceSwitchBandHeight) only
        // while it is shown, so the header reclaims it when it is hidden.
        // Follow the control row's top offset so edge-to-edge changes keep
        // 3pt under the nav row, Space strip, or sidebar address bar.
        // The pinned band's top inset, or the spacer
        // while the band is empty, makes up the rest of the 8pt below (see
        // setupStackView).
        let base = headerView.controlRowTopOffset + (addressInSidebar ? 71 : 27)
        let spacesBandHeight = SidebarHeaderView.spaceSwitchBandHeight(addressInSidebar: addressInSidebar)
        // A row moved up into the control row adds no height of its own.
        let reservesSpacesBand = spacesEnabled
            && !spacesStripFooter.isActive
            && !headerView.spaceSwitchSitsInControlRow
        let headerHeight = base + (reservesSpacesBand ? spacesBandHeight : 0)
        headerHeightConstraint?.update(offset: headerHeight)
    }

    /// Observe configuration changes
    private func setupConfigObserverIfNeeded() {
        guard hasSetupConfigObserver == false else { return }
        hasSetupConfigObserver = true
        state.$isTranscriptDocked
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateHeaderHeight()
                self?.updatePageEdgeShadow()
            }
            .store(in: &cancellables)

        state.$isInFullScreenMode
            .merge(with: state.$isPageDeemphasizedForPeek)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePageEdgeShadow() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePageEdgeShadow()
                self?.updateChatButtonVisibility()
                self?.updateMemoryButtonVisibility()
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)

        // The Spaces switch row hides while only one Space exists, so its
        // visibility (and the header height that reserves its 32pt) must also
        // re-resolve when Spaces are created or deleted — those arrive via the
        // manager's published list, not UserDefaults.
        SpaceManager.shared.$spaces
            .map(\.count)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Setup

    /// Above every sidebar subview, along the trailing edge the
    /// edge-to-edge page card meets.
    private func setupPageEdgeShadow() {
        view.addSubview(pageEdgeShadowView)
        pageEdgeShadowView.snp.makeConstraints { make in
            make.top.bottom.trailing.equalToSuperview()
            make.width.equalTo(PageCardEdgeShadowView.shadowRadius * 4)
        }
        updatePageEdgeShadow()
    }

    private func updatePageEdgeShadow() {
        let layout = WebContentLayout(browserState: state)
        // An open Peek fades the page behind it; its card casts no shadow then.
        pageEdgeShadowView.isHidden = !layout.showsContentShadow || state.isPageDeemphasizedForPeek
        pageEdgeShadowView.cornerRadius = layout.containerCornerRadius
        let right = SidebarPosition.isOnRight
        if right != pageEdgeShadowOnRight {
            pageEdgeShadowOnRight = right
            pageEdgeShadowView.snp.remakeConstraints { make in
                make.top.bottom.equalToSuperview()
                if right { make.left.equalToSuperview() } else { make.right.equalToSuperview() }
                make.width.equalTo(PageCardEdgeShadowView.shadowRadius * 4)
            }
            pageEdgeShadowView.needsLayout = true
        }
    }

    private func setupStackView() {
        // Added before mainStackView so it stays behind every stack item.
        // The root's backdrop always sits at the very back
        // (`BackdropContainerView`), so the tint sits between the theme
        // fill (below) and the content stack (above).
        view.addSubview(spaceTintBackgroundView)
        spaceTintBackgroundView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        view.addSubview(mainStackView)
        mainStackView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        
        mainStackView.addArrangedSubview(headerView)
        headerView.snp.makeConstraints { make in
            headerHeightConstraint = make.height.equalTo(73).constraint
            make.leading.trailing.equalToSuperview()
        }
        
        updateHeaderHeight()

        // The pinned band carries its own gaps (see PinnedTabViewController),
        // so this spacer opens only while the band is empty: with the
        // header's 3 pt under its last row and the tab list's 2 pt row inset,
        // 3 pt here puts the first row 8 pt under that row.
        let initialPinnedHeight = state.isIncognito ? 0 : loadCachedFavoriteHeight()
        let headerSpacer = NSView()
        headerSpacer.snp.makeConstraints { make in
            headerSpacerHeightConstraint = make.height.equalTo(initialPinnedHeight > 0 ? 0 : 3).constraint
        }
        mainStackView.addArrangedSubview(headerSpacer)

        // The pinned-tab (favorites) band is a per-profile feature with no
        // meaning in an incognito session, which has no favorites. Skip mounting
        // it entirely so the tab list and its "+ New Tab" row sit directly below
        // the address bar instead of under an empty reserved band (matching how
        // the Spaces strip / AI chat / memory are suppressed for incognito).
        if !state.isIncognito {
            setupFavoriteContainer()
            mainStackView.addArrangedSubview(pinnedTabContainerView)
            pinnedTabContainerView.snp.makeConstraints { make in
                make.leading.trailing.equalToSuperview()
                pinnedTabsHeightConstraint = make.height.equalTo(initialPinnedHeight).constraint
            }
        }

        // The Spaces switch is mounted at the TOP of the sidebar — inside the
        // header, below the nav row and above the address bar — rather than
        // here in the tab band, so it reads as the top-most per-Space control
        // and scrolls its label vertically on switch (see SpacesStripView).
        // It remains a child hosting controller of this VC for theming; only
        // its view lives in the header.
        //
        // Standalone incognito windows have no Spaces: an off-the-record
        // session outside a slot is a single ephemeral context, so skip
        // mounting entirely (matching how AI chat and memory are suppressed
        // above); not mounting leaves the header's address bar pinned directly
        // under the nav row and avoids spinning up a SpaceWindowSlot. The
        // Incognito Space's window DOES mount the strip — it lives in a
        // slot and the strip is how the user switches back out of it.
        //
        // A window that resolves no slot skips the strip for the same reason
        // said the other way round: there is nothing to bind it to, and
        // minting a binding-only slot strands the registry (see
        // `spacesStripSlot`). Shadow windows are the reachable case — they
        // pass `participatesInSpaces` and build this sidebar even though they
        // never appear on screen.
        bindSpaceStripToSession()

        tabList.enableContextMenuClickRouting()
        mainStackView.addArrangedSubview(tabList.view)
        tabList.view.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }
        tabList.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        tabList.view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        
        let tabListSpacer = createSpacer(height: 3)
        mainStackView.addArrangedSubview(tabListSpacer)
        
        mainStackView.addArrangedSubview(notificationContainerView)
        notificationContainerView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.height.equalTo(0)
        }
        
        mainStackView.addArrangedSubview(bottomContentContainerView)
        bottomContentContainerView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }
        setupMessageCardContainer()
        bottomContentContainerView.addSubview(messageCardContainerView)
        messageCardContainerView.snp.makeConstraints { make in
            make.top.equalToSuperview()
            make.leading.trailing.equalToSuperview().inset(8)
            messageCardHeightConstraint = make.height.equalTo(0).constraint
        }
        bottomContentContainerView.addSubview(mediaPlayerContainerView)
        mediaPlayerContainerView.snp.makeConstraints { make in
            make.top.equalTo(messageCardContainerView.snp.bottom)
            make.leading.trailing.equalToSuperview()
            bottomContentFooterConstraint = make.bottom.equalToSuperview().constraint
            mediaPlayerContainerHeightConstraint = make.height.equalTo(0).constraint
        }

        bindMediaPresentation()
        
        mainStackView.addArrangedSubview(spacesStripFooter)
        spacesStripFooter.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }

        mainStackView.addArrangedSubview(bottomBarSwiftUI)
        bottomBarSwiftUI.contextMenu = tabList.blankAreaContextMenu
        bottomBarSwiftUI.snp.makeConstraints { make in
            bottomBarHeightConstraint = make.height.equalTo(SidebarBottomBarState.singleRowHeight).constraint
            make.leading.trailing.equalToSuperview()
        }

        bottomBarSwiftUI.onHeightChange = { [weak self] newHeight in
            self?.updateBottomBarHeight(newHeight)
        }

        let bottomSpacer = createSpacer(height: 8)
        mainStackView.addArrangedSubview(bottomSpacer)
    }
    
    private func setupFavoriteContainer() {
        pinnedTabViewController.enableContextMenuClickRouting()
        pinnedTabContainerView.addSubview(pinnedTabViewController.view)
        pinnedTabViewController.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }
    
    private func setupMessageCardContainer() {
        messageCardContainerView.addSubview(messageCardHostingController.view)
        messageCardHostingController.view.isHidden = true
        messageCardHostingController.view.snp.makeConstraints { make in
            messageCardTopConstraint = make.top.equalToSuperview().constraint
            make.leading.trailing.bottom.equalToSuperview()
        }
    }
    
    private func createSpacer(height: CGFloat) -> NSView {
        let spacer = NSView()
        spacer.snp.makeConstraints { make in
            make.height.equalTo(height)
        }
        return spacer
    }
    
    // MARK: - Observers

    private func setupObserversIfNeeded() {
        guard hasSetupObservers == false else { return }
        hasSetupObservers = true
        setupObservers(state)
    }
    
    private func setupObservers(_ state: BrowserState) {
        state.sidebarCollapsedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] collapsed in
                self?.updateMediaActivation()
                // Folders toggled in the floating sidebar while this one was collapsed.
                if !collapsed { self?.tabList.applyBookmarkExpandedFlags() }
            }
            .store(in: &cancellables)

        state.$layoutMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSidebarContentActivation()
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)
        
        state.$focusingTab
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tab in
                self?.observeFocusingTabAIChatEnabled(tab)
                self?.updateChatButtonVisibility()
            }
            .store(in: &cancellables)

        // Split membership controls whether we treat the partner's
        // aiChatEnabled as a fallback for the button. Rebind the partner
        // observer and refresh on every splits change so the button reacts
        // when a tab joins or leaves a split.
        state.$splits
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.observeFocusingTabAIChatEnabled(self.state.focusingTab)
                self.updateChatButtonVisibility()
            }
            .store(in: &cancellables)

        state.$groupOverviewState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateChatButtonVisibility()
            }
            .store(in: &cancellables)

        NotificationCardManager.shared.shouldShowInSidebar
            .receive(on: DispatchQueue.main)
            .sink { [weak self] shouldShow in
                self?.updateMessageCardVisibility(shouldShow: shouldShow)
            }
            .store(in: &cancellables)
        
        // Re-measure whenever the shown card can change size: paging, a new card,
        // or a card replaced in place (a working card's progress or its result).
        Publishers.Merge(
            NotificationCardManager.shared.$currentIndex.map { _ in () },
            NotificationCardManager.shared.$allCards.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            if NotificationCardManager.shared.currentCard != nil {
                self?.updateMessageCardHeight()
            }
        }
        .store(in: &cancellables)

        bindSpaceTintToSlot()

        SpaceManager.shared.$spaces
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateSpaceTintGradient() }
            .store(in: &cancellables)
    }

    /// Recompute the tint gradient from the active Space's `colorHex` and
    /// cross-fade to it over the layout's swap-animation duration (see
    /// `PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration`).
    /// Initial paint before any prior colors are set is forced instant —
    /// animating from nothing to the first colors causes a visible flash.
    private func updateSpaceTintGradient() {
        // A vertical Space-switch push-in drives the tint ramp explicitly via
        // `rampSpaceTint`; the slot-observation that calls this fires a runloop
        // later and would otherwise remove that in-flight ramp (snapping the
        // background to the target color). Defer to the explicit ramp while it
        // runs.
        guard !isRampingSpaceTint else { return }
        let slot = state.windowController?.slot ?? SpaceManager.shared.keySlot
        let spaceId = slot?.activeSpaceId
        let colorHex: String?
        if let spaceId,
           let space = SpaceManager.shared.spaces.first(where: { $0.spaceId == spaceId }) {
            colorHex = space.colorHex
        } else {
            colorHex = nil
        }
        let newColors = spaceTintColors(forHex: colorHex)
        let oldColors = spaceTintGradientLayer.colors as? [CGColor]
        let duration = PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()

        guard let oldColors, duration > 0 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            spaceTintGradientLayer.colors = newColors
            CATransaction.commit()
            return
        }

        // Drive the cross-fade with an explicit CABasicAnimation so the
        // duration is exactly the configured value rather than the default
        // implicit-action timing (~0.25s) that CAGradientLayer would otherwise
        // use. Model value is set first with actions disabled so the explicit
        // animation is the only thing the user sees.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spaceTintGradientLayer.colors = newColors
        CATransaction.commit()

        spaceTintGradientLayer.removeAnimation(forKey: "spaceTintColors")
        let animation = CABasicAnimation(keyPath: "colors")
        animation.fromValue = oldColors
        animation.toValue = newColors
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.isRemovedOnCompletion = true
        spaceTintGradientLayer.add(animation, forKey: "spaceTintColors")
    }

    /// The two-stop tint colors for a Space `colorHex`.
    ///
    /// The per-Space tint is disabled so the sidebar keeps its pre-Spaces
    /// appearance (plain visual-effect material, no colored wash). Always
    /// returns clear; switch the stops back to the active color at 22% alpha
    /// fading to transparent to re-enable it.
    private func spaceTintColors(forHex hex: String?) -> [CGColor] {
        return [NSColor.clear.cgColor, NSColor.clear.cgColor]
    }

    // MARK: - Space-switch push-in support

    /// True while `rampSpaceTint` owns the tint animation, so the
    /// slot-observation update (`updateSpaceTintGradient`) doesn't clobber it.
    private var isRampingSpaceTint = false
    private var tintRampTimer: Timer?

    /// Ramps the tint gradient from `fromHex` to `toHex` over `duration`, in
    /// lockstep with the push-in slide, so the background visibly transitions
    /// from the source Space's color to the target's *during* the slide rather
    /// than jumping at the end.
    ///
    /// Driven by a per-frame timer that sets the gradient's MODEL color each
    /// tick. A plain `CABasicAnimation` only updates the layer's presentation
    /// value, which the host `NSVisualEffectView` snaps back to the model when
    /// it re-composites its material — so the interpolation was never visible.
    /// Writing the model each frame (the same approach the horizontal window
    /// slide uses) is immune to that. `.common` run-loop mode keeps it ticking
    /// during modal tracking.
    func rampSpaceTint(fromHex: String?, toHex: String?, duration: TimeInterval) {
        tintRampTimer?.invalidate()
        tintRampTimer = nil
        spaceTintGradientLayer.removeAnimation(forKey: "spaceTintColors")

        let from = (fromHex.map { NSColor(hexString: $0) } ?? .clear).usingColorSpace(.sRGB) ?? .clear
        let to = (toHex.map { NSColor(hexString: $0) } ?? .clear).usingColorSpace(.sRGB) ?? .clear

        guard duration > 0 else {
            setSpaceTintBase(to)
            return
        }

        isRampingSpaceTint = true
        setSpaceTintBase(from)
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let progress = min(1.0, (CACurrentMediaTime() - start) / duration)
            let eased: CGFloat = progress < 0.5
                ? 2 * progress * progress
                : 1 - pow(-2 * progress + 2, 2) / 2
            self.setSpaceTintBase(self.lerpColor(from, to, eased))
            if progress >= 1.0 {
                t.invalidate()
                self.tintRampTimer = nil
                self.isRampingSpaceTint = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tintRampTimer = timer
    }

    /// Sets the gradient model to the two-stop tint for `base` with implicit
    /// animation disabled (the timer supplies the motion).
    ///
    /// The per-Space tint is disabled to preserve the pre-Spaces sidebar look,
    /// so this always paints clear regardless of `base`; restore the 0.22/0
    /// alpha stops here (and in `spaceTintColors`) to bring the wash back.
    private func setSpaceTintBase(_ base: NSColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spaceTintGradientLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.clear.cgColor
        ]
        CATransaction.commit()
    }

    private func lerpColor(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        NSColor(
            srgbRed: a.redComponent + (b.redComponent - a.redComponent) * t,
            green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
            blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t,
            alpha: a.alphaComponent + (b.alphaComponent - a.alphaComponent) * t
        )
    }

    private func shouldActivateSidebarContent() -> Bool { state.layoutMode != .comfortable }

    private func updateSidebarContentActivation() {
        let shouldActivate = shouldActivateSidebarContent()
        updateMediaActivation(for: shouldActivate)
        guard shouldActivate != isSidebarContentActive else { return }
        isSidebarContentActive = shouldActivate

        contentCancellables.removeAll()
        // Incognito windows don't mount the pinned-tab band (see `setupView`),
        // so leave its controller dormant and skip the favorite-height
        // observation that drives the band's layout.
        if !state.isIncognito {
            pinnedTabViewController.setActive(shouldActivate)
        }
        tabList.setActive(shouldActivate)

        guard shouldActivate, !state.isIncognito else { return }

        pinnedTabViewController.$contentHeight
            .combineLatest(state.$isDraggingTab, pinnedTabViewController.$isEmptyDropZoneRevealed)
            .debounce(for: .seconds(0.01), scheduler: DispatchQueue.main)
            .sink { [weak self] newHeight, draggingTab, _ in
                self?.updateFavoriteHeight(newHeight, isDragging: draggingTab)
            }
            .store(in: &contentCancellables)

        // Restore-transaction signal: synchronous by design (no receive(on:),
        // mirroring TabSectionController), so the pinned band is formed and
        // its height applied before `frontRestoredWindowOnSnapshotApplied`
        // reveals the window later in this same main-thread turn. The
        // debounced `$contentHeight` pipeline above re-delivers the same
        // height a beat later, which `updateFavoriteHeight` absorbs.
        state.restoredWindowTransactionSignal
            .sink { [weak self] in
                guard let self else { return }
                self.pinnedTabViewController.formRestoredContentNow()
                self.updateFavoriteHeight(self.pinnedTabViewController.contentHeight,
                                          isDragging: self.state.isDraggingTab)
            }
            .store(in: &contentCancellables)

        updateFavoriteHeight(pinnedTabViewController.contentHeight, isDragging: state.isDraggingTab)
    }

    func updateMediaActivation(for layoutActive: Bool? = nil) {
        observeMediaWindowVisibilityIfNeeded()
        let window = view.window
        let active = (layoutActive ?? isSidebarContentActive)
            && !state.sidebarCollapsed
            && !isCreateSpaceCoveredContentSuppressed
            && window != nil
            && !view.isHiddenOrHasHiddenAncestor
        let onScreen = window?.isVisible == true && window?.isMiniaturized == false
            && window?.occlusionState.contains(.visible) == true
        mediaController.setActive(active, on: mediaSurface, onScreen: onScreen)
    }

    private func observeMediaWindowVisibilityIfNeeded() {
        guard mediaObservedWindow !== view.window else { return }
        mediaWindowVisibilityCancellables.removeAll()
        mediaObservedWindow = view.window
        guard let window = view.window else { return }
        for name in [NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification,
                     NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateMediaActivation() }
                .store(in: &mediaWindowVisibilityCancellables)
        }
    }
    
    /// Subscription for the current focusing tab's `aiChatEnabled` state.
    private var focusingTabAIChatEnabledCancellable: AnyCancellable?
    /// Subscription for the focused tab's split-partner `aiChatEnabled` state,
    /// rebuilt whenever the focused tab or split membership changes.
    private var focusingTabPartnerAIChatEnabledCancellables = Set<AnyCancellable>()

    /// Observe `aiChatEnabled` on the current focusing tab.
    private func observeFocusingTabAIChatEnabled(_ tab: Tab?) {
        focusingTabAIChatEnabledCancellable?.cancel()
        focusingTabAIChatEnabledCancellable = nil
        focusingTabPartnerAIChatEnabledCancellables.removeAll()

        guard let tab else { return }

        focusingTabAIChatEnabledCancellable = tab.$aiChatEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateChatButtonVisibility()
            }

        // Every other pane of the focused tab's split: the chat button stays
        // while any pane has chat enabled.
        for partner in focusingTabSplitCompanions() {
            partner.$aiChatEnabled
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateChatButtonVisibility()
                }
                .store(in: &focusingTabPartnerAIChatEnabledCancellables)
        }
    }
    
    // MARK: - Update Methods
    
    private func updateFavoriteHeight(_ newHeight: CGFloat, isDragging: Bool = false) {
        let clampedHeight: CGFloat
        if newHeight < 20 && pinnedTabViewController.isEmptyDropZoneRevealed {
            clampedHeight = 100
        } else {
            clampedHeight = newHeight
        }

        pinnedTabsHeightConstraint?.update(offset: clampedHeight)
        headerSpacerHeightConstraint?.update(offset: clampedHeight > 0 ? 0 : 3)
        view.layoutSubtreeIfNeeded()
        persistFavoriteHeightIfNeeded(clampedHeight, isDragging: isDragging)
    }

    private func loadCachedFavoriteHeight() -> CGFloat {
        let cached = UserDefaults.standard.double(forKey: Self.pinnedHeightCacheKey)
        guard cached > 0 else { return Self.defaultFavoriteHeight }
        return CGFloat(cached)
    }

    private func persistFavoriteHeightIfNeeded(_ height: CGFloat, isDragging: Bool) {
        guard isDragging == false else { return }
        guard height >= Self.pinnedHeightPersistenceThreshold else { return }
        if let lastPersistedFavoriteHeight, abs(lastPersistedFavoriteHeight - height) < 0.5 {
            return
        }
        lastPersistedFavoriteHeight = height
        UserDefaults.standard.set(Double(height), forKey: Self.pinnedHeightCacheKey)
    }
    
    /// Update the bottom toolbar height.
    private func updateBottomBarHeight(_ newHeight: CGFloat) {
        bottomBarHeightConstraint?.update(offset: newHeight)
        
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.allowsImplicitAnimation = true
            view.layoutSubtreeIfNeeded()
        }
    }

    private func bindMediaPresentation() {
        mediaCancellables.removeAll()
        mediaController.$item
            .combineLatest(mediaController.$isExpanded, mediaController.$isRevalidating)
            .combineLatest(mediaController.$isSourceVisible.combineLatest(mediaController.$isDismissed))
            .combineLatest(mediaController.$isEnabled, mediaController.$isVolumeExpanded)
            .map { state, enabled, volumeExpanded in
                let (presentation, visibility) = state
                let (item, expanded, revalidating) = presentation
                let (sourceVisible, dismissed) = visibility
                return !enabled || item == nil || revalidating
                    || sourceVisible || dismissed
                    ? CGFloat(0) : (expanded ? 124 : 38) + (volumeExpanded ? 34 : 0)
            }
            // Keep resident cards ready and collapse transient hide/show updates into one layout.
            .debounce(for: .zero, scheduler: DispatchQueue.main)
            .removeDuplicates()
            .sink { [weak self] height in self?.updateMediaPlayerHeight(height) }
            .store(in: &mediaCancellables)
    }

    private func updateBottomContentFooterGap() {
        // The player already provides 8pt below its visible surface.
        // Reserve the same gap here when the notification is the last card.
        let gap: CGFloat = shouldShowMessageCard && mediaPlayerHeightConstraint == nil ? 8 : 0
        bottomContentFooterConstraint?.update(offset: -gap)
    }

    private func updateMediaPlayerHeight(_ height: CGFloat) {
        if height == 0 {
            mediaPlayerView.cancelHeightAnimation()
            mediaPlayerHeightConstraint?.deactivate()
            mediaPlayerView.removeFromSuperview()
            mediaPlayerHeightConstraint = nil
            mediaPlayerContainerHeightConstraint?.update(offset: 0)
            updateBottomContentFooterGap()
            view.layoutSubtreeIfNeeded()
            return
        }
        if mediaPlayerHeightConstraint == nil {
            mediaPlayerContainerView.addSubview(mediaPlayerView)
            mediaPlayerView.snp.makeConstraints { make in
                make.leading.trailing.equalToSuperview()
                make.bottom.equalToSuperview().offset(-mediaPlayerFooterGap)
                mediaPlayerHeightConstraint = make.height.equalTo(height).constraint
            }
            mediaPlayerContainerHeightConstraint?.update(offset: height + mediaPlayerTopGap + mediaPlayerFooterGap)
            updateBottomContentFooterGap()
            view.layoutSubtreeIfNeeded()
        } else {
            view.layoutSubtreeIfNeeded()
            mediaPlayerView.animateHeight(to: height) { [weak self] currentHeight in
                guard let self else { return }
                self.mediaPlayerHeightConstraint?.update(offset: currentHeight)
                self.mediaPlayerContainerHeightConstraint?.update(offset: currentHeight + self.mediaPlayerTopGap + self.mediaPlayerFooterGap)
                self.view.layoutSubtreeIfNeeded()
            }
        }
    }
    
    /// Maximum sidebar message-card height.
    private let messageCardMaxHeight: CGFloat = 200
    
    /// Update message-card visibility from `NotificationCardManager.shouldShowInSidebar`.
    private func updateMessageCardVisibility(shouldShow: Bool, animated: Bool = false) {
        shouldShowMessageCard = shouldShow
        updateBottomContentFooterGap()
        guard !isCreateSpaceCoveredContentSuppressed else {
            messageCardPresentation.isPresented = false
            messageCardHostingController.view.isHidden = true
            return
        }
        guard shouldShow else {
            hideMessageCard(animated: animated)
            return
        }
        
        // Show container before updating height
        messageCardContainerView.isHidden = false
        messageCardHostingController.view.isHidden = false
        messageCardPresentation.isPresented = true
        view.layoutSubtreeIfNeeded()
        
        updateMessageCardHeight(animated: animated)
    }
    
    /// Hide the sidebar message card.
    private func hideMessageCard(animated: Bool) {
        messageCardTopConstraint?.update(offset: 0)
        messageCardHeightConstraint?.update(offset: 0)
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                context.allowsImplicitAnimation = true
                view.layoutSubtreeIfNeeded()
            }) { [weak self] in
                self?.messageCardPresentation.isPresented = false
                self?.messageCardHostingController.view.isHidden = true
            }
        } else {
            view.layoutSubtreeIfNeeded()
            messageCardPresentation.isPresented = false
            messageCardHostingController.view.isHidden = true
        }
    }
    
    /// Recalculate the message-card height.
    private func updateMessageCardHeight(animated: Bool = false) {
        guard !messageCardHostingController.view.isHidden else { return }
        
        let availableWidth = messageCardContainerView.bounds.width
        guard availableWidth > 0 else { return }
        measuredMessageCardWidth = availableWidth
        let targetSize = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
        let fittingSize = messageCardHostingController.sizeThatFits(in: targetSize)
        let fittingHeight = fittingSize.height > 0 ? fittingSize.height : messageCardHostingController.view.fittingSize.height
        let cardHeight = min(fittingHeight, messageCardMaxHeight)
        
        // The rotated notification backplate extends above the front card.
        // Reserve that decoration inside the container rather than over tab rows.
        let topInset: CGFloat = 12
        messageCardTopConstraint?.update(offset: topInset)
        messageCardHeightConstraint?.update(offset: cardHeight + topInset)
        
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.allowsImplicitAnimation = true
                view.layoutSubtreeIfNeeded()
            }
        } else {
            view.layoutSubtreeIfNeeded()
        }
    }
    
    /// Temporarily show the message card even when popup mode is muted.
    private func showMessageCardTemporarily(animated: Bool = false) {
        NotificationCardManager.shared.showManually(for: .sidebar)
    }
    
    // MARK: - Public Methods
    
    /// Show a view in the notification container.
    func showNotificationView(_ view: NSView, height: CGFloat) {
        notificationContainerView.subviews.forEach { $0.removeFromSuperview() }
        
        notificationContainerView.addSubview(view)
        view.isHidden = isCreateSpaceCoveredContentSuppressed
        view.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(NSEdgeInsets(top: 0, left: 10, bottom: 2, right: 0))
        }
        
        notificationContainerView.snp.updateConstraints { make in
            make.height.equalTo(height)
        }
        
        notificationContainerView.alphaValue = 0
        notificationContainerView.isHidden = false
        
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            context.allowsImplicitAnimation = true
            notificationContainerView.animator().alphaValue = 1
            self.view.layoutSubtreeIfNeeded()
        }
    }
    
    /// Hide the notification container.
    func hideNotificationView(animated: Bool = true) {
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.3
                context.allowsImplicitAnimation = true
                notificationContainerView.animator().alphaValue = 0
                notificationContainerView.snp.updateConstraints { make in
                    make.height.equalTo(0)
                }
                self.view.layoutSubtreeIfNeeded()
            }) { [weak self] in
                self?.notificationContainerView.subviews.forEach { $0.removeFromSuperview() }
            }
        } else {
            notificationContainerView.alphaValue = 0
            notificationContainerView.snp.updateConstraints { make in
                make.height.equalTo(0)
            }
            notificationContainerView.subviews.forEach { $0.removeFromSuperview() }
        }
    }

    // MARK: - Create Space Overlay

    /// Inline "Create a Space" form filling the sidebar in vertical layouts.
    /// The horizontal layout routes to a floating window instead — the choice
    /// is made in `CreateSpacePanel.requestCreation`.
    private var createSpaceOverlay: ThemedHostingController<CreateSpacePanel>?
    /// Themed backdrop painted behind the create-Space form so it matches the
    /// active Space's sidebar — same visual-effect recipe as the sidebar root
    /// (`loadView`), resolved against this window's theme context.
    private var createSpaceOverlayBackdrop: ColoredVisualEffectView?
    /// The header band's matching floor while the form is up — same recipe as
    /// the backdrop, mounted under the header content so the nav row and strip
    /// keep the same composite shade as the form region (see the mount site in
    /// `showCreateSpaceOverlay` for why the shades otherwise differ).
    private var createSpaceOverlayHeaderBackdrop: ColoredVisualEffectView?
    /// `NSTrackingArea` callbacks ignore sibling hit testing, so the covered
    /// sidebar subtrees must leave the tracking system while the form is up.
    private var isCreateSpaceCoveredContentSuppressed = false

    func showCreateSpaceOverlay(initialProfileId: String?) {
        // A successful create retains the source theme until activation
        // finishes. Do not start another preview session during that handoff.
        guard createSpaceOverlay == nil,
              themeBeforeCreateSpacePreview == nil else { return }
        view.window?.customTooltipController.dismissAll()
        let panel = CreateSpacePanel(
            style: .sidebar,
            manager: .shared,
            profileManager: .shared,
            initialProfileId: initialProfileId,
            initialThemeId: state.themeContext.currentTheme.id,
            afterSpaceId: state.spaceId
        ) { [weak self] restorePreviewTheme in
            self?.dismissCreateSpaceOverlay(
                restorePreviewTheme: restorePreviewTheme
            )
        } onThemeSelectionChange: { [weak self] theme in
            self?.previewCreateSpaceOverlayTheme(theme)
        } onCreatedSpaceActivationFinished: { [weak self] in
            self?.restoreCreateSpacePreviewTheme()
        } onIconSelectionChange: { [weak self] selection in
            self?.spacesStripSlot?.creatingSpaceIconValue = selection.storageValue
        }
        // Keep the Spaces icon row visible above the form while creating. Force
        // it on even with a single Space and reserve its header height before
        // the overlay anchors so the strip's frame is settled.
        headerView.forcesSpaceSwitchVisible = true
        updateHeaderHeight()
        view.layoutSubtreeIfNeeded()
        // Only the header strip anchors the form. A footer strip would
        // leave no room below it, so in that mode the form covers the sidebar.
        let stripRow = spacesStripRowView
        let anchorsBelowStrip = stripRow?.superview === headerView && stripRow?.isHidden == false

        // Match the current Space's sidebar background (color + opacity) by
        // reusing the sidebar root's visual-effect recipe; the form hosting
        // view above is transparent so this shows through. User theme changes
        // preview through the same window-scoped context.
        //
        // Must blend within the window, not behind it: behind-window material
        // is composited by WindowServer and leaves this region transparent in
        // the window's own backing store, and screen captures (ScreenCaptureKit
        // ignores window alpha) resolve it against the concealed sibling Space
        // window stacked behind — the background Space showed through the form
        // in recordings. Within-window frosts the sidebar content this sheet
        // covers and renders entirely in-process, so captures match the screen.
        let backdrop = ColoredVisualEffectView()
        backdrop.usesThemePalette = true
        backdrop.paletteCoordinateView = view
        backdrop.themedBackgroundColor = .windowOverlayBackground
        backdrop.material = .fullScreenUI
        backdrop.blendingMode = .withinWindow
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdrop)
        backdrop.snp.makeConstraints { make in
            make.leading.trailing.bottom.equalToSuperview()
            if anchorsBelowStrip, let stripRow {
                make.top.equalTo(stripRow.snp.bottom)
            } else {
                make.top.equalToSuperview()
            }
        }

        // The backdrop stacks a second within-window material over the
        // sidebar root — a composite shade the root alone doesn't reach.
        // Fine under the form, but the header band above the strip kept the
        // root's bare shade, so the form region read as a differently
        // colored rectangle. Floor the header band with the same recipe,
        // slid UNDER the header content (the nav row and strip stay
        // visible), fading in with the swipe so the whole sidebar lands on
        // the one stacked shade.
        var headerBackdrop: ColoredVisualEffectView?
        if anchorsBelowStrip, let stripRow {
            let piece = ColoredVisualEffectView()
            piece.usesThemePalette = true
            piece.paletteCoordinateView = view
            piece.themedBackgroundColor = .windowOverlayBackground
            piece.material = .fullScreenUI
            piece.blendingMode = .withinWindow
            piece.translatesAutoresizingMaskIntoConstraints = false
            piece.alphaValue = 0
            view.addSubview(piece, positioned: .below, relativeTo: mainStackView)
            piece.snp.makeConstraints { make in
                make.leading.trailing.top.equalToSuperview()
                make.bottom.equalTo(stripRow.snp.bottom)
            }
            headerBackdrop = piece
        }

        let host = ThemedHostingController(rootView: panel, themeSource: state.themeContext)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        // Fill the sidebar at its current width — never let the form's intrinsic
        // size (the icon grid is wider than a narrow sidebar) push the sidebar
        // wider while creating a Space.
        if #available(macOS 13.0, *) {
            host.sizingOptions = []
        }
        addChild(host)
        view.addSubview(host.view)
        host.view.snp.makeConstraints { make in
            make.leading.trailing.bottom.equalToSuperview()
            if anchorsBelowStrip, let stripRow {
                make.top.equalTo(stripRow.snp.bottom)
            } else {
                make.top.equalToSuperview()
            }
        }
        createSpaceOverlay = host
        createSpaceOverlayBackdrop = backdrop
        createSpaceOverlayHeaderBackdrop = headerBackdrop
        themeBeforeCreateSpacePreview = state.themeContext.currentTheme
        // Keep the visible strip read-only while creating so a pip click cannot
        // switch the form's window away.
        spacesStripSlot?.isCreatingSpace = true
        // Present with the Space-switch swipe rather than a fade: the current
        // band pushes left and the form arrives from the right — creating
        // reads as traveling to a new Space, not a sheet over this one. The
        // overlay's constraints resolve first so the slide starts from its
        // settled frame. The header floor fades in over the same clock, so
        // the header and the arriving form converge on one shade together.
        view.layoutSubtreeIfNeeded()
        runCreateSpaceOverlaySwipe(
            entering: true,
            overlayViews: [backdrop, host.view]
        ) { [weak self] in
            guard let self, self.createSpaceOverlay != nil else { return }
            self.setCreateSpaceCoveredContentSuppressed(true)
        }
        if let headerBackdrop {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()
                headerBackdrop.animator().alphaValue = 1
            }
        }
    }

    /// The active Space theme inherited when the form opened. Theme selection
    /// previews are restored on cancel, after the new target fronts, or when
    /// activation fails.
    private var themeBeforeCreateSpacePreview: Theme?

    private func previewCreateSpaceOverlayTheme(_ theme: Theme) {
        guard createSpaceOverlay != nil else { return }
        state.themeContext.setTheme(theme)
    }

    func dismissCreateSpaceOverlay(restorePreviewTheme: Bool = true) {
        guard let host = createSpaceOverlay else { return }
        let backdrop = createSpaceOverlayBackdrop
        let headerBackdrop = createSpaceOverlayHeaderBackdrop
        createSpaceOverlay = nil
        createSpaceOverlayBackdrop = nil
        createSpaceOverlayHeaderBackdrop = nil
        setCreateSpaceCoveredContentSuppressed(false)
        if restorePreviewTheme {
            restoreCreateSpacePreviewTheme()
        }
        spacesStripSlot?.isCreatingSpace = false
        spacesStripSlot?.creatingSpaceIconValue = nil
        // Release forced visibility. Normal Space-count rules take over again.
        headerView.forcesSpaceSwitchVisible = false
        updateSpaceStripPlacement()
        let teardown = {
            host.view.removeFromSuperview()
            host.removeFromParent()
            backdrop?.removeFromSuperview()
            headerBackdrop?.removeFromSuperview()
        }
        if restorePreviewTheme {
            // Cancel / failure: swipe back to the Space the form came from —
            // the form leaves to the right and the band it displaced returns.
            // `restoreCreateSpacePreviewTheme` above already snapped the band
            // to its resting state; that happens under the still-covering
            // overlay, so the return slide below is the first visible motion.
            // The header floor fades out on the same clock, returning the
            // header to the root's bare shade with the rest of the sidebar.
            if let headerBackdrop {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()
                    headerBackdrop.animator().alphaValue = 0
                }
            }
            runCreateSpaceOverlaySwipe(entering: false,
                                       overlayViews: [backdrop, host.view].compactMap { $0 },
                                       completion: teardown)
        } else {
            // Successful create: the new Space's window presents instantly
            // over this one (the form already played the arrival — see
            // `CreateSpacePanel.create`'s `animated: false` activation), so
            // this fade and the band's hidden state resolve off screen. The
            // band restores in `restoreCreateSpacePreviewTheme` once
            // activation settles, keeping this window intact for its next
            // turn as the visible Space.
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                context.allowsImplicitAnimation = true
                host.view.animator().alphaValue = 0
                backdrop?.animator().alphaValue = 0
                headerBackdrop?.animator().alphaValue = 0
            }, completionHandler: teardown)
        }
    }

    /// Keeps every covered sidebar surface out of AppKit's hover/help tracking
    /// while retaining its outer layout container for the create-form swipe.
    private func setCreateSpaceCoveredContentSuppressed(_ suppressed: Bool) {
        guard isCreateSpaceCoveredContentSuppressed != suppressed else { return }
        isCreateSpaceCoveredContentSuppressed = suppressed
        updateMediaActivation()

        if suppressed {
            view.window?.customTooltipController.dismissAll()
        }
        if pinnedTabViewController.isViewLoaded,
           pinnedTabViewController.view.superview != nil {
            pinnedTabViewController.setCreateSpaceOverlayInteractionSuppressed(suppressed)
        }
        tabList.setCreateSpaceOverlayInteractionSuppressed(suppressed)
        bottomBarSwiftUI.setCreateSpaceOverlayInteractionSuppressed(suppressed)
        notificationContainerView.subviews.forEach { $0.isHidden = suppressed }

        if suppressed {
            messageCardPresentation.isPresented = false
            messageCardHostingController.view.isHidden = true
        } else {
            updateMessageCardVisibility(shouldShow: shouldShowMessageCard)
        }
    }

    /// Restores the source Space only after it is hidden behind the activated
    /// target. Activation failures call the same path while the source remains
    /// visible, so the preview can never become its lasting theme.
    private func restoreCreateSpacePreviewTheme() {
        // Band backstop for the create-form swipe: clears the forwards-filled
        // slide-out and re-shows the band. Runs behind the fronted target on
        // success, immediately on activation failure (the source sidebar must
        // not stay blank), and under the overlay on cancel — never visibly.
        restoreCreateSpaceSwipeBandState()
        guard let savedTheme = themeBeforeCreateSpacePreview else { return }
        themeBeforeCreateSpacePreview = nil
        state.themeContext.setTheme(savedTheme)
    }

    // MARK: - Create-Space swipe

    /// CA-animation key for the create-form swipe's band slide.
    private static let createSpaceSwipeAnimationKey = "createSpaceOverlaySwipe"

    /// Slides the create-Space overlay in from the right while the per-Space
    /// content band pushes left (`entering: true`), or the reverse on cancel —
    /// the same distance, duration and curve as the Space-switch push-in, so
    /// the form reads as an adjacent (new) Space. Layer animations only: the
    /// overlay's constraints already pin its resting frame, and the band views
    /// belong to the stack, so neither is moved in the model.
    private func runCreateSpaceOverlaySwipe(entering: Bool,
                                            overlayViews: [NSView],
                                            completion: (() -> Void)? = nil) {
        let width = view.bounds.width
        let duration = PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()
        guard width > 0, duration > 0 else {
            if entering {
                setSwitchBandContentHidden(true)
            } else {
                restoreCreateSpaceSwipeBandState()
            }
            completion?()
            return
        }

        // Clip the slide to the sidebar so the moving band reveals background
        // instead of poking over the web content — same dance as the swipe
        // edge bounce; restored when the slide settles.
        let container = spaceSwitchBandContainer
        container.wantsLayer = true
        let priorMasksToBounds = container.layer?.masksToBounds ?? false
        container.layer?.masksToBounds = true

        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak container] in
            container?.layer?.masksToBounds = priorMasksToBounds
            guard let self else {
                completion?()
                return
            }
            if entering, self.createSpaceOverlay != nil {
                // Swap the forwards-filled hold for the model alpha, then drop
                // the animation — committed together, so the band never
                // flashes back in between. Guarded on the form still being up:
                // a cancel within the slide has already restored the band (and
                // holds its own return animation under the same key), which
                // this late completion must not undo.
                self.setSwitchBandContentHidden(true)
                for bandView in self.spaceSwitchBandViews {
                    bandView.layer?.removeAnimation(forKey: Self.createSpaceSwipeAnimationKey)
                }
            }
            completion?()
        }
        for bandView in spaceSwitchBandViews {
            bandView.wantsLayer = true
            guard let layer = bandView.layer else { continue }
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = entering ? 0 : -width
            slide.toValue = entering ? -width : 0
            slide.duration = duration
            slide.timingFunction = timing
            if entering {
                // Hold the band off screen past the animation's end; the
                // completion above swaps the hold for the model alpha before
                // removing it, so the band never flashes back in between.
                slide.fillMode = .forwards
                slide.isRemovedOnCompletion = false
            }
            layer.add(slide, forKey: Self.createSpaceSwipeAnimationKey)
        }
        for overlayView in overlayViews {
            overlayView.wantsLayer = true
            guard let layer = overlayView.layer else { continue }
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = entering ? width : 0
            slide.toValue = entering ? 0 : width
            slide.duration = duration
            slide.timingFunction = timing
            if !entering {
                // Hold the leaving form off screen until the completion tears
                // it down.
                slide.fillMode = .forwards
                slide.isRemovedOnCompletion = false
            }
            layer.add(slide, forKey: Self.createSpaceSwipeAnimationKey)
        }
        CATransaction.commit()
    }

    /// Clears the swipe's forwards-filled band slide and re-shows the band
    /// content. Instant — every caller runs it while the band is not visible
    /// (see `restoreCreateSpacePreviewTheme`).
    private func restoreCreateSpaceSwipeBandState() {
        for bandView in spaceSwitchBandViews {
            bandView.layer?.removeAnimation(forKey: Self.createSpaceSwipeAnimationKey)
        }
        setSwitchBandContentHidden(false)
    }
}

// MARK: - SpaceSwitchBandSurface

extension SidebarViewController: SpaceSwitchBandSurface {
    // The Spaces switch is independent of the moving content band in either
    // placement. Only the pinned strip and tab list slide between Spaces.
    var spaceSwitchBandViews: [NSView] { [pinnedTabContainerView, tabList.view] }
    var spaceSwitchPinnedStrip: NSView { pinnedTabContainerView }
    var spaceSwitchBandContainer: NSView { mainStackView }

    func prepareSpaceSwitchBand(timing: SpaceSwitchTiming? = nil) {
        timing?.mark("sidebar.content_activation.begin")
        loadViewIfNeeded()
        updateSidebarContentActivation()
        timing?.mark("sidebar.content_activation.end")
        if !state.isIncognito {
            pinnedTabViewController.formRestoredContentNow()
            updateFavoriteHeight(pinnedTabViewController.contentHeight, isDragging: state.isDraggingTab)
        }
        timing?.mark("sidebar.pinned_items.end")
        tabList.prepareSpaceSwitchBand(timing: timing)
        view.layoutSubtreeIfNeeded()
        timing?.mark("sidebar.layout.end")
        view.displayIfNeeded()
        timing?.mark("sidebar.display.end")
    }

    func setSpaceSwitchBackdropHidden(_ hidden: Bool) {
        (view as? BackdropContainerView)?.paintsBackdrop = !hidden && paintsOwnBackdrop
        spaceTintBackgroundView.isHidden = hidden || !paintsOwnBackdrop
    }
}

extension SidebarViewController {
    /// See `SidebarTabListViewController.scrollOffset`.
    var tabListScrollOffset: NSPoint {
        get { tabList.scrollOffset }
        set { tabList.scrollOffset = newValue }
    }
}
