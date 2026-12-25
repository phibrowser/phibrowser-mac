// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit

/// Shared vertical size for the web content header trailing stack (`WebContentHeaderView` + `HeaderTrailingArea`).
enum HeaderTrailingLayout {
    static let rowHeight: CGFloat = 26
}

/// Everything in the page header but the sidebar button, in its default order.
enum HeaderItem: String, ArrangeableItem {
    case back
    case forward
    case reload
    case addressBar
    case extensions
    case memory
    case library
    case archive
    case downloads
    case feedback
    case chat

    var isNavigation: Bool { [.back, .forward, .reload].contains(self) }
}

/// Everything in the page header's address bar, in its default order.
enum AddressBarItem: String, ArrangeableItem {
    case text
    case reader
    case siteMemories
    case copyURL
    case menu
    case adaptiveTint
}

enum MoreMenuItemIcon {
    case system(String)
    case image(Image)
}

struct MoreMenuItem: Identifiable {
    let id: String
    let title: String
    let icon: MoreMenuItemIcon

    init(id: String, title: String, icon: MoreMenuItemIcon) {
        self.id = id
        self.title = title
        self.icon = icon
    }

    init(id: String, title: String, systemImage: String) {
        self.init(id: id, title: title, icon: .system(systemImage))
    }

    init(id: String, title: String, image: Image) {
        self.init(id: id, title: title, icon: .image(image))
    }
}

struct HeaderMoreButton: View {
    let items: [MoreMenuItem]
    let onItemTap: (MoreMenuItem) -> Void
    @State var isHovering: Bool = false

    var body: some View {
        Menu {
            ForEach(items) { item in
                Button {
                    onItemTap(item)
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        switch item.icon {
                        case .system(let name):
                            Image(systemName: name)
                        case .image(let image):
                            image
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.right.2")
                .font(.system(size: HeaderExtensionLayout.iconSize, weight: .regular))
                .foregroundStyle(.primary)
                .frame(
                    width: HeaderExtensionLayout.buttonSize,
                    height: HeaderExtensionLayout.buttonSize
                )
                .themedBackground(isHovering ? .hover : .clear)
                .clipShape(Circle())
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.12)) {
                        isHovering = hovering
                    }
                }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
    }
}

/// The buttons on one side of the address bar. The trailing side also has the
/// More menu, for the buttons of either side that do not fit.
struct HeaderTrailingArea: View {
    @Environment(\.colorScheme) private var colorScheme
    let items: [HeaderItem]
    let isTrailing: Bool
    let navigationButton: (HeaderItem) -> AnyView
    let availableWidth: CGFloat
    let pinnedExtensions: [Extension]
    var showExtensions = true
    let showDownload: Bool
    let showMemory: Bool
    let showLibrary: Bool
    let showArchive: Bool
    let showFeedback: Bool
    let showChat: Bool

    let extensionManager: ExtensionManager?
    let browserState: BrowserState?

    @ObservedObject var downloadViewModel: DownloadButtonViewModel
    @Binding var isDownloadPopoverShown: Bool
    @Binding var isExtensionPopoverShown: Bool

    let onFeedbackTap: () -> Void
    let onChatTap: () -> Void
    let onMemoryTap: () -> Void
    let onDownloadTap: () -> Void
    var onChatAnchorResolved: ((NSView?) -> Void)? = nil

    private enum Metrics {
        static let buttonSize = HeaderExtensionLayout.buttonSize
        static let extensionSpacing = HeaderExtensionLayout.itemSpacing
        static let slotPadding: CGFloat = 6
        static let navigationSpacing: CGFloat = 8
        static let trailingPadding: CGFloat = 6

        static let extensionMenuWidth = buttonSize
        /// Each pinned extension adds buttonSize + spacing inside the capsule
        static let pinnedExtensionSlot = buttonSize + extensionSpacing
        static let downloadSlot = slotPadding + buttonSize
        static let memorySlot = slotPadding + buttonSize
        static let librarySlot = slotPadding + buttonSize
        static let archiveSlot = slotPadding + buttonSize
        static let moreButtonSlot = slotPadding + buttonSize
        static let feedbackSlot = slotPadding + buttonSize
        /// ChatButton's localized content width plus its leading spacing.
        static var chatSlot: CGFloat { slotPadding + ChatButton.preferredContentWidth }
    }

    private struct LayoutConfig {
        var visiblePinnedCount: Int
        var showDownload: Bool
        var showMemory: Bool
        var showLibrary: Bool
        var showArchive: Bool
        var showFeedback: Bool
        var moreItems: [MoreMenuItem]

        func fits(_ item: HeaderItem) -> Bool {
            switch item {
            case .memory: return showMemory
            case .library: return showLibrary
            case .archive: return showArchive
            case .downloads: return showDownload
            case .feedback: return showFeedback
            case .back, .forward, .reload, .addressBar, .extensions, .chat: return true
            }
        }
    }

    var body: some View {
        let config = resolveLayout(for: availableWidth)
        let shown = items.filter { config.fits($0) }
        // The More menu ends the row, but for Chat.
        let endsWithChat = isTrailing && shown.last == .chat
        let main = endsWithChat ? Array(shown.dropLast()) : shown
        HStack(alignment: .center, spacing: 0) {
            ForEach(Array(main.enumerated()), id: \.element) { index, item in
                itemView(item, config: config)
                    .padding(.leading, index == 0 ? 0 : Self.gap(between: main[index - 1], and: item))
            }

            if isTrailing, !config.moreItems.isEmpty {
                moreButton(config.moreItems)
                    .padding(.leading, main.isEmpty ? 0 : Metrics.slotPadding)
            }

            if endsWithChat {
                chatButton
                    .padding(.leading, main.isEmpty && config.moreItems.isEmpty ? 0 : Metrics.slotPadding)
            }
        }
        .frame(height: HeaderTrailingLayout.rowHeight)
        .padding(.trailing, isTrailing ? Metrics.trailingPadding : 0)
    }

    private static func gap(between previous: HeaderItem, and next: HeaderItem) -> CGFloat {
        previous.isNavigation && next.isNavigation ? Metrics.navigationSpacing : Metrics.slotPadding
    }

    /// Which trailing items fit at a given width: everything about the
    /// layout that the width decides. `WebContentHeaderView` compares it to
    /// re-render only when a width change moves an item in or out.
    struct WidthFit: Equatable {
        var visiblePinnedCount: Int
        var showDownload: Bool
        var showMemory: Bool
        var showLibrary: Bool
        var showArchive: Bool
        var showFeedback: Bool
    }

    /// Collapse order (first to collapse → last):  Feedback → Archive → Pinned extensions (last→first) → Memory → Library → Download
    static func widthFit(
        availableWidth width: CGFloat,
        pinnedCount: Int,
        showExtensions: Bool = true,
        showDownload: Bool,
        showMemory: Bool,
        showLibrary: Bool,
        showArchive: Bool,
        showFeedback: Bool,
        showChat: Bool
    ) -> WidthFit {
        var budget = width - Metrics.trailingPadding
        if showExtensions { budget -= Metrics.extensionMenuWidth }
        if showChat { budget -= Metrics.chatSlot }

        var fit = WidthFit(
            visiblePinnedCount: showExtensions ? pinnedCount : 0,
            showDownload: showDownload,
            showMemory: showMemory,
            showLibrary: showLibrary,
            showArchive: showArchive,
            showFeedback: showFeedback
        )
        func currentCost() -> CGFloat {
            var cost: CGFloat = 0
            if fit.showFeedback {
                cost += Metrics.feedbackSlot
            }
            if fit.showDownload { cost += Metrics.downloadSlot }
            if fit.showMemory { cost += Metrics.memorySlot }
            if fit.showLibrary { cost += Metrics.librarySlot }
            if fit.showArchive { cost += Metrics.archiveSlot }
            cost += CGFloat(fit.visiblePinnedCount) * Metrics.pinnedExtensionSlot
            return cost
        }

        if currentCost() <= budget { return fit }

        budget -= Metrics.moreButtonSlot
        if currentCost() > budget && fit.showFeedback {
            fit.showFeedback = false
        }
        if currentCost() > budget && fit.showArchive {
            fit.showArchive = false
        }
        while currentCost() > budget && fit.visiblePinnedCount > 0 {
            fit.visiblePinnedCount -= 1
        }
        if currentCost() > budget && fit.showMemory {
            fit.showMemory = false
        }
        if currentCost() > budget && fit.showLibrary {
            fit.showLibrary = false
        }
        if currentCost() > budget && fit.showDownload {
            fit.showDownload = false
        }
        return fit
    }

    private func resolveLayout(for width: CGFloat) -> LayoutConfig {
        let fit = Self.widthFit(
            availableWidth: width,
            pinnedCount: pinnedExtensions.count,
            showExtensions: showExtensions,
            showDownload: showDownload,
            showMemory: showMemory,
            showLibrary: showLibrary,
            showArchive: showArchive,
            showFeedback: showFeedback,
            showChat: showChat
        )
        // Collapsed items go to the More menu in the order they collapsed.
        var moreItems: [MoreMenuItem] = []
        if showFeedback && !fit.showFeedback {
            moreItems.append(MoreMenuItem(
                id: "feedback",
                title: NSLocalizedString("browser.headerMoreMenu.feedbackAction", value: "Feedback", comment: "Header more menu - Feedback action"),
                image: Image(.sidebarFeedback)
            ))
        }
        if showArchive && !fit.showArchive {
            moreItems.append(MoreMenuItem(id: "archive", title: SidebarArchiveButton.title, systemImage: "archivebox"))
        }
        if showMemory && !fit.showMemory {
            moreItems.append(MoreMenuItem(
                id: "memory",
                title: NSLocalizedString("browser.headerMoreMenu.memoryAction", value: "Browser Memory", comment: "Header more menu - AI memory"),
                image: Image(.memoryIcon).renderingMode(.original)
            ))
        }
        if showLibrary && !fit.showLibrary {
            moreItems.append(MoreMenuItem(id: "library", title: LibraryViewModule.title, systemImage: "gift"))
        }
        if showDownload && !fit.showDownload {
            moreItems.append(MoreMenuItem(
                id: "download",
                title: NSLocalizedString("browser.headerMoreMenu.downloadsAction", value: "Downloads", comment: "Header more menu - Downloads action"),
                systemImage: "arrow.down.circle"
            ))
        }
        return LayoutConfig(
            visiblePinnedCount: fit.visiblePinnedCount,
            showDownload: fit.showDownload,
            showMemory: fit.showMemory,
            showLibrary: fit.showLibrary,
            showArchive: fit.showArchive,
            showFeedback: fit.showFeedback,
            moreItems: moreItems
        )
    }

    @ViewBuilder
    private func itemView(_ item: HeaderItem, config: LayoutConfig) -> some View {
        switch item {
        case .back, .forward, .reload:
            navigationButton(item)
        case .addressBar:
            EmptyView()
        case .extensions:
            extensionArea(pinned: Array(pinnedExtensions.prefix(config.visiblePinnedCount)))
        case .memory:
            MemoryButton(action: onMemoryTap, useCircularHoverShape: true)
        case .library:
            LibraryButtonSwiftUI(action: toggleLibrary, useCircularHoverShape: true)
                .accessibilityIdentifier("header.libraryButton")
        case .archive:
            SidebarArchiveButton(action: openArchive, useCircularHoverShape: true)
                .accessibilityIdentifier("header.archiveButton")
        case .downloads:
            downloadButton
        case .feedback:
            FeedbackButtonSwiftUI(action: onFeedbackTap, useCircularHoverShape: true)
        case .chat:
            chatButton
        }
    }

    private func moreButton(_ items: [MoreMenuItem]) -> some View {
        let downloadCollapsed = items.contains { $0.id == "download" }
        return HeaderMoreButton(items: items) { item in
            handleMoreItemTap(item)
        }
        .popover(
            isPresented: downloadCollapsed ? $isDownloadPopoverShown : .constant(false),
            arrowEdge: .bottom
        ) {
            downloadPopoverContent
        }
    }

    private var chatButton: some View {
        ChatButton(
            action: onChatTap,
            contentWidth: ChatButton.preferredContentWidth,
            contentHeight: HeaderTrailingLayout.rowHeight
        )
        .background(chatAnchorBackground)
    }

    @ViewBuilder
    private var chatAnchorBackground: some View {
        if let onChatAnchorResolved {
            HeaderControlAnchorView { view in
                onChatAnchorResolved(view)
            }
        }
    }

    private func handleMoreItemTap(_ item: MoreMenuItem) {
        switch item.id {
        case "feedback":
            onFeedbackTap()
        case "download":
            onDownloadTap()
            isDownloadPopoverShown.toggle()
        case "memory":
            onMemoryTap()
        case "library":
            toggleLibrary(from: nil)
        case "archive":
            openArchive()
        default:
            break
        }
    }

    private func toggleLibrary(from anchor: NSView?) {
        guard let owner = browserState?.sessionWindowController,
              let source = anchor ?? owner.window?.contentView else { return }
        owner.showLibrary(from: source)
    }

    private func openArchive() {
        browserState?.createTab(HistoryRoute.archivedURL)
    }

    @ViewBuilder
    private func extensionArea(pinned: [Extension]) -> some View {
        if pinned.isEmpty {
            HeaderExtensionMenuButton(
                extensionManager: extensionManager,
                browserState: browserState,
                isPopoverShown: $isExtensionPopoverShown
            )
        } else {
            HeaderExtensionContainer(
                pinnedExtensions: pinned,
                extensionManager: extensionManager,
                browserState: browserState,
                isPopoverShown: $isExtensionPopoverShown
            )
        }
    }

    @ViewBuilder
    private var downloadPopoverContent: some View {
        if let manager = downloadViewModel.downloadsManager {
            DownloadsListView(downloadsManager: manager) {
                isDownloadPopoverShown = false
                guard let owner = browserState?.sessionWindowController,
                      let source = owner.window?.contentView else { return }
                owner.showLibrary(from: source, section: .downloads)
            }
                .frame(width: 340, height: 317)
                .preferredColorScheme(colorScheme)
        }
    }

    @ViewBuilder
    private var downloadButton: some View {
        DownloadButtonView(
            viewModel: downloadViewModel,
            useCircularHoverShape: true,
            onTap: {
                onDownloadTap()
                isDownloadPopoverShown.toggle()
            }
        )
        .popover(isPresented: $isDownloadPopoverShown, arrowEdge: .bottom) {
            downloadPopoverContent
        }
    }
}
