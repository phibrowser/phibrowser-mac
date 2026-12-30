// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

/*
 WebContentViewController
 ========================
 
 Each WebContentViewController is bound one-to-one with a Tab, responsible for
 displaying its web content and optional AI Chat sidebar.
 Lifecycle is managed by WebContentContainerViewController.
 
 View hierarchy:
 
 view (BackdropContainerView)
 ├── backdrop (ColoredVisualEffectView, only while the page paints its own)
 └── splitViewContainer              // SplitView container (rounded corners, background)
     └── contentSplitViewController.view
         ├── [Left] leftContainerWrapper
         │   └── leftContainerView       // Web content container (rounded corners, border)
         │       ├── headerView          // Navigation bar (address bar, back/forward, Chat button)
         │       ├── bookmarkBarSlotView  // Stable host slot for an attached bookmark bar
         │       └── hostView            // Web content host
         │           └── webContentView  // Chromium-rendered web view
         │
         └── [Right] embeddedChatViewController.view  // AI Chat sidebar
             └── contentView             // AI Chat content container
                 └── aiChatWebView       // AI Chat WebView
 
 Content surface (chromium ADR 0014, while Chromium's PhiContentSurface is on):
 the container installs its Space instance's content surface view below this
 whole tree, and every web view above (webContentView, the split panes,
 aiChatWebView, docked DevTools) draws there instead of in its own NSView,
 which stays the input and accessibility carrier. The fills of
 splitViewContainer, leftContainerView, the split pane cards and the AI Chat
 contentView are then clear (`hasContentSurface`), borders and corners kept;
 the container tells Chromium each web view's corner radii and stacking
 order. Nothing of another tab shows through those clear fills: the
 container mounts only the current tab's view and removes the others in the
 same turn (mac ADR 0011). Without a surface every web view draws itself, as
 before.

 Layout constraints:
 - splitViewContainer: trailing/bottom inset 8pt from view edges, top is 0
 - leading inset is 0 when the sidebar is expanded, 8pt when collapsed or in traditional layout
 - leftContainerView: 4pt inset + border when AI Chat is expanded or the extension side panel is docked (kept until a collapse animation or panel slide ends); no inset/border otherwise. The tab strip's active tab follows it: browser color while separated, page color otherwise
 - embeddedChatViewController: min width 300, max width 600, collapsible
 
 AI Chat state management:
 - Tab.aiChatEnabled: whether AI Chat can be expanded (false on phi:// and chrome:// pages)
 - Tab.aiChatCollapsed: current expand/collapse state
 - Auto-collapses when aiChatEnabled becomes false
 - Follows aiChatCollapsed when aiChatEnabled is true
 */

import Cocoa
import Combine
import PostHog
import SnapKit
import SwiftUI

struct AIChatSidebarMetricsSession {
    enum Transition: Equatable {
        case opened
        case closed(durationSeconds: TimeInterval)
    }

    private var openedAtUptime: TimeInterval?

    mutating func update(
        isExpanded: Bool,
        uptime: TimeInterval
    ) -> Transition? {
        if isExpanded {
            guard openedAtUptime == nil else { return nil }
            openedAtUptime = uptime
            return .opened
        }

        guard let openedAtUptime else { return nil }
        self.openedAtUptime = nil
        return .closed(durationSeconds: max(0, uptime - openedAtUptime))
    }
}

enum WebContentConstant {
    static let edgesSpacing: CGFloat = 8.0
    static var headerHeight: CGFloat {  // WebContentHeader
        InterfaceTextSize.current.rowHeight(InterfaceTextSize.Base.Height.webContentHeader)
    }
    static var topBarHeight: CGFloat { TabStripMetrics.Strip.height }  // horizontal tab strip
    static var bookmarkBarHeight: CGFloat {
        InterfaceTextSize.current.rowHeight(InterfaceTextSize.Base.Height.bookmarkBar)
    }
    static let contentEdgeSpacing = 4

    static func titleAwareAreaHeight(for layoutMode: LayoutMode) -> CGFloat {
        // The collapsed performance top bar retains the panel's outer edge
        // spacing as a non-web gap above WebContents.
        layoutMode == .performance ? edgesSpacing : 12
    }
}


/// The soft shadow of an edge-to-edge page card's left edge, rounded corners
/// included. The page column clips at that edge, so the shadow is drawn in two
/// halves that share one caster shape: the sidebar column draws what falls on
/// the sidebar (`.beyondTrailingEdge`), and the page draws what falls in the
/// gaps outside its own rounded corners (`.atLeadingEdge`). A sublayer carries
/// the shadow because AppKit resets shadow properties on a view's own
/// backing layer.
///
/// The page half is masked to those corner gaps. The card is a transparent
/// hole over the Chromium content surface, so a shadow merely stacked below
/// it would still show through the page as a dark band along its edge.
final class PageCardEdgeShadowView: NSView {
    enum CardPosition {
        /// The card begins at this view's trailing edge (the sidebar half).
        case beyondTrailingEdge
        /// The card fills this view (the page half).
        case atLeadingEdge
    }

    static let shadowRadius: CGFloat = 4
    /// A dark sidebar needs a much denser black for the band to read at all.
    static let shadowColor: Mapper<CGColor> =
        NSColor.black.withAlphaComponent(0.06) <> NSColor.black.withAlphaComponent(0.3)
    /// Cast toward the sidebar, so the band hugs the card's left edge and
    /// wraps its two left corners instead of fading out at them.
    static let shadowOffset = CGSize(width: -2, height: 0)

    let cardPosition: CardPosition
    var cornerRadius: CGFloat = 0 {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }
    private let shadowLayer = CALayer()

    init(cardPosition: CardPosition) {
        self.cardPosition = cardPosition
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        shadowLayer.shadowOpacity = 1
        shadowLayer.phi(source: self).setShadowColor(Self.shadowColor)
        shadowLayer.shadowRadius = Self.shadowRadius
        shadowLayer.shadowOffset = Self.shadowOffset
        if cardPosition == .atLeadingEdge {
            let cornerGapMask = CAShapeLayer()
            cornerGapMask.fillRule = .evenOdd
            shadowLayer.mask = cornerGapMask
        }
        layer?.addSublayer(shadowLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = bounds
        shadowLayer.setAffineTransform(WebContentLayout().sidebarOnRight ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
        // Only the card's left edge and its two left corners matter: the
        // caster runs far enough right that its own right end casts nothing
        // near them, and the sidebar edge or the corner-gap mask hides the rest.
        let cardMinX = cardPosition == .beyondTrailingEdge ? bounds.maxX : bounds.minX
        let reach = (cornerRadius + Self.shadowRadius * 3 + abs(Self.shadowOffset.width)) * 2
        shadowLayer.shadowPath = CGPath(
            roundedRect: CGRect(x: cardMinX, y: bounds.minY, width: reach, height: bounds.height),
            cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        if let cornerGapMask = shadowLayer.mask as? CAShapeLayer {
            // Circular corners, as Chromium rounds the card's pixels (see
            // SplitPaneHostView's gap fill).
            let gaps = CGMutablePath()
            gaps.addRect(bounds)
            gaps.addRoundedRect(in: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius)
            cornerGapMask.frame = bounds
            cornerGapMask.path = gaps
        }
        CATransaction.commit()
    }
}

/// Page-only geometry. Sidebar chrome keeps WebContentConstant.edgesSpacing.
struct WebContentLayout: Equatable {
    var sidebarPosition: SidebarPosition = PhiPreferences.GeneralSettings.loadSidebarPosition()
    var layoutMode: LayoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
    var edgeToEdgeEnabled: Bool = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue()
    var isFullScreen: Bool = false

    var sidebarOnRight: Bool { !layoutMode.isTraditional && sidebarPosition == .right }

    var titlebarLayoutDirection: NSUserInterfaceLayoutDirection {
        sidebarOnRight ? .rightToLeft : .leftToRight
    }

    func pageInsets(sidebarCollapsed: Bool) -> (leading: CGFloat, trailing: CGFloat) {
        let sidebarVisible = !layoutMode.isTraditional && !sidebarCollapsed
        return (
            sidebarVisible && !sidebarOnRight ? 0 : edgeSpacing,
            sidebarVisible && sidebarOnRight ? 0 : edgeSpacing
        )
    }

    /// Outer left, right, and bottom margins in every layout mode.
    var edgeSpacing: CGFloat {
        edgeToEdgeEnabled ? 0 : WebContentConstant.edgesSpacing
    }

    /// Comfortable keeps its normal tab-strip placement until fullscreen.
    var topEdgeSpacing: CGFloat {
        edgeToEdgeEnabled && (!layoutMode.isTraditional || isFullScreen)
            ? 0 : WebContentConstant.edgesSpacing
    }

    var squaresCorners: Bool { edgeToEdgeEnabled && isFullScreen }
    /// Edge-to-edge pages sit flush with the sidebar, so the page card casts a
    /// soft shadow from its left edge (`PageCardEdgeShadowView`). Not needed
    /// once fullscreen squares it.
    var showsContentShadow: Bool { edgeToEdgeEnabled && !squaresCorners }
    var containerCornerRadius: CGFloat {
        squaresCorners ? 0 : LiquidGlassCompatible.webContentContainerCornerRadius
    }
    var innerCornerRadius: CGFloat {
        squaresCorners ? 0 : LiquidGlassCompatible.webContentInnerComponentsCornerRadius
    }
    var titleAwareAreaHeight: CGFloat {
        topEdgeSpacing == 0 ? 0 : WebContentConstant.titleAwareAreaHeight(for: layoutMode)
    }
}

extension WebContentLayout {
    init(browserState: BrowserState?) {
        self.init(
            edgeToEdgeEnabled: PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue()
                && browserState?.isTranscriptDocked != true,
            isFullScreen: browserState?.isInFullScreenMode ?? false
        )
    }
}

class WebContentViewController: NSViewController {
    private final class ProgressObserverContext {
        weak var controller: WebContentViewController?
        weak var tab: Tab?

        init(controller: WebContentViewController, tab: Tab) {
            self.controller = controller
            self.tab = tab
        }
    }

    private lazy var cancellables = Set<AnyCancellable>()
    /// Cancellables for tab-specific observers (need to be reset when tab changes)
    private var tabObserverCancellables = Set<AnyCancellable>()
    /// Cancellables for content switching based on URL changes.
    private var contentObserverCancellables = Set<AnyCancellable>()
    /// Cancellable for content-fullscreen subscription on the associated tab.
    private var contentFullscreenCancellable: AnyCancellable?
    /// Dedicated subscriptions to the split PARTNER tabs' crashState, held only
    /// while THIS controller is the focused split host. The focused VC owns the
    /// split host, so it must react to the OTHER panes' crash/recover (a
    /// partner's own VC won't mount the overlay). Kept off the shared
    /// cancellables so they can be cancelled independently on focus/split change.
    private var partnerCrashCancellables = Set<AnyCancellable>()
    /// The focused split host also owns its partners' mounted content views.
    /// Watch partner URL changes so entering or leaving a native URL renderer
    /// replaces that pane immediately instead of waiting for a focus switch.
    private var partnerContentCancellables = Set<AnyCancellable>()
    private var partnerMirroredCancellables = Set<AnyCancellable>()
    /// Saved superview reference while hostView is re-parented into an overlay
    /// over window.contentView for HTML5 content fullscreen. Nil when not in
    /// fullscreen.
    private weak var savedHostViewSuperview: NSView?
    /// Covers `window.contentView` while this page is in content fullscreen,
    /// holding the content surface's view under `hostView`.
    private var contentFullscreenOverlay: NSView?
    /// The container the surface was borrowed from; `parent` is gone by
    /// `deinit`.
    private weak var contentSurfaceLender: WebContentContainerViewController?
    private var progressObserverCancellables = Set<AnyCancellable>()
    private var lastProgressLogBucket: Int?
    private var isSubscriptionsSetup = false
    private enum ContentMode: Equatable {
        case nativeNtp
        case nativePage
        case webContent
        case groupOverview(token: String)
    }
    private var contentMode: ContentMode? {
        didSet {
            // Mirror to the tab so consumers outside this controller (e.g.
            // CommandDispatcher) can tell whether a WebContents is visible.
            associatedTab?.isShowingNativeNTP = (contentMode == .nativeNtp)
        }
    }
    
    /// Flag to prevent reentrant updates between splitViewItem and tab state
    private var isUpdatingAIChatState = false
    private var aiChatSidebarMetricsSession = AIChatSidebarMetricsSession()
    /// Last known expanded width for AI Chat sidebar.
    private var lastKnownAIChatWidth: CGFloat = 360
    /// Target width for the next expansion. The transition temporarily raises
    /// `minimumThickness` to this width and clears it when the expansion settles.
    private var pendingAIChatWidthRestore: CGFloat?
    /// Set once when the AI Chat sidebar is first expanded during this
    /// controller's lifetime.  After the first expand, cached-width restoration
    /// is skipped — the sidebar simply uses `lastKnownAIChatWidth`.
    private var hasRestoredAIChatWidth = false
    /// True while the AI Chat split item is animating its expand transition.
    /// Frame-change processing is skipped during this window to avoid interfering
    /// with the animation (e.g. persisting intermediate widths).
    private var isAnimatingAIChatExpansion = false
    /// True while the AI Chat split item is animating its collapse transition.
    /// The page card keeps its separated style meanwhile (see
    /// `updateLeftContainerStyle`).
    private var isAnimatingAIChatCollapse = false
    /// Counts AI Chat expand/collapse transitions, so a completion handler
    /// can tell whether its transition is still the latest.
    private var aiChatTransitionCount = 0
    /// Counts the container's extension side panel slides over this page, so
    /// a slide's completion handler can tell whether its slide is still this
    /// page's latest. Per page: another tab's slide never moves this split,
    /// so it must not cancel the alignment this page's own slide owes it.
    private var panelTransitionCount = 0
    /// True from the start of the container's latest extension side panel
    /// slide over this page until it ends. A closing panel keeps the page
    /// card separated meanwhile (see `updateLeftContainerStyle`).
    private var isAnimatingPanelSlide = false
    /// The page card's width when the latest side panel slide began.
    private var pageCardWidthAtPanelSlideStart: CGFloat = 0
    /// The transition whose end lets go of the page card held for a
    /// handoff between AI Chat and the extension side panel
    /// (`capPageCardWidth`).
    private var pageCardWidthCapOwner: PageCardWidthCapOwner?
    private enum PageCardWidthCapOwner: Equatable {
        case panelSlide(Int)
        case aiChatTransition(Int)
    }

    /// Chromium's `restoreFocus` / `focus` silently fails on pages that haven't
    /// loaded yet (url=nil).  When set, the `$url` observer will re-trigger
    /// `restoreFocusForCurrentTab` once the URL arrives and the page is ready.
    private var pendingChromeRefocusOnUrlReady = false
    /// When content needs a window-backed mount, remember the tab and retry
    /// once the controller actually re-enters a window-backed lifecycle.
    private var deferredContentUpdateTabId: Int?
    /// Coalesces same-turn retries while the controller is transiently
    /// between superview attachment and a live `view.window`.
    private var isDeferredContentUpdateScheduled = false
    
    // MARK: - Left Content Area
    /// Wrapper that provides the adjustable inset for the left content area.
    private lazy var leftContainerWrapper = PageCardPaneView()
    /// Main left container hosting the header, bookmark bar, and content host.
    private lazy var leftContainerView = NSView()
    /// Stable slot between the header and content host for the bookmark bar.
    private lazy var bookmarkBarSlotView = NSView()
    private lazy var hostView = WebContentHostView()
    private lazy var webContentProgressBar = WebContentProgressBarView()
    private lazy var headerView = WebContentHeader(browserState: browserState)
    private lazy var loginRequiredOverlayView = LoginRequiredOverlayView()
    private lazy var screenShareMirroredBorderOverlay = ScreenShareMirroredBorderOverlayView()
    private var splitLoginRequiredViews: [Int: LoginRequiredOverlayView] = [:]

    var addressBarAnchorView: NSView? { headerView.addressBarAnchorView }
    /// The header row, shown or not (`WebContentContainerViewController
    /// .isHeaderRowShown`). A Peek leaves a shown row uncovered.
    var headerRowView: NSView { headerView }
    /// The active tab sits on the window frame while the page card is
    /// separated, and on the header otherwise, so it takes the header's
    /// page color only then. Following the card rather than its causes keeps
    /// the AI Chat ↔ extension side panel handoff free of a page-colored
    /// frame: the panel closes a turn before the chat expands, but the card
    /// stays separated across that turn.
    var tabStripPageColorPresentation: WebContentHeaderPageColorPresentation {
        if let state = browserState, let tab = state.focusingTab,
           state.readerOverlayState.reader(forOrigin: tab.guid) != nil {
            return .inherited
        }
        return isPageCardSeparated ? .inherited : headerView.pageColorPresentation
    }
    var tabStripPageColorPresentationPublisher: AnyPublisher<WebContentHeaderPageColorPresentation, Never> {
        let presentation = headerView.pageColorPresentationPublisher
            .combineLatest($isPageCardSeparated)
            .map { presentation, isSeparated in isSeparated ? .inherited : presentation }
            .eraseToAnyPublisher()
        guard let state = browserState else { return presentation }
        // Match the Reader panel's focused-origin selection, including tab switches.
        return presentation
            .combineLatest(state.readerOverlayState.$readersByOrigin, state.$focusingTab)
            .map { presentation, readers, tab in
                tab.flatMap { readers[$0.guid] } == nil ? presentation : .inherited
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Size of the web-content host area — the panel a page actually renders
    /// into (window minus sidebar, header, and bookmark bar), in points. Read
    /// by the agent-space bridge (`agentSpace.panelSize`) so a CDP client can
    /// size its hidden agent window's emulated viewport to the real thing:
    /// the hidden window's own view size is 0×0, and measuring a tab's
    /// WebContents over CDP is polluted by native-NTP shell tabs.
    var webPanelSize: CGSize { hostView.bounds.size }
    var webPanelView: NSView { hostView }

    private var headerHeightConstraint: Constraint?

    private var bookmarkBarHeightConstraint: Constraint?
    private weak var attachedBookmarkBar: BookmarkBar?
    private var bookmarkBarPageColorCancellable: AnyCancellable?
    private var isBookmarkBarVisible = false
    private var leftContainerInsetConstraint: Constraint?
    private var splitViewLeadingConstraint: Constraint?
    private var splitViewTrailingConstraint: Constraint?
    private var splitViewTrailingBottomConstraint: Constraint?
    private var contentLayout: WebContentLayout {
        WebContentLayout(browserState: browserState)
    }
    var usesWindowDragNotch = false {
        didSet {
            guard usesWindowDragNotch != oldValue else { return }
            currentSplitHost?.hidesTopMoveHandle = usesWindowDragNotch
            splitPreviewHost?.hidesTopMoveHandle = usesWindowDragNotch
        }
    }

    private var nativeNtpController: NewTabViewController?
    private var nativePageController: NSViewController?
    private var nativePageControllerPage: NativeTabPage?
    /// A blank view in the native page's background kept over the web content until the page it navigated to
    /// paints, so the tab's previous document (Chromium's own WebUI for the native route) never shows in between.
    private var nativePageExitCover: NSView?
    private var nativePageExitObserver: NSObjectProtocol?
    private var nativePageExitTimeout: DispatchWorkItem?
    private var groupOverviewController: GroupOverviewViewController?
    /// Native renderer crash page, rebuilt per crash (it renders a fixed
    /// `CrashPageData` snapshot). Non-split only; split panes host their own
    /// crash view via `SplitPaneHostView` (Task 11).
    private var crashedPageController: RendererCrashViewController?
    /// The crash data + tab currently mounted, so a redundant re-render doesn't
    /// rebuild the controller (and flicker). Keyed on tab too: this controller
    /// can be rebound to another tab (updateAssociatedTab) and two tabs often
    /// carry equal CrashPageData, so a data-only guard could keep the wrong
    /// tab's crash view (its Reload would target the previous tab).
    private var shownCrashData: CrashPageData?
    private var shownCrashTabId: Int?
    /// Per-pane crash view controllers for the split host, keyed by tab.guid.
    /// The focused VC owns the split host, so it manages both panes' crash
    /// views. `splitCrashData` mirrors each one's mounted data for dedup.
    private var splitCrashControllers: [Int: RendererCrashViewController] = [:]
    private var splitCrashData: [Int: CrashPageData] = [:]

    // MARK: - Agent Animation Overlay
    private lazy var agentAnimationOverlay: EdgeFogOverlayView = {
        let overlay = EdgeFogOverlayView()
        overlay.alphaValue = 0
        // Its corner follows the page's (`updateAgentAnimationOverlayCorners`).
        overlay.hitTestPassthroughHandler = { [weak self, weak overlay] point in
            guard let self, let overlay else { return false }
            return self.shouldPassThroughAgentAnimationOverlayHit(at: point, in: overlay)
        }
        return overlay
    }()

    // MARK: - Agent Space Overlay
    /// Native overlay for agent Spaces (cursor + control pill + watch-mode
    /// input interception). Mounted above the web content whenever this
    /// window's Space has a live agent task, and torn down when the task ends.
    private lazy var agentSpaceOverlay: AgentSpaceOverlayView = {
        let overlay = AgentSpaceOverlayView()
        overlay.onTakeControl = { [weak self] in
            // A tab in the user's own Space is masked per TAB, from browser
            // reports, and has no task behind it — taking it back is the
            // registry's business, not the Space's.
            if let tabId = self?.associatedTab?.guid,
               AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tabId) {
                AgentUserSpaceDriveRegistry.shared.takeControl(tabId: tabId)
                return
            }
            guard let spaceId = self?.browserState?.spaceId else { return }
            AgentSpaceManager.shared.takeControl(spaceId: spaceId)
        }
        overlay.onHandBack = { [weak self] in
            if let tabId = self?.associatedTab?.guid,
               AgentUserSpaceDriveRegistry.shared.isReclaimedWithDriver(tabId: tabId) {
                AgentUserSpaceDriveRegistry.shared.handBack(tabId: tabId)
                return
            }
            guard let spaceId = self?.browserState?.spaceId else { return }
            AgentSpaceManager.shared.handBack(spaceId: spaceId)
        }
        overlay.onFinish = { [weak self] in
            // "Finish" on a tab of the user's own dismisses the driver's pill;
            // the tab stays theirs (the takeover stands) and there is no task
            // to complete.
            if let tabId = self?.associatedTab?.guid,
               AgentUserSpaceDriveRegistry.shared.isReclaimedWithDriver(tabId: tabId) {
                AgentUserSpaceDriveRegistry.shared.finish(tabId: tabId)
                return
            }
            guard let spaceId = self?.browserState?.spaceId,
                  let task = AgentSpaceManager.shared.task(forSpaceId: spaceId) else { return }
            AgentSpaceManager.shared.taskDidComplete(
                taskId: task.taskId, success: true, keep: true)
        }
        return overlay
    }()

    // MARK: - AI Chat Split View
    /// Split-view container that owns the rounded background and spacing.
    private lazy var splitViewContainer = NSView()
    /// The share of the edge-to-edge shadow that falls outside the page
    /// card's rounded left corners; the sidebar draws the rest.
    private lazy var splitViewEdgeShadowView = PageCardEdgeShadowView(cardPosition: .atLeadingEdge)

    /// The visible rounded page card. What "cover the page pane" means for a
    /// full-pane overlay (the Reader panel): the controller's whole view also
    /// spans the window margins around the card, which must stay visible.
    var pageCardView: NSView { splitViewContainer }

    private lazy var contentSplitViewController = PhiSplitViewController()
    private var webContentSplitViewItem: NSSplitViewItem!
    private var aiChatSplitViewItem: NSSplitViewItem?
    /// Embedded AI Chat controller paired one-to-one with the associated tab.
    private lazy var embeddedChatViewController: EmbeddedChatViewController? = {
        guard let state = browserState else { return nil }
        return EmbeddedChatViewController(with: state, tab: associatedTab)
    }()

    /// Test-only view of the page card (panel-separation style coverage).
    var leftContainerViewForTesting: NSView { leftContainerView }

    /// Test-only view of the page / AI Chat split.
    var contentSplitViewForTesting: NSSplitView { contentSplitViewController.splitView }

    /// Test-only collapse state of the AI Chat split item.
    var isAIChatCollapsedForTesting: Bool? { aiChatSplitViewItem?.isCollapsed }

    /// Whether this page paints the themed vibrancy backdrop in the margins
    /// around its card. Follows its container's
    /// (`WebContentContainerViewController.paintsOwnBackdrop`): a hosted
    /// session's pages leave the margins to the shell's page-area backdrop.
    var paintsOwnBackdrop = true {
        didSet {
            guard isViewLoaded else { return }
            (view as? BackdropContainerView)?.paintsBackdrop = paintsOwnBackdrop
        }
    }

    /// Whether this page's web views draw through their window's content
    /// surface (chromium ADR 0014), which lies below this whole view tree.
    /// The fills behind them (page card, left container, AI Chat panel,
    /// split panes) are then clear. Follows its container's
    /// (`WebContentContainerViewController.hasContentSurface`).
    var hasContentSurface = false {
        didSet {
            guard hasContentSurface != oldValue, isViewLoaded else { return }
            applyFills()
            embeddedChatViewController?.hasContentSurface = hasContentSurface
            currentSplitHost?.hasContentSurface = hasContentSurface
            splitCreationHost?.hasContentSurface = hasContentSurface
        }
    }

    /// The page card's and left container's fills (see `hasContentSurface`).
    private func applyFills() {
        let frameBackground: ThemedColor = isPageCardSeparated
            ? .separatedContentFrameBackground : .extensionSurfaceBackground
        splitViewContainer.setFill(frameBackground.cgColorMapperOptional,
                                   overContentSurface: hasContentSurface)
        leftContainerView.setFill(ThemedColor.extensionSurfaceBackground.cgColorMapperOptional,
                                  overContentSurface: hasContentSurface)
    }

    override func loadView() {
        self.view = BackdropContainerView(paintsBackdrop: paintsOwnBackdrop)
        setupView()
    }
    private weak var browserState: BrowserState?
    
    /// The associated Tab for this WebContentViewController
    /// Each WebContentViewController is uniquely associated with one Tab
    private(set) weak var associatedTab: Tab?
    
    init(state: BrowserState?, tab: Tab? = nil) {
        self.browserState = state
        self.associatedTab = tab
        super.init(nibName: nil, bundle: nil)
        // Subscribe to the initial tab's content-fullscreen state so a brand-new
        // controller (created when a tab is first opened) picks up future
        // fullscreen toggles. updateAssociatedTab re-binds on tab switch.
        rebindContentFullscreenObserver(for: tab)
    }
    
    /// Update the associated tab (called when switching tabs in legacy mode)
    func updateAssociatedTab(_ tab: Tab) {
        let tabChanged = tab !== associatedTab
        if tabChanged {
            pendingChromeRefocusOnUrlReady = false
        }
        self.associatedTab = tab
        headerView.currentTab = tab
        
        // Track focus transitions so tab switches can restore the right target.
        setupFocusCallbackForTab(tab)
        
        // Update embedded chat's associated tab
        embeddedChatViewController?.updateAssociatedTab(tab)
        
        // Rebind tab observers if tab object changed
        if tabChanged, let aiChatSplitViewItem {
            // Rebinding also performs the initial AI Chat state sync.
            rebindTabObservers(for: tab, splitViewItem: aiChatSplitViewItem)
        }
        
        // Update AI Chat state from tab (only if tab object didn't change, otherwise already synced above)
        if let aiChatSplitViewItem {
            if !tabChanged {
                // Same tab instance, but its AI Chat flags may still have changed.
                syncAIChatState(from: tab, to: aiChatSplitViewItem)
            }
            
            // Keep the left container styling aligned with the chat state.
            updateLeftContainerStyle(isAIChatExpanded: !aiChatSplitViewItem.isCollapsed)
        }
        
        bindContentObservers(for: tab)
        bindProgressObservers(for: tab)
        rebindContentFullscreenObserver(for: tab)
        updateContentForTab(tab)
        updateAgentAnimationOverlay()
        // The pill follows the driven tab in a user Space, so it has to be
        // re-evaluated on every tab change too, not just on task updates.
        updateAgentSpaceOverlay()

        // Restore focus whenever the associated tab changes.
        restoreFocusForCurrentTab()
    }
    
    /// Installs focus callbacks for the associated tab.
    private func setupFocusCallbackForTab(_ tab: Tab) {
        let url = tab.url ?? "nil"
        let isNTP = tab.isNTP
        AppLogDebug("🔍 [Focus] setupFocusCallbackForTab - url: \(url), isNTP: \(isNTP), isFocused: \(tab.webContentWrapper?.isFocused ?? false), lastFocusTarget: \(String(describing: tab.lastFocusTarget))")
        
        tab.onFocusGained = { [weak tab] in
            AppLogDebug("🔍 [Focus] onFocusGained triggered - url: \(tab?.url ?? "nil"), isNTP: \(tab?.isNTP ?? false)")
            tab?.updateFocusTarget(.webContent)
        }
        
        // Catch focus that may have been acquired before the callback was installed.
        if tab.webContentWrapper?.isFocused == true {
            AppLogDebug("🔍 [Focus] Tab already focused, setting lastFocusTarget to .webContent")
            tab.updateFocusTarget(.webContent)
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillAppear() {
        super.viewWillAppear()

        // Refresh the header and bookmark-slot state when the controller first appears.
        updateHeaderVisibility()

        // Wire the downloads manager into the header download button.
        if let downloadsManager = browserState?.downloadsManager {
            headerView.bindDownloadsManager(downloadsManager)
        }

        // Install one-time subscriptions.
        setupSubscriptionsIfNeeded()
    }
    
    override func viewDidAppear() {
        super.viewDidAppear()
        // Mount content that waited for a window (a cold mount's web view)
        // first, so focus goes to a view that is in the window.
        flushDeferredContentUpdateIfPossible()
        // Restore focus after the view enters the hierarchy.
        restoreFocusForCurrentTab()
        updateLoginRequiredPresentation(for: associatedTab)
        // If this controller became associated with a fullscreen tab before
        // its view was in a window (so applyContentFullscreenState bailed
        // out early), catch up now that hostView.window is available.
        if associatedTab?.isInContentFullscreen == true,
           savedHostViewSuperview == nil {
            applyContentFullscreenState(true)
        }
        // A split partner's chat may have been uncollapsed while this VC was
        // offscreen — at that time our splitView had zero bounds, so
        // `preferredThicknessFraction` was skipped and NSSplitView fell back to
        // minimumThickness (300). After layout settles, drive the divider to
        // the shared chat width so a first-time pane switch doesn't shrink it.
        DispatchQueue.main.async { [weak self] in
            self?.resyncSplitChatWidthIfNeeded()
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        // A page left aside by a split creation preview would come back
        // cropped to its half the next time this controller is shown.
        cancelSplitCreationPreview()
    }

    // MARK: - Focus Management
    
    /// Hosted mode puts every Space's tree in the one shell window, so only
    /// the presented session may move its first responder or Chromium's
    /// focus; a background Space doing so would take the user's keystrokes.
    private var ownsWindowFocus: Bool {
        browserState?.windowController?.isPresentedOrLegacy ?? true
    }

    /// Hosted mode: focus after a Space switch installs this session's tree
    /// in the shell. Same targets as a tab switch — the agent overlay while
    /// an agent drives the tab, the AI chat when it held focus — but with no
    /// recorded target the page is focused: the leaving session's first
    /// responder left the window with its views.
    func restoreFocusAfterPresentation() {
        restoreFocusForCurrentTab(focusingWebContentByDefault: true)
    }

    /// Restores focus based on the associated tab's last focus target.
    private func restoreFocusForCurrentTab(focusingWebContentByDefault: Bool = false) {
        guard ownsWindowFocus else { return }
        guard let tab = associatedTab else {
            AppLogDebug("🔍 [Focus] restoreFocusForCurrentTab - no associatedTab")
            return
        }

        if agentAnimationOverlay.superview != nil {
            view.window?.makeFirstResponder(agentAnimationOverlay)
            return
        }
        
        let url = tab.url ?? "nil"
        let isNTP = tab.isNTP
        AppLogDebug("🔍 [Focus] restoreFocusForCurrentTab - url: \(url), isNTP: \(isNTP), lastFocusTarget: \(String(describing: tab.lastFocusTarget)), isFocused: \(tab.webContentWrapper?.isFocused ?? false)")
        
        switch tab.lastFocusTarget {
        case .webContent:
            AppLogDebug("🔍 [Focus] Restoring focus to webContent")
            focusWebContent()
        case .aiChat:
            // Fall back to web content if AI Chat is currently collapsed.
            if aiChatSplitViewItem?.isCollapsed == false {
                AppLogDebug("🔍 [Focus] Restoring focus to aiChat")
                embeddedChatViewController?.focusAIChat()
            } else {
                AppLogDebug("🔍 [Focus] AI Chat collapsed, restoring focus to webContent")
                focusWebContent()
            }
        case nil:
            if focusingWebContentByDefault {
                AppLogDebug("🔍 [Focus] lastFocusTarget is nil, focusing webContent")
                focusWebContent()
            } else {
                // Leave focus unchanged when no prior target is recorded.
                AppLogDebug("🔍 [Focus] lastFocusTarget is nil, not restoring focus")
            }
        }
    }
    
    /// Focuses the active web content view. Internal so the container can
    /// hand focus back to the page when the extension side panel closes.
    func focusWebContent() {
        guard ownsWindowFocus else { return }
        guard let tab = associatedTab else {
            AppLogDebug("🔍 [Focus] focusWebContent - no tab or webView")
            return
        }

        if let page = nativePage(for: tab) {
            guard browserState?.groupOverviewState == nil,
                  tab.crashState == nil,
                  browserState?.splitGroup(forTabId: tab.guid) == nil ||
                  browserState?.focusingTab?.guid == tab.guid else {
                return
            }
            showNativePage(page, for: tab)
            focusNativePage()
            return
        }

        if shouldShowNativeNtp(for: tab) {
            showNativeNtp(for: tab)
            nativeNtpController?.focusOmnibox()
            return
        }

        guard let webView = tab.webContentView else {
            AppLogDebug("🔍 [Focus] focusWebContent - no tab or webView")
            return
        }

        // The page already has the keyboard (e.g. a split pane the user just
        // clicked), and with it Chromium's focus: nothing is left to retry.
        if let window = view.window, pageViewHoldsKeyboard(in: webView, window: window) {
            pendingChromeRefocusOnUrlReady = false
            return
        }

        let mfrResult = view.window?.makeFirstResponder(webView) ?? false

        guard let wrapper = tab.webContentWrapper,
              wrapper.responds(to: #selector(WebContentWrapper.focus)) else {
            return
        }

        if !mfrResult {
            return
        }

        if tab.url == nil {
            pendingChromeRefocusOnUrlReady = true
            AppLogDebug("🔍 [Focus] Chromium focus deferred — page not loaded yet (tabGuid: \(tab.guid))")
            return
        }
        pendingChromeRefocusOnUrlReady = false
        if tab.isNTP {
            if !wrapper.isFocused {
                wrapper.focus()
            }
        } else {
            wrapper.restoreFocus()
        }
    }

    // MARK: - Subscriptions Setup
    
    private func setupSubscriptionsIfNeeded() {
        guard !isSubscriptionsSetup else { return }
        isSubscriptionsSetup = true
        
        // Seed the initial state when the controller already has an associated tab.
        if let tab = associatedTab {
            headerView.currentTab = tab
            // Install focus tracking for the initial tab.
            setupFocusCallbackForTab(tab)
            bindContentObservers(for: tab)
            bindProgressObservers(for: tab)
            updateContentForTab(tab)
        }
        
        browserState?.themeContext.themeAppearancePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                self?.updateTheme()
            }
            .store(in: &cancellables)

        AgentAnimationManager.shared.stateChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabId in
                guard let self, self.associatedTab?.guid == tabId else { return }
                self.updateAgentAnimationOverlay()
            }
            .store(in: &cancellables)
        updateAgentAnimationOverlay()

        // The task publisher never fires for a user Space (there is no task),
        // so the pill over a browser-reported drive follows this instead.
        NotificationCenter.default.publisher(for: .athenaSidebarAvailabilityChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateAgentAnimationOverlay()
                self?.updateAgentSpaceOverlay()
            }
            .store(in: &cancellables)
        AgentUserSpaceDriveRegistry.shared.driveStateChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabId in
                guard let self, self.associatedTab?.guid == tabId else { return }
                self.updateAgentSpaceOverlay()
            }
            .store(in: &cancellables)

        AgentSpaceManager.shared.$tasksBySpaceId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tasks in
                self?.updateAgentSpaceOverlay(tasks: tasks)
            }
            .store(in: &cancellables)
        updateAgentSpaceOverlay()

        AgentSpaceManager.shared.effectRequested
            .receive(on: DispatchQueue.main)
            .sink { [weak self] effect in
                self?.playAgentSpaceEffect(effect)
            }
            .store(in: &cancellables)

        AgentSpaceManager.shared.cursorMoved
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cursor in
                self?.moveAgentSpaceCursor(cursor)
            }
            .store(in: &cancellables)

        // Observe AI Chat collapse state once the split item exists.
        setupAIChatObserver()

        // Delivered in the turn the page area's frame changes, so the inset
        // and the frame make one layout.
        browserState?.sidebarTakesPageSpacePublisher
            .sink { [weak self] _ in
                self?.updateSplitViewLeadingInset()
            }
            .store(in: &cancellables)

        // The extension side panel separates the page card (see
        // updateLeftContainerStyle); restyle on open/close, and on a live
        // layout-mode switch while the panel stays mounted. The defaults
        // sink filters on the loaded layout mode actually changing —
        // defaults writes are frequent and process-wide, and the restyle's
        // separated branch would otherwise rebuild a theme observation per
        // write (see the applied-state guard in updateLeftContainerStyle).
        browserState?.$extensionSidePanel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLeftContainerStyleForCurrentAIChatState()
            }
            .store(in: &cancellables)

        lastStyledLayoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let mode = PhiPreferences.GeneralSettings.loadLayoutMode()
                guard mode != self.lastStyledLayoutMode else { return }
                self.lastStyledLayoutMode = mode
                self.updateLeftContainerStyleForCurrentAIChatState()
            }
            .store(in: &cancellables)

        browserState?.$groupOverviewState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.updateGroupOverviewState(state)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .browserAccessStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLoginRequiredPresentation(for: self?.associatedTab)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLoginRequiredPresentation(for: self?.associatedTab)
            }
            .store(in: &cancellables)

        // Re-render content when split membership/visuals change for the
        // associated tab. Chromium is source of truth; we just react.
        // Only the controller whose tab is currently focused mounts the
        // split host — otherwise two controllers in the same split race
        // to re-parent each other's webContentView. Inactive controllers
        // refresh on switch via refreshSplitContentIfNeeded().
        browserState?.$pendingSplitPreview
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if let tab = self.associatedTab, self.browserState?.focusingTab?.guid == tab.guid {
                    self.updateContentForTab(tab)
                }
                self.updateSplitJoinPreview()
            }
            .store(in: &cancellables)

        // A split on screen gains or loses its move handles as a bookmark
        // takes it or lets it go (`splitAllowsPaneRearrangement`).
        browserState?.$splitBookmarkBindings
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let host = self.currentSplitHost,
                      let state = self.browserState,
                      let tabId = self.associatedTab?.guid,
                      let group = state.splitGroup(forTabId: tabId) else { return }
                host.allowsPaneMove = state.splitAllowsPaneRearrangement(group)
            }
            .store(in: &cancellables)

        browserState?.$splits
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let tab = self.associatedTab else { return }
                // Split membership changed — re-evaluate the partner-crash
                // subscription (subscribe if we're now the focused split host,
                // cancel otherwise) so a non-focused pane's crash still shows.
                self.updatePartnerCrashSubscription()
                // AI Chat autohide depends on split membership: a pane leaving
                // a split must collapse its now-orphaned sidebar immediately,
                // not wait for the next focus switch to re-sync. Runs for every
                // controller (focused or not) so a partner pane that has just
                // been split off also converges.
                if let aiChatSplitViewItem = self.aiChatSplitViewItem {
                    self.syncAIChatState(from: tab, to: aiChatSplitViewItem)
                }
                guard self.browserState?.focusingTab?.guid == tab.guid else { return }
                // The chat is shared across both panes, so it has one width.
                // If the partner already has an expanded chat, that width is
                // the established shared one — adopt it. This pane may have
                // just been swapped into the split (replace-pane / drag a tab
                // onto a pane), in which case our own `lastKnownAIChatWidth` is
                // stale (the new tab's per-origin value or the 360 default) and
                // pushing it would snap the visible chat to the new tab's
                // width. Only when the partner has no expanded chat yet — a
                // freshly-formed split whose partner just opened
                // collapsed/default — do we push ours so both panes open to the
                // same size (runs before the partner's own aiChatCollapsed
                // observer fires the expand).
                if let partnerWidth = self.splitPartnerCurrentChatWidth() {
                    self.applyAIChatWidthFromPartner(partnerWidth)
                } else {
                    self.syncAIChatWidthToSplitPartner(self.lastKnownAIChatWidth)
                }
                self.updateContentForTab(tab)
            }
            .store(in: &cancellables)
    }

    /// How far in from the card's edge on the sidebar's side the page lies
    /// while a sidebar toggle is in flight
    /// (`WebContentContainerViewController.setSidebarInsetInFlight`).
    var sidebarInsetInFlight: CGFloat = 0 {
        didSet {
            guard sidebarInsetInFlight != oldValue, isViewLoaded else { return }
            updateSplitViewLeadingInset()
        }
    }

    private func updateSplitViewLeadingInset() {
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        // The sidebar counts as collapsed until it takes its place beside
        // the page: an expansion in flight still lies over the page area.
        let sidebarCollapsed = browserState?.sidebarTakesPageSpace != true
        let insets = contentLayout.pageInsets(sidebarCollapsed: sidebarCollapsed)
        let onRight = contentLayout.sidebarOnRight
        splitViewLeadingConstraint?.update(inset: insets.leading + (onRight ? 0 : sidebarInsetInFlight))
        splitViewTrailingConstraint?.update(inset: insets.trailing + (onRight ? sidebarInsetInFlight : 0))
        splitViewTrailingBottomConstraint?.update(inset: contentLayout.edgeSpacing)
        splitViewContainer.layer?.cornerRadius = contentLayout.containerCornerRadius
        leftContainerView.layer?.cornerRadius = contentLayout.innerCornerRadius
        updateAgentAnimationOverlayCorners()
        currentSplitHost?.squaresCorners = contentLayout.squaresCorners
        splitPreviewHost?.squaresCorners = contentLayout.squaresCorners
        // Only a card that meets the sidebar casts the edge shadow, and not
        // while an open Peek fades it into the background.
        splitViewEdgeShadowView.isHidden = !contentLayout.showsContentShadow
            || traditionalLayout || sidebarCollapsed
            || browserState?.isPageDeemphasizedForPeek == true
        splitViewEdgeShadowView.cornerRadius = contentLayout.containerCornerRadius
        splitViewEdgeShadowView.needsLayout = true
    }

    private func updateTheme() {
        applyFills()
        // Theme change writes into ColoredVisualEffectView's colorView layer,
        // whose CA transaction commit re-applies kCAFilterPlusL on hostView's
        // layer-backed descendants. Re-clear (sync + post-commit) to keep
        // webContentView / devToolsView free of the vibrancy tint.
        hostView.scheduleVibrancyClear()
        applyAgentSpaceOverlayTheme()
    }

    /// The agent cursor and the operating mask are both tinted from the
    /// window's theme (which carries any Space-pinned theme); keep them in sync
    /// on theme and appearance changes. Each overlay mounts on its own
    /// schedule, so they are themed independently.
    private func applyAgentSpaceOverlayTheme() {
        guard let themeContext = browserState?.themeContext else { return }
        let theme = themeContext.currentTheme
        let appearance = themeContext.currentAppearance
        if agentSpaceOverlay.superview != nil {
            agentSpaceOverlay.applyTheme(theme, appearance: appearance)
        }
        if agentAnimationOverlay.superview != nil {
            agentAnimationOverlay.applyTheme(theme, appearance: appearance)
        }
    }
    
    // MARK: - AI Chat Observer
    
    private func setupAIChatObserver() {
        guard browserState?.isIncognito != true, let aiChatSplitViewItem else { return }
        
        // Observe the associated tab's AI Chat flags.
        if let tab = associatedTab {
            bindTabObservers(for: tab, splitViewItem: aiChatSplitViewItem)
        }
        
        // Observe split-item collapse changes directly. Drop the initial KVO
        // emit: with `.receive(on: .main)` the initial `isCollapsed=true`
        // arrives on a later runloop iteration, and if `syncSplitAIChatCollapsed`
        // has flipped this tab's `aiChatCollapsed` between subscription and
        // delivery (the "open link in split view" / "open tab in split view"
        // flows create the secondary's controller in that exact window), the
        // handler reads the stale emit value, mirrors it back via
        // `setAIChatCollapsed`, and starts an open/close cascade with the
        // partner pane. The initial visual state is already established by
        // `syncAIChatState` in `bindTabObservers`, so dropping the initial
        // emit costs nothing.
        aiChatSplitViewItem.publisher(for: \.isCollapsed)
            .dropFirst()
            .map { [weak self] isCollapsed in
                let cameFromModel = self?.isUpdatingAIChatState == true
                    && self?.associatedTab?.aiChatCollapsed == isCollapsed
                return (isCollapsed, cameFromModel)
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isCollapsed, cameFromModel in
                guard let self else { return }
                // Stale delivery: the item has moved on and the newer value
                // is queued behind this one (see `observeTabAIChatState`).
                guard isCollapsed == self.aiChatSplitViewItem?.isCollapsed else { return }
                self.updateAIChatSidebarMetrics(isExpanded: !isCollapsed)
                
                // Capture model-driven writes before delivery moves to the main
                // queue. A newer tab request may already be queued by then.
                guard !cameFromModel, !self.isUpdatingAIChatState else {
                    self.updateLeftContainerStyle(isAIChatExpanded: !isCollapsed)
                    return
                }
                
                let tabAiChatCollapsed = self.associatedTab?.aiChatCollapsed ?? true
                
                // Skip no-op updates to avoid loops.
                guard tabAiChatCollapsed != isCollapsed else {
                    self.updateLeftContainerStyle(isAIChatExpanded: !isCollapsed)
                    return
                }
                
                // Guard against feedback loops while mirroring state back to the tab.
                self.isUpdatingAIChatState = true
                defer { self.isUpdatingAIChatState = false }
                
                // Mirror the split view state back into the tab model (and its
                // split partner, so both panes share one collapse state).
                if let tab = self.associatedTab {
                    self.browserState?.setAIChatCollapsed(for: tab, collapsed: isCollapsed)
                }
                // Keep styling in sync with the chat state.
                self.updateLeftContainerStyle(isAIChatExpanded: !isCollapsed)
                self.persistAIChatSidebarStateIfNeeded(for: self.associatedTab)
            }
            .store(in: &cancellables)

        // The initial split-item state is synchronized before KVO is installed.
        // Reconcile once so a restored expanded sidebar starts this tab's own
        // metrics session even though the initial KVO value is dropped.
        updateAIChatSidebarMetrics(isExpanded: !aiChatSplitViewItem.isCollapsed)

        // Track frame changes directly because split-view delegate callbacks are unreliable here.
        aiChatSplitViewItem.viewController.view.postsFrameChangedNotifications = true
        NotificationCenter.default.publisher(
            for: NSView.frameDidChangeNotification,
            object: aiChatSplitViewItem.viewController.view
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            guard !aiChatSplitViewItem.isCollapsed else { return }
            let width = aiChatSplitViewItem.viewController.view.frame.width
            guard width > 0 else { return }
            // Skip during expand animation to avoid persisting intermediate widths.
            guard !self.isAnimatingAIChatExpansion else { return }
            let newWidth = self.clampAIChatWidth(width)
            // Bounce guard: when a split partner pushed this width onto us via
            // `applyAIChatWidthFromPartner`, our split-view re-lays-out and
            // fires this notification with the same value. Skip the re-emit
            // so we don't ping-pong with the partner.
            guard abs(newWidth - self.lastKnownAIChatWidth) > 0.5 else { return }
            self.lastKnownAIChatWidth = newWidth
            self.persistAIChatSidebarStateIfNeeded(for: self.associatedTab)
            self.syncAIChatWidthToSplitPartner(newWidth)
        }
        .store(in: &cancellables)
    }

    /// In a split both panes have independent `aiChatSplitViewItem` geometry,
    /// but the chat itself is shared. After a manual resize on the active
    /// pane, push the new width into the partner pane's split item so that
    /// switching focus does not snap the chat back to the partner's stale
    /// width.
    private func syncAIChatWidthToSplitPartner(_ width: CGFloat) {
        for partner in splitPartnerControllers() {
            partner.applyAIChatWidthFromPartner(width)
        }
    }

    /// The controllers of this tab's other split panes, in slot order.
    private func splitPartnerControllers() -> [WebContentViewController] {
        guard let state = browserState,
              let tab = associatedTab,
              let group = state.splitGroup(forTabId: tab.guid),
              let container = parent as? WebContentContainerViewController else { return [] }
        return group.otherTabIds(of: tab.guid).compactMap { partnerId in
            guard let partner = container.findController(forTabId: partnerId), partner !== self else {
                return nil
            }
            return partner
        }
    }

    /// Re-drive the chat divider to the shared split width if it drifted while
    /// this VC was offscreen. Covers the "first pane switch after partner
    /// opened chat" case: B's `$aiChatCollapsed` KVO fires from the shared
    /// collapse mirror while B's splitView still has zero bounds, so
    /// `preferredThicknessFraction` and the minimumThickness expand trick
    /// can't size it; NSSplitView lays out at minimumThickness when B finally
    /// appears, and the visible chat snaps narrower than what the user saw.
    private func resyncSplitChatWidthIfNeeded() {
        guard let aiChatSplitViewItem,
              !aiChatSplitViewItem.isCollapsed,
              !isAnimatingAIChatExpansion,
              let tab = associatedTab,
              browserState?.splitGroup(forTabId: tab.guid) != nil else {
            return
        }
        let targetWidth = clampAIChatWidth(splitPartnerCurrentChatWidth() ?? lastKnownAIChatWidth)
        let splitView = contentSplitViewController.splitView
        let total = splitView.bounds.width
        guard total > 0 else { return }
        let currentWidth = aiChatSplitViewItem.viewController.view.frame.width
        guard abs(currentWidth - targetWidth) > 0.5 else { return }
        let dividerThickness = splitView.dividerThickness
        let position = max(0, total - targetWidth - dividerThickness)
        splitView.setPosition(position, ofDividerAt: 0)
        lastKnownAIChatWidth = targetWidth
        AppLogDebug("[AIChatSidebarCache] viewDidAppear resync: drove divider current=\(currentWidth) → target=\(targetWidth)")
    }

    /// Returns the split partner pane's currently-expanded chat width, if any.
    /// Used so a pane-focus flip within a split never snaps the visible chat
    /// to a per-origin cached value — the chat is visually shared across both
    /// panes, so we match what the user is already looking at.
    private func splitPartnerCurrentChatWidth() -> CGFloat? {
        for partner in splitPartnerControllers() {
            guard let partnerItem = partner.aiChatSplitViewItem, !partnerItem.isCollapsed else { continue }
            let frameWidth = partnerItem.viewController.view.frame.width
            if frameWidth > 0 { return frameWidth }
        }
        return nil
    }

    /// Apply a chat width pushed in from this controller's split partner.
    /// Updates `lastKnownAIChatWidth` so any future expand uses the synced
    /// value, and if the split item is currently uncollapsed, drives the
    /// divider to match so the visible width stays consistent across pane
    /// focus changes. Bounce-protected via the equality check in the frame
    /// observer.
    func applyAIChatWidthFromPartner(_ width: CGFloat) {
        let clamped = clampAIChatWidth(width)
        guard abs(clamped - lastKnownAIChatWidth) > 0.5 else { return }
        lastKnownAIChatWidth = clamped
        guard let aiChatSplitViewItem,
              !aiChatSplitViewItem.isCollapsed else { return }
        let splitView = contentSplitViewController.splitView
        let total = splitView.bounds.width
        guard total > 0 else { return }
        let dividerThickness = splitView.dividerThickness
        let position = max(0, total - clamped - dividerThickness)
        splitView.setPosition(position, ofDividerAt: 0)
    }
    
    /// Rebind tab observers when associated tab changes
    private func rebindTabObservers(for tab: Tab, splitViewItem: NSSplitViewItem) {
        // Cancel observers tied to the previous associated tab.
        tabObserverCancellables.removeAll()
        // Bind observers for the new associated tab.
        bindTabObservers(for: tab, splitViewItem: splitViewItem)
    }
    
    /// Bind observers for a specific tab
    private func bindTabObservers(for tab: Tab, splitViewItem: NSSplitViewItem) {
        // `dropFirst()` skips the initial state, so sync once up front.
        syncAIChatState(from: tab, to: splitViewItem)
        
        observeTabAIChatState(tab, splitViewItem: splitViewItem)
        observeTabAIChatEnabled(tab, splitViewItem: splitViewItem)
    }
    
    /// Sync AI Chat state from tab to splitViewItem.
    private func syncAIChatState(from tab: Tab, to splitViewItem: NSSplitViewItem) {
        // In a split the chat is shared, so autohide only when *both* panes
        // disable chat (e.g. both panes are on NTP). When the partner pane
        // still has chat enabled, mirror the shared collapsed state instead.
        guard tab.aiChatEnabled || partnerHasAIChatEnabled() else {
            if !splitViewItem.isCollapsed {
                isUpdatingAIChatState = true
                setAIChatSidebarCollapsed(true, item: splitViewItem)
                isUpdatingAIChatState = false
            }
            return
        }

        // Mirror the tab's collapsed state into the split item.
        if tab.aiChatCollapsed != splitViewItem.isCollapsed {
            if !tab.aiChatCollapsed {
                prepareAIChatWidthBeforeExpand(for: tab)
            }
            isUpdatingAIChatState = true
            setAIChatSidebarCollapsed(tab.aiChatCollapsed, item: splitViewItem)
            isUpdatingAIChatState = false
        }
    }
    
    /// Observe a specific tab's AI Chat collapsed state
    private func observeTabAIChatState(_ tab: Tab, splitViewItem: NSSplitViewItem) {
        tab.$aiChatCollapsed
            .dropFirst() // Initial sync happens through `syncAIChatState`.
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak splitViewItem, weak tab] collapsed in
                guard let self, let splitViewItem, let tab else { return }

                // Both mirrors (this one and the split item's KVO in
                // `setupAIChatObserver`) land a turn late, after the
                // `isUpdatingAIChatState` guard is long cleared. A delivery
                // the tab has already moved past is stale, with the newer
                // value queued behind it: acting on it flips the split back,
                // whose late KVO flips the tab back in turn — two stale
                // values chasing each other for good (an extension panel
                // reopened while an AI Chat expand was still in flight).
                guard collapsed == tab.aiChatCollapsed else {
                    // A dropped expand never showed the chat: its explicit
                    // open trigger must not be reported for the next open.
                    if !collapsed {
                        _ = self.browserState?.consumeAIChatSidebarOpenTrigger()
                    }
                    return
                }

                // Prevent observer feedback loops.
                guard !self.isUpdatingAIChatState else { return }

                // Ignore collapse changes while AI Chat is disabled — unless a
                // split partner still has chat enabled, in which case this
                // pane participates in the shared expand/collapse state so the
                // sidebar can be toggled from either pane of the split.
                guard tab.aiChatEnabled || self.partnerHasAIChatEnabled() else { return }

                if collapsed != splitViewItem.isCollapsed {
                    if !collapsed {
                        self.prepareAIChatWidthBeforeExpand(for: tab)
                        // When the focused pane in a split expands chat, push
                        // our width to the partner now (before its own expand
                        // observer fires) so both panes open to the same size.
                        if self.browserState?.focusingTab?.guid == tab.guid {
                            self.syncAIChatWidthToSplitPartner(self.lastKnownAIChatWidth)
                        }
                    }
                    // Guard against feedback loops while mirroring KVO back into the tab.
                    self.isUpdatingAIChatState = true
                    self.setAIChatSidebarCollapsed(collapsed, item: splitViewItem)
                    self.isUpdatingAIChatState = false
                    self.persistAIChatSidebarStateIfNeeded(for: tab)
                }
            }
            .store(in: &tabObserverCancellables)
    }
    
    /// Observe a specific tab's AI Chat enabled state
    private func observeTabAIChatEnabled(_ tab: Tab, splitViewItem: NSSplitViewItem) {
        tab.$aiChatEnabled
            .dropFirst() // The initial value is handled by the explicit sync step.
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak splitViewItem, weak tab] enabled in
                guard let self, let splitViewItem, let tab else { return }
                // Stale delivery (see `observeTabAIChatState`).
                guard enabled == tab.aiChatEnabled else { return }

                // Ignore recursive updates triggered by our own state sync.
                guard !self.isUpdatingAIChatState else { return }

                // In a split the chat is shared. Skip autohide while the
                // partner pane still has chat enabled — collapsing would
                // pull the sidebar out from under the partner's webpage.
                guard !enabled, !self.partnerHasAIChatEnabled() else {
                    return
                }

                if !splitViewItem.isCollapsed {
                    self.isUpdatingAIChatState = true
                    self.setAIChatSidebarCollapsed(true, item: splitViewItem)
                    self.isUpdatingAIChatState = false
                }
                // Each pane only observes its own tab's aiChatEnabled, so the
                // partner pane needs an explicit poke to re-evaluate once both
                // panes are NTP and the sidebar must collapse on both sides.
                self.refreshSplitPartnerAIChatSidebarState()
            }
            .store(in: &tabObserverCancellables)
    }

    /// True when this pane sits in a split whose other pane still has AI Chat
    /// enabled. Used by the autohide path so the sidebar stays open while at
    /// least one pane of the split can use chat.
    private func partnerHasAIChatEnabled() -> Bool {
        guard let state = browserState,
              let tab = associatedTab,
              let group = state.splitGroup(forTabId: tab.guid) else {
            return false
        }
        return group.otherTabIds(of: tab.guid).contains { partnerId in
            state.tabs.first(where: { $0.guid == partnerId })?.aiChatEnabled == true
        }
    }

    /// Ask this pane's split partner controller to re-sync its AI Chat
    /// sidebar against the latest combined state. Used when this pane's
    /// autohide kicks in so the partner pane converges on the new state
    /// rather than holding its own sidebar open.
    private func refreshSplitPartnerAIChatSidebarState() {
        for partner in splitPartnerControllers() {
            partner.refreshAIChatSidebarStateForPartnerNotification()
        }
    }

    /// Re-run the AI Chat sidebar sync against the current tab and partner
    /// states. Called by a split partner that has just flipped its own
    /// `aiChatEnabled` so this pane mirrors the new combined autohide state.
    func refreshAIChatSidebarStateForPartnerNotification() {
        guard let aiChatSplitViewItem, let tab = associatedTab else { return }
        syncAIChatState(from: tab, to: aiChatSplitViewItem)
    }

    private func setupView() {
        // Build the split view that hosts web content and optional AI Chat.
        setupContentSplitView()
        applyFills()

        // Set initial visibility state
        updateHeaderVisibility()

        // Observe configuration changes
        setupConfigObserver()
    }
    
    /// Sets up the internal layout for the left content container.
    private func setupLeftContainerLayout() {
        leftContainerView.wantsLayer = true
        // Circular, as Chromium rounds the page drawn in the content surface:
        // a continuous clip cuts inside the page's corner, so the operating
        // mask clipped here would leave a sliver of page outside it.
        leftContainerView.layer?.cornerCurve = .circular
        leftContainerView.layer?.cornerRadius = LiquidGlassCompatible.webContentInnerComponentsCornerRadius
        leftContainerView.layer?.masksToBounds = true
        // Border visibility is updated later based on the current layout mode.
        
        // Pin the header to the top edge of the left container.
        leftContainerView.addSubview(headerView)
        headerView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.top.equalToSuperview()
            headerHeightConstraint = make.height.equalTo(0).constraint
        }
        headerView.onCurrentTabUrlChanged = { [weak self] url in
            self?.updateHeaderVisibility()
        }

        // Reserve a stable slot for the bookmark bar between the header and host.
        leftContainerView.addSubview(bookmarkBarSlotView)
        bookmarkBarSlotView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.top.equalTo(headerView.snp.bottom)
            bookmarkBarHeightConstraint = make.height.equalTo(0).constraint
        }

        // Keep the host view directly below the bookmark slot; corner clipping stays on the parent.
        leftContainerView.addSubview(hostView)
        hostView.wantsLayer = true
        hostView.layer?.masksToBounds = true
        hostView.snp.makeConstraints { make in
            make.leading.trailing.bottom.equalToSuperview()
            make.top.equalTo(bookmarkBarSlotView.snp.bottom)
        }

        leftContainerView.addSubview(webContentProgressBar, positioned: .above, relativeTo: hostView)
        webContentProgressBar.snp.makeConstraints { make in
            make.leading.trailing.equalTo(hostView)
            make.top.equalTo(hostView)
            make.height.equalTo(2)
        }

        installAttachedBookmarkBarIfNeeded()
        // The host's children are replaced when page content is mounted.
        leftContainerView.addSubview(
            screenShareMirroredBorderOverlay,
            positioned: .above,
            relativeTo: hostView
        )
        screenShareMirroredBorderOverlay.snp.makeConstraints { make in
            make.leading.trailing.bottom.equalToSuperview()
            make.top.equalTo(bookmarkBarSlotView.snp.bottom)
        }
        screenShareMirroredBorderOverlay.setActive(false)
    }
    
    // MARK: - Content SplitView Setup
    
    /// Builds the split view containing the left content area and AI Chat.
    private func setupContentSplitView() {
        // Rounded container that wraps the split view.
        view.addSubview(splitViewContainer)
        view.addSubview(splitViewEdgeShadowView, positioned: .below, relativeTo: splitViewContainer)
        splitViewEdgeShadowView.snp.makeConstraints { make in
            make.edges.equalTo(splitViewContainer)
        }
        splitViewContainer.wantsLayer = true
        // Circular like leftContainerView, to match the page's corner.
        splitViewContainer.layer?.cornerCurve = .circular
        splitViewContainer.layer?.cornerRadius = LiquidGlassCompatible.webContentContainerCornerRadius
        splitViewContainer.layer?.masksToBounds = true
        splitViewContainer.snp.makeConstraints { make in
            splitViewLeadingConstraint = make.leading.equalToSuperview().constraint
            splitViewTrailingBottomConstraint = make.bottom.equalToSuperview().inset(contentLayout.edgeSpacing).constraint
            splitViewTrailingConstraint = make.trailing.equalToSuperview().inset(contentLayout.edgeSpacing).constraint
            make.top.equalToSuperview()
        }
        updateSplitViewLeadingInset()
        
        // Use `PhiSplitView` to hide the default divider styling.
        let phiSplitView = PhiSplitView()
        phiSplitView.isVertical = true
        contentSplitViewController.splitView = phiSplitView
        
        // Embed the split-view controller inside the rounded container.
        addChild(contentSplitViewController)
        splitViewContainer.addSubview(contentSplitViewController.view)
        contentSplitViewController.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        
        // Build the left-side content stack.
        setupLeftContainerLayout()
        
        // Wrap the left content so layout mode can adjust its inset.
        leftContainerWrapper.addSubview(leftContainerView)
        leftContainerView.snp.makeConstraints { make in
            leftContainerInsetConstraint = make.edges.equalToSuperview().inset(0).constraint
        }
        leftContainerWrapper.cardEdges = leftContainerInsetConstraint?.layoutConstraints ?? []
        
        // Left split item hosts the web content container.
        let leftContainerVC = NSViewController()
        leftContainerVC.view = leftContainerWrapper
        
        webContentSplitViewItem = NSSplitViewItem(viewController: leftContainerVC)
        webContentSplitViewItem.holdingPriority = .init(rawValue: 240)
        contentSplitViewController.addSplitViewItem(webContentSplitViewItem)
        
        // Skip AI Chat entirely in incognito mode.
        guard browserState?.isIncognito != true, let chatVC = embeddedChatViewController else { return }
        chatVC.hasContentSurface = hasContentSurface

        let aiChatSplitViewItem = NSSplitViewItem(viewController: chatVC)
        aiChatSplitViewItem.minimumThickness = 300
        aiChatSplitViewItem.maximumThickness = 800
        aiChatSplitViewItem.canCollapse = true
        aiChatSplitViewItem.isCollapsed = true
        aiChatSplitViewItem.holdingPriority = .init(rawValue: 260)
        contentSplitViewController.addSplitViewItem(aiChatSplitViewItem)
        self.aiChatSplitViewItem = aiChatSplitViewItem
    }
    
    /// Returns the splitView container's frame in the given coordinate space —
    /// used by the outer-border coordinator on the parent controller.
    func splitViewContainerFrame(in coordView: NSView) -> CGRect {
        splitViewContainer.convert(splitViewContainer.bounds, to: coordView)
    }

    func setSplitViewContainerBorderVisible(_ isVisible: Bool) {
        splitViewContainer.layer?.borderWidth = isVisible ? 1 : 0
        if isVisible {
            splitViewContainer.phiLayer?.setBorderColor(.border)
        }
    }

    /// Returns the actual web-page area (below the header and bookmark bar)
    /// in the given coordinate space. The split-drop hint uses this to
    /// confine its highlight to the page region.
    func pageContentAreaFrame(in coordView: NSView) -> CGRect {
        hostView.convert(hostView.bounds, to: coordView)
    }

    /// Toggles the AI Chat panel when the associated tab allows it.
    func toggleAIChatInTraditionalLayout(
        trigger: BrowserState.AIChatSidebarOpenTrigger = .button
    ) {
        guard browserState?.groupOverviewState == nil,
              associatedTab?.aiChatEnabled == true else {
            return
        }
        if associatedTab?.aiChatCollapsed == true {
            browserState?.prepareAIChatSidebarOpen(trigger: trigger)
        }
        // Updating the tab model is enough; observers drive the UI update.
        associatedTab?.toggleAIChat()
    }

    private func updateAIChatSidebarMetrics(isExpanded: Bool) {
        let transition = aiChatSidebarMetricsSession.update(
            isExpanded: isExpanded,
            uptime: ProcessInfo.processInfo.systemUptime
        )

        switch transition {
        case .opened:
            let trigger = browserState?.consumeAIChatSidebarOpenTrigger() ?? .restore
            PostHogSDK.shared.capture("ai_sidebar_opened", properties: [
                "trigger": trigger.rawValue,
            ])
            if trigger != .restore {
                FirstTimeActionTracker.capture(.aiSidebarOpened)
            }
        case let .closed(durationSeconds):
            PostHogSDK.shared.capture("ai_sidebar_closed", properties: [
                "duration_seconds": durationSeconds,
            ])
        case nil:
            break
        }
    }

    private func bindContentObservers(for tab: Tab) {
        contentObserverCancellables.removeAll()
        tab.$url
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tab] url in
                self?.updateContentForTab(tab)
                self?.persistAIChatSidebarStateIfNeeded(for: tab)
                if self?.pendingChromeRefocusOnUrlReady == true,
                   let url,
                   !url.isEmpty {
                    AppLogDebug("🔍 [Focus] URL arrived — retrying Chromium focus (tabGuid: \(tab?.guid ?? -1))")
                    self?.restoreFocusForCurrentTab()
                }
            }
            .store(in: &contentObserverCancellables)
        // Renderer crash state flips the content host between the crash view
        // and live web content. removeDuplicates keeps an unchanged crashState
        // from rebuilding the crash view.
        tab.$crashState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tab] _ in
                self?.updateContentForTab(tab)
            }
            .store(in: &contentObserverCancellables)
        tab.$isBeingMirrored
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshScreenShareMirroredBorderPresentation()
            }
            .store(in: &contentObserverCancellables)
        refreshScreenShareMirroredBorderPresentation()
    }

    private func bindProgressObservers(for tab: Tab) {
        progressObserverCancellables.removeAll()
        lastProgressLogBucket = nil
        webContentProgressBar.resetForNewTab()

        AppLogDebug("[ProgressBar] Bind progress observer tabId=\(tab.guid), isNTP=\(tab.isNTP), progress=\(tab.loadingProgress), layoutEnabled=\(webContentProgressBar.isLayoutEnabled)")

        // Keep the initial update inline. Release WMO can miscompile a
        // parameterized local closure that captures multiple weak references.
        let initialProgress = tab.isNTP ? 0 : tab.loadingProgress
        webContentProgressBar.setProgress(initialProgress, animated: false)
        logProgressIfNeeded(progress: tab.isNTP ? 0 : tab.loadingProgress, tabId: tab.guid, isNTP: tab.isNTP)

        let context = ProgressObserverContext(controller: self, tab: tab)
        tab.$loadingProgress
            .removeDuplicates()
            .combineLatest(tab.$isLoading)
            .receive(on: DispatchQueue.main)
            .sink { [context] progress, isLoading in
                guard let self = context.controller else { return }
                let isNTP = context.tab?.isNTP == true
                var effectiveProgress: CGFloat = isNTP ? 0 : progress
                if !isLoading {
                    effectiveProgress = 0
                }
                AppLogDebug("progress: \(progress), isloading: \(isLoading)")
                self.webContentProgressBar.setProgress(effectiveProgress)
                self.logProgressIfNeeded(progress: effectiveProgress, tabId: context.tab?.guid, isNTP: isNTP)
            }
            .store(in: &progressObserverCancellables)
    }

    private func logProgressIfNeeded(progress: CGFloat, tabId: Int?, isNTP: Bool) {
        let bucket: Int
        if progress <= 0 {
            bucket = 0
        } else if progress >= 1 {
            bucket = 2
        } else {
            bucket = 1
        }
        guard bucket != lastProgressLogBucket else { return }
        lastProgressLogBucket = bucket
        AppLogDebug("[ProgressBar] tabId=\(tabId ?? -1) stateBucket=\(bucket) progress=\(progress) isNTP=\(isNTP)")
    }

    private func updateContentForTab(_ tab: Tab?) {
        guard let tab else { return }
        hostView.enclosesFractionalBounds = tab.isNTP
        defer {
            updateLoginRequiredPresentation(for: tab)
            updateHeaderAndBookmarkBarSeparators()
        }
        let page = nativePage(for: tab)
        let coversNativePageExit = page == nil && isShowingSoloNativePage(for: tab)
        if page != nil {
            removeNativePageExitCover()
        }
        // Tear down a solo native page as soon as its URL leaves the native route,
        // even if this tab's controller is currently off-window. Background
        // split members defer to the focused host's partner-URL subscription so
        // their pane is replaced atomically instead of being removed in place.
        if page == nil,
           browserState?.splitGroup(forTabId: tab.guid) == nil {
            hideNativePageIfNeeded()
        }
        if browserState?.groupOverviewState != nil {
            if page == nil {
                hideNativePageIfNeeded()
            }
            return
        }
        // For split members, only the focused VC may run this — same rule the
        // `$splits` subscription enforces. Other entry points (`tab.$url`
        // re-emit on a background member, the deferred re-run below) can fire
        // on a member whose VC is currently behind another's; letting them
        // run installSplitContent steals BOTH panes back into the hidden VC's
        // split host, and the visible VC renders an empty host (both panes
        // blank) until the user switches away and back.
        if browserState?.splitGroup(forTabId: tab.guid) != nil,
           browserState?.focusingTab?.guid != tab.guid {
            return
        }
        // setupView calls this from inside loadView, before the controller's
        // view has been added to its superview — so view.window is nil. In
        // the "Open as Split" flow, state.splits already contains the new
        // split at this point, so installSplitContent runs and reparents the
        // partner pane into a windowless host. The whole subtree then
        // transitions windowless→window in one batch when addSubview finally
        // happens, and RenderWidgetHostViewCocoa for the brand-new tab
        // mis-resumes its compositor through that batch transition — the
        // pane stays blank. Defer until we have a window so the mount is a
        // stable in-window operation.
        if view.window == nil {
            guard parent != nil || view.superview != nil else { return }
            scheduleDeferredContentUpdate(for: tab)
            return
        }
        deferredContentUpdateTabId = nil
        if page == nil {
            hideNativePageIfNeeded()
        }
        // Crashed renderer takes priority over NTP / web content. When the split
        // host can actually be mounted, the per-pane crash overlay (Task 11)
        // handles it; otherwise (not in a split, partner pane not yet ready, or
        // content-fullscreen) the split falls back to a single-view mount that
        // never runs the per-pane overlay — so cover the whole pane with the
        // crash page here. When not crashed, tear down any crash view first.
        if tab.crashState != nil, !canMountSplitHost(for: tab) {
            showCrashedPage(for: tab)
        } else {
            teardownCrashedPage()
            if let page {
                showNativePage(page, for: tab)
            } else if shouldShowNativeNtp(for: tab) {
                showNativeNtp(for: tab)
            } else if let webView = tab.webContentView {
                showWebContent(webView, tabId: tab.guid)
                if coversNativePageExit, contentMode == .webContent, activeSplitForCurrentTab() == nil {
                    coverWebContent(untilPaintOf: tab)
                }
                #if DEBUG
                browserState?.triggerAutoReaderIfRequested(for: tab)
                #endif
            }
        }
    }

    private func scheduleDeferredContentUpdate(for tab: Tab) {
        deferredContentUpdateTabId = tab.guid
        guard !isDeferredContentUpdateScheduled else { return }
        isDeferredContentUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isDeferredContentUpdateScheduled = false
            self.flushDeferredContentUpdateIfPossible()
        }
    }

    private func flushDeferredContentUpdateIfPossible() {
        guard hasDeferredContentUpdate,
              let tab = associatedTab,
              view.window != nil else { return }
        deferredContentUpdateTabId = nil
        updateContentForTab(tab)
    }

    /// Whether the tab's content waits for the deferred update. A
    /// never-shown tab's does from its first mount: `viewWillAppear` runs
    /// before its view has a window.
    var hasDeferredContentUpdate: Bool {
        associatedTab.map { deferredContentUpdateTabId == $0.guid } ?? false
    }

    /// Restores this tab to a clean NTP after a Space URL rule routed a
    /// navigation that started here to another Space. Regular windows use the
    /// Chromium-rendered NTP; incognito windows may use the native NTP view.
    func resetToCleanNewTab() {
        guard let tab = associatedTab else { return }

        if tab.usesNativeNTP {
            showNativeNtp(for: tab)
            nativeNtpController?.resetToInitialState(for: tab)
            if let wrapper = tab.webContentWrapper, !(tab.url?.isNTP ?? false) {
                wrapper.navigate(toURL: "chrome://newtab")
            }
            return
        }

        guard let wrapper = tab.webContentWrapper else { return }
        if let webView = tab.webContentView {
            showWebContent(webView, tabId: tab.guid)
        }
        // The cancelled in-place navigation can leave the source WebContents in
        // a stale transient state. Navigate the regular web NTP back to newtab;
        // chrome:// is not http/https, so Space URL rules do not re-route it.
        wrapper.navigate(toURL: "chrome://newtab")
    }

    /// Re-mount content when this controller becomes current.
    /// One WebContentViewController exists per tab. When two split tabs
    /// trade focus, each `installSplitContent` reparents the partner's
    /// `webContentView` into its own split host, so the previously-active
    /// controller ends up with a split host whose views have been stolen.
    /// Similarly, a controller can be left holding a stale split host
    /// after its split was dissolved while it was inactive. Re-running
    /// the mount path here re-claims views and reconciles the hierarchy.
    func refreshContentForCurrentTab() {
        guard let tab = associatedTab else { return }
        updateContentForTab(tab)
        // Re-attach the AI Chat view synchronously while the outgoing
        // controller is still in-window. Switching the active pane of a split
        // swaps the visible controller; the split shares one chat tab, so its
        // Chromium webContentView must move between the two panes' chat hosts.
        // Doing it here (same-window move) avoids the windowless transition
        // that blanks the renderer — mirrors the split-content remount above.
        if view.window != nil {
            embeddedChatViewController?.reattachAIChatViewIfNeeded()
        }
    }

    /// The active split this controller's tab is part of, or nil.
    /// Content-fullscreen still forces a single-view fallback (the page owns
    /// the whole window). DevTools is now scoped to the inspected pane via
    /// `SplitPaneHostView.attachDevTools(pane:…)`, so we keep rendering the
    /// split when DevTools is open — otherwise focusing the inspected tab
    /// would collapse the split and the inspected page would take over the
    /// whole hostView.
    private func activeSplitForCurrentTab() -> SplitGroup? {
        guard let tab = associatedTab, let state = browserState else { return nil }
        if tab.isInContentFullscreen { return nil }
        return state.splitGroup(forTabId: tab.guid)
    }

    /// The other panes' tabs in slot order, or nil when any is missing.
    private func partnerTabs(for group: SplitGroup, ownTabId: Int) -> [Tab]? {
        var partners: [Tab] = []
        for partnerId in group.otherTabIds(of: ownTabId) {
            guard let partner = browserState?.tabs.first(where: { $0.guid == partnerId }) else { return nil }
            partners.append(partner)
        }
        return partners
    }

    /// Candidate pages for the surface reconciler; it checks their actual
    /// ancestry before sending placement, including for docked DevTools.
    /// Keep the installed split partner until teardown, even if the model
    /// already dissolved the split or entered content fullscreen.
    var contentSurfaceTabs: [Tab] {
        var tabs: [Tab] = []
        if let tab = associatedTab {
            tabs.append(tab)
            if isSplitContentMounted {
                tabs.append(contentsOf: mountedSplitPartners)
            }
        }
        if let chat = aiChatSplitViewItem?.viewController as? EmbeddedChatViewController,
           let tab = chat.currentAIChatTab {
            tabs.append(tab)
        }
        return tabs
    }

    /// True only when this tab's split can actually be mounted right now: it's in
    /// an active split (not content-fullscreen) AND the partner pane's native
    /// view exists. `installSplitContent` otherwise falls back to a single-view
    /// mount that skips `reconcileSplitCrashViews`, so a crashed tab would show
    /// its dead view bare — gate crash display on this, not mere split membership.
    private func canMountSplitHost(for tab: Tab) -> Bool {
        guard !tab.isInContentFullscreen,
              let group = browserState?.splitGroup(forTabId: tab.guid),
              let partners = partnerTabs(for: group, ownTabId: tab.guid) else {
            return false
        }
        // A native renderer partner is mountable even before (or without)
        // a Chromium view; `partnerPaneView(for:)` resolves its real view.
        return partners.allSatisfy { partner in
            partner.webContentView != nil ||
            partner.usesNativeNTP ||
            nativePage(for: partner) != nil
        }
    }

    private func nativePage(for tab: Tab) -> NativeTabPage? {
        guard browserState?.isIncognito != true else { return nil }
        return NativeTabPage(url: tab.url)
    }

    private func ensureNativePageController(
        _ page: NativeTabPage,
        state: BrowserState
    ) -> NSViewController {
        if let existing = nativePageController, nativePageControllerPage == page {
            return existing
        }
        hideNativePageIfNeeded()
        let created: NSViewController
        switch page {
        case .bookmarkManager:
            created = BookmarkManagerViewController(browserState: state)
        case .history(let initialTab):
            created = NativeHistoryViewController(browserState: state, initialTab: initialTab,
                                                  host: .tab(hostTab: { [weak self] in self?.associatedTab }))
        }
        nativePageController = created
        nativePageControllerPage = page
        return created
    }

    private func focusNativePage() {
        switch nativePageController {
        case let controller as BookmarkManagerViewController:
            controller.focusContent()
        case let controller as NativeHistoryViewController:
            controller.focusContent()
        default:
            break
        }
    }

    private func showNativePage(_ page: NativeTabPage, for tab: Tab) {
        guard let state = browserState else { return }

        let controller = ensureNativePageController(page, state: state)
        if controller.parent == nil {
            addChild(controller)
        }

        // Match Native NTP's split ownership: only the focused pane installs the
        // shared split host, while a partner lends this controller's view through
        // `splitPaneContentView()`.
        if let group = activeSplitForCurrentTab() {
            guard view.window != nil else {
                contentMode = .nativePage
                return
            }
            controller.view.snp.removeConstraints()
            installSplitContent(
                group: group,
                ownTabId: tab.guid,
                ownNativeView: controller.view
            )
            contentMode = .nativePage
            return
        }

        if controller.view.superview !== hostView {
            if let existing = currentSplitHost {
                existing.removeFromSuperview()
                currentSplitHost = nil
                teardownAllSplitCrashViews()
            }
            hostView.subviews.forEach { $0.removeFromSuperview() }
            hostView.addSubview(controller.view)
            controller.view.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
        }
        contentMode = .nativePage
    }

    private func isShowingSoloNativePage(for tab: Tab) -> Bool {
        guard contentMode == .nativePage,
              browserState?.splitGroup(forTabId: tab.guid) == nil,
              let pageView = nativePageController?.view else { return false }
        return pageView.window != nil && pageView.superview === hostView
    }

    private func coverWebContent(untilPaintOf tab: Tab) {
        removeNativePageExitCover()
        let tabId = tab.guid
        let cover = NSView()
        cover.wantsLayer = true
        cover.phiLayer?.setBackgroundColor(.extensionSurfaceBackground)
        hostView.addSubview(cover)
        cover.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        nativePageExitCover = cover
        AppLogDebug("[NativePage] exit cover installed for tab \(tabId)")
        nativePageExitObserver = NotificationCenter.default.addObserver(
            forName: .browserTabReadyToDisplay, object: browserState, queue: .main) { [weak self] notification in
            guard notification.userInfo?["tabId"] as? Int == tabId else { return }
            MainActor.assumeIsolated { [weak tab] in
                // Before the response the old document is still current: the native route's WebUI paints once its
                // view is mounted, which is not the destination's first paint.
                if tab?.webContentWrapper?.loadingState == .waiting {
                    AppLogDebug("[NativePage] exit cover kept: paint before the response for tab \(tabId)")
                    return
                }
                AppLogDebug("[NativePage] exit cover removed: destination painted for tab \(tabId)")
                self?.removeNativePageExitCover()
            }
        }
        // A navigation that never paints a new page (a download, a 204) must not leave the snapshot up.
        let timeout = DispatchWorkItem { [weak self] in
            AppLogDebug("[NativePage] exit cover timed out for tab \(tabId)")
            self?.removeNativePageExitCover()
        }
        nativePageExitTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    private func removeNativePageExitCover() {
        nativePageExitTimeout?.cancel()
        nativePageExitTimeout = nil
        if let nativePageExitObserver { NotificationCenter.default.removeObserver(nativePageExitObserver) }
        nativePageExitObserver = nil
        nativePageExitCover?.removeFromSuperview()
        nativePageExitCover = nil
    }

    private func hideNativePageIfNeeded() {
        guard let controller = nativePageController else { return }
        (controller as? BookmarkManagerViewController)?.finishAnalyticsSession()
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        nativePageController = nil
        nativePageControllerPage = nil
        if contentMode == .nativePage {
            contentMode = nil
        }
    }

    private func shouldShowNativeNtp(for tab: Tab) -> Bool {
        guard tab.usesNativeNTP else { return false }
        if tab.isNTP {
            return true
        }
        if let url = tab.url, !url.isEmpty {
            return false
        }
        return contentMode != .webContent
    }

    private func ensureNativeNtpController(state: BrowserState) -> NewTabViewController {
        if let existing = nativeNtpController {
            return existing
        }
        let created = NewTabViewController(state: state)
        nativeNtpController = created
        return created
    }

    private func showNativeNtp(for tab: Tab) {
        guard let state = browserState else { return }

        let controller = ensureNativeNtpController(state: state)
        if controller.parent == nil {
            addChild(controller)
        }

        // Split-aware: while this tab is a pane of an active split, the NTP
        // renders INSIDE its pane of the split host. Mounting it full-bleed
        // below would wipe the split host out of hostView and collapse the
        // split to just this pane the moment the NTP tab gets focused.
        if let group = activeSplitForCurrentTab() {
            // In-window only: SplitPaneHostView.attach preconditions on a
            // window, and this method is reachable while the controller is
            // off-window — e.g. via `updateAssociatedTab` →
            // `restoreFocusForCurrentTab` during a focus switch, before the
            // container mounts the view. Off-window, touch nothing: the NTP
            // view may currently be serving as a pane inside the focused
            // partner's LIVE split host, and the full-bleed mount below
            // would steal it mid-display. The deferred content update /
            // viewDidAppear re-runs the mount path in-window.
            guard view.window != nil else {
                contentMode = .nativeNtp
                return
            }
            controller.updateForTab(tab)
            // Drop the full-bleed edge constraints from a prior solo mount
            // BEFORE the split host reparents this view into its pane
            // container. The container is a DESCENDANT of the same hostView,
            // so AppKit does not auto-remove them on the move (the view never
            // leaves the constraint holder's subtree) — the stale required
            // "edges == hostView" then fights the pane's frame-based layout
            // and the engine resolves by collapsing the whole window to the
            // omnibox's required-height chain.
            controller.view.snp.removeConstraints()
            installSplitContent(group: group, ownTabId: tab.guid, ownNativeView: controller.view)
            contentMode = .nativeNtp
            return
        }

        if controller.view.superview !== hostView {
            hostView.subviews.forEach { $0.removeFromSuperview() }
            currentSplitHost = nil
            hostView.addSubview(controller.view)
            // remake, not make: a repeated full-bleed mount (split dissolved
            // and re-formed, content refreshes) must replace any surviving
            // edge constraints instead of stacking duplicates.
            controller.view.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
        }

        controller.updateForTab(tab)
        contentMode = .nativeNtp
    }

    private func showWebContent(_ contentView: NSView, tabId: Int) {
        if let group = activeSplitForCurrentTab() {
            installSplitContent(group: group, ownTabId: tabId, ownNativeView: contentView)
            contentMode = .webContent
            updateLeftContainerStyleForCurrentAIChatState()
            return
        }
        if let preview = browserState?.pendingSplitPreview,
           preview.partnerTabId == tabId, preview.joining == nil,
           associatedTab?.devToolsAttached != true {
            installSplitPreview(ownNativeView: contentView)
            contentMode = .webContent
            updateLeftContainerStyleForCurrentAIChatState()
            return
        }
        // A page that has made way for a dragged or dropped tab stays there
        // across content refreshes; the preview's own end puts it back.
        if isShowingSplitCreationPreview(of: contentView) {
            contentMode = .webContent
            updateLeftContainerStyleForCurrentAIChatState()
            return
        }
        removeSplitPreview(keeping: contentView)
        // Tear down any leftover split host before re-mounting single content.
        var leavesSplitPane = false
        if let existing = currentSplitHost {
            // This tab's page moves out of its pane first, within the window,
            // as in `removeSplitPreview(keeping:)`. Removed with the host, it
            // would leave the window: AppKit then drops its mark that the
            // pointer is over the page, so mouse moves stop reaching the page
            // until the pointer crosses its edge (never, over a page filling
            // a fullscreen window), and the page loses the keyboard.
            if contentView.isDescendant(of: existing) {
                hostView.addSubview(contentView)
                leavesSplitPane = true
            }
            existing.removeFromSuperview()
            currentSplitHost = nil
            teardownAllSplitCrashViews()
        }
        // Check if content view is already the primary view in hostView. A
        // page just out of its pane still needs the single-view mount (its
        // frame, any docked DevTools).
        if !leavesSplitPane,
           hostView.subviews.contains(contentView),
           contentView.superview === hostView {
            contentMode = .webContent
            updateLeftContainerStyleForCurrentAIChatState()
            return
        }
        addWebContentView(contentView, tabId: tabId)
        refreshScreenShareMirroredBorderPresentation()
        contentMode = .webContent
        updateLeftContainerStyleForCurrentAIChatState()
    }

    /// Mount the native crash page for a crashed (non-split) tab, replacing the
    /// dead web content in `hostView`. Rebuilt per crash because the controller
    /// renders a fixed `CrashPageData` snapshot.
    private func showCrashedPage(for tab: Tab) {
        guard let crashData = tab.crashState else { return }
        // The owning session, not the window's controller: in hosted mode
        // the window is the slot's shell, whose controller is whichever
        // Space is presented — a background Space's crash would otherwise
        // reload and open help through the Space the user is looking at.
        guard let host = browserState?.windowController else {
            return
        }
        // Already showing this exact crash for this tab — don't rebuild (avoids
        // a flicker when an unrelated re-render, e.g. tab.$url, re-enters here).
        // Skip the rebuild only if our overlay is STILL mounted on hostView for
        // this same crash. Another path (e.g. leaving group overview) may have
        // cleared hostView without dropping the controller — then we must re-add.
        if let controller = crashedPageController,
           controller.view.superview === hostView,
           shownCrashTabId == tab.guid, shownCrashData == crashData {
            return
        }
        teardownCrashedPage()
        // Tear down any leftover split host before mounting single content.
        if let existing = currentSplitHost {
            existing.removeFromSuperview()
            currentSplitHost = nil
            teardownAllSplitCrashViews()
        }
        let controller = RendererCrashViewController(tabId: tab.guid, data: crashData, host: host)
        crashedPageController = controller
        shownCrashTabId = tab.guid
        shownCrashData = crashData
        addChild(controller)
        // Overlay on TOP of the existing (dead) content — do NOT clear hostView
        // or reparent the Chromium view. Avoids reparent-churn flicker; the
        // reloaded page paints back into the same view once the overlay lifts.
        hostView.addSubview(controller.view)
        controller.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }

    /// Remove the crash page controller when leaving the crashed state. The
    /// next `showNativeNtp` / `showWebContent` clears `hostView` itself; this
    /// drops the child controller so it doesn't linger across tabs.
    private func teardownCrashedPage() {
        guard crashedPageController != nil else { return }
        crashedPageController?.view.removeFromSuperview()
        crashedPageController?.removeFromParent()
        crashedPageController = nil
        shownCrashData = nil
        shownCrashTabId = nil
    }

    /// Reconcile per-pane crash views for the split host: a crashed pane-tab
    /// gets a crash view overlaid on its pane; a recovered one is detached.
    /// Mirrors `restorePerPaneDevToolsState`. Runs on the focused VC's split
    /// mount (focus / splits change); partner reactivity is Task 12. Stale
    /// controllers from a membership change are dropped first.
    private func reconcileSplitCrashViews(host: SplitPaneHostView, group: SplitGroup) {
        let liveTabIds = Set(group.tabIds)
        for tabId in Array(splitCrashControllers.keys) where !liveTabIds.contains(tabId) {
            dropSplitCrashController(tabId: tabId)
        }
        for (slot, tabId) in group.tabIds.enumerated() {
            reconcileCrashView(host: host, slot: slot, tabId: tabId)
        }
    }

    private func reconcileCrashView(host: SplitPaneHostView,
                                    slot: Int,
                                    tabId: Int) {
        guard let tab = browserState?.tabs.first(where: { $0.guid == tabId }),
              let crashData = tab.crashState,
              let hostWC = browserState?.windowController else {
            host.detachCrashView(slot: slot)
            dropSplitCrashController(tabId: tabId)
            return
        }
        // Already showing THIS tab's crash view on THIS pane with unchanged
        // data — keep it (the keep set preserves it across attach(); rebuilding
        // would flicker). Identity-check the pane's current crash view against
        // this tab's controller so a Reverse-Panes swap (both panes crashed,
        // equal data) can't leave crossed crash pages / wrong-tab Reload.
        if let controller = splitCrashControllers[tabId],
           host.crashView(slot: slot) === controller.view,
           splitCrashData[tabId] == crashData {
            return
        }
        dropSplitCrashController(tabId: tabId)
        let controller = RendererCrashViewController(tabId: tabId, data: crashData, host: hostWC)
        splitCrashControllers[tabId] = controller
        splitCrashData[tabId] = crashData
        addChild(controller)
        host.attachCrashView(slot: slot, crashView: controller.view)
    }

    private func dropSplitCrashController(tabId: Int) {
        guard let controller = splitCrashControllers[tabId] else { return }
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        splitCrashControllers[tabId] = nil
        splitCrashData[tabId] = nil
    }

    /// Drop all split crash controllers — used when leaving split mode (the
    /// split host is being torn down, so its panes' crash views go with it).
    private func teardownAllSplitCrashViews() {
        for tabId in Array(splitCrashControllers.keys) {
            dropSplitCrashController(tabId: tabId)
        }
    }

    /// (Re)bind subscriptions for partner state owned by the focused split host.
    /// The partner's own VC cannot safely remount while it is behind this one.
    func updatePartnerCrashSubscription() {
        partnerCrashCancellables.removeAll()
        partnerContentCancellables.removeAll()
        partnerMirroredCancellables.removeAll()
        guard let tab = associatedTab,
              let state = browserState,
              state.focusingTab?.guid == tab.guid,
              let group = state.splitGroup(forTabId: tab.guid) else {
            return
        }
        for partnerId in group.otherTabIds(of: tab.guid) {
            guard let partner = state.tabs.first(where: { $0.guid == partnerId }) else { continue }
            partner.$crashState
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshSplitCrashOverlays()
                }
                .store(in: &partnerCrashCancellables)
            partner.$isBeingMirrored
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshSplitMirroredBorders()
                }
                .store(in: &partnerMirroredCancellables)
            partner.$url
                .removeDuplicates()
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshContentForSplitPartnerURLChange()
                }
                .store(in: &partnerContentCancellables)
        }
    }

    /// Drop focused-host partner subscriptions unconditionally. The container
    /// calls this on the outgoing focused VC because its observers do not re-run.
    func cancelPartnerCrashSubscription() {
        partnerCrashCancellables.removeAll()
        partnerContentCancellables.removeAll()
        partnerMirroredCancellables.removeAll()
    }

    private func refreshContentForSplitPartnerURLChange() {
        guard let tab = associatedTab,
              browserState?.focusingTab?.guid == tab.guid,
              view.window != nil else { return }
        updateContentForTab(tab)
    }

    /// Reconcile both panes' crash overlays against the currently-mounted split
    /// host. Driven by the partner-crash subscription so a non-focused pane's
    /// crash/recover updates without waiting for a focus switch.
    private func refreshSplitCrashOverlays() {
        guard let host = currentSplitHost,
              let tab = associatedTab,
              let group = browserState?.splitGroup(forTabId: tab.guid) else { return }
        reconcileSplitCrashViews(host: host, group: group)
    }

    private func refreshScreenShareMirroredBorderPresentation() {
        guard associatedTab?.isInContentFullscreen != true else {
            screenShareMirroredBorderOverlay.setActive(false)
            hideSplitMirroredBorders()
            return
        }

        if currentSplitHost != nil,
           let tab = associatedTab,
           browserState?.splitGroup(forTabId: tab.guid) != nil {
            screenShareMirroredBorderOverlay.setActive(false)
            refreshSplitMirroredBorders()
        } else if let tab = associatedTab {
            hideSplitMirroredBorders()
            screenShareMirroredBorderOverlay.setActive(tab.isBeingMirrored)
        } else {
            screenShareMirroredBorderOverlay.setActive(false)
            hideSplitMirroredBorders()
        }
    }

    private func refreshSplitMirroredBorders() {
        guard let host = currentSplitHost,
              let tab = associatedTab,
              let group = browserState?.splitGroup(forTabId: tab.guid) else {
            hideSplitMirroredBorders()
            return
        }
        reconcileSplitMirroredBorders(host: host, group: group)
    }

    private func reconcileSplitMirroredBorders(host: SplitPaneHostView, group: SplitGroup) {
        for (slot, tabId) in group.tabIds.enumerated() {
            let mirrored = browserState?.tabs.first(where: { $0.guid == tabId })?.isBeingMirrored == true
            host.setMirroredBorderVisible(mirrored, slot: slot)
        }
        screenShareMirroredBorderOverlay.setActive(false)
    }

    private func hideSplitMirroredBorders() {
        guard let host = currentSplitHost else { return }
        for slot in 0..<host.paneCount {
            host.setMirroredBorderVisible(false, slot: slot)
        }
    }

    /// The view representing this controller's tab inside a split pane. Native
    /// URL renderers stay owned by this tab's controller even when the focused
    /// partner borrows their view into its split host.
    func splitPaneContentView() -> NSView? {
        guard let tab = associatedTab else { return nil }
        if let page = nativePage(for: tab), let state = browserState {
            let controller = ensureNativePageController(page, state: state)
            if controller.parent == nil {
                addChild(controller)
            }
            return controller.view
        }
        hideNativePageIfNeeded()
        if shouldShowNativeNtp(for: tab), let state = browserState {
            let controller = ensureNativeNtpController(state: state)
            if controller.parent == nil {
                addChild(controller)
            }
            controller.updateForTab(tab)
            return controller.view
        }
        return tab.webContentView
    }

    /// The partner pane's content view, resolved through the partner tab's
    /// own controller so a native-rendered partner contributes its native view
    /// rather than the hidden Chromium contents. Falls back to the raw web view
    /// when the container lookup is unavailable.
    ///
    /// The lookup is `splitPaneCompanionController` — NOT the focus-switch
    /// get-or-create — because this runs inside `installSplitContent` and the
    /// focus path's `updateAssociatedTab` re-enters the partner's own mount,
    /// which then resolves US as its partner: two native-NTP panes remount
    /// each other in unbounded mutual recursion (stack-overflow crash).
    private func partnerPaneView(for partner: Tab) -> NSView? {
        if let container = parent as? WebContentContainerViewController,
           let partnerController = container.splitPaneCompanionController(for: partner),
           let paneView = partnerController.splitPaneContentView() {
            return paneView
        }
        return partner.webContentView
    }

    /// Mount or update the SplitPaneHostView so that this tab and its partner
    /// render side-by-side. Falls back to single-view if partner's nativeView
    /// is missing (e.g. partner not yet finished loading its WebContents).
    private func installSplitContent(group: SplitGroup,
                                     ownTabId: Int,
                                     ownNativeView: NSView) {
        guard let ownSlot = group.slot(of: ownTabId),
              let partners = partnerTabs(for: group, ownTabId: ownTabId) else {
            addWebContentView(ownNativeView, tabId: ownTabId)
            return
        }
        // Every pane's view in slot order; a partner whose view is not ready
        // yet means showing ourself alone for now — the splits subscription
        // re-triggers when the partner's view arrives.
        var paneViews: [NSView] = []
        var partnerIterator = partners.makeIterator()
        for tabId in group.tabIds {
            if tabId == ownTabId {
                paneViews.append(ownNativeView)
                continue
            }
            guard let partner = partnerIterator.next(),
                  let partnerNativeView = partnerPaneView(for: partner) else {
                addWebContentView(ownNativeView, tabId: ownTabId)
                return
            }
            paneViews.append(partnerNativeView)
        }

        // Give a new tab's webContentView a window via hostView before the
        // split host moves it. In the "Open as Split" flow this view arrives
        // orphan; a direct addSubview into the split host would be a
        // windowless→window transition that RenderWidgetHostViewCocoa does
        // not always cleanly resume — the new pane stays blank. Parking it
        // in the (already-in-window) hostView first lets the renderer's
        // window transition happen in a stable container, so the subsequent
        // split-host attach is a same-window move that skips the transition.
        for paneView in paneViews where paneView.window == nil && hostView.window != nil {
            paneView.removeFromSuperview()
            hostView.addSubview(paneView)
        }

        let host: SplitPaneHostView
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        if let existing = currentSplitHost, existing.superview === hostView {
            existing.update(panes: paneViews)
            existing.update(layout: group.layout, fractions: group.fractions, layoutMode: layoutMode)
            host = existing
        } else {
            // Mount the host BEFORE attaching panes: SplitPaneHostView.init no
            // longer reparents the Chromium native views, because doing so
            // while the host is windowless tears down the renderer compositor
            // and blanks both panes. Once the host is in hostView it has a
            // window, and update(primary:secondary:) can move both panes in
            // atomically without a viewWillMoveToWindow(nil) transition.
            //
            // Do NOT pre-clear hostView.subviews here. When the new tab in an
            // "Open as Split" flow gets focused before the split notification
            // arrives, switchToWebContentController has already mounted its
            // webContentView directly in hostView. Wiping subviews first would
            // briefly orphan that view (windowless) and the renderer would not
            // cleanly resume, blanking the new-tab pane. Mount the host on top
            // instead, then let update() atomically reparent both panes (a
            // same-window addSubview move skips viewWillMoveToWindow(nil)).
            let newHost = SplitPaneHostView(
                layout: group.layout,
                fractions: group.fractions,
                layoutMode: layoutMode
            )
            newHost.hasContentSurface = hasContentSurface
            newHost.translatesAutoresizingMaskIntoConstraints = false
            hostView.addSubview(newHost)
            newHost.snp.makeConstraints { $0.edges.equalToSuperview() }
            newHost.update(panes: paneViews)
            // Drop anything else still parked in hostView (e.g. a stale
            // native-NTP view from a prior render). The panes already
            // moved into newHost above, so they will not match here.
            for subview in hostView.subviews where subview !== newHost {
                subview.removeFromSuperview()
            }
            currentSplitHost = newHost
            host = newHost
        }

        host.hidesTopMoveHandle = usesWindowDragNotch
        host.squaresCorners = contentLayout.squaresCorners
        mountedSplitPartners = partners
        // The split a creation preview stood for is here; its host went
        // with the other leftovers above once the page had moved out of it.
        removeSplitCreationHost()

        // installSplitContent only runs on the focused VC's mount path, so
        // the host's "focused pane" is always the slot that matches ownTabId.
        host.focusedPane = ownSlot

        // After the panes are mounted, replay any DevTools that was already
        // open on either side. Covers split rebuild on controller switch and
        // DevTools-already-open-before-split cases.
        restorePerPaneDevToolsState(host: host, group: group)
        // Overlay a crash view on any pane whose tab's renderer has crashed.
        reconcileSplitCrashViews(host: host, group: group)
        reconcileSplitLoginRequiredViews(host: host, group: group)
        reconcileSplitMirroredBorders(host: host, group: group)

        let splitId = group.id
        host.onFractionsCommit = { [weak self] fractions in
            self?.browserState?.updateSplitFractions(splitId, fractions: fractions)
        }

        // No move handle while a pinned tab or a bookmark stands for the
        // split: its panes stay as saved.
        host.allowsPaneMove = browserState?.splitAllowsPaneRearrangement(group) ?? !group.isPinned
        let movablePaneTabIds = group.tabIds
        host.onPaneMove = { [weak self] from, to in
            guard from >= 0, from < movablePaneTabIds.count else { return }
            self?.browserState?.moveTabInSplit(tabId: movablePaneTabIds[from], toSlot: to)
        }
        let removePane: (Int) -> Void = { [weak self] slot in
            guard let self, let state = self.browserState,
                  slot >= 0, slot < movablePaneTabIds.count else { return }
            let tabId = movablePaneTabIds[slot]
            // The panes left behind stay on screen, so one of them takes
            // over from a focused pane that leaves.
            if state.focusingTab?.guid == tabId {
                let neighborId = movablePaneTabIds[slot + 1 < movablePaneTabIds.count ? slot + 1 : slot - 1]
                state.tabs.first { $0.guid == neighborId }?.makeSelfActive()
            }
            state.removeTabFromSplit(tabId: tabId)
        }
        host.onPaneRemove = removePane
        // A pane released outside the split flies to its row in the sidebar
        // before it is removed.
        host.paneExitTarget = { [weak self, weak host] slot in
            guard let state = self?.browserState, let host,
                  slot >= 0, slot < movablePaneTabIds.count,
                  let tab = state.tabs.first(where: { $0.guid == movablePaneTabIds[slot] }),
                  let split = state.sessionWindowController?.mainSplitViewController,
                  !split.isSidebarCollapsed,
                  let rowRect = split.sidebarPage.paneExitRect(for: tab) else {
                return nil
            }
            return host.convert(rowRect, from: nil)
        }
        host.onPreviewHoldEnded = { [weak self] in
            self?.onSplitDropHoldEnded?()
        }
        // Reaching the sidebar makes the pane a normal tab, and the drag
        // carries on as that tab's, so it can land anywhere in the list.
        host.onPaneDragOffPage = { [weak self] slot, event in
            guard let state = self?.browserState,
                  slot >= 0, slot < movablePaneTabIds.count,
                  state.splitGroup(forId: splitId).map(state.splitAllowsPaneRearrangement) == true,
                  let tab = state.tabs.first(where: { $0.guid == movablePaneTabIds[slot] }),
                  let split = state.sessionWindowController?.mainSplitViewController,
                  !split.isSidebarCollapsed,
                  split.sidebarPage.beginDraggingPaneAsTab(tab, event: event) else {
                return false
            }
            removePane(slot)
            return true
        }

        // Clicking any pane focuses that pane's tab — same as native
        // browsers. The host reports interactions by slot; we map back to
        // the tab ids using the group.
        let paneTabIds = group.tabIds
        host.onPaneInteraction = { [weak self] slot in
            guard let self, slot >= 0, slot < paneTabIds.count else { return }
            let targetTabId = paneTabIds[slot]
            guard let tab = self.browserState?.tabs.first(where: { $0.guid == targetTabId }),
                  !tab.isActive else { return }
            tab.makeSelfActive()
        }
    }

    /// "Split with New Tab" preview: this tab beside a blank pane, with no
    /// Chromium split behind it (`BrowserState.pendingSplitPreview`).
    private func installSplitPreview(ownNativeView: NSView) {
        guard let preview = browserState?.pendingSplitPreview else { return }
        let host: SplitPaneHostView
        if let existing = splitPreviewHost, existing.superview === hostView {
            host = existing
        } else {
            // Mounted before the panes move in, as in `installSplitContent`.
            host = SplitPaneHostView(layout: preview.layout, fractions: [0.5, 0.5],
                                     layoutMode: PhiPreferences.GeneralSettings.loadLayoutMode())
            host.hasContentSurface = hasContentSurface
            host.translatesAutoresizingMaskIntoConstraints = false
            hostView.addSubview(host)
            host.snp.makeConstraints { $0.edges.equalToSuperview() }
            splitPreviewHost = host
        }
        host.hidesTopMoveHandle = usesWindowDragNotch
        host.squaresCorners = contentLayout.squaresCorners
        host.update(layout: preview.layout, fractions: [0.5, 0.5],
                    layoutMode: PhiPreferences.GeneralSettings.loadLayoutMode())
        let newTabIsPrimary = preview.newTabSlot == .left
        host.update(panes: newTabIsPrimary ? [splitPreviewPane, ownNativeView] : [ownNativeView, splitPreviewPane])
        host.focusedPane = newTabIsPrimary ? 0 : 1
    }

    /// Opens the space where the pane chosen in the omnibox joins this split
    /// (`PendingSplitPreview.joining`), and holds it once submitted until
    /// the pane arrives.
    private func updateSplitJoinPreview() {
        guard let host = currentSplitHost, isSplitContentMounted else { return }
        if let preview = browserState?.pendingSplitPreview, let join = preview.joining,
           preview.partnerTabId == associatedTab?.guid,
           join.splitId == activeSplitForCurrentTab()?.id {
            showsSplitJoinPreview = true
            if preview.isCommitted {
                host.holdInsertionPreview(slot: join.slot)
            } else {
                host.setInsertionPreview(slot: join.slot)
            }
        } else if showsSplitJoinPreview {
            showsSplitJoinPreview = false
            host.setInsertionPreview(slot: nil)
        }
    }

    private var showsSplitJoinPreview = false

    private func removeSplitPreview(keeping contentView: NSView) {
        guard let host = splitPreviewHost else { return }
        if contentView.isDescendant(of: host) {
            // A same-window move keeps the page's renderer attached; see
            // `SplitPaneHostView.init`.
            hostView.addSubview(contentView)
            contentView.translatesAutoresizingMaskIntoConstraints = true
            contentView.autoresizingMask = []
            contentView.frame = hostView.contentFrame
        }
        host.removeFromSuperview()
        splitPreviewHost = nil
    }

    /// See `SplitPaneHostView.setInsertionPreview(slot:animated:)`.
    func setSplitInsertionPreview(slot: Int?, animated: Bool = true) {
        currentSplitHost?.setInsertionPreview(slot: slot, animated: animated)
    }

    /// See `SplitPaneHostView.holdInsertionPreview(slot:)`.
    func holdSplitInsertionPreview(slot: Int) {
        currentSplitHost?.holdInsertionPreview(slot: slot)
    }

    // MARK: - Split creation preview

    /// Fires when the preview held for a split drop on this page ends: the
    /// dropped page arrived, or never did and the hold timed out. The drop
    /// hint card stays on screen until then.
    var onSplitDropHoldEnded: (() -> Void)?

    /// Whether this page can move aside for the pane a dragged tab would
    /// pair it with. Only a plain web page mounted on its own does: docked
    /// DevTools, a native page or a crash page keeps the whole area.
    var canPreviewSplitCreation: Bool {
        guard isViewLoaded, hostView.window != nil, contentMode == .webContent,
              let tab = associatedTab, let contentView = tab.webContentView,
              !tab.devToolsAttached, !tab.isInContentFullscreen,
              crashedPageController == nil,
              browserState?.pendingSplitPreview == nil,
              activeSplitForCurrentTab() == nil else { return false }
        return contentView.superview === hostView || isShowingSplitCreationPreview(of: contentView)
    }

    /// Previews the pair a dragged tab would form with this page: the page
    /// slides into the half it would keep, as panes make way for one that
    /// joins a split. `newPaneIsPrimary` puts the new pane on the left or
    /// top. A nil `layout` slides the page back. No-op while a drop is held.
    func setSplitCreationPreview(layout: SplitLayout?, newPaneIsPrimary: Bool = false, animated: Bool = true) {
        guard splitCreationHost?.isHoldingPreview != true else { return }
        guard let layout else {
            endSplitCreationPreview(animated: animated)
            return
        }
        guard canPreviewSplitCreation, let contentView = associatedTab?.webContentView else { return }
        let host = splitCreationHost ?? mountSplitCreationHost(for: contentView)
        let rects = SplitPaneHostView.creationPreviewRects(
            in: host.bounds,
            layoutMode: PhiPreferences.GeneralSettings.loadLayoutMode(),
            layout: layout,
            newPaneIsPrimary: newPaneIsPrimary)
        host.setCreationPreview(page: rects.page, animated: animated)
    }

    /// Keeps the page aside until the split a drop asked for arrives.
    func holdSplitCreationPreview() {
        splitCreationHost?.holdCreationPreview()
    }

    /// Puts the page back at once, whatever the preview was doing. For a
    /// controller about to leave the screen.
    func cancelSplitCreationPreview() {
        removeSplitCreationHost()
    }

    private func isShowingSplitCreationPreview(of contentView: NSView) -> Bool {
        guard let host = splitCreationHost, host.superview === hostView else { return false }
        return contentView.isDescendant(of: host)
    }

    /// Mounts the host that carries the page while it makes way. The page
    /// moves into it within the window and at its current size, so nothing
    /// changes on screen until the preview moves it.
    private func mountSplitCreationHost(for contentView: NSView) -> SplitPaneHostView {
        let host = SplitPaneHostView(layout: .vertical, fractions: [0.5, 0.5],
                                     layoutMode: PhiPreferences.GeneralSettings.loadLayoutMode())
        host.hasContentSurface = hasContentSurface
        host.squaresCorners = contentLayout.squaresCorners
        host.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(host)
        host.snp.makeConstraints { $0.edges.equalToSuperview() }
        host.frame = hostView.bounds
        host.beginCreationPreview(page: contentView)
        host.onPreviewHoldEnded = { [weak self, weak host] in
            guard let self else { return }
            // The split never arrived (or the host left the window): the
            // page goes back.
            if let host, host === self.splitCreationHost {
                self.endSplitCreationPreview(animated: host.window != nil)
            }
            self.onSplitDropHoldEnded?()
        }
        splitCreationHost = host
        return host
    }

    private func endSplitCreationPreview(animated: Bool) {
        guard let host = splitCreationHost else { return }
        guard animated, host.window != nil else {
            removeSplitCreationHost()
            return
        }
        host.setCreationPreview(page: nil, animated: true) { [weak self, weak host] in
            guard let self, let host, host === self.splitCreationHost else { return }
            self.removeSplitCreationHost()
        }
    }

    /// Takes the creation preview's host down, moving the page back into
    /// `hostView` first if it is still inside (a same-window move, as in
    /// `removeSplitPreview(keeping:)`).
    private func removeSplitCreationHost() {
        guard let host = splitCreationHost else { return }
        splitCreationHost = nil
        if let contentView = associatedTab?.webContentView, contentView.isDescendant(of: host) {
            hostView.addSubview(contentView)
            contentView.translatesAutoresizingMaskIntoConstraints = true
            contentView.autoresizingMask = []
            contentView.frame = hostView.contentFrame
        }
        host.removeFromSuperview()
    }

    private weak var splitCreationHost: SplitPaneHostView?
    private weak var splitPreviewHost: SplitPaneHostView?
    private lazy var splitPreviewPane = NSView()

    private weak var currentSplitHost: SplitPaneHostView? {
        didSet {
            if currentSplitHost == nil {
                mountedSplitPartners = []
            }
        }
    }
    /// The other panes' tabs mounted in `currentSplitHost`, in slot order.
    /// Weak so a closed tab does not outlive its controller here.
    private var mountedSplitPartners: [Tab] {
        get { mountedSplitPartnerBoxes.compactMap { $0.tab } }
        set { mountedSplitPartnerBoxes = newValue.map { WeakTab($0) } }
    }
    private var mountedSplitPartnerBoxes: [WeakTab] = []
    private struct WeakTab {
        weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }
    }

    private var isSplitContentMounted: Bool {
        guard let currentSplitHost else { return false }
        return currentSplitHost.superview === hostView
    }

    private func shouldPresentLoginRequired(for tab: Tab) -> Bool {
        guard tab.crashState == nil else { return false }
        let surface: LoginRequiredSurface
        if tab.isNTP {
            surface = .newTabPage
        } else if LoginRequiredPresentationPolicy.isBrowserMemoryURL(tab.url) {
            surface = .browserMemory
        } else {
            return false
        }
        return LoginRequiredPresentationPolicy.shouldPresent(
            for: surface,
            isGuest: ApplicationState.shared.isGuest,
            isPhiAIEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue()
        )
    }

    private func updateLoginRequiredPresentation(for tab: Tab?) {
        guard isViewLoaded,
              view.window != nil,
              browserState?.groupOverviewState == nil,
              let tab else {
            removeLoginRequiredPresentations()
            return
        }

        if let group = activeSplitForCurrentTab(),
           let host = currentSplitHost {
            loginRequiredOverlayView.removeFromSuperview()
            reconcileSplitLoginRequiredViews(host: host, group: group)
            return
        }

        currentSplitHost?.detachAllLoginRequiredViews()
        splitLoginRequiredViews.values.forEach { $0.removeFromSuperview() }
        splitLoginRequiredViews.removeAll()

        guard shouldPresentLoginRequired(for: tab) else {
            loginRequiredOverlayView.removeFromSuperview()
            return
        }

        guard loginRequiredOverlayView.superview !== hostView else { return }
        loginRequiredOverlayView.translatesAutoresizingMaskIntoConstraints = true
        loginRequiredOverlayView.autoresizingMask = [.width, .height]
        loginRequiredOverlayView.frame = hostView.bounds
        hostView.addSubview(loginRequiredOverlayView, positioned: .above, relativeTo: nil)
    }

    private func reconcileSplitLoginRequiredViews(
        host: SplitPaneHostView,
        group: SplitGroup
    ) {
        let liveTabIds = Set(group.tabIds)
        for tabId in Array(splitLoginRequiredViews.keys) where !liveTabIds.contains(tabId) {
            splitLoginRequiredViews[tabId]?.removeFromSuperview()
            splitLoginRequiredViews[tabId] = nil
        }

        for (slot, tabId) in group.tabIds.enumerated() {
            guard let tab = browserState?.tabs.first(where: { $0.guid == tabId }),
                  shouldPresentLoginRequired(for: tab) else {
                host.detachLoginRequiredView(slot: slot)
                splitLoginRequiredViews[tabId]?.removeFromSuperview()
                splitLoginRequiredViews[tabId] = nil
                continue
            }

            let overlay = splitLoginRequiredViews[tabId] ?? LoginRequiredOverlayView()
            splitLoginRequiredViews[tabId] = overlay
            host.attachLoginRequiredView(slot: slot, loginRequiredView: overlay)
        }
    }

    private func removeLoginRequiredPresentations() {
        loginRequiredOverlayView.removeFromSuperview()
        currentSplitHost?.detachAllLoginRequiredViews()
        splitLoginRequiredViews.values.forEach { $0.removeFromSuperview() }
        splitLoginRequiredViews.removeAll()
    }

    private func addWebContentView(_ contentView: NSView, tabId: Int) {
        guard !AthenaTabCarrier.contains(contentView) else { return }
        // A page waiting, where a drop left it, for a split whose other pane
        // is not ready yet stays there; the split's arrival or the hold's
        // timeout moves it. Any other creation preview ends here, its page
        // moving back into hostView before the sweep below.
        if isShowingSplitCreationPreview(of: contentView),
           splitCreationHost?.isHoldingPreview == true {
            return
        }
        removeSplitCreationHost()
        // A page already in hostView stays: taken out to be added back, it
        // would leave the window (see `showWebContent`).
        for subview in hostView.subviews where subview !== contentView {
            subview.removeFromSuperview()
        }
        currentSplitHost = nil
        // A page kept in hostView may still carry the fill constraints
        // `detachDevTools` puts on it; it sheds them for the manual frame
        // below, or the two fight.
        contentView.snp.removeConstraints()
        contentView.translatesAutoresizingMaskIntoConstraints = true
        contentView.autoresizingMask = []
        contentView.frame = hostView.contentFrame
        if contentView.superview !== hostView {
            hostView.addSubview(contentView)
        }

        if let tab = associatedTab, tab.devToolsAttached {
            // Tab has DevTools: restore DevTools view hierarchy and manual frame layout.
            restoreDevToolsState()
        } else {
            // Safety net: clear any stuck-paused state left behind by a prior
            // DevTools session that never got a clean detach (renderer crash,
            // tab cleanup racing the Chromium detach callback, etc.). Without
            // this, hostView.layout()'s frame-sync stays disabled and plain
            // web content no longer auto-resizes with the window.
            if hostView.isFrameSyncPaused {
                AppLogInfo("[DevTools] clearing stale isFrameSyncPaused on plain webContent install (tabId=\(tabId))")
                hostView.isFrameSyncPaused = false
            }
        }
    }

    private func updateGroupOverviewState(_ state: GroupOverviewState?) {
        guard let browserState else { return }
        guard let state else {
            let wasShowingGroupOverview = groupOverviewController != nil
            hideGroupOverviewIfNeeded()
            guard wasShowingGroupOverview, isViewLoaded, view.superview != nil else { return }
            updateContentForTab(associatedTab)
            return
        }
        guard isViewLoaded, view.superview != nil else { return }
        collapseAIChatIfNeeded()
        showGroupOverview(token: state.groupToken, browserState: browserState)
    }

    private func showGroupOverview(token: String, browserState: BrowserState) {
        if case .groupOverview(let currentToken) = contentMode,
           currentToken == token {
            return
        }

        hostView.subviews.forEach { $0.removeFromSuperview() }
        groupOverviewController?.view.removeFromSuperview()
        currentSplitHost = nil
        groupOverviewController?.removeFromParent()

        let controller = GroupOverviewViewController(browserState: browserState,
                                                     groupToken: token)
        addChild(controller)
        hostView.addSubview(controller.view)
        controller.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        groupOverviewController = controller
        contentMode = .groupOverview(token: token)
    }

    private func hideGroupOverviewIfNeeded() {
        guard groupOverviewController != nil else { return }
        groupOverviewController?.view.removeFromSuperview()
        groupOverviewController?.removeFromParent()
        groupOverviewController = nil
        if case .groupOverview = contentMode {
            contentMode = nil
        }
    }

    // MARK: - Content Fullscreen (HTML5 requestFullscreen)

    deinit {
        // If this controller is being torn down while still in content
        // fullscreen, hostView sits in the overlay under window.contentView
        // — NOT inside self.view's subtree — so normal view-hierarchy
        // teardown leaves it orphaned on top of the window, with the content
        // surface's view in it. This happens specifically on close:
        // Chromium's async DidToggleFullscreenModeForTab(false) can arrive
        // after TabsProxy::OnTabWillBeRemoved has already erased the
        // observer, so the terminal exit event never reaches Mac. Give the
        // surface back and detach here as the last-resort guarantee.
        if savedHostViewSuperview != nil {
            contentSurfaceLender?.reclaimContentSurface()
            contentFullscreenOverlay?.removeFromSuperview()
        }
        nativePageExitTimeout?.cancel()
        if let nativePageExitObserver { NotificationCenter.default.removeObserver(nativePageExitObserver) }
    }

    /// Hosted mode: the session is leaving the shell's screen (a Space
    /// switch, a close). A fullscreen page sits under the shell's content
    /// view, outside the session's own tree, so hiding that tree would
    /// leave the page over the Space taking its place. Put it back under
    /// its tree now; Chromium leaves tab fullscreen with the Space
    /// (`UnpresentHostedBrowser`), and the flag follows.
    func collapseContentFullscreenForConcealment() {
        guard savedHostViewSuperview != nil else { return }
        applyContentFullscreenState(false)
    }

    var hostViewForTesting: NSView { hostView }
    var crashedPageControllerForTesting: RendererCrashViewController? { crashedPageController }

    /// Rebind the content-fullscreen observer to the given tab. Called from
    /// `updateAssociatedTab`. If the controller is still in fullscreen from a
    /// previous tab (shouldn't happen under normal flow, but guard anyway),
    /// restore hostView first so re-binding starts from a clean state.
    private func rebindContentFullscreenObserver(for tab: Tab?) {
        contentFullscreenCancellable = nil
        // Force-exit any lingering fullscreen state before switching tabs.
        // Under normal flow Chromium fires ExitFullscreen on tab deactivate,
        // which already flips isInContentFullscreen to false upstream, but the
        // visible guarantee must be that hostView is back in its original
        // superview before we attach to a different tab's state.
        applyContentFullscreenState(false)

        guard let tab else { return }
        contentFullscreenCancellable = tab.$isInContentFullscreen
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isFullscreen in
                self?.applyContentFullscreenState(isFullscreen)
            }
    }

    /// Enter or exit HTML5 content fullscreen by re-parenting `hostView` into
    /// an overlay over `window.contentView`. This covers every other Phi
    /// chrome element (tab strip, sidebar, header, AI chat, traffic lights)
    /// in one move, and needs no per-element visibility toggling. The page
    /// container's content surface view goes into the overlay first, under
    /// `hostView`, so the lifted web views keep drawing through the surface
    /// (chromium ADR 0014: a web view draws through the hosting container
    /// nearest in its ancestry). Lifted alone they left the surface, built a
    /// compositor of their own and showed nothing until its first frame,
    /// while the AppKit fullscreen transition held the main thread.
    ///
    /// The floating sidebar stays in front of the overlay, so it can still
    /// open over the page.
    private func applyContentFullscreenState(_ isFullscreen: Bool) {
        if isFullscreen {
            guard savedHostViewSuperview == nil else { return }
            // Hosted mode: a background Space's tree is resident in the shell,
            // so the lift would cover the Space on screen. The slot releases
            // that fullscreen (`sessionRequestedShellFullscreen`).
            guard ownsWindowFocus else { return }
            guard let window = hostView.window,
                  let contentView = window.contentView else {
                // The controller's view is not currently in a window (cached
                // controller for an inactive tab). Ignore — viewDidAppear
                // catches up once the view reaches a window.
                return
            }
            // In a split, hostView holds the SplitPaneHostView (both panes +
            // divider), not this tab's view alone — lifting it as-is would
            // fullscreen the whole split and leave the video pane-sized.
            // Re-run the mount path first: isInContentFullscreen is already
            // true here, so activeSplitForCurrentTab() returns nil and
            // showWebContent falls back to mounting just this tab's view
            // (the same teardown the split-dissolve flow uses). The partner
            // view drops to the normal hidden-tab state; the exit branch
            // below rebuilds the split.
            if isSplitContentMounted, let tab = associatedTab {
                updateContentForTab(tab)
            }
            savedHostViewSuperview = hostView.superview
            // Deactivate progress bar constraints before removing hostView —
            // they reference hostView and would otherwise be torn down by
            // AutoLayout with an `unsatisfiable` log.
            webContentProgressBar.snp.removeConstraints()
            let overlay = NSView()
            overlay.wantsLayer = true
            contentView.addSubview(overlay, positioned: .above, relativeTo: nil)
            overlay.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
            contentFullscreenOverlay = overlay
            // The surface before the host view, so its web views join a tree
            // the surface is already under. With no page container (a Kiosk
            // window) or no surface (the feature off) the page draws itself
            // up here, as before.
            contentSurfaceLender = parent as? WebContentContainerViewController
            contentSurfaceLender?.lendContentSurface(to: overlay)
            // Moved within the window, not removed first: a web view that
            // leaves the window loses AppKit's mark that the pointer is over
            // it, which only the pointer crossing its edge sets again. In a
            // window already fullscreen the page fills the screen, so that
            // never happens and AppKit drops every mouse move to the page.
            overlay.addSubview(hostView, positioned: .above, relativeTo: nil)
            hostView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
            // The floating sidebar is the overlay's sibling and draws over
            // the page; it has to take the clicks it draws over.
            contentSurfaceLender?.floatingSidebarHost.bringToFront(over: overlay)
            // The page may have entered fullscreen without the keyboard.
            // Without this, keyboard events (including ESC to exit
            // fullscreen) never reach Chromium and the "Press Esc to exit
            // full screen" toast is inert until the user clicks into the
            // video area.
            restoreWebContentFirstResponder()
        } else {
            guard let original = savedHostViewSuperview else { return }
            // The surface first again, so the host view's web views rejoin
            // the container with the surface already back above the
            // page-area backdrop.
            contentSurfaceLender?.reclaimContentSurface()
            contentSurfaceLender = nil
            // Within the window, as on entry.
            original.addSubview(hostView, positioned: .below, relativeTo: screenShareMirroredBorderOverlay)
            hostView.snp.remakeConstraints { make in
                make.leading.trailing.bottom.equalToSuperview()
                make.top.equalTo(bookmarkBarSlotView.snp.bottom)
            }
            if webContentProgressBar.superview === original {
                original.addSubview(webContentProgressBar,
                                    positioned: .above,
                                    relativeTo: hostView)
                webContentProgressBar.snp.remakeConstraints { make in
                    make.leading.trailing.equalTo(hostView)
                    make.top.equalTo(hostView)
                    make.height.equalTo(2)
                }
            }
            contentFullscreenOverlay?.removeFromSuperview()
            contentFullscreenOverlay = nil
            savedHostViewSuperview = nil
            // Re-clear AppKit's kCAFilterPlusL after moving hostView back into
            // the ColoredVisualEffectView hierarchy (matches DevTools paths).
            hostView.scheduleVibrancyClear()
            // Rebuild the split the entry path collapsed, now that hostView
            // is back in the normal hierarchy and isInContentFullscreen is
            // false again — installSplitContent revives the partner view the
            // entry teardown evicted. Runs before first-responder restore so
            // focus lands after all reparenting has settled.
            if let tab = associatedTab,
               browserState?.splitGroup(forTabId: tab.guid) != nil {
                updateContentForTab(tab)
            }
            // As on entry, give the keyboard to the page.
            restoreWebContentFirstResponder()
        }
        refreshScreenShareMirroredBorderPresentation()
    }

    private func restoreWebContentFirstResponder() {
        guard ownsWindowFocus else { return }
        guard let tab = associatedTab,
              let webView = tab.webContentView,
              let window = hostView.window else { return }
        // A page clicked into fullscreen, or leaving it with Esc, already
        // has the keyboard.
        if pageViewHoldsKeyboard(in: webView, window: window) { return }
        window.makeFirstResponder(webView)
        // makeFirstResponder puts Cocoa's responder chain at webView, but
        // Chromium's internal focus tracker also needs an explicit nudge to
        // route keyboard events to the renderer — without it, ESC on the
        // "Press Esc to exit full screen" toast doesn't reach the fullscreen
        // handler until the user clicks inside the video area. Use
        // restoreFocus() (not focus()) so the page's previously focused
        // element survives the fullscreen move: on macOS,
        // WebContentsViewMac::Focus() clears the stored focus target.
        guard let wrapper = tab.webContentWrapper,
              wrapper.responds(to: #selector(WebContentWrapper.restoreFocus)) else {
            return
        }
        wrapper.restoreFocus()
    }

    /// Whether the page already has the keyboard: a view inside `webView`
    /// (Chromium's widget view), not `webView` itself, is first responder of
    /// a key window. Making `webView` first responder then would take the
    /// keyboard from the page and give it back through Chromium, and the page
    /// would get a blur and a focus in the same task.
    private func pageViewHoldsKeyboard(in webView: NSView, window: NSWindow) -> Bool {
        guard window.isKeyWindow,
              let responder = window.firstResponder as? NSView,
              responder !== webView else { return false }
        return responder.isDescendant(of: webView)
    }

    // MARK: - DevTools Embedding

    /// Attach a docked DevTools view to this tab's hostView.
    /// DevTools goes full-size below webContentView; webContentView stays full-size
    /// initially (covering DevTools) until the first bounds callback shrinks it.
    ///
    /// When this tab is currently a pane of a split mounted in this
    /// controller's `currentSplitHost`, the DevTools view is scoped to that
    /// pane's container instead of `hostView` — otherwise it would cover the
    /// whole split, hiding the other pane.
    func attachDevTools(view devToolsView: NSView) {
        guard let tab = associatedTab else { return }
        if let host = currentSplitHost,
           let pane = splitPane(forTabId: tab.guid) {
            attachDevToolsToPane(tabId: tab.guid,
                                 pane: pane,
                                 devToolsView: devToolsView,
                                 host: host,
                                 tab: tab)
            return
        }
        guard let webContentView = tab.webContentView else { return }

        // Idempotent: same view already attached in hostView — no-op.
        // Right-click "Inspect" on an already-open DevTools re-enters Show()'s
        // docked path and sends another OnDevToolsDidAttach; skip it.
        if tab.devToolsAttached, tab.devToolsView === devToolsView,
           devToolsView.superview === hostView {
            return
        }

        // Defensive: if webContentView is not in hostView (e.g. native NTP overlay),
        // transition to web content mode first so relativeTo: is valid.
        if webContentView.superview !== hostView {
            hostView.subviews.forEach { $0.removeFromSuperview() }
            currentSplitHost = nil
            hostView.addSubview(webContentView)
            contentMode = .webContent
        }

        // Force layer-backing before addSubview so the layer exists when Cocoa
        // establishes the view's position in a layer-hosting hierarchy.
        devToolsView.wantsLayer = true

        // Pause hostView.layout()'s frame-sync: it forces any
        // translatesAutoresizingMaskIntoConstraints=true subview to hostView.bounds.
        // With DevTools attached we need webContentView at the partial bounds
        // DevTools JS computes — otherwise the next layout pass overrides our
        // explicit frame and webContentView covers the whole hostView (hiding
        // DevTools and routing all events to the webpage).
        hostView.isFrameSyncPaused = true

        // Defensive: a stale devToolsView from a prior attach may still be in
        // hostView if Chromium re-sends attach with a different NSView instance
        // without a detach in between (e.g. renderer restart). Remove it so we
        // don't leak orphaned subviews.
        if tab.devToolsAttached, let staleView = tab.devToolsView, staleView !== devToolsView {
            AppLogWarn("[DevTools] attach received with new view while previous view still attached; removing stale view")
            staleView.removeFromSuperview()
        }

        // Insert DevTools below webContentView (Z-order: DevTools behind content)
        hostView.addSubview(devToolsView, positioned: .below, relativeTo: webContentView)
        devToolsView.frame = hostView.bounds
        devToolsView.autoresizingMask = [.width, .height]

        // Switch webContentView from auto-layout to manual frame management.
        // Clear autoresizingMask so the mask-to-constraints translation doesn't
        // generate fill-superview constraints that fight our explicit frame.
        webContentView.snp.removeConstraints()
        webContentView.autoresizingMask = []
        webContentView.translatesAutoresizingMaskIntoConstraints = true
        webContentView.frame = hostView.bounds

        // Update tab state (overwrite any stale values)
        tab.devToolsAttached = true
        tab.devToolsView = devToolsView
        tab.inspectedPageBounds = nil
        tab.hideInspectedContents = false

        hostView.scheduleVibrancyClear()
    }

    /// Detach DevTools from this tab's hostView and restore webContentView to full size.
    func detachDevTools() {
        guard let tab = associatedTab else { return }
        if let host = currentSplitHost,
           let pane = splitPane(forTabId: tab.guid) {
            detachDevToolsFromPane(tabId: tab.guid, pane: pane, host: host, tab: tab)
            return
        }

        // Remove DevTools view
        tab.devToolsView?.removeFromSuperview()

        // Restore webContentView to auto-layout (full-size)
        if let webContentView = tab.webContentView, webContentView.superview === hostView {
            webContentView.translatesAutoresizingMaskIntoConstraints = false
            webContentView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
            webContentView.isHidden = false
        }

        // Clear tab state
        tab.devToolsAttached = false
        tab.devToolsView = nil
        tab.inspectedPageBounds = nil
        tab.hideInspectedContents = false

        // Resume frame-sync last, after webContentView is back on SnapKit fill
        // constraints. Symmetric with attachDevTools (which pauses before any
        // mutation) so no layout pass can fire against a half-restored view.
        hostView.isFrameSyncPaused = false

        hostView.scheduleVibrancyClear()
    }

    /// Update the inspected page bounds (called continuously as DevTools JS resizes).
    /// Bounds are in web coordinate system (origin top-left, relative to hostView
    /// for single-content mode, or relative to the pane container for split mode).
    func updateInspectedPageBounds(_ bounds: CGRect, hide: Bool) {
        guard let tab = associatedTab else { return }
        if let host = currentSplitHost,
           let pane = splitPane(forTabId: tab.guid) {
            updateInspectedPageBoundsForPane(tabId: tab.guid,
                                             pane: pane,
                                             bounds: bounds,
                                             hide: hide,
                                             host: host,
                                             tab: tab)
            return
        }
        guard let webContentView = tab.webContentView,
              webContentView.superview === hostView else { return }

        // Cache for tab switch restore
        tab.inspectedPageBounds = bounds
        tab.hideInspectedContents = hide

        if hide {
            webContentView.isHidden = true
            return
        }

        webContentView.isHidden = false

        // Convert from web coordinates (origin top-left) to NSView (origin bottom-left).
        let hostHeight = hostView.bounds.height
        let flippedY = hostHeight - bounds.origin.y - bounds.size.height
        let nsRect = NSRect(x: bounds.origin.x, y: flippedY,
                            width: bounds.size.width, height: bounds.size.height)
        webContentView.frame = nsRect
    }

    // MARK: - DevTools (split-pane scoped)

    /// The rounded card of `tabId`'s pane when that tab is in the split this
    /// controller has mounted; nil otherwise.
    func splitPaneCardView(forTabId tabId: Int) -> NSView? {
        guard let host = currentSplitHost, let slot = splitPane(forTabId: tabId) else { return nil }
        return host.paneCardView(slot: slot)
    }

    /// Returns the slot the given tab currently occupies in this controller's
    /// split host, or `nil` when the tab isn't part of a split mounted in
    /// this controller. Routing helper for the DevTools
    /// attach/detach/bounds-update paths.
    func splitPane(forTabId tabId: Int) -> Int? {
        guard currentSplitHost != nil,
              let group = browserState?.splitGroup(forTabId: tabId) else { return nil }
        return group.slot(of: tabId)
    }

    /// Attach DevTools to a specific pane of the current split host. Lets the
    /// container reroute DevTools events for the partner pane (which lives in
    /// a different tab's controller) into this controller's mounted split.
    func attachDevToolsToPane(tabId: Int,
                              pane: Int,
                              devToolsView: NSView) {
        guard let host = currentSplitHost,
              let tab = browserState?.tabs.first(where: { $0.guid == tabId }) else { return }
        attachDevToolsToPane(tabId: tabId,
                             pane: pane,
                             devToolsView: devToolsView,
                             host: host,
                             tab: tab)
    }

    func detachDevToolsFromPane(tabId: Int, pane: Int) {
        guard let host = currentSplitHost,
              let tab = browserState?.tabs.first(where: { $0.guid == tabId }) else { return }
        detachDevToolsFromPane(tabId: tabId, pane: pane, host: host, tab: tab)
    }

    func updateInspectedPageBoundsForPane(tabId: Int,
                                          pane: Int,
                                          bounds: CGRect,
                                          hide: Bool) {
        guard let host = currentSplitHost,
              let tab = browserState?.tabs.first(where: { $0.guid == tabId }) else { return }
        updateInspectedPageBoundsForPane(tabId: tabId,
                                         pane: pane,
                                         bounds: bounds,
                                         hide: hide,
                                         host: host,
                                         tab: tab)
    }

    private func attachDevToolsToPane(tabId: Int,
                                      pane: Int,
                                      devToolsView: NSView,
                                      host: SplitPaneHostView,
                                      tab: Tab) {
        if tab.devToolsAttached, tab.devToolsView === devToolsView,
           devToolsView.superview != nil {
            return
        }
        if tab.devToolsAttached, let stale = tab.devToolsView, stale !== devToolsView {
            stale.removeFromSuperview()
        }
        host.attachDevTools(slot: pane, devToolsView: devToolsView)
        tab.devToolsAttached = true
        tab.devToolsView = devToolsView
        tab.inspectedPageBounds = nil
        tab.hideInspectedContents = false
    }

    private func detachDevToolsFromPane(tabId: Int,
                                        pane: Int,
                                        host: SplitPaneHostView,
                                        tab: Tab) {
        host.detachDevTools(slot: pane)
        tab.devToolsAttached = false
        tab.devToolsView = nil
        tab.inspectedPageBounds = nil
        tab.hideInspectedContents = false
    }

    private func updateInspectedPageBoundsForPane(tabId: Int,
                                                  pane: Int,
                                                  bounds: CGRect,
                                                  hide: Bool,
                                                  host: SplitPaneHostView,
                                                  tab: Tab) {
        tab.inspectedPageBounds = bounds
        tab.hideInspectedContents = hide
        host.updateInspectedPageBounds(slot: pane, bounds: bounds, hide: hide)
    }

    /// After a split host is created / reused / re-attached, re-mount any
    /// pre-existing per-tab DevTools view into the matching pane container.
    /// Handles three cases at once: (a) the user opens DevTools on a tab that
    /// is already in a split, (b) the user joins a tab with attached DevTools
    /// into a new split (DevTools needs to migrate from hostView), and
    /// (c) the controller-switch path where the split host is rebuilt from
    /// scratch (DevTools needs to migrate from the previous host).
    private func restorePerPaneDevToolsState(host: SplitPaneHostView, group: SplitGroup) {
        guard let state = browserState else { return }
        for (slot, tabId) in group.tabIds.enumerated() {
            guard let tab = state.tabs.first(where: { $0.guid == tabId }),
                  tab.devToolsAttached,
                  let devToolsView = tab.devToolsView else { continue }
            host.attachDevTools(slot: slot, devToolsView: devToolsView)
            if let cachedBounds = tab.inspectedPageBounds {
                host.updateInspectedPageBounds(slot: slot,
                                               bounds: cachedBounds,
                                               hide: tab.hideInspectedContents)
            }
        }
        // The hostView-level `isFrameSyncPaused` only matters for content
        // directly in hostView. In split mode that's only the splitHost
        // (snp-constrained, so the flag doesn't affect it). Resume here so a
        // future single-content transition starts from a clean state.
        if hostView.isFrameSyncPaused {
            hostView.isFrameSyncPaused = false
        }
    }

    /// Restore DevTools state when switching back to a tab that has DevTools attached.
    /// Called by WebContentContainerViewController during tab switch.
    func restoreDevToolsState() {
        guard let tab = associatedTab, tab.devToolsAttached,
              let devToolsView = tab.devToolsView else { return }

        // Pause frame-sync (see attachDevTools) so webContentView's partial
        // frame isn't overridden by hostView.layout() on the next pass.
        hostView.isFrameSyncPaused = true

        // Re-add DevTools view if not already in hostView
        if devToolsView.superview !== hostView {
            let webContentView = tab.webContentView
            devToolsView.wantsLayer = true
            hostView.addSubview(devToolsView, positioned: .below, relativeTo: webContentView)
            devToolsView.frame = hostView.bounds
            devToolsView.autoresizingMask = [.width, .height]
        }

        // Restore webContentView to manual frame mode
        if let webContentView = tab.webContentView, webContentView.superview === hostView {
            webContentView.snp.removeConstraints()
            webContentView.autoresizingMask = []  // see attachDevTools for why
            webContentView.translatesAutoresizingMaskIntoConstraints = true

            // Restore cached bounds, or full-size if no cached bounds yet
            if let cachedBounds = tab.inspectedPageBounds {
                updateInspectedPageBounds(cachedBounds, hide: tab.hideInspectedContents)
            } else {
                webContentView.frame = hostView.bounds
            }
        }

        hostView.scheduleVibrancyClear()
    }

    // MARK: - Bookmark Bar Hosting

    /// Update headerView visibility based on configuration
    /// Note: topBarView is now managed by WebContentContainerViewController
    private func updateHeaderVisibility() {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        let navigationAtTop = layoutMode.showsNavigationAtTop
        let traditionalLayout = layoutMode.isTraditional
        let bookmarkCount = attachedBookmarkBar?.bookmarkCount ?? 0

        currentSplitHost?.update(layoutMode: layoutMode)
        
        // Update container styling before toggling visibility.
        let isAIChatExpanded = aiChatSplitViewItem?.isCollapsed == false
        updateLeftContainerStyle(isAIChatExpanded: isAIChatExpanded)

        if traditionalLayout {
            // Traditional layout shows the header and optional bookmark bar.
            // topBar is now managed by WebContentContainerViewController
            headerView.isHidden = false
            headerHeightConstraint?.update(offset: WebContentConstant.headerHeight)
        } else if navigationAtTop {
            // Navigation-at-top mode shows only the header.
            headerView.isHidden = false
            headerHeightConstraint?.update(offset: WebContentConstant.headerHeight)
        } else {
            // Default sidebar layout hides the top header.
            headerView.isHidden = true
            headerHeightConstraint?.update(offset: 0)
        }

        updateBookmarkBarVisibility(bookmarkCount: bookmarkCount)

        let isDefaultLayout = !navigationAtTop && !traditionalLayout
        updateWebContentProgressBarVisibility(isDefaultLayout: isDefaultLayout)
        updateSplitViewLeadingInset()
    }

    /// Attach a bookmark bar into the stable bookmark slot.
    func attachBookmarkBar(_ bookmarkBar: BookmarkBar) {
        if attachedBookmarkBar === bookmarkBar {
            installAttachedBookmarkBarIfNeeded()
            updateHeaderVisibility()
            return
        }

        detachBookmarkBarIfAttached()
        attachedBookmarkBar = bookmarkBar
        // The bar belongs to the page area, so Chat visibility does not suppress its color.
        // The shared bar moves here on a tab switch, so it takes this header's color instantly.
        bookmarkBar.setPageColorPresentation(headerView.pageColorPresentation, animated: false)
        bookmarkBarPageColorCancellable = headerView.pageColorPresentationPublisher
            .dropFirst()
            .sink { [weak bookmarkBar] presentation in
                bookmarkBar?.setPageColorPresentation(presentation, animated: presentation.animatesChange)
            }

        installAttachedBookmarkBarIfNeeded()
        updateHeaderVisibility()
    }

    /// Detach the currently attached bookmark bar, if any.
    /// The shared bar's active state is driven by updateBookmarkBarVisibility
    /// based on layout/preferences; we must not deactivate here, otherwise
    /// every tab switch would tear down and rebuild BookmarkItemViews and
    /// reload favicons, producing a visible flicker.
    func detachBookmarkBarIfAttached() {
        bookmarkBarPageColorCancellable = nil
        guard let attachedBookmarkBar else {
            updateBookmarkBarVisibility(bookmarkCount: 0)
            return
        }

        let bookmarkCount = attachedBookmarkBar.bookmarkCount
        if attachedBookmarkBar.superview === bookmarkBarSlotView {
            attachedBookmarkBar.removeFromSuperview()
        }
        self.attachedBookmarkBar = nil
        updateBookmarkBarVisibility(bookmarkCount: bookmarkCount)
    }

    /// Update bookmark bar visibility and the slot height for the current layout mode.
    func updateBookmarkBarVisibility(bookmarkCount: Int) {
        if browserState?.isIncognito == true {
            attachedBookmarkBar?.setActive(false)
            bookmarkBarSlotView.isHidden = true
            bookmarkBarHeightConstraint?.update(offset: 0)
            attachedBookmarkBar?.isHidden = true
            isBookmarkBarVisible = false
            updateHeaderAndBookmarkBarSeparators()
            return
        }

        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        let traditionalLayout = layoutMode.isTraditional
        let alwaysShowBookmarkBar = PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.loadValue()
        let showBookmarkBarOnNewTabPage = PhiPreferences.GeneralSettings.showBookmarkBarOnNewTabPage.loadValue()
        let isNewTabPage = associatedTab?.isNTP == true
        let isNativeNtpContext = associatedTab?.usesNativeNTP == true &&
            (associatedTab?.isNTP == true || associatedTab?.url?.isEmpty != false)

        let shouldShowBookmarkBar: Bool = {
            guard traditionalLayout else { return false }
            if bookmarkCount == 0 {
                return showBookmarkBarOnNewTabPage && isNativeNtpContext
            }
            if alwaysShowBookmarkBar { return true }
            if showBookmarkBarOnNewTabPage && (isNativeNtpContext || isNewTabPage) { return true }
            return false
        }()

        // Keep data subscriptions alive whenever the bar could potentially appear.
        // When preferences make it impossible to show, deactivate to avoid rendering
        // overhead. Preference changes trigger updateHeaderVisibility via
        // UserDefaults.didChangeNotification, so re-activation happens automatically.
        let bookmarkBarSupported = traditionalLayout && (alwaysShowBookmarkBar || showBookmarkBarOnNewTabPage)
        attachedBookmarkBar?.setActive(bookmarkBarSupported)

        bookmarkBarSlotView.isHidden = !shouldShowBookmarkBar
        bookmarkBarHeightConstraint?.update(offset: shouldShowBookmarkBar ? WebContentConstant.bookmarkBarHeight : 0)
        attachedBookmarkBar?.isHidden = !shouldShowBookmarkBar
        isBookmarkBarVisible = shouldShowBookmarkBar
        updateHeaderAndBookmarkBarSeparators()
    }

    private func updateHeaderAndBookmarkBarSeparators() {
        let isSplitViewVisible = isSplitContentMounted || splitPreviewHost?.superview === hostView
        headerView.updateBottomSeparatorVisibility(
            isSplitViewVisible: isSplitViewVisible,
            isBookmarkBarVisible: isBookmarkBarVisible
        )
        attachedBookmarkBar?.showSeparator = !isSplitViewVisible
    }

    private func installAttachedBookmarkBarIfNeeded() {
        guard let attachedBookmarkBar else { return }
        if attachedBookmarkBar.superview !== bookmarkBarSlotView {
            attachedBookmarkBar.removeFromSuperview()
            bookmarkBarSlotView.addSubview(attachedBookmarkBar)
            attachedBookmarkBar.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
        }
    }

    private func updateWebContentProgressBarVisibility(isDefaultLayout: Bool) {
        webContentProgressBar.isLayoutEnabled = isDefaultLayout
    }
    
    /// Last applied page-card separation inputs. updateLeftContainerStyle's
    /// outputs are fully determined by (shouldSeparatePageCard, panelDocked),
    /// so equal inputs skip the layer/constraint writes entirely —
    /// `setBorderColor` rebuilds a full theme observation on every call
    /// (`Phi.set` tears down and re-creates its subscription, it is NOT
    /// idempotent), and the restyle entry points fire far more often than
    /// the state actually flips.
    private var appliedPageCardSeparated: Bool?
    private var appliedPanelDockedCorners: Bool?
    /// Whether the page card is separated, as last applied. The tab strip's
    /// page color follows it (see `tabStripPageColorPresentation`).
    @Published private(set) var isPageCardSeparated = false

    /// Layout mode last seen by the defaults-change restyle sink; the sink
    /// only re-runs the styling when this actually changes.
    private var lastStyledLayoutMode: LayoutMode?

    /// Updates the page card's (left container) border/inset separation and
    /// splitViewContainer's corner masking for the AI Chat and extension
    /// side panel states.
    /// - Parameter isAIChatExpanded: Whether the AI Chat sidebar is expanded.
    private func updateLeftContainerStyle(isAIChatExpanded: Bool) {
        let isPerformanceSplitContent =
            PhiPreferences.GeneralSettings.loadLayoutMode() == .performance &&
            isSplitContentMounted
        // A docked extension side panel separates the page card the same
        // way an expanded chat does — one frame holding two inset cards —
        // with the same performance-split exception.
        //
        // Deliberate asymmetry: this styling keys off the MODEL
        // (BrowserState.extensionSidePanel), delivered a turn after the
        // container's synchronous attach/detach, while the container keys
        // frame ownership off VIEW attachment
        // (extensionSidePanelView?.superview === view) so the outline and
        // fill track the slide animations. The two answers may differ for
        // the animation window only.
        let panelDocked = browserState?.extensionSidePanel != nil
        // A collapsing chat keeps the card separated, and the tab strip
        // on the browser color, until its animation ends: the chat still
        // shows beside the page meanwhile.
        let chatHoldsCard = isAIChatExpanded || isAnimatingAIChatCollapse
        // A closing panel holds it until its slide ends, for the same reason.
        let panelHoldsCard = panelDocked || isAnimatingPanelSlide
        let shouldSeparatePageCard =
            (chatHoldsCard || panelHoldsCard) && !isPerformanceSplitContent

        guard shouldSeparatePageCard != appliedPageCardSeparated
            || panelDocked != appliedPanelDockedCorners else { return }
        appliedPageCardSeparated = shouldSeparatePageCard
        appliedPanelDockedCorners = panelDocked
        isPageCardSeparated = shouldSeparatePageCard
        applyFills()

        if shouldSeparatePageCard {
            leftContainerView.layer?.borderWidth = 1
            leftContainerView.phiLayer?.setBorderColor(.border)
            leftContainerInsetConstraint?.update(inset: WebContentConstant.contentEdgeSpacing)
        } else {
            leftContainerView.layer?.borderWidth = 0
            leftContainerInsetConstraint?.update(inset: 0)
        }

        updateAgentAnimationOverlayCorners()

        // With the panel docked, splitViewContainer's right edge is an
        // interior boundary meeting the panel's frame fill mid-frame, not
        // the frame's outer corner — rounding it would carve a see-through
        // notch exposing the vibrancy material beneath (which shifts with
        // window activation). Square the right corners for the panel's
        // stay; every other state keeps all four rounded (an expanded
        // chat's right corners ARE the frame corners).
        splitViewContainer.layer?.maskedCorners = panelDocked
            ? [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner,
               .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
    }

    private func updateLeftContainerStyleForCurrentAIChatState() {
        updateLeftContainerStyle(isAIChatExpanded: aiChatSplitViewItem?.isCollapsed == false)
    }
    
    /// Collapses AI Chat when the current surface should suppress it.
    private func collapseAIChatIfNeeded() {
        if let tab = associatedTab {
            browserState?.setAIChatCollapsed(for: tab, collapsed: true)
        }
        browserState?.aiChatCollapsed = true

        guard let splitViewItem = aiChatSplitViewItem else { return }
        guard !splitViewItem.isCollapsed else {
            updateLeftContainerStyle(isAIChatExpanded: false)
            return
        }

        isUpdatingAIChatState = true
        setAIChatSidebarCollapsed(true, item: splitViewItem)
        isUpdatingAIChatState = false
        updateLeftContainerStyle(isAIChatExpanded: false)
        persistAIChatSidebarStateIfNeeded(for: associatedTab)
    }

    /// Expand or collapse the AI Chat sidebar at its restored width.
    ///
    /// For **expand**: temporarily raises `minimumThickness` to the pending
    /// cached width so NSSplitView's uncollapse animation targets the correct
    /// width directly. The original `minimumThickness` is restored once the
    /// layout settles so the user can still freely resize afterwards.
    ///
    /// - Important: Callers must set `isUpdatingAIChatState = true` **before**
    ///   invoking this method and reset it afterwards to prevent reentrant KVO
    ///   loops.
    private func setAIChatSidebarCollapsed(_ collapsed: Bool, item splitViewItem: NSSplitViewItem) {
        let reduceMotion = (parent as? WebContentContainerViewController)?.prefersReducedMotion()
            ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let expanding = !collapsed
        isAnimatingAIChatExpansion = expanding && !reduceMotion
        isAnimatingAIChatCollapse = collapsed && !reduceMotion
        aiChatTransitionCount += 1
        let transition = aiChatTransitionCount

        // For expand: temporarily raise minimumThickness so the uncollapse
        // animation targets the cached width instead of the default minimum.
        var savedMinThickness: CGFloat?
        var chatTargetWidth: CGFloat?
        if expanding, let targetWidth = pendingAIChatWidthRestore {
            savedMinThickness = splitViewItem.minimumThickness
            let clampedTarget = min(
                max(targetWidth, savedMinThickness ?? targetWidth),
                splitViewItem.maximumThickness
            )
            splitViewItem.minimumThickness = clampedTarget
            chatTargetWidth = clampedTarget
            AppLogDebug("[AIChatSidebarCache] temporarily set minimumThickness=\(clampedTarget) for expand animation (original=\(savedMinThickness ?? 0))")
        }

        // AI Chat taking over from a closing extension side panel (not one
        // still sliding in, as when its close was not carried out). The
        // split heads for its end width at once: the chat slides in to meet
        // the page card as it does on its own, instead of the pane between
        // them following the closing panel out first.
        let takesOverFromClosingPanel = expanding && isAnimatingPanelSlide
            && browserState?.extensionSidePanel == nil
        if takesOverFromClosingPanel {
            let splitView = contentSplitViewController.splitView
            if let superview = splitView.superview, splitView.frame != superview.bounds {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    splitView.animator().frame = superview.bounds
                }
            }
        }
        // That handoff holds the page card, and so does any transition while
        // one holds it.
        if takesOverFromClosingPanel || leftContainerWrapper.maxCardWidth != nil {
            capPageCardWidth(from: takesOverFromClosingPanel ? pageCardWidthAtPanelSlideStart : nil,
                             settlingAt: settledPageCardWidth(chatWidth: collapsed ? 0 : chatTargetWidth),
                             until: .aiChatTransition(transition))
        }

        #if ATHENA_CANARY_TRIAL
        // Capture before KVO consumes the trigger. AppKit slides a clip
        // over a full-size chat: the split resizes, not the chat view.
        var shortcut = expanding ? browserState?.sidebarShortcut(
            for: associatedTab, athenaActive: PhiPreferences.AthenaSettings.athenaActive
        ) : nil
        let handoff = { [weak self, weak splitViewItem] in
            guard let self, let request = shortcut, transition == self.aiChatTransitionCount,
                  splitViewItem?.isCollapsed == false,
                  let panel = self.embeddedChatViewController?.currentAIChatTab,
                  let view = panel.webContentView, !view.isHiddenOrHasHiddenAncestor,
                  !view.visibleRect.isEmpty else { return }
            // One attempt on first exposure, even if another control owns focus.
            shortcut = nil
            guard panel.guid == request.chatId,
                  let tab = self.associatedTab, tab.guid == request.tabId,
                  self.browserState?.focusingTab === tab,
                  self.browserState?.windowController === BrowserWindowControllersManager.shared.activeWindowController
            else { return }
            EmbeddedChatViewController.focusVisibleSidebar(
                tabId: request.tabId, session: request.session, shortcutPanel: request.chatId
            )
        }
        let resize = shortcut == nil || reduceMotion ? nil : NotificationCenter.default
            .publisher(for: NSSplitView.didResizeSubviewsNotification, object: contentSplitViewController.splitView)
            .sink { _ in handoff() }
        #endif

        let finish = { [weak self, weak splitViewItem] in
            #if ATHENA_CANARY_TRIAL
            resize?.cancel()
            #endif
            guard let self else { return }
            if let savedMinThickness, let splitViewItem {
                splitViewItem.minimumThickness = savedMinThickness
                AppLogDebug("[AIChatSidebarCache] restored minimumThickness=\(savedMinThickness)")
            }
            self.releasePageCardWidthCap(after: .aiChatTransition(transition))

            // Drop the card style held for the collapse. Only the latest
            // transition may: AppKit also runs the completion of an
            // animation that a newer one replaced.
            if collapsed, transition == self.aiChatTransitionCount {
                self.isAnimatingAIChatCollapse = false
                self.updateLeftContainerStyleForCurrentAIChatState()
            }

            self.isAnimatingAIChatExpansion = false
            if expanding {
                self.pendingAIChatWidthRestore = nil
                AppLogDebug("[AIChatSidebarCache] expand animation completed, cleared pendingAIChatWidthRestore")
                // The chat controller misses its appearance callbacks when this
                // controller expands the pane while it is still appearing
                // itself (a tab that comes with its panel expanded).
                self.embeddedChatViewController?.setupIfNeeded()
                #if ATHENA_CANARY_TRIAL
                // Reduced motion or a panel that became visible only at completion.
                handoff()
                #endif
            }
        }
        if reduceMotion {
            splitViewItem.isCollapsed = collapsed
            updateLeftContainerStyleForCurrentAIChatState()
            view.layoutSubtreeIfNeeded()
            finish()
        } else {
            NSAnimationContext.runAnimationGroup({ _ in
                splitViewItem.animator().isCollapsed = collapsed
            }, completionHandler: finish)
        }
    }

    /// Numbers a container side panel slide over this page, for
    /// `finishPanelTransition(_:)`.
    func beginPanelTransition() -> Int {
        panelTransitionCount += 1
        isAnimatingPanelSlide = true
        pageCardWidthAtPanelSlideStart = leftContainerView.frame.width
        return panelTransitionCount
    }

    /// Keeps the page card, and the header and page in it, from widening
    /// and narrowing again while AI Chat and the extension side panel hand
    /// over to each other. Its pane does, as one panel goes and the other
    /// comes, each on its own timing. Capped at the wider of its width at
    /// `start` (now when nil) and the width it settles at, the card only
    /// ever moves toward that settled width; the rest of the pane shows the
    /// frame around the cards. The end of `owner` lets the card go, filling
    /// its pane at that width by then.
    private func capPageCardWidth(from start: CGFloat? = nil,
                                  settlingAt settled: CGFloat?,
                                  until owner: PageCardWidthCapOwner?) {
        leftContainerWrapper.maxCardWidth = max(start ?? leftContainerView.frame.width, settled ?? 0)
        pageCardWidthCapOwner = owner
    }

    private func releasePageCardWidthCap(after owner: PageCardWidthCapOwner) {
        guard leftContainerWrapper.maxCardWidth != nil, pageCardWidthCapOwner == owner else { return }
        leftContainerWrapper.maxCardWidth = nil
        pageCardWidthCapOwner = nil
    }

    /// The page card's width once the page / AI Chat split has its
    /// superview's width (a slide's end frame already) with AI Chat
    /// `chatWidth` wide, 0 when collapsed; nil when that is unknown. The
    /// card keeps its inset: separated at both ends of a handoff.
    private func settledPageCardWidth(chatWidth: CGFloat?) -> CGFloat? {
        let splitView = contentSplitViewController.splitView
        guard let chatWidth, let superview = splitView.superview else { return nil }
        let chat = chatWidth > 0 ? chatWidth + splitView.dividerThickness : 0
        let inset = appliedPageCardSeparated == true
            ? CGFloat(WebContentConstant.contentEdgeSpacing) : 0
        return superview.bounds.width - chat - 2 * inset
    }

    /// Aims the page / AI Chat split at the view it fills (its superview,
    /// whatever wraps it), from inside a container side panel slide's group
    /// after its layout. `NSSplitViewController` keeps the split as an
    /// autoresizing subview, and a slide animates the split's own frame:
    /// autoresizing adds each resize of the superview to the split's width
    /// of the moment, so a second resize while a slide is under way (the
    /// panel closed or reopened mid-slide) would leave the split wider or
    /// narrower than its card for good. The new animation replaces the one
    /// autoresizing just made and heads for the superview's bounds, which is
    /// where an uninterrupted slide goes anyway.
    /// A handoff from AI Chat (`collapseAIChatForPanelTransition`), or one
    /// this slide cut short, holds the page card: it settles with this slide.
    func retargetContentSplitForPanelTransition() {
        let splitView = contentSplitViewController.splitView
        guard let superview = splitView.superview else { return }
        splitView.animator().frame = superview.bounds
        if leftContainerWrapper.maxCardWidth != nil {
            let chatWidth = aiChatSplitViewItem?.isCollapsed == false
                ? aiChatSplitViewItem?.viewController.view.frame.width : 0
            capPageCardWidth(settlingAt: settledPageCardWidth(chatWidth: chatWidth),
                             until: .panelSlide(panelTransitionCount))
        }
    }

    /// From a side panel slide's completion handler: drops the card style a
    /// closing panel held, and puts the split on its superview's bounds at
    /// once, which catches a resize made outside the slide's group (the
    /// window resized mid-slide), then lays both out, so the page has its
    /// settled size when the caller lets the content surface go. Only after
    /// this page's latest slide: AppKit also runs the completion of a slide
    /// that a newer one replaced, partway through the newer one.
    func finishPanelTransition(_ transition: Int) {
        guard transition == panelTransitionCount else { return }
        isAnimatingPanelSlide = false
        releasePageCardWidthCap(after: .panelSlide(transition))
        updateLeftContainerStyleForCurrentAIChatState()
        let splitView = contentSplitViewController.splitView
        if let superview = splitView.superview, splitView.frame != superview.bounds {
            splitView.frame = superview.bounds
        }
        view.layoutSubtreeIfNeeded()
    }

    /// Detaches an expanded AI Chat from the split layout right before the
    /// extension side panel slides in, returning a frame-driven snapshot
    /// ghost (positioned in `coordView`'s space) for the container to
    /// slide out alongside the panel's slide-in. With Reduce Motion, pass
    /// nil for `coordView` to settle the chat without a snapshot.
    ///
    /// The panel ↔ chat mutex normally collapses the chat through the tab
    /// observers, which apply NSSplitView's own divider animation a
    /// runloop turn after the panel publish — too late for the slide-in's
    /// layout target, and inside the narrowing container the chat card is
    /// dragged left instead of exiting right. Collapsing the split item
    /// here (state first, no divider animation) removes the chat from the
    /// solution the slide-in animates to; the later model sweep and its
    /// observers find the item already collapsed and no-op. The page card
    /// keeps its width through the handoff (`capPageCardWidth`), and the
    /// flip is laid out at once: left to the caller's animation group, it
    /// would animate the card by Core Animation, while the page follows the
    /// split frame by frame as in any slide (and the content surface clips
    /// it to that card).
    func collapseAIChatForPanelTransition(ghostIn coordView: NSView?) -> NSView? {
        guard let aiChatSplitViewItem, !aiChatSplitViewItem.isCollapsed else {
            return nil
        }
        guard let coordView else {
            if let tab = associatedTab, !tab.aiChatCollapsed {
                tab.toggleAIChat(true)
            }
            isUpdatingAIChatState = true
            setAIChatSidebarCollapsed(true, item: aiChatSplitViewItem)
            isUpdatingAIChatState = false
            persistAIChatSidebarStateIfNeeded(for: associatedTab)
            return nil
        }
        let paneView = aiChatSplitViewItem.viewController.view
        // Window-server capture (the chat hosts a WebView whose remote
        // layer defeats local snapshot APIs), taken before the flip while
        // the pane still shows its committed pixels.
        let snapshot = WebContentSnapshotter.captureOnScreen(
            paneView, resolution: .bestResolution)
        let ghostFrame = paneView.convert(paneView.bounds, to: coordView)

        capPageCardWidth(settlingAt: nil, until: nil)
        isUpdatingAIChatState = true
        aiChatSplitViewItem.isCollapsed = true
        isUpdatingAIChatState = false
        view.layoutSubtreeIfNeeded()
        // The deferred tab observer skips its persist once it finds the
        // item already collapsed; record the closed state here instead.
        persistAIChatSidebarStateIfNeeded(for: associatedTab)

        guard let snapshot else {
            AppLogWarn("[ExtSidePanel] [Chat] snapshot failed — chat exits without a ghost")
            return nil
        }
        let ghost = NSImageView()
        ghost.imageScaling = .scaleAxesIndependently
        ghost.image = snapshot
        ghost.frame = ghostFrame
        return ghost
    }

    private func clampAIChatWidth(_ width: CGFloat) -> CGFloat {
        guard let aiChatSplitViewItem else { return width }
        return min(max(width, aiChatSplitViewItem.minimumThickness), aiChatSplitViewItem.maximumThickness)
    }

    private func currentAIChatWidth() -> CGFloat? {
        guard let aiChatSplitViewItem else { return nil }
        let width = aiChatSplitViewItem.viewController.view.frame.width
        if width > 0 {
            return clampAIChatWidth(width)
        }
        return clampAIChatWidth(lastKnownAIChatWidth)
    }

    /// Determine the target width and set `pendingAIChatWidthRestore` before an
    /// expand animation.
    ///
    /// On the **first** expand during this controller's lifetime, the width is
    /// read from the per-URL cache (via `AIChatSidebarStateStore`).  After that,
    /// `lastKnownAIChatWidth` (maintained by the frame-change observer) is used.
    private func prepareAIChatWidthBeforeExpand(for tab: Tab) {
        guard let url = tab.url else { return }

        let targetWidth: CGFloat
        if let partnerWidth = splitPartnerCurrentChatWidth() {
            // Chat is visually shared across split panes. Match the partner's
            // current width so flipping pane focus does not snap the chat to a
            // different per-origin cached value.
            targetWidth = clampAIChatWidth(partnerWidth)
            hasRestoredAIChatWidth = true
            AppLogDebug("[AIChatSidebarCache] expand — matching split partner width=\(targetWidth)")
        } else if !hasRestoredAIChatWidth,
           browserState?.isIncognito != true,
           tab.aiChatEnabled,
           let cached = AIChatSidebarStateStore.shared.state(for: url) {
            targetWidth = clampAIChatWidth(CGFloat(cached.width))
            hasRestoredAIChatWidth = true
            AppLogDebug("[AIChatSidebarCache] first expand — restored from cache url=\(url) width=\(targetWidth)")
        } else {
            targetWidth = clampAIChatWidth(lastKnownAIChatWidth)
            AppLogDebug("[AIChatSidebarCache] expand — using lastKnownAIChatWidth url=\(url) width=\(targetWidth)")
        }

        pendingAIChatWidthRestore = targetWidth

        // Set preferredThicknessFraction as a hint for NSSplitView.
        if let aiChatSplitViewItem,
           let splitView = contentSplitViewController.splitView as NSSplitView?,
           splitView.bounds.width > 0 {
            let fraction = min(max(targetWidth / splitView.bounds.width, 0.0), 1.0)
            aiChatSplitViewItem.preferredThicknessFraction = fraction
        }
    }


    private func persistAIChatSidebarStateIfNeeded(for tab: Tab?) {
        guard browserState?.isIncognito != true,
              let tab,
              tab.aiChatEnabled,
              let url = tab.url else {
            return
        }

        let isCollapsed = aiChatSplitViewItem?.isCollapsed ?? true
        let width: CGFloat
        if isCollapsed {
            // Never overwrite persisted width with a default value while sidebar is collapsed.
            guard let cachedState = AIChatSidebarStateStore.shared.cachedState(for: url) else { return }
            width = clampAIChatWidth(CGFloat(cachedState.width))
        } else {
            guard let expandedWidth = currentAIChatWidth() else { return }
            width = expandedWidth
        }

        AIChatSidebarStateStore.shared.record(
            urlString: url,
            isCollapsed: isCollapsed,
            width: width
        )
    }

    /// Observe configuration changes
    private func setupConfigObserver() {
        browserState?.$isTranscriptDocked
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateHeaderVisibility() }
            .store(in: &cancellables)

        browserState?.$isInFullScreenMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateHeaderVisibility() }
            .store(in: &cancellables)

        browserState?.$isPageDeemphasizedForPeek
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateSplitViewLeadingInset() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateHeaderVisibility()
                self?.updateSplitViewLeadingInset()
            }
            .store(in: &cancellables)
    }

    // MARK: - Agent Animation Overlay

    // MARK: - Agent Space Overlay mounting

    private func updateAgentSpaceOverlay(tasks: [String: AgentTask]? = nil) {
        guard let spaceId = browserState?.spaceId else { return }
        guard let task = (tasks ?? AgentSpaceManager.shared.tasksBySpaceId)[spaceId] else {
            // No task, so this is one of the user's own Spaces: the pill mounts
            // per TAB there, only on the controller whose tab a CDP client is
            // actually driving.
            updateUserSpaceDriveOverlay()
            return
        }
        agentSpaceOverlay.onSendToAthena = nil
        showAgentSpaceOverlay()
        var display = task
        // Live cursor state streams through `cursorMoved`; the side store
        // seeds a mounter that (re)appears mid-glide.
        if let cursor = AgentSpaceManager.shared.cursorBySpaceId[spaceId] {
            display.cursor = convertAgentCursorPoint(cursor)
        }
        agentSpaceOverlay.update(with: display)
    }

    /// Follows one streamed cursor sample — only the overlay's cursor layer
    /// moves; the pill and the rest of the task display are untouched.
    private func moveAgentSpaceCursor(_ cursor: AgentCursorUpdate) {
        guard let spaceId = browserState?.spaceId, spaceId == cursor.spaceId,
              agentSpaceOverlay.superview != nil else { return }
        agentSpaceOverlay.moveCursor(to: convertAgentCursorPoint(cursor.point))
    }

    /// Mounts the control pill over a tab of the user's own that a CDP client
    /// is driving. Unlike the agent-Space path this is keyed on the tab, not
    /// the Space: the user keeps working in their other tabs, and only the
    /// driven one is claimed.
    private func updateUserSpaceDriveOverlay() {
        guard let tabId = associatedTab?.guid,
              AgentUserSpaceDriveRegistry.shared.record(forTabId: tabId) != nil else {
            hideAgentSpaceOverlay()
            return
        }
        agentSpaceOverlay.onSendToAthena = nil
        if let tab = associatedTab, AgentDirectChannelRegistry.shared.embeddedBrowser.canOfferToAthena(tab) {
            agentSpaceOverlay.onSendToAthena = { [weak self, weak tab] in
                guard let tab, self?.associatedTab === tab else { return }
                AgentDirectChannelRegistry.shared.embeddedBrowser.offerToAthena(tab)
            }
        }
        showAgentSpaceOverlay()
        agentSpaceOverlay.update(with: userSpaceDriveDisplayTask(tabId: tabId))
    }

    /// The pill renders from an `AgentTask`, and a driven user-Space tab has
    /// none — nothing here is registered with `AgentSpaceManager` or reachable
    /// by taskId. Display only: `ownership: .agent` is what puts "Take control"
    /// on the pill, and that button routes to the drive registry.
    private func userSpaceDriveDisplayTask(tabId: Int) -> AgentTask {
        // Ownership is the whole point of this record: `.agent` puts "Take
        // control" on the pill, `.user` puts "Hand back" and "Finish" there —
        // the way back in after the user reclaimed the tab mid-run.
        let driving = AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tabId)
        // The app knows exactly who asked when it opened the tab itself; a
        // browser-reported drive carries no identity, so that falls back to the
        // roster's best guess.
        let named = AgentUserSpaceDriveRegistry.shared.record(forTabId: tabId)?.driverName
        // A drive by the browser's own agent is not "some CDP client": the
        // badge reads it as Phi and wears the product's mark. Taken from the
        // roster's KEY-based answer rather than from the name above, which is
        // whatever string the identity resolved to (see
        // `soleRecentDriverIsFirstParty`).
        let origin: AgentTaskOrigin =
            AgentCDPDriverRoster.shared.soleRecentDriverIsFirstParty ? .phiAgent : .cdp
        return AgentTask(
            taskId: "user-space-drive-\(tabId)",
            spaceId: browserState?.spaceId ?? "",
            profileId: "",
            origin: origin,
            driverPrincipalId: nil,
            number: 0,
            windowId: browserState?.windowId ?? 0,
            ownership: driving ? .agent : .user,
            status: .running,
            statusCaption: driving
                ? "An agent is using this tab…"
                : "You have this tab — the agent is waiting",
            cursor: nil,
            hasUnseenError: false,
            agentName: (named?.isEmpty == false ? named : nil)
                ?? AgentCDPDriverRoster.shared.soleRecentDriverName ?? "")
    }

    private func showAgentSpaceOverlay() {
        guard agentSpaceOverlay.superview == nil else { return }
        leftContainerView.addSubview(agentSpaceOverlay, positioned: .above, relativeTo: nil)
        agentSpaceOverlay.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        // The cursor renders nothing until its theme colors are applied —
        // updateTheme() only fires on changes, so seed them at mount.
        applyAgentSpaceOverlayTheme()
        raiseAgentSpaceOverlayAboveMask()
    }

    private func hideAgentSpaceOverlay() {
        guard agentSpaceOverlay.superview != nil else { return }
        agentSpaceOverlay.removeFromSuperview()
    }

    /// Agent cursor points arrive in CSS viewport coordinates (origin at the
    /// web content's top-left). Convert into the overlay's coordinate space.
    private func convertAgentCursorPoint(_ point: CGPoint) -> CGPoint {
        let hostPoint = NSPoint(
            x: point.x,
            y: hostView.isFlipped ? point.y : hostView.bounds.height - point.y)
        return hostView.convert(hostPoint, to: agentSpaceOverlay)
    }

    /// Plays a transient input-mirror animation (click ripple, typing pulse,
    /// scroll hint) on the agent overlay. Effects arrive in the same widget
    /// coordinates as the agent cursor; a point-less effect anchors on the
    /// task's last cursor position.
    private func playAgentSpaceEffect(_ effect: AgentEffect) {
        guard let spaceId = browserState?.spaceId, spaceId == effect.spaceId,
              agentSpaceOverlay.superview != nil else { return }
        guard let raw = effect.point
                ?? AgentSpaceManager.shared.cursorBySpaceId[spaceId] else { return }
        agentSpaceOverlay.playEffect(
            kind: effect.kind,
            at: convertAgentCursorPoint(raw),
            size: effect.size,
            dy: effect.dy)
    }

    private func updateAgentAnimationOverlay() {
        guard let tab = associatedTab else {
            hideAgentAnimationOverlay()
            return
        }
        if AgentAnimationManager.shared.isActive(for: tab.guid) {
            showAgentAnimationOverlay()
        } else {
            hideAgentAnimationOverlay()
        }
    }

    /// Rounds the operating mask with the page's own corner. Chromium rounds
    /// the page at the largest radius among the clipping views whose corner
    /// it reaches: while the page fills the frame that includes
    /// splitViewContainer's outer corner, larger than the panel's; a
    /// separated card is inset from it and keeps the panel's.
    private func updateAgentAnimationOverlayCorners() {
        let layout = contentLayout
        agentAnimationOverlay.panelCornerRadius = isPageCardSeparated
            ? layout.innerCornerRadius
            : max(layout.innerCornerRadius, layout.containerCornerRadius)
    }

    private func showAgentAnimationOverlay() {
        if agentAnimationOverlay.superview == nil {
            agentAnimationOverlay.alphaValue = 0
            leftContainerView.addSubview(agentAnimationOverlay, positioned: .above, relativeTo: nil)
            agentAnimationOverlay.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
            applyAgentSpaceOverlayTheme()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                self.agentAnimationOverlay.animator().alphaValue = 1
            }
        }
        raiseAgentSpaceOverlayAboveMask()
        if associatedTab === browserState?.focusingTab, ownsWindowFocus {
            view.window?.makeFirstResponder(agentAnimationOverlay)
        }
    }

    /// The operating mask covers the whole tab, so the agent Space overlay —
    /// which owns the control pill and its buttons — has to sit above it or the
    /// pill renders under the wash and stops being clickable. The two overlays
    /// mount on independent schedules (the mask follows the driven tab, the
    /// pill follows the Space's task), so the order is re-asserted from both
    /// mount paths rather than assumed from mount order. `relativeTo` names the
    /// mask explicitly: ordering against `nil` is not reliably honored.
    private func raiseAgentSpaceOverlayAboveMask() {
        guard agentSpaceOverlay.superview != nil,
              agentAnimationOverlay.superview != nil else { return }
        leftContainerView.addSubview(
            agentSpaceOverlay, positioned: .above, relativeTo: agentAnimationOverlay)
    }

    private func shouldPassThroughAgentAnimationOverlayHit(at point: NSPoint, in overlay: NSView) -> Bool {
        // The control pill sits above the mask and stays live in every layout
        // mode — it is the only way to take control back, so the mask must
        // never claim its input or its cursor.
        if agentSpaceOverlay.superview != nil,
           agentSpaceOverlay.containsControlPill(at: point, from: overlay) {
            return true
        }
        guard PhiPreferences.GeneralSettings.loadLayoutMode() != .performance else {
            return false
        }
        return headerView.containsAgentOverlayPassthroughControl(at: point, from: overlay)
    }

    private func hideAgentAnimationOverlay() {
        guard agentAnimationOverlay.superview != nil else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            self.agentAnimationOverlay.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.agentAnimationOverlay.removeFromSuperview()
            self.restoreFocusForCurrentTab()
        })
    }
}

extension NSView {
    /// Paints `fill` behind this view's subviews, or nothing while
    /// `overContentSurface`: the content surface (chromium ADR 0014) draws
    /// the web views from below the whole page tree, so any fill behind them
    /// would cover their pixels. Borders and corners are left as they are.
    func setFill(_ fill: Mapper<CGColor?>, overContentSurface: Bool) {
        phiLayer?.backgroundColor = overContentSurface ? nil : fill
        if overContentSurface {
            layer?.backgroundColor = nil
        }
    }
}

/// Host view for Chromium-rendered content (webContentView, devToolsView).
///
/// **Vibrancy suppression**: Our ancestor `ColoredVisualEffectView`
/// (`NSVisualEffectView`) causes AppKit to auto-apply `kCAFilterPlusL` on
/// layer-backed descendants at window-compositor level — `isOpaque`, opaque
/// `backgroundColor`, and `layout()`-only clearing are all insufficient.
/// Apple provides no opt-out API; their guidance is "don't place non-vibrant
/// content inside NSVisualEffectView."  Short of a full view-hierarchy
/// restructure, KVO on each subview layer's `compositingFilter` is the only
/// mechanism that catches every re-application — appearance changes can
/// trigger backdrop re-renders across multiple CA commits, and post-commit
/// `DispatchQueue.main.async` clears empirically miss some of them.
///
/// The observer matches **only** `kCAFilterPlusL` ("plusL"). Any other
/// `compositingFilter` value — `nil`, a `CIFilter`, or another CA filter
/// name — is left alone, so legitimate filters set by Chromium or other UI
/// code survive untouched. The value-equality check also self-coalesces:
/// once we write `nil` the observer fires again with `nil`, fails the
/// PlusL match, and exits without further work.
class WebContentHostView: NSView {
    /// Only a direct page may lend its native view. The surface and sibling
    /// pages remain in their original window. Keep DevTools' layout pause
    /// separate so a late return cannot undo a new docking arrangement.
    @MainActor
    final class RemotePresentation {
        private weak var host: WebContentHostView?
        private weak var page: NSView?
        private weak var window: NSWindow?
        private enum State { case active, detaching, invalid, finished }
        private var state = State.active
        private var observation: CALayer?
        fileprivate weak var inspector: NSPanel?
        private var viewport = CGSize.zero

        // Chromium supplies only the top-level page's compositor output.
        // The hidden carrier remains the sole NSView child. A plain layer
        // cannot become a responder or deliver a second set of input events.
        fileprivate func observe(_ view: NSView, viewport size: CGSize) -> CALayer? {
            guard matches(view), let host, let window, window.isVisible,
                  size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                  size.width <= 4096, size.height <= 4096 else { return nil }
            if observation == nil {
                host.wantsLayer = true
                guard let parent = host.layer else { return nil }
                let root = CALayer()
                root.masksToBounds = true
                parent.addSublayer(root)
                observation = root
            }
            if size != viewport {
                viewport = size
                resizeObservation()
            }
            return observation
        }

        fileprivate func resizeObservation() {
            guard let root = observation, let host, viewport.width > 0, viewport.height > 0 else { return }
            let frame = host.bounds
            let scale = min(frame.width / viewport.width, frame.height / viewport.height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.bounds = CGRect(origin: .zero, size: viewport)
            root.position = CGPoint(x: frame.midX, y: frame.midY)
            root.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            CATransaction.commit()
            #if ATHENA_LIVE_QA
            if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
                NSLog("Handoff QA observation %d x %d in Phi window %d",
                      Int(viewport.width), Int(viewport.height), host.window?.windowNumber ?? 0)
            }
            #endif
        }

        private func discardObservation() {
            observation?.removeFromSuperlayer()
            observation = nil
        }

        fileprivate init(host: WebContentHostView, page: NSView, window: NSWindow) {
            self.host = host
            self.page = page
            self.window = window
        }

        func matches(_ view: NSView) -> Bool {
            guard state == .active, let host, let window else { return false }
            return page === view && host.remotePresentation === self && view.superview === host &&
                host.subviews.count == 1 && view.window === window && host.window === window && !host.isFrameSyncPaused &&
                !host.isHiddenOrHasHiddenAncestor && view.translatesAutoresizingMaskIntoConstraints
        }

        fileprivate func invalidate() {
            discardObservation()
            if state == .active { state = .invalid }
        }

        /// Chromium removes the local carrier during detach. Only this
        /// synchronous removal may be followed by reinsertion. No callback
        /// may reuse the lease or make the previous page current again.
        @discardableResult
        func finish(restore: Bool, detach: () -> Bool = { true }) -> Bool {
            guard state == .active || state == .invalid else { return false }
            let eligible = restore && page.map { matches($0) } == true
            state = .detaching
            discardObservation()
            let detached = detach()
            state = .finished
            // Closing can synchronously deliver Chromium's detach callback.
            // Release the lease first, even on a failed return or a park.
            defer {
                inspector?.close()
                inspector = nil
            }
            if let page, WebContentHostView.presentation(of: page) === self {
                // Admission requires a visible page. Undo the loan's hide
                // independently of whether this host may mount it again.
                // A replacement, a new parent or a DevTools layout owns its
                // own visibility and must never be changed by a late return.
                if page.superview == nil ||
                    (page.superview === host && host?.remotePresentation === self &&
                     host?.subviews.count == 1 && host?.isFrameSyncPaused == false) {
                    page.isHidden = false
                }
                objc_setAssociatedObject(page, &WebContentHostView.presentationKey, nil, .OBJC_ASSOCIATION_ASSIGN)
            }
            guard let host, host.remotePresentation === self else { return false }
            host.remotePresentation = nil
            host.presentationGeneration &+= 1
            host.needsLayout = true
            guard detached, eligible, let window, let page, host.window === window,
                  !host.isFrameSyncPaused, !host.isHiddenOrHasHiddenAncestor,
                  page.translatesAutoresizingMaskIntoConstraints else { return false }
            if page.superview == nil {
                guard host.subviews.isEmpty else { return false }
                page.frame = host.contentFrame
                host.addSubview(page)
            }
            guard page.superview === host, page.window === window,
                  host.subviews.count == 1, host.remotePresentation == nil else { return false }
            page.frame = host.contentFrame
            page.isHidden = false
            return true
        }
    }

    // The marker travels with the page if AppKit reparents it before the
    // owner observes revocation. No other host may lend or place that page.
    private static var presentationKey: UInt8 = 0
    private static func presentation(of view: NSView) -> RemotePresentation? {
        objc_getAssociatedObject(view, &presentationKey) as? RemotePresentation
    }
    private var remotePresentation: RemotePresentation?
    /// Even a round trip within the same AppKit pass recreates a surface item.
    private(set) var presentationGeneration: UInt64 = 0

    func beginRemotePresentation(of page: NSView) -> RemotePresentation? {
        guard remotePresentation == nil, Self.presentation(of: page) == nil, !isFrameSyncPaused,
              let window, page.window === window, page.superview === self,
              subviews.count == 1, page.translatesAutoresizingMaskIntoConstraints,
              !page.isHiddenOrHasHiddenAncestor else { return nil }
        let lease = RemotePresentation(host: self, page: page, window: window)
        remotePresentation = lease
        objc_setAssociatedObject(page, &Self.presentationKey, lease, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return lease
    }

    @objc(phiObservationLayerForPage:viewport:)
    func observationLayer(for page: NSView, viewport: NSSize) -> CALayer? {
        remotePresentation?.observe(page, viewport: viewport)
    }

    static func trackRemoteInspector(_ panel: NSPanel, for page: NSView) -> Bool {
        guard let lease = presentation(of: page), lease.matches(page) else { return false }
        lease.inspector = panel
        return true
    }

    static func isRemotelyPresented(_ page: NSView) -> Bool {
        presentation(of: page) != nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { remotePresentation?.invalidate() }
        super.viewWillMove(toWindow: newWindow)
    }

    var isFrameSyncPaused = false
    var enclosesFractionalBounds = false {
        didSet {
            if oldValue != enclosesFractionalBounds { needsLayout = true }
        }
    }

    /// Chromium sizes its viewport in whole DIPs. New Tab covers fractional
    /// AppKit bounds rather than leaving an unpainted strip at the right or bottom.
    /// The host's existing clip keeps the page aligned with the native header.
    var contentFrame: CGRect { enclosesFractionalBounds ? bounds.integral : bounds }

    /// Underlying string value of Apple's `kCAFilterPlusL` (Plus Lighter
    /// additive blend, declared in `<QuartzCore/CALayer.h>`). The constant
    /// itself is not bridged to Swift — `CA_EXTERN NSString * const` doesn't
    /// surface as a Swift symbol — so we match its raw filter name directly.
    /// The value is documented and ABI-stable since macOS 10.4.
    private static let vibrancyFilterName = "plusL"

    /// Per-subview KVO tokens on `layer.compositingFilter`.
    private var filterObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]

    deinit {
        filterObservers.values.forEach { $0.invalidate() }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        installFilterObserver(on: subview)
    }

    override func willRemoveSubview(_ subview: NSView) {
        Self.presentation(of: subview)?.invalidate()
        removeFilterObserver(from: subview)
        super.willRemoveSubview(subview)
    }

    private func installFilterObserver(on subview: NSView) {
        let key = ObjectIdentifier(subview)
        guard filterObservers[key] == nil else { return }
        subview.wantsLayer = true
        guard let layer = subview.layer else { return }
        filterObservers[key] = Self.observeVibrancyFilter(on: layer)
    }

    /// Strips AppKit's vibrancy filter from `layer` now and whenever AppKit
    /// re-applies it, for as long as the returned observation lives. Also
    /// used for the content surface's view, which sits under the same
    /// visual-effect ancestors outside any host view.
    static func observeVibrancyFilter(on layer: CALayer) -> NSKeyValueObservation {
        stripVibrancyFilter(on: layer)
        return layer.observe(\.compositingFilter, options: [.new]) { observedLayer, _ in
            stripVibrancyFilter(on: observedLayer)
        }
    }

    private func removeFilterObserver(from subview: NSView) {
        let key = ObjectIdentifier(subview)
        filterObservers[key]?.invalidate()
        filterObservers.removeValue(forKey: key)
    }

    /// Strip only AppKit's vibrancy filter (`kCAFilterPlusL`).  No-op for
    /// every other value (`nil`, `CIFilter`, unrelated CA filter name), so
    /// legitimate filters survive and the call is free when nothing is set.
    /// On a future macOS where AppKit ships PlusL in a non-`String`
    /// representation this matcher silently stops working — the debug log
    /// below makes that change discoverable instead of mysterious.
    private static func stripVibrancyFilter(on layer: CALayer) {
        guard let filter = layer.compositingFilter else { return }
        if let name = filter as? String, name == Self.vibrancyFilterName {
            layer.compositingFilter = nil
            return
        }
        AppLogDebug("[PHI_DEBUG][Vibrancy] unrecognized compositingFilter type=\(type(of: filter)) value=\(filter) — left untouched")
    }

    /// Sync sweep over all subview layers. KVO catches subsequent
    /// re-applications; this exists for the moment right after a subview
    /// mutation when AppKit's first apply may already be queued in the same
    /// CA transaction. Cheap thanks to `stripVibrancyFilter`'s early-out.
    func scheduleVibrancyClear() {
        for subview in subviews {
            if let layer = subview.layer {
                Self.stripVibrancyFilter(on: layer)
            }
        }
    }

    override func layout() {
        super.layout()
        guard !isFrameSyncPaused else { return }
        remotePresentation?.resizeObservation()
        let target = contentFrame
        for subview in subviews where subview.translatesAutoresizingMaskIntoConstraints && !Self.isRemotelyPresented(subview) {
            if subview.frame != target {
                subview.frame = target
            }
        }
    }
}

/// The page / AI Chat split's page pane, which holds the page card. While
/// AI Chat and the extension side panel hand over to each other
/// (`WebContentViewController.capPageCardWidth`), it keeps the card no wider
/// than `maxCardWidth`, the rest of the pane showing the frame around the
/// cards. It moves the card's own trailing edge further in, so it never
/// asks anything outside the card for room.
final class PageCardPaneView: NSView {
    /// The card's edge constraints to this pane, an inset on each side.
    var cardEdges: [NSLayoutConstraint] = []
    var maxCardWidth: CGFloat? {
        didSet { needsLayout = true }
    }

    override func layout() {
        if let leading = cardEdges.first(where: { [.leading, .left].contains($0.firstAttribute) }),
           let trailing = cardEdges.first(where: { [.trailing, .right].contains($0.firstAttribute) }) {
            let inset = leading.constant
            let spare = maxCardWidth.map { max(0, bounds.width - 2 * inset - $0) } ?? 0
            if trailing.constant != -(inset + spare) {
                trailing.constant = -(inset + spare)
            }
        }
        super.layout()
    }
}

// Keep a borrowed page mounted while its browser window presents another
// tab. The private carrier is never ordered onscreen and has no Chromium
// window ID. Moving WebContents between browsers would drop its driver.
@MainActor
final class AthenaTabCarrier {
    private final class Host: WebContentHostView {}
    private let host: Host
    private let panel: NSWindow
    private weak var source: WebContentHostView?
    private weak var page: NSView?
    weak var sourceWindow: NSWindow?

    static func contains(_ page: NSView) -> Bool { page.superview is Host }

    init?(page: NSView) {
        guard let source = page.superview as? WebContentHostView,
              let window = source.window, source.subviews.count == 1,
              !source.isFrameSyncPaused, !page.isHiddenOrHasHiddenAncestor,
              !WebContentHostView.isRemotelyPresented(page) else { return nil }
        self.source = source
        self.sourceWindow = window
        self.page = page
        let frame = NSRect(origin: .zero, size: page.frame.size)
        host = Host(frame: frame)
        panel = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.contentView = host
        page.removeFromSuperview()
        host.addSubview(page)
        page.frame = host.bounds
    }

    func releasePage(restoreHere: Bool) {
        if let page, page.superview === host {
            page.removeFromSuperview()
            if restoreHere, let source, let sourceWindow,
               source.window === sourceWindow, source.subviews.isEmpty {
                page.frame = source.contentFrame
                source.addSubview(page)
                page.isHidden = false
            }
        }
        panel.close()
    }
}
