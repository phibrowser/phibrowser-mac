// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import Lottie
import SnapKit
import SwiftUI

// MARK: - Base Cell View
class SidebarCellView: NSTableCellView {
    var cancellables = Set<AnyCancellable>()
    weak var item: SidebarItem?
    
    lazy var backgoundView: HoverableView = {
        let view = HoverableView()
        view.enableClickAnimation = false
        view.responseToClickAction = true
        view.shadow = selectedShadow
        return view
    }()
    
    lazy var selectedShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.15)
        shadow.shadowBlurRadius = 1
        shadow.shadowOffset = CGSizeMake(0, -1)
        return shadow
    }()
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        observeInterfaceTextSize()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        observeInterfaceTextSize()
    }

    private func observeInterfaceTextSize() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(interfaceTextSizeDidChange),
            name: InterfaceTextSize.didChangeNotification, object: nil)
    }

    @objc private func interfaceTextSizeDidChange() {
        applyInterfaceTextSize()
    }

    /// Reapplies text-size dependent fonts and metrics; called on every
    /// `InterfaceTextSize` change.
    func applyInterfaceTextSize() {}

    /// Leading inset and title gap for an icon of `iconSize` centered where a
    /// tab row's favicon is, so its title starts where a tab's title does.
    static func faviconColumnMetrics(iconSize: CGFloat) -> (leading: CGFloat, titleGap: CGFloat) {
        let slot = InterfaceTextSize.current.faviconSize(InterfaceTextSize.Base.Icon.favicon)
        let offset = (slot - iconSize) / 2
        return (6 + offset, 8 + offset)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        item = nil
    }

    /// Shows the row's hover-only controls for a touch, which has no hover.
    func setTouchRevealed(_ revealed: Bool) {}

    /// A new touch is starting in the sidebar. A row whose controls act on
    /// the press records here which of them were visible, so a tap on a
    /// hidden control's spot only reveals it.
    func touchWillBegin() {}

    func configure(with item: SidebarItem) {
        self.item = item
        configureAppearance()
    }
    
    func configureAppearance() {
        // Override in subclasses
    }
    
    override var draggingImageComponents: [NSDraggingImageComponent] {
        let targetView = backgoundView.superview != nil ? backgoundView : self
        
        guard let snapshot = createDraggingImage() else {
            return super.draggingImageComponents
        }
        
        let component = NSDraggingImageComponent(key: .icon)
        component.contents = snapshot
        // Use the subview's actual frame in the cell's coordinate space so the snap-back
        // animation targets the correct position. When targetView is self, origin is (0,0).
        let componentOrigin = targetView === self ? CGPoint.zero : targetView.frame.origin
        component.frame = CGRect(origin: componentOrigin, size: snapshot.size)
        
        return [component]
    }
    
    func createDraggingImage() -> NSImage? {
        let targetView = backgoundView.superview != nil ? backgoundView : self
        return targetView.createDraggingSnapshot()
    }
}

// MARK: - NSView Dragging Snapshot Extension
extension NSView {
    /// Creates a rounded snapshot of the view for dragging.
    /// - Parameter cornerRadius: Corner radius applied to the snapshot.
    /// - Returns: Snapshot image with rounded corners.
    func createDraggingSnapshot(cornerRadius: CGFloat = 8) -> NSImage? {
        let targetBounds = self.bounds
        
        guard targetBounds.width > 0 && targetBounds.height > 0 else {
            return nil
        }
        
        // Rasterize the current view into a bitmap first.
        guard let bitmapRep = self.bitmapImageRepForCachingDisplay(in: targetBounds) else {
            return nil
        }
        
        self.cacheDisplay(in: targetBounds, to: bitmapRep)
        
        // Draw into a rounded image canvas.
        let image = NSImage(size: targetBounds.size)
        image.addRepresentation(bitmapRep)
        
        // Clip to the rounded path before drawing the cached bitmap.
        let roundedImage = NSImage(size: targetBounds.size)
        roundedImage.lockFocus()
        
        let path = NSBezierPath(roundedRect: NSRect(origin: .zero, size: targetBounds.size),
                                 xRadius: cornerRadius,
                                 yRadius: cornerRadius)
        path.addClip()
        image.draw(in: NSRect(origin: .zero, size: targetBounds.size))
        
        roundedImage.unlockFocus()
         
        return roundedImage
    }
}

/// The pane count a named split shows in place of its favicons.
/// What a split shown as one tab shows in place of its panes.
struct SplitOneTabLook: Equatable {
    var title: String?
    var icon: String?
}

/// Leads a split shown as one tab: the split's icon when it has one, else
/// its pane count.
final class SplitPaneCountBadge: NSView {
    static var size: CGSize {
        let side = InterfaceTextSize.current.faviconSize(InterfaceTextSize.Base.Icon.favicon)
        return CGSize(width: side, height: side)
    }
    private static var iconSize: CGFloat { InterfaceTextSize.current.faviconSize(14) }
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private var iconSizeConstraint: Constraint?

    var count = 0 {
        didSet { label.stringValue = "\(count)" }
    }

    /// An IconPicker storage value.
    var icon: String? {
        didSet {
            guard icon != oldValue else { return }
            updateIcon()
        }
    }

    var showsIcon: Bool { !iconView.isHidden }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        label.textColor = .labelColor
        label.alignment = .center
        addSubview(label)
        label.snp.makeConstraints { make in
            make.center.equalToSuperview()
        }
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.isHidden = true
        addSubview(iconView)
        iconView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            iconSizeConstraint = make.size.equalTo(Self.iconSize).constraint
        }
        applyInterfaceTextSize()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyInterfaceTextSize),
            name: InterfaceTextSize.didChangeNotification, object: nil)
    }

    @objc private func applyInterfaceTextSize() {
        let textSize = InterfaceTextSize.current
        layer?.cornerRadius = 4 * Self.size.width / InterfaceTextSize.Base.Icon.favicon
        label.font = textSize.font(InterfaceTextSize.Base.Font.badge, weight: .semibold)
        iconSizeConstraint?.update(offset: Self.iconSize)
        updateIcon()
    }

    private func updateIcon() {
        let image = icon.flatMap { IconPickerSelection.fromStorageValue($0) }?.image(size: Self.iconSize)
        iconView.image = image
        iconView.isHidden = image == nil
        label.isHidden = image != nil
        needsDisplay = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = showsIcon ? nil : NSColor.quaternaryLabelColor.cgColor
        }
    }
}

final class TrailingFadeTextField: NSTextField {
    private static let fadeWidth: CGFloat = 10

    private let fadeMaskLayer = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        configureLabel()
        configureFadeMask()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLabel()
        configureFadeMask()
    }

    override func layout() {
        super.layout()
        updateFadeMask()
    }

    private func configureLabel() {
        isBordered = false
        isEditable = false
        isSelectable = false
        drawsBackground = false
        backgroundColor = .clear
        lineBreakMode = .byClipping
        maximumNumberOfLines = 1
        cell?.lineBreakMode = .byClipping
        cell?.truncatesLastVisibleLine = false
    }

    private func configureFadeMask() {
        wantsLayer = true
        fadeMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)
        fadeMaskLayer.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor
        ]
        layer?.mask = fadeMaskLayer
    }

    private func updateFadeMask() {
        guard bounds.width > 0, bounds.height > 0 else {
            layer?.mask = nil
            return
        }

        let opaqueEnd = max(0, (bounds.width - Self.fadeWidth) / bounds.width)
        fadeMaskLayer.frame = bounds
        fadeMaskLayer.locations = [
            0,
            NSNumber(value: Double(opaqueEnd)),
            1
        ]
        fadeMaskLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.mask = fadeMaskLayer
    }
}

// MARK: - Tab Hover Region

/// Transparent overlay that owns hover tracking for sidebar tabs.
/// NSHostingView sits underneath and does not reliably deliver parent tracking-area events,
/// so this view drives hover via its own tracking area while staying transparent to hit-testing
/// — clicks fall through to the SwiftUI buttons (close / mute) inside the hosting view.
/// Shared by ungrouped `SidebarTabCellView` and `TabGroupCellView` container hover.
final class SidebarTabHoverRegionView: NSView {
    var onHoverChanged: ((Bool) -> Void)?

    private var trackingArea: NSTrackingArea?

    // Pass clicks through to the views below. Manually forwarding via
    // `mouseDown(with:)` doesn't trigger SwiftUI's gesture system (the X
    // close button never fires), so let AppKit deliver events the normal way.
    // Hover detection still works because NSTrackingArea fires entered/exited
    // independent of hit testing.
    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        syncHoverStateForCurrentMouseLocation()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    private func syncHoverStateForCurrentMouseLocation() {
        guard let window else {
            onHoverChanged?(false)
            return
        }
        let screenPoint = NSEvent.mouseLocation
        let screenRect = CGRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1)
        let windowPoint = window.convertFromScreen(screenRect).origin
        let point = convert(windowPoint, from: nil)
        onHoverChanged?(bounds.contains(point))
    }
}

/// Clears tab hover when the cursor is in the trailing strip beside the split divider.
/// Transparent to hit-testing for the same reason as the hover region above.
private final class SidebarTabHoverDeadZoneView: NSView {
    var onEntered: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    // Same hit-transparent strategy as `SidebarTabHoverRegionView`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onEntered?()
    }
}

// MARK: - Tab Cell View (reused from existing)
/// A sidebar row whose icon a popover opened from its context menu points
/// at, such as the icon picker.
protocol SidebarIconAnchoring: NSView {
    var iconAnchorView: NSView? { get }
}

class SidebarTabCellView: SidebarCellView, TabPreviewInteractionCancelling, SidebarIconAnchoring {
    private var tabView: SideTabView!

    var iconAnchorView: NSView? { tabView?.faviconAnchorView }
    private let hoverRegionView = SidebarTabHoverRegionView()
    private let hoverDeadZoneView = SidebarTabHoverDeadZoneView()
    private let viewModel = TabViewModel()
    /// Feeds the trailing peek indicator's favicon while a Peek is attached
    /// to this row's tab.
    private let peekTabViewModel = TabViewModel()
    private let tabPreviewRegistration = TabPreviewRegistration()
    private weak var configuredTab: Tab?
    /// Resolving the preview target costs every row scrolled into view, so
    /// it waits for the first hover after the cell is reused.
    private var isTabPreviewConfigured = false
    private var activeSuppressed = false
    private var touchPressObserver: TouchPressObserver?
    private let titleEditor = InlineTitleEditor()
    weak var delegate: TabCellDelegate?


    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }
    
    override func prepareForReuse() {
        super.prepareForReuse()
        // Only cancel subscriptions and reset interaction state.
        // Visual state (title, favicon, etc.) is preserved until configure()
        // overwrites it, avoiding a blank-frame flicker between prepareForReuse
        // and the next render.
        viewModel.cancelSubscriptions()
        viewModel.setHoverSuppressed(false)
        viewModel.setActiveSuppressed(false, activeValue: false)
        viewModel.setHovered(false)
        viewModel.splitDropSide = nil
        viewModel.isTouchRevealed = false
        viewModel.isPressed = false
        // Peek attachment is tab identity, not preservable visual state — a
        // reused row must never show the previous tab's peek indicator.
        viewModel.showsPeek = false
        titleEditor.reset()
        peekTabViewModel.prepareForReuse()
        tabPreviewRegistration.invalidate()
        isTabPreviewConfigured = false
        configuredTab = nil
        activeSuppressed = false
    }

    /// Cancel Combine subscriptions without resetting visual state.
    /// Used before reloadData to prevent orphan events while keeping
    /// the current frame on screen (avoids blank-frame flicker).
    func invalidateSubscriptions() {
        viewModel.cancelSubscriptions()
        peekTabViewModel.cancelSubscriptions()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func setHoverSuppressed(_ suppressed: Bool) {
        viewModel.setHoverSuppressed(suppressed)
        if suppressed {
            tabPreviewRegistration.setHovering(false)
        }
    }

    func setHovered(_ hovered: Bool) {
        viewModel.setHovered(hovered)
        if hovered, !isTabPreviewConfigured {
            configureTabPreview()
        }
        tabPreviewRegistration.setHovering(hovered && !viewModel.isHoverSuppressed)
    }

    func setSplitDropTargetHighlighted(_ side: TabSplitDropSide?) {
        viewModel.splitDropSide = side
        if side != nil {
            tabPreviewRegistration.cancelForInteraction()
        }
    }

    override func setTouchRevealed(_ revealed: Bool) {
        viewModel.isTouchRevealed = revealed
    }

    func cancelTabPreviewForInteraction() {
        tabPreviewRegistration.cancelForInteraction()
    }

    func setActiveSuppressed(_ suppressed: Bool) {
        activeSuppressed = suppressed
        viewModel.setActiveSuppressed(suppressed, activeValue: configuredTab?.isActive ?? false)
    }
    
    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false
        tabView = SideTabView(
            model: viewModel,
            peekModel: peekTabViewModel,
            onClose: { [weak self] in
                self?.closeButtonTapped()
            },
            onClosePeek: { [weak self] in
                self?.closePeekTapped()
            }
        )
        tabView.frame = bounds
        tabView.autoresizingMask = [.width, .height]
        addSubview(tabView)
        tabView.titleEditor = titleEditor.field

        tabPreviewRegistration.onEligibilityChanged = { [weak self] isEligible in
            self?.viewModel.showsTabPreview = isEligible
        }

        hoverRegionView.onHoverChanged = { [weak self] isHovered in
            self?.setHovered(isHovered)
        }
        addSubview(hoverRegionView)
        hoverRegionView.snp.makeConstraints { make in
            make.leading.top.bottom.equalToSuperview()
            make.trailing.equalToSuperview().inset(SideTabView.trailingHoverDeadZoneWidth)
        }

        hoverDeadZoneView.onEntered = { [weak self] in
            self?.setHovered(false)
        }
        addSubview(hoverDeadZoneView)
        hoverDeadZoneView.snp.makeConstraints { make in
            make.top.bottom.trailing.equalToSuperview()
            make.width.equalTo(SideTabView.trailingHoverDeadZoneWidth)
        }

        setupPressAnimation()
    }
    
    // MARK: - Press Animation
    
    private func setupPressAnimation() {
        let press = NSPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = 5
        // Don't delay events — let them reach the row's buttons simultaneously
        press.delaysPrimaryMouseButtonEvents = false
        // macOS 27 defaults to direct touches; a zero-duration press would claim
        // touch-down ahead of the row's click emulation and sidebar scrolling.
        press.allowedTouchTypes = []
        addGestureRecognizer(press)
        touchPressObserver = TouchPressObserver(view: self) { [weak self] pressed in
            self?.viewModel.isPressed = pressed
        }
    }
    
    @objc private func handlePress(_ recognizer: NSPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            viewModel.isPressed = true
        case .ended, .cancelled, .failed:
            viewModel.isPressed = false
        default:
            break
        }
    }

    private func closeButtonTapped() {
        guard let tab = item as? Tab else { return }
        tabPreviewRegistration.cancelForInteraction()
        delegate?.tabCellDidRequestClose(tab)
    }

    private func closePeekTapped() {
        guard let tab = item as? Tab else { return }
        BrowserWindowControllersManager.shared
            .controller(for: tab.windowId)?.browserState
            .closePeek(forOpener: tab.guid)
    }

    override func configureAppearance() {
        guard let tab = item as? Tab else { return }
        configuredTab = tab
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()

        let state = BrowserWindowControllersManager.shared
            .controller(for: tab.windowId)?.browserState
        viewModel.configure(with: tab, in: state)
        // A cell reconfigured in place keeps a registration that may be
        // showing a preview; rebind it as before.
        if isTabPreviewConfigured {
            configureTabPreview()
        }
        viewModel.setActiveSuppressed(activeSuppressed, activeValue: tab.isActive)
        // A tab that stops being active, for example when a link opens a new
        // tab, drops its touch reveal: the finger has moved on to the page.
        tab.$isActive
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.viewModel.isTouchRevealed = false
            }
            .store(in: &cancellables)
        viewModel.onToggleMute = { [weak tab] in
            guard let tab else { return }
            tab.toggleAudioMuted()
        }
        titleEditor.bind(tab, in: state, host: tabView) { [weak self] isEditing in
            guard let self else { return }
            if isEditing {
                self.tabPreviewRegistration.cancelForInteraction()
            }
            self.viewModel.isEditingTitle = isEditing
        }

        if let state {
            state.peekState.$peeksByOpener
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab, weak state] peeksByOpener in
                    guard let self, let tab else { return }
                    self.updatePeekIndicator(peekTab: peeksByOpener[tab.guid],
                                             browserState: state)
                }
                .store(in: &cancellables)
        } else {
            updatePeekIndicator(peekTab: nil, browserState: nil)
        }
    }

    private func configureTabPreview() {
        guard let tab = configuredTab,
              let state = BrowserWindowControllersManager.shared
                .controller(for: tab.windowId)?.browserState else {
            tabPreviewRegistration.invalidate()
            return
        }
        isTabPreviewConfigured = true
        tabPreviewRegistration.configure(
            anchorView: self,
            target: .tab(tab),
            browserState: state,
            placement: .rightTopAttached,
            anchorRectProvider: { [weak tab] view in
                SideTabView.rowRect(in: view.bounds, isInGroup: tab?.groupToken != nil)
            }
        )
    }

    /// Shows the trailing peek indicator when a live Peek belongs to this
    /// row's tab (also while the peek is hidden behind another focused tab —
    /// the icon is what tells the user a peek is attached).
    private func updatePeekIndicator(peekTab: Tab?, browserState: BrowserState?) {
        peekTabViewModel.prepareForReuse()
        if let peekTab {
            peekTabViewModel.configure(with: peekTab, in: browserState)
        }
        viewModel.showsPeek = peekTab != nil
    }
}

// MARK: - Split Cell View
/// Sidebar row representing a non-pinned split as a single merged cell.
/// One segment per pane (two to `SplitGroup.maxPaneCount`) stands
/// side-by-side inside one rounded background, separated by thin seams;
/// each segment shows its favicon, title, and an x close button that
/// appears on cell hover. The whole cell becomes the solid selected pill
/// when any pane's tab is focused; otherwise it stays at the cell-level
/// hover tint.
class SidebarSplitCellView: SidebarCellView, TabPreviewInteractionCancelling, SidebarIconAnchoring {
    private static let baseFaviconSize = InterfaceTextSize.Base.Icon.favicon
    private static let baseFaviconCornerRadius: CGFloat = 3
    private static var faviconSize: CGFloat { InterfaceTextSize.current.faviconSize(baseFaviconSize) }
    private static var faviconCornerRadius: CGFloat { baseFaviconCornerRadius * faviconSize / baseFaviconSize }
    private static var discardedOutlineSize: CGFloat {
        TabCornerBadgeMetrics.discardedOutlineSize(for: faviconSize, cornerRadius: faviconCornerRadius)
    }
    private static let closeButtonSize: CGFloat = 24
    private static let titleTrailingSpacing: CGFloat = 5
    /// The first segment is already inset 2 points from the row
    /// background, so 4 points aligns its favicon at the normal tab's
    /// 6-point leading edge.
    private static let firstIconLeadingSpacing: CGFloat = 4
    /// Keep extra breathing room between a divider and the next favicon.
    private static let dividedIconLeadingSpacing: CGFloat = 8
    /// Gap between neighbouring segments; the divider seam sits in it.
    private static let segmentSpacing: CGFloat = 2

    /// Views of one pane segment. Segments are created on demand (at most
    /// `SplitGroup.maxPaneCount`) and shown or hidden to match the
    /// configured pane count, so a reused cell never rebuilds its tree.
    @MainActor
    private final class PaneSegment {
        let pane = HoverableView()
        let statusModel = TabStatusModel()
        let iconView: TabFaviconImageView
        let discardedOutlineHost: TabDecorativeHostingView
        let titleLabel = TrailingFadeTextField()
        let closeHost: ZeroSafeAreaHostingView<AnyView>
        let muteHost: ZeroSafeAreaHostingView<AnyView>
        /// Recording badge overlaid on the favicon. Mirrors the corner
        /// badge `UnifiedTabFaviconView` draws on a normal tab so a split
        /// pane using the microphone / camera / screen share reads the same.
        let recordingHost: TabRecordingIconHostingView
        var muteWidth: Constraint?
        var iconSize: Constraint?
        var discardedOutlineSize: Constraint?
        var titlePaneTrailing: Constraint?
        var titleCloseTrailing: Constraint?
        var faviconHandle: ProfileScopedFaviconLoadHandle?
        weak var tab: Tab?
        /// The symbol the close button shows while it drops the pane out of
        /// the split instead of closing it; nil for the plain close button.
        private(set) var dropSymbol: String?
        private let closeTapped: () -> Void
        private let themeObserver: ThemeObserver

        init(faviconCornerRadius: CGFloat,
             faviconSize: CGFloat,
             closeTapped: @escaping () -> Void,
             themeObserver: ThemeObserver) {
            self.closeTapped = closeTapped
            self.themeObserver = themeObserver
            iconView = TabFaviconImageView(model: statusModel, cornerRadius: faviconCornerRadius)
            discardedOutlineHost = TabDecorativeHostingView(
                rootView: TabDiscardedFaviconOutline(
                    model: statusModel,
                    faviconSize: faviconSize,
                    faviconCornerRadius: faviconCornerRadius,
                    scalesWithTextSize: true
                )
            )
            // Match normal-tab close buttons (24x24 with rounded hover fill)
            // by reusing `UnifiedTabCloseButton`. Hosted inside the segment
            // so the SwiftUI button receives its own hover events.
            closeHost = ZeroSafeAreaHostingView(rootView: Self.closeButton(
                dropSymbol: nil, action: closeTapped, themeObserver: themeObserver))
            closeHost.isHidden = true
            // Mute toggle. Hidden + zero width by default so the title fills
            // the same space when no audio is present; shown with 20pt
            // width when the pane's tab is audible or muted.
            muteHost = ZeroSafeAreaHostingView(rootView: AnyView(EmptyView()))
            muteHost.isHidden = true
            // Capture badges (mic/camera, presenting, mirrored). Visibility
            // and content are refreshed in `updateCaptureBadges`.
            recordingHost = TabRecordingIconHostingView {
                AnyView(EmptyView())
            }
            recordingHost.isHidden = true
        }

        func prepareForReuse() {
            faviconHandle?.cancel()
            faviconHandle = nil
            iconView.image = nil
            iconView.alphaValue = 1
            statusModel.prepareForReuse()
            titleLabel.stringValue = ""
            titleLabel.toolTip = nil
            closeHost.isHidden = true
            muteHost.isHidden = true
            recordingHost.isHidden = true
            muteWidth?.update(offset: 0)
            setDropSymbol(nil)
            tab = nil
        }

        /// Shows the close button as the drop button (`dropSymbol`), or as
        /// the plain close button for nil. The view keeps its type either
        /// way, so a button under the pointer keeps its hover fill when ⌥
        /// goes down or up.
        func setDropSymbol(_ dropSymbol: String?) {
            guard dropSymbol != self.dropSymbol else { return }
            self.dropSymbol = dropSymbol
            closeHost.rootView = Self.closeButton(dropSymbol: dropSymbol, action: closeTapped,
                                                  themeObserver: themeObserver)
        }

        private static func closeButton(dropSymbol: String?,
                                        action: @escaping () -> Void,
                                        themeObserver: ThemeObserver) -> AnyView {
            let label = dropSymbol == nil
                ? NSLocalizedString("sidebar.splitTab.closePaneButtonAccessibilityLabel", value: "Close Tab",
                                    comment: "Sidebar split tab - Accessibility label for the button that closes one pane of the split")
                : NSLocalizedString("sidebar.splitTab.removePaneButtonAccessibilityLabel", value: "Remove from Split",
                                    comment: "Sidebar split tab - Accessibility label for the button shown while Option is held, which takes one pane out of the split and keeps it open as a normal tab")
            return AnyView(
                UnifiedTabCloseButton(systemImage: dropSymbol ?? "xmark", shrinksToFit: true, action: action)
                    .accessibilityLabel(Text(label))
                    .phiThemeObserver(themeObserver)
            )
        }
    }

    private let outerBackground = HoverableView()
    /// Stands in for the panes while the split has a name or its name field
    /// is open: the pane count, then the name.
    private let nameView = HoverableView()
    private let paneCountBadge = SplitPaneCountBadge()
    private var paneCountBadgeSize: Constraint?
    private let nameLabel = TrailingFadeTextField()
    private lazy var nameCloseHost = ZeroSafeAreaHostingView(rootView: AnyView(
        UnifiedTabCloseButton(systemImage: "xmark", shrinksToFit: true) { [weak self] in
            self?.closeNamedSplit()
        }
        .accessibilityLabel(Text(NSLocalizedString(
            "sidebar.splitTab.closeSplitButtonAccessibilityLabel", value: "Close Split",
            comment: "Sidebar split tab - Accessibility label for the button that closes every pane of a named split")))
        .phiThemeObserver(themeObserver)
    ))
    private var nameLabelPaneTrailing: Constraint?
    private var nameLabelCloseTrailing: Constraint?
    private let nameEditor = InlineTitleEditor()
    /// The name shown while the split shows as one tab, nil otherwise.
    private var splitTitle: String?
    private var isEditingName = false
    private var showsName: Bool { splitTitle != nil || isEditingName }
    private var segments: [PaneSegment] = []
    /// Seams drawn in the gap between neighbouring segments so the split
    /// always reads as grouped tabs. Mirrors `splitDividerView` in the
    /// horizontal strip. `dividers[i]` sits after `segments[i]`.
    private var dividers: [NSView] = []
    private var statusBadgeHost: TabDecorativeHostingView?
    private var configuredPaneCount = 0
    private var configuredSplitId: String?
    /// Slot where a dragged tab would join as a new pane, nil while no such
    /// drop hovers the row. The placeholder stands in that slot.
    private var paneDropSlot: Int?
    /// The pane narrowing out of the row while it leaves the split, nil
    /// otherwise (`animatePaneLeaving(at:)`).
    private var leavingPaneIndex: Int?
    private var paneLeaveRun = 0
    /// The leaving pane's width, from where it starts, and the gap it gives
    /// up. `animatePaneLeaving(at:)` takes both to 0.
    private var leavingPaneStartWidth: CGFloat = 0
    private var paneLeaveConstraints: [NSLayoutConstraint] = []
    /// How long a leaving pane takes to narrow out, about as long as the
    /// tab list takes to fade the departed tab's own row in.
    static let paneLeaveDuration: TimeInterval = 0.2
    private let paneDropPlaceholder = TabDecorativeHostingView(
        rootView: TabSplitDropPlaceholder(cornerRadius: 6))
    private let splitTabPreviewRegistration = SplitTabPreviewRegistration()
    private var showsSplitTabPreview = false
    private var themeObserver = ThemeObserver.shared
    /// Owning window's BrowserState. Lets the cell re-resolve the pane
    /// order after Chromium reorders the strip (e.g. via the "Reverse
    /// Panes" / "Move Pane" context-menu actions or a drag) — the
    /// `SplitSidebarItem.id` is keyed on the SplitGroup alone so the diff
    /// path treats a strip reorder as a no-op, but the underlying
    /// `normalTabs` adjacency tells us which pane is now where.
    weak var browserState: BrowserState?
    private var hoverTrackingArea: NSTrackingArea?
    private var isCellHovered = false {
        didSet {
            guard oldValue != isCellHovered else { return }
            if isCellHovered {
                startFollowingOptionKey()
            } else {
                stopFollowingOptionKey()
            }
            updateHoverChrome()
        }
    }
    private var isTouchRevealed = false {
        didSet {
            guard oldValue != isTouchRevealed else { return }
            updateHoverChrome()
        }
    }
    private var isHoverSuppressed = false
    /// ⌥ is down while the pointer is on the row. The panes' close buttons
    /// then take their pane out of the split instead of closing it
    /// (`BrowserState.removeTabFromSplit(tabId:)`).
    private var isOptionKeyDown = false {
        didSet {
            guard oldValue != isOptionKeyDown else { return }
            updateHoverChrome()
        }
    }
    private var modifierFlagsMonitor: Any?
    /// Controller that owns the outline view. Routed through so a click
    /// on any segment triggers the same selection flow as a normal tab
    /// click (clears group overview, updates lastSelectedItem, etc.).
    weak var owner: SidebarTabListItemOwner?

    /// Segments currently bound to a pane, in on-screen order.
    private var visibleSegments: ArraySlice<PaneSegment> {
        segments.prefix(configuredPaneCount)
    }

    /// The icon of a split shown as one tab, else its first pane's favicon,
    /// where an icon would show.
    var iconAnchorView: NSView? {
        showsName ? paneCountBadge : visibleSegments.first?.iconView
    }

    private var configuredPanes: [Tab] {
        visibleSegments.compactMap(\.tab)
    }

    private let isInGroup: Bool
    private var nameEditorHeight: Constraint?

    init(frame frameRect: NSRect = .zero, isInGroup: Bool = false) {
        self.isInGroup = isInGroup
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        isInGroup = false
        super.init(coder: coder)
        setupViews()
    }

    override func applyInterfaceTextSize() {
        let size = InterfaceTextSize.current
        let font = size.font(InterfaceTextSize.Base.Font.title)
        nameLabel.font = font
        nameEditorHeight?.update(offset: size.rowHeight(InterfaceTextSize.Base.Height.inlineRenameField))
        paneCountBadgeSize?.update(offset: SplitPaneCountBadge.size.width)
        for segment in segments {
            segment.titleLabel.font = font
            segment.iconView.cornerRadius = Self.faviconCornerRadius
            segment.iconSize?.update(offset: Self.faviconSize)
            segment.discardedOutlineSize?.update(offset: Self.discardedOutlineSize)
            if let tab = segment.tab {
                refreshFavicon(segment: segment, for: tab)
            }
        }
        needsLayout = true
    }

    func handledPaneClick(onMouseDown event: NSEvent) -> Bool {
        nameView.handledClick(onMouseDown: event)
            || visibleSegments.contains { $0.pane.handledClick(onMouseDown: event) }
    }

    @discardableResult
    func handleDoubleClick(with event: NSEvent) -> Bool {
        if showsName {
            guard !isEditingName, nameCloseHost.isHidden
                    || !nameCloseHost.bounds.contains(nameCloseHost.convert(event.locationInWindow, from: nil))
            else { return false }
            return nameView.handleDoubleClick(with: event)
        }
        // Functional controls retain their own actions, including double-clicks.
        for segment in visibleSegments {
            for control in [segment.closeHost, segment.muteHost] where !control.isHidden {
                if control.bounds.contains(control.convert(event.locationInWindow, from: nil)) {
                    return false
                }
            }
        }
        for segment in visibleSegments {
            if segment.pane.bounds.contains(segment.pane.convert(event.locationInWindow, from: nil)) {
                return segment.pane.handleDoubleClick(with: event)
            }
        }
        return false
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        for segment in segments {
            segment.prepareForReuse()
        }
        toolTip = nil
        configuredSplitId = nil
        nameEditor.reset()
        splitTitle = nil
        paneCountBadge.icon = nil
        nameLabel.stringValue = ""
        endPaneLeaving()
        setPaneDropSlotHighlighted(nil)
        splitTabPreviewRegistration.invalidate()
        outerBackground.isSelected = false
        isCellHovered = false
        isTouchRevealed = false
        setCloseButtonSpaceReserved(false)
    }

    private func setupViews() {
        themeObserver = ThemeObserver(themeSource: themeStateProvider)
        outerBackground.backgroundColor = .clear
        outerBackground.hoveredColor = NSColor(resource: .sidebarTabHovered)
        outerBackground.selectedColor = NSColor(resource: .sidebarTabSelected)
        outerBackground.enableClickAnimation = false
        outerBackground.responseToClickAction = false
        outerBackground.layer?.cornerRadius = 8
        outerBackground.layer?.cornerCurve = .continuous
        splitTabPreviewRegistration.onEligibilityChanged = { [weak self] isEligible in
            self?.showsSplitTabPreview = isEligible
            self?.updatePaneToolTips()
        }
        addSubview(outerBackground)
        _ = outerBackground.phi.subscribe { [weak self] _, _ in
            self?.updateSelected()
        }
        outerBackground.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(SideTabView.rowInsets(isInGroup: isInGroup))
        }
        setupNameView()
    }

    private func setupNameView() {
        nameView.backgroundColor = .clear
        nameView.hoveredColor = .clear
        nameView.selectedColor = .clear
        nameView.enableClickAnimation = false
        nameView.responseToClickAction = true
        nameView.isHidden = true
        nameView.shouldClickOnMouseDown = { [weak self] in
            self?.browserState?.multiSelection.isActive != true
        }
        nameView.clickAction = { [weak self] in
            guard let self else { return }
            self.handlePaneClick(index: self.focusedPaneIndex)
        }
        nameView.doubleClickAction = { [weak self] event in
            self?.handleNameDoubleClick(event: event)
        }
        outerBackground.addSubview(nameView)
        nameView.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(2)
        }

        nameView.addSubview(paneCountBadge)
        paneCountBadge.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.leading.equalToSuperview().offset(Self.firstIconLeadingSpacing)
            paneCountBadgeSize = make.size.equalTo(SplitPaneCountBadge.size).constraint
        }

        nameCloseHost.isHidden = true
        nameView.addSubview(nameCloseHost)
        nameCloseHost.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.trailing.equalToSuperview().offset(-2)
            make.size.equalTo(CGSize(width: Self.closeButtonSize, height: Self.closeButtonSize))
        }

        nameLabel.font = InterfaceTextSize.current.font(InterfaceTextSize.Base.Font.title)
        nameLabel.phi.setTextColor(.textPrimary)
        nameLabel.lineBreakMode = .byClipping
        nameLabel.maximumNumberOfLines = 1
        nameLabel.cell?.lineBreakMode = .byClipping
        nameLabel.cell?.truncatesLastVisibleLine = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameView.addSubview(nameLabel)
        nameLabel.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.leading.equalTo(paneCountBadge.snp.trailing).offset(6)
            nameLabelPaneTrailing = make.trailing.equalToSuperview()
                .offset(-Self.titleTrailingSpacing).priority(.medium).constraint
            nameLabelCloseTrailing = make.trailing.equalTo(nameCloseHost.snp.leading)
                .offset(-Self.titleTrailingSpacing).priority(.medium).constraint
        }
        nameLabelCloseTrailing?.deactivate()

        let field = nameEditor.field
        nameView.addSubview(field)
        field.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            nameEditorHeight = make.height.equalTo(InterfaceTextSize.current.rowHeight(InterfaceTextSize.Base.Height.inlineRenameField)).constraint
            make.leading.equalTo(nameLabel)
            make.trailing.equalToSuperview().offset(-Self.titleTrailingSpacing)
        }
    }

    private var focusedPaneIndex: Int {
        visibleSegments.firstIndex { $0.tab?.isActive == true } ?? 0
    }

    /// Shows the icon and name in place of the panes while the split has
    /// either or its name field is open.
    private func updateNameMode() {
        let wasShowingName = !nameView.isHidden
        nameView.isHidden = !showsName
        nameLabel.stringValue = splitTitle ?? ""
        nameLabel.toolTip = showsSplitTabPreview ? nil : splitTitle
        nameLabel.isHidden = isEditingName
        nameEditor.field.isHidden = !isEditingName
        paneCountBadge.count = configuredPaneCount
        if wasShowingName != showsName, configuredPaneCount > 0 {
            layoutPaneColumns()
        }
        updateHoverChrome()
    }

    private func handleNameDoubleClick(event: NSEvent) {
        cancelTabPreviewForInteraction()
        guard let splitId = configuredSplitId,
              splitState?.closeNamedSplitOnDoubleClick(splitId, modifierFlags: event.modifierFlags) != true
        else { return }
        beginNameEditingOnDoubleClick(event)
    }

    /// Opens the split's name field for a plain double-click.
    @discardableResult
    private func beginNameEditingOnDoubleClick(_ event: NSEvent) -> Bool {
        guard PhiPreferences.GeneralSettings.doubleClickToRenameTabs.loadValue(),
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              let state = splitState, let splitId = configuredSplitId,
              state.canRenameSplit(splitId) else { return false }
        state.beginSplitTitleEditing(splitId)
        return true
    }

    private func closeNamedSplit() {
        cancelTabPreviewForInteraction()
        guard let splitId = configuredSplitId else { return }
        splitState?.closeSplit(splitId)
    }

    private func bindName(of splitId: String, in state: BrowserState) {
        state.$splits
            .map { splits -> SplitOneTabLook in
                let group = splits.first { $0.id == splitId }
                return SplitOneTabLook(title: group?.oneTabTitle, icon: group?.icon)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] look in
                self?.splitTitle = look.title
                self?.paneCountBadge.icon = look.icon
                self?.updateNameMode()
            }
            .store(in: &cancellables)
        nameEditor.bind(.split(splitId, in: state), host: nameView) { [weak self] isEditing in
            guard let self else { return }
            if isEditing {
                self.cancelTabPreviewForInteraction()
            }
            self.isEditingName = isEditing
            self.updateNameMode()
        }
    }

    /// Returns the segment for pane `index`, creating it (and its divider)
    /// on first use. Segments stay in the view tree across reuse.
    private func segment(at index: Int) -> PaneSegment {
        while segments.count <= index {
            let segmentIndex = segments.count
            let segment = PaneSegment(
                faviconCornerRadius: Self.baseFaviconCornerRadius,
                faviconSize: Self.baseFaviconSize,
                closeTapped: { [weak self] in self?.closeTapped(index: segmentIndex) },
                themeObserver: themeObserver
            )
            segment.iconView.cornerRadius = Self.faviconCornerRadius
            configureSegment(segment, index: segmentIndex)
            outerBackground.addSubview(segment.pane)
            segments.append(segment)
            if segmentIndex > 0 {
                let divider = NSView()
                divider.wantsLayer = true
                divider.phiLayer?.setBackgroundColor(ThemedColor.separator)
                outerBackground.addSubview(divider)
                dividers.append(divider)
            }
        }
        return segments[index]
    }

    private func configureSegment(_ segment: PaneSegment, index: Int) {
        let pane = segment.pane
        // Selection is owned by the outer background — the whole cell
        // becomes the white pill when any pane is active, not just the
        // active segment. Leave the segment's own background tints clear
        // so the outer chrome shows through.
        pane.backgroundColor = .clear
        pane.hoveredColor = .clear
        pane.selectedColor = .clear
        pane.enableClickAnimation = false
        pane.responseToClickAction = true
        pane.layer?.cornerRadius = 6
        pane.layer?.cornerCurve = .continuous
        pane.layer?.masksToBounds = false
        pane.shouldClickOnMouseDown = { [weak self] in
            self?.browserState?.multiSelection.isActive != true
        }
        pane.clickAction = { [weak self] in
            self?.handlePaneClick(index: index)
        }
        pane.doubleClickAction = { [weak self] event in
            self?.handlePaneDoubleClick(index: index, event: event)
        }
        // Long titles must defer to the segment's geometric width — without
        // lowering compression resistance, NSTextField's intrinsic width
        // pulls the segment wider than its equal share and the trailing
        // segments shift out of the cell entirely.
        segment.titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        segment.titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pane.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let icon = segment.iconView
        pane.addSubview(icon)
        icon.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.leading.equalToSuperview()
                .offset(index == 0 ? Self.firstIconLeadingSpacing : Self.dividedIconLeadingSpacing)
            segment.iconSize = make.size.equalTo(CGSize(
                width: Self.faviconSize,
                height: Self.faviconSize
            )).constraint
        }

        pane.addSubview(segment.discardedOutlineHost)
        segment.discardedOutlineHost.snp.makeConstraints { make in
            make.center.equalTo(icon)
            segment.discardedOutlineSize = make.size.equalTo(CGSize(
                width: Self.discardedOutlineSize,
                height: Self.discardedOutlineSize
            )).constraint
        }

        // Same top-trailing corner as `SideTabFaviconView`'s recording badge.
        pane.addSubview(segment.recordingHost)
        segment.recordingHost.snp.makeConstraints { make in
            make.trailing.equalTo(icon).offset(3)
            make.top.equalTo(icon).offset(-3)
            make.size.equalTo(TabCaptureBadgeMetrics.recordingDotSize)
        }

        let title = segment.titleLabel
        title.font = InterfaceTextSize.current.font(InterfaceTextSize.Base.Font.title)
        title.phi.setTextColor(.textPrimary)
        title.lineBreakMode = .byClipping
        title.maximumNumberOfLines = 1
        title.cell?.lineBreakMode = .byClipping
        title.cell?.truncatesLastVisibleLine = false
        pane.addSubview(title)

        // Mute sits between favicon and title. Width is driven dynamically
        // by the cell so it collapses to 0 when the pane is silent; the
        // 2 / 4 offsets sum to the original 6pt icon→title gap, keeping
        // the silent layout pixel-identical to a normal tab.
        pane.addSubview(segment.muteHost)
        segment.muteHost.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.leading.equalTo(icon.snp.trailing).offset(2)
            make.height.equalTo(20)
            segment.muteWidth = make.width.equalTo(0).constraint
        }

        // A pane can be narrower than a favicon plus a full close button
        // (four panes at the minimum sidebar width). The button then gives
        // up its trailing inset, then its width, so it stays inside the
        // pane beside the favicon. Requiring the full size here made the
        // layout unsatisfiable; AppKit dropped the width and left a button
        // that was drawn but could not be hovered or clicked.
        pane.addSubview(segment.closeHost)
        segment.closeHost.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.height.equalTo(Self.closeButtonSize)
            make.width.lessThanOrEqualTo(Self.closeButtonSize)
            make.width.equalTo(Self.closeButtonSize).priority(.high)
            make.trailing.lessThanOrEqualToSuperview()
            make.trailing.equalToSuperview().offset(-2).priority(600)
            make.leading.greaterThanOrEqualTo(icon.snp.trailing).priority(999)
        }

        title.snp.makeConstraints { make in
            make.centerY.equalToSuperview()
            make.leading.equalTo(segment.muteHost.snp.trailing).offset(4)
            // Fill the available region so the trailing fade only overlaps
            // text when the title actually reaches the segment or close
            // button. The title's low compression resistance lets mute/close
            // controls keep their required widths as this region shrinks.
            // Below the close button's priorities, so a pane with no room
            // left for a title collapses it instead of moving the button.
            segment.titlePaneTrailing = make.trailing.equalToSuperview()
                .offset(-Self.titleTrailingSpacing).priority(.medium).constraint
            segment.titleCloseTrailing = make.trailing.equalTo(segment.closeHost.snp.leading)
                .offset(-Self.titleTrailingSpacing).priority(.medium).constraint
        }
        segment.titleCloseTrailing?.deactivate()
    }

    /// Lays out `count` equal-width segments across the background with a
    /// divider seam in each gap, hiding the rest. Re-run whenever the pane
    /// count changes; a same-count rebind keeps the existing constraints.
    private func applyPaneCountLayout(_ count: Int) {
        guard count != configuredPaneCount else { return }
        configuredPaneCount = count
        for index in 0..<count { _ = segment(at: index) }
        layoutPaneColumns()
        paneCountBadge.count = count
        installStatusBadge(models: segments.prefix(count).map(\.statusModel))
    }

    /// Shows the placeholder for a dragged tab that would join this split
    /// as pane `slot`, or removes it for nil.
    func setPaneDropSlotHighlighted(_ slot: Int?) {
        guard slot != paneDropSlot else { return }
        paneDropSlot = slot
        guard configuredPaneCount > 0 else { return }
        layoutPaneColumns()
    }

    /// Lays the configured segments out as equal-width columns, with the
    /// drop placeholder as one more column in its slot while a tab hovers
    /// the row.
    private func layoutPaneColumns() {
        let count = configuredPaneCount
        for (index, segment) in segments.enumerated() {
            segment.pane.isHidden = index >= count || showsName
            segment.pane.snp.removeConstraints()
        }
        for (index, divider) in dividers.enumerated() {
            divider.isHidden = index >= count - 1 || showsName
            divider.snp.removeConstraints()
        }
        var columns: [NSView] = segments.prefix(count).map(\.pane)
        let dropSlot = paneDropSlot.map { max(0, min($0, count)) }
        paneDropPlaceholder.snp.removeConstraints()
        paneDropPlaceholder.isHidden = dropSlot == nil || showsName
        if let dropSlot {
            if paneDropPlaceholder.superview == nil {
                outerBackground.addSubview(paneDropPlaceholder)
            }
            columns.insert(paneDropPlaceholder, at: dropSlot)
        }
        // A leaving pane narrows to nothing and gives up one of its gaps:
        // the one before it, or after it when it is the first.
        let leaving = leavingPaneIndex.flatMap { $0 < count ? segments[$0].pane : nil }
        let widthReference = columns.first { $0 !== leaving } ?? columns[0]
        let closedGap = leaving.flatMap { leaving in
            columns.firstIndex { $0 === leaving }.map { $0 > 0 ? $0 : 1 }
        }
        paneLeaveConstraints = []
        for (index, column) in columns.enumerated() {
            column.snp.makeConstraints { make in
                make.top.bottom.equalToSuperview().inset(2)
                if index == 0 {
                    make.leading.equalToSuperview().inset(2)
                } else {
                    let gap = make.leading.equalTo(columns[index - 1].snp.trailing)
                        .offset(Self.segmentSpacing).constraint
                    if index == closedGap { paneLeaveConstraints += gap.layoutConstraints }
                }
                if column === leaving {
                    paneLeaveConstraints += make.width.equalTo(leavingPaneStartWidth).constraint.layoutConstraints
                } else if column !== widthReference {
                    make.width.equalTo(widthReference)
                }
                if index == columns.count - 1 {
                    make.trailing.equalToSuperview().inset(2)
                }
            }
        }
        for index in 0..<(count - 1) {
            // The placeholder's own fill sets it apart, so the seam it
            // would sit against is dropped. So is the seam of the gap a
            // leaving pane gives up.
            dividers[index].isHidden = dropSlot == index + 1 || closedGap == index + 1 || showsName
            dividers[index].snp.makeConstraints { make in
                make.centerX.equalTo(segments[index].pane.snp.trailing)
                    .offset(Self.segmentSpacing / 2)
                make.centerY.equalToSuperview()
                make.width.equalTo(1)
                make.height.equalTo(16)
            }
        }
    }

    /// Treat the split as one tab for chat and agent status. Each pane feeds
    /// its own model, while the merged view applies the shared priority and
    /// renders a single badge on the whole cell.
    private func installStatusBadge(models: [TabStatusModel]) {
        statusBadgeHost?.removeFromSuperview()
        let host = TabDecorativeHostingView(rootView: MergedTabCornerBadgeView(models: models))
        addSubview(host)
        host.snp.makeConstraints { make in
            make.top.trailing.equalTo(outerBackground)
                .inset(-TabCornerBadgeMetrics.overhang)
            make.size.equalTo(CGSize(
                width: TabCornerBadgeMetrics.visualSize,
                height: TabCornerBadgeMetrics.visualSize
            ))
        }
        statusBadgeHost = host
    }

    private func handlePaneDoubleClick(index: Int, event: NSEvent) {
        guard let tab = segments[index].tab else { return }
        cancelTabPreviewForInteraction()
        if !tab.closeOnDoubleClick(modifierFlags: event.modifierFlags),
           !beginNameEditingOnDoubleClick(event) {
            handlePaneClick(index: index)
        }
    }

    private func handlePaneClick(index: Int) {
        guard let tab = segments[index].tab else { return }
        cancelTabPreviewForInteraction()
        let modifierFlags = NSApp.currentEvent?.modifierFlags ?? []
        let panes = configuredPanes
        if panes.count == configuredPaneCount, panes.count >= 2 {
            if owner?.splitPaneClicked(
                panes: panes,
                index: index,
                modifierFlags: modifierFlags) == true {
                return
            }
            // No owner (embedded without the tab-list controller): toggle the
            // whole split in the multi-selection directly.
            if owner == nil,
               modifierFlags.contains(.command),
               browserState?.toggleMultiSelectionForSplit(panes: panes) == true {
                return
            }
        }
        if browserState?.multiSelection.isActive == true {
            browserState?.clearMultiSelection()
        }
        tab.performAction(with: owner)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            splitTabPreviewRegistration.invalidate()
            stopFollowingOptionKey()
            return
        }
        themeObserver.rebind(to: themeStateProvider)
    }

    /// Same recovery as `ThemedHostingView`: a split row bound to another
    /// tree's source follows its own tree again on the next appearance change.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard window != nil else { return }
        themeObserver.rebindIfSourceChanged(to: themeStateProvider)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    // The panes forward their own enter and exit up the responder chain.
    // Crossing the seam between two panes is not leaving the row.
    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea == nil || event.trackingArea === hoverTrackingArea else { return }
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea == nil || event.trackingArea === hoverTrackingArea else { return }
        setHovered(false)
    }

    func setHoverSuppressed(_ suppressed: Bool) {
        isHoverSuppressed = suppressed
        outerBackground.isHoverSuppressed = suppressed
        if suppressed {
            setHovered(false)
        }
    }

    func setHovered(_ hovered: Bool) {
        isCellHovered = hovered && !isHoverSuppressed
        splitTabPreviewRegistration.setHovering(isCellHovered)
    }

    private func closeTapped(index: Int) {
        cancelTabPreviewForInteraction()
        guard index < configuredPaneCount, let tab = segments[index].tab else { return }
        if segments[index].dropSymbol != nil {
            splitState?.removeTabFromSplit(tabId: tab.guid)
        } else {
            tab.close()
        }
    }

    /// Follows ⌥ while the pointer is on the row, the way `BookmarkCellView`
    /// follows ⌘ over its return button.
    private func startFollowingOptionKey() {
        optionKeyChanged(NSEvent.modifierFlags.contains(.option))
        guard modifierFlagsMonitor == nil else { return }
        modifierFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let isDown = event.modifierFlags.contains(.option)
            MainActor.assumeIsolated { self?.optionKeyChanged(isDown) }
            return event
        }
    }

    private func stopFollowingOptionKey() {
        if let modifierFlagsMonitor {
            NSEvent.removeMonitor(modifierFlagsMonitor)
            self.modifierFlagsMonitor = nil
        }
        isOptionKeyDown = false
    }

    /// Called with ⌥'s state while the row is hovered. Also a test seam.
    func optionKeyChanged(_ isDown: Bool) {
        isOptionKeyDown = isDown && isCellHovered
    }

    private var splitState: BrowserState? {
        browserState ?? (item as? SplitSidebarItem)?.browserState
    }

    /// The drop button's symbol: an arrow out of the pane towards the
    /// window edge the sidebar sits on. Nil keeps the close button: ⌥ is up,
    /// or a pinned tab or bookmark stands for the split and holds its panes
    /// (`BrowserState.splitAllowsPaneRearrangement(_:)`).
    static func dropSymbol(optionKeyDown: Bool, allowsPaneRemoval: Bool, sidebarOnRight: Bool) -> String? {
        guard optionKeyDown, allowsPaneRemoval else { return nil }
        return sidebarOnRight ? "arrow.down.right" : "arrow.down.left"
    }

    private var allowsPaneRemoval: Bool {
        guard let state = splitState, let splitId = configuredSplitId,
              let group = state.splitGroup(forId: splitId) else { return false }
        return state.splitAllowsPaneRearrangement(group)
    }

    override func setTouchRevealed(_ revealed: Bool) {
        isTouchRevealed = revealed
    }

    private func updateHoverChrome() {
        let showsCloseButtons = isCellHovered || isTouchRevealed
        setCloseButtonSpaceReserved(showsCloseButtons)
        let dropSymbol = Self.dropSymbol(optionKeyDown: isOptionKeyDown, allowsPaneRemoval: allowsPaneRemoval,
                                         sidebarOnRight: SidebarPosition.isOnRight)
        for segment in visibleSegments {
            segment.closeHost.isHidden = !showsCloseButtons
            segment.setDropSymbol(dropSymbol)
        }
        let showsNameClose = showsCloseButtons && showsName && !isEditingName
        nameCloseHost.isHidden = !showsNameClose
        if showsNameClose {
            nameLabelPaneTrailing?.deactivate()
            nameLabelCloseTrailing?.activate()
        } else {
            nameLabelCloseTrailing?.deactivate()
            nameLabelPaneTrailing?.activate()
        }
    }

    private func setCloseButtonSpaceReserved(_ reserved: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            self.applyCloseButtonSpaceReservation(reserved)
            self.outerBackground.layoutSubtreeIfNeeded()

            CATransaction.commit()
        }
    }

    private func applyCloseButtonSpaceReservation(_ reserved: Bool) {
        for segment in segments {
            if reserved {
                segment.titlePaneTrailing?.deactivate()
                segment.titleCloseTrailing?.activate()
            } else {
                segment.titleCloseTrailing?.deactivate()
                segment.titlePaneTrailing?.activate()
            }
        }
    }

    override func configureAppearance() {
        guard let split = item as? SplitSidebarItem else { return }
        endPaneLeaving()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        let panes = split.panes
        guard panes.count >= 2 else { return }
        applyPaneCountLayout(panes.count)
        configuredSplitId = split.groupId
        let state = browserState ?? split.browserState
        for (index, tab) in panes.enumerated() {
            bindSegment(at: index, to: tab, in: state)
        }
        for segment in segments.dropFirst(panes.count) {
            segment.prepareForReuse()
        }
        if let state,
           let target = SplitTabPreviewTarget.make(representing: split.firstPane, in: state) {
            splitTabPreviewRegistration.configure(
                anchorView: self,
                target: target,
                browserState: state,
                placement: .rightTopAttached,
                anchorRectProvider: { [isInGroup] view in
                    SideTabView.rowRect(in: view.bounds, isInGroup: isInGroup)
                }
            )
        } else {
            splitTabPreviewRegistration.invalidate()
        }
        toolTip = nil
        if let state {
            bindName(of: split.groupId, in: state)
        }
        updateNameMode()
        updateSelected()

        for tab in panes {
            // Subscribe to each tab's audio state and route by tab identity
            // so a post-reorder event lands in the correct segment — the
            // configured segment order changes via
            // `reresolvePaneOrderIfNeeded` without re-creating these
            // subscriptions. Same pattern as the title binding below.
            tab.$isCurrentlyAudible
                .combineLatest(tab.audioMutePublisher)
                .removeDuplicates { $0 == $1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] audible, muted in
                    guard let self, let tab, let index = self.segmentIndex(of: tab) else { return }
                    self.updateMute(index: index, audible: audible, muted: muted)
                }
                .store(in: &cancellables)

            // Same identity-routed binding for the capture flags so each
            // segment's recording badge tracks its own tab, matching a
            // standalone tab.
            Publishers.CombineLatest3(tab.$isCapturingAudio, tab.$isCapturingVideo, tab.$isBeingMirrored)
                .removeDuplicates { $0 == $1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] _, _, _ in
                    guard let self, let tab, let index = self.segmentIndex(of: tab) else { return }
                    self.updateCaptureBadges(index: index, tab: tab)
                }
                .store(in: &cancellables)

            tab.$isActive
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateSelected() }
                .store(in: &cancellables)

            tab.$liveFaviconData
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.refreshFaviconForTab(tab)
                }
                .store(in: &cancellables)
            tab.$cachedFaviconData
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.refreshFaviconForTab(tab)
                }
                .store(in: &cancellables)
            tab.$customIcon
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.refreshFaviconForTab(tab)
                }
                .store(in: &cancellables)
            tab.$url
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.refreshFaviconForTab(tab)
                }
                .store(in: &cancellables)
            tab.$title
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak tab] newTitle in
                    guard let self, let tab, let index = self.segmentIndex(of: tab) else { return }
                    self.updatePaneTitle(index: index, title: newTitle)
                }
                .store(in: &cancellables)
        }

        // Re-resolve the pane order when the strip order changes (reverse /
        // move-pane actions, drag-to-reorder, etc). The SplitSidebarItem
        // keeps the same id across a reorder so the outline-view diff skips
        // this row; we rebind ourselves instead of waiting for an item-level
        // reload.
        if let state = browserState {
            state.$normalTabs
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.reresolvePaneOrderIfNeeded()
                }
                .store(in: &cancellables)
            state.$multiSelection
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateSelected()
                }
                .store(in: &cancellables)
        }
    }

    /// Points segment `index` at `tab`: status model, favicon, title, mute
    /// and recording chrome. Subscriptions are owned by `configureAppearance`
    /// and route by tab identity, so a rebind never touches them.
    private func bindSegment(at index: Int, to tab: Tab, in state: BrowserState?) {
        let segment = segments[index]
        segment.tab = tab
        segment.statusModel.configure(with: tab, in: state)
        refreshFavicon(segment: segment, for: tab)
        updatePaneTitle(index: index, title: tab.title)
        updateMute(index: index, audible: tab.isCurrentlyAudible, muted: tab.isMuted)
        updateCaptureBadges(index: index, tab: tab)
    }

    private func segmentIndex(of tab: Tab) -> Int? {
        visibleSegments.firstIndex { $0.tab === tab }
    }

    private func updatePaneTitle(index: Int, title: String) {
        let label = segments[index].titleLabel
        label.stringValue = title
        label.toolTip = showsSplitTabPreview ? nil : title
    }

    private func updatePaneToolTips() {
        for segment in visibleSegments {
            segment.titleLabel.toolTip = showsSplitTabPreview ? nil : segment.tab?.title
        }
        nameLabel.toolTip = showsSplitTabPreview ? nil : splitTitle
    }

    func cancelTabPreviewForInteraction() {
        splitTabPreviewRegistration.cancelForInteraction()
    }

    private func refreshFaviconForTab(_ tab: Tab) {
        guard let index = segmentIndex(of: tab) else { return }
        refreshFavicon(segment: segments[index], for: tab)
    }

    private func refreshFavicon(segment: PaneSegment, for tab: Tab) {
        segment.faviconHandle?.cancel()
        segment.faviconHandle = nil
        let imageView = segment.iconView
        if let icon = tab.customIcon,
           let image = IconPickerSelection.fromStorageValue(icon)?.image(size: SideTabFaviconView.imageSize) {
            imageView.image = image
            return
        }
        if let live = tab.liveFaviconData, let image = NSImage(data: live) {
            imageView.image = image
            return
        }
        let pageURLString = tab.isOpenned ? (tab.url ?? tab.pinnedUrl) : (tab.pinnedUrl ?? tab.url)
        let request = ProfileScopedFaviconRequest(
            profileId: tab.profileId,
            pageURLString: pageURLString,
            snapshotData: tab.cachedFaviconData
        )
        segment.faviconHandle = ProfileScopedFaviconRepository.shared.loadFavicon(for: request) { [weak imageView, weak tab] result in
            imageView?.image = result.image
            if result.source == .chromium, let data = result.data {
                tab?.updateProfileScopedFaviconData(
                    data,
                    sourceURLString: request.pageURLString
                )
            }
        }
    }

    /// Show or hide a segment's mute toggle based on its tab's audio state.
    /// Mirrors the audible-or-muted condition `SideTabView` uses for the
    /// regular sidebar row so split panes match unsplit panes visually.
    private func updateMute(index: Int, audible: Bool, muted: Bool) {
        let hasAudio = audible || muted
        let segment = segments[index]
        segment.muteHost.isHidden = !hasAudio
        segment.muteWidth?.update(offset: hasAudio ? 20 : 0)
        guard hasAudio else { return }
        segment.muteHost.rootView = AnyView(
            SplitPaneMuteButton(isMuted: muted) { [weak self] in
                guard let self, index < self.configuredPaneCount,
                      let tab = self.segments[index].tab else { return }
                tab.toggleAudioMuted()
            }
            .phiThemeObserver(themeObserver)
        )
    }

    /// Show or hide a segment's capture badges from its tab's capture flags.
    private func updateCaptureBadges(index: Int, tab: Tab) {
        let host = segments[index].recordingHost
        let isCapturingMedia = tab.isCapturingMedia
        let isBeingShared = tab.isBeingSharedRemotely
        host.isHidden = !(isCapturingMedia || isBeingShared)
        guard !host.isHidden else { return }
        host.rootView = AnyView(
            UnifiedTabFaviconCaptureCornerBadges(isCapturingMedia: isCapturingMedia,
                                                 isBeingShared: isBeingShared)
                .phiThemeObserver(themeObserver)
        )
    }

    /// Test seam: whether the segment for pane `paneIndex` currently shows
    /// a capture badge.
    func isRecordingIndicatorVisible(paneIndex: Int) -> Bool {
        guard paneIndex < configuredPaneCount else { return false }
        return !segments[paneIndex].recordingHost.isHidden
    }

    /// Test seam: frames of the given pane, its favicon and its close
    /// button, in the cell's coordinates.
    func closeButtonLayout(paneIndex: Int) -> (pane: NSRect, favicon: NSRect, button: NSRect)? {
        guard paneIndex < configuredPaneCount else { return nil }
        let segment = segments[paneIndex]
        return (segment.pane.convert(segment.pane.bounds, to: self),
                segment.iconView.convert(segment.iconView.bounds, to: self),
                segment.closeHost.convert(segment.closeHost.bounds, to: self))
    }

    /// Test seam: whether the row shows the selected fill.
    var showsSelection: Bool { outerBackground.isSelected }

    /// Test seam: the name shown in place of the panes, nil while the panes
    /// show or the name field is open.
    var displayedSplitName: String? {
        nameView.isHidden || isEditingName ? nil : nameLabel.stringValue
    }

    /// Test seam: the text in the split's open name field, nil while closed.
    var splitNameFieldText: String? {
        nameView.isHidden || nameEditor.field.isHidden ? nil : nameEditor.field.stringValue
    }

    /// Test seam: whether the pane segments show.
    var showsPanes: Bool { visibleSegments.contains { !$0.pane.isHidden } }

    /// Test seam: the icon each shown pane leads with.
    var paneIcons: [NSImage?] { visibleSegments.map(\.iconView.image) }

    /// Test seam: the split's icon leads its name in place of the pane count.
    var showsSplitIcon: Bool { !nameView.isHidden && paneCountBadge.showsIcon }

    /// Test seam: the symbol the given pane's close button shows while it
    /// drops the pane, nil while it closes it.
    func closeButtonDropSymbol(paneIndex: Int) -> String? {
        guard paneIndex < configuredPaneCount else { return nil }
        return segments[paneIndex].dropSymbol
    }

    /// Test seam: current memory-reclaimed opacity for the given pane's favicon.
    func faviconOpacity(paneIndex: Int) -> CGFloat {
        guard paneIndex < configuredPaneCount else { return 1 }
        return segments[paneIndex].iconView.alphaValue
    }

    private func updateSelected() {
        guard let split = item as? SplitSidebarItem else { return }
        // Match SideTabView: active split rows use the regular selected
        // fill, while temporary multi-selection uses the sub-selected fill.
        let state = browserState ?? split.browserState
        let isBookmarkSelected = split.boundBookmarkGuid(in: state).map {
            state?.multiSelection.containsBookmark($0) == true
        } ?? false
        let isMultiSelected = split.panes.contains { state?.multiSelection.contains($0.guid) == true }
            || isBookmarkSelected
        let isActive = split.panes.contains { $0.isActive }
        outerBackground.selectedColor = isActive
            ? NSColor(resource: .sidebarTabSelected)
            : ThemedColor.tabSubSelectionBackground.resolve(in: outerBackground)
        outerBackground.isSelected = isActive || isMultiSelected
    }

    /// Re-binds the cell when the split's membership changed in place — a
    /// drag-to-replace, pane add or pane remove mutates the cached
    /// `SplitSidebarItem` while the row id survives, so the outline diff
    /// never reloads this row. `reresolvePaneOrderIfNeeded` below only
    /// covers reorders of the already-bound tabs; identity drift needs the
    /// full re-bind so the title/favicon/audio subscriptions attach to the
    /// new Tabs. Driven by
    /// `SidebarTabListViewController.pushPaneUpdatesToSplitCells`.
    func rebindPanesIfNeeded() {
        guard let split = item as? SplitSidebarItem else { return }
        let configured = configuredPanes
        guard split.panes.count != configured.count
                || zip(split.panes, configured).contains(where: { $0.0 !== $0.1 }) else {
            return
        }
        if let leaving = Self.leavingPaneIndex(from: configured.map(\.guid), to: split.panes.map(\.guid)),
           window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // The tab list rebinds more than once for one change; a second
            // call would start the narrowing over from the full width.
            guard leaving != leavingPaneIndex else { return }
            animatePaneLeaving(at: leaving)
            return
        }
        configureAppearance()
    }

    /// The slot of the one pane that left when `new` is `old` without it,
    /// nil for any other change.
    static func leavingPaneIndex(from old: [Int], to new: [Int]) -> Int? {
        guard old.count == new.count + 1 else { return nil }
        for index in old.indices {
            var rest = old
            rest.remove(at: index)
            if rest == new { return index }
        }
        return nil
    }

    /// Narrows the leaving pane out while the others widen into its room,
    /// then rebinds the row to the remaining panes. In place, the columns
    /// would jump to the new count while the tab list fades the departed
    /// tab's own row in. A rebind or reuse meanwhile ends it at once
    /// (`endPaneLeaving()`).
    private func animatePaneLeaving(at index: Int) {
        endPaneLeaving()
        guard index < configuredPaneCount else { return }
        paneLeaveRun += 1
        let run = paneLeaveRun
        let pane = segments[index].pane
        leavingPaneStartWidth = pane.frame.width
        leavingPaneIndex = index
        // Its contents would spill over its neighbour as it narrows.
        pane.layer?.masksToBounds = true
        // Same widths as now, with the leaving pane's held by its own
        // constraints.
        layoutPaneColumns()
        // Selection follows the item's panes, which no longer hold the
        // leaving tab: the row lets go of focus as the pane starts leaving.
        updateSelected()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.paneLeaveDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pane.animator().alphaValue = 0
            // The constants, not the frames: the tab list lays the row out
            // again while it fades the departed tab's row in, and each of
            // those passes would put animated frames back to their end.
            for constraint in paneLeaveConstraints {
                constraint.animator().constant = 0
            }
        }, completionHandler: { [weak self] in
            guard let self, paneLeaveRun == run else { return }
            endPaneLeaving()
            configureAppearance()
        })
    }

    /// Puts a leaving pane back for the next layout. Safe to call when no
    /// pane is leaving.
    private func endPaneLeaving() {
        guard let index = leavingPaneIndex else { return }
        leavingPaneIndex = nil
        paneLeaveRun += 1
        if index < segments.count {
            segments[index].pane.alphaValue = 1
            segments[index].pane.layer?.masksToBounds = false
        }
        if configuredPaneCount > 0 { layoutPaneColumns() }
    }

    /// If Chromium reordered the panes (reverse / move-pane actions, drag),
    /// reflect the new order in the cell. The SplitGroup's slot order
    /// updates first; the strip's `normalTabs` then re-sequences. We compare
    /// the cell's current order against the live `normalTabs` order and
    /// re-sequence the segments if the visible mapping is stale.
    private func reresolvePaneOrderIfNeeded() {
        guard let split = item as? SplitSidebarItem,
              let state = browserState else { return }
        // A pane added or removed reaches the cached item before this cell
        // has segments for it, and a reorder only re-sequences bound panes.
        guard split.panes.count == configuredPanes.count else {
            rebindPanesIfNeeded()
            return
        }
        var indices: [Int] = []
        for pane in split.panes {
            guard let index = state.normalTabs.firstIndex(where: { $0.guid == pane.guid }) else { return }
            indices.append(index)
        }
        guard indices != indices.sorted() else { return }
        let ordered = zip(indices, split.panes).sorted { $0.0 < $1.0 }.map(\.1)
        split.panes = ordered
        for (index, tab) in ordered.enumerated() {
            bindSegment(at: index, to: tab, in: split.browserState)
        }
        updateSelected()
    }
}

// MARK: - Farringdon Organize Completion

extension Notification.Name {
    /// Posted (main thread) when a Farringdon "organize tabs" run is triggered by
    /// the keyboard shortcut (the broom button starts its own animation directly),
    /// so the broom button can show its in-progress animation.
    static let farringdonOrganizeDidStart = Notification.Name("farringdonOrganizeDidStart")

    /// Posted (main thread) when the Kensington extension reports that a
    /// Farringdon "organize tabs" run has finished, so the broom button can stop
    /// its in-progress animation. Carries no payload — the only animating button
    /// is the one in the window the user clicked.
    static let farringdonOrganizeDidFinish = Notification.Name("farringdonOrganizeDidFinish")
}

/// Single entry point for triggering a Farringdon "organize tabs" run. Posts the
/// start notification (so any visible broom button animates) and broadcasts the
/// request to the Kensington extension, which resolves the focused window itself.
/// Used by the sidebar broom, the horizontal-tab broom, and the keyboard shortcut.
enum FarringdonOrganizer {
    /// Organizing a handful of pages isn't worth a Farringdon run, so the broom
    /// only appears once the current Space has more eligible pages than this.
    static let minimumEligibleTabCount = 7

    static func isTabCountEligible(_ tabCount: Int) -> Bool {
        tabCount > minimumEligibleTabCount
    }

    static func eligibleTabCount(in tabs: [Tab]) -> Int {
        tabs.lazy.filter { !$0.isLocalPage }.count
    }

    static func canOrganizeTabs(phiAIEnabled: Bool,
                                isIncognito: Bool,
                                eligibleTabCount: Int) -> Bool {
        phiAIEnabled && !isIncognito && isTabCountEligible(eligibleTabCount)
    }

    static func canOrganizeTabs(in browserState: BrowserState) -> Bool {
        canOrganizeTabs(
            phiAIEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue(),
            isIncognito: browserState.isIncognito,
            eligibleTabCount: eligibleTabCount(in: browserState.normalTabs)
        )
    }

    @MainActor
    static func organizeFocusedWindow(eligibleTabCount: Int? = nil) {
        // Buttons and shortcuts share the same eligibility gate; this is the
        // backstop for hidden UI and direct command dispatch.
        guard let state = BrowserWindowControllersManager.shared.getActiveWindowState() else {
            return
        }
        let count = eligibleTabCount ?? Self.eligibleTabCount(in: state.normalTabs)
        guard canOrganizeTabs(
            phiAIEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue(),
            isIncognito: state.isIncognito,
            eligibleTabCount: count
        ) else { return }
        NotificationCenter.default.post(name: .farringdonOrganizeDidStart, object: nil)
        ExtensionMessaging.shared.broadcast(type: "farringdon.toggleTabs", payload: "{}")
    }
}

enum BroomAnimation {
    static let minimumPlaybackDuration =
        LottieAnimation.named(
            "broom",
            bundle: .main,
            subdirectory: "LottieFiles"
        )?.duration ?? 1.5
}

// MARK: - Sidebar Cleanup Button

/// Both separator actions share AppKit hover rendering. Lottie only draws the
/// icon: organizing loops while a run is active, and clearing plays on click.
final class SidebarCleanupButton: NSButton {
    enum Kind: String {
        case organize = "broom"
        case clear = "clear-tabs"
    }

    let kind: Kind
    private var trackingArea: NSTrackingArea?
    private var isHovering = false { didSet { updateAppearance() } }
    private(set) var isOrganizing = false
    private var organizeStartedAt: Date?
    private var safetyTimer: Timer?
    private var clearPlaybackID: UUID?

    // Matches the 24x24 frame used by `UnifiedTabCloseButton` in `SideTabView`.
    static let buttonSize: CGFloat = 24

    private static let cornerRadius: CGFloat = 4
    private static let safetyTimeout: TimeInterval = 8.0

    private lazy var animationView: LottieAnimationNSView = {
        let config = LottieAnimationViewConfig(
            animationName: kind.rawValue,
            size: CGSize(width: Self.buttonSize, height: Self.buttonSize),
            animationTrigger: .manual,
            themedTintColor: .textMuted,
            loopMode: kind == .organize ? .loop : .playOnce,
            allowsHitTesting: false
        )
        return LottieAnimationNSView(config: config)
    }()

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        configure()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        safetyTimer?.invalidate()
    }

    private func configure() {
        isBordered = false
        bezelStyle = .shadowlessSquare
        title = ""
        attributedTitle = NSAttributedString(string: "")
        alternateTitle = ""
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        addSubview(animationView)
        animationView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        updateAppearance()
        guard kind == .organize else { return }
        toolTip = NSLocalizedString("sidebar.newTabRow.aiOrganizeTooltip", value: "Organize tabs with AI",
            comment: "Sidebar separator - Organize tabs button tooltip")
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOrganizeDidStart),
            name: .farringdonOrganizeDidStart,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOrganizeDidFinish),
            name: .farringdonOrganizeDidFinish,
            object: nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        updateHoverForCurrentMouseLocation()
    }

    override var isHidden: Bool {
        didSet { updateHoverForCurrentMouseLocation() }
    }

    private func updateHoverForCurrentMouseLocation() {
        guard let window, !isHiddenOrHasHiddenAncestor else {
            isHovering = false
            return
        }
        isHovering = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, !isHidden, alphaValue > 0, bounds.contains(convert(point, from: superview)) else {
            return nil
        }
        return self
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovering = false
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = isHovering
                ? NSColor(resource: .sidebarTabHovered).cgColor
                : NSColor.clear.cgColor
            CATransaction.commit()
        }
    }

    func playClearAnimation(completion: @escaping () -> Void) {
        guard kind == .clear, clearPlaybackID == nil else { return }
        let playbackID = UUID()
        clearPlaybackID = playbackID
        animationView.triggerAnimation { [weak self] completed in
            guard let self, self.clearPlaybackID == playbackID else { return }
            self.clearPlaybackID = nil
            if completed { completion() }
        }
    }

    func cancelClearAnimation() {
        guard clearPlaybackID != nil else { return }
        clearPlaybackID = nil
        animationView.stopAnimation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelClearAnimation() }
    }

    // MARK: Organizing animation

    func startOrganizing() {
        guard kind == .organize, !isOrganizing else { return }
        isOrganizing = true
        organizeStartedAt = Date()
        animationView.triggerAnimation()

        // Stop even if the completion signal never arrives.
        safetyTimer?.invalidate()
        safetyTimer = Timer.scheduledTimer(
            withTimeInterval: Self.safetyTimeout, repeats: false
        ) { [weak self] _ in
            self?.stopOrganizing()
        }
    }

    func stopOrganizing() {
        guard isOrganizing else { return }
        safetyTimer?.invalidate()
        safetyTimer = nil

        // Complete at least one full playback even when the organize run finishes immediately.
        let elapsed = organizeStartedAt.map { Date().timeIntervalSince($0) }
            ?? BroomAnimation.minimumPlaybackDuration
        let remaining = max(0, BroomAnimation.minimumPlaybackDuration - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.isOrganizing else { return }
            self.isOrganizing = false
            self.organizeStartedAt = nil
            self.animationView.stopAnimation()
        }
    }

    @objc private func handleOrganizeDidStart() {
        // Only the window that triggered the run (the key window) animates —
        // and in it only the Space on screen: every Space's sidebar is
        // resident, hidden, in the shared shell.
        guard !isHiddenOrHasHiddenAncestor, window?.isKeyWindow == true else { return }
        startOrganizing()
    }

    @objc private func handleOrganizeDidFinish() {
        stopOrganizing()
    }
}

// MARK: - New Tab Button Cell View
class NewTabButtonCellView: SidebarCellView {
    var clickAction: (() -> Void)?
    private var iconHoverState = false
    private var didPlayForwardAnimationForCurrentHover = false

    private lazy var iconView: LottieAnimationNSView = {
        let config = LottieAnimationViewConfig(
            animationName: "new-tab",
            reverseAnimationName: "new-tab-reverse",
            size: CGSize(width: Self.iconSize, height: Self.iconSize),
            animationTrigger: .manual,
            themedTintColor: .textTertiary,
            reverseOnHoverExit: true,
            allowsHitTesting: false
        )
        return LottieAnimationNSView(config: config)
    }()

    private var titleLabel: NSTextField = {
        let titleLabel = NSTextField(labelWithString: NSLocalizedString("sidebar.newTabRow.title", value: "New Tab", comment: "side bar new tab button text"))
        titleLabel.font = InterfaceTextSize.current.font(InterfaceTextSize.Base.Font.title)
        titleLabel.phi.setTextColor(.textTertiary)
        return titleLabel
    }()
    private static let iconSize: CGFloat = 16
    private var iconLeading: Constraint?
    private var titleGap: Constraint?

    override func applyInterfaceTextSize() {
        titleLabel.font = InterfaceTextSize.current.font(InterfaceTextSize.Base.Font.title)
        let metrics = Self.faviconColumnMetrics(iconSize: Self.iconSize)
        iconLeading?.update(offset: metrics.leading)
        titleGap?.update(offset: metrics.titleGap)
    }
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        iconHoverState = false
        didPlayForwardAnimationForCurrentHover = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard clickAction != nil, bounds.contains(point) else {
            return super.hitTest(point)
        }
        return self
    }

    override func mouseUp(with event: NSEvent) {
        guard let clickAction else {
            super.mouseUp(with: event)
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        clickAction()
    }
    
    private func setupViews() {
        addSubview(backgoundView)
        backgoundView.shadow = nil
        backgoundView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(WebContentConstant.edgesSpacing)
            make.top.bottom.equalToSuperview().inset(2)
        }
        backgoundView.enableClickAnimation = false
        backgoundView.layer?.cornerRadius = 8
        backgoundView.layer?.cornerCurve = .continuous
        backgoundView.backgroundColor = .clear
        backgoundView.hoveredColor = NSColor(resource: .sidebarTabHovered)
        backgoundView.hoverStateChanged = { [weak self] hovered in
            guard let self else { return }
            AppLogDebug("hover changed: \(hovered) - \(self.backgoundView.responseToHoverAnimation)")
            let shouldAnimate = self.backgoundView.responseToHoverAnimation
            let hoverChanged = hovered != self.iconHoverState
            self.iconHoverState = hovered

            guard shouldAnimate, hoverChanged else {
                return
            }
            if hovered {
                self.didPlayForwardAnimationForCurrentHover = true
                self.iconView.triggerAnimation()
            } else if self.didPlayForwardAnimationForCurrentHover {
                self.didPlayForwardAnimationForCurrentHover = false
                self.iconView.triggerReverseAnimation()
            }
        }
       
        backgoundView.addSubview(iconView)
        backgoundView.addSubview(titleLabel)

        let metrics = Self.faviconColumnMetrics(iconSize: Self.iconSize)
        iconView.snp.makeConstraints { make in
            iconLeading = make.leading.equalToSuperview().offset(metrics.leading).constraint
            make.centerY.equalToSuperview()
            make.size.equalTo(Self.iconSize)
        }

        titleLabel.snp.makeConstraints { make in
            titleGap = make.leading.equalTo(iconView.snp.trailing).offset(metrics.titleGap).constraint
            make.trailing.lessThanOrEqualToSuperview().inset(8)
            make.centerY.equalToSuperview()
        }
    }
}

// MARK: - Separator Cell View
class SeparatorCellView: SidebarCellView {
    /// Triggers the Farringdon "organize tabs with AI" action. When nil, the
    /// trailing broom button is hidden.
    var cleanupAction: (() -> Void)? {
        didSet { updateButtonVisibility() }
    }

    private lazy var cleanupButton: SidebarCleanupButton = {
        let button = SidebarCleanupButton(kind: .organize)
        button.target = self
        button.action = #selector(cleanupButtonClicked)
        button.isHidden = true
        return button
    }()

    private func updateButtonVisibility() {
        // Sidebar updates can arrive inside an outline animation transaction.
        // Visibility and the adjacent line must still change immediately.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for view in [cleanupButton, clearTabsButton, separatorView] {
                view.layer?.removeAllAnimations()
            }
            cleanupButton.isHidden = cleanupAction == nil
            clearTabsButton.isHidden = clearTabsAction == nil
            updateSeparatorWidth()
            layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
    }

    @objc private func cleanupButtonClicked() {
        guard !cleanupButton.isOrganizing, let cleanupAction else { return }
        // `cleanupAction` triggers the organize run, which posts
        // `.farringdonOrganizeDidStart`; the button animates via that observer.
        FeatureEntryAnalytics.capture(.organizeTabs, surface: .sidebar)
        cleanupAction()
    }

    @objc private func clearTabsButtonClicked() {
        guard let clearTabsAction else { return }
        clearTabsButton.playClearAnimation(completion: clearTabsAction)
    }

    var clearTabsAction: (() -> Void)? {
        didSet { updateButtonVisibility() }
    }

    private let separatorView = NSView()
    private lazy var clearTabsButton: SidebarCleanupButton = {
        let button = SidebarCleanupButton(kind: .clear)
        button.target = self
        button.action = #selector(clearTabsButtonClicked)
        button.toolTip = NSLocalizedString("sidebar.separator.clearTabsTooltip", value: "Clear unselected tabs", comment: "Sidebar separator - Close background ordinary tabs, keeping the currently displayed tab or split")
        button.setAccessibilityLabel(button.toolTip)
        button.isHidden = true
        return button
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearTabsButton.cancelClearAnimation()
        cleanupAction = nil
        clearTabsAction = nil
        cleanupButton.stopOrganizing()
    }

    private func updateSeparatorWidth() {
        guard separatorView.superview != nil else { return }
        separatorView.snp.updateConstraints { make in
            make.trailing.equalToSuperview().inset(
                WebContentConstant.edgesSpacing + (cleanupAction != nil ? 64 : clearTabsAction != nil ? 36 : 0))
        }
    }

    private func setupViews() {
        separatorView.wantsLayer = true
        separatorView.phiLayer?.setBackgroundColor(.separator)
        addSubview(separatorView)
        addSubview(cleanupButton)
        addSubview(clearTabsButton)
        separatorView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(WebContentConstant.edgesSpacing)
            make.centerY.equalToSuperview()
            make.height.equalTo(1)
        }
        clearTabsButton.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(WebContentConstant.edgesSpacing + 4)
            make.centerY.equalToSuperview()
            make.size.equalTo(24)
        }
        cleanupButton.snp.makeConstraints { make in
            make.trailing.equalTo(clearTabsButton.snp.leading).offset(-4)
            make.centerY.equalToSuperview()
            make.size.equalTo(SidebarCleanupButton.buttonSize)
        }
    }
}

protocol TabCellDelegate: AnyObject {
    func tabCellDidRequestClose(_ tab: Tab)
}
