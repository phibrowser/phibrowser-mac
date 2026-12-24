// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit
import SwiftUI

/// Container for managing multiple WebContentViewController instances (one per tab)
/// Also manages the global topBarView (TabStrip) for traditional layout mode
class WebContentContainerViewController: NSViewController {
    weak var browserState: BrowserState?
    private var cancellables = Set<AnyCancellable>()
    private var isSubscriptionsSetup = false
    
    /// Tab identifier -> WebContentViewController mapping
    private var webContentControllers: [String: WebContentViewController] = [:]
    
    /// Currently focused tab identifier
    private var currentTabIdentifier: String?
    
    /// Whether a tab has been mounted here yet; the first mount is the cold
    /// one (see `switchToWebContentController`).
    private var hasMountedTab = false
    /// Called with the controller being mounted, right before the mount
    /// decides whether its content joins the window in this turn.
    var willMountControllerForTesting: ((WebContentViewController) -> Void)?

    /// Currently displayed WebContentViewController
    /// Hands keyboard focus to the presented tab. Hosted-window mode calls
    /// this after a Space switch installs the session's view tree: the
    /// leaving session's first responder left the window with its views, and
    /// the tab would otherwise stay unfocused until the next click. See
    /// `WebContentViewController.restoreFocusAfterPresentation`.
    func restoreFocusAfterPresentation() {
        currentWebContentController?.restoreFocusAfterPresentation()
    }

    /// Hands keyboard focus to the presented page, as after the extension
    /// side panel closes. The floating sidebar calls this when it hides over
    /// a fullscreen page.
    func focusWebContent() {
        currentWebContentController?.focusWebContent()
    }

    /// Hosted mode: the session's tree is about to be hidden or removed.
    /// See `WebContentViewController.collapseContentFullscreenForConcealment`.
    func collapseContentFullscreenForConcealment() {
        for controller in webContentControllers.values {
            controller.collapseContentFullscreenForConcealment()
        }
    }

    private weak var currentWebContentController: WebContentViewController? {
        didSet {
            guard currentWebContentController !== oldValue else { return }
            bindCurrentHeaderPageColorPresentation()
            bindCurrentPageFrameBackground()
        }
    }
    private var currentHeaderPageColorCancellable: AnyCancellable?
    private var currentPageFrameBackgroundCancellable: AnyCancellable?

    /// The visible tab's web-content panel size, or nil when nothing is
    /// mounted (placeholder mode, window still restoring). See
    /// `WebContentViewController.webPanelSize`.
    var currentWebPanelSize: CGSize? { currentWebContentController?.webPanelSize }

    /// The visible tab's rounded page card, or nil when nothing is mounted.
    /// The Reader overlay panel sizes itself to this — the container's own
    /// view also spans the window margins and the tab strip, which the card
    /// excludes. See `WebContentViewController.pageCardView`.
    var currentPageCardView: NSView? { currentWebContentController?.pageCardView }

    /// The visible tab's header row, shown or not; nil when nothing is
    /// mounted. Its frame changes when the layout shows or hides it.
    var currentHeaderRowView: NSView? { currentWebContentController?.headerRowView }

    /// Whether the layout shows `header` (Balanced and Comfortable do,
    /// Performance keeps navigation in the sidebar). A Peek stays below a
    /// shown row and leaves it at full strength, so the row's controls — the
    /// extensions among them — keep working while the Peek is up.
    static func isHeaderRowShown(_ header: NSView) -> Bool {
        !header.isHiddenOrHasHiddenAncestor && header.frame.height > 0
    }

    private var pendingPageMount: (tabId: Int, completion: (NSView) -> Void)?

    /// Fires once a tab's page is mounted and laid out. The Peek panel comes
    /// back on the same focus change as this mount and can be laid out before
    /// it, with no card to size against when the previous tab just closed.
    var onPageMounted: (() -> Void)?

    /// Page overlays hand off a live WebContents only after its destination
    /// host is mounted and laid out in the same window.
    func whenPageIsMounted(tabId: Int, perform completion: @escaping (NSView) -> Void) {
        if let controller = currentWebContentController,
           controller.associatedTab?.guid == tabId, controller.webPanelView.window != nil {
            completion(controller.webPanelView)
        } else {
            pendingPageMount = (tabId, completion)
        }
    }

    func cancelPageMountWait(tabId: Int) {
        if pendingPageMount?.tabId == tabId { pendingPageMount = nil }
    }

    private var isPeekBackgroundDeemphasized = false
    /// How long the page takes to scale and fade behind a Peek, and back.
    static let peekBackgroundTransitionDuration: TimeInterval = 0.2

    /// Animate the common ancestor of the page chrome and Chromium content
    /// surface. Transforming only the page card would leave surface-backed
    /// web content at full size. Page overlays are siblings of this container.
    func setPeekBackgroundDeemphasized(_ deemphasized: Bool, animated: Bool) {
        guard isPeekBackgroundDeemphasized != deemphasized else { return }
        isPeekBackgroundDeemphasized = deemphasized
        if deemphasized || !animated {
            browserState?.isPageDeemphasizedForPeek = deemphasized
        } else {
            // The card's edge shadow returns once the page has scaled back
            // onto that edge, not while it is still in flight.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.peekBackgroundTransitionDuration) { [weak self] in
                guard let self, !self.isPeekBackgroundDeemphasized else { return }
                self.browserState?.isPageDeemphasizedForPeek = false
            }
        }
        updatePeekBackgroundPresentation(animated: animated)
    }

    /// Dims everything but the header row. A view cannot be brighter than a
    /// faded ancestor, so with a header to spare the 50% moves from the
    /// container's opacity into this mask: `pageDim` carries it everywhere
    /// and `headerHole` restores the row.
    private final class PeekBackgroundDimMask: CALayer {
        let pageDim = CALayer()
        let headerHole = CALayer()

        override init() {
            super.init()
            pageDim.backgroundColor = NSColor.black.cgColor
            headerHole.backgroundColor = NSColor.black.cgColor
            addSublayer(pageDim)
            addSublayer(headerHole)
        }

        override init(layer: Any) {
            super.init(layer: layer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    /// Re-fits the dim to the current geometry (the header row can appear,
    /// go or move without this controller's own view laying out).
    func refreshPeekBackgroundPresentation() {
        guard isPeekBackgroundDeemphasized else { return }
        updatePeekBackgroundPresentation(animated: false)
    }

    private func updatePeekBackgroundPresentation(animated: Bool) {
        guard let layer = contentContainer.layer else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let headerRect: CGRect? = isPeekBackgroundDeemphasized
            ? currentHeaderRowView.flatMap { header in
                Self.isHeaderRowShown(header) ? header.convert(header.bounds, to: contentContainer) : nil
            }
            : nil
        // The shrink would slide a shown header out from under the pointer:
        // hit testing ignores layer transforms.
        let scale: CGFloat = isPeekBackgroundDeemphasized && !reduceMotion && headerRect == nil ? 0.99 : 1
        let dim: Float = isPeekBackgroundDeemphasized ? 0.5 : 1
        let cardRect = currentPageCardView.map { $0.convert($0.bounds, to: contentContainer) }
            ?? contentContainer.bounds
        // AppKit backing layers need not anchor at (0.5, 0.5). Compensate
        // without changing their anchor or Auto Layout's page geometry.
        let center = CGPoint(x: cardRect.midX, y: cardRect.midY)
        let anchor = CGPoint(x: layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x,
                             y: layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y)
        let transform = CATransform3DScale(
            CATransform3DMakeTranslation((center.x - anchor.x) * (1 - scale),
                                        (center.y - anchor.y) * (1 - scale), 0),
            scale, scale, 1)

        let mask = layer.mask as? PeekBackgroundDimMask
        // With a header to spare the mask dims; otherwise the container's
        // own opacity does, as it also does on the way back out of a mask.
        let containerOpacity: CGFloat = headerRect == nil ? CGFloat(dim) : 1
        let maskIsCurrent: Bool
        if let headerRect {
            maskIsCurrent = mask != nil && mask?.frame == layer.bounds
                && mask?.headerHole.frame == headerRect && mask?.pageDim.opacity == dim
        } else {
            maskIsCurrent = mask == nil
        }
        guard !CATransform3DEqualToTransform(layer.transform, transform)
                || contentContainer.alphaValue != containerOpacity
                || !maskIsCurrent else { return }

        let fromTransform = layer.presentation()?.transform ?? layer.transform
        // Whichever of the two carried the dim until now.
        let fromDim = mask.map { $0.pageDim.presentation()?.opacity ?? $0.pageDim.opacity }
            ?? layer.presentation()?.opacity ?? Float(contentContainer.alphaValue)
        layer.removeAnimation(forKey: "phiPeekBackgroundScale")
        layer.removeAnimation(forKey: "phiPeekBackgroundFade")
        mask?.pageDim.removeAnimation(forKey: "phiPeekBackgroundFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = transform
        contentContainer.alphaValue = containerOpacity
        let timing = CAMediaTimingFunction(name: .easeOut)
        func fade(_ target: CALayer, from: Float, to: Float) {
            guard animated, from != to else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = to
            fade.duration = Self.peekBackgroundTransitionDuration
            fade.timingFunction = timing
            target.add(fade, forKey: "phiPeekBackgroundFade")
        }
        if let headerRect {
            let dimMask = mask ?? PeekBackgroundDimMask()
            dimMask.frame = layer.bounds
            dimMask.pageDim.frame = dimMask.bounds
            dimMask.headerHole.frame = headerRect
            dimMask.pageDim.opacity = dim
            if layer.mask !== dimMask { layer.mask = dimMask }
            fade(dimMask.pageDim, from: fromDim, to: dim)
        } else if let mask, animated, !isPeekBackgroundDeemphasized {
            // Fade back inside the mask, so the header row stays at full
            // strength to the end, then drop it.
            CATransaction.setCompletionBlock { [weak self, weak layer, weak mask] in
                guard let self, !self.isPeekBackgroundDeemphasized,
                      let layer, layer.mask === mask else { return }
                layer.mask = nil
            }
            mask.pageDim.opacity = dim
            fade(mask.pageDim, from: fromDim, to: dim)
        } else {
            layer.mask = nil
            fade(layer, from: fromDim, to: dim)
        }
        if animated, !reduceMotion {
            let shrink = CABasicAnimation(keyPath: "transform")
            shrink.fromValue = NSValue(caTransform3D: fromTransform)
            shrink.toValue = NSValue(caTransform3D: transform)
            shrink.duration = Self.peekBackgroundTransitionDuration
            shrink.timingFunction = timing
            layer.add(shrink, forKey: "phiPeekBackgroundScale")
        }
        CATransaction.commit()
    }

    /// `tabId`'s pane card when it is in the mounted split; nil otherwise.
    func currentSplitPaneCardView(forTabId tabId: Int) -> NSView? {
        currentWebContentController?.splitPaneCardView(forTabId: tabId)
    }

    /// Owned by this controller while in placeholder mode; released on exit.
    /// Mutually exclusive with the active tab's WCVC (only one is visible
    /// in contentContainer at a time).
    private var placeholderShell: PlaceholderShellViewController?

    /// Shared bookmark bar owned once per window and moved between controllers.
    private var sharedBookmarkBar: BookmarkBar?
    /// Current host for the shared bookmark bar.
    private weak var sharedBookmarkBarHostController: WebContentViewController?

    var addressBarAnchorView: NSView? {
        // In placeholder mode the shell owns the anchor — needed for the
        // omnibox popup when invoked via cmd+L.
        if let shell = placeholderShell {
            return shell.addressBarAnchorView
        }
        return currentWebContentController?.addressBarAnchorView
    }

    // =========================================================================
    // Tab switch: the mount is the switch (chromium ADR 0015, mac ADR 0011)
    //
    // Chromium                               Mac
    //      │ activate tab: new VISIBLE,         │
    //      │ old OCCLUDED                       │
    //      │ OnActiveTabChanged                 │
    //      │───────────────────────────────────▶│ handleFocusingTabChanged
    //      │                                    │ switchToWebContentController:
    //      │                                    │   mount the new tab's view,
    //      │                                    │   remove every other tab view
    //      │ old NSView left the window:        │
    //      │ old tab HIDDEN                     │
    //
    // Every focus change takes this one path, whether or not the tab has
    // painted, whether or not a content surface is installed, and into, out
    // of or within a split; nothing waits for a first paint and nothing is
    // confirmed back to Chromium. A new view not at the page area's size is
    // laid out at that size before it joins the window; one already at it
    // joins without that layout. Kiosk's `mountFocusedTab` has the same
    // shape, though it removes the other views before mounting and does not
    // lay the new view out first. The container's first mount (cold) leaves
    // a never-shown tab's web view to the controller's deferred content
    // update, one turn later. Over a
    // content surface (chromium ADR 0014) the swap is one frame there: the
    // incoming web views are attached and the outgoing ones hidden in this
    // turn, and viz keeps the previous frame up until the incoming tab's
    // surface is ready or four frames pass, then shows the page-area
    // backdrop. Without a surface the tabs draw themselves, so a tab that
    // has no compositor of its own shows blank until its first frame. The one
    // wait is on the model: a tab opened into a new split is mounted once its
    // split lands (`BrowserState.tabsAwaitingSplit`).
    // =========================================================================

    // MARK: - UI Components

    /// Status URL view model for SwiftUI
    private let statusURLViewModel = StatusURLViewModel()

    private var statusURLHostingView: StatusURLHostingView?
    private var statusURLLeadingConstraint: Constraint?
    private var statusURLTrailingConstraint: Constraint?
    private var statusURLWidthConstraint: Constraint?
    private var statusURLPreferredWidth: CGFloat = 0
    private var statusURLMouseMonitor: Any?
    private var statusURLMouseLocationInWindow: NSPoint?
    private var statusURLUsesTrailingEdge = false

    /// Global TabStrip bar controller - only visible in traditional layout mode
    /// Contains TabStrip and right-side buttons (CardEntryButton, etc.)
    private var tabStripBarController: TabStripBarController?
    var tabStripView: TabStrip? { tabStripBarController?.tabStrip }
    /// See `TabStripBarController.bindSpacesPickerToSession`.
    func bindSpacesPickerToSession() {
        tabStripBarController?.bindSpacesPickerToSession()
    }

    private var topBarHeightConstraint: Constraint?
    private var topBarTopConstraint: Constraint?
    
    /// Container view for the current WebContentViewController. Also serves
    /// as the drop target for "drag a tab onto the left third → make a split".
    private lazy var contentContainer: SplitTabDropContainer = {
        let view = SplitTabDropContainer()
        view.wantsLayer = true
        view.browserState = self.browserState
        view.pageAreaProvider = { [weak self, weak view] in
            guard let self, let view,
                  let current = self.currentWebContentController else { return nil }
            return current.pageContentAreaFrame(in: view)
        }
        view.onAddPanePreviewChanged = { [weak self] slot in
            guard let self else { return }
            let current = self.currentWebContentController
            if self.addPanePreviewController !== current {
                self.addPanePreviewController?.setSplitInsertionPreview(slot: nil)
            }
            self.addPanePreviewController = slot == nil ? nil : current
            self.addPanePreviewSlot = slot
            current?.setSplitInsertionPreview(slot: slot)
        }
        view.onAddPaneCommitted = { [weak self] slot in
            guard let self, let current = self.currentWebContentController else { return }
            self.releaseDropHintWhenHoldEnds(on: current)
            current.holdSplitInsertionPreview(slot: slot)
        }
        view.canOpenSpaceForCreate = { [weak self] in
            self?.currentWebContentController?.canPreviewSplitCreation ?? false
        }
        view.onCreatePreviewChanged = { [weak self] preview in
            guard let self else { return }
            self.splitCreationPreview = preview
            self.currentWebContentController?.setSplitCreationPreview(
                layout: preview?.layout,
                newPaneIsPrimary: preview?.newPaneIsPrimary ?? false)
        }
        view.onCreateCommitted = { [weak self] in
            guard let self, let current = self.currentWebContentController else { return }
            self.splitCreationPreview = nil
            self.releaseDropHintWhenHoldEnds(on: current)
            current.holdSplitCreationPreview()
        }
        return view
    }()

    /// The controller whose split is showing the add-a-pane preview.
    private weak var addPanePreviewController: WebContentViewController?

    /// The slot a tab dragged over the focused split would join at, while the
    /// drag is on an add-a-pane zone. Kept here, like `splitCreationPreview`,
    /// so the preview follows a focus change made during the drag: the drag
    /// hands focus back to the split and asks for the space in the same turn,
    /// before the split's controller is the current one (PHI-2304).
    private var addPanePreviewSlot: Int?

    /// The pair a tab dragged over the page would create, while the page
    /// previews it. Kept here so the preview follows a focus change made
    /// during the drag (`switchToWebContentController`).
    private var splitCreationPreview: SplitTabDropContainer.CreatePreview?

    /// The card of a split drop stays on screen until the page side stops
    /// holding its preview: the dropped page arrived, or never did.
    private func releaseDropHintWhenHoldEnds(on controller: WebContentViewController) {
        controller.onSplitDropHoldEnded = { [weak self] in
            self?.contentContainer.releaseDropHint()
        }
    }

    /// Exposed so the horizontal TabStrip (comfortable layout) can show the
    /// split-drop hint while a tab is being torn out — TabStrip drives drags
    /// with raw mouse events, not an NSDraggingSession, so the container's
    /// NSDraggingDestination callbacks never fire in that mode.
    var splitTabDropContainer: SplitTabDropContainer { contentContainer }

    /// Header-matched loading backdrop pinned under every other subview of
    /// `contentContainer`, tracing the page panel's exact geometry
    /// (`WebContentViewController.splitViewContainer`: same insets, corner
    /// radius). Uses the header's default extension surface so the loading
    /// area matches the header while the first tab is mounting. Once a content
    /// surface is installed the page card above it is clear, and this
    /// backdrop shows through wherever the page has not painted: before a
    /// cold page's first frame, under an evicted frame, in a split's gap
    /// (`updatePageAreaBackdropCorners` squares its corners to match).
    private var pageAreaBackdropLeadingConstraint: Constraint?
    private var pageAreaBackdropTrailingConstraint: Constraint?
    private var pageAreaBackdropTrailingBottomConstraint: Constraint?
    private var contentLayout: WebContentLayout {
        WebContentLayout(browserState: browserState)
    }
    private lazy var pageAreaBackdrop: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerCurve = .circular
        view.layer?.cornerRadius = contentLayout.containerCornerRadius
        view.phiLayer?.setBackgroundColor(ThemedColor.extensionSurfaceBackground)
        return view
    }()

    /// Single CAShapeLayer that strokes a unified path covering the active
    /// tab's outline (top + sides + inverse curves) AND splitViewContainer's
    /// rounded-rect outline. Hosted on this view's layer so its z is above
    /// both the tab strip (in barController.view) and the content (in
    /// contentContainer); otherwise the active tab's fill or splitView's fill
    /// would clip half of the stroke.
    private let outerBorderLayer = CAShapeLayer()
    private var outerBorderThemeObservation: AnyObject?

    /// Per-group colored stroke that traces a single unified path:
    /// horizontal underline from the chip's leading edge → up-and-over
    /// the active tab's outline (when the active tab is in this group)
    /// → horizontal underline to the last member tab's trailing edge.
    /// One layer per visible expanded group, keyed by token.
    ///
    /// Replaces what would otherwise be (a) a separate filled band in
    /// `TabStrip.normalContainer.layer` and (b) a separate stroke
    /// covering the active tab outline. Two-shape rendering creates a
    /// perpendicular seam at the inverse-curve apex that no padding /
    /// corner-radius tweak can fully eliminate; one path eliminates it
    /// by construction.
    private var groupBoundaryLayers: [String: CAShapeLayer] = [:]

    /// Per-group `objectWillChange` subscriptions — needed because the
    /// active tab's group color and the active tab's groupToken can both
    /// flip without `BrowserState.$focusingTab` or `$groups` republishing.
    /// Mirrors the pattern used in `TabStrip.bindData`.
    private var groupChangeCancellables: [String: AnyCancellable] = [:]

    enum LayerZIndex {
        /// Stacks above every sibling sublayer in `view.layer` so the active
        /// tab's fill (in barController.view) and splitViewContainer's fill
        /// (in contentContainer → webContentVC.view) can't clip the stroke.
        /// Bump only if a higher-z layer is intentionally introduced.
        static let contentOuterBorder: CGFloat = 1000
        /// Reader and Peek cover the page, below the floating sidebar.
        static let pageOverlay: CGFloat = 1050
        /// The edge-to-edge hover notch stays reachable over Reader and Peek.
        static let windowDragNotch: CGFloat = 1075
        /// Floating sidebar slides in above the content area; must sit above
        /// `contentOuterBorder` so the outer-border stroke doesn't render on
        /// top of the panel.
        static let floatingSidebar: CGFloat = 1100
        /// The omnibox and tab search mount in the window's own view tree
        /// (`BrowserWindowController.toggleOmniBox` / `SpaceSessionWindowController.toggleSearchTabs`) as
        /// siblings of the floating sidebar host. Both open from the panel's
        /// address bar and search button and anchor to them, so they must
        /// draw above the panel: subview order only settles hit-testing, and
        /// a backdrop left at the default z was painted under the panel.
        static let windowOverlay: CGFloat = 1200
    }
    
    /// Single window-level region for titlebar drag and double-click handling.
    /// Child tab and placeholder controllers must not add their own copies:
    /// those overlays stack above the page when performance mode hides its header.
    private let windowDragNotch = WindowDragNotchView()
    private var titleAwareAreaHeightConstraint: Constraint?

    /// Page overlays stack below this view; nil lets them take the top.
    var pageOverlayCeiling: NSView? {
        windowDragNotch.usesHoverNotch ? windowDragNotch : nil
    }

    func isWindowDragHandle(at locationInWindow: NSPoint) -> Bool {
        windowDragNotch.isRevealedHandle(at: locationInWindow)
    }

    private var windowDragNotchHorizontalConstraints: [Constraint] = []

    /// The hover notch draws above page overlays, so it stays over the page
    /// area instead of reaching across a docked side panel or transcript.
    private func updateWindowDragNotchHorizontalConstraints() {
        windowDragNotchHorizontalConstraints.forEach { $0.deactivate() }
        let anchor: NSView = windowDragNotch.usesHoverNotch ? contentContainer : view
        windowDragNotchHorizontalConstraints = windowDragNotch.snp.prepareConstraints { make in
            make.leading.trailing.equalTo(anchor)
        }
        windowDragNotchHorizontalConstraints.forEach { $0.activate() }
    }
    
    /// Only standalone windows mount this host. Hosted sessions use the
    /// shell's persistent floating sidebar through `floatingSidebarHost`.
    lazy var standaloneFloatingSidebarHost = FloatingSidebarHostViewController()

    /// The docked agent console currently hosted by this window, if any.
    /// Owned by `AgentTranscriptPanelController`; see `attachTranscriptDock`.
    private(set) var transcriptDockView: AgentTranscriptDockView?
    private var transcriptDockEdge: AgentTranscriptDockEdge?

    /// Library where there is no sidebar for it to cover: at the page area's leading edge, below the tab strip.
    private struct LibraryDock {
        let pane: LibraryPaneView
        var width: CGFloat
        var isClosing = false
        /// With the page pushed, the width it gave up when that began.
        var pushedPageInset: CGFloat?
    }
    private var libraryDock: LibraryDock?
    /// As wide as a page that Library pushes out of the window.
    private lazy var pushedPageGuide: NSLayoutGuide = {
        let guide = NSLayoutGuide()
        view.addLayoutGuide(guide)
        return guide
    }()
    private let librarySlide = LibrarySlide()

    /// Window-level chrome for the extension side panel NSView adopted from
    /// Chromium: one per window, beside the per-tab content stack, so the
    /// panel survives tab switches without joining per-tab view churn.
    /// Carries the header (extension icon, name, close button), the AI-Chat
    /// -style card looks, and the drag-resizable width.
    private var extensionSidePanelView: ExtensionSidePanelView?

    /// Per-window width memory for the extension side panel, shared across
    /// extensions. Seeded with Chromium's default side panel content
    /// width; captured from the slot on detach so a close/reopen restores
    /// the last dragged width.
    private var extensionSidePanelPreferredWidth: CGFloat = 360

    /// The panel view currently playing its slide-out animation. Already
    /// detached from `extensionSidePanelView` (state first, animation as
    /// afterglow) and frame-driven; its Chromium content is gone, replaced
    /// by a window-server snapshot. Single slot: a reopen during the
    /// slide-out drops the ghost immediately.
    private var closingExtensionSidePanelView: ExtensionSidePanelView?

    /// Snapshot of an AI Chat closed by the panel-open mutex, sliding out
    /// to the right edge while the panel slides in. The real chat leaves
    /// the split layout before the container narrows — an NSSplitView
    /// -animated collapse would stay inside the narrowing container and be
    /// dragged left under the incoming panel instead of exiting right.
    /// Single slot: dropped early by a panel detach (the chat may be
    /// re-expanding right there) and whenever another controller takes
    /// over the content area (see `dropClosingAIChatGhost`).
    private var closingAIChatGhostView: NSView?

    /// Companion of the panel slot: fills the content frame's interior
    /// around the panel card with the same `separatedContentFrameBackground` that
    /// `splitViewContainer` paints behind the page and chat cards, so the
    /// panel reads as a sub-card inside one frame (AI Chat parity) instead
    /// of floating on the window background. Sits just above
    /// `contentContainer` in z (the container's vibrancy view overlaps 8pt
    /// under the panel and would otherwise show through as a
    /// focus-dependent notch); nil whenever the panel is detached. During
    /// a slide-out it is frozen in place, demoted below the container so
    /// the re-expanding page covers it, and removed with the ghost.
    private var extensionSidePanelFrameBackdrop: NSView?

    /// Test seam: skips the panel slide animations so attach/detach settle
    /// synchronously and layout tests can assert the end state.
    static var panelSlideAnimationsDisabledForTesting = false

    /// Test seam: the panel slides' duration, so a test can keep a slide
    /// running while it cuts it short, or see it end; nil keeps AppKit's.
    static var panelSlideDurationForTesting: TimeInterval?

    var prefersReducedMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var skipsPanelSlideAnimation: Bool {
        prefersReducedMotion() || Self.panelSlideAnimationsDisabledForTesting || view.window == nil
    }

    /// Test-only view of the mounted panel slot.
    var extensionSidePanelViewForTesting: ExtensionSidePanelView? { extensionSidePanelView }

    /// Test-only view of the panel's frame-interior fill.
    var extensionSidePanelFrameBackdropForTesting: NSView? { extensionSidePanelFrameBackdrop }

    /// Test-only view of the unified content outline, in `view` coordinates.
    var contentOuterBorderPathForTesting: CGPath? { outerBorderLayer.path }

    /// Test-only: called with each outline the container draws; a recompute
    /// that clears the outline instead does not report.
    var contentOuterBorderDidUpdateForTesting: ((CGPath) -> Void)?
    
    // MARK: - Initialization
    
    init(state: BrowserState) {
        self.browserState = state
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let statusURLMouseMonitor {
            NSEvent.removeMonitor(statusURLMouseMonitor)
        }
        if let hostController = sharedBookmarkBarHostController {
            hostController.detachBookmarkBarIfAttached()
        }
    }
    
    // MARK: - Lifecycle
    
    /// Whether this container paints the themed vibrancy backdrop around
    /// the page itself. A hosted session's container does not: the shell's
    /// page-area host paints one backdrop for every Space in the window
    /// (`ShellContentHostViewController`), which is what lets a Space switch
    /// ramp it as one surface. The pages this container mounts follow it:
    /// each spans the margins around its card, and one painting its own
    /// backdrop there keeps the leaving Space's color until the switch lands.
    /// They also stop painting it once a content surface is installed
    /// (`pagesPaintOwnBackdrop`).
    var paintsOwnBackdrop = true {
        didSet { applyBackdropPainting() }
    }

    /// Whether the pages and the placeholder shell paint their own backdrop:
    /// only while this container does and no content surface is installed. A
    /// page's root view lies above the surface's view and would cover it;
    /// this container's own root view lies below it and keeps painting.
    private var pagesPaintOwnBackdrop: Bool { paintsOwnBackdrop && !hasContentSurface }

    private func applyBackdropPainting() {
        for controller in webContentControllers.values {
            controller.paintsOwnBackdrop = pagesPaintOwnBackdrop
        }
        placeholderShell?.paintsOwnBackdrop = pagesPaintOwnBackdrop
        guard isViewLoaded else { return }
        (view as? BackdropContainerView)?.paintsBackdrop = paintsOwnBackdrop
    }

    override func loadView() {
        self.view = BackdropContainerView(paintsBackdrop: paintsOwnBackdrop)
        applyBackdropPainting()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
    }
    
    override func viewWillAppear() {
        super.viewWillAppear()
        setupTopBarIfNeeded()
        setupSubscriptionsIfNeeded()
        updateLayoutForMode()
    }
    
    // MARK: - UI Setup
    
    private func setupUI() {
        // Add content container
        view.addSubview(contentContainer)
        contentContainer.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        // First child of contentContainer, so every later subview (the content
        // surface's view, the tab's WebContentViewController, placeholder
        // shell) stacks above it. Without a content surface, mounted content
        // covers it; with one, the page card is clear and this backdrop shows
        // through wherever the page has not painted.
        contentContainer.addSubview(pageAreaBackdrop)
        pageAreaBackdrop.snp.makeConstraints { make in
            pageAreaBackdropLeadingConstraint = make.leading.equalToSuperview().constraint
            pageAreaBackdropTrailingBottomConstraint = make.bottom.equalToSuperview().inset(contentLayout.edgeSpacing).constraint
            pageAreaBackdropTrailingConstraint = make.trailing.equalToSuperview().inset(contentLayout.edgeSpacing).constraint
            make.top.equalToSuperview()
        }
        updatePageAreaBackdropLeadingInset()

        // Outer border layer sits on this view's layer so it can render above
        // both the tab strip's tab fills and splitViewContainer's fill.
        outerBorderLayer.fillColor = NSColor.clear.cgColor
        outerBorderLayer.strokeColor = NSColor.clear.cgColor
        outerBorderLayer.lineWidth = 1
        outerBorderLayer.lineCap = .butt
        outerBorderLayer.lineJoin = .round
        outerBorderLayer.zPosition = LayerZIndex.contentOuterBorder
        // strokeColor / lineWidth never animate; path is conditionally
        // animated in updateContentOuterBorder() to match the surrounding
        // tab-strip animation context (so the gap morphs while tabs slide,
        // but snaps on plain relayouts like window resize).
        outerBorderLayer.actions = [
            "strokeColor": NSNull(),
            "lineWidth": NSNull()
        ]
        view.layer?.addSublayer(outerBorderLayer)
        outerBorderThemeObservation = view.subscribe { [weak self] _, _ in
            guard let self else { return }
            self.outerBorderLayer.strokeColor = ThemedColor.border.resolve(in: self.view).cgColor
            // Group boundary layers use `group.color.nsColor.cgColor`,
            // which doesn't auto-rebind on appearance change. Refresh
            // each live layer here so the underline tracks the system
            // theme. Wrap in `performAsCurrentDrawingAppearance` to
            // ensure resolution picks the correct asset variant.
            self.view.effectiveAppearance.performAsCurrentDrawingAppearance {
                for (token, layer) in self.groupBoundaryLayers {
                    guard let group = self.browserState?.groups[token] else { continue }
                    layer.strokeColor = group.color.nsColor.cgColor
                }
            }
        }

        // Add titlebar aware area
        view.addSubview(windowDragNotch)
        windowDragNotch.snp.makeConstraints { make in
            make.top.equalToSuperview()
            titleAwareAreaHeightConstraint = make.height.equalTo(
                contentLayout.titleAwareAreaHeight
            ).constraint
        }
        updateWindowDragNotchHorizontalConstraints()
        
        // Observe configuration changes
        setupConfigObserver()

        // Setup status URL view
        setupStatusURLView()
    }

    private func setupStatusURLView() {
        let hostingView = StatusURLView.makeHostingView(viewModel: statusURLViewModel, themeSource: browserState?.themeContext)
        statusURLHostingView = hostingView

        contentContainer.addSubview(hostingView)

        // Keep the default corner and width limit; move right near the pointer.
        hostingView.snp.makeConstraints { make in
            statusURLLeadingConstraint = make.leading.equalToSuperview().offset(StatusURLView.edgeInset).constraint
            make.bottom.equalToSuperview().offset(-StatusURLView.edgeInset)
            make.width.lessThanOrEqualToSuperview().multipliedBy(0.5)
        }
        _ = hostingView.snp.prepareConstraints { make in
            statusURLTrailingConstraint = make.trailing.equalToSuperview().offset(-StatusURLView.edgeInset).constraint
        }
        hostingView.onLayout = { [weak self] in
            self?.updateStatusURLPosition()
        }
        statusURLMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] event in
            guard let self, let window = self.view.window,
                  event.window === window else { return event }
            // Capture the event before Chromium publishes its target URL. The
            // global pointer can differ from a window-directed input event.
            self.statusURLMouseLocationInWindow = event.locationInWindow
            self.updateStatusURLPosition()
            return event
        }
    }

    private func setupTopBarIfNeeded() {
        guard tabStripBarController == nil, let state = browserState else { return }

        let barController = TabStripBarController(browserState: state)
        tabStripBarController = barController
        let pageColorPresentation = currentWebContentController?.tabStripPageColorPresentation
            ?? .inherited
        barController.setActivePageStyle(
            backgroundColor: pageColorPresentation.backgroundColor,
            appearance: pageColorPresentation.appearance
        )
        barController.onTabStripLayoutChanged = { [weak self] in
            self?.updateContentOuterBorder()
        }
        
        // Note: CardEntryButton tap is now handled internally by TabStripBarController
        // which manages the NotificationCardPanel directly
        
        // Add as child view controller
        addChild(barController)
        
        // Add topBar view above windowDragNotch, so tab items receive clicks
        // in the overlap zone while windowDragNotch still handles the gap above the bar
        view.addSubview(barController.view, positioned: .above, relativeTo: windowDragNotch)
        barController.view.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            topBarTopConstraint = make.top.equalToSuperview().inset(contentLayout.topEdgeSpacing).constraint
            topBarHeightConstraint = make.height.equalTo(0).constraint
        }
        
        // Update content container constraints to be below topBar
        remakeContentLayout()
    }

    /// The visible address bar owns page-color eligibility, compositing,
    /// contrast, and fallback. The horizontal tab strip mirrors that resolved
    /// presentation unless AI Chat or the extension side panel separates the
    /// page into its own card, or Reader View covers the focused page.
    private func bindCurrentHeaderPageColorPresentation() {
        currentHeaderPageColorCancellable = nil
        guard let controller = currentWebContentController else {
            tabStripBarController?.setActivePageStyle(backgroundColor: nil, appearance: nil)
            return
        }

        let pageColorPresentation = controller.tabStripPageColorPresentation
        tabStripBarController?.setActivePageStyle(
            backgroundColor: pageColorPresentation.backgroundColor,
            appearance: pageColorPresentation.appearance
        )
        currentHeaderPageColorCancellable = controller.tabStripPageColorPresentationPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak controller] presentation in
                guard let self, let controller,
                      self.currentWebContentController === controller else { return }
                self.tabStripBarController?.setActivePageStyle(
                    backgroundColor: presentation.backgroundColor,
                    appearance: presentation.appearance,
                    animated: presentation.animatesChange
                )
            }
    }

    /// Content-surface windows draw the shared frame below Chromium, while
    /// non-surface windows draw it in the page controller's split container.
    private func bindCurrentPageFrameBackground() {
        currentPageFrameBackgroundCancellable = nil
        let apply: (Bool) -> Void = { [weak self] separated in
            guard let self else { return }
            // Without a content surface the split container paints the frame;
            // keep this backing opaque so the black alpha is not applied twice.
            self.pageAreaBackdrop.phiLayer?.setBackgroundColor(
                separated && self.hasContentSurface
                    ? .separatedContentFrameBackground : .extensionSurfaceBackground
            )
        }
        guard let controller = currentWebContentController else {
            apply(false)
            return
        }
        apply(controller.isPageCardSeparated)
        currentPageFrameBackgroundCancellable = controller.$isPageCardSeparated
            .removeDuplicates()
            .sink(receiveValue: apply)
    }

    // MARK: - Agent transcript dock

    /// Installs the docked agent console (see `AgentTranscriptPanelController`)
    /// along the given edge, shrinking the content area to make room. One
    /// dock view exists app-wide; the controller moves it between windows as
    /// the frontmost browser window changes.
    func attachTranscriptDock(_ dock: AgentTranscriptDockView, edge: AgentTranscriptDockEdge) {
        guard transcriptDockView !== dock || transcriptDockEdge != edge else { return }
        transcriptDockView?.removeFromSuperview()
        transcriptDockView = dock
        transcriptDockEdge = edge
        browserState?.isTranscriptDocked = true
        view.addSubview(dock)
        updateLayoutForMode()
    }

    func detachTranscriptDock() {
        guard let dock = transcriptDockView else { return }
        dock.removeFromSuperview()
        transcriptDockView = nil
        transcriptDockEdge = nil
        browserState?.isTranscriptDocked = false
        updateLayoutForMode()
    }

    /// Single owner of `contentContainer`'s outer constraints: below the tab
    /// strip (once created), beside the Library dock and the extension side
    /// panel (when attached) and beside/above the transcript dock (when
    /// attached). Every path that changes any of those edges funnels here so
    /// no remake can drop another's constraint. Left-edge order: [Library
    /// dock | content]. Right-edge order: [content | extension side panel |
    /// right transcript dock].
    private func remakeContentLayout() {
        let panelView = extensionSidePanelView?.superview === view
            ? extensionSidePanelView : nil
        let pageDock = libraryDock.flatMap { dock in
            // A slide that changes the page's width has it under Library, masked to the card's edge.
            dock.isClosing || (librarySlide.isRunning && !librarySlide.movesPage) ? nil : dock
        }
        func pinTrailing(_ make: ConstraintMaker) {
            if let panelView {
                // A docked panel separates the page card (4pt inset inside
                // splitViewContainer, see updateLeftContainerStyle) exactly
                // like an expanded AI Chat. Overlap the container a full
                // edgesSpacing under the panel so splitViewContainer's
                // right edge (8pt margin inside the container) lands
                // exactly on the panel's leading edge: its background then
                // paints the 4pt page-card ↔ panel-card seam, matching the
                // chat card's seam fill. Nothing else draws in the
                // overlapped strip.
                make.trailing.equalTo(panelView.snp.leading)
                    .offset(contentLayout.edgeSpacing)
            } else if let dock = transcriptDockView, transcriptDockEdge == .right {
                make.trailing.equalTo(dock.snp.leading)
            } else {
                make.trailing.equalToSuperview()
            }
        }
        contentContainer.snp.remakeConstraints { make in
            if let bar = tabStripBarController?.view, bar.superview === view {
                make.top.equalTo(bar.snp.bottom)
            } else {
                make.top.equalToSuperview()
            }
            if let pageDock {
                make.leading.equalTo(pageDock.pane.snp.trailing)
            } else {
                make.leading.equalToSuperview()
            }
            if pageDock?.pushedPageInset != nil {
                make.width.equalTo(pushedPageGuide)
            } else {
                pinTrailing(make)
            }
            if let dock = transcriptDockView, transcriptDockEdge == .bottom {
                make.bottom.equalTo(dock.snp.top)
            } else {
                make.bottom.equalToSuperview()
            }
        }
        if let inset = pageDock?.pushedPageInset {
            pushedPageGuide.snp.remakeConstraints { make in
                make.leading.equalToSuperview().offset(inset)
                pinTrailing(make)
            }
        }
        if let libraryDock {
            libraryDock.pane.snp.remakeConstraints { make in
                make.leading.equalToSuperview()
                make.top.bottom.equalTo(contentContainer)
                // Weaker than the window's own size, which a wide Library would otherwise stretch.
                make.width.equalTo(libraryDock.width).priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 1)
                make.trailing.lessThanOrEqualToSuperview().inset(ShellSplitGeometry.pageMinWidthBesideLibrary)
            }
        }
        if let dock = transcriptDockView, let edge = transcriptDockEdge {
            dock.updateLayout(contentLayout, leadingInset: pageAreaInsets.leading, trailingInset: pageAreaInsets.trailing)
            // The dock's own thickness constraint lives on the dock view
            // (plain NSLayoutConstraint, untouched by this snp remake).
            dock.snp.remakeConstraints { make in
                switch edge {
                case .right:
                    make.trailing.equalToSuperview()
                    make.top.equalTo(contentContainer.snp.top)
                    make.bottom.equalToSuperview()
                case .bottom:
                    make.leading.trailing.bottom.equalToSuperview()
                }
            }
        }
        if let panelView {
            // The panel's own width constraint lives on the panel view
            // (plain NSLayoutConstraint, untouched by this snp remake) —
            // same split as the transcript dock's thickness constraint.
            //
            // The panel sits inside the content frame as a sub-card with
            // the same contentEdgeSpacing breathing room the chat card
            // keeps: 4pt below the frame's top line and 4pt off its right
            // and bottom edges (the frame itself keeps the shared
            // edgesSpacing window margins).
            let panelInset = CGFloat(WebContentConstant.contentEdgeSpacing)
            panelView.snp.remakeConstraints { make in
                make.top.equalTo(contentContainer.snp.top).offset(panelInset)
                make.bottom.equalTo(contentContainer.snp.bottom)
                    .offset(-(contentLayout.edgeSpacing + panelInset))
                if let dock = transcriptDockView, transcriptDockEdge == .right {
                    make.trailing.equalTo(dock.snp.leading)
                        .offset(-(contentLayout.edgeSpacing + panelInset))
                } else {
                    make.trailing.equalToSuperview()
                        .inset(contentLayout.edgeSpacing + panelInset)
                }
            }
            let backdrop = ensureExtensionSidePanelFrameBackdrop()
            // The fill must stay ABOVE contentContainer: the container
            // (with the per-tab vibrancy view inside it) overlaps 8pt
            // under the panel, and vibrancy material shifts with window
            // activation while the plain fill colors don't — left
            // underneath, that strip reads as a focus-dependent notch in
            // the frame interior. A detach demotes the backdrop below the
            // container again (see detachExtensionSidePanel); re-promote
            // here when a reopen reclaims it.
            if let idx = view.subviews.firstIndex(of: backdrop),
               let containerIdx = view.subviews.firstIndex(of: contentContainer),
               idx < containerIdx {
                view.addSubview(backdrop, positioned: .above,
                                relativeTo: contentContainer)
            }
            backdrop.translatesAutoresizingMaskIntoConstraints = false
            backdrop.snp.remakeConstraints { make in
                // Same vertical extent as splitViewContainer (top at the
                // frame's top line, bottom at the shared 8pt window
                // margin), extended right to wrap the panel card plus its
                // 4pt margin. The leading edge meets the page container's
                // right edge (same fill color) exactly at the panel's
                // leading edge.
                make.top.equalTo(contentContainer.snp.top)
                make.bottom.equalTo(panelView.snp.bottom).offset(panelInset)
                make.leading.equalTo(panelView.snp.leading)
                make.trailing.equalTo(panelView.snp.trailing).offset(panelInset)
            }
        }
        view.needsLayout = true
    }

    /// Creates (or returns) the panel's frame-interior fill. Constraint
    /// installation stays in `remakeContentLayout`;
    /// `slideInExtensionSidePanel` pre-seeds it frame-driven so the fill
    /// rides the same implicit animation as the panel instead of growing
    /// in from a zero rect.
    private func ensureExtensionSidePanelFrameBackdrop() -> NSView {
        if let existing = extensionSidePanelFrameBackdrop { return existing }
        let backdrop = NSView()
        backdrop.wantsLayer = true
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.cornerRadius = contentLayout.containerCornerRadius
        // Only the frame's outer (right) corners are rounded; the left edge
        // is an interior boundary meeting the page container's fill, and a
        // rounded corner there would carve a see-through notch showing the
        // vibrancy material beneath. splitViewContainer squares its right
        // corners for the same reason while the panel is open (see
        // WebContentViewController.updateLeftContainerStyle).
        backdrop.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        backdrop.phiLayer?.setBackgroundColor(ThemedColor.separatedContentFrameBackground)
        view.addSubview(backdrop, positioned: .above, relativeTo: contentContainer)
        extensionSidePanelFrameBackdrop = backdrop
        return backdrop
    }
    
    // MARK: - Subscriptions Setup
    
    private func setupSubscriptionsIfNeeded() {
        guard !isSubscriptionsSetup else { return }
        isSubscriptionsSetup = true
        
        // Listen to focusingTab changes to switch WebContentViewController
        browserState?.$focusingTab
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tab in
                self?.handleFocusingTabChanged(tab)
            }
            .store(in: &cancellables)
        
        // Mount a focused tab that was waiting for its split, once it lands.
        // Asynchronous on purpose: @Published sends in willSet, so a
        // synchronous sink would still find the tab waiting.
        browserState?.$tabsAwaitingSplit
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let tab = self.browserState?.focusingTab else { return }
                self.handleFocusingTabChanged(tab)
            }
            .store(in: &cancellables)

        // Listen to tabs changes to detect tab closures
        browserState?.$tabs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabs in
                self?.handleTabsChanged(tabs)
            }
            .store(in: &cancellables)

        // Placeholder mode attach/detach.
        //
        // SYNCHRONOUS by design (no `.receive(on:)`, no `Task { @MainActor }`).
        // See spec §9.1: the UAF contract requires the NSView to be detached
        // from the AppKit hierarchy before `exitPlaceholderMode` returns to
        // Chromium, which then resets `placeholder_web_contents_` and destroys
        // the underlying NSView. Any async hop here would dangle.
        browserState?.$isInPlaceholderMode
            .removeDuplicates()
            .sink { [weak self] isPlaceholder in
                guard let self else { return }
                if isPlaceholder {
                    self.attachPlaceholderShell()
                } else {
                    self.detachPlaceholderShell()
                }
            }
            .store(in: &cancellables)

        // Extension side panel attach/detach.
        //
        // SYNCHRONOUS by design (no `.receive(on:)`), sharing the placeholder
        // sink's UAF contract: Chromium may destroy the outgoing panel view
        // right after its bridge push returns, so the slot must react in the
        // same turn. On a close, BrowserState.updateExtensionSidePanel
        // publishes BEFORE detaching the outgoing NSView so this sink can
        // snapshot it for the slide-out and detach it itself (BrowserState's
        // backstop then no-ops); on a content replacement the outgoing view
        // is already detached when the publish arrives. Uses the emitted
        // value, not the property — @Published emits on willSet, when the
        // property still holds the old value.
        browserState?.$extensionSidePanel
            .sink { [weak self] panel in
                guard let self else { return }
                if let panel {
                    self.attachExtensionSidePanel(panel)
                } else {
                    self.detachExtensionSidePanel()
                }
                self.updatePageAreaBackdropCorners(panelDocked: panel != nil)
            }
            .store(in: &cancellables)

        // Content surface install. SYNCHRONOUS (no `.receive(on:)`): in the
        // turn Chromium hands the view over, or, if it arrived before this
        // subscription, right here, as @Published replays it.
        browserState?.$contentSurfaceView
            .compactMap { $0 }
            .sink { [weak self] hostingView in
                self?.installContentSurface(hostingView)
            }
            .store(in: &cancellables)

        // The pages are masked to their cards while the window moves into or
        // out of full screen (`fullScreenTransitionMask`). SYNCHRONOUS (no
        // `.receive(on:)`): AppKit snapshots the window before the main
        // queue turns.
        let fullScreenStarts = [NSWindow.willEnterFullScreenNotification,
                                NSWindow.willExitFullScreenNotification]
        let fullScreenEnds = [NSWindow.didEnterFullScreenNotification,
                              NSWindow.didExitFullScreenNotification]
        Publishers.MergeMany((fullScreenStarts + fullScreenEnds)
            .map { NotificationCenter.default.publisher(for: $0) })
            .filter { [weak self] notification in
                guard let window = self?.view.window else { return false }
                return notification.object as? NSWindow === window
            }
            .sink { [weak self] notification in
                self?.setPagesMaskedForFullScreenTransition(fullScreenStarts.contains(notification.name))
            }
            .store(in: &cancellables)

        browserState?.sidebarCollapsedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLayoutForMode()
                self?.updateContentOuterBorder()
            }
            .store(in: &cancellables)

        // In the turn the page area's frame changes, as the page card's own
        // inset (`WebContentViewController.updateSplitViewLeadingInset`).
        browserState?.sidebarTakesPageSpacePublisher
            .sink { [weak self] _ in
                self?.updatePageAreaBackdropLeadingInset()
            }
            .store(in: &cancellables)

        // Listen to targetURL changes to update status bubble
        browserState?.$targetURL
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in
                self?.updateStatusURL(url)
            }
            .store(in: &cancellables)

        // Active-tab outline tinting follows group state. `$groups` only
        // fires on dict add/remove, so we (re)subscribe to each group's
        // `objectWillChange` to catch color flips and active-tab join/
        // leave events that nudge `info.objectWillChange.send()`. This
        // mirrors `TabStrip.rebuildGroupChangeSubscriptions`.
        browserState?.$groups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] groups in
                guard let self else { return }
                self.rebuildGroupChangeSubscriptions(groups: groups)
                self.updateContentOuterBorder()
            }
            .store(in: &cancellables)

        browserState?.$groupOverviewState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateContentOuterBorder()
            }
            .store(in: &cancellables)
    }

    private func rebuildGroupChangeSubscriptions(groups: [String: WebContentGroupInfo]) {
        WebContentGroupInfo.reconcileSubscriptions(
            groups: groups,
            cancellables: &groupChangeCancellables
        ) { [weak self] _ in
            self?.updateContentOuterBorder()
        }
    }
    
    /// Filter frequent defaults writes to page geometry changes only.
    private func setupConfigObserver() {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { [weak self] _ in self?.contentLayout }
            .prepend(contentLayout)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.updateLayoutForMode() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: InterfaceTextSize.didChangeNotification)
            .sink { [weak self] _ in self?.updateLayoutForMode() }
            .store(in: &cancellables)
        browserState?.$isInFullScreenMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateLayoutForMode() }
            .store(in: &cancellables)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // The outline and the Peek scale pivot read the page card's frame two
        // levels down (contentContainer → controllerView → splitViewContainer).
        // AppKit lays a tree out top-down, so here that subtree still carries
        // its frames from the previous pass: after a one-shot height change (a
        // step of a window-edge drag, a programmatic setFrame) the outline
        // kept the old card top, and the active tab's sides ran down through
        // the page to meet it. A later recompute from the tab strip's own
        // layout hid that wherever the strip relaid out in the same pass (a
        // window showing the Space picker); a standalone Incognito window and
        // a single-Space window got none. Settle the page subtree first.
        contentContainer.layoutSubtreeIfNeeded()
        // AppKit snapshots the window for a full screen animation after this
        // pass.
        updateFullScreenTransitionMask()
        if isPeekBackgroundDeemphasized {
            updatePeekBackgroundPresentation(animated: false)
        }
        updateContentOuterBorder()
        updateStatusURLPosition()
    }

    /// Computes and applies the unified content border path for comfortable
    /// layout, where the outline needs to connect with the active horizontal tab.
    private func updateContentOuterBorder() {
        guard let controller = currentWebContentController else {
            outerBorderLayer.path = nil
            clearGroupBoundaryLayers()
            return
        }
        let isComfortableLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        let panelMounted = extensionSidePanelView?.superview === view
        // The vertical layouts frame the content with splitViewContainer's
        // own 1pt layer border — except while an extension side panel is
        // docked: then this unified outline wraps [page card | panel card]
        // as one frame (AI Chat parity), and svc's border would draw a
        // second frame around the page alone.
        // Edge-to-edge pages meet the window and screen edges, where the
        // 1pt frame reads as a stray border around the page.
        let drawsContentFrame = !contentLayout.edgeToEdgeEnabled
        controller.setSplitViewContainerBorderVisible(
            drawsContentFrame && !isComfortableLayout && !panelMounted
        )
        guard isComfortableLayout || panelMounted else {
            outerBorderLayer.path = nil
            clearGroupBoundaryLayers()
            return
        }

        let r = controller.splitViewContainerFrame(in: view)
        guard r.width > 0, r.height > 0 else {
            outerBorderLayer.path = nil
            clearGroupBoundaryLayers()
            return
        }

        let cornerR = contentLayout.containerCornerRadius
        let invR = TabStripMetrics.Tab.inverseCornerRadius
        let kappa: CGFloat = 0.55228
        let h = cornerR * kappa

        let leftX = r.minX
        // With the extension side panel mounted the outline keeps its right
        // edge around the panel instead of following the shrunken page
        // card: the frame wraps the panel sub-card (which sits 4pt inside
        // it), and — critically for comfortable — the active-tab notch
        // guard below stays satisfiable for tabs whose chips sit over the
        // panel region; against the narrow card edge they would fail the
        // right-side bound and lose their outline entirely.
        let rightX = panelMounted
            ? max(r.maxX, (extensionSidePanelView?.frame.maxX ?? r.maxX)
                + CGFloat(WebContentConstant.contentEdgeSpacing))
            : r.maxX
        let topY = r.maxY
        let bottomY = r.minY

        // Tie the gap to the *visible* controller's tab rather than
        // browserState.focusingTab, which changes a main-queue hop before
        // the mount; using the visible tab keeps the outline attached to the
        // tab whose page is actually onscreen. The notch only exists in
        // comfortable — the vertical layouts (reachable here with a panel
        // mounted) have no horizontal chips, so their frame is the plain
        // closed outline below.
        let overviewActive = browserState?.groupOverviewState != nil
        let activeTabForBorder =
            (overviewActive || !isComfortableLayout) ? nil : controller.associatedTab
        let activeFrame = isComfortableLayout
            ? tabStripBarController?.tabFrame(for: activeTabForBorder, in: view)
            : nil

        let path = CGMutablePath()
        let visibleTabsX = isComfortableLayout
            ? tabStripBarController?.normalZoneVisibleXRange(in: view)
            : nil

        if let af = activeFrame,
           af.minX - invR > leftX + cornerR,
           af.maxX + invR < rightX - cornerR {
            // Unified clockwise path: right apex → up tab → top → down tab →
            // left apex → splitView outline → close.
            let rightApex = CGPoint(x: af.maxX + invR, y: topY)

            // Tab outline (right apex → top → left apex), shared with TabBackgroundLayer.
            TabStripMetrics.appendActiveTabOutline(
                to: path,
                leftX: af.minX,
                rightX: af.maxX,
                apexY: topY,
                tabTopY: af.maxY
            )
            // Continue clockwise along splitView's top edge to the left corner.
            path.addLine(to: CGPoint(x: leftX + cornerR, y: topY))
            path.addCurve(
                to: CGPoint(x: leftX, y: topY - cornerR),
                control1: CGPoint(x: leftX + cornerR - h, y: topY),
                control2: CGPoint(x: leftX, y: topY - cornerR + h)
            )
            path.addLine(to: CGPoint(x: leftX, y: bottomY + cornerR))
            path.addCurve(
                to: CGPoint(x: leftX + cornerR, y: bottomY),
                control1: CGPoint(x: leftX, y: bottomY + cornerR - h),
                control2: CGPoint(x: leftX + cornerR - h, y: bottomY)
            )
            path.addLine(to: CGPoint(x: rightX - cornerR, y: bottomY))
            path.addCurve(
                to: CGPoint(x: rightX, y: bottomY + cornerR),
                control1: CGPoint(x: rightX - cornerR + h, y: bottomY),
                control2: CGPoint(x: rightX, y: bottomY + cornerR - h)
            )
            path.addLine(to: CGPoint(x: rightX, y: topY - cornerR))
            path.addCurve(
                to: CGPoint(x: rightX - cornerR, y: topY),
                control1: CGPoint(x: rightX, y: topY - cornerR + h),
                control2: CGPoint(x: rightX - cornerR + h, y: topY)
            )
            path.addLine(to: rightApex)
            path.closeSubpath()
            // Where the strip hides part of the tab, its outline is masked
            // away; carry the content frame's top edge across that part.
            if let visibleTabsX {
                let notch = (af.minX - invR)...(af.maxX + invR)
                for (startX, endX) in [
                    (notch.lowerBound, min(notch.upperBound, visibleTabsX.lowerBound)),
                    (max(notch.lowerBound, visibleTabsX.upperBound), notch.upperBound)
                ] where endX > startX {
                    path.move(to: CGPoint(x: startX, y: topY))
                    path.addLine(to: CGPoint(x: endX, y: topY))
                }
            }
        } else {
            // Closed rounded rect outline (no active tab gap).
            path.move(to: CGPoint(x: leftX + cornerR, y: topY))
            path.addLine(to: CGPoint(x: rightX - cornerR, y: topY))
            path.addCurve(
                to: CGPoint(x: rightX, y: topY - cornerR),
                control1: CGPoint(x: rightX - cornerR + h, y: topY),
                control2: CGPoint(x: rightX, y: topY - cornerR + h)
            )
            path.addLine(to: CGPoint(x: rightX, y: bottomY + cornerR))
            path.addCurve(
                to: CGPoint(x: rightX - cornerR, y: bottomY),
                control1: CGPoint(x: rightX, y: bottomY + cornerR - h),
                control2: CGPoint(x: rightX - cornerR + h, y: bottomY)
            )
            path.addLine(to: CGPoint(x: leftX + cornerR, y: bottomY))
            path.addCurve(
                to: CGPoint(x: leftX, y: bottomY + cornerR),
                control1: CGPoint(x: leftX + cornerR - h, y: bottomY),
                control2: CGPoint(x: leftX, y: bottomY + cornerR - h)
            )
            path.addLine(to: CGPoint(x: leftX, y: topY - cornerR))
            path.addCurve(
                to: CGPoint(x: leftX + cornerR, y: topY),
                control1: CGPoint(x: leftX, y: topY - cornerR + h),
                control2: CGPoint(x: leftX + cornerR - h, y: topY)
            )
            path.closeSubpath()
        }

        // Animate path morphing when the caller (tab strip) is inside an
        // NSAnimationContext with implicit animations enabled; snap otherwise.
        // This keeps the gap aligned with tabs during select/close/scroll/drag
        // animations without making it morph during plain layout passes.
        let shouldAnimate = NSAnimationContext.current.allowsImplicitAnimation
        CATransaction.begin()
        CATransaction.setDisableActions(!shouldAnimate)
        outerBorderLayer.path = drawsContentFrame ? path : nil
        outerBorderLayer.strokeColor = ThemedColor.border.resolve(in: view).cgColor
        clipToVisibleTabs(outerBorderLayer, visibleX: visibleTabsX, keepingBelow: topY)

        updateGroupBoundaryLayers(apexY: topY, invR: invR, activeTab: activeTabForBorder, visibleTabsX: visibleTabsX)

        CATransaction.commit()
        contentOuterBorderDidUpdateForTesting?(path)
    }

    /// Builds / refreshes one `CAShapeLayer` per visible expanded group,
    /// each tracing a unified path: horizontal underline from chip to
    /// the active tab's left apex (if the group contains the active
    /// tab) → up over the active tab outline → down to the right apex
    /// → horizontal underline to the last member tab. For groups that
    /// don't contain the active tab the path is just the horizontal
    /// segment.
    ///
    /// Single path means the seam at the inverse-curve apex no longer
    /// exists by construction — stroke is one continuous shape.
    private func updateGroupBoundaryLayers(
        apexY: CGFloat,
        invR: CGFloat,
        activeTab: Tab?,
        visibleTabsX: ClosedRange<CGFloat>?
    ) {
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        guard traditionalLayout,
              let geometries = tabStripBarController?.groupGeometries(in: view,
                                                                       activeTab: activeTab) else {
            clearGroupBoundaryLayers()
            return
        }

        // Tear down vanished tokens.
        let liveTokens = Set(geometries.map { $0.token })
        for (token, layer) in groupBoundaryLayers where !liveTokens.contains(token) {
            layer.removeFromSuperlayer()
            groupBoundaryLayers.removeValue(forKey: token)
        }

        let cornerR = TabStripMetrics.Tab.cornerRadius
        let activeFrame = tabStripBarController?.tabFrame(for: activeTab, in: view)

        for geom in geometries {
            guard let group = browserState?.groups[geom.token] else { continue }

            let layer: CAShapeLayer
            if let existing = groupBoundaryLayers[geom.token] {
                layer = existing
            } else {
                layer = CAShapeLayer()
                layer.fillColor = NSColor.clear.cgColor
                layer.lineWidth = 1
                layer.lineCap = .butt
                layer.lineJoin = .round
                layer.zPosition = LayerZIndex.contentOuterBorder + 1
                layer.actions = ["strokeColor": NSNull(), "lineWidth": NSNull()]
                view.layer?.addSublayer(layer)
                groupBoundaryLayers[geom.token] = layer
            }

            // Inset the horizontal segment ends so the underline
            // doesn't bleed into an adjacent (non-member) active
            // tab's inverse-curve "shadow". An active tab's apex
            // tip extends `invR − interTabGap` (= 8 − 3 = 5pt) past
            // its neighboring chip's leading edge; without this
            // inset our underline pokes 5pt under that adjacent
            // apex curve, leaving a small triangular seam between
            // the (gray) curve and the (colored) horizontal line.
            //
            // For groups whose active member sits at this boundary
            // we keep the path extending all the way to its own
            // apex tip via `min`/`max` — the inset only affects the
            // free, non-curving end.
            let edgeInset: CGFloat = invR - 3
            let leftInsetX = geom.leftX + edgeInset
            let rightInsetX = geom.rightX - edgeInset

            let path = CGMutablePath()
            if geom.containsActive, let af = activeFrame {
                let leftLineStart = min(leftInsetX, af.minX - invR)
                let rightLineEnd = max(rightInsetX, af.maxX + invR)
                path.move(to: CGPoint(x: leftLineStart, y: apexY))
                path.addLine(to: CGPoint(x: af.minX - invR, y: apexY))
                // up the left inverse curve
                path.addCurve(
                    to: CGPoint(x: af.minX, y: apexY + invR),
                    control1: CGPoint(x: af.minX - invR / 2, y: apexY),
                    control2: CGPoint(x: af.minX, y: apexY + invR / 2)
                )
                // up the left side
                path.addLine(to: CGPoint(x: af.minX, y: af.maxY - cornerR))
                // top-left corner
                path.addCurve(
                    to: CGPoint(x: af.minX + cornerR, y: af.maxY),
                    control1: CGPoint(x: af.minX, y: af.maxY - cornerR / 2),
                    control2: CGPoint(x: af.minX + cornerR / 2, y: af.maxY)
                )
                // top edge
                path.addLine(to: CGPoint(x: af.maxX - cornerR, y: af.maxY))
                // top-right corner
                path.addCurve(
                    to: CGPoint(x: af.maxX, y: af.maxY - cornerR),
                    control1: CGPoint(x: af.maxX - cornerR / 2, y: af.maxY),
                    control2: CGPoint(x: af.maxX, y: af.maxY - cornerR / 2)
                )
                // down the right side
                path.addLine(to: CGPoint(x: af.maxX, y: apexY + invR))
                // down the right inverse curve
                path.addCurve(
                    to: CGPoint(x: af.maxX + invR, y: apexY),
                    control1: CGPoint(x: af.maxX, y: apexY + invR / 2),
                    control2: CGPoint(x: af.maxX + invR / 2, y: apexY)
                )
                // right apex → horizontal → group-right (or apex tip
                // itself if active is the rightmost / only member).
                path.addLine(to: CGPoint(x: rightLineEnd, y: apexY))
            } else {
                // No active tab in this group — just a horizontal
                // underline along the strip's bottom edge, with the
                // same 5pt edge inset so adjacent active apexes
                // outside this group don't clip our line.
                path.move(to: CGPoint(x: leftInsetX, y: apexY))
                path.addLine(to: CGPoint(x: rightInsetX, y: apexY))
            }

            layer.path = path
            clipToVisibleTabs(layer, visibleX: visibleTabsX)
            // `NSColor(resource:).cgColor` resolves against
            // `NSAppearance.currentDrawing()`, which isn't pinned here
            // — `updateGroupBoundaryLayers` runs from `viewDidLayout`,
            // a layout callback (not a draw callback). Pin it to the
            // host view's appearance so the underline picks up the
            // same variant the chip dot uses.
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                layer.strokeColor = group.color.nsColor.cgColor
            }
        }
    }

    /// Hides what `layer` draws outside the span where normal tabs show, so
    /// a tab scrolled under the new-tab button or past the pinned tabs
    /// doesn't leave its outline there. Below `apexY` (the strip's bottom
    /// edge) the content frame stays whole.
    private func clipToVisibleTabs(_ layer: CAShapeLayer, visibleX: ClosedRange<CGFloat>?, keepingBelow apexY: CGFloat? = nil) {
        guard let visibleX else {
            layer.mask = nil
            return
        }
        let mask = (layer.mask as? CAShapeLayer) ?? CAShapeLayer()
        let bounds = view.bounds.insetBy(dx: -TabStripMetrics.Tab.idealWidth, dy: -TabStripMetrics.Tab.idealWidth)
        mask.frame = bounds
        let path = CGMutablePath()
        path.addRect(CGRect(x: visibleX.lowerBound, y: bounds.minY,
                            width: visibleX.upperBound - visibleX.lowerBound, height: bounds.height))
        if let apexY {
            path.addRect(CGRect(x: bounds.minX, y: bounds.minY,
                                width: bounds.width, height: apexY + 0.5 - bounds.minY))
        }
        var toMask = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
        mask.path = path.copy(using: &toMask)
        layer.mask = mask
    }

    private func clearGroupBoundaryLayers() {
        for (_, layer) in groupBoundaryLayers {
            layer.removeFromSuperlayer()
        }
        groupBoundaryLayers.removeAll()
    }
    
    // MARK: - Tab Management
    
    private func handleFocusingTabChanged(_ tab: Tab?) {
        guard let tab, let state = browserState else { return }

        let identifier = state.getTabIdentifier(for: tab)
        // Skip if already showing this exact tab. Identifier alone can
        // collide: when a bookmark-bound tab is detached (its `guidInLocalDB`
        // cleared as it joins a split) and then a fresh tab is opened with
        // the same bookmark guid via `customGuid`, both share the bookmark
        // guid as identifier even though they're different Chromium tabs.
        // If we relied on identifier alone we'd short-circuit here and the
        // old split-pane controller would stay mounted under the new tab's
        // focus, leaving the splitview on screen. Require the underlying
        // Chromium tab to match too.
        let alreadyShowingExactTab = identifier == currentTabIdentifier
            && currentWebContentController?.associatedTab?.guid == tab.guid

        guard !alreadyShowingExactTab else { return }

        // Mounted alone, a tab still waiting for its split would take its
        // partner, the current tab, out of the window (see
        // `BrowserState.tabsAwaitingSplit`).
        guard !state.tabsAwaitingSplit.contains(tab.guid) else { return }

        // Any move to a different tab invalidates a flying chat ghost. The
        // per-controller drop sites below miss the identifier-collision
        // case above, where the SAME controller is rebound to a different
        // Chromium tab and swaps its content without a controller switch.
        dropClosingAIChatGhost()
        // The incoming page is laid out at the narrowed size and has to be
        // told where it is, what of it shows, its corners and its stacking now.
        releaseContentSurfaceHold()

        // Clear status URL when switching tabs
        state.targetURL = ""

        // Get or create WebContentViewController for this tab
        let controller = getOrCreateWebContentController(for: tab, identifier: identifier)
        switchToWebContentController(controller)
        currentTabIdentifier = identifier
    }
    
    /// Drive the active tab's content mount after the window is restored from
    /// the Dock. A window created minimized never runs `viewWillAppear` for
    /// this controller (AppKit doesn't run appearance for a Dock/off-screen
    /// window, and deminiaturizing doesn't re-trigger it), so the `$focusingTab`
    /// subscription that mounts tab content was never installed. Re-run the
    /// appearance-time setup (idempotent) and drive the current tab.
    func mountActiveTabForRestore() {
        viewWillAppear()
        if let tab = browserState?.focusingTab {
            handleFocusingTabChanged(tab)
        }
    }

    /// Forces the active tab's new-tab page back to a clean state after a Space
    /// URL rule routed a new-tab navigation elsewhere. The active
    /// `WebContentViewController` owns whether that means a Chromium-rendered NTP
    /// or the native incognito NTP.
    func refreshActiveNewTab() {
        currentWebContentController?.resetToCleanNewTab()
    }

    private func handleTabsChanged(_ tabs: [Tab]) {
        guard let state = browserState else { return }
        
        // Build a set of current tab identifiers and chromium guids
        let currentIdentifiers = Set(tabs.map { state.getTabIdentifier(for: $0) })
        let currentTabGuids = Set(tabs.map { $0.guid })
        
        // Find controllers to remove - only remove if:
        // 1. The key (identifier) is not in currentIdentifiers, AND
        // 2. The controller's associatedTab.guid is not in currentTabGuids
        // This prevents removing controllers when identifier changes (e.g., pin/unpin)
        let controllersToRemove = webContentControllers.filter { key, controller in
            let identifierMismatch = !currentIdentifiers.contains(key)
            let tabGuid = controller.associatedTab?.guid ?? -1
            let tabStillExists = currentTabGuids.contains(tabGuid)
            
            // Only remove if identifier doesn't match AND tab no longer exists
            return identifierMismatch && !tabStillExists
        }.map { $0.key }
        
        for identifier in controllersToRemove {
            removeWebContentController(for: identifier)
        }
    }
    
    /// Resolve the controller owning `tab`'s content WITHOUT the
    /// `updateAssociatedTab` side effects of the focus-switch path. Used by a
    /// focused split pane's controller to borrow its PARTNER pane's content
    /// view — the native incognito NTP view is owned by the partner tab's
    /// controller, unlike `Tab.webContentView` which lives on the Tab itself.
    ///
    /// MUST stay side-effect-free with respect to mounting: it is called from
    /// inside `installSplitContent`, and running `updateAssociatedTab` here
    /// re-enters the partner's own mount path — with two native-NTP panes the
    /// two controllers then remount each other forever (stack overflow).
    /// Creating a missing controller is safe (init only stores the tab); the
    /// cascade lives in `updateAssociatedTab`, which this never calls.
    /// Deliberately does not read `currentWebContentController` (see the NB
    /// in `switchToWebContentController` about lookups reachable from
    /// `refreshContentForCurrentTab`).
    func splitPaneCompanionController(for tab: Tab) -> WebContentViewController? {
        guard let state = browserState else { return nil }
        let identifier = state.getTabIdentifier(for: tab)
        if let existing = webContentControllers[identifier] {
            return existing
        }
        if let byGuid = webContentControllers.first(where: { $0.value.associatedTab?.guid == tab.guid })?.value {
            return byGuid
        }
        let controller = WebContentViewController(state: state, tab: tab)
        controller.paintsOwnBackdrop = pagesPaintOwnBackdrop
        controller.hasContentSurface = hasContentSurface
        webContentControllers[identifier] = controller
        return controller
    }

    private func getOrCreateWebContentController(for tab: Tab, identifier: String) -> WebContentViewController {
        // Return existing controller if available
        if let existing = webContentControllers[identifier] {
            // Update the associated tab in case properties changed
            existing.updateAssociatedTab(tab)
            return existing
        }
        
        // Fallback: try to find controller by chromium guid if identifier is guidInLocalDB
        // This handles the case when a tab is moved to/from pinned (identifier changes)
        let chromiumGuidKey = String(tab.guid)
        if identifier != chromiumGuidKey, let existing = webContentControllers[chromiumGuidKey] {
            // Found controller with old key, migrate to new key
            webContentControllers.removeValue(forKey: chromiumGuidKey)
            webContentControllers[identifier] = existing
            existing.updateAssociatedTab(tab)
            AppLogInfo("🔄 [WebContent] Migrated controller from '\(chromiumGuidKey)' to '\(identifier)'")
            return existing
        }
        
        // Fallback: try to find controller by any guidInLocalDB that matches this tab's guid
        // This handles the case when a tab is moved out of pinned (identifier changes back to chromium guid)
        if let existingEntry = webContentControllers.first(where: { key, controller in
            controller.associatedTab?.guid == tab.guid && key != identifier
        }) {
            let oldKey = existingEntry.key
            let existing = existingEntry.value
            webContentControllers.removeValue(forKey: oldKey)
            webContentControllers[identifier] = existing
            existing.updateAssociatedTab(tab)
            AppLogInfo("🔄 [WebContent] Migrated controller from '\(oldKey)' to '\(identifier)' (by tab.guid)")
            return existing
        }
        
        // Create new controller with the associated tab
        let controller = WebContentViewController(state: browserState, tab: tab)
        controller.paintsOwnBackdrop = pagesPaintOwnBackdrop
        controller.hasContentSurface = hasContentSurface
        webContentControllers[identifier] = controller
        AppLogInfo("🆕 [WebContent] Created new controller for identifier '\(identifier)', tab.guid: \(tab.guid)")
        
        return controller
    }

    private func ensureSharedBookmarkBar() -> BookmarkBar? {
        if let sharedBookmarkBar {
            return sharedBookmarkBar
        }

        guard let state = browserState else { return nil }

        let bookmarkBar = BookmarkBar(browserState: state)
        bookmarkBar.onBookmarksChanged = { [weak self] bookmarkCount in
            guard let self else { return }
            self.sharedBookmarkBarHostController?.updateBookmarkBarVisibility(bookmarkCount: bookmarkCount)
        }
        sharedBookmarkBar = bookmarkBar
        return bookmarkBar
    }

    private func attachSharedBookmarkBar(to controller: WebContentViewController) {
        guard let bookmarkBar = ensureSharedBookmarkBar() else { return }

        if sharedBookmarkBarHostController === controller {
            controller.attachBookmarkBar(bookmarkBar)
            controller.updateBookmarkBarVisibility(bookmarkCount: bookmarkBar.bookmarkCount)
            return
        }

        sharedBookmarkBarHostController?.detachBookmarkBarIfAttached()
        controller.attachBookmarkBar(bookmarkBar)
        sharedBookmarkBarHostController = controller
        controller.updateBookmarkBarVisibility(bookmarkCount: bookmarkBar.bookmarkCount)
    }

    private func detachSharedBookmarkBar(from controller: WebContentViewController) {
        guard sharedBookmarkBarHostController === controller else { return }

        controller.detachBookmarkBarIfAttached()
        sharedBookmarkBarHostController = nil
    }

    private func prepareSharedBookmarkBarSlot(for controller: WebContentViewController) {
        guard let bookmarkBar = ensureSharedBookmarkBar() else { return }
        controller.updateBookmarkBarVisibility(bookmarkCount: bookmarkBar.bookmarkCount)
    }
    
    // MARK: - Content surface

    /// The window's content surface view (chromium ADR 0014), once installed
    /// by `installContentSurface`.
    private var contentSurfaceView: NSView?
    private var contentSurfaceFilterObservation: NSKeyValueObservation?
    private var contentSurfaceHosting: ContentSurfaceHosting?
    var contentSurfaceHostingForTesting: ContentSurfaceHosting? { contentSurfaceHosting }

    /// Whether the pages here draw through a content surface. Pushed to every
    /// page and the placeholder shell the way `paintsOwnBackdrop` is.
    var hasContentSurface: Bool { contentSurfaceView != nil }

    /// Installs the content surface's view just above `pageAreaBackdrop` and
    /// below every tab's view, which makes `contentContainer` its hosting
    /// container: every web view mounted below it (pages, split panes, the AI
    /// Chat panel, docked DevTools, the placeholder shell) draws through it,
    /// so the fills behind them go clear. Installed once; a page lifted into
    /// content fullscreen borrows the view (`lendContentSurface(to:)`) and it
    /// comes back here (`reclaimContentSurface`). Moving the view does not
    /// take the web views still in `contentContainer` off the surface:
    /// Chromium judges a web view's surface when that web view moves, and
    /// the web views below the surface's view's new superview when that
    /// view moves, so lending judges only the overlay's. One mounted here
    /// while the view is lent draws itself until the view comes back.
    ///
    /// Chromium creates one for every browser window whose page area the Mac
    /// client hosts: a Space instance, whose pages paint no backdrop of their
    /// own anyway, and a standalone Incognito window (chromium ADR 0016). A
    /// page painting its vibrancy backdrop would cover the surface, so once
    /// it is installed the pages and the placeholder shell paint none
    /// (`pagesPaintOwnBackdrop`); this container's own root view, below the
    /// surface, keeps painting where it does.
    private func installContentSurface(_ hostingView: NSView) {
        guard contentSurfaceView == nil else { return }
        contentSurfaceView = hostingView
        placeContentSurface(hostingView)
        // It sits under the same visual-effect views as the pages' own
        // Chromium views; see WebContentHostView.
        if let layer = hostingView.layer {
            contentSurfaceFilterObservation = WebContentHostView.observeVibrancyFilter(on: layer)
        }
        for controller in webContentControllers.values {
            controller.hasContentSurface = true
        }
        placeholderShell?.hasContentSurface = true
        bindCurrentPageFrameBackground()
        applyBackdropPainting()
        updatePageAreaBackdropCorners(panelDocked: browserState?.extensionSidePanel != nil)
        contentSurfaceHosting = ContentSurfaceHosting(container: contentContainer,
                                                      surfaceView: hostingView,
                                                      browserState: browserState) { [weak self] in
            // Cached, unmounted controllers are not children. Use the mounted
            // controllers rather than focusingTab, which can lead the UI.
            self?.children.compactMap { $0 as? WebContentViewController }
                .flatMap(\.contentSurfaceTabs) ?? []
        }
        AppLogInfo("[ContentSurface] [Container] installed windowId=\(browserState?.windowId ?? -1)")
    }

    /// The side `pinContentSurfaceToPagePanel` held at the window's edge.
    private var contentSurfaceSidebarEdge: NSRectEdge?

    /// Just above `pageAreaBackdrop`, below every tab's view.
    private func placeContentSurface(_ hostingView: NSView) {
        contentContainer.addSubview(hostingView, positioned: .above, relativeTo: pageAreaBackdrop)
        pinContentSurfaceToPagePanel(hostingView)
    }

    /// Over the page panel only, and clipped to it. Chromium draws a layout
    /// some frames after AppKit shows it, and until then the surface shows
    /// its last frame at its old size: one from a larger page area would
    /// run over the margins around the panel.
    ///
    /// On the sidebar's side it reaches the window's edge instead, where the
    /// page area's own frame clips it. The sidebar moves the page panel's
    /// edge on that side, on every step of a toggle: a surface pinned to it
    /// moved, and Chromium's last frame, drawn where the surface was, moved
    /// with it, the AI Chat beside the page and the page over it, until
    /// Chromium drew again. Held at the window's edge the surface neither
    /// moves nor resizes when the sidebar does. The cost: with the sidebar
    /// shown the surface is wider than the card by the sidebar, and Chromium
    /// allocates and fills that clipped-off part too.
    private func pinContentSurfaceToPagePanel(_ hostingView: NSView) {
        let layout = contentLayout
        let windowEdge = layout.layoutMode.isTraditional ? nil : hostingView.window?.contentView
        hostingView.snp.remakeConstraints { make in
            make.top.bottom.equalTo(pageAreaBackdrop)
            if let windowEdge, !layout.sidebarOnRight {
                make.leading.equalTo(windowEdge)
            } else {
                make.leading.equalTo(pageAreaBackdrop)
            }
            if let windowEdge, layout.sidebarOnRight {
                make.trailing.equalTo(windowEdge)
            } else {
                make.trailing.equalTo(pageAreaBackdrop)
            }
        }
        contentSurfaceSidebarEdge = windowEdge.map { _ in layout.sidebarOnRight ? .maxX : .minX }
        hostingView.clipsToBounds = true
        // Clipped to the card's rounded shape, not its rectangle: a late
        // frame would otherwise fill the card's corners square until
        // Chromium draws its own rounded one.
        hostingView.wantsLayer = true
        // Circular, as Chromium rounds the pages inside it.
        hostingView.layer?.cornerCurve = .circular
        hostingView.layer?.cornerRadius = contentLayout.containerCornerRadius
    }

    // MARK: - Full Screen Transition Mask

    /// Limits the content surface to the pages' cards while the window moves
    /// into or out of full screen, each card to where its page drew as the
    /// transition started. AppKit snapshots the window for its animation in
    /// the pass that resizes it, before Chromium draws the pages at their
    /// new size, so the animation showed the surface's last frame past the
    /// cards' edges leaving full screen, and the left page of a split across
    /// both panes. The live window, laid out anew, takes over when the
    /// animation ends. Off otherwise, where Chromium alone clips and rounds
    /// the pages.
    private var masksPagesForFullScreenTransition = false
    /// Where each page drew as the transition started
    /// (`ContentSurfaceHosting.pageClips`).
    private var pageClipsBeforeFullScreenTransition: [ObjectIdentifier: CGRect] = [:]
    /// The cards' shapes (`ContentSurfaceHosting.pageShapes`).
    private let fullScreenTransitionMask = CAShapeLayer()
    /// Ends a mask left by a transition that never posts its did-
    /// notification (AppKit failing it). The animation is a snapshot, so the
    /// live window hidden behind it loses nothing when this comes first.
    private var fullScreenTransitionMaskTimeout: DispatchWorkItem?
    private static let fullScreenTransitionMaskTimeout: TimeInterval = 2
    static var fullScreenTransitionMaskTimeoutForTesting: TimeInterval?

    private func setPagesMaskedForFullScreenTransition(_ masked: Bool) {
        fullScreenTransitionMaskTimeout?.cancel()
        fullScreenTransitionMaskTimeout = nil
        if masked, !masksPagesForFullScreenTransition {
            pageClipsBeforeFullScreenTransition = contentSurfaceHosting?.pageClips() ?? [:]
        } else if !masked {
            pageClipsBeforeFullScreenTransition = [:]
        }
        masksPagesForFullScreenTransition = masked
        updateFullScreenTransitionMask()
        guard masked else { return }
        let timeout = DispatchWorkItem { [weak self] in
            self?.setPagesMaskedForFullScreenTransition(false)
        }
        fullScreenTransitionMaskTimeout = timeout
        let delay = Self.fullScreenTransitionMaskTimeoutForTesting ?? Self.fullScreenTransitionMaskTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    /// Puts the mask on the surface's view, shaped to the pages as they are
    /// laid out now, or takes it off.
    private func updateFullScreenTransitionMask() {
        guard let contentSurfaceView, let layer = contentSurfaceView.layer else { return }
        // Every layout pass comes here (`viewDidLayout`); outside a transition,
        // with no mask on, there is nothing to put on or take off.
        guard masksPagesForFullScreenTransition || layer.mask === fullScreenTransitionMask else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard masksPagesForFullScreenTransition, let contentSurfaceHosting else {
            if layer.mask === fullScreenTransitionMask {
                layer.mask = nil
            }
            return
        }
        let cards = CGMutablePath()
        contentSurfaceHosting.pageShapes(in: contentSurfaceView, keptTo: pageClipsBeforeFullScreenTransition)
            .forEach { cards.addPath($0) }
        fullScreenTransitionMask.frame = layer.bounds
        fullScreenTransitionMask.path = cards
        layer.mask = fullScreenTransitionMask
    }

    /// Lends the surface's view to the page entering content fullscreen
    /// (`WebContentViewController.applyContentFullscreenState`): it goes to
    /// the bottom of `overlay` before the page's host view joins, so the
    /// lifted web views find it in their ancestry and keep drawing through
    /// it. Lifted alone they left the surface for a compositor of their own
    /// and showed nothing until its first frame, with the AppKit fullscreen
    /// transition holding the main thread meanwhile. The web views left here
    /// (the AI Chat panel, the placeholder page, a split partner) stay on the
    /// surface, below the lifted page.
    func lendContentSurface(to overlay: NSView) {
        guard let contentSurfaceView, contentSurfaceView.superview === contentContainer else { return }
        releaseContentSurfaceHold()
        contentSurfaceView.removeFromSuperview()
        overlay.addSubview(contentSurfaceView, positioned: .below, relativeTo: nil)
        contentSurfaceView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
        }
        // The card's rounded clip would show the Space's backdrop at the
        // screen's corners. `reclaimContentSurface` rounds it again.
        contentSurfaceView.layer?.cornerRadius = 0
        AppLogInfo("[ContentSurface] [Container] lent to content fullscreen windowId=\(browserState?.windowId ?? -1)")
    }

    /// Takes the surface's view back above `pageAreaBackdrop` when the page
    /// leaves content fullscreen, or its controller goes away up there. Done
    /// before the host view comes back, so its web views rejoin a tree the
    /// surface is already under.
    func reclaimContentSurface() {
        guard let contentSurfaceView, contentSurfaceView.superview !== contentContainer else { return }
        contentSurfaceView.removeFromSuperview()
        placeContentSurface(contentSurfaceView)
        AppLogInfo("[ContentSurface] [Container] reclaimed from content fullscreen windowId=\(browserState?.windowId ?? -1)")
    }

    /// Holds the surface's view at its current frame while the extension
    /// side panel slides in. That slide is a Core Animation one, which sets
    /// `contentContainer` to its end frame at once; the surface would shrink
    /// with it and cut the page short while its card still narrows, leaving
    /// the backdrop between the page and the incoming panel. Held, it keeps
    /// room for the page, which follows its card on every frame
    /// (`ContentSurfaceHosting.isHeld`). Does nothing while already held.
    private func holdContentSurfaceForPanelSlide() {
        guard let contentSurfaceView, let contentSurfaceHosting, !contentSurfaceHosting.isHeld,
              contentSurfaceView.superview === contentContainer else { return }
        let frame = contentSurfaceView.frame
        contentSurfaceView.snp.removeConstraints()
        contentSurfaceView.translatesAutoresizingMaskIntoConstraints = true
        contentSurfaceView.frame = frame
        contentSurfaceHosting.isHeld = true
    }

    /// Lets the surface's view go once the slide ends, or
    /// sooner when a tab switch, the current tab's close, the panel's close or
    /// content fullscreen cuts it short. Does nothing unless held.
    private func releaseContentSurfaceHold() {
        guard let contentSurfaceHosting, contentSurfaceHosting.isHeld else { return }
        contentSurfaceHosting.isHeld = false
        guard let contentSurfaceView, contentSurfaceView.superview === contentContainer else { return }
        pinContentSurfaceToPagePanel(contentSurfaceView)
    }

    /// Over a content surface the page card is clear and this backdrop shows
    /// through it, so it squares its right corners with the card's while the
    /// extension side panel is docked (see
    /// `WebContentViewController.updateLeftContainerStyle`).
    private func updatePageAreaBackdropCorners(panelDocked: Bool) {
        guard hasContentSurface else { return }
        pageAreaBackdrop.layer?.maskedCorners = panelDocked
            ? [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner,
               .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
    }

    // MARK: - Placeholder Shell

    /// Mount the placeholder shell inside `contentContainer` and ask it to
    /// host the placeholder WebContents NSView, unless the window shows no
    /// placeholder page (`BrowserState.showsPlaceholderPage`). Idempotent:
    /// re-mounts the nativeView on the existing shell if one is already
    /// attached.
    @MainActor
    private func attachPlaceholderShell() {
        guard let wrapper = browserState?.placeholderWrapper,
              let nativeView = wrapper.nativeView else {
            AppLogWarn("🦖 [Container] attachPlaceholderShell: no wrapper/nativeView")
            return
        }

        let shell: PlaceholderShellViewController
        if let existing = placeholderShell {
            shell = existing
        } else {
            shell = PlaceholderShellViewController(browserState: browserState)
            shell.paintsOwnBackdrop = pagesPaintOwnBackdrop
            shell.hasContentSurface = hasContentSurface
            addChild(shell)
            contentContainer.addSubview(shell.view)
            shell.view.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
            placeholderShell = shell
        }
        guard browserState?.showsPlaceholderPage == true else {
            AppLogInfo("🦖 [Container] attached placeholder shell, no page")
            return
        }
        shell.mountPlaceholderNativeView(nativeView)

        // Focus the placeholder so the user can immediately press Space to
        // start the dino game without first clicking the canvas.
        // Two-step focus matches WebContentViewController.focusWebContent:
        //   1. Cocoa-level: window.makeFirstResponder routes Cocoa events.
        //   2. Chromium-level: wrapper.focus() routes Chromium's internal
        //      focus tracker so the renderer receives keystrokes. Without
        //      it, makeFirstResponder alone may leave the renderer in a
        //      "not focused" state and keyDown events go nowhere.
        // wrapper.focus() may silently fail if chrome://dino hasn't
        // committed navigation yet (URL=nil), but the page loads fast
        // enough that the first user keystroke arrives after commit.
        // A background Space of the shared shell must not take focus.
        if browserState?.windowController?.isPresentedOrLegacy ?? true {
            nativeView.window?.makeFirstResponder(nativeView)
            if wrapper.responds(to: #selector(WebContentWrapper.focus)) {
                wrapper.focus()
            }
        }

        AppLogInfo("🦖 [Container] attached placeholder shell + focused")
    }

    /// Tear down the placeholder shell. Synchronous structural cleanup —
    /// `BrowserState.exitPlaceholderMode` already removed the underlying
    /// NSView from the hierarchy (the Combine sink fires synchronously).
    /// See spec §9.1.
    @MainActor
    private func detachPlaceholderShell() {
        placeholderShell?.unmountPlaceholderNativeView()
        placeholderShell?.view.removeFromSuperview()
        placeholderShell?.removeFromParent()
        placeholderShell = nil
        AppLogInfo("🦖 [Container] detached placeholder shell")
    }

    // MARK: - Extension side panel (window-level right slot)

    /// Mount the extension side panel's NSView in the window-level right
    /// slot, creating the slot on first open. Re-mounts on content change
    /// (the bridge pushes a new wrapper when the shown panel is replaced).
    /// The mount ordering (addSubview first, then
    /// translatesAutoresizingMaskIntoConstraints, then snp) mirrors the
    /// placeholder shell — the ordering AppKit needs for out-of-band
    /// Chromium WebContents views to render. A fresh open slides the slot
    /// in from the right edge (AI Chat's expand feel); a content
    /// replacement swaps the payload in place, matching Chrome's
    /// no-animation tab-switch recomputation.
    ///
    /// Internal (not private) only so layout tests can drive the slot
    /// directly; production traffic must keep flowing through the
    /// `BrowserState.$extensionSidePanel` sink above.
    @MainActor
    func attachExtensionSidePanel(_ panel: BrowserState.ExtensionSidePanelState) {
        guard let nativeView = panel.wrapper.nativeView else {
            AppLogWarn("[ExtSidePanel] [Container] attach: wrapper has no nativeView")
            return
        }
        // A reopen while the previous panel is still sliding out: drop the
        // outgoing ghost immediately so two cards never overlap.
        if let closing = closingExtensionSidePanelView {
            closing.removeFromSuperview()
            closingExtensionSidePanelView = nil
        }
        let isFreshOpen = extensionSidePanelView == nil
        let panelView: ExtensionSidePanelView
        if let existing = extensionSidePanelView {
            panelView = existing
        } else {
            panelView = ExtensionSidePanelView(
                initialWidth: extensionSidePanelPreferredWidth)
            panelView.onCloseRequested = { [weak self] in
                self?.browserState?.requestExtensionSidePanelClose()
            }
            view.addSubview(panelView)
        }
        panelView.updateHeader(displayName: panel.displayName,
                               iconPNG: panel.iconPNG)

        let hostView = panelView.contentHostView
        if nativeView.superview !== hostView {
            nativeView.removeFromSuperview()
            hostView.addSubview(nativeView)
            nativeView.translatesAutoresizingMaskIntoConstraints = false
            nativeView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
        }

        if isFreshOpen {
            slideInExtensionSidePanel(panelView)
        }
        if isFreshOpen, browserState?.windowController?.isPresentedOrLegacy ?? true {
            // Chrome focuses the panel when it opens; mirror the placeholder
            // shell's two-step focus so typing lands in the panel page
            // without a click. Content changes (tab-switch recomputation)
            // must not steal focus, hence fresh-open only.
            nativeView.window?.makeFirstResponder(nativeView)
            if panel.wrapper.responds(to: #selector(WebContentWrapper.focus)) {
                panel.wrapper.focus()
            }
        }
        AppLogInfo("[ExtSidePanel] [Container] attached panel extensionId=\(panel.extensionId) freshOpen=\(isFreshOpen)")
    }

    /// Settle a freshly opened panel into the right slot, animating it in
    /// from the window's right edge while the page area shrinks in the same
    /// animation group (matching the AI Chat expand: default
    /// NSAnimationContext duration).
    /// The panel starts frame-driven just off-screen; re-installing its
    /// constraints inside the group makes the implicit animation
    /// interpolate every affected frame to the settled layout.
    @MainActor
    private func slideInExtensionSidePanel(_ panelView: ExtensionSidePanelView) {
        extensionSidePanelView = panelView
        guard !skipsPanelSlideAnimation else {
            if prefersReducedMotion() {
                _ = currentWebContentController?.collapseAIChatForPanelTransition(ghostIn: nil)
            }
            remakeContentLayout()
            settlePanelTransitionOuterBorder()
            return
        }

        view.layoutSubtreeIfNeeded()
        // An expanded AI Chat must leave the split layout before this
        // group targets the narrowed container: the mutex sweep in
        // `BrowserState.updateExtensionSidePanel` flips the tab model only
        // after the panel publish, and its per-tab observer lands a turn
        // later — so this turn's constraint solution would still contain
        // the expanded chat and the animation would drag the chat card
        // left. The chat detaches now (state first) and its snapshot ghost
        // slides out to the right edge — the slide-out afterglow pattern
        // of `detachExtensionSidePanel`, mirrored. The item flip stays
        // un-laid-out until the panel group's layout pass so the page
        // pane's reflow rides the same implicit animation.
        let chatGhost = currentWebContentController?
            .collapseAIChatForPanelTransition(ghostIn: view)
        if let chatGhost {
            dropClosingAIChatGhost()
            closingAIChatGhostView = chatGhost
            view.addSubview(chatGhost, positioned: .above, relativeTo: panelView)
            AppLogInfo("[ExtSidePanel] [Container] chat ghost sliding out for panel open")
            // The slide kicks off one turn later, NOT inside the panel
            // group below: the ghost only enters the layer tree at this
            // turn's commit, and a same-transaction frame change is
            // coalesced into that first commit instead of animating — the
            // ghost pops straight off-screen and the chat appears to
            // vanish (observed on-device). One turn later it animates
            // from its committed on-screen frame; the single-frame
            // stagger against the panel group is the same offset the
            // approved panel-close ↔ chat-expand transition has.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.closingAIChatGhostView === chatGhost
                else { return }
                NSAnimationContext.runAnimationGroup({ context in
                    context.allowsImplicitAnimation = true
                    chatGhost.frame.origin.x =
                        self.view.bounds.maxX + self.contentLayout.edgeSpacing
                }, completionHandler: { [weak self] in
                    guard let self,
                          self.closingAIChatGhostView === chatGhost
                    else { return }
                    chatGhost.removeFromSuperview()
                    self.closingAIChatGhostView = nil
                })
            }
        }
        // Off-screen starting frame. y/height only approximate the settled
        // slot (they assume the default non-flipped geometry); any offset
        // is absorbed by the animation converging on the constraint
        // solution.
        let containerFrame = contentContainer.frame
        let panelInset = CGFloat(WebContentConstant.contentEdgeSpacing)
        panelView.translatesAutoresizingMaskIntoConstraints = true
        panelView.frame = NSRect(
            x: view.bounds.maxX + contentLayout.edgeSpacing,
            y: containerFrame.minY + contentLayout.edgeSpacing + panelInset,
            width: ExtensionSidePanelView.clampedWidth(extensionSidePanelPreferredWidth),
            height: max(0, containerFrame.height - contentLayout.edgeSpacing
                        - panelInset * 2))
        // Pre-seed the frame-interior fill frame-driven at the panel's
        // off-screen origin so the animation group slides both in
        // together; remakeContentLayout switches it to constraints.
        let backdrop = ensureExtensionSidePanelFrameBackdrop()
        backdrop.translatesAutoresizingMaskIntoConstraints = true
        backdrop.frame = NSRect(
            x: panelView.frame.minX,
            y: panelView.frame.minY - panelInset,
            width: panelView.frame.width + panelInset,
            height: panelView.frame.height + panelInset * 2)

        let pageController = currentWebContentController
        holdContentSurfaceForPanelSlide()
        let transition = pageController?.beginPanelTransition()
        NSAnimationContext.runAnimationGroup({ context in
            if let duration = Self.panelSlideDurationForTesting {
                context.duration = duration
            }
            context.allowsImplicitAnimation = true
            panelView.translatesAutoresizingMaskIntoConstraints = false
            remakeContentLayout()
            view.layoutSubtreeIfNeeded()
            // A slide-out this one cut short left the page split mid-flight.
            pageController?.retargetContentSplitForPanelTransition()
        }, completionHandler: { [weak self, weak pageController] in
            // First, so the surface below is let go at the aligned size.
            if let transition {
                pageController?.finishPanelTransition(transition)
            }
            self?.releaseContentSurfaceHold()
            // The group's layout pass already derived the outline from the
            // settled geometry; with the panel mounted its right edge stays
            // pinned to the window margin, so the slide shows the full-width
            // frame throughout. Re-derive once more now that it has landed.
            self?.settlePanelTransitionOuterBorder()
        })
    }

    /// Drops a mid-flight AI Chat ghost. The snapshot belongs to the pane
    /// it was captured from: once another controller takes over the
    /// content area (tab switch, current-tab close) the afterglow would
    /// parade the previous tab's chat pixels over the new content, so it
    /// goes down with its pane instead of finishing the slide.
    private func dropClosingAIChatGhost() {
        closingAIChatGhostView?.removeFromSuperview()
        closingAIChatGhostView = nil
    }

    /// Remove the right slot, sliding the card out to the right edge while
    /// the page area grows back (AI Chat's collapse feel). The Chromium
    /// panel NSView still detaches SYNCHRONOUSLY inside this sink —
    /// `BrowserState.updateExtensionSidePanel` publishes the close before
    /// its backstop detach precisely so the still-attached view can be
    /// snapshotted here first (Chromium may destroy it right after the
    /// bridge push returns); the slide-out shows that snapshot instead.
    /// State flips first (`extensionSidePanelView` nils out, the layout
    /// funnel returns to the no-panel solution); the ghost card animating
    /// off-screen is pure afterglow.
    ///
    /// Internal (not private) only so layout tests can drive the slot
    /// directly; production traffic must keep flowing through the
    /// `BrowserState.$extensionSidePanel` sink above.
    @MainActor
    func detachExtensionSidePanel() {
        guard let panelView = extensionSidePanelView else { return }
        extensionSidePanelPreferredWidth = panelView.preferredWidth

        // A chat ghost from the opening transition must not outlive the
        // panel: when this close comes from the AI Chat mutex the real
        // chat is about to re-expand exactly where the ghost still flies.
        dropClosingAIChatGhost()
        releaseContentSurfaceHold()

        let skipsAnimation = skipsPanelSlideAnimation
        // Window-server snapshot of the closing content (`WebContentSnapshotter`
        // — local snapshot APIs return blank for the remote Chromium layer).
        // Best effort: without it the card slides out with its header over
        // an empty background.
        let snapshot = skipsAnimation ? nil : WebContentSnapshotter.captureOnScreen(
            panelView.contentHostView, resolution: .bestResolution)
        for subview in panelView.contentHostView.subviews {
            subview.removeFromSuperview()
        }
        if let snapshot {
            let imageView = NSImageView()
            imageView.image = snapshot
            imageView.imageScaling = .scaleAxesIndependently
            imageView.frame = panelView.contentHostView.bounds
            panelView.contentHostView.addSubview(imageView)
        }

        extensionSidePanelView = nil

        if skipsAnimation {
            panelView.removeFromSuperview()
            extensionSidePanelFrameBackdrop?.removeFromSuperview()
            extensionSidePanelFrameBackdrop = nil
            remakeContentLayout()
        } else {
            closingExtensionSidePanelView = panelView
            let pageController = currentWebContentController
            let transition = pageController?.beginPanelTransition()
            NSAnimationContext.runAnimationGroup({ context in
                if let duration = Self.panelSlideDurationForTesting {
                    context.duration = duration
                }
                context.allowsImplicitAnimation = true
                // Freeze the card at its current frame, then slide it off
                // the right edge; the layout funnel (no-panel solution now)
                // animates the page area back to full width in the same
                // group.
                let frozenFrame = panelView.frame
                panelView.snp.removeConstraints()
                panelView.translatesAutoresizingMaskIntoConstraints = true
                panelView.frame = frozenFrame
                // The frame-interior fill stays put (frozen, not slid): the
                // re-expanding page container covers it during the group,
                // so removing it with the ghost is invisible. Sliding it
                // with the card would expose window background behind the
                // ghost mid-flight. Demote it below contentContainer for
                // the ride — while mounted it sits above the container (to
                // cover the vibrancy strip), but here the growing page must
                // paint over it.
                if let backdrop = extensionSidePanelFrameBackdrop {
                    let backdropFrame = backdrop.frame
                    backdrop.snp.removeConstraints()
                    backdrop.translatesAutoresizingMaskIntoConstraints = true
                    backdrop.frame = backdropFrame
                    view.addSubview(backdrop, positioned: .below,
                                    relativeTo: contentContainer)
                }
                remakeContentLayout()
                panelView.frame.origin.x =
                    view.bounds.maxX + contentLayout.edgeSpacing
                view.layoutSubtreeIfNeeded()
                // A slide-in this one cut short left the page split mid-flight.
                pageController?.retargetContentSplitForPanelTransition()
            }, completionHandler: { [weak self, weak pageController] in
                if let transition {
                    pageController?.finishPanelTransition(transition)
                }
                self?.settlePanelTransitionOuterBorder()
                guard let self, self.closingExtensionSidePanelView === panelView
                else { return }
                panelView.removeFromSuperview()
                self.closingExtensionSidePanelView = nil
                self.extensionSidePanelFrameBackdrop?.removeFromSuperview()
                self.extensionSidePanelFrameBackdrop = nil
            })
        }
        settlePanelTransitionOuterBorder()
        AppLogInfo("[ExtSidePanel] [Container] detached panel slot")

        // Closing the panel usually leaves the window with no meaningful
        // first responder: the panel content is already off the hierarchy
        // (BrowserState detached it synchronously) and the header's close
        // button died with the slot. Hand focus back to the page — the same
        // destination Chrome picks after a side panel closes. Skip when
        // something else (omnibox, sidebar) legitimately holds focus.
        // Deferred one turn: this sink runs inside Chromium's synchronous
        // bridge push, where focus work could re-enter Chromium; the hop
        // also skips the restore naturally when the window is being torn
        // down (view.window is gone by the time it fires).
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.extensionSidePanelView == nil,
                  let window = self.view.window,
                  window.firstResponder == nil || window.firstResponder === window
            else { return }
            self.currentWebContentController?.focusWebContent()
        }
    }

    /// Re-derives the content outline from the settled layout at the end of
    /// a panel transition. `viewDidLayout` settles the page subtree before
    /// it reads the card frame, so a transition's own layout pass already
    /// lands the outline on the post-transition geometry; this forces that
    /// pass where none is pending yet (the no-animation path) and re-derives
    /// once more at a completion, which runs outside any layout pass.
    private func settlePanelTransitionOuterBorder() {
        view.layoutSubtreeIfNeeded()
        updateContentOuterBorder()
    }

    /// Mounts `controller`'s view as the current tab and removes every other
    /// tab view in the same turn (see "Tab switch" above).
    private func switchToWebContentController(_ controller: WebContentViewController) {
        controller.usesWindowDragNotch = windowDragNotch.usesHoverNotch
        if let current = currentWebContentController, current !== controller {
            // Outgoing focused VC no longer owns the split host — drop its
            // partner-crash subscription (its own observers won't re-run).
            current.cancelPartnerCrashSubscription()
            // A chat ghost snapped from the outgoing pane must not slide
            // over the incoming tab's content.
            dropClosingAIChatGhost()
            // Pressing a sidebar row focuses the dragged tab, and the drag
            // hands focus back once it is over the page: a split creation
            // preview may sit on the controller that is leaving. Its page
            // goes back now; the incoming controller takes the preview over
            // below.
            current.cancelSplitCreationPreview()
        }

        // Add new controller
        if controller.parent !== self {
            addChild(controller)
        }

        let controllerView = controller.view
        prepareSharedBookmarkBarSlot(for: controller)

        // Add new view on top
        if controllerView.superview !== contentContainer {
            // A view not at the page area's size (never shown, so 0x0, or
            // away while the window was resized) is laid out at that size
            // while it is still out of the window, so its web view joins the
            // window at its final size. A web view resized after joining gets
            // its new size embedded with a zero deadline, and the grown strip
            // shows the gutter until the page's next frame (mac ADR 0011). A
            // view already at that size skips the layout: it costs about 3 ms
            // even when nothing changes, and a rapid close's successor that
            // joins that much later mostly reaches the screen two frames
            // later. Its subtree's dirty flags cannot stand in for the size
            // check: a split view in it always reports pending constraints.
            // As before the off-window layout, a layout change made inside it
            // while away at the same size (the bookmark bar toggled on a new
            // tab page) lands after it joins. A pending window layout is
            // settled first, or the bounds read here are stale (see the sweep
            // at the end).
            view.layoutSubtreeIfNeeded()
            if controllerView.frame.size != contentContainer.bounds.size {
                controllerView.frame = contentContainer.bounds
                controllerView.layoutSubtreeIfNeeded()
            }
            contentContainer.addSubview(controllerView)
            controllerView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
        } else {
            // If already in container, bring to front
            contentContainer.addSubview(controllerView, positioned: .above, relativeTo: nil)
        }

        attachSharedBookmarkBar(to: controller)

        willMountControllerForTesting?(controller)
        // Re-mount content before we mark this controller as current.
        // For split tabs, the partner's webContentView may have been
        // reparented into another controller's split host. For tabs whose
        // split was dissolved while they were inactive, a stale split host
        // may still be hanging around. In both cases this reconciles.
        //
        // NB: code reachable from `refreshContentForCurrentTab` must NOT read
        // `currentWebContentController` — it still points at the outgoing VC
        // until the assignment below. Today the reachable code stays inside
        // the controller's own host; if you add a container-level lookup,
        // consult the `controller` parameter explicitly instead.
        //
        // The container's first mount, the cold one (a Space's first reveal,
        // a new window), leaves a never-shown tab's content to the
        // controller's deferred update, so its web view joins the window one
        // turn later, after the Chromium work queued behind this turn. When it
        // joined here, the main-thread work that follows the join held up the
        // tab's navigation commit and first frame (mac ADR 0011). With nothing
        // mounted before there is no outgoing page or split to move in this
        // turn. A later mount with nothing current, such as the successor of
        // a closed tab, joins at once: that tab can already draw, and a turn
        // later only shows the backdrop longer.
        if hasMountedTab || !controller.hasDeferredContentUpdate {
            controller.refreshContentForCurrentTab()
        }
        hasMountedTab = true

        // Unmount only now, unlike Kiosk: a split's two pages and its shared
        // AI Chat panel have just moved over from the outgoing view while it
        // was still in the window, which spares them a windowless transition.
        unmountTabViews(except: controller)

        currentWebContentController = controller
        // Now the focused split host (if in a split) — watch the partner pane's
        // crashState so a non-focused-pane crash shows without a focus switch.
        controller.updatePartnerCrashSubscription()
        if let preview = splitCreationPreview {
            // Already where the drag wants it, without the slide: the page
            // only just came on screen.
            controller.setSplitCreationPreview(layout: preview.layout,
                                               newPaneIsPrimary: preview.newPaneIsPrimary,
                                               animated: false)
        }
        // A split drop that opened its page in a new tab ends here: the page
        // the card stood for is on screen.
        contentContainer.releaseDropHint()
        // Force a full layout sweep before reading splitViewContainer's frame.
        // Otherwise — if the window was just resized (e.g. titlebar
        // double-click zoom) and a layout pass is still pending — the convert
        // chain (splitViewContainer → controller.view → contentContainer →
        // self.view) returns a stale rect, and the path gets drawn at the
        // previous size until the next viewDidLayout corrects it.
        view.layoutSubtreeIfNeeded()
        if let slot = addPanePreviewSlot, addPanePreviewController !== controller {
            // After the sweep: the panes are pinned at the size they have
            // now. Without the slide, as above.
            addPanePreviewController?.setSplitInsertionPreview(slot: nil)
            addPanePreviewController = controller
            controller.setSplitInsertionPreview(slot: slot, animated: false)
        }
        updateContentOuterBorder()
        if let pending = pendingPageMount, pending.tabId == controller.associatedTab?.guid {
            pendingPageMount = nil
            pending.completion(controller.webPanelView)
        }
        onPageMounted?()
    }

    /// Removes every tab view except `controller`'s from `contentContainer`.
    /// An outgoing tab's web views leave the window here, so Chromium hides
    /// that tab in this turn.
    private func unmountTabViews(except controller: WebContentViewController) {
        for case let other as WebContentViewController in children where other !== controller {
            detachSharedBookmarkBar(from: other)
            other.view.removeFromSuperview()
            other.removeFromParent()
        }
    }

    private func removeWebContentController(for identifier: String) {
        guard let controller = webContentControllers[identifier] else { return }

        detachSharedBookmarkBar(from: controller)

        // If this is the current controller, remove from view
        if controller === currentWebContentController {
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            currentWebContentController = nil
            currentTabIdentifier = nil
            // A chat ghost snapped from the removed pane dies with it.
            dropClosingAIChatGhost()
            releaseContentSurfaceHold()
            // Clear the unified outline so it doesn't linger over the now
            // detached content area until the next focus/layout pass.
            updateContentOuterBorder()
        }
        
        // Remove from dictionary
        webContentControllers.removeValue(forKey: identifier)
    }
    
    // MARK: - Layout Mode
    
    private func updateTitlebarAwareArea() {
        let layout = contentLayout
        let usesHoverNotch = layout.layoutMode == .performance && layout.edgeToEdgeEnabled
            && !layout.isFullScreen && browserState?.isKioskWindow == false
        let hoverNotchChanged = windowDragNotch.usesHoverNotch != usesHoverNotch
        windowDragNotch.usesHoverNotch = usesHoverNotch
        windowDragNotch.layer?.zPosition = usesHoverNotch ? LayerZIndex.windowDragNotch : 0
        if hoverNotchChanged {
            updateWindowDragNotchHorizontalConstraints()
            // Top-down, so each overlay lands below the higher-ranked one already placed.
            view.subviews.compactMap { $0 as? PageOverlayView }.reversed().forEach(installPageOverlay)
        }
        currentWebContentController?.usesWindowDragNotch = usesHoverNotch
        titleAwareAreaHeightConstraint?.update(
            offset: usesHoverNotch ? WindowDragNotchView.hoverBandHeight : layout.titleAwareAreaHeight
        )
    }

    private func updateLayoutForMode() {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        let traditionalLayout = layoutMode.isTraditional

        updateTitlebarAwareArea()
        
        if traditionalLayout {
            // Traditional layout (horizontal tabs): show topBar
            tabStripBarController?.view.isHidden = false
            tabStripBarController?.setActive(true)
            topBarHeightConstraint?.update(offset: WebContentConstant.topBarHeight)
            topBarTopConstraint?.update(inset: contentLayout.topEdgeSpacing == 0 ? 0 : WebContentConstant.edgesSpacing - 2) // align with traffic light
        } else {
            // Vertical sidebar layout: hide topBar
            tabStripBarController?.setActive(false)
            tabStripBarController?.view.isHidden = true
            topBarHeightConstraint?.update(offset: 0)
            topBarTopConstraint?.update(inset: contentLayout.topEdgeSpacing)
        }

        updateContentOuterBorder()
        updatePageAreaBackdropLeadingInset()
        pageAreaBackdropTrailingBottomConstraint?.update(inset: contentLayout.edgeSpacing)
        pageAreaBackdrop.layer?.cornerRadius = contentLayout.containerCornerRadius
        if let contentSurfaceView, contentSurfaceView.superview === contentContainer {
            contentSurfaceView.layer?.cornerRadius = contentLayout.containerCornerRadius
            let sidebarEdge: NSRectEdge? = contentLayout.layoutMode.isTraditional
                ? nil : (contentLayout.sidebarOnRight ? .maxX : .minX)
            if sidebarEdge != contentSurfaceSidebarEdge, contentSurfaceHosting?.isHeld != true {
                pinContentSurfaceToPagePanel(contentSurfaceView)
            }
        }
        extensionSidePanelFrameBackdrop?.layer?.cornerRadius = contentLayout.containerCornerRadius
        remakeContentLayout()
        contentContainer.needsLayout = true
    }

    /// Lays the pages out `inset` in from the card's edge on the sidebar's
    /// side while a sidebar toggle is in flight; the card keeps its frame
    /// (`ShellSplitView.pageInsetInFlight`). Each step goes to the mounted
    /// pages only; the landing's 0 to every page, so one unmounted mid-flight
    /// does not keep a step.
    func setSidebarInsetInFlight(_ inset: CGFloat) {
        let controllers = inset == 0
            ? Array(webContentControllers.values)
            : children.compactMap { $0 as? WebContentViewController }
        for controller in controllers {
            controller.sidebarInsetInFlight = inset
        }
    }

    /// While a sidebar toggle is in flight the page is laid out at widths
    /// Chromium draws some frames late, and past its last frame the backdrop
    /// shows. Painted in the page's own background then, that is no strip.
    /// Only for a card holding one page: a split's other pane or the AI Chat
    /// beside the page shows the backdrop through its clear fill.
    /// False puts the card's color back. A framework without
    /// `pageBackgroundColor(forTabId:windowId:)` (2.18.0 and earlier) keeps
    /// the card's color, as before the call existed.
    func setBackdropPaintsPageBackground(_ paints: Bool) {
        guard hasContentSurface else { return }
        guard paints, let controller = currentWebContentController,
              controller.contentSurfaceTabs.count == 1, !controller.isPageCardSeparated,
              let tab = browserState?.focusingTab, let windowId = browserState?.windowId,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.pageBackgroundColor(forTabId:windowId:))),
              let color = bridge.pageBackgroundColor(
                  forTabId: Int64(tab.guid), windowId: Int64(windowId)),
              color.alphaComponent == 1
        else {
            bindCurrentPageFrameBackground()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pageAreaBackdrop.layer?.backgroundColor = color.cgColor
        CATransaction.commit()
    }

    /// The page card's frame in `view`, its corner radius, and its margin on
    /// the sidebar's side with the sidebar collapsed.
    func pageCardOutline(in view: NSView) -> (frame: NSRect, cornerRadius: CGFloat, margin: CGFloat) {
        (pageAreaBackdrop.convert(pageAreaBackdrop.bounds, to: view),
         contentLayout.containerCornerRadius, contentLayout.edgeSpacing)
    }

    /// Mirror of `WebContentViewController.updateSplitViewLeadingInset`, so
    /// the backdrop hugs the same leading edge the mounted panel uses.
    private var pageAreaInsets: (leading: CGFloat, trailing: CGFloat) {
        contentLayout.pageInsets(sidebarCollapsed: browserState?.sidebarTakesPageSpace != true)
    }

    /// Called from `updateLayoutForMode`, which already re-runs on layout-mode
    /// and sidebar-collapse changes. A bottom transcript dock shares the page
    /// panel's left edge, so it follows the same inset.
    private func updatePageAreaBackdropLeadingInset() {
        let inset = pageAreaInsets.leading
        pageAreaBackdropLeadingConstraint?.update(inset: inset)
        pageAreaBackdropTrailingConstraint?.update(inset: pageAreaInsets.trailing)
    }

    // MARK: - AI Chat Toggle
    
    /// Toggle AI Chat for the current tab
    /// This toggles the AI Chat state on the currently focused tab
    func toggleAIChat(trigger: BrowserState.AIChatSidebarOpenTrigger = .button) {
        guard browserState?.groupOverviewState == nil else { return }
        // Toggle on the current WebContentViewController (which will update the associated tab)
        if let controller = currentWebContentController {
            controller.toggleAIChatInTraditionalLayout(trigger: trigger)
        } else {
            // Fallback: directly toggle the focusingTab's state
            if let tab = browserState?.focusingTab {
                if tab.aiChatCollapsed {
                    browserState?.prepareAIChatSidebarOpen(trigger: trigger)
                }
                tab.toggleAIChat()
            }
        }
    }

    // =========================================================================
    // DevTools embedding
    // =========================================================================

    /// Find the WebContentViewController managing a given Chromium tab ID.
    func findController(forTabId tabId: Int) -> WebContentViewController? {
        webContentControllers.values.first { $0.associatedTab?.guid == tabId }
    }

    /// True when the inspected tab is part of a split currently mounted by
    /// the visible WebContentViewController. In that case DevTools must dock
    /// into the matching pane's container — routing through the inspected
    /// tab's own (offscreen) controller would dump DevTools into a hostView
    /// that isn't in the window hierarchy.
    private func mountedSplitPane(forInspectedTabId tabId: Int)
        -> (controller: WebContentViewController, pane: Int)? {
        guard let state = browserState,
              let group = state.splitGroup(forTabId: tabId),
              let slot = group.slot(of: tabId),
              let mounted = currentWebContentController,
              let mountedTabId = mounted.associatedTab?.guid,
              group.contains(tabId: mountedTabId) else { return nil }
        return (mounted, slot)
    }

    /// Called when Chromium attaches docked DevTools to a tab.
    func handleDevToolsDidAttach(tabId: Int, devToolsView: NSView) {
        if let target = mountedSplitPane(forInspectedTabId: tabId) {
            target.controller.attachDevToolsToPane(tabId: tabId,
                                                   pane: target.pane,
                                                   devToolsView: devToolsView)
            return
        }
        guard let controller = findController(forTabId: tabId) else {
            AppLogInfo("[DevTools] No controller found for tabId=\(tabId)")
            return
        }
        controller.attachDevTools(view: devToolsView)
    }

    /// Called when Chromium detaches DevTools from a tab (closed or undocked).
    func handleDevToolsDidDetach(tabId: Int) {
        if let target = mountedSplitPane(forInspectedTabId: tabId) {
            target.controller.detachDevToolsFromPane(tabId: tabId, pane: target.pane)
            return
        }
        guard let controller = findController(forTabId: tabId) else {
            AppLogInfo("[DevTools] No controller found for tabId=\(tabId)")
            return
        }
        controller.detachDevTools()
    }

    /// Called when DevTools JS updates the inspected page bounds.
    func handleUpdateInspectedPageBounds(tabId: Int, bounds: CGRect, hide: Bool) {
        if let target = mountedSplitPane(forInspectedTabId: tabId) {
            target.controller.updateInspectedPageBoundsForPane(tabId: tabId,
                                                               pane: target.pane,
                                                               bounds: bounds,
                                                               hide: hide)
            return
        }
        guard let controller = findController(forTabId: tabId) else { return }
        controller.updateInspectedPageBounds(bounds, hide: hide)
    }

    // MARK: - Status URL Display

    private func updateStatusURL(_ url: String) {
        statusURLViewModel.url = url
        guard !url.isEmpty else { return }

        statusURLPreferredWidth = StatusURLView.preferredWidth(for: url)
        updateStatusURLPosition()
    }

    private func updateStatusURLPosition() {
        guard !statusURLViewModel.url.isEmpty,
              let hostingView = statusURLHostingView,
              let window = contentContainer.window else { return }

        let mouseLocation = contentContainer.convert(
            statusURLMouseLocationInWindow ?? window.mouseLocationOutsideOfEventStream,
            from: nil
        )
        let placement = StatusURLView.placement(
            preferredWidth: statusURLPreferredWidth,
            containerBounds: contentContainer.bounds,
            bubbleFrame: hostingView.frame,
            mouseLocation: mouseLocation
        )
        if let statusURLWidthConstraint {
            statusURLWidthConstraint.update(offset: placement.maximumWidth)
        } else {
            hostingView.snp.makeConstraints { make in
                statusURLWidthConstraint = make.width.lessThanOrEqualTo(placement.maximumWidth).constraint
            }
        }
        guard placement.usesTrailingEdge != statusURLUsesTrailingEdge else { return }
        statusURLUsesTrailingEdge = placement.usesTrailingEdge

        if placement.usesTrailingEdge {
            statusURLLeadingConstraint?.deactivate()
            statusURLTrailingConstraint?.activate()
        } else {
            statusURLTrailingConstraint?.deactivate()
            statusURLLeadingConstraint?.activate()
        }
    }
}

extension WebContentContainerViewController: LibraryHost {
    func showLibrary(_ pane: LibraryPaneView, width: CGFloat, pushesPage: Bool, animated: Bool) {
        let start = libraryDock?.pane === pane ? librarySlide.position : nil
        if libraryDock?.pane !== pane {
            pane.removeFromSuperview()
            pane.translatesAutoresizingMaskIntoConstraints = false
            // The page area's own backdrop shows through.
            pane.paintsBackdrop = false
            view.addSubview(pane, positioned: .below, relativeTo: windowDragNotch)
        }
        let movesPage = pushesPage || librarySlide.movesPage
        libraryDock = LibraryDock(pane: pane, width: width, pushedPageInset: pushesPage ? 0 : nil)
        slideLibrary(from: start ?? .init(pageEdge: contentLayout.edgeSpacing, paneOffset: effectiveLibraryWidth(width)),
                     movesPage: movesPage, animated: animated)
    }

    func setLibraryWidth(_ width: CGFloat, pushesPage: Bool, animated: Bool) {
        guard let libraryDock, !libraryDock.isClosing, libraryDock.width != width else { return }
        landLibrarySlide()
        let oldWidth = effectiveLibraryWidth(libraryDock.width)
        self.libraryDock?.width = width
        self.libraryDock?.pushedPageInset = pushesPage ? libraryDock.pushedPageInset ?? oldWidth : nil
        let offset = max(0, effectiveLibraryWidth(width) - oldWidth)
        slideLibrary(from: .init(pageEdge: contentLayout.edgeSpacing + oldWidth, paneOffset: offset, contentOffset: offset),
                     movesPage: pushesPage || libraryDock.pushedPageInset != nil, timing: .resize, animated: animated)
    }

    func hideLibrary(animated: Bool) {
        guard let libraryDock else { return }
        guard !libraryDock.isClosing else {
            if !animated { landLibrarySlide() }
            return
        }
        let width = effectiveLibraryWidth(libraryDock.width)
        let start = librarySlide.position ?? .init(pageEdge: contentLayout.edgeSpacing + width, paneOffset: 0)
        let movesPage = libraryDock.pushedPageInset != nil || librarySlide.movesPage
        self.libraryDock?.isClosing = true
        self.libraryDock?.pushedPageInset = nil
        slideLibrary(from: start, movesPage: movesPage, animated: animated)
    }

    private func effectiveLibraryWidth(_ width: CGFloat) -> CGFloat {
        guard view.bounds.width > 0 else { return width }
        return min(width, max(0, view.bounds.width - ShellSplitGeometry.pageMinWidthBesideLibrary))
    }

    private func slideLibrary(from start: LibrarySlide.Position, movesPage: Bool,
                              timing: LibrarySlide.Timing = .slide, animated: Bool) {
        guard let libraryDock else { return }
        // The page's in-flight inset is on the sidebar's side, which is not this one with the sidebar on the right.
        guard animated, !contentLayout.sidebarOnRight, LibrarySlide.shouldAnimate(in: view) else {
            landLibrarySlide(force: true)
            return
        }
        let width = effectiveLibraryWidth(libraryDock.width)
        let margin = contentLayout.edgeSpacing
        let end: LibrarySlide.Position = libraryDock.isClosing
            ? .init(pageEdge: margin, paneOffset: width)
            : .init(pageEdge: margin + width, paneOffset: 0)
        let outline = pageCardOutline(in: contentContainer)
        setBackdropPaintsPageBackground(true)
        librarySlide.run(.init(container: view, onRight: false, pane: libraryDock.pane,
                               page: movesPage ? contentContainer : nil,
                               card: movesPage ? nil : .init(view: contentContainer, frame: outline.frame,
                                                             cornerRadius: outline.cornerRadius, margin: margin),
                               layOutPage: { [weak self] in self?.setSidebarInsetInFlight($0) }),
                         from: start, to: end, timing: timing) { [weak self] in self?.landLibrarySlide() }
        // The outline is not under the mask and would run ahead of the card.
        setOuterBorderHidden(true)
        remakeContentLayout()
    }

    private func landLibrarySlide(force: Bool = false) {
        guard librarySlide.isRunning || force else { return }
        librarySlide.end()
        setBackdropPaintsPageBackground(false)
        setOuterBorderHidden(false)
        if let libraryDock, libraryDock.isClosing {
            libraryDock.pane.snp.removeConstraints()
            libraryDock.pane.removeFromSuperview()
            self.libraryDock = nil
        }
        remakeContentLayout()
    }

    private func setOuterBorderHidden(_ hidden: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outerBorderLayer.isHidden = hidden
        CATransaction.commit()
    }
}
