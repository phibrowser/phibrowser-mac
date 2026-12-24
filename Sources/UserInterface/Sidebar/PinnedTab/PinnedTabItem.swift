// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit
import SwiftUI

/// Round plate straddling a pinned cell's top-right corner, showing the
/// favicon of the Peek attached to that tab; hovering dims the favicon
/// behind a minus glyph and clicking closes the peek. Handles its own mouse
/// events (without calling super on mouseDown) so the cell's HoverableView
/// click action never fires for badge clicks.
///
/// It overhangs the cell rather than tucking inside it, so the peek reads as
/// something attached to the tab instead of drawn on it — which is also why
/// it hangs off `PinnedTabItem.view` and not the cell's HoverableView, whose
/// `clipsToBounds` would cut the overhang off.
private final class PinnedPeekBadgeView: NSView {
    /// Circle diameter, and how far it hangs past the cell's top and
    /// trailing edges.
    static let diameter: CGFloat = 21
    static let overhang: CGFloat = 3

    var onClose: (() -> Void)?
    var faviconImage: NSImage? {
        didSet { faviconView.image = faviconImage }
    }

    private let faviconView = NSImageView()
    private let minusView = NSImageView()
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHoverState() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        let plateShadow = NSShadow()
        plateShadow.shadowColor = NSColor.black.withAlphaComponent(0.14)
        plateShadow.shadowBlurRadius = 2
        plateShadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow = plateShadow
        updateBackground()

        faviconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(faviconView)
        faviconView.snp.makeConstraints { make in
            // Just inside the circle's inscribed square (~14.8pt at a 21pt
            // diameter) so the favicon reads as sitting on the plate rather
            // than pushing against its edge.
            make.edges.equalToSuperview().inset(4)
        }

        minusView.image = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)
        minusView.symbolConfiguration = .init(pointSize: 12, weight: .bold)
        minusView.contentTintColor = .labelColor
        minusView.isHidden = true
        addSubview(minusView)
        minusView.snp.makeConstraints { make in
            make.center.equalToSuperview()
        }

        toolTip = NSLocalizedString(
            "peek.pinnedTab.closePeekTooltip",
            value: "Close Peek",
            comment: "Pinned tab cell - Tooltip of the corner badge that closes the floating page preview opened from this pinned tab"
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        // Circle at whatever size the constraints settle on.
        layer?.cornerRadius = bounds.height / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        // Swallow deliberately: forwarding to super would walk the responder
        // chain into the cell's HoverableView and activate the pinned tab.
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClose?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    private func updateHoverState() {
        faviconView.alphaValue = isHovered ? 0.25 : 1
        minusView.isHidden = !isHovered
    }

    private func updateBackground() {
        // The selected-tab surface: white in light, translucent white in
        // dark — a plate that reads as raised above both the cell and the
        // sidebar, which `windowBackgroundColor` (flatly darker than the
        // sidebar in dark mode) does not.
        // Layers don't track appearance changes; resolve the dynamic color
        // under the current effective appearance before assigning.
        effectiveAppearance.performAsCurrentDrawingAppearance { [self] in
            layer?.backgroundColor = NSColor.sidebarTabSelected.cgColor
        }
    }
}

final class PinnedTabCardBackgroundView: HoverableView {
    var middleClickAction: ((NSEvent) -> Void)?

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2, let middleClickAction else {
            super.otherMouseDown(with: event)
            return
        }
        middleClickAction(event)
    }

    // A press beside the favicon hits this surface and starts a tab drag.
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Root view of a pinned cell. The peek badge straddles the cell's top-right
/// corner and so hangs outside these bounds, where AppKit's hit testing
/// stops — extend it to the overhanging subviews so the whole plate stays
/// clickable.
private final class PinnedItemRootView: PinnedGridItemView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        let local = convert(point, from: superview)
        for subview in subviews.reversed() where !subview.isHidden {
            if let hit = subview.hitTest(local) { return hit }
        }
        return nil
    }
}

class PinnedTabItem: NSCollectionViewItem, NSMenuDelegate {
    static var reuseIdentifier: NSUserInterfaceItemIdentifier { .init(rawValue: "\(Self.self)") }
    /// Identifier stamped on every visible sidebar pinned-grid item (solo
    /// tab or pinned split — see also `PinnedSplitItem`).
    static let accessibilityIdentifier = "sidebarPinnedTab"
    private static let faviconCornerRadius: CGFloat = 4
    private var gridStyle = PinnedTabGridStyle.standard
    private var unreadDotInset: CGFloat { gridStyle.isCompact ? 4 : 6 }
    private var iconImageView: TabFaviconImageView!
    private var backgroundView: PinnedTabCardBackgroundView!
    private var peekBadge: PinnedPeekBadgeView!
    // Created when first shown: most pins never show them, and every hosting
    // view in a window makes moving any other in or out of it slower.
    private var openIndicatorHost: TabDecorativeHostingView?
    private var discardedOutlineHost: TabDecorativeHostingView?
    private var statusBadgeHost: TabDecorativeHostingView?
    private var captureBadgeHost: TabRecordingIconHostingView?
    private var isStatusBadgeSuppressed = false
    private let unreadDot = SitePreviewUnreadDot()
    private let statusModel = TabStatusModel()
    private var tab: Tab?
    private weak var browserState: BrowserState?
    private var cancellables = Set<AnyCancellable>()
    /// Reset whenever the attached peek changes; feeds the badge favicon.
    private var peekFaviconCancellables = Set<AnyCancellable>()
    private var faviconLoadHandle: ProfileScopedFaviconLoadHandle?
    private let tabPreviewRegistration = TabPreviewRegistration()
    private var showsTabPreview = false
    private var isIconPopoverShown = false
    private var isSitePreviewPresented = false

    var itemClicked: ((Tab?, NSEvent.ModifierFlags) -> Void)?
    var itemMiddleClicked: ((Tab) -> Void)?
    var itemDoubleClicked: ((Tab?, NSEvent.ModifierFlags) -> Void)?
    // Shared context menu bound to the entire pinned item.
    /// An embedding surface supplies actions with its own explicit owner.
    var populateContextMenu: ((NSMenu) -> Void)?

    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }()

    override func loadView() {
        view = PinnedItemRootView()
        setupUI()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        itemMiddleClicked = nil
        populateContextMenu = nil
        cancellables.removeAll()
        peekFaviconCancellables.removeAll()
        faviconLoadHandle?.cancel()
        faviconLoadHandle = nil
        iconImageView.image = nil
        iconImageView.alphaValue = 1
        tabPreviewRegistration.invalidate()
        peekBadge.isHidden = true
        isIconPopoverShown = false
        updateHoverPinned()
        peekBadge.faviconImage = nil
        statusModel.prepareForReuse()
        updateStatusBadge(isSuppressed: false)
        openIndicatorHost?.isHidden = true
        openIndicatorHost?.alphaValue = 1
        captureBadgeHost?.isHidden = true
        unreadDot.bind(url: nil, browserState: nil)
        tab = nil
        browserState = nil
    }

    private func setupUI() {
        view.wantsLayer = true
        view.layer?.masksToBounds = false

        // Interactive background view.
        backgroundView = PinnedTabCardBackgroundView()
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerCurve = .continuous
        backgroundView.layer?.cornerRadius = 8
        backgroundView.backgroundColor  = .sidebarTabHovered
        backgroundView.hoveredColor = .sidebarTabHoveredColorEmphasized
        backgroundView.selectedColor = .sidebarTabSelected
        backgroundView.enableClickAnimation = true
        backgroundView.shouldClickOnMouseDown = { true }
        backgroundView.clickActionWithModifierFlags = { [weak self] modifierFlags in
            self?.tabPreviewRegistration.cancelForInteraction()
            self?.itemClicked?(self?.tab, modifierFlags)
        }
        backgroundView.middleClickAction = { [weak self] _ in
            guard let self else { return }
            guard let tab = self.tab, let action = self.itemMiddleClicked else { return }
            self.tabPreviewRegistration.cancelForInteraction()
            action(tab)
        }
        backgroundView.doubleClickAction = { [weak self] event in
            self?.tabPreviewRegistration.cancelForInteraction()
            self?.itemDoubleClicked?(self?.tab, event.modifierFlags)
        }
        backgroundView.hoverStateChanged = { [weak self] isHovered in
            self?.tabPreviewRegistration.setHovering(isHovered)
        }
        tabPreviewRegistration.onEligibilityChanged = { [weak self] isEligible in
            self?.showsTabPreview = isEligible
            self?.updateToolTip()
        }
        tabPreviewRegistration.onInteractivePresentationChange = { [weak self] isPresented in
            self?.isSitePreviewPresented = isPresented
            self?.updateHoverPinned()
        }
        
        // Favicon image view.
        iconImageView = TabFaviconImageView(
            model: statusModel,
            cornerRadius: Self.faviconCornerRadius
        )

        view.addSubview(backgroundView)
        backgroundView.addSubview(iconImageView)

        // Layout.
        backgroundView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        iconImageView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.size.equalTo(CGSize(
                width: gridStyle.faviconSize,
                height: gridStyle.faviconSize
            ))
        }

        // In the card's corner, clear of the favicon, whose own badges can be red.
        backgroundView.addSubview(unreadDot)
        unreadDot.snp.makeConstraints { make in
            make.trailing.bottom.equalToSuperview().inset(unreadDotInset)
            make.size.equalTo(SitePreviewUnreadDot.diameter)
        }

        // Peek badge: straddling the top-right corner, above everything
        // else. On `view`, not `backgroundView` — the latter clips.
        peekBadge = PinnedPeekBadgeView()
        peekBadge.isHidden = true
        peekBadge.onClose = { [weak self] in
            guard let self, let tab = self.tab else { return }
            self.browserState?.closePeek(forOpener: tab.guid)
        }
        view.addSubview(peekBadge)
        peekBadge.snp.makeConstraints { make in
            make.top.trailing.equalTo(backgroundView)
                .inset(-PinnedPeekBadgeView.overhang)
            make.size.equalTo(CGSize(width: PinnedPeekBadgeView.diameter,
                                     height: PinnedPeekBadgeView.diameter))
        }

        // Route right-click handling through the full item view.
        view.menu = contextMenu
    }

    private func installOpenIndicatorIfNeeded() {
        guard openIndicatorHost == nil else { return }
        let host = TabDecorativeHostingView(rootView: TabOpenIndicatorView())
        backgroundView.addSubview(host, positioned: .above, relativeTo: iconImageView)
        host.snp.makeConstraints { make in
            make.centerX.equalTo(iconImageView)
            make.top.equalTo(iconImageView.snp.bottom)
                .offset(TabOpenIndicatorMetrics.pinnedSpacing)
            make.size.equalTo(CGSize(
                width: TabOpenIndicatorMetrics.diameter,
                height: TabOpenIndicatorMetrics.diameter
            ))
        }
        openIndicatorHost = host
    }

    private func installDiscardedOutlineIfNeeded() {
        guard discardedOutlineHost == nil else { return }
        let host = TabDecorativeHostingView(rootView: discardedOutline)
        backgroundView.addSubview(host, positioned: .above, relativeTo: iconImageView)
        host.snp.makeConstraints { make in
            make.center.equalTo(iconImageView)
            make.size.equalTo(discardedOutlineSize)
        }
        discardedOutlineHost = host
    }

    private func installStatusBadgeIfNeeded() {
        guard statusBadgeHost == nil, !isStatusBadgeSuppressed,
              statusModel.cornerBadgeStatus != nil else { return }
        let host = TabDecorativeHostingView(
            rootView: TabCornerBadgeView(model: statusModel)
        )
        view.addSubview(host, positioned: .below, relativeTo: peekBadge)
        host.snp.makeConstraints { make in
            make.top.trailing.equalTo(backgroundView)
                .inset(-TabCornerBadgeMetrics.overhang)
            make.size.equalTo(CGSize(
                width: TabCornerBadgeMetrics.visualSize,
                height: TabCornerBadgeMetrics.visualSize
            ))
        }
        statusBadgeHost = host
    }

    private func updateCaptureBadge(isCapturing: Bool) {
        if captureBadgeHost == nil, isCapturing {
            let host = TabRecordingIconHostingView.combiningCaptureState { [weak self] in
                self?.tab.map { [$0] } ?? []
            }
            backgroundView.addSubview(host, positioned: .below, relativeTo: unreadDot)
            host.snp.makeConstraints { make in
                make.trailing.equalTo(iconImageView).offset(3)
                make.top.equalTo(iconImageView).offset(-3)
                make.size.equalTo(TabCaptureBadgeMetrics.recordingDotSize)
            }
            captureBadgeHost = host
        }
        captureBadgeHost?.showCaptureState(isCapturing)
    }

    private var discardedOutline: TabDiscardedFaviconOutline {
        TabDiscardedFaviconOutline(
            model: statusModel,
            faviconSize: gridStyle.faviconSize,
            faviconCornerRadius: Self.faviconCornerRadius
        )
    }

    private var discardedOutlineSize: CGSize {
        let side = TabCornerBadgeMetrics.discardedOutlineSize(
            for: gridStyle.faviconSize,
            cornerRadius: Self.faviconCornerRadius
        )
        return CGSize(width: side, height: side)
    }

    func applyGridStyle(_ style: PinnedTabGridStyle) {
        let isResized = gridStyle.isCompact != style.isCompact
        gridStyle = style
        guard isResized else { return }
        iconImageView.snp.updateConstraints { make in
            make.size.equalTo(CGSize(width: style.faviconSize, height: style.faviconSize))
        }
        unreadDot.snp.updateConstraints { make in
            make.trailing.bottom.equalToSuperview().inset(unreadDotInset)
        }
        discardedOutlineHost?.setThemedContent(discardedOutline)
        discardedOutlineHost?.snp.updateConstraints { make in
            make.size.equalTo(discardedOutlineSize)
        }
        // An emoji icon is drawn at the favicon's size.
        if tab?.customIcon != nil { setupFavicon() }
    }

    func configure(
        with tab: Tab,
        browserState: BrowserState?,
        gridStyle: PinnedTabGridStyle = .standard,
        themeProvider _: ThemeStateProvider
    ) {
        applyGridStyle(gridStyle)
        self.tab = tab
        self.browserState = browserState
        cancellables.removeAll()
        peekFaviconCancellables.removeAll()
        faviconLoadHandle?.cancel()
        faviconLoadHandle = nil
        statusModel.configure(with: tab, in: browserState)
        updateStatusBadge(isSuppressed: false)
        statusModel.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.installStatusBadgeIfNeeded() }
            .store(in: &cancellables)
        TabRecordingIconHostingView.captureStatePublisher(of: [tab])
            .sink { [weak self] in self?.updateCaptureBadge(isCapturing: $0) }
            .store(in: &cancellables)

        setupFavicon()
        updateReclaimedAppearance()
        unreadDot.bind(url: tab.pinnedUrl ?? tab.url, browserState: browserState)
        if let browserState {
            tabPreviewRegistration.configure(
                anchorView: view,
                target: .tab(tab),
                browserState: browserState,
                placement: .belowAttached
            )
        } else {
            tabPreviewRegistration.invalidate()
        }
        updateToolTip()

        // Expose to UI testing — the pinned grid is a collection view with no
        // stable query surface for the test reset to find and unpin items.
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityIdentifier(PinnedTabItem.accessibilityIdentifier)
        view.setAccessibilityLabel(tab.title)

        // Selection state is driven by the view controller.
        self.isSelected = tab.isActive
        // Library's menu reads the store for every Space, so it waits for `menuNeedsUpdate`.
        if let menu = view.menu, populateContextMenu == nil {
            tab.makeContextMenu(on: menu)
        }
        
        // The pin whose icon picker is open stays highlighted while the
        // `HoverShield` over the window holds every other hover.
        let center = NotificationCenter.default
        center.publisher(for: NSPopover.willShowNotification)
            .merge(with: center.publisher(for: NSPopover.willCloseNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tab] note in
                guard let self, let tab, let popover = note.object as? NSPopover,
                      popover === tab.iconPopover else { return }
                let isShowing = note.name == NSPopover.willShowNotification
                if !isShowing {
                    // Picks up a pointer resting on the pin first, so the
                    // highlight does not drop until the pointer next moves.
                    self.backgroundView.updateTrackingAreas()
                }
                self.isIconPopoverShown = isShowing
                self.updateHoverPinned()
            }
            .store(in: &cancellables)

        // `setupFavicon()` above already used the current values.
        tab.$liveFaviconData
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupFavicon()
            }
            .store(in: &cancellables)

        tab.$cachedFaviconData
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupFavicon()
            }
            .store(in: &cancellables)

        tab.$customIcon
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.setupFavicon() }
            .store(in: &cancellables)

        tab.$url
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupFavicon()
            }
            .store(in: &cancellables)
        
        tab.$title
            .combineLatest(tab.$url)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] title, url in
                guard let self else { return }
                self.updateToolTip()
            }
            .store(in: &cancellables)

        tab.$isActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isActive in
                self?.isSelected = isActive
            }
            .store(in: &cancellables)

        tab.$hasWebContent
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSelectedState()
            }
            .store(in: &cancellables)

        Publishers.CombineLatest3(
            tab.$isDiscarded,
            tab.$isUnloaded,
            TabFaviconPresentation.dimmingEnabledPublisher
        )
            .map { isDiscarded, isUnloaded, dimmingEnabled in
                TabFaviconPresentation.opacity(
                    isDiscarded: isDiscarded,
                    isUnloaded: isUnloaded,
                    dimmingEnabled: dimmingEnabled
                )
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateReclaimedAppearance()
            }
            .store(in: &cancellables)

        if let browserState {
            browserState.peekState.$peeksByOpener
                .receive(on: DispatchQueue.main)
                .sink { [weak self] peeksByOpener in
                    self?.updatePeekBadge(peeksByOpener: peeksByOpener)
                }
                .store(in: &cancellables)
        } else {
            updatePeekBadge(peeksByOpener: [:])
        }

    }

    /// Shows the corner badge when a live Peek belongs to this pinned
    /// tab's bound live tab (also while the peek is hidden behind another
    /// focused tab — the badge is what tells the user a peek is attached).
    private func updatePeekBadge(peeksByOpener: [Int: Tab]) {
        peekFaviconCancellables.removeAll()
        guard let tab, tab.isOpenned,
              let peekTab = peeksByOpener[tab.guid] else {
            peekBadge.isHidden = true
            peekBadge.faviconImage = nil
            updateStatusBadge(isSuppressed: false)
            return
        }
        peekBadge.isHidden = false
        updateStatusBadge(isSuppressed: true)
        peekTab.$liveFaviconData
            .combineLatest(peekTab.$cachedFaviconData)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] liveData, cachedData in
                if let data = liveData ?? cachedData, let image = NSImage(data: data) {
                    self?.peekBadge.faviconImage = image
                } else {
                    self?.peekBadge.faviconImage = NSImage(systemSymbolName: "globe",
                                                           accessibilityDescription: nil)
                }
            }
            .store(in: &peekFaviconCancellables)
    }

    
    override var isSelected: Bool {
        didSet {
            updateSelectedState()
        }
    }

    private func updateSelectedState() {
        backgroundView.isSelected = isSelected
        backgroundView.layer?.borderWidth = 0
        backgroundView.layer?.borderColor = NSColor.clear.cgColor
        let showsOpenIndicator = TabFaviconPresentation.showsOpenIndicator(
            isOpened: tab?.hasWebContent == true,
            isActive: isSelected
        )
        if showsOpenIndicator {
            installOpenIndicatorIfNeeded()
            updateReclaimedAppearance()
        }
        openIndicatorHost?.isHidden = !showsOpenIndicator
    }

    /// A discarded or unloaded tab gets a dashed outline and a dimmed open indicator.
    private func updateReclaimedAppearance() {
        let isDiscarded = tab?.isDiscarded == true
        let isUnloaded = tab?.isUnloaded == true
        openIndicatorHost?.alphaValue = TabFaviconPresentation.opacity(
            isDiscarded: isDiscarded,
            isUnloaded: isUnloaded
        )
        if TabFaviconPresentation.showsDashedOutline(isDiscarded: isDiscarded, isUnloaded: isUnloaded) {
            installDiscardedOutlineIfNeeded()
        }
    }

    private func updateStatusBadge(isSuppressed: Bool) {
        isStatusBadgeSuppressed = isSuppressed
        statusBadgeHost?.setThemedContent(
            TabCornerBadgeView(model: statusModel, isSuppressed: isSuppressed)
        )
        installStatusBadgeIfNeeded()
    }

    private func setupFavicon() {
        guard let tab = tab else { return }
        faviconLoadHandle?.cancel()
        faviconLoadHandle = nil
        self.isSelected = tab.isActive

        if let icon = tab.customIcon,
           let selection = IconPickerSelection.fromStorageValue(icon) {
            switch selection {
            case .phiIcon(let id):
                iconImageView.image = NSImage(named: NSImage.Name(PhiIconCatalog.canonicalId(for: id) ?? id))
            case .emoji(_, let value):
                let faviconSize = gridStyle.faviconSize
                let size = NSSize(width: faviconSize, height: faviconSize)
                iconImageView.image = NSImage(size: size, flipped: false) { rect in
                    // Emoji glyphs are larger than their point size, so fit the
                    // drawn glyph bounds rather than the font size.
                    let targetSide = faviconSize - 2
                    let probe = NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: targetSide)])
                    let probeBounds = probe.boundingRect(with: .zero, options: [.usesDeviceMetrics])
                    let probeSide = max(probeBounds.width, probeBounds.height)
                    let fontSize = probeSide > 0 ? targetSide * targetSide / probeSide : targetSide
                    let text = NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: fontSize)])
                    let glyphBounds = text.boundingRect(with: .zero, options: [.usesDeviceMetrics])
                    text.draw(with: NSRect(x: rect.midX - glyphBounds.midX,
                                           y: rect.midY - glyphBounds.midY,
                                           width: 0,
                                           height: 0),
                              options: [])
                    return true
                }
            }
            return
        }

        if let liveFaviconData = tab.liveFaviconData,
           let image = NSImage(data: liveFaviconData) {
            iconImageView.image = image
            return
        }

        let pageURLString = tab.isOpenned ? (tab.url ?? tab.pinnedUrl) : (tab.pinnedUrl ?? tab.url)
        let request = ProfileScopedFaviconRequest(
            profileId: tab.profileId,
            pageURLString: pageURLString,
            snapshotData: tab.cachedFaviconData
        )

        faviconLoadHandle = ProfileScopedFaviconRepository.shared.loadFavicon(for: request) { [weak self, weak tab] result in
            self?.iconImageView.image = result.image
            if result.source == .chromium, let data = result.data {
                tab?.updateProfileScopedFaviconData(
                    data,
                    sourceURLString: request.pageURLString
                )
            }
        }
    }

    private func updateHoverPinned() {
        backgroundView.isHoverPinned = isIconPopoverShown || isSitePreviewPresented
    }

    private func updateToolTip() {
        guard let tab, !showsTabPreview else {
            view.toolTip = nil
            return
        }
        view.toolTip = "\(tab.title)\n\(tab.url ?? "")"
    }

    func cancelTabPreviewForInteraction() {
        tabPreviewRegistration.cancelForInteraction()
    }

    private func setDefaultIcon() {
        if let defaultIcon = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            iconImageView.image = defaultIcon.withSymbolConfiguration(config)
        }
    }
    
    func menuNeedsUpdate(_ menu: NSMenu) {
        tabPreviewRegistration.cancelForInteraction()
        tab?.contextMenuAnchorView = view
        if let populateContextMenu { populateContextMenu(menu) }
        else { tab?.makeContextMenu(on: menu) }
    }
}
