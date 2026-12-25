// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import Combine
import AppKit

final class WebContentAddressBarViewModel: ObservableObject {
    @Published var displayText: String = ""
    @Published var addressBarWidth: CGFloat = 0
    @Published var isInPlaceholderMode: Bool = false
    /// Whether the reader affordance applies to this tab. Mirrors
    /// `Tab.isReaderOfferable`: a matching site rule, or Mozilla's
    /// readerability heuristic passing in the live page.
    @Published var isReaderApplicable: Bool = false
    @Published var isReaderViewActive: Bool = false
    @Published var adaptiveDarkMode: AdaptiveDarkModePageState = .inactive
    @Published var isAnnouncingAdaptiveDarkMode = false

    private weak var browserState: BrowserState?
    private var cancellables = Set<AnyCancellable>()
    private var lastMeasuredWidth: CGFloat = 0

    init(browserState: BrowserState?, currentTab: Tab?) {
        self.browserState = browserState
        bind(currentTab: currentTab)
    }

    func bind(currentTab: Tab?) {
        cancellables.removeAll()

        // Placeholder-mode sink: blank text on enter, restore on exit. Lives
        // outside the `guard let tab` so it stays subscribed even when the
        // shell sets currentTab=nil.
        if let browserState {
            browserState.$isInPlaceholderMode
                .combineLatest(browserState.$pendingSplitPreview)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isPlaceholder, preview in
                    guard let self else { return }
                    self.isInPlaceholderMode = isPlaceholder
                    if isPlaceholder || (preview != nil && preview?.partnerTabId == currentTab?.guid) {
                        self.displayText = ""
                    } else if let url = currentTab?.url {
                        let alwaysShowURLPath = PhiPreferences.GeneralSettings.alwaysShowURLPath.loadValue()
                        self.displayText = self.formattedDisplayText(urlString: url, alwaysShowURLPath: alwaysShowURLPath)
                    } else {
                        self.displayText = ""
                    }
                }
                .store(in: &cancellables)
        }

        guard let tab = currentTab else {
            displayText = ""
            isReaderApplicable = false
            isReaderViewActive = false
            adaptiveDarkMode = .inactive
            isAnnouncingAdaptiveDarkMode = false
            return
        }

        tab.$isReaderOfferable
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .assign(to: \.isReaderApplicable, on: self)
            .store(in: &cancellables)

        // "In the reader" is the Phi Reader extension's page being shown in
        // the tab; the extension reports it over the bridge.
        tab.$extensionReaderActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .assign(to: \.isReaderViewActive, on: self)
            .store(in: &cancellables)

        tab.$adaptiveDarkMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .assign(to: \.adaptiveDarkMode, on: self)
            .store(in: &cancellables)

        tab.$isAnnouncingAdaptiveDarkMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .assign(to: \.isAnnouncingAdaptiveDarkMode, on: self)
            .store(in: &cancellables)

        let alwaysShowURLPathPublisher = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .map { _ in
                PhiPreferences.GeneralSettings.alwaysShowURLPath.loadValue()
            }
            .prepend(PhiPreferences.GeneralSettings.alwaysShowURLPath.loadValue())
            .removeDuplicates()

        let overviewActivePublisher = browserState?.$groupOverviewState
            .map { $0 != nil }
            .prepend(browserState?.groupOverviewState != nil)
            .removeDuplicates()
            .eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher()

        tab.$url
            .removeDuplicates()
            .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
            .combineLatest(alwaysShowURLPathPublisher, overviewActivePublisher)
            .map { [weak self] urlString, alwaysShowURLPath, overviewActive in
                guard !overviewActive else { return "" }
                return self?.formattedDisplayText(urlString: urlString ?? "", alwaysShowURLPath: alwaysShowURLPath) ?? ""
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                // Skip writes during placeholder mode so the placeholder sink
                // (which blanks displayText) is not raced by a stale URL update.
                guard self?.browserState?.isInPlaceholderMode != true else { return }
                if let preview = self?.browserState?.pendingSplitPreview,
                   preview.partnerTabId == tab.guid {
                    self?.displayText = ""
                    return
                }
                self?.displayText = text
            }
            .store(in: &cancellables)
    }

    private func formattedDisplayText(urlString: String, alwaysShowURLPath: Bool) -> String {
        // A reader page stands in for its article: show the article's URL.
        let urlString = ReaderExtensionBridge.sourceURLString(fromReaderPageURL: urlString) ?? urlString
        guard !urlString.isEmpty else {
            return ""
        }
        guard !urlString.isNTP else {
            return ""
        }
        if alwaysShowURLPath {
            return removingTrailingSlashIfNeeded(from: displayURLWithoutScheme(urlString))
        }
        return removingTrailingSlashIfNeeded(from: URLProcessor.displayName(for: urlString))
    }

    private func displayURLWithoutScheme(_ urlString: String) -> String {
        let brandedURL = URLProcessor.phiBrandEnsuredUrlString(urlString)
        if let components = URLComponents(string: brandedURL),
           let host = components.host {
            let displayHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let portSuffix = components.port.map { ":\($0)" } ?? ""
            let path = components.percentEncodedPath
            let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
            let fragment = components.percentEncodedFragment.map { "#\($0)" } ?? ""
            return "\(displayHost)\(portSuffix)\(path)\(query)\(fragment)"
        }
        if let range = brandedURL.range(of: "://") {
            let withoutScheme = String(brandedURL[range.upperBound...])
            if withoutScheme.hasPrefix("www.") {
                return String(withoutScheme.dropFirst(4))
            }
            return withoutScheme
        }
        return brandedURL
    }

    private func removingTrailingSlashIfNeeded(from text: String) -> String {
        guard text.count > 1 else {
            return text
        }
        var result = text
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    func updateWidth(_ width: CGFloat) {
        guard width > 0 else { return }
        if abs(width - lastMeasuredWidth) < 0.5 { return }
        lastMeasuredWidth = width
        addressBarWidth = width
    }
}

struct AddressBarAnchorView: NSViewRepresentable {
    var onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            onResolve(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onResolve(nsView)
        }
    }
}

struct WebContentAddressBarView: View {
    private let browserState: BrowserState?
    private let currentTab: Tab?
    private let showBackgroundWhenInactive: Bool
    private let loadingProgress: Double
    private let isLoading: Bool
    private let isProgressVisible: Bool
    private let backgroundColor: Color?
    private let allowsWindowDrag: Bool
    private let hiddenButtons: HeaderButtons
    private let itemOrder: [AddressBarItem]
    private let onOpenLocationBar: (NSView?) -> Void

    @StateObject private var viewModel: WebContentAddressBarViewModel
    @State private var isHovering = false
    /// A tap on the trailing controls' area shows them for touch, which has
    /// no hover.
    @State private var isTouchRevealed = false
    @State private var touchRevealHideTask: Task<Void, Never>?
    @State private var anchorView: NSView?
    @State private var isMenuShown = false
    @State private var menuAnchorView: NSView?
    @State private var memoryMenuAnchorView: NSView?
    @State private var isMemoryMenuShown = false
    @State private var isMemoryButtonHovering = false
    @State private var siteMemoryStatus = SiteMemoryMenuActions.CollectionStatus.collecting
    @State private var showCopyConfirmation = false
    @StateObject private var lottieState = LottieAnimationViewState()
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @AppStorage(PhiPreferences.GeneralSettings.interfaceTextSizeKey)
    private var interfaceTextSize: InterfaceTextSize = .standard
    @AppStorage(Tinker.Key.addressBarTextSize.rawValue) private var tinkerTextSize: Int?

    private var textSize: InterfaceTextSize {
        tinkerTextSize.map(InterfaceTextSize.init(titleSize:)) ?? interfaceTextSize
    }

    private let onAnchorResolved: ((NSView?) -> Void)?

    init(
        browserState: BrowserState?,
        currentTab: Tab?,
        showBackgroundWhenInactive: Bool,
        loadingProgress: Double,
        isLoading: Bool,
        isProgressVisible: Bool = false,
        backgroundColor: Color? = nil,
        allowsWindowDrag: Bool = false,
        hiddenButtons: HeaderButtons = [],
        itemOrder: [AddressBarItem] = AddressBarItem.allCases,
        onOpenLocationBar: @escaping (NSView?) -> Void,
        onAnchorResolved: ((NSView?) -> Void)? = nil
    ) {
        self.browserState = browserState
        self.currentTab = currentTab
        self.showBackgroundWhenInactive = showBackgroundWhenInactive
        self.loadingProgress = loadingProgress
        self.isLoading = isLoading
        self.isProgressVisible = isProgressVisible
        self.backgroundColor = backgroundColor
        self.allowsWindowDrag = allowsWindowDrag
        self.hiddenButtons = hiddenButtons
        self.itemOrder = itemOrder
        self.onOpenLocationBar = onOpenLocationBar
        self.onAnchorResolved = onAnchorResolved
        _viewModel = StateObject(wrappedValue: WebContentAddressBarViewModel(
            browserState: browserState,
            currentTab: currentTab
        ))
    }

    var body: some View {
        let sides = itemSides
        HStack(spacing: 0) {
            if !sides.leading.isEmpty {
                // Hidden like the trailing ones, these would leave an unexplained gap.
                controls(sides.leading, isShown: true)
            }

            HStack(spacing: 8) {
                Text(displayText)
                    .font(.system(size: textSize.fontSize(InterfaceTextSize.Base.Font.title)))
                    .foregroundColor(displayTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(maxHeight: .infinity)
            .allowsHitTesting(false)
            // The leading padding and the gap before the trailing controls
            // belong to the text region, so the click surface covers every
            // point between the controls and none of them.
            .padding(.leading, sides.leading.isEmpty ? 12 : 8)
            .padding(.trailing, viewModel.isInPlaceholderMode ? 0 : 8)
            .background(WebContentAddressBarDragSurface(allowsWindowDrag: allowsWindowDrag) {
                onOpenLocationBar(anchorView)
            })

            if !viewModel.isInPlaceholderMode {
                controls(sides.trailing, isShown: isHoverActive || isMenuShown)
                    .overlay { touchRevealSurface }
            }
        }
        .frame(height: textSize.rowHeight(InterfaceTextSize.Base.Height.addressBar))
        .background(progressBackgroundInline)
        .background(backgroundShape)
        .background(anchorBackground)
        .overlay(alignment: .bottom) {
            AddressBarProgressBarView(
                progress: effectiveLoadingProgress,
                isVisible: isProgressVisible
            )
            .frame(height: 1)
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .background(widthReader)
        .onChange(of: currentTab.map(ObjectIdentifier.init)) { _, _ in
            viewModel.bind(currentTab: currentTab)
        }
        .onChange(of: isMenuShown) { _, isShown in
            if !isShown, isTouchRevealed {
                scheduleTouchRevealHide()
            }
        }
        .clipShape(Capsule())
    }

    /// The controls shown before and after the text.
    private var itemSides: (leading: [AddressBarItem], trailing: [AddressBarItem]) {
        guard !viewModel.isInPlaceholderMode else { return ([], []) }
        let sides = itemOrder.split(separator: .text, omittingEmptySubsequences: false)
            .map { $0.filter { item in item.button.map { !hiddenButtons.contains($0) } ?? true } }
        return (sides.first ?? [], sides.last ?? [])
    }

    private func controls(_ items: [AddressBarItem], isShown: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                switch item {
                case .text: EmptyView()
                case .reader: readerButton(isShown: isShown)
                case .siteMemories: memoryMenuButton(isShown: isShown)
                case .copyURL: copyURLButton(isShown: isShown)
                case .menu: menuButton(isShown: isShown)
                case .adaptiveTint: adaptiveDarkModeButton(isShown: isShown)
                }
            }
        }
    }

    private var isHoverActive: Bool {
        isHovering || isTouchRevealed
    }

    /// Takes the first touch tap on the hidden controls so it only reveals
    /// them; once shown, taps reach the controls.
    @ViewBuilder
    private var touchRevealSurface: some View {
        if #available(macOS 27, *) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(TapGesture(count: 1, inputKinds: .directTouch).onEnded {
                    isTouchRevealed = true
                    scheduleTouchRevealHide()
                })
                .allowsHitTesting(!isHoverActive && !isMenuShown)
        }
    }

    /// Hides the touch reveal after a few seconds. A menu opened from these
    /// controls keeps the bar in its hover state, as it does for the pointer;
    /// the countdown restarts when the menu closes.
    private func scheduleTouchRevealHide() {
        touchRevealHideTask?.cancel()
        touchRevealHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !isMenuShown else { return }
            isTouchRevealed = false
        }
    }

    private var backgroundShape: some View {
        // Placeholder mode shows the inactive background so users can spot
        // the address bar without hovering — it'd otherwise be a blank patch.
        let baseColor = (showBackgroundWhenInactive || viewModel.isInPlaceholderMode)
            ? Color(.sidebarTabHovered)
            : (backgroundColor == nil
               ? ThemedColor.windowBackground.swiftUIColor(theme: theme, appearance: appearance)
               : .clear)
        let hoverColor = Color(.sidebarTabHoveredColorEmphasized)
        let shouldHighlight = isHoverActive || isMenuShown
        return Capsule()
            .fill(shouldHighlight ? hoverColor : baseColor)
    }

    /// Progress background rendered in `.background()` so it never changes layout.
    private var progressBackgroundInline: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let clampedProgress = min(max(effectiveLoadingProgress, 0), 1)
            let baseColor = ThemedColor.themeColor.swiftUIColor(
                theme: theme,
                appearance: appearance
            )
            let backgroundLead: CGFloat = 100
            let progressWidth = totalWidth * clampedProgress
            let backgroundWidth = min(totalWidth, progressWidth + backgroundLead)

            if isProgressVisible && clampedProgress > 0 && totalWidth > 0 {
                LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(0.0), location: 0),
                        .init(color: baseColor.opacity(0.2), location: 0.8),
                        .init(color: baseColor.opacity(0.0), location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: backgroundWidth, height: proxy.size.height)
                .clipShape(Capsule())
                .animation(.easeInOut(duration: 0.2), value: clampedProgress)
            }
        }
        .allowsHitTesting(false)
    }

    private var displayText: String {
        if viewModel.isInPlaceholderMode {
            return NSLocalizedString("browser.webContentAddressBar.emptyWindowPlaceholder", value: "Search or Enter URL", comment: "Web content address bar - Placeholder text shown when window has no tab")
        }
        if viewModel.displayText.isEmpty {
            return ""
        }
        if viewModel.isAnnouncingAdaptiveDarkMode, viewModel.adaptiveDarkMode.isDarkened,
           browserState?.isIncognito == false {
            return AdaptiveDarkModePageState.announcementText
        }
        return viewModel.displayText
    }

    private var displayTextColor: Color {
        if viewModel.isInPlaceholderMode {
            // Match SideAddressBar's placeholder text — system standard placeholder
            // color is weaker than textSecondary and signals "fill me in" affordance.
            return Color(NSColor.placeholderTextColor)
        }
        return viewModel.displayText.isEmpty
            ? ThemedColor.textSecondary.swiftUIColor(theme: theme, appearance: appearance)
            : ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance)
    }

    private var isNTP: Bool {
        currentTab?.isNTP == true
    }

    private var effectiveLoadingProgress: Double {
        if isNTP || !isLoading {
            return 0
        }
        return loadingProgress
    }

    private var widthReader: some View {
        GeometryReader { proxy in
            Color.clear
                .preference(key: AddressBarWidthPreferenceKey.self, value: proxy.size.width)
        }
        .onPreferenceChange(AddressBarWidthPreferenceKey.self) { width in
            viewModel.updateWidth(width)
        }
    }

    private var anchorBackground: some View {
        AddressBarAnchorView { view in
            anchorView = view
            onAnchorResolved?(view)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func readerButton(isShown: Bool) -> some View {
        if viewModel.isReaderApplicable {
            ReaderButtonView(
                isActive: viewModel.isReaderViewActive,
                isAddressBarHovering: isShown,
                isMenuShown: isMenuShown,
                action: {
                    anchorView?.window?.customTooltipController.dismissAll()
                    guard let tab = currentTab else { return }
                    browserState?.toggleReaderView(for: tab, from: .addressBar)
                }
            )
            .customTooltip {
                CommandShortcutTooltipContent(
                    title: NSLocalizedString("browser.webContentAddressBar.readerViewTooltip", value: "Reader View", comment: "Reader View shortcut tooltip title in the address bar"),
                    command: .PHI_TOGGLE_READER
                )
            }
        }
    }

    /// Shown during the tab's announcement, otherwise hover-gated like the
    /// other controls.
    @ViewBuilder
    private func adaptiveDarkModeButton(isShown: Bool) -> some View {
        // No button in private windows: the choice would persist beyond them.
        if viewModel.adaptiveDarkMode != .inactive, browserState?.isIncognito == false {
            let isShown = viewModel.isAnnouncingAdaptiveDarkMode || isShown
            AdaptiveDarkModeButtonView(
                state: viewModel.adaptiveDarkMode,
                action: { currentTab?.toggleAdaptiveDarkMode() }
            )
            .opacity(isShown ? 1 : 0)
            .animation(.easeInOut(duration: 0.15), value: isShown)
        }
    }

    @ViewBuilder
    private func memoryMenuButton(isShown: Bool) -> some View {
        if let browserState,
           SiteMemoryMenuActions(
            urlString: currentTab?.url ?? "", profileID: browserState.profileId,
            isIncognito: browserState.isIncognito,
            isPhiAIEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue(),
            service: nil
           ) != nil {
            let title = NSLocalizedString("browser.webContentAddressBar.manageSiteMemoriesTooltip", value: "Manage Site Memories", comment: "Address bar - Button tooltip for opening memory controls for the current website")
            Button {
                anchorView?.window?.customTooltipController.dismissAll()
                WebContentAddressBarMenuPresenter.presentMemoryMenu(
                    browserState: browserState,
                    currentTab: currentTab,
                    anchorView: memoryMenuAnchorView
                ) { isPresented in
                    isMemoryMenuShown = isPresented
                    isMenuShown = isPresented
                }
            } label: {
                Image(siteMemoryStatus.imageName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color(.sidebarTabHovered))
                        .opacity(isMemoryButtonHovering || isMemoryMenuShown ? 1 : 0))
            }
            .buttonStyle(.plain)
            .background(AddressBarAnchorView { memoryMenuAnchorView = $0 }.allowsHitTesting(false))
            .onHover { isMemoryButtonHovering = $0 }
            .opacity(isShown ? 1 : 0)
            .animation(.easeInOut(duration: 0.15), value: isShown)
            .accessibilityLabel(title)
            .onAppear(perform: refreshSiteMemoryStatus)
            .onChange(of: currentTab?.url) { refreshSiteMemoryStatus() }
            .onReceive(NotificationCenter.default.publisher(for: .siteMemoryCollectionDidChange)
                .merge(with: NotificationCenter.default.publisher(for: .mainAccountChanged))
                .receive(on: DispatchQueue.main)) { _ in refreshSiteMemoryStatus() }
            .customTooltip(siteMemoryStatus.tooltip)
        }
    }

    private func refreshSiteMemoryStatus() {
        siteMemoryStatus = SiteMemoryMenuActions.current(
            browserState: browserState, urlString: currentTab?.url ?? "")?.collectionStatus ?? .collecting
    }

    @ViewBuilder
    private func copyURLButton(isShown: Bool) -> some View {
        CopyURLButtonView(
            browserState: browserState,
            currentTab: currentTab,
            showCopyConfirmation: $showCopyConfirmation,
            isAddressBarHovering: isShown,
            isMenuShown: isMenuShown,
            dismissTooltip: {
                anchorView?.window?.customTooltipController.dismissAll()
            }
        )
        .customTooltip {
            CommandShortcutTooltipContent(
                title: NSLocalizedString("browser.webContentAddressBar.copyURLTooltip", value: "Copy URL", comment: "Copy URL shortcut tooltip title"),
                command: .PHI_COPY_URL
            )
        }
    }

    private func menuButton(isShown: Bool) -> some View {
        let config = LottieAnimationViewConfig(
            animationName: "extension-button",
            size: CGSize(width: 22, height: 22),
            hoverBackgroundColor: Color(.sidebarTabHovered),
            cornerRadius: 999,
            animationTrigger: .onHoverEnter,
            themedTintColor: .textPrimary,
            reverseOnHoverExit: true
        )

        return ZStack {
            Circle()
                .fill(Color(.sidebarTabHovered))
                .frame(width: 24, height: 24)
                .opacity(isMenuShown && !isMemoryMenuShown ? 1 : 0)

            LottieAnimationView(config: config, state: lottieState) {
                presentAddressBarMenu()
            }
            .background(
                AddressBarAnchorView { view in
                    menuAnchorView = view
                }
                .allowsHitTesting(false)
            )
        }
        .frame(width: 24, height: 24)
        .opacity(isShown ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: isShown)
    }

    private func presentAddressBarMenu() {
        WebContentAddressBarMenuPresenter.present(
            browserState: browserState,
            currentTab: currentTab,
            anchorView: menuAnchorView
        ) { isPresented in
            isMenuShown = isPresented
        }
    }

}

/// Installs `WebContentAddressBarDragView` behind the Content Address Bar's
/// leading text region (same shape as the pinned-extension reorder surface).
private struct WebContentAddressBarDragSurface: NSViewRepresentable {
    let allowsWindowDrag: Bool
    let onClick: () -> Void

    func makeNSView(context: Context) -> WebContentAddressBarDragView {
        WebContentAddressBarDragView()
    }

    func updateNSView(_ nsView: WebContentAddressBarDragView, context: Context) {
        nsView.allowsWindowDrag = allowsWindowDrag
        nsView.onClick = onClick
    }
}

/// AppKit owner of the Content Address Bar's left-button click and window
/// drag. A press released within `dragThreshold` points of where it started,
/// measured in screen space, opens the omnibox. A press that travels further
/// is a drag and never opens it: from that point the window follows the
/// pointer when `allowsWindowDrag` is set (Balanced), and nothing happens
/// otherwise. Hover, right-clicks and scrolls fall through to the SwiftUI bar
/// beneath, which keeps its hover highlight and hover-gated controls.
final class WebContentAddressBarDragView: NSView {
    var allowsWindowDrag = false
    var onClick: (() -> Void)?

    /// Matches the click-vs-drag threshold of the sidebar's empty area and
    /// the pinned-extension reorder surface.
    private static let dragThreshold: CGFloat = 5

    private var mouseDownScreenLocation: NSPoint?
    private var hasCrossedDragThreshold = false

    static func claimsEvent(ofType type: NSEvent.EventType?) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return true
        default:
            return false
        }
    }

    static func isClick(from mouseDownLocation: NSPoint, to mouseUpLocation: NSPoint) -> Bool {
        abs(mouseUpLocation.x - mouseDownLocation.x) <= dragThreshold
            && abs(mouseUpLocation.y - mouseDownLocation.y) <= dragThreshold
    }

    /// Keeps the window's background drag off the bar: the press belongs to
    /// this surface, which moves the window only explicitly.
    override var mouseDownCanMoveWindow: Bool { false }

    // Keep the activation click so mouseUp can open the omnibox.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil,
              Self.claimsEvent(ofType: NSApp.currentEvent?.type) else {
            return nil
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownScreenLocation = window?.convertPoint(toScreen: event.locationInWindow)
        hasCrossedDragThreshold = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !hasCrossedDragThreshold,
              let window,
              let mouseDownScreenLocation,
              !Self.isClick(
                from: mouseDownScreenLocation,
                to: window.convertPoint(toScreen: event.locationInWindow)
              ) else {
            return
        }
        // Crossing the threshold consumes the gesture (the pinned-extension
        // reorder surface's rule). The window drag starts only now because on
        // macOS 27 performDrag(with:) can return before the release, so a
        // click cannot be decided after it; a full-screen window cannot move.
        hasCrossedDragThreshold = true
        if allowsWindowDrag, !window.styleMask.contains(.fullScreen) {
            window.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownScreenLocation = nil }
        guard !hasCrossedDragThreshold,
              let mouseDownScreenLocation,
              let mouseUpScreenLocation = window?.convertPoint(toScreen: event.locationInWindow),
              Self.isClick(from: mouseDownScreenLocation, to: mouseUpScreenLocation) else {
            return
        }
        onClick?()
    }
}

/// Address-bar affordance for Reader View.
///
/// Hover-gated like `CopyURLButtonView`, except it stays visible while Reader
/// View is on so the selected state doesn't disappear with the pointer.
private struct ReaderButtonView: View {
    let isActive: Bool
    let isAddressBarHovering: Bool
    let isMenuShown: Bool
    let action: () -> Void

    @State private var isButtonHovering = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color(.sidebarTabHovered))
                    .frame(width: 24, height: 24)
                    .opacity((isButtonHovering || isActive) ? 1 : 0)

                Image(systemName: "doc.plaintext")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        ThemedColor.textPrimary.swiftUIColor(theme: theme,
                                                             appearance: appearance))
            }
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .onHover { hovering in
            isButtonHovering = hovering
        }
        .opacity((isAddressBarHovering || isMenuShown || isActive) ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: isAddressBarHovering || isMenuShown)
        .animation(.easeInOut(duration: 0.15), value: isButtonHovering)
        .animation(.easeInOut(duration: 0.15), value: isActive)
    }
}

private struct AdaptiveDarkModeButtonView: View {
    let state: AdaptiveDarkModePageState
    let action: () -> Void

    @State private var isButtonHovering = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color(.sidebarTabHovered))
                    .opacity(isButtonHovering ? 1 : 0)
                if let icon = state.icon {
                    Image(nsImage: icon)
                        .renderingMode(.template)
                        .foregroundStyle(ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance))
                        .opacity(state.isDarkened ? 1 : 0.4)
                }
            }
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .onHover { isButtonHovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: state)
        .help(state.buttonTitle)
        .accessibilityLabel(state.buttonTitle)
        .accessibilityIdentifier("addressBar.adaptiveDarkMode")
    }
}

private struct CopyURLButtonView: View {
    let browserState: BrowserState?
    let currentTab: Tab?
    @Binding var showCopyConfirmation: Bool
    let isAddressBarHovering: Bool
    let isMenuShown: Bool
    let dismissTooltip: () -> Void

    @State private var isButtonHovering = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    /// The page in front of this bar: a presented peek's, not the opener
    /// hidden behind the panel, so the button agrees with ⌘⇧C (`PHI_COPY_URL`).
    private var copyURLString: String? {
        browserState?.addressBarCopyURLString(for: currentTab)
            ?? BrowserState.copyURLString(forAddressBarShowing: currentTab)
    }

    var body: some View {
        let iconName = showCopyConfirmation ? "checkmark" : "link"
        let iconColor = showCopyConfirmation
            ? ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance)
            : ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance)

        Button {
            dismissTooltip()
            guard let urlString = copyURLString else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urlString, forType: .string)
            showCopyConfirmation = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                showCopyConfirmation = false
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(.sidebarTabHovered))
                    .frame(width: 24, height: 24)
                    .opacity(isButtonHovering ? 1 : 0)

                Image(systemName: iconName)
                    .contentTransition(.symbolEffect(.replace, options: .speed(3)))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(iconColor)
            }
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .onHover { hovering in
            isButtonHovering = hovering
        }
        .opacity((isAddressBarHovering || isMenuShown) ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: isAddressBarHovering || isMenuShown)
        .animation(.easeInOut(duration: 0.15), value: isButtonHovering)
    }
}

private struct AddressBarWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct AddressBarProgressBarView: View {
    let progress: Double
    let isVisible: Bool
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let clampedProgress = min(max(progress, 0), 1)
            let progressWidth = width * clampedProgress
            let baseColor = ThemedColor.themeColor.swiftUIColor(
                theme: theme,
                appearance: appearance
            )
            let backgroundColor = ThemedColor.windowBackground.swiftUIColor(
                theme: theme,
                appearance: appearance
            )
            let fadeStart: Double = 0.3
            let fadeRange: Double = 0.2
            let gradientOpacity = max(0, min(1, (clampedProgress - fadeStart) / fadeRange))

            ZStack(alignment: .leading) {
                if isVisible && clampedProgress > 0 {
                    Capsule()
                        .fill(baseColor)
                        .frame(width: progressWidth, height: height)
                        .opacity(1 - gradientOpacity)

                    LinearGradient(
                        colors: [backgroundColor, baseColor],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: progressWidth, height: height)
                    .clipShape(Capsule())
                    .opacity(gradientOpacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: clampedProgress)
        }
    }
}

#if DEBUG
#Preview("AddressBar Progress States") {
    VStack(spacing: 12) {
        WebContentAddressBarView(
            browserState: nil,
            currentTab: nil,
            showBackgroundWhenInactive: false,
            loadingProgress: 0.1,
            isLoading: true,
            onOpenLocationBar: { _ in }
        )
        .frame(height: 26)

        WebContentAddressBarView(
            browserState: nil,
            currentTab: nil,
            showBackgroundWhenInactive: false,
            loadingProgress: 0.6,
            isLoading: true,
            onOpenLocationBar: { _ in }
        )
        .frame(height: 26)

        WebContentAddressBarView(
            browserState: nil,
            currentTab: nil,
            showBackgroundWhenInactive: false,
            loadingProgress: 0.9,
            isLoading: true,
            onOpenLocationBar: { _ in }
        )
        .frame(height: 26)

        WebContentAddressBarView(
            browserState: nil,
            currentTab: nil,
            showBackgroundWhenInactive: false,
            loadingProgress: 1.0,
            isLoading: false,
            onOpenLocationBar: { _ in }
        )
        .frame(height: 26)
    }
    .padding()
}
#endif
