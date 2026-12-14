// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit

/// One Space's page of a sidebar: its pinned tabs above its tab list.
///
/// A sidebar keeps the header, the Spaces strip and the bottom bar for
/// itself and shows one page between them. A window that presents several
/// Spaces has one page per Space in its docked sidebar and one in its
/// floating panel, and switching Space changes the page.
final class SidebarSpacePageViewController: NSViewController, BrowserThemeContextProviding {
    /// Which of a window's two sidebars the page is for.
    enum Style {
        case docked
        /// The hover panel: its cleanup buttons show without a hover, and
        /// its pinned band opens at its content's height, not a cached one.
        case floating
    }

    private static let defaultFavoriteHeight: CGFloat = 0
    private static let pinnedHeightPersistenceThreshold: CGFloat = 20
    private static let pinnedHeightCacheKey = "Sidebar.pinnedTabsContainerHeight.v1"

    let state: BrowserState
    let style: Style

    /// The page's rows draw in their own Space's theme, whichever Space the
    /// sidebar around them is showing.
    var providedBrowserThemeContext: BrowserThemeContext? { state.themeContext }

    /// The sidebar showing this page.
    weak var sidebar: (any SpaceSwitchBandSurface)? {
        didSet {
            guard sidebar !== oldValue else { return }
            if isPinnedBandCreated { pinnedTabViewController.hostVC = hostViewController }
            if isTabListCreated { tabList.hostVC = hostViewController }
        }
    }

    private var hostViewController: NSViewController { sidebar ?? self }

    private var isPinnedBandCreated = false
    private lazy var pinnedTabViewController: PinnedTabViewController = {
        isPinnedBandCreated = true
        return PinnedTabViewController(state: state, hostVC: hostViewController)
    }()

    private var isTabListCreated = false
    private lazy var tabList: SidebarTabListViewController = {
        isTabListCreated = true
        let controller = SidebarTabListViewController(state: state, hostVC: hostViewController)
        if style == .docked {
            // The docked sidebar reveals them on hover.
            controller.setCleanupButtonsVisible(false)
        }
        return controller
    }()

    /// Wraps the pinned tab controller so its height can be adjusted independently.
    private lazy var pinnedTabContainerView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()

    private var contentCancellables = Set<AnyCancellable>()
    private var pinnedTabsHeightConstraint: Constraint?
    private var headerSpacerHeightConstraint: Constraint?
    private var isContentActive = false
    private var lastPersistedFavoriteHeight: CGFloat?

    init(state: BrowserState, style: Style = .docked) {
        self.state = state
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        // Creating the list here would register a weak reference to a
        // deinitializing controller.
        if style == .floating, isTabListCreated {
            tabList.tearDown()
        }
    }

    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let stackView = NSStackView()
        // Retain the backing tree across switches. Toggling the parent layer
        // rebuilds and redraws every row even when the content is unchanged.
        stackView.wantsLayer = true
        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 0
        stackView.distribution = .fill
        view = stackView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lastPersistedFavoriteHeight = loadCachedFavoriteHeight()
        setupStackView()
    }

    private func setupStackView() {
        guard let stackView = view as? NSStackView else { return }
        // The pinned band carries its own gaps (see PinnedTabViewController),
        // so this spacer opens only while the band is empty: with the
        // header's 3 pt under its last row and the tab list's 2 pt row inset,
        // 3 pt here puts the first row 8 pt under that row.
        let initialPinnedHeight = state.isIncognito ? 0 : loadCachedFavoriteHeight()
        if style == .floating {
            if !state.isIncognito { addChild(pinnedTabViewController) }
            addChild(tabList)
        }
        let headerSpacer = NSView()
        headerSpacer.snp.makeConstraints { make in
            headerSpacerHeightConstraint = make.height.equalTo(initialPinnedHeight > 0 ? 0 : 3).constraint
        }
        stackView.addArrangedSubview(headerSpacer)

        // The pinned-tab (favorites) band is a per-profile feature with no
        // meaning in an incognito session, which has no favorites. Skip
        // mounting it entirely so the tab list and its "+ New Tab" row sit
        // directly below the address bar instead of under an empty reserved
        // band.
        if !state.isIncognito {
            pinnedTabViewController.enableContextMenuClickRouting()
            pinnedTabContainerView.addSubview(pinnedTabViewController.view)
            pinnedTabViewController.view.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
            stackView.addArrangedSubview(pinnedTabContainerView)
            pinnedTabContainerView.snp.makeConstraints { make in
                make.leading.trailing.equalToSuperview()
                pinnedTabsHeightConstraint = make.height.equalTo(initialPinnedHeight).constraint
            }
        }

        tabList.enableContextMenuClickRouting()
        stackView.addArrangedSubview(tabList.view)
        tabList.view.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }
        tabList.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        tabList.view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    // MARK: - Content

    /// Starts or stops the page following its Space's tabs and bookmarks.
    func setContentActive(_ active: Bool) {
        loadViewIfNeeded()
        guard active != isContentActive else { return }
        isContentActive = active

        contentCancellables.removeAll()
        // Incognito pages don't mount the pinned-tab band, so its controller
        // stays dormant and the height observation that drives the band's
        // layout is skipped.
        if !state.isIncognito {
            pinnedTabViewController.setActive(active)
        }
        tabList.setActive(active)

        guard active, !state.isIncognito else { return }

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
        guard style == .docked else { return Self.defaultFavoriteHeight }
        let cached = UserDefaults.standard.double(forKey: Self.pinnedHeightCacheKey)
        guard cached > 0 else { return Self.defaultFavoriteHeight }
        return CGFloat(cached)
    }

    private func persistFavoriteHeightIfNeeded(_ height: CGFloat, isDragging: Bool) {
        guard style == .docked, isDragging == false else { return }
        guard height >= Self.pinnedHeightPersistenceThreshold else { return }
        if let lastPersistedFavoriteHeight, abs(lastPersistedFavoriteHeight - height) < 0.5 {
            return
        }
        lastPersistedFavoriteHeight = height
        UserDefaults.standard.set(Double(height), forKey: Self.pinnedHeightCacheKey)
    }

    // MARK: - What the sidebar asks of its page

    var blankAreaContextMenu: NSMenu { tabList.blankAreaContextMenu }

    func setCleanupButtonsVisible(_ visible: Bool) {
        tabList.setCleanupButtonsVisible(visible)
    }

    /// Folders toggled in the other sidebar while this one was out of sight.
    func applyBookmarkExpandedFlags() {
        tabList.applyBookmarkExpandedFlags()
    }

    /// Takes the page's rows out of AppKit's hover and tooltip tracking
    /// while the create-Space form covers them.
    func setCreateSpaceOverlayInteractionSuppressed(_ suppressed: Bool) {
        if !state.isIncognito, pinnedTabViewController.isViewLoaded,
           pinnedTabViewController.view.superview != nil {
            pinnedTabViewController.setCreateSpaceOverlayInteractionSuppressed(suppressed)
        }
        tabList.setCreateSpaceOverlayInteractionSuppressed(suppressed)
    }

    /// See `SidebarTabListViewController.beginDraggingPaneAsTab(_:event:)`.
    func beginDraggingPaneAsTab(_ tab: Tab, event: NSEvent) -> Bool {
        tabList.beginDraggingPaneAsTab(tab, event: event)
    }

    /// See `SidebarTabListViewController.paneExitRect(for:)`.
    func paneExitRect(for tab: Tab) -> CGRect? {
        tabList.paneExitRect(for: tab)
    }

    /// See `SidebarTabListViewController.scrollOffset`.
    var tabListScrollOffset: NSPoint {
        get { tabList.scrollOffset }
        set { tabList.scrollOffset = newValue }
    }
}

// MARK: - SpaceSwitchBandSurface

extension SidebarSpacePageViewController: SpaceSwitchBandSurface {
    var spaceSwitchBandViews: [NSView] { [pinnedTabContainerView, tabList.view] }
    var spaceSwitchPinnedStrip: NSView { pinnedTabContainerView }
    var spaceSwitchBandContainer: NSView { view }

    /// Forms the pinned band and its height now, ahead of the debounced
    /// update that would otherwise land while the page is on its way in.
    func prepareContent(timing: SpaceSwitchTiming? = nil) {
        loadViewIfNeeded()
        setContentActive(state.layoutMode != .comfortable)
        timing?.mark("sidebar.content_activation.end")
        if !state.isIncognito {
            pinnedTabViewController.formRestoredContentNow()
            updateFavoriteHeight(pinnedTabViewController.contentHeight, isDragging: state.isDraggingTab)
        }
        timing?.mark("sidebar.pinned_items.end")
    }

    func prepareSpaceSwitchBand(timing: SpaceSwitchTiming? = nil) {
        timing?.mark("sidebar.content_activation.begin")
        prepareContent(timing: timing)
        tabList.prepareSpaceSwitchBand(timing: timing)
        view.layoutSubtreeIfNeeded()
        timing?.mark("sidebar.layout.end")
        view.displayIfNeeded()
        timing?.mark("sidebar.display.end")
    }

    func rampSpaceTint(fromHex: String?, toHex: String?, duration: TimeInterval) {
        sidebar?.rampSpaceTint(fromHex: fromHex, toHex: toHex, duration: duration)
    }

    /// A page paints nothing behind its rows.
    func setSpaceSwitchBackdropHidden(_ hidden: Bool) {}

    var spacesStripRowView: SpacesStripRowView? { sidebar?.spacesStripRowView }

    func handleSideButtonSpaceSwitch(_ event: NSEvent) -> Bool {
        sidebar?.handleSideButtonSpaceSwitch(event) ?? false
    }
}

/// Where a sidebar keeps its pages: each one added once, filling the
/// container, hidden unless shown.
///
/// A page stays in the window between its turns because that is what lets a
/// Space switch start on the next frame: its layers exist and its layout is
/// current, so showing it is a flag flip, where a view brought into the
/// window on the switch pays for its layer tree, its layout and the theme
/// rebinds of everything in it first.
final class SidebarPageContainerView: NSView {
    private struct Resident {
        let page: SidebarSpacePageViewController
        /// Follows the container; active while the page is shown.
        let trailing: NSLayoutConstraint
        /// Holds a width; active while the page is hidden.
        let heldWidth: NSLayoutConstraint
    }

    private var residents: [Resident] = []
    private var heldWidthSyncWorkItem: DispatchWorkItem?

    /// How firmly a page's trailing edge follows the container's, and a
    /// hidden one holds its width: above every default content preference,
    /// so a page with no demand of its own spans the container exactly, and
    /// short of required, so one whose content insists on more width
    /// overruns the container instead of contending with its frame.
    static let trailingPriority = NSLayoutConstraint.Priority(259)
    /// Quiet period after the container's last width change before the
    /// hidden pages take the new width.
    private static let heldWidthSyncDelay: TimeInterval = 0.2

    var pages: [SidebarSpacePageViewController] { residents.map(\.page) }

    /// Adds `page`, hidden. Only a shown page follows the container's width
    /// live. A hidden one holds its width and catches up once the container
    /// has stopped changing: AppKit lays out hidden views too, so with every
    /// page following, a divider drag would lay out every Space's rows on
    /// every frame.
    func host(_ page: SidebarSpacePageViewController) {
        guard resident(for: page) == nil else { return }
        let pageView = page.view
        pageView.removeFromSuperview()
        pageView.isHidden = true
        pageView.frame = bounds
        pageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pageView)
        let trailing = pageView.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = Self.trailingPriority
        let heldWidth = pageView.widthAnchor.constraint(equalToConstant: bounds.width)
        heldWidth.priority = Self.trailingPriority
        residents.append(Resident(page: page, trailing: trailing, heldWidth: heldWidth))
        NSLayoutConstraint.activate([
            pageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pageView.topAnchor.constraint(equalTo: topAnchor),
            pageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            heldWidth,
        ])
    }

    /// Shows a hosted `page` above the others. The reorder is a sort, not a
    /// re-add: re-adding takes the view out of the window and back, which is
    /// the cost keeping it here avoids.
    func show(_ page: SidebarSpacePageViewController) {
        host(page)
        guard let resident = resident(for: page) else { return }
        resident.heldWidth.isActive = false
        resident.trailing.isActive = true
        let pageView = page.view
        pageView.isHidden = false
        if subviews.last !== pageView {
            let shown = Unmanaged.passUnretained(pageView).toOpaque()
            sortSubviews({ a, b, context in
                if Unmanaged.passUnretained(a).toOpaque() == context { return .orderedDescending }
                if Unmanaged.passUnretained(b).toOpaque() == context { return .orderedAscending }
                return .orderedSame
            }, context: shown)
        }
    }

    func conceal(_ page: SidebarSpacePageViewController) {
        guard let resident = resident(for: page) else { return }
        page.view.isHidden = true
        resident.heldWidth.constant = bounds.width
        resident.trailing.isActive = false
        resident.heldWidth.isActive = true
    }

    func evict(_ page: SidebarSpacePageViewController) {
        guard let index = residents.firstIndex(where: { $0.page === page }) else { return }
        // The held width is the view's own constraint and would outlive the
        // removal, following the view wherever it goes next.
        let resident = residents.remove(at: index)
        resident.heldWidth.isActive = false
        let pageView = page.view
        pageView.removeFromSuperview()
        pageView.translatesAutoresizingMaskIntoConstraints = true
        pageView.isHidden = false
    }

    private func resident(for page: SidebarSpacePageViewController) -> Resident? {
        residents.first { $0.page === page }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        guard widthChanged else { return }
        heldWidthSyncWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.heldWidthSyncWorkItem = nil
            self?.syncHeldWidths()
        }
        heldWidthSyncWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.heldWidthSyncDelay, execute: workItem)
    }

    /// Brings every hidden page to the container's current width.
    private func syncHeldWidths() {
        let width = bounds.width
        for resident in residents
        where resident.heldWidth.isActive && resident.heldWidth.constant != width {
            resident.heldWidth.constant = width
        }
    }
}
