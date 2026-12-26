// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import Combine
import PostHog

@MainActor
enum FeatureEntryAnalytics {
    enum Button: String, CaseIterable {
        case chat
        case memory
        case download
        case organizeTabs = "organize_tabs"
    }

    enum Surface: String, CaseIterable {
        case sidebar
        case webContentHeader = "web_content_header"
    }

    static func capture(_ button: Button, surface: Surface) {
        PostHogSDK.shared.capture("feature_entry_tapped", properties: [
            "button": button.rawValue,
            "surface": surface.rawValue,
        ])
    }
}

/// State model for the sidebar bottom bar.
class SidebarBottomBarState: ObservableObject {
    /// Single-row height.
    static let singleRowHeight: CGFloat = 24
    /// Two-row height.
    static let doubleRowHeight: CGFloat = 54
    /// Spacing between the two rows.
    static let rowSpacing: CGFloat = 6
    
    /// Legacy compact layout flag, kept for compatibility.
    @Published var isCompact: Bool = false
    
    /// Whether the feedback button is hidden for the current access mode.
    @Published var isFeedbackHidden: Bool = ApplicationState.shared.isGuest
    
    /// Current bar height.
    var currentHeight: CGFloat {
        isCompact ? Self.doubleRowHeight : Self.singleRowHeight
    }
    
    func height(for compact: Bool) -> CGFloat {
        return compact ? Self.doubleRowHeight : Self.singleRowHeight
    }
    /// Whether the chat button is hidden.
    @Published var isChatHidden: Bool = false

    /// Whether the bar keeps room for the chat button while it is hidden for
    /// the current tab, so switching tabs never collapses the bar.
    @Published var isChatSlotReserved: Bool = false

    /// Whether the AI memory button is hidden (mirrors the global Phi AI toggle).
    @Published var isMemoryHidden: Bool = false

    /// Whether the archive button is hidden: Incognito cannot show History.
    @Published var isArchiveHidden: Bool = false

    /// Whether the downloads popover is visible.
    @Published var isDownloadPopoverShown: Bool = false

    /// The right-sidebar layout mirrors the row, so the edge buttons stay at
    /// the window's edge and Chat stays beside the page.
    @Published var isMirrored: Bool = SidebarPosition.isOnRight

    /// The item being dragged, whose slot stays empty.
    @Published var draggedItem: SidebarBottomBarItem?

    /// The order shown while an item is dragged over the bar.
    @Published var previewOrder: [SidebarBottomBarItem]?

    /// Button frames in the bar's coordinate space, for hit testing drags.
    var itemFrames: [SidebarBottomBarItem: CGRect] = [:] {
        didSet {
            if itemFrames != oldValue { onItemFramesChange?() }
        }
    }

    var onItemFramesChange: (() -> Void)?

    func arrangeTipAnchor(in visibleBounds: CGRect) -> CGRect? {
        for item in SidebarBottomBarItem.allCases where item != .spacer && item != draggedItem {
            guard let frame = itemFrames[item] else { continue }
            let visibleFrame = frame.intersection(visibleBounds)
            if !visibleFrame.isEmpty { return visibleFrame }
        }
        return nil
    }

    /// Only a mounted Library button receives the capture. Never replay it on a later reveal.
    let libraryCaptures = PassthroughSubject<CGImage?, Never>()
}

/// SwiftUI implementation of the sidebar bottom bar.
struct SidebarBottomBarSwiftUI: View {
    @ObservedObject var state: SidebarBottomBarState
    @ObservedObject var downloadViewModel: DownloadButtonViewModel
    @ObservedObject var cardManager: NotificationCardManager
    
    let onFeedbackTap: () -> Void
    let onBookmarkTap: () -> Void
    let onChatTap: () -> Void
    let onCardEntryTap: () -> Void
    let onMemoryTap: () -> Void
    let onDownloadTap: () -> Void
    let onLibraryTap: (NSView) -> Void
    let onArchiveTap: () -> Void

    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsProfile.rawValue)
    private var showsProfile = PhiPreferences.GeneralSettings.sidebarBottomBarShowsProfile.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsLibrary.rawValue)
    private var showsLibrary = PhiPreferences.GeneralSettings.sidebarBottomBarShowsLibrary.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsArchive.rawValue)
    private var showsArchive = PhiPreferences.GeneralSettings.sidebarBottomBarShowsArchive.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsDownloads.rawValue)
    private var showsDownloads = PhiPreferences.GeneralSettings.sidebarBottomBarShowsDownloads.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsMemory.rawValue)
    private var showsMemory = PhiPreferences.GeneralSettings.sidebarBottomBarShowsMemory.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarShowsFeedback.rawValue)
    private var showsFeedback = PhiPreferences.GeneralSettings.sidebarBottomBarShowsFeedback.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.sidebarBottomBarOrderKey)
    private var storedOrder = ""

    var body: some View {
        GeometryReader { geometry in
            regularLayout(availableWidth: geometry.size.width)
        }
        .coordinateSpace(name: SidebarBottomBarItemFrames.coordinateSpace)
        .onPreferenceChange(SidebarBottomBarItemFrames.self) { [state] frames in
            state.itemFrames = frames
        }
        .frame(height: SidebarBottomBarState.singleRowHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar.footer")
    }
    
    // MARK: - Regular Layout
    
    private var isMemoryVisible: Bool {
        showsMemory && !state.isMemoryHidden
    }

    private func regularLayout(availableWidth: CGFloat) -> some View {
        let order = state.previewOrder ?? SidebarBottomBarItem.order(from: storedOrder)
        var items = order.filter(isShown)
        let width = availableWidth - 2 * WebContentConstant.edgesSpacing
        let chatWidth = state.isChatHidden ? 0 : ChatButton.preferredContentWidth
        // The spacer always occupies one slot, even when its width reaches zero.
        var iconsWidth = CGFloat(items.count - 1 - (state.isChatHidden ? 0 : 1)) * 24
        if let feedback = items.firstIndex(of: .feedback),
           iconsWidth + chatWidth + CGFloat(items.count - 1) * 4 > width {
            items.remove(at: feedback)
            iconsWidth -= 24
        }
        // At minimum width, even zero gaps can be too wide. Archive is also in
        // the History menu, so it goes next; keep the rest and the full Chat title.
        if let archive = items.firstIndex(of: .archive),
           iconsWidth + (state.isChatHidden ? 0 : ChatButton.titleOnlyContentWidth) > width {
            items.remove(at: archive)
            iconsWidth -= 24
        }
        let showsChatIcon = state.isChatHidden || iconsWidth + chatWidth <= width
        let controlsWidth = iconsWidth + (showsChatIcon ? chatWidth : ChatButton.titleOnlyContentWidth)
        let gapCount = max(1, items.count - 1)
        let spacing = min(4, max(0, (width - controlsWidth) / CGFloat(gapCount)))
        return HStack(spacing: spacing) {
            ForEach(state.isMirrored ? Array(items.reversed()) : items, id: \.self) { item in
                itemView(item, showsChatIcon: showsChatIcon)
            }
        }
        .padding(.horizontal, WebContentConstant.edgesSpacing)
    }

    private func isShown(_ item: SidebarBottomBarItem) -> Bool {
        switch item {
        case .profile: return showsProfile
        case .library: return showsLibrary
        case .archive: return showsArchive && !state.isArchiveHidden
        case .downloads: return showsDownloads
        case .memory: return isMemoryVisible
        case .cardEntry: return showCardEntry
        case .spacer: return true
        case .feedback: return showsFeedback && !state.isFeedbackHidden
        case .chat: return !state.isChatHidden
        }
    }

    @ViewBuilder
    private func itemView(_ item: SidebarBottomBarItem, showsChatIcon: Bool) -> some View {
        switch item {
        case .profile: profileButton
        case .library:
            SidebarLibraryButton(action: onLibraryTap, state: state)
                .sidebarBottomBarItem(.library, draggedItem: state.draggedItem)
                .zIndex(1)
        case .archive:
            SidebarArchiveButton(action: onArchiveTap)
                .accessibilityIdentifier("sidebar.archiveButton")
                .sidebarBottomBarItem(.archive, draggedItem: state.draggedItem)
        case .downloads: downloadButton
        case .memory: memoryButton
        case .cardEntry:
            cardEntryButton
                .sidebarBottomBarItem(.cardEntry, draggedItem: state.draggedItem)
        case .spacer:
            SidebarBottomBarSpacerHandle(isArranging: state.draggedItem != nil)
                .frame(minWidth: 0, maxWidth: .infinity)
                .sidebarBottomBarItem(.spacer, draggedItem: state.draggedItem)
                .layoutPriority(-1)
        case .feedback: feedbackButton
        case .chat:
            ChatButton(action: onChatTap, showsIcon: showsChatIcon)
                .sidebarBottomBarItem(.chat, draggedItem: state.draggedItem)
                .layoutPriority(2)
        }
    }

    private var profileButton: some View {
        ProfileButton(surface: .sidebar)
            .frame(width: 24, height: 24)
            .sidebarBottomBarItem(.profile, draggedItem: state.draggedItem)
    }

    private var feedbackButton: some View {
        FeedbackButtonSwiftUI(action: onFeedbackTap)
            .sidebarBottomBarItem(.feedback, draggedItem: state.draggedItem)
            .layoutPriority(1)
    }

    @ViewBuilder
    private var memoryButton: some View {
        if isMemoryVisible {
            MemoryButton(action: onMemoryTap)
                .sidebarBottomBarItem(.memory, draggedItem: state.draggedItem)
        }
    }
    
    // MARK: - Download Button
    
    @ViewBuilder
    private var downloadButton: some View {
        DownloadButtonView(
            viewModel: downloadViewModel,
            onTap: {
                onDownloadTap()
                state.isDownloadPopoverShown.toggle()
            }
        )
        .background(
            SidebarDownloadsPopoverPresenter(
                isPresented: $state.isDownloadPopoverShown,
                downloadsManager: downloadViewModel.downloadsManager
            )
        )
        .sidebarBottomBarItem(.downloads, draggedItem: state.draggedItem)
    }
    
    // MARK: - Legacy Compact Layout
    
    private var compactLayout: some View {
        VStack(spacing: SidebarBottomBarState.rowSpacing) {
            HStack(spacing: 2) {
                downloadButton

                memoryButton

                cardEntryButton

                Spacer()

                if !state.isChatHidden {
                    ChatButton(action: onChatTap)
                }
            }
            .padding(.leading, WebContentConstant.edgesSpacing)
            .frame(height: SidebarBottomBarState.singleRowHeight)
            .animation(showCardEntry ? .spring(response: 0.28, dampingFraction: 0.78) : nil, value: showCardEntry)
            
            if !state.isFeedbackHidden {
                FeedbackButtonSwiftUI(action: onFeedbackTap)
                    .padding(.leading, 8)
                    .frame(height: SidebarBottomBarState.singleRowHeight)
            }
        }
    }

    private var showCardEntry: Bool {
        cardManager.latestCard != nil
    }

    @ViewBuilder
    private var cardEntryButton: some View {
        if showCardEntry {
            CardEntryButton(action: onCardEntryTap)
                .transition(
                    .asymmetric(
                        insertion: .identity,
                        removal: .identity
                    )
                )
        }
    }
}

// MARK: - Downloads Popover

private struct SidebarDownloadsPopoverPresenter: NSViewRepresentable {
    @Binding var isPresented: Bool
    let downloadsManager: DownloadsManager?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        PassthroughAnchorView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(
            isPresented: isPresented,
            downloadsManager: downloadsManager,
            anchorView: nsView,
            onDismiss: {
                isPresented = false
            }
        )
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.dismiss()
    }

    private final class PassthroughAnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        private static let contentSize = NSSize(width: 340, height: 317)
        private static let screenEdgeMargin: CGFloat = 8

        private var popover: NSPopover?
        private var onDismiss: (() -> Void)?

        func update(
            isPresented: Bool,
            downloadsManager: DownloadsManager?,
            anchorView: NSView,
            onDismiss: @escaping () -> Void
        ) {
            self.onDismiss = onDismiss

            guard isPresented else {
                dismiss()
                return
            }
            guard popover == nil,
                  let downloadsManager,
                  anchorView.window != nil else { return }

            present(downloadsManager: downloadsManager, anchorView: anchorView)
        }

        func dismiss() {
            guard let popover else { return }
            self.popover = nil
            popover.delegate = nil
            popover.performClose(nil)
        }

        private func present(downloadsManager: DownloadsManager, anchorView: NSView) {
            let popover = NSPopover()
            popover.behavior = .transient
            popover.animates = true
            popover.contentSize = Self.contentSize
            popover.appearance = anchorView.themeStateProvider.currentAppearance.nsAppearance
            popover.contentViewController = ThemedHostingController(
                rootView: DownloadsListView(downloadsManager: downloadsManager) { [weak self, weak anchorView] in
                    self?.dismiss()
                    self?.onDismiss?()
                    guard let anchorView, let window = anchorView.window,
                          let owner = BrowserWindowControllersManager.shared.findControllerWith(window: window)
                              as? SpaceSessionWindowController else { return }
                    owner.showLibrary(from: anchorView, section: .downloads)
                }
                    .frame(width: Self.contentSize.width, height: Self.contentSize.height),
                themeSource: anchorView.themeStateProvider
            )
            popover.delegate = self
            popover.setValue(shouldHideAnchor(for: anchorView), forKeyPath: "shouldHideAnchor")

            self.popover = popover
            popover.show(
                relativeTo: anchorView.bounds,
                of: anchorView,
                preferredEdge: .maxY
            )
        }

        private func shouldHideAnchor(for anchorView: NSView) -> Bool {
            guard let window = anchorView.window else { return false }

            let anchorWindowRect = anchorView.convert(anchorView.bounds, to: nil)
            let anchorScreenRect = window.convertToScreen(anchorWindowRect)
            let anchorCenter = NSPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY)
            let screen = NSScreen.screens.first { $0.frame.contains(anchorCenter) } ?? window.screen
            guard let visibleFrame = screen?.visibleFrame else { return false }

            let centeredMinX = anchorScreenRect.midX - Self.contentSize.width / 2
            let centeredMaxX = anchorScreenRect.midX + Self.contentSize.width / 2
            return centeredMinX < visibleFrame.minX + Self.screenEdgeMargin
                || centeredMaxX > visibleFrame.maxX - Self.screenEdgeMargin
        }

        func popoverDidClose(_ notification: Notification) {
            guard let closedPopover = notification.object as? NSPopover,
                  closedPopover === popover else { return }
            popover = nil
            closedPopover.delegate = nil
            onDismiss?()
        }
    }
}

// MARK: - Feedback Button

struct FeedbackButtonSwiftUI: View {
    let action: () -> Void
    var useCircularHoverShape: Bool = false

    var body: some View {
        SidebarIconButton(icon: Image(nsImage: NSImage(resource: .sidebarFeedback)).sidebarButtonIcon,
                          title: NSLocalizedString("sidebar.feedbackButton.tooltip", value: "Feedback", comment: "Feedback - Tooltip text for feedback button"),
                          useCircularHoverShape: useCircularHoverShape,
                          action: action)
    }
}

/// Library's button outside the sidebar. `action` gets the view Library opens from.
struct LibraryButtonSwiftUI: View {
    let action: (NSView?) -> Void
    var useCircularHoverShape: Bool = false
    @State private var anchor: NSView?

    var body: some View {
        SidebarIconButton(icon: Image(systemName: "gift").sidebarButtonIcon,
                          title: LibraryViewModule.title,
                          useCircularHoverShape: useCircularHoverShape,
                          showsNativeHelp: false) { action(anchor) }
            .libraryTooltip()
            .background(HeaderControlAnchorView { anchor = $0 })
    }
}

struct SidebarArchiveButton: View {
    static var title: String {
        NSLocalizedString("sidebar.archiveButton.tooltip", value: "Archive", comment: "Sidebar bottom bar - Tooltip of the button opening the Archived section of History")
    }

    let action: () -> Void
    var useCircularHoverShape: Bool = false

    var body: some View {
        SidebarIconButton(icon: Image(systemName: "archivebox").sidebarButtonIcon,
                          title: Self.title,
                          useCircularHoverShape: useCircularHoverShape,
                          action: action)
    }
}

private extension View {
    func libraryTooltip() -> some View {
        customTooltip {
            CommandShortcutTooltipContent(
                title: NSLocalizedString("sidebar.libraryButton.tooltip", value: "Show Library", comment: "Sidebar bottom bar and web content header - Tooltip of the button that opens Library, shown with its keyboard shortcut"),
                command: .PHI_TOGGLE_LIBRARY
            )
        }
    }
}

private struct SidebarLibraryButton: View {
    let action: (NSView) -> Void
    let state: SidebarBottomBarState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var anchor: NSView?
    @State private var capture: CGImage?
    @State private var arrivalTrigger = false

    private struct Motion {
        static let thumbnailDuration = 2.5
        static let transitionDuration = 0.18
        static let popDuration = 0.08
        static let returnDuration = 0.22

        var appearance: Double = 0
        var progress: CGFloat = 0
        var scale: CGFloat = 1
    }

    var body: some View {
        // Keep the same button tracking the press when a capture arrives or expires.
        SidebarIconButton(icon: icon, title: LibraryViewModule.title, showsNativeHelp: false) {
            capture = nil
            if let anchor { action(anchor) }
        }
        .libraryTooltip()
        .background(HeaderControlAnchorView { anchor = $0 })
        .accessibilityIdentifier("sidebar.libraryButton")
        .onReceive(state.libraryCaptures) { capture = $0 }
        .task(id: capture.map(ObjectIdentifier.init)) {
            guard capture != nil else { return }
            let duration = Motion.thumbnailDuration + (reduceMotion ? 0 : Motion.popDuration + Motion.returnDuration)
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            capture = nil
        }
    }

    private var side: CGFloat { state.isMirrored ? -1 : 1 }

    private var gift: some View { Image(systemName: "gift").sidebarButtonIcon }

    @ViewBuilder
    private var icon: some View {
        if let capture, !reduceMotion {
            arrival(capture)
                .id(ObjectIdentifier(capture))
                .onAppear { arrivalTrigger.toggle() }
        } else {
            gift.overlay {
                if let capture { thumbnail(capture).offset(x: side * 10, y: -12) }
            }
        }
    }

    private func thumbnail(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 2)
            .resizable()
            .scaledToFill()
            .frame(width: 22, height: 22)
            .clipShape(.rect(cornerRadius: 3.3))
            .shadow(color: .black.opacity(0.24), radius: 1.5, y: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func arrival(_ image: CGImage) -> some View {
        KeyframeAnimator(initialValue: Motion(), trigger: arrivalTrigger) { motion in
            gift.scaleEffect(motion.scale)
                .overlay {
                    let remaining = 1 - motion.progress
                    let height = 12 + 8 * (1 - motion.appearance)
                    thumbnail(image)
                        .scaleEffect(1 - 0.65 * motion.progress)
                        .rotationEffect(.degrees(-32 * side * motion.progress))
                        .offset(x: side * 10 * remaining, y: -height * remaining + 3 * motion.progress)
                        .opacity(motion.appearance * remaining)
                }
        } keyframes: { _ in
            KeyframeTrack(\.appearance) {
                LinearKeyframe(1, duration: Motion.transitionDuration, timingCurve: .easeOut)
            }
            KeyframeTrack(\.progress) {
                LinearKeyframe(0, duration: Motion.thumbnailDuration - Motion.transitionDuration)
                LinearKeyframe(1, duration: Motion.transitionDuration, timingCurve: .easeIn)
            }
            // The gift responds once, just as the thumbnail disappears into it.
            KeyframeTrack(\.scale) {
                LinearKeyframe(1, duration: Motion.thumbnailDuration)
                LinearKeyframe(1.14, duration: Motion.popDuration, timingCurve: .easeOut)
                LinearKeyframe(1, duration: Motion.returnDuration, timingCurve: .easeInOut)
            }
        }
    }
}

private extension Image {
    var sidebarButtonIcon: some View {
        resizable()
            .renderingMode(.template)
            .aspectRatio(contentMode: .fit)
            .frame(width: 16, height: 16)
            .themedForeground(.textPrimary)
    }
}

private struct SidebarIconButton<Icon: View>: View {
    let icon: Icon
    let title: String
    var useCircularHoverShape = false
    var showsNativeHelp = true
    let action: () -> Void

    private let buttonSize: CGFloat = 24
    private let cornerRadius: CGFloat = 6
    
    @State private var isHovering = false
    
    var body: some View {
        Button(action: action) {
            icon
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Rectangle())
                .background(
                    hoverBackground
                        .fill(isHovering ? Color(nsColor: .sidebarTabHovered) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(showsNativeHelp ? title : "")
        .accessibilityLabel(title)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }

    private var hoverBackground: AnyShape {
        useCircularHoverShape ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

// MARK: - Toolbar Icon Button

struct ToolbarIconButton: View {
    let image: NSImage
    let action: () -> Void
    
    @State private var isHovering = false
    
    var body: some View {
        Button(action: action) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isHovering ? Color.sidebarTabHovered : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

// MARK: - Card Entry Button

struct CardEntryButton: View {
    let action: () -> Void

    @State private var isHovering = false
    @State private var isPopping = false

    private let buttonSize: CGFloat = 24
    private let cornerRadius: CGFloat = 6
    private let popScale: CGFloat = 1.18
    private let popDelay: TimeInterval = 0.22
    private let popUpDuration: TimeInterval = 0.12
    private let popDownDuration: TimeInterval = 0.18

    var body: some View {
        Button(action: action) {
            Image(.cardBulbIcon)
                .renderingMode(.original)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: buttonSize, height: buttonSize)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(isHovering ? Color.sidebarTabHovered : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isPopping ? popScale : 1)
        .onAppear {
            isPopping = false
            DispatchQueue.main.asyncAfter(deadline: .now() + popDelay) {
                withAnimation(.easeOut(duration: popUpDuration)) {
                    isPopping = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + popUpDuration) {
                    withAnimation(.easeInOut(duration: popDownDuration)) {
                        isPopping = false
                    }
                }
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - NSView Bridge

/// AppKit bridge for the SwiftUI sidebar bottom bar.
class SidebarBottomBarSwiftUIView: NSView {
    private var hostingView: ThemedHostingView?
    private var itemDrag: SidebarBottomBarItemDrag?
    private var arrangeTipWork: DispatchWorkItem?
    private var arrangeTipPopover: NSPopover?
    private var arrangeTipAnchor: NSRect?
    private var arrangeTipKeyObserver: AnyCancellable?
    private let state = SidebarBottomBarState()
    private let downloadViewModel = DownloadButtonViewModel()
    private var cancellables = Set<AnyCancellable>()
    private var heightConstraint: NSLayoutConstraint?
    
    /// Height change callback.
    var onHeightChange: ((CGFloat) -> Void)?
    
    /// Button callbacks.
    var onFeedbackTap: (() -> Void)?
    var onBookmarkTap: (() -> Void)?
    var onChatTap: (() -> Void)?
    var onCardEntryTap: (() -> Void)?
    var onMemoryTap: (() -> Void)?
    var onDownloadTap: (() -> Void)?
    var onArchiveTap: (() -> Void)?

    /// Shown when right-clicking the bar, including over its buttons.
    var contextMenu: NSMenu? {
        didSet {
            menu = contextMenu
            hostingView?.menu = contextMenu
        }
    }
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHostingView()
        setupObservers()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupHostingView()
        setupObservers()
    }
    
    private func setupHostingView() {
        let hosting = ThemedHostingView(
            rootView: SidebarBottomBarSwiftUI(
                state: state,
                downloadViewModel: downloadViewModel,
                cardManager: NotificationCardManager.shared,
                onFeedbackTap: { [weak self] in self?.onFeedbackTap?() },
                onBookmarkTap: { [weak self] in self?.onBookmarkTap?() },
                onChatTap: { [weak self] in self?.onChatTap?() },
                onCardEntryTap: { [weak self] in self?.onCardEntryTap?() },
                onMemoryTap: { [weak self] in self?.onMemoryTap?() },
                onDownloadTap: { [weak self] in self?.onDownloadTap?() },
                onLibraryTap: { source in
                    guard let window = source.window,
                          let owner = BrowserWindowControllersManager.shared.findControllerWith(window: window)
                              as? SpaceSessionWindowController else { return }
                    owner.showLibrary(from: source)
                },
                onArchiveTap: { [weak self] in self?.onArchiveTap?() }
            )
        )
        hosting.translatesAutoresizingMaskIntoConstraints = false
        // The wrapper is sized by the sidebar (both edges and its height are
        // pinned there); the SwiftUI content must not pin its own minimum
        // width on the column through the host's default sizing options —
        // see ShellSidebarHostViewController.host.
        hosting.sizingOptions = []
        addSubview(hosting)
        
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        
        self.hostingView = hosting
        itemDrag = SidebarBottomBarItemDrag(state: state, hostingView: hosting)
        state.onItemFramesChange = { [weak self] in
            // Frame preferences are delivered while SwiftUI updates its layout.
            DispatchQueue.main.async { self?.arrangeTipLayoutDidChange() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { state.libraryCaptures.send(nil) }
        itemDrag?.setEnabled(window != nil)
        dismissArrangeTip()
        arrangeTipKeyObserver = nil
        if window != nil, !PhiPreferences.OneTimePopover.sidebarBottomBarArrange.hasShown {
            // Matched by identity rather than `object:`: a Combine subscription
            // retains its `object`, and a closed window still holds this bar.
            arrangeTipKeyObserver = NotificationCenter.default
                .publisher(for: NSWindow.didBecomeKeyNotification)
                .filter { [weak self] notification in
                    guard let window = self?.window else { return false }
                    return notification.object as? NSWindow === window
                }
                .sink { [weak self] _ in self?.scheduleArrangeTip() }
        }
        scheduleArrangeTip()
    }

    override func viewDidHide() {
        super.viewDidHide()
        dismissArrangeTip()
        state.libraryCaptures.send(nil)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleArrangeTip()
    }

    func showLibraryCapture(_ thumbnail: CGImage) {
        guard window != nil, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty,
              hostingView?.isHidden == false, state.draggedItem == nil else { return }
        state.libraryCaptures.send(thumbnail)
    }

    func clearLibraryCapture() {
        state.libraryCaptures.send(nil)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        arrangeTipLayoutDidChange()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        if arrangeTipPopover?.isShown == true { arrangeTipLayoutDidChange() }
    }

    /// Shows the tip once the bar has settled, so a window or sidebar
    /// animation does not move the popover's anchor.
    private func scheduleArrangeTip() {
        guard window != nil, !PhiPreferences.OneTimePopover.sidebarBottomBarArrange.hasShown else { return }
        arrangeTipWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.showArrangeTip() }
        arrangeTipWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func showArrangeTip() {
        let tip = PhiPreferences.OneTimePopover.sidebarBottomBarArrange
        guard !tip.hasShown, let window, window.isVisible, window.isKeyWindow,
              !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty,
              let anchor = currentArrangeTipAnchor() else { return }
        guard state.draggedItem == nil, NSEvent.pressedMouseButtons == 0 else {
            scheduleArrangeTip()
            return
        }
        let controller = ThemedHostingController(rootView: SidebarBottomBarArrangeTip(),
                                                 themeSource: themeStateProvider)
        controller.sizingOptions = .preferredContentSize
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = themeStateProvider.currentAppearance.nsAppearance
        popover.contentViewController = controller
        popover.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
        guard popover.isShown else { return }
        arrangeTipPopover = popover
        arrangeTipAnchor = anchor
        tip.markShown()
        arrangeTipKeyObserver = nil
        AppLogInfo("[SidebarBottomBar] Show the arrange tip")
    }
    
    private func currentArrangeTipAnchor() -> NSRect? {
        guard let hostingView, !hostingView.isHiddenOrHasHiddenAncestor,
              let frame = state.arrangeTipAnchor(in: hostingView.visibleRect) else { return nil }
        // The frames are in the hosting view's coordinate space, as in drag hit testing.
        return convert(frame, from: hostingView)
    }

    private func arrangeTipLayoutDidChange() {
        if arrangeTipPopover?.isShown == true {
            if currentArrangeTipAnchor() != arrangeTipAnchor { dismissArrangeTip() }
        } else {
            scheduleArrangeTip()
        }
    }

    private func dismissArrangeTip() {
        arrangeTipPopover?.close()
        arrangeTipPopover = nil
        arrangeTipAnchor = nil
    }

    private func setupObservers() {
        // Propagate compact-mode height changes to the container.
        state.$isCompact
            .removeDuplicates()
            .sink { [weak self] isCompact in
                guard let self = self else { return }
                self.onHeightChange?(self.state.height(for: isCompact))
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .browserAccessStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.state.isFeedbackHidden = ApplicationState.shared.isGuest
            }
            .store(in: &cancellables)

        // An empty bar leaves the sidebar's stack, so the rows above it reach the bottom.
        typealias Setting = PhiPreferences.GeneralSettings
        let primaryButtons = Setting.sidebarBottomBarShowsProfile.sharedValuePublisher
            .combineLatest(Setting.sidebarBottomBarShowsLibrary.sharedValuePublisher,
                           Setting.sidebarBottomBarShowsDownloads.sharedValuePublisher)
            .map { $0 || $1 || $2 }
        let showsArchive = Setting.sidebarBottomBarShowsArchive.sharedValuePublisher
            .combineLatest(state.$isArchiveHidden)
            .map { $0 && !$1 }
        let preferences = primaryButtons.combineLatest(showsArchive,
                                                      Setting.sidebarBottomBarShowsMemory.sharedValuePublisher,
                                                      Setting.sidebarBottomBarShowsFeedback.sharedValuePublisher)
        let availability = state.$isChatSlotReserved
            .combineLatest(state.$isMemoryHidden, state.$isFeedbackHidden,
                           NotificationCardManager.shared.$latestCard.map { $0 != nil })
        preferences.combineLatest(availability)
            .map { preferences, availability in
                let (showsPrimaryButton, showsArchive, showsMemory, showsFeedback) = preferences
                let (isChatSlotReserved, isMemoryHidden, isFeedbackHidden, hasCardEntry) = availability
                return showsPrimaryButton || showsArchive
                    || (showsMemory && !isMemoryHidden)
                    || (showsFeedback && !isFeedbackHidden)
                    || isChatSlotReserved || hasCardEntry
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasControls in
                self?.isHidden = !hasControls
            }
            .store(in: &cancellables)
    }
    
    /// Hides or shows the chat button, for example in private mode.
    ///
    /// Callers re-resolve on every defaults change in every Space, and an
    /// assignment re-renders the bar even when the value is unchanged.
    func setChatHidden(_ hidden: Bool) {
        guard state.isChatHidden != hidden else { return }
        state.isChatHidden = hidden
        if !hidden {
            scheduleArrangeTip()
        }
    }

    func setChatSlotReserved(_ reserved: Bool) {
        guard state.isChatSlotReserved != reserved else { return }
        state.isChatSlotReserved = reserved
    }

    func setMirrored(_ mirrored: Bool) {
        guard state.isMirrored != mirrored else { return }
        state.isMirrored = mirrored
    }

    /// Hides or shows the AI memory button. Should be hidden when Phi AI is disabled.
    func setMemoryHidden(_ hidden: Bool) {
        guard state.isMemoryHidden != hidden else { return }
        state.isMemoryHidden = hidden
    }

    func setArchiveHidden(_ hidden: Bool) {
        guard state.isArchiveHidden != hidden else { return }
        state.isArchiveHidden = hidden
    }

    /// Hides the hosted controls while the create-Space form covers the bottom
    /// bar. The outer AppKit wrapper stays mounted so its stack height remains
    /// unchanged, while SwiftUI hover and native help tracking are deactivated.
    func setCreateSpaceOverlayInteractionSuppressed(_ suppressed: Bool) {
        hostingView?.isHidden = suppressed
        if suppressed {
            dismissArrangeTip()
        } else {
            scheduleArrangeTip()
        }
    }
    
    /// Binds the downloads manager for progress display.
    func bindDownloadsManager(_ manager: DownloadsManager) {
        downloadViewModel.bindTo(manager)
    }
    
    /// Current rendered bar height.
    var currentHeight: CGFloat {
        state.currentHeight
    }
}
