// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import AppKit
import SnapKit
import SwiftUI
/// Floating sidebar shown when the primary sidebar is collapsed in non-comfortable layouts.
/// Lightweight mirror of SidebarViewController: one per window, its header,
/// Spaces strip and bottom bar following the presented Space, around one
/// page per Space (`SidebarSpacePageViewController`).
class FloatingSidebarViewController: NSViewController, BrowserThemeContextProviding {
    var providedBrowserThemeContext: BrowserThemeContext? { presented.themeContext }
    private static let defaultFavoriteHeight: CGFloat = 0
    private let messageCardMaxHeight: CGFloat = 200

    /// Main vertical stack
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

    private let presented: PresentedSession
    /// The presented Space's state: what the chrome shows and acts on.
    var state: BrowserState { presented.state }
    /// Where the pages sit, between the header and the bottom bar.
    private let pageContainerView = SidebarPageContainerView()
    /// The page of the presented Space.
    private(set) weak var presentedPage: SidebarSpacePageViewController?
    private var mediaController: SidebarMediaController
    private var mediaCancellables = Set<AnyCancellable>()
    private var mediaSurface: SidebarMediaController.Surface { .init(session: state, kind: .floating) }

    func useMediaController(_ controller: SidebarMediaController) {
        guard mediaController !== controller else { return }
        mediaController.setActive(false, on: boundMediaSurface ?? mediaSurface)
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
            themeSource: presented.themeContext)
        hosting.subtreeThemeSource = presented.themeContext
        hosting.mediaController = mediaController
        hosting.mediaSurface = mediaSurface
        boundMediaSurface = mediaSurface
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        return hosting
    }()
    private lazy var headerView = SidebarHeaderView(state: state, isFloating: true)
    private lazy var messageCardContainerView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()

    /// Latest message-card visibility requested by the manager. The create-Space
    /// form temporarily hides the hosted controls and reapplies this state when
    /// the floating sidebar becomes interactive again.
    private var shouldShowMessageCard = false

    /// Prewarmed content has no owner yet. Bind once the real session is
    /// attached; borrowing the key slot would route clicks to another shell.
    private var spacesStripSlot: SpaceWindowSlot? { state.windowController?.slot }
    private let spacesStripFooter = SidebarSpacesStripFooter()

    private func updateSpaceStripPlacement() {
        if let strip = spacesStripRowView, createSpaceOverlay == nil {
            let position: SidebarSpaceStripPosition = state.layoutMode.isTraditional
                ? .top : PhiPreferences.GeneralSettings.loadSidebarSpaceStripPosition()
            strip.place(in: headerView, footer: spacesStripFooter, position: position)
        }
        headerView.updateSpaceSwitchVisibility()
        spacesStripFooter.updateVisibility()
        updateHeaderHeight()
    }

    func bindSpaceStripToSession() {
        guard state.participatesInSpaces, spacesStripRowView == nil,
              let slot = spacesStripSlot else { return }
        let row = SpacesStripRowView(slot: slot, resolveOwnerController: { [weak self] in self?.state.windowController })
        row.subtreeThemeSource = presented.themeContext
        row.translatesAutoresizingMaskIntoConstraints = false
        spacesStripRowView = row
        headerView.onSpaceSwitchPlacementChanged = { [weak self, weak row] sitsInControlRow in
            row?.sitsInControlRow = sitsInControlRow
            self?.updateHeaderHeight()
        }
        spacesStripFooter.bind(slot: slot, resolveOwnerController: { [weak self] in self?.state.windowController })
        updateSpaceStripPlacement()
    }

    /// The floating strip row, consulted by the slot's pointer-vs-row test
    /// while the floating panel is the strip actually presenting (see
    /// `SpaceWindowSlot.stripRowContainsPointer`). Set at mount; stays nil
    /// for windows that don't participate in Spaces and for windows that
    /// resolve no slot, neither of which mounts the strip.
    private(set) var spacesStripRowView: SpacesStripRowView?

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
            themeSource: presented.themeContext
        )
        if #available(macOS 13.0, *) {
            hostingController.sizingOptions = []
        }
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.setContentHuggingPriority(.required, for: .vertical)
        hostingController.view.setContentCompressionResistancePriority(.required, for: .vertical)
        return hostingController
    }()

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
        view.onCardEntryTap = {
            NotificationCardManager.shared.showManually(for: .sidebar)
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
        view.onArchiveTap = { [weak self] in
            self?.state.createTab(HistoryRoute.archivedURL)
        }
        return view
    }()


    private var cancellables = Set<AnyCancellable>()
    private var mediaWindowVisibilityCancellables = Set<AnyCancellable>()
    private weak var mediaObservedWindow: NSWindow?
    private var focusingTabAIChatEnabledCancellable: AnyCancellable?
    /// One subscription per other pane of the focused tab's split.
    private var focusingTabPartnerAIChatEnabledCancellables = Set<AnyCancellable>()
    private var headerHeightConstraint: Constraint?
    private var bottomBarHeightConstraint: Constraint?
    private var mediaPlayerHeightConstraint: Constraint?
    private var messageCardHeightConstraint: Constraint?
    private var hasSetupObservers = false
    private var hasSetupConfigObserver = false
    private var isContentActive = false
    private var isMediaPresented = false

    /// macOS 26 fills a plain layer inside the panel's glass instead of a
    /// `BackdropContainerView`, so the navigation palette is painted here.
    private let paletteBackdropLayer = NavigationPaletteLayer()
    private lazy var paletteBackdropView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(paletteBackdropLayer)
        return view
    }()
    private var paletteBackdropColors: [NSColor]?
    private var paletteBackdropCancellable: AnyCancellable?
    /// Set while a Space switch hides or ramps the backdrop, so theme
    /// updates don't repaint over it.
    private var isSpaceSwitchBackdropOverridden = false

    init(presented: PresentedSession, mediaController: SidebarMediaController) {
        self.presented = presented
        self.mediaController = mediaController
        super.init(nibName: nil, bundle: nil)
    }

    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let view: NSView
        if #available(macOS 26, *) {
            view = NSView()
            view.wantsLayer = true
            view.phiLayer?.setBackgroundColor(.windowOverlayBackground)
            
        } else {
            view = BackdropContainerView { backdrop in
                backdrop.themedBackgroundColor = .windowOverlayBackground
                backdrop.usesThemePalette = true
                backdrop.blendingMode = .behindWindow
            }
        }
        self.view = view
       
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupPaletteBackdropIfNeeded()
        setupStackView()
        setupObserversIfNeeded()
        setupConfigObserverIfNeeded()
        updateHeaderHeight()
        updateChatButtonVisibility()
        updateMemoryButtonVisibility()
        bottomBarSwiftUI.setArchiveHidden(state.isIncognito)
        setContentActive(false)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        didBindDownloadsManager = true
        bottomBarSwiftUI.bindDownloadsManager(state.downloadsManager)
        updateMediaActivation()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let cardWidth = messageCardContainerView.bounds.width
        if cardWidth > 0, abs(cardWidth - measuredMessageCardWidth) > 0.5 {
            updateMessageCardHeight()
        }
        if let bounds = paletteBackdropLayer.superlayer?.bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            paletteBackdropLayer.frame = bounds
            CATransaction.commit()
        }
        updateMediaActivation()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        setMediaPresented(false)
    }

    func refreshFloatingTrafficLights() {
        headerView.refreshFloatingTrafficLights()
    }

    /// Catches trackpad gestures anywhere in the floating panel that no
    /// subview consumed — the tab list's scroll view routes
    /// horizontal-dominant gestures up the chain (see
    /// OverlayScrollView.scrollWheel), and the remaining panel views don't
    /// scroll at all. A sideways swipe switches this window's active Space,
    /// mirroring the docked sidebar.
    override func scrollWheel(with event: NSEvent) {
        // While the create-Space form covers the panel a swipe must not
        // switch out from under it — same guard as the docked sidebar.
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

    /// Mouse back/forward side buttons over the panel switch Space,
    /// mirroring the docked sidebar.
    func handleSideButtonSpaceSwitch(_ event: NSEvent) -> Bool {
        guard createSpaceOverlay == nil, let step = sideButtonSpaceStep(for: event) else { return false }
        return activateAdjacentSpace(by: step, state: state)
    }

    private func setupPaletteBackdropIfNeeded() {
        guard !(view is BackdropContainerView) else { return }
        view.addSubview(paletteBackdropView)
        paletteBackdropView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        paletteBackdropCancellable = presented.themeContext.themeAppearancePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePaletteBackdrop() }
        updatePaletteBackdrop()
    }

    /// As strong as the window's while Tinker makes that one glass.
    private static func panelFill(_ colors: [NSColor]) -> [NSColor] {
        guard let opacity = Tinker.windowGlass()?.themeOpacity else { return colors }
        return ColoredVisualEffectView.glassFill(colors, opacity: opacity)
    }

    private func updatePaletteBackdrop() {
        guard !isSpaceSwitchBackdropOverridden else { return }
        let context = presented.themeContext
        let noise = context.currentTheme.navigationNoise
        let colors = context.currentTheme.navigationColors(for: context.currentAppearance)
            ?? (noise > 0 || Tinker.windowGlass() != nil ? [ThemedColor.windowOverlayBackground.resolve(in: view)] : nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let colors = colors.map(Self.panelFill) else {
            paletteBackdropLayer.isHidden = true
            paletteBackdropColors = nil
            view.phiLayer?.setBackgroundColor(.windowOverlayBackground)
            return
        }
        view.phiLayer?.backgroundColor = nil
        view.layer?.backgroundColor = nil
        if colors != paletteBackdropColors {
            paletteBackdropLayer.setColors(colors)
            paletteBackdropColors = colors
        }
        paletteBackdropLayer.setNoise(noise)
        paletteBackdropLayer.isHidden = false
    }

    private func setupStackView() {
        view.addSubview(mainStackView)
        mainStackView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        // 1. Header
        mainStackView.addArrangedSubview(headerView)
        headerView.snp.makeConstraints { make in
            headerHeightConstraint = make.height.equalTo(73).constraint
            make.leading.trailing.equalToSuperview()
        }

        // The Spaces switch mounts INSIDE the header — below the nav row,
        // above the address bar — matching the docked sidebar (see
        // SidebarViewController.setupStackView). Standalone incognito windows
        // have no Spaces, so skip mounting entirely — same gating as the docked
        // sidebar, including the window that resolves no slot to bind to.
        bindSpaceStripToSession()

        // 2. The presented Space's page: its pinned tabs and tab list.
        mainStackView.addArrangedSubview(pageContainerView)
        pageContainerView.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }
        pageContainerView.setContentHuggingPriority(.defaultLow, for: .vertical)
        pageContainerView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        // 5. Tab list bottom spacer
        mainStackView.addArrangedSubview(createSpacer(height: 3))

        // 6. Message card container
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

        // 7. Bottom Space switcher and toolbar
        mainStackView.addArrangedSubview(spacesStripFooter)
        spacesStripFooter.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
        }

        mainStackView.addArrangedSubview(bottomBarSwiftUI)
        bottomBarSwiftUI.contextMenu = presentedPage?.blankAreaContextMenu
        bottomBarSwiftUI.snp.makeConstraints { make in
            bottomBarHeightConstraint = make.height.equalTo(SidebarBottomBarState.singleRowHeight).constraint
            make.leading.trailing.equalToSuperview()
        }
        bottomBarSwiftUI.onHeightChange = { [weak self] newHeight in
            self?.updateBottomBarHeight(newHeight)
        }

        // 8. Bottom spacer
        mainStackView.addArrangedSubview(createSpacer(height: 8))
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

    private func setupObserversIfNeeded() {
        guard hasSetupObservers == false else { return }
        hasSetupObservers = true

        // In step with the switch, ahead of the sinks below, which all hop
        // to the main queue.
        presented.statePublisher
            .dropFirst()
            .sink { [weak self] _ in self?.presentedStateDidChange() }
            .store(in: &cancellables)

        // Folders toggled in the main sidebar while this list was already active.
        presented.publisher { $0.sidebarCollapsedPublisher }
            .receive(on: DispatchQueue.main)
            .filter { $0 }
            .sink { [weak self] _ in self?.presentedPage?.applyBookmarkExpandedFlags() }
            .store(in: &cancellables)

        presented.publisher { $0.$layoutMode }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)

        presented.publisher { $0.$focusingTab }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tab in
                self?.observeFocusingTabAIChatEnabled(tab)
                self?.updateChatButtonVisibility()
            }
            .store(in: &cancellables)

        // Split membership affects whether the other panes' chat state
        // keeps the button visible. Refresh observers and visibility on every
        // splits change so the button reacts when a tab joins or leaves a
        // split, or a pane is added or removed.
        presented.publisher { $0.$splits }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.observeFocusingTabAIChatEnabled(self.state.focusingTab)
                self.updateChatButtonVisibility()
            }
            .store(in: &cancellables)

        presented.publisher { $0.$groupOverviewState }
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
    }

    private func setupConfigObserverIfNeeded() {
        guard hasSetupConfigObserver == false else { return }
        hasSetupConfigObserver = true
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.bottomBarSwiftUI.setMirrored(SidebarPosition.isOnRight)
                self?.updateChatButtonVisibility()
                self?.updateMemoryButtonVisibility()
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in Tinker.windowGlass() }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !(view is BackdropContainerView) else { return }
                updatePaletteBackdrop()
            }
            .store(in: &cancellables)

        // The Spaces switch row hides while only one Space exists, so its
        // visibility (and the header height that reserves its 32pt) must also
        // re-resolve when Spaces are created or deleted — those arrive via
        // the manager's published list, not UserDefaults (mirrors the docked
        // sidebar's observer).
        SpaceManager.shared.$spaces
            .map(\.count)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSpaceStripPlacement()
            }
            .store(in: &cancellables)
    }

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

        for partner in focusingTabSplitPartners() {
            partner.$aiChatEnabled
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateChatButtonVisibility()
                }
                .store(in: &focusingTabPartnerAIChatEnabledCancellables)
        }
    }

    /// The other panes of the focused tab's split, in slot order; empty when
    /// the focused tab is not in a split.
    private func focusingTabSplitPartners() -> [Tab] {
        guard let tab = state.focusingTab,
              let group = state.splitGroup(forTabId: tab.guid) else {
            return []
        }
        return group.otherTabIds(of: tab.guid).compactMap { partnerId in
            state.tabs.first { $0.guid == partnerId }
        }
    }

    private func updateChatButtonVisibility() {
        let navigationAtTop = PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
        let overviewActive = state.groupOverviewState != nil
        let focusedAIChat = state.focusingTab?.aiChatEnabled ?? false
        // Outside overview, split chat is shared among the panes. Keep the
        // button visible while any pane has chat enabled.
        let partnerAIChat = focusingTabSplitPartners().contains { $0.aiChatEnabled }
        let aiChatEnabled = focusedAIChat || partnerAIChat
        let phiAIEnabled = UserDefaults.standard.bool(forKey: PhiPreferences.AISettings.phiAIEnabled.rawValue)
        let chatSlotReserved = !navigationAtTop && !state.isIncognito && phiAIEnabled
            && PhiPreferences.GeneralSettings.sidebarBottomBarShowsChat.loadValue()
        let shouldHideChat = !chatSlotReserved || overviewActive || !aiChatEnabled
        bottomBarSwiftUI.setChatSlotReserved(chatSlotReserved)
        bottomBarSwiftUI.setChatHidden(shouldHideChat)
    }

    /// Hide the AI memory button when Phi AI is disabled or in incognito mode,
    /// mirroring the docked sidebar (`SidebarViewController`).
    private func updateMemoryButtonVisibility() {
        let phiAIEnabled = UserDefaults.standard.bool(forKey: PhiPreferences.AISettings.phiAIEnabled.rawValue)
        let shouldHideMemory = state.isIncognito || !phiAIEnabled
        bottomBarSwiftUI.setMemoryHidden(shouldHideMemory)
    }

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

    func setMediaPresented(_ presented: Bool) {
        let becamePresented = presented && !isMediaPresented
        isMediaPresented = presented
        updateMediaActivation()
        guard becamePresented else { return }

        // Hidden resident content may retain a provisional SwiftUI height.
        // Remeasure after reveal even when the panel width has not changed.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMediaPresented,
                  !self.view.isHiddenOrHasHiddenAncestor else { return }
            self.view.layoutSubtreeIfNeeded()
            self.updateMessageCardHeight()
        }
    }

    func updateMediaActivation() {
        observeMediaWindowVisibilityIfNeeded()
        let window = view.window
        let active = isMediaPresented && isContentActive && state.sidebarCollapsed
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
            // Matched by identity rather than `object:`: a Combine
            // subscription retains its `object`, and this sidebar stays in
            // its window until the window goes, so the window would never go.
            NotificationCenter.default.publisher(for: name)
                .filter { [weak window] in ($0.object as? NSWindow) === window }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateMediaActivation() }
                .store(in: &mediaWindowVisibilityCancellables)
        }
    }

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

        messageCardContainerView.isHidden = false
        messageCardHostingController.view.isHidden = false
        messageCardPresentation.isPresented = true
        view.layoutSubtreeIfNeeded()

        updateMessageCardHeight(animated: animated)
    }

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

    /// Form the presented page's rows and their geometry before the band
    /// slide starts. The normal debounced height update may otherwise land
    /// during the slide.
    func prepareForSpaceSwitch(timing: SpaceSwitchTiming? = nil) {
        loadViewIfNeeded()
        bindSpaceStripToSession()
        setContentActive(true)
        updateHeaderHeight()
        presentedPage?.prepareContent(timing: timing)
        view.layoutSubtreeIfNeeded()
        timing?.mark("sidebar.initial_layout.end")
    }

    /// Whether the panel can show: false while the column is expanded. The
    /// presented page stops following its Space meanwhile; the others keep
    /// up, so a Space switch finds them formed.
    func setContentActive(_ active: Bool) {
        guard active != isContentActive else {
            updateMediaActivation()
            return
        }
        isContentActive = active
        updateMediaActivation()
        presentedPage?.setContentActive(active)
    }

    // MARK: - Pages

    /// Keeps `page` in the panel, out of sight, formed and following its
    /// Space, so that showing it later costs nothing.
    func host(_ page: SidebarSpacePageViewController) {
        loadViewIfNeeded()
        guard !pageContainerView.pages.contains(where: { $0 === page }) else { return }
        page.sidebar = self
        if pageContainerView.bounds.width == 0 {
            view.layoutSubtreeIfNeeded()
        }
        pageContainerView.host(page)
        page.prepareContent()
    }

    /// Shows `page` over the others without making it the panel's own: a
    /// Space switch slides it in beside the page that is leaving.
    func show(_ page: SidebarSpacePageViewController) {
        host(page)
        pageContainerView.show(page)
    }

    /// Makes `page` the panel's page, and its Space the one the header and
    /// the bottom bar show.
    func present(_ page: SidebarSpacePageViewController) {
        show(page)
        for other in pageContainerView.pages where other !== page {
            pageContainerView.conceal(other)
        }
        presentedPage = page
        page.setContentActive(isContentActive)
        bottomBarSwiftUI.contextMenu = page.blankAreaContextMenu
        presented.present(page.state)
    }

    func conceal(_ page: SidebarSpacePageViewController) {
        pageContainerView.conceal(page)
    }

    /// Takes `page` out of the panel for good: its Space is leaving the window.
    func evict(_ page: SidebarSpacePageViewController) {
        pageContainerView.evict(page)
        page.setContentActive(false)
        if page.sidebar === self { page.sidebar = nil }
        if presentedPage === page { presentedPage = nil }
        if createSpaceSourcePage === page { createSpaceSourcePage = nil }
    }

    var hostedPages: [SidebarSpacePageViewController] { pageContainerView.pages }

    /// The chrome's own state for the Space now presented; everything that
    /// observes it through `presented` has been re-subscribed already.
    private func presentedStateDidChange() {
        headerView.browserState = state
        if didBindDownloadsManager {
            bottomBarSwiftUI.bindDownloadsManager(state.downloadsManager)
        }
        rebindMediaSurface()
        bindSpaceStripToSession()
        updateMemoryButtonVisibility()
        bottomBarSwiftUI.setArchiveHidden(state.isIncognito)
        updateChatButtonVisibility()
        updateHeaderHeight()
    }

    private var didBindDownloadsManager = false
    /// The player answers to the presented Space's surface only.
    private var boundMediaSurface: SidebarMediaController.Surface?

    private func rebindMediaSurface() {
        let surface = mediaSurface
        guard boundMediaSurface != surface else { return }
        if let boundMediaSurface {
            mediaController.setActive(false, on: boundMediaSurface)
        }
        boundMediaSurface = surface
        mediaPlayerView.setThemedContent(SidebarMediaPlayerView(controller: mediaController, surface: surface))
        mediaPlayerView.mediaSurface = surface
        updateMediaActivation()
    }

    private func updateHeaderHeight() {
        let showInSidebar = !PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
        // Reserve the Spaces switch row's height under the exact conditions
        // the header shows the row (see
        // `SidebarHeaderView.updateSpaceSwitchVisibility`), mirroring the
        // docked sidebar's updateHeaderHeight: reserve its band only while
        // shown, and reclaim it when hidden.
        let spacesEnabled = PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
            && state.participatesInSpaces
            && (SpaceManager.shared.spaces.count > 1 || headerView.forcesSpaceSwitchVisible)
        // The floating header keeps its nav row 8pt from the top in every
        // layout, or the column's offset in docked metrics (see
        // SidebarHeaderView.controlRowTopOffset); both bases leave 3pt under
        // the last header row, as the docked one does.
        let base = headerView.controlRowTopOffset + 27 + (showInSidebar ? SidebarHeaderView.addressRowHeight : 0)
        let spacesBandHeight = SidebarHeaderView.spaceSwitchBandHeight(addressInSidebar: showInSidebar)
        // A row moved up into the control row adds no height of its own.
        let reservesSpacesBand = spacesEnabled
            && !spacesStripFooter.isActive
            && !headerView.spaceSwitchSitsInControlRow
        let headerHeight = base + (reservesSpacesBand ? spacesBandHeight : 0)
        headerHeightConstraint?.update(offset: headerHeight)
    }

    /// While the panel covers the docked column during a dock or undock, its
    /// header lays out like the column's (see
    /// `SidebarHeaderView.usesDockedMetrics`). The caller lays out.
    /// Keeps the header's lights through a hand-off; see
    /// `SidebarHeaderView.keepsTrafficLightsForHandOff`.
    func setKeepsTrafficLightsForHandOff(_ keeps: Bool) {
        headerView.keepsTrafficLightsForHandOff = keeps
    }

    func setUsesDockedHeaderMetrics(_ docked: Bool) {
        guard headerView.usesDockedMetrics != docked else { return }
        headerView.usesDockedMetrics = docked
        updateHeaderHeight()
    }

    // MARK: - Create Space Overlay

    /// Inline "Create a Space" form filling the floating panel — the same
    /// per-Space flow the docked sidebar hosts (see
    /// `SidebarViewController.showCreateSpaceOverlay`); while the sidebar is
    /// collapsed the panel IS the sidebar surface, so creation stays inline
    /// instead of detouring through the standalone window. The panel pins
    /// itself open while the form is up (see
    /// `FloatingSidebarHostViewController.scheduleFloatingSidebarHide`).
    private var createSpaceOverlay: ThemedHostingController<CreateSpacePanel>?

    /// `NSTrackingArea` callbacks ignore sibling hit testing, so the covered
    /// sidebar subtrees must leave the tracking system while the form is up.
    private var isCreateSpaceCoveredContentSuppressed = false

    /// Whether the inline create-Space form is up — consulted by the panel's
    /// hide scheduling so a pointer exit can't dismiss the form mid-typing.
    var hasCreateSpaceOverlay: Bool { createSpaceOverlay != nil }

    /// The active Space theme inherited when the form opened, restored on
    /// cancel, after the new target fronts, or when activation fails.
    private var themeBeforeCreateSpacePreview: (context: BrowserThemeContext, theme: Theme)?
    /// The page the form covers. It stays faded until the form is gone, by
    /// then possibly behind another Space's page.
    private weak var createSpaceSourcePage: SidebarSpacePageViewController?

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
            initialThemeId: state.themeContext.currentTheme.id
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
        // Keep the Spaces icon row visible above the form, even with a single
        // Space, and settle its header band before anchoring the overlay.
        headerView.forcesSpaceSwitchVisible = true
        updateHeaderHeight()
        view.layoutSubtreeIfNeeded()
        let stripRow = spacesStripRowView
        let anchorsBelowStrip = stripRow?.superview === headerView && stripRow?.isHidden == false

        // No backdrop, unlike the docked flow: the docked sidebar keeps its
        // content in place and stands a matching visual-effect sheet over it,
        // but that recipe doesn't reproduce THIS panel's background (plain
        // themed layer inside the glass container on macOS 26) and read as
        // the wrong shade. Fading the panel's own content out below the form
        // lets the panel background itself be the sheet — an exact match by
        // construction.
        let host = ThemedHostingController(rootView: panel, themeSource: presented.themeContext)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        // Fill the panel at its current width — never let the form's intrinsic
        // size (the icon grid is wider than a narrow panel) push it wider.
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
        host.view.alphaValue = 0
        createSpaceOverlay = host
        themeBeforeCreateSpacePreview = (state.themeContext, state.themeContext.currentTheme)
        createSpaceSourcePage = presentedPage
        // Keep the visible strip read-only while creating so a pip click cannot
        // switch the form's window away.
        spacesStripSlot?.isCreatingSpace = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.allowsImplicitAnimation = true
            host.view.animator().alphaValue = 1
            setContentFadedForCreateOverlay(true)
        } completionHandler: { [weak self] in
            guard let self, self.createSpaceOverlay != nil else { return }
            self.setCreateSpaceCoveredContentSuppressed(true)
        }
    }

    private func previewCreateSpaceOverlayTheme(_ theme: Theme) {
        guard createSpaceOverlay != nil else { return }
        themeBeforeCreateSpacePreview?.context.setTheme(theme)
    }

    func dismissCreateSpaceOverlay(restorePreviewTheme: Bool = true) {
        guard let host = createSpaceOverlay else { return }
        createSpaceOverlay = nil
        setCreateSpaceCoveredContentSuppressed(false)
        if restorePreviewTheme {
            restoreCreateSpacePreviewTheme()
        }
        spacesStripSlot?.isCreatingSpace = false
        spacesStripSlot?.creatingSpaceIconValue = nil
        // Release forced visibility. Normal Space-count rules take over again.
        headerView.forcesSpaceSwitchVisible = false
        updateSpaceStripPlacement()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            context.allowsImplicitAnimation = true
            host.view.animator().alphaValue = 0
            setContentFadedForCreateOverlay(false)
        }) {
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        // The form no longer pins the panel open; re-run the pointer-driven
        // hide so the panel retracts if the pointer has already left.
        (parent as? FloatingSidebarHostViewController)?.scheduleFloatingSidebarHide()
    }

    /// Keeps every covered sidebar surface out of AppKit's hover/help tracking
    /// while retaining its outer layout container for the form transition.
    private func setCreateSpaceCoveredContentSuppressed(_ suppressed: Bool) {
        guard isCreateSpaceCoveredContentSuppressed != suppressed else { return }
        isCreateSpaceCoveredContentSuppressed = suppressed
        updateMediaActivation()

        if suppressed {
            view.window?.customTooltipController.dismissAll()
        }
        (createSpaceSourcePage ?? presentedPage)?.setCreateSpaceOverlayInteractionSuppressed(suppressed)
        bottomBarSwiftUI.setCreateSpaceOverlayInteractionSuppressed(suppressed)

        if suppressed {
            messageCardPresentation.isPresented = false
            messageCardHostingController.view.isHidden = true
        } else {
            updateMessageCardVisibility(shouldShow: shouldShowMessageCard)
        }
    }

    /// Restores the source Space after the new target fronts, or immediately
    /// when activation fails and the source window remains visible.
    private func restoreCreateSpacePreviewTheme() {
        createSpaceSourcePage = nil
        guard let saved = themeBeforeCreateSpacePreview else { return }
        themeBeforeCreateSpacePreview = nil
        saved.context.setTheme(saved.theme)
    }

    /// Fades the panel content below the strip row while the create-Space
    /// form covers it, so nothing ghosts through the form and the panel's
    /// themed background serves as the form's sheet. Alpha (not `isHidden`)
    /// so the stack layout is untouched and the fade can animate.
    private func setContentFadedForCreateOverlay(_ faded: Bool) {
        let alpha: CGFloat = faded ? 0 : 1
        (createSpaceSourcePage ?? presentedPage)?.view.animator().alphaValue = alpha
        messageCardContainerView.animator().alphaValue = alpha
        bottomBarSwiftUI.animator().alphaValue = alpha
    }

}

// MARK: - SpaceSwitchBandSurface

extension FloatingSidebarViewController: SpaceSwitchBandSurface {
    // Same band as the docked sidebar: the Spaces switch lives in the header
    // (with its own scroll animation), so the push-in band is just the pinned
    // strip and the tab list.
    var spaceSwitchBandViews: [NSView] { presentedPage?.spaceSwitchBandViews ?? [] }
    var spaceSwitchPinnedStrip: NSView { presentedPage?.spaceSwitchPinnedStrip ?? pageContainerView }
    var spaceSwitchBandContainer: NSView { pageContainerView }

    func prepareSpaceSwitchBand(timing: SpaceSwitchTiming? = nil) {
        timing?.mark("sidebar.content_activation.begin")
        prepareForSpaceSwitch(timing: timing)
        presentedPage?.prepareSpaceSwitchBand(timing: timing)
    }

    func rampSpaceTint(fromHex: String?, toHex: String?, duration: TimeInterval) {
        // The floating panel paints no per-Space tint gradient; its themed
        // background follows the window theme ramp that the swap drives
        // (see SpaceWindowSlot.rampWindowTheme).
    }

    /// Added in the band slide's transaction, just as the docked host's fill
    /// is, so a cold Browser's main-thread work cannot stall the background ramp.
    /// The backdrop takes the entering Space's whole look, gradient
    /// included, and ramps to it from what it shows now. `page` is the
    /// entering Space's page of this panel.
    func animateSpaceSwitchBackdrop(to page: SidebarSpacePageViewController,
                                    duration: TimeInterval) {
        let context = page.state.themeContext
        if let effect = (view as? BackdropContainerView)?.backdrop {
            let from = effect.presentedFill
            // Resolve the entering Space's theme rather than the panel's,
            // which follows the leaving Space until the slide lands;
            // unpinned then (`setSpaceSwitchBackdropHidden(false)`).
            effect.subtreeThemeSource = context
            effect.rebindThemeProvider()
            if let from { effect.animateFill(from: from, duration: duration) }
        } else if let layer = view.layer {
            let toColors = context.currentTheme.navigationColors(for: context.currentAppearance)
                ?? [ThemedColor.windowOverlayBackground.resolve(in: page.view)]
            let fromFlat = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            let from = paletteBackdropLayer.isHidden ? fromFlat.map { NavigationPaletteLayer.Fill(primary: $0) }
                : paletteBackdropLayer.presentedFill
            isSpaceSwitchBackdropOverridden = true
            view.phiLayer?.backgroundColor = nil
            layer.backgroundColor = nil
            paletteBackdropLayer.setColors(Self.panelFill(toColors))
            paletteBackdropLayer.setNoise(context.currentTheme.navigationNoise)
            paletteBackdropColors = nil
            paletteBackdropLayer.isHidden = false
            if let from {
                paletteBackdropLayer.animate(from: from, duration: duration,
                                             timing: CAMediaTimingFunction(name: .easeInEaseOut), key: "phi.fillRamp")
            }
        }
    }

    func setSpaceSwitchBackdropHidden(_ hidden: Bool) {
        if let container = view as? BackdropContainerView {
            container.paintsBackdrop = !hidden
            if !hidden, let effect = container.backdrop, effect.subtreeThemeSource != nil {
                effect.subtreeThemeSource = nil
                effect.rebindThemeProvider()
            }
        } else if hidden {
            // Clearing only the layer leaves its theme binding alive. The
            // next ramp tick would paint over the outgoing sliding band.
            isSpaceSwitchBackdropOverridden = true
            paletteBackdropLayer.isHidden = true
            view.phiLayer?.backgroundColor = nil
            view.layer?.backgroundColor = nil
        } else {
            isSpaceSwitchBackdropOverridden = false
            paletteBackdropLayer.removeFillAnimation(forKey: "phi.fillRamp")
            updatePaletteBackdrop()
        }
    }
}

extension FloatingSidebarViewController {
    /// See `SidebarTabListViewController.scrollOffset`.
    var tabListScrollOffset: NSPoint {
        get { presentedPage?.tabListScrollOffset ?? .zero }
        set { presentedPage?.tabListScrollOffset = newValue }
    }
}
