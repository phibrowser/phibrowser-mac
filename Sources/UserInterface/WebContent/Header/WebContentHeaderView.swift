// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit

struct WebContentHeaderView: View {
    @AppStorage(PhiPreferences.GeneralSettings.sidebarPositionKey)
    private var sidebarPosition = SidebarPosition.left.rawValue

    @ObservedObject var state: WebContentHeaderState
    @ObservedObject var downloadViewModel: DownloadButtonViewModel
    var currentTab: Tab?
    var browserState: BrowserState?

    let onSidebarTap: () -> Void
    let onBackTap: () -> Void
    let onForwardTap: () -> Void
    var onBackSecondaryClick: (() -> Void)?
    var onForwardSecondaryClick: (() -> Void)?
    let onRefreshTap: () -> Void
    var onRefreshSecondaryClick: (() -> Void)?
    let onStopLoadingTap: () -> Void
    let onChatTap: () -> Void
    let onFeedbackTap: () -> Void
    let onMemoryTap: () -> Void
    let onDownloadTap: () -> Void
    let onOpenLocationBar: (NSView?) -> Void
    var onAnchorResolved: ((NSView?) -> Void)?
    var onSidebarAnchorResolved: ((NSView?) -> Void)?
    var onChatAnchorResolved: ((NSView?) -> Void)?

    @State private var extensionsModel: WebContentHeaderExtensionsModel
    @State private var isExtensionPopoverShown = false
    /// The header row's measured width, kept outside SwiftUI state: a
    /// sidebar divider drag changes it every frame, and re-rendering the
    /// header (address bar included) at each width cost a fifth of every
    /// drag frame. `trailingFit` is what re-renders, when a width change
    /// moves a trailing item in or out.
    @State private var measuredWidth = MeasuredHeaderWidth()
    @State private var trailingFit: HeaderTrailingArea.WidthFit?
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.colorScheme) private var colorScheme

    init(
        state: WebContentHeaderState,
        downloadViewModel: DownloadButtonViewModel,
        currentTab: Tab?,
        browserState: BrowserState?,
        onSidebarTap: @escaping () -> Void,
        onBackTap: @escaping () -> Void,
        onForwardTap: @escaping () -> Void,
        onBackSecondaryClick: (() -> Void)? = nil,
        onForwardSecondaryClick: (() -> Void)? = nil,
        onRefreshTap: @escaping () -> Void,
        onRefreshSecondaryClick: (() -> Void)? = nil,
        onStopLoadingTap: @escaping () -> Void,
        onChatTap: @escaping () -> Void,
        onFeedbackTap: @escaping () -> Void,
        onMemoryTap: @escaping () -> Void = {},
        onDownloadTap: @escaping () -> Void = {},
        onOpenLocationBar: @escaping (NSView?) -> Void,
        onAnchorResolved: ((NSView?) -> Void)? = nil,
        onSidebarAnchorResolved: ((NSView?) -> Void)? = nil,
        onChatAnchorResolved: ((NSView?) -> Void)? = nil
    ) {
        self.state = state
        self.downloadViewModel = downloadViewModel
        self.currentTab = currentTab
        self.browserState = browserState
        self.onSidebarTap = onSidebarTap
        self.onBackTap = onBackTap
        self.onForwardTap = onForwardTap
        self.onBackSecondaryClick = onBackSecondaryClick
        self.onForwardSecondaryClick = onForwardSecondaryClick
        self.onRefreshTap = onRefreshTap
        self.onRefreshSecondaryClick = onRefreshSecondaryClick
        self.onStopLoadingTap = onStopLoadingTap
        self.onChatTap = onChatTap
        self.onFeedbackTap = onFeedbackTap
        self.onMemoryTap = onMemoryTap
        self.onDownloadTap = onDownloadTap
        self.onOpenLocationBar = onOpenLocationBar
        self.onAnchorResolved = onAnchorResolved
        self.onSidebarAnchorResolved = onSidebarAnchorResolved
        self.onChatAnchorResolved = onChatAnchorResolved
        _extensionsModel = State(wrappedValue: WebContentHeaderExtensionsModel(browserState: browserState))
    }

    var body: some View {
        _ = trailingFit
        return VStack(spacing: 0) {
            Spacer()

            HStack(spacing: 0) {
                leadingButtons
                    .padding(.leading, edgePadding)
                    .layoutPriority(2)

                if state.showAddressBar {
                    WebContentAddressBarView(
                        browserState: browserState,
                        currentTab: currentTab,
                        showBackgroundWhenInactive: false,
                        loadingProgress: state.loadingProgress,
                        isLoading: state.isLoading,
                        isProgressVisible: state.isProgressVisible,
                        backgroundColor: state.pageBackgroundColor.map { Color(nsColor: $0) },
                        allowsWindowDrag: state.allowsWindowDrag,
                        hiddenItems: state.hiddenBalancedItems,
                        onOpenLocationBar: onOpenLocationBar,
                        onAnchorResolved: onAnchorResolved
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 6)
                    .layoutPriority(1)
                }

                Spacer(minLength: 0)

                itemsArea(itemSides.trailing, isTrailing: true)
                    .layoutPriority(2)

                if state.showSidebarButton && isSidebarOnRight {
                    sidebarButton
                        .padding(.leading, Self.trailingSidebarButtonGap)
                        .padding(.trailing, edgePadding)
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newValue in
                measuredWidth.value = newValue
                let fit = currentTrailingFit
                if fit != trailingFit {
                    trailingFit = fit
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
        // Moving the sidebar button between ends changes the trailing room
        // without changing the row's width.
        .onChange(of: isSidebarOnRight) {
            trailingFit = currentTrailingFit
        }
        .onChange(of: state.hiddenBalancedItems) {
            trailingFit = currentTrailingFit
        }
        .environment(\.phiAppearance, state.pageAppearance ?? appearance)
        .environment(\.colorScheme, state.pageAppearance.map { $0.isDark ? .dark : .light } ?? colorScheme)
    }

    private var trailingAvailableWidth: CGFloat {
        max(0, measuredWidth.value - leadingButtonsWidth - trailingSidebarButtonWidth - addressBarReservedWidth)
    }

    /// The sidebar toggle sits on the side the sidebar slides in from.
    private var isSidebarOnRight: Bool {
        sidebarPosition == SidebarPosition.right.rawValue
            && !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
    }

    private var edgePadding: CGFloat {
        state.isInPlaceholderMode ? 8 : 16
    }

    /// Added to the trailing area's own end padding so the gap matches the
    /// leading buttons' spacing.
    private static let trailingSidebarButtonGap: CGFloat = 2

    private var trailingSidebarButtonWidth: CGFloat {
        guard state.showSidebarButton, isSidebarOnRight else { return 0 }
        return Self.trailingSidebarButtonGap + 24 + edgePadding
    }

    private var currentTrailingFit: HeaderTrailingArea.WidthFit {
        HeaderTrailingArea.widthFit(
            availableWidth: trailingAvailableWidth,
            pinnedCount: extensionsModel.visiblePinnedExtensions.count,
            showExtensions: !state.hiddenBalancedItems.contains(.extensions),
            showDownload: state.showDownloadButton,
            showMemory: state.showMemoryButton,
            showLibrary: state.showLibraryButton,
            showArchive: state.showArchiveButton,
            showFeedback: state.showFeedbackButton,
            showChat: state.showChatButton
        )
    }

    private var leadingButtonsWidth: CGFloat {
        var count = 0
        if state.showSidebarButton && !isSidebarOnRight { count += 1 }
        if state.showNavigationButtons {
            count += [BalancedHeaderItems.back, .forward, .reload]
                .filter { !state.hiddenBalancedItems.contains($0) }.count
        }
        let buttonsWidth: CGFloat = count > 0
            ? CGFloat(count) * 24 + CGFloat(count - 1) * 8
            : 0
        return edgePadding + buttonsWidth
    }

    /// Minimum width reserved for the address bar so trailing area doesn't over-expand
    private var addressBarReservedWidth: CGFloat {
        state.showAddressBar ? 200 : 0
    }

    private var sidebarButton: some View {
        NavigationButton(
            systemName: isSidebarOnRight ? "sidebar.right" : "sidebar.left",
            accessibilityLabel: NSLocalizedString("browser.webContentHeader.sidebarButton.accessibilityLabel", value: "Toggle Sidebar", comment: "Web content header - Accessibility description for sidebar toggle button"),
            onAnchorResolved: onSidebarAnchorResolved,
            action: onSidebarTap
        )
    }

    // MARK: - Items

    /// The items shown before and after the address bar.
    private var itemSides: (leading: [HeaderItem], trailing: [HeaderItem]) {
        let sides = state.itemOrder.split(separator: .addressBar, omittingEmptySubsequences: false)
            .map { $0.filter(isShown) }
        return (sides.first ?? [], sides.last ?? [])
    }

    private func isShown(_ item: HeaderItem) -> Bool {
        switch item {
        case .back: return state.showNavigationButtons && !state.hiddenBalancedItems.contains(.back)
        case .forward: return state.showNavigationButtons && !state.hiddenBalancedItems.contains(.forward)
        case .reload: return state.showNavigationButtons && !state.hiddenBalancedItems.contains(.reload)
        case .addressBar: return state.showAddressBar
        case .extensions: return !state.isInPlaceholderMode && !state.hiddenBalancedItems.contains(.extensions)
        case .memory: return state.showMemoryButton
        case .library: return state.showLibraryButton
        case .archive: return state.showArchiveButton
        case .downloads: return state.showDownloadButton
        case .feedback: return state.showFeedbackButton
        case .chat: return state.showChatButton
        }
    }

    private func itemsArea(_ items: [HeaderItem], isTrailing: Bool) -> some View {
        HeaderTrailingArea(
            items: items,
            isTrailing: isTrailing,
            navigationButton: { AnyView(navigationButton($0)) },
            availableWidth: trailingAvailableWidth,
            pinnedExtensions: extensionsModel.visiblePinnedExtensions,
            showExtensions: !state.hiddenBalancedItems.contains(.extensions),
            showDownload: state.showDownloadButton,
            showMemory: state.showMemoryButton,
            showLibrary: state.showLibraryButton,
            showArchive: state.showArchiveButton,
            showFeedback: state.showFeedbackButton,
            showChat: state.showChatButton,
            extensionManager: browserState?.extensionManager,
            browserState: browserState,
            downloadViewModel: downloadViewModel,
            isDownloadPopoverShown: $state.isDownloadPopoverShown,
            isExtensionPopoverShown: $isExtensionPopoverShown,
            onFeedbackTap: onFeedbackTap,
            onChatTap: onChatTap,
            onMemoryTap: onMemoryTap,
            onDownloadTap: onDownloadTap,
            onChatAnchorResolved: onChatAnchorResolved
        )
    }

    private var leadingButtons: some View {
        let items = itemSides.leading
        return HStack(spacing: 8) {
            if state.showSidebarButton && !isSidebarOnRight {
                sidebarButton
            }
            if !items.isEmpty {
                itemsArea(items, isTrailing: false)
            }
        }
    }

    @ViewBuilder
    private func navigationButton(_ item: HeaderItem) -> some View {
        switch item {
        case .back:
            NavigationButton(
                systemName: "chevron.left",
                isEnabled: state.canGoBack,
                accessibilityLabel: NSLocalizedString("browser.webContentHeader.backButton.accessibilityLabel", value: "Back", comment: "Web content header - Accessibility description for back navigation button"),
                onSecondaryClick: onBackSecondaryClick,
                action: onBackTap
            )
        case .forward:
            NavigationButton(
                systemName: "chevron.right",
                isEnabled: state.canGoForward,
                accessibilityLabel: NSLocalizedString("browser.webContentHeader.forwardButton.accessibilityLabel", value: "Forward", comment: "Web content header - Accessibility description for forward navigation button"),
                onSecondaryClick: onForwardSecondaryClick,
                action: onForwardTap
            )
        case .reload:
            RefreshStopNavigationButton(
                isProgressVisible: state.isProgressVisible,
                onRefreshTap: onRefreshTap,
                onRefreshSecondaryClick: onRefreshSecondaryClick,
                onStopLoadingTap: onStopLoadingTap
            )
        default:
            EmptyView()
        }
    }
}

private struct RefreshStopNavigationButton: View {
    let isProgressVisible: Bool
    let onRefreshTap: () -> Void
    var onRefreshSecondaryClick: (() -> Void)?
    let onStopLoadingTap: () -> Void

    @StateObject private var lottieState = LottieAnimationViewState()
    @State private var isHovering = false
    @State private var didPlayRefreshAnimationForCurrentHover = false

    var body: some View {
        ZStack {
            RefreshNavigationButton(lottieState: lottieState, action: onRefreshTap)
                .overlay(SecondaryClickPassthrough(onSecondaryClick: isProgressVisible ? nil : onRefreshSecondaryClick))
                .opacity(isProgressVisible ? 0 : 1)
                .allowsHitTesting(!isProgressVisible)
                .accessibilityHidden(isProgressVisible)

            NavigationButton(
                systemName: "xmark",
                accessibilityLabel: NSLocalizedString("browser.webContentHeader.stopButton.accessibilityLabel", value: "Stop", comment: "Web content header - Accessibility description for stop loading button"),
                action: onStopLoadingTap
            )
            .opacity(isProgressVisible ? 1 : 0)
            .allowsHitTesting(isProgressVisible)
            .accessibilityHidden(!isProgressVisible)
        }
        .frame(width: 24, height: 24)
        .onHover(perform: handleHoverChange)
    }

    private func handleHoverChange(_ hovered: Bool) {
        guard hovered != isHovering else { return }
        isHovering = hovered

        if hovered {
            guard !isProgressVisible else { return }
            didPlayRefreshAnimationForCurrentHover = true
            lottieState.triggerAnimation()
        } else if didPlayRefreshAnimationForCurrentHover {
            didPlayRefreshAnimationForCurrentHover = false
            lottieState.triggerReverseAnimation()
        }
    }
}

private struct RefreshNavigationButton: View {
    @ObservedObject var lottieState: LottieAnimationViewState
    let action: () -> Void

    var body: some View {
        let config = LottieAnimationViewConfig(
            animationName: "refresh",
            size: CGSize(width: 24, height: 24),
            hoverBackgroundColor: Color(nsColor: .sidebarTabHovered),
            cornerRadius: 999,
            animationTrigger: .manual,
            themedTintColor: .custom(light: .black, dark: .white),
            reverseOnHoverExit: true
        )

        LottieAnimationView(config: config, state: lottieState, action: action)
            .accessibilityLabel(NSLocalizedString(
                "browser.webContentHeader.refreshButton.accessibilityLabel",
                value: "Refresh",
                comment: "Web content header - Accessibility description for refresh page button"
            ))
    }
}

// MARK: - Navigation Button

struct NavigationButton: View {
    let systemName: String
    var isEnabled: Bool = true
    var accessibilityLabel: String? = nil
    /// Vertical offset for the hover background relative to the icon (negative moves up).
    var hoverBackgroundOffsetY: CGFloat = 0
    var onAnchorResolved: ((NSView?) -> Void)? = nil
    var onSecondaryClick: (() -> Void)? = nil
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14))
                .foregroundColor(isEnabled ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .themedFill((isHovering && isEnabled) ? .hover : .clear)
                        .frame(width: 24, height: 24)
                        .offset(y: hoverBackgroundOffsetY)
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { hovering in
            isHovering = hovering
        }
        .overlay(SecondaryClickPassthrough(onSecondaryClick: isEnabled ? onSecondaryClick : nil))
        .accessibilityLabel(accessibilityLabel ?? "")
        .background(controlAnchorBackground)
    }

    @ViewBuilder
    private var controlAnchorBackground: some View {
        if let onAnchorResolved {
            HeaderControlAnchorView { view in
                onAnchorResolved(view)
            }
        }
    }
}

struct HeaderControlAnchorView: NSViewRepresentable {
    var onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughAnchorView(frame: .zero)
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

    private final class PassthroughAnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }
}

// MARK: - Preview

#Preview("Default Layout - 40pt") {
    let state = WebContentHeaderState()
    state.showAddressBar = true
    state.showNavigationButtons = true
    state.showChatButton = true
    state.showSidebarButton = true
    state.showFeedbackButton = true
    state.showDownloadButton = true
    state.canGoBack = true
    state.canGoForward = true
    state.loadingProgress = 0.5
    state.isLoading = true

    let downloadViewModel = DownloadButtonViewModel()

    return WebContentHeaderView(
        state: state,
        downloadViewModel: downloadViewModel,
        currentTab: nil,
        browserState: nil,
        onSidebarTap: {},
        onBackTap: {},
        onForwardTap: {},
        onRefreshTap: {},
        onStopLoadingTap: {},
        onChatTap: {},
        onFeedbackTap: {},
        onOpenLocationBar: { _ in }
    )
    .frame(height: 40)
    .border(Color.green, width: 2)
}

#Preview("Tall Layout - 60pt") {
    let state = WebContentHeaderState()
    state.showAddressBar = true
    state.showNavigationButtons = true
    state.showChatButton = true
    state.showSidebarButton = false
    state.showFeedbackButton = true
    state.canGoBack = false
    state.canGoForward = true
    state.loadingProgress = 0

    let downloadViewModel = DownloadButtonViewModel()

    return WebContentHeaderView(
        state: state,
        downloadViewModel: downloadViewModel,
        currentTab: nil,
        browserState: nil,
        onSidebarTap: {},
        onBackTap: {},
        onForwardTap: {},
        onRefreshTap: {},
        onStopLoadingTap: {},
        onChatTap: {},
        onFeedbackTap: {},
        onOpenLocationBar: { _ in }
    )
    .frame(height: 60)
    .border(Color.green, width: 2)
}

#Preview("Compact - 30pt") {
    let state = WebContentHeaderState()
    state.showAddressBar = true
    state.showNavigationButtons = true
    state.showChatButton = false
    state.showSidebarButton = false
    state.canGoBack = true
    state.canGoForward = false
    state.loadingProgress = 1.0
    state.isLoading = true

    let downloadViewModel = DownloadButtonViewModel()

    return WebContentHeaderView(
        state: state,
        downloadViewModel: downloadViewModel,
        currentTab: nil,
        browserState: nil,
        onSidebarTap: {},
        onBackTap: {},
        onForwardTap: {},
        onRefreshTap: {},
        onStopLoadingTap: {},
        onChatTap: {},
        onFeedbackTap: {},
        onOpenLocationBar: { _ in }
    )
    .frame(height: 30)
    .border(Color.green, width: 2)
}

/// Plain storage for `WebContentHeaderView`'s measured width, so writing it
/// does not re-render the header.
private final class MeasuredHeaderWidth {
    /// Unbounded until measured: every trailing item fits.
    var value: CGFloat = 10000
}
