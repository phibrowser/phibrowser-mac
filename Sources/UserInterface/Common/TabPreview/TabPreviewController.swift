// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

enum TabPreviewTargetID: Hashable {
    case tab(String)
    case bookmark(String)
}

enum TabPreviewURLPolicy {
    static func displayURL(for rawURL: String) -> String {
        guard !rawURL.isNTP else { return "" }
        return URLProcessor.phiBrandEnsuredUrlString(rawURL)
    }

    static func shortDisplayURL(for rawURL: String) -> String {
        guard let host = URL(string: rawURL)?.host, !host.isEmpty else { return rawURL }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func allowsSnapshot(for rawURL: String) -> Bool {
        guard let components = URLComponents(string: rawURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else {
            return true
        }
        guard scheme == "chrome" || scheme == "phi" else { return true }
        return host != "bookmarks" && host != "history"
    }
}

enum TabPreviewTarget {
    case tab(Tab)
    case bookmark(Bookmark)

    var logicalID: TabPreviewTargetID {
        switch self {
        case .tab(let tab):
            let identifier = tab.guidInLocalDB.flatMap { $0.isEmpty ? nil : $0 }
                ?? (tab.guid >= 0
                    ? String(tab.guid)
                    : String(describing: ObjectIdentifier(tab)))
            return .tab(identifier)
        case .bookmark(let bookmark):
            return .bookmark(bookmark.guid)
        }
    }
}

struct TabPreviewContent {
    let id: TabPreviewTargetID
    let title: String
    let isMemoryReclaimed: Bool
    let url: String
    let image: NSImage?
    let imageSource: TabPreviewImageSource
    /// Set for a pinned tab or bookmark whose site Mirage can preview; the
    /// card then lists the site's items instead of a snapshot.
    var sitePreviewKey: SitePreviewStore.Key? = nil
}

enum TabPreviewImageSource: Equatable {
    case thumbnail(tabID: Int64)
    case foreground(tabID: Int64?)
    case unavailable(tabID: Int64?)
    case notRequested
}

@MainActor
struct TabPreviewContentResolver {
    typealias ThumbnailProvider = @MainActor (Int64) -> Data?
    typealias SitePreviewMatcher = @MainActor (_ url: String, _ windowID: Int) -> Bool

    private let thumbnailProvider: ThumbnailProvider
    private let sitePreviewMatcher: SitePreviewMatcher

    init(
        thumbnailProvider: @escaping ThumbnailProvider = { tabID in
            ChromiumLauncher.sharedInstance().bridge?.thumbnail(forTab: tabID)
        },
        sitePreviewMatcher: @escaping SitePreviewMatcher = { url, windowID in
            SitePreviewStore.shared.capability(for: url, windowID: windowID) != nil
        }
    ) {
        self.thumbnailProvider = thumbnailProvider
        self.sitePreviewMatcher = sitePreviewMatcher
    }

    func isEligible(
        _ target: TabPreviewTarget,
        in browserState: BrowserState,
        previewsEnabled: Bool = true
    ) -> Bool {
        guard previewsEnabled,
              let resolved = resolvedTarget(for: target, in: browserState) else {
            return false
        }
        return resolved.liveTab != nil || sitePreviewKey(for: resolved, in: browserState) != nil
    }

    func sitePreviewKey(
        for target: TabPreviewTarget,
        in browserState: BrowserState
    ) -> SitePreviewStore.Key? {
        resolvedTarget(for: target, in: browserState)
            .flatMap { sitePreviewKey(for: $0, in: browserState) }
    }

    private func sitePreviewKey(
        for resolved: ResolvedTarget,
        in browserState: BrowserState
    ) -> SitePreviewStore.Key? {
        guard resolved.isPinnedOrBookmark,
              let savedURL = resolved.savedURL,
              sitePreviewMatcher(savedURL, browserState.windowId) else { return nil }
        return SitePreviewStore.Key(profileID: browserState.profileId, url: savedURL)
    }

    /// `includesSitePreview` is decided when the pointer enters, so a card
    /// configured as a snapshot stays one for that hover.
    func resolve(
        _ target: TabPreviewTarget,
        in browserState: BrowserState,
        reusing cachedContent: TabPreviewContent? = nil,
        includesSitePreview: Bool = true
    ) -> TabPreviewContent? {
        guard let resolved = resolvedTarget(for: target, in: browserState) else { return nil }
        if includesSitePreview,
           let sitePreviewKey = sitePreviewKey(for: resolved, in: browserState) {
            let displayURL = TabPreviewURLPolicy.displayURL(for: resolved.url)
            return TabPreviewContent(
                id: resolved.id,
                title: resolved.title.isEmpty ? displayURL : resolved.title,
                isMemoryReclaimed: false,
                url: displayURL,
                image: nil,
                imageSource: .notRequested,
                sitePreviewKey: sitePreviewKey
            )
        }
        let resolvedImage = image(
            liveTab: resolved.liveTab,
            isForeground: resolved.isForeground,
            cachedContent: cachedContent,
            includesImage: TabPreviewURLPolicy.allowsSnapshot(for: resolved.url)
        )
        let displayURL = TabPreviewURLPolicy.displayURL(for: resolved.url)
        return TabPreviewContent(
            id: resolved.id,
            title: resolved.title.isEmpty ? displayURL : resolved.title,
            isMemoryReclaimed: resolved.liveTab?.isDiscarded == true
                || resolved.liveTab?.isUnloaded == true,
            url: displayURL,
            image: resolvedImage.image,
            imageSource: resolvedImage.source
        )
    }

    func liveTab(for target: TabPreviewTarget, in browserState: BrowserState) -> Tab? {
        switch target {
        case .tab(let tab):
            return liveTab(for: tab, in: browserState)
        case .bookmark(let bookmark):
            return liveTab(for: bookmark, in: browserState)
        }
    }

    private struct ResolvedTarget {
        let id: TabPreviewTargetID
        let liveTab: Tab?
        let title: String
        let url: String
        let isForeground: Bool
        var isPinnedOrBookmark = false
        /// The pinned tab's or bookmark's saved URL. Keys the site preview, so
        /// every copy of the item in a profile shares one preview however far
        /// its tab has navigated.
        var savedURL: String?
    }

    private func resolvedTarget(
        for target: TabPreviewTarget,
        in browserState: BrowserState
    ) -> ResolvedTarget? {
        switch target {
        case .tab(let tab):
            return resolvedTabTarget(tab, in: browserState)
        case .bookmark(let bookmark):
            return resolvedBookmarkTarget(bookmark, in: browserState)
        }
    }

    private func resolvedTabTarget(_ tab: Tab, in browserState: BrowserState) -> ResolvedTarget? {
        let liveTab = liveTab(for: tab, in: browserState)
        if liveTab == nil {
            guard let persistentID = tab.guidInLocalDB, !persistentID.isEmpty,
                  browserState.pinnedTabs.contains(where: {
                      $0 === tab || $0.guidInLocalDB == persistentID
                  }) else {
                return nil
            }
        }
        guard !hasSplitMembership(tab: tab, liveTab: liveTab, in: browserState) else { return nil }

        let displayTab = liveTab ?? tab
        let url = displayTab.url ?? displayTab.pinnedUrl ?? tab.url ?? tab.pinnedUrl ?? ""
        let title = displayTab.title.isEmpty ? tab.title : displayTab.title
        return ResolvedTarget(
            id: TabPreviewTarget.tab(tab).logicalID,
            liveTab: liveTab,
            title: title,
            url: url,
            isForeground: isForeground(tab: tab, liveTab: liveTab, in: browserState),
            isPinnedOrBookmark: tab.isPinned || browserState.pinnedTabs.contains {
                $0 === tab || ($0.guidInLocalDB != nil && $0.guidInLocalDB == tab.guidInLocalDB)
            },
            savedURL: tab.pinnedUrl ?? tab.url
        )
    }

    private func resolvedBookmarkTarget(
        _ bookmark: Bookmark,
        in browserState: BrowserState
    ) -> ResolvedTarget? {
        guard !bookmark.isFolder,
              !bookmark.isEditing,
              bookmark.secondaryUrl?.isEmpty != false,
              browserState.splitBookmarkBindings[bookmark.guid] == nil else {
            return nil
        }

        let liveTab = liveTab(for: bookmark, in: browserState)
        if let liveTab,
           hasSplitMembership(tab: liveTab, liveTab: liveTab, in: browserState) {
            return nil
        }
        let url = liveTab?.url ?? bookmark.url ?? ""
        let liveTitle = liveTab?.title ?? ""
        let title = liveTitle.isEmpty ? bookmark.title : liveTitle
        return ResolvedTarget(
            id: .bookmark(bookmark.guid),
            liveTab: liveTab,
            title: title,
            url: url,
            isForeground: bookmark.isActive
                || isForeground(tab: liveTab, persistentID: bookmark.guid, in: browserState),
            isPinnedOrBookmark: true,
            savedURL: bookmark.url
        )
    }

    private func liveTab(for tab: Tab, in browserState: BrowserState) -> Tab? {
        if let persistentID = tab.guidInLocalDB, !persistentID.isEmpty,
           let persisted = browserState.tabs.first(where: { $0.guidInLocalDB == persistentID }) {
            return persisted
        }
        if tab.guidInLocalDB?.isEmpty == false {
            return nil
        }
        if tab.guid >= 0,
           let exact = browserState.tabs.first(where: { $0.guid == tab.guid }) {
            return exact
        }
        return nil
    }

    private func liveTab(for bookmark: Bookmark, in browserState: BrowserState) -> Tab? {
        if bookmark.isOpened,
           bookmark.chromiumTabGuid >= 0,
           let exact = browserState.tabs.first(where: {
               $0.guid == bookmark.chromiumTabGuid
                   && $0.guidInLocalDB == bookmark.guid
           }) {
            return exact
        }
        guard bookmark.isOpened else { return nil }
        return browserState.tabs.first(where: { $0.guidInLocalDB == bookmark.guid })
    }

    private func hasSplitMembership(
        tab: Tab,
        liveTab: Tab?,
        in browserState: BrowserState
    ) -> Bool {
        if browserState.splitGroup(forTabId: tab.guid) != nil { return true }
        if let liveTab,
           browserState.splitGroup(forTabId: liveTab.guid) != nil {
            return true
        }
        if browserState.splitMembership(forCellTab: tab) != nil { return true }
        if let liveTab,
           liveTab !== tab,
           browserState.splitMembership(forCellTab: liveTab) != nil {
            return true
        }
        guard tab.isPinned || tab.guidInLocalDB?.isEmpty == false else { return false }
        return tab.hasPersistedSplitLink
            || browserState.pinnedTabs.contains { candidate in
                guard let tabPersistentID = tab.guidInLocalDB, !tabPersistentID.isEmpty else {
                    return false
                }
                return candidate.splitPartnerGuid == tabPersistentID
                    || candidate.splitPaneGuids.contains(tabPersistentID)
            }
    }

    private func isForeground(tab: Tab, liveTab: Tab?, in browserState: BrowserState) -> Bool {
        if tab.isActive || liveTab?.isActive == true { return true }
        guard let focusingTab = browserState.focusingTab else { return false }
        if tab.guid >= 0, focusingTab.guid == tab.guid { return true }
        if let liveTab, focusingTab.guid == liveTab.guid { return true }
        guard let persistentID = tab.guidInLocalDB, !persistentID.isEmpty else { return false }
        return focusingTab.guidInLocalDB == persistentID
    }

    private func isForeground(
        tab: Tab?,
        persistentID: String,
        in browserState: BrowserState
    ) -> Bool {
        if tab?.isActive == true { return true }
        guard let focusingTab = browserState.focusingTab else { return false }
        if let tab, focusingTab.guid == tab.guid { return true }
        return focusingTab.guidInLocalDB == persistentID
    }

    private func thumbnailImage(for tab: Tab) -> NSImage? {
        guard tab.guid >= 0,
              let data = thumbnailProvider(Int64(tab.guid)) else {
            return nil
        }
        return NSImage(data: data)
    }

    private func image(
        liveTab: Tab?,
        isForeground: Bool,
        cachedContent: TabPreviewContent?,
        includesImage: Bool
    ) -> (image: NSImage?, source: TabPreviewImageSource) {
        guard includesImage else {
            return (nil, .notRequested)
        }
        if isForeground {
            let tabID = liveTab.flatMap { $0.guid >= 0 ? Int64($0.guid) : nil }
            return (nil, .foreground(tabID: tabID))
        }

        guard let liveTab, liveTab.guid >= 0 else {
            return (nil, .unavailable(tabID: nil))
        }

        let tabID = Int64(liveTab.guid)
        let thumbnailSource = TabPreviewImageSource.thumbnail(tabID: tabID)
        if cachedContent?.imageSource == thumbnailSource, let cachedContent {
            return (cachedContent.image, thumbnailSource)
        }

        let unavailableSource = TabPreviewImageSource.unavailable(tabID: tabID)
        if cachedContent?.imageSource == unavailableSource {
            return (nil, unavailableSource)
        }

        if let thumbnail = thumbnailImage(for: liveTab) {
            return (thumbnail, thumbnailSource)
        }
        return (nil, unavailableSource)
    }
}

@MainActor
final class TabPreviewViewModel: ObservableObject {
    @Published private(set) var content: TabPreviewContent?
    var openURL: (URL) -> Void = { _ in }

    func update(_ content: TabPreviewContent) {
        self.content = content
    }
}

struct TabPreviewTitleView: View {
    let title: String
    let isMemoryReclaimed: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            if isMemoryReclaimed {
                Image(systemName: "leaf.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.green)
                    .fixedSize()
                    .accessibilityHidden(true)
            }

            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 14, weight: .semibold))
    }
}

struct TabPreviewView: View {
    @ObservedObject var viewModel: TabPreviewViewModel

    private enum Metrics {
        static let width: CGFloat = 280
        static let sitePreviewWidth: CGFloat = 340
        static let imageHeight: CGFloat = width * 10 / 16
        static let cornerRadius: CGFloat = 14
        static let sitePreviewCornerRadius = BookmarkFolderPreviewLayout.cornerRadius
    }

    var body: some View {
        if let content = viewModel.content, let sitePreviewKey = content.sitePreviewKey {
            VStack(alignment: .leading, spacing: 0) {
                TabPreviewTitleView(title: content.title, isMemoryReclaimed: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                SitePreviewView(
                    store: SitePreviewStore.shared,
                    key: sitePreviewKey,
                    onOpen: viewModel.openURL
                )
                .padding(.bottom, 6)
            }
            .frame(width: Metrics.sitePreviewWidth)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.sitePreviewCornerRadius))
            .background(SitePreviewCardBackground(cornerRadius: Metrics.sitePreviewCornerRadius))
            .fixedSize(horizontal: false, vertical: true)
        } else if let content = viewModel.content {
            VStack(spacing: 0) {
                if let image = content.image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: Metrics.width, height: Metrics.imageHeight)
                        .clipped()
                }

                VStack(alignment: .leading, spacing: 4) {
                    TabPreviewTitleView(
                        title: content.title,
                        isMemoryReclaimed: content.isMemoryReclaimed
                    )

                    if !content.url.isEmpty {
                        Text(TabPreviewURLPolicy.shortDisplayURL(for: content.url))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .frame(width: Metrics.width)
            .themedBackground(.windowBackground)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.cornerRadius, style: .continuous))
            .fixedSize()
        }
    }
}

@MainActor
final class TabPreviewController {
    private static let showDelay: TimeInterval = 0.5
    private static let handoffDelay: TimeInterval = 0.15
    /// Matches the folder preview's exit grace: time for the pointer to travel
    /// from the host into a site preview card, across other rows if need be.
    private static let sitePreviewExitGrace: TimeInterval = 0.3
    private static let handoffFrameAnimationDuration: TimeInterval = 0.18

    private weak var window: NSWindow?
    /// Shared window-scoped presentation surface. Split previews submit their
    /// own view through the same controller without sharing preview state.
    let presentationController: CustomTooltipController
    private let resolver: TabPreviewContentResolver
    private let viewModel = TabPreviewViewModel()
    private lazy var previewView = AnyView(TabPreviewView(viewModel: viewModel))
    private var sitePreviewCancellable: AnyCancellable?

    convenience init(window: NSWindow) {
        self.init(window: window, resolver: TabPreviewContentResolver())
    }

    init(window: NSWindow, resolver: TabPreviewContentResolver) {
        self.window = window
        presentationController = window.customTooltipController
        self.resolver = resolver
        sitePreviewCancellable = SitePreviewStore.shared.$entries
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Only site preview cards are interactive; re-lay out the one
                // on screen as its data lands.
                guard let self, let ownerID = self.presentationController.interactiveOwnerID else { return }
                self.presentationController.refreshVisible(ownerID: ownerID)
            }
    }

    func pointerEntered(
        ownerID: UUID,
        anchorView: NSView,
        anchorRectProvider: CustomTooltipAnchorRectProvider?,
        target: TabPreviewTarget,
        browserState: BrowserState,
        placement: CustomTooltipPlacement
    ) {
        guard let window,
              anchorView.window === window,
              resolver.isEligible(
                target,
                in: browserState,
                previewsEnabled: PhiPreferences.GeneralSettings.showTabPreviews.loadValue()
              ) else {
            presentationController.dismiss(ownerID: ownerID)
            return
        }
        let sitePreviewKey = refreshSitePreview(for: target, in: browserState)
        presentationController.pointerEntered(
            ownerID: ownerID,
            anchorView: anchorView,
            content: previewView,
            configuration: configuration(placement: placement, isInteractive: sitePreviewKey != nil),
            anchorRectProvider: anchorRectProvider,
            prepareForPresentation: preparation(
                anchorView: anchorView,
                target: target,
                browserState: browserState,
                reuseCurrentImage: false,
                includesSitePreview: sitePreviewKey != nil
            )
        )
    }

    func update(
        ownerID: UUID,
        anchorView: NSView,
        anchorRectProvider: CustomTooltipAnchorRectProvider?,
        target: TabPreviewTarget,
        browserState: BrowserState,
        placement: CustomTooltipPlacement
    ) {
        guard let window,
              anchorView.window === window,
              resolver.isEligible(
                target,
                in: browserState,
                previewsEnabled: PhiPreferences.GeneralSettings.showTabPreviews.loadValue()
              ) else {
            dismiss(ownerID: ownerID)
            return
        }
        let tooltipController = presentationController
        let isInteractive = refreshSitePreview(for: target, in: browserState) != nil
        let isActiveOwner = tooltipController.activeOwnerID == ownerID
        if isActiveOwner || tooltipController.pendingOwnerID == ownerID {
            tooltipController.update(
                ownerID: ownerID,
                anchorView: anchorView,
                content: previewView,
                configuration: configuration(placement: placement, isInteractive: isInteractive),
                anchorRectProvider: anchorRectProvider,
                prepareForPresentation: preparation(
                    anchorView: anchorView,
                    target: target,
                    browserState: browserState,
                    reuseCurrentImage: isActiveOwner,
                    includesSitePreview: isInteractive
                )
            )
        } else {
            tooltipController.pointerEntered(
                ownerID: ownerID,
                anchorView: anchorView,
                content: previewView,
                configuration: configuration(placement: placement, isInteractive: isInteractive),
                anchorRectProvider: anchorRectProvider,
                prepareForPresentation: preparation(
                    anchorView: anchorView,
                    target: target,
                    browserState: browserState,
                    reuseCurrentImage: false,
                    includesSitePreview: isInteractive
                )
            )
        }
    }

    func pointerExited(ownerID: UUID) {
        presentationController.pointerExited(ownerID: ownerID)
    }

    func dismiss(ownerID: UUID) {
        presentationController.dismiss(ownerID: ownerID)
    }

    private func configuration(
        placement: CustomTooltipPlacement,
        isInteractive: Bool
    ) -> CustomTooltipConfiguration {
        var configuration = CustomTooltipConfiguration(
            showDelay: Self.showDelay,
            displayDuration: nil,
            placement: placement,
            handoffDelay: Self.handoffDelay,
            handoffGroup: .tabPreview,
            handoffFrameAnimationDuration: Self.handoffFrameAnimationDuration
        )
        configuration.isInteractive = isInteractive
        if isInteractive {
            configuration.handoffDelay = Self.sitePreviewExitGrace
        }
        return configuration
    }

    /// Starts a Site Preview query as the pointer enters, so the data is
    /// usually there by the time the show delay ends.
    private func refreshSitePreview(
        for target: TabPreviewTarget,
        in browserState: BrowserState
    ) -> SitePreviewStore.Key? {
        guard let key = resolver.sitePreviewKey(for: target, in: browserState) else { return nil }
        SitePreviewStore.shared.refreshIfNeeded(key: key, windowID: browserState.windowId)
        return key
    }

    private func preparation(
        anchorView: NSView,
        target: TabPreviewTarget,
        browserState: BrowserState,
        reuseCurrentImage: Bool,
        includesSitePreview: Bool
    ) -> CustomTooltipPresentationPreparation {
        { [weak self, weak anchorView, weak browserState] in
            guard let self,
                  let window = self.window,
                  anchorView?.window === window,
                  let browserState else {
                return false
            }
            let reusableContent = reuseCurrentImage ? self.viewModel.content : nil
            guard self.resolver.isEligible(
                target,
                in: browserState,
                previewsEnabled: PhiPreferences.GeneralSettings.showTabPreviews.loadValue()
            ) else {
                return false
            }
            guard let content = self.resolver.resolve(
                target,
                in: browserState,
                reusing: reusableContent,
                includesSitePreview: includesSitePreview
            ) else {
                return false
            }
            self.viewModel.openURL = { [weak self, weak browserState] url in
                switch target {
                case .tab(let tab):
                    browserState?.openOrFocusPinnedTab(tab, url: url.absoluteString)
                case .bookmark(let bookmark):
                    browserState?.openBookmark(bookmark, pageURL: url.absoluteString)
                }
                self?.presentationController.dismissAll()
            }
            self.viewModel.update(content)
            return true
        }
    }
}

@MainActor
final class TabPreviewRegistration {
    let ownerID = UUID()
    var onEligibilityChanged: ((Bool) -> Void)?
    /// Whether this host's site preview card is on screen; the host keeps its
    /// hover highlight meanwhile, as for the bookmark folder preview.
    var onInteractivePresentationChange: ((Bool) -> Void)?

    private weak var anchorView: NSView?
    private weak var browserState: BrowserState?
    private weak var activeController: TabPreviewController?
    private var anchorRectProvider: CustomTooltipAnchorRectProvider?
    private var target: TabPreviewTarget?
    private var targetID: TabPreviewTargetID?
    private var placement: CustomTooltipPlacement = .below
    private var isHovering = false
    private var isDragging = false
    private var targetCancellables = Set<AnyCancellable>()
    private var liveTabCancellables = Set<AnyCancellable>()
    private var hoverStateCancellables = Set<AnyCancellable>()
    private weak var observedLiveTab: Tab?
    private let resolver = TabPreviewContentResolver()
    private var presentationCancellable: AnyCancellable?
    private var isInteractivePresented = false

    func configure(
        anchorView: NSView,
        target: TabPreviewTarget,
        browserState: BrowserState,
        placement: CustomTooltipPlacement,
        anchorRectProvider: CustomTooltipAnchorRectProvider? = nil
    ) {
        let nextTargetID = target.logicalID
        let sameTarget = targetID == nextTargetID
            && self.browserState === browserState
        let sameWindow = self.anchorView?.window === anchorView.window
        let canRebindVisibleSurface = isHovering && sameWindow
        if !sameTarget && !canRebindVisibleSurface {
            dismissImmediately()
        }
        self.anchorView = anchorView
        self.anchorRectProvider = anchorRectProvider
        self.target = target
        targetID = nextTargetID
        self.browserState = browserState
        self.placement = placement
        isDragging = browserState.tabDraggingSession.snapshot.isDragging
        subscribe(to: target)
        if isHovering {
            subscribeToHoveredState(browserState)
        }
        guard updateEligibility() else {
            dismissImmediately()
            return
        }
        if isHovering {
            if sameTarget {
                refreshIfHovering()
            } else {
                present()
            }
        }
    }

    func setHovering(_ hovering: Bool) {
        guard isHovering != hovering else { return }
        isHovering = hovering
        if hovering {
            guard let browserState else { return }
            isDragging = browserState.tabDraggingSession.snapshot.isDragging
            subscribeToResolvedLiveTab()
            subscribeToHoveredState(browserState)
            guard updateEligibility() else {
                dismissImmediately()
                return
            }
            present()
        } else {
            hoverStateCancellables.removeAll()
            isDragging = false
            activeController?.pointerExited(ownerID: ownerID)
        }
    }

    func cancelForInteraction() {
        isHovering = false
        hoverStateCancellables.removeAll()
        isDragging = false
        dismissImmediately()
    }

    func invalidate() {
        isHovering = false
        dismissImmediately()
        targetCancellables.removeAll()
        liveTabCancellables.removeAll()
        hoverStateCancellables.removeAll()
        anchorView = nil
        anchorRectProvider = nil
        browserState = nil
        target = nil
        targetID = nil
        observedLiveTab = nil
        isDragging = false
        onEligibilityChanged?(false)
    }

    private func present() {
        guard isHovering,
              !isDragging,
              let anchorView,
              let window = anchorView.window,
              let target,
              let browserState else { return }
        let controller = window.tabPreviewController
        if activeController !== controller {
            activeController?.dismiss(ownerID: ownerID)
            setActiveController(controller)
        }
        controller.pointerEntered(
            ownerID: ownerID,
            anchorView: anchorView,
            anchorRectProvider: anchorRectProvider,
            target: target,
            browserState: browserState,
            placement: placement
        )
    }

    private func refreshIfHovering() {
        guard updateEligibility() else {
            dismissImmediately()
            return
        }
        guard isHovering,
              let anchorView,
              let target,
              let browserState else { return }
        guard let controller = activeController ?? anchorView.window?.tabPreviewController else {
            return
        }
        if activeController !== controller {
            setActiveController(controller)
        }
        controller.update(
            ownerID: ownerID,
            anchorView: anchorView,
            anchorRectProvider: anchorRectProvider,
            target: target,
            browserState: browserState,
            placement: placement
        )
    }

    private func dismissImmediately() {
        activeController?.dismiss(ownerID: ownerID)
        setActiveController(nil)
    }

    private func setActiveController(_ controller: TabPreviewController?) {
        activeController = controller
        presentationCancellable = controller?.presentationController.$interactiveOwnerID
            .map { [ownerID] in $0 == ownerID }
            .removeDuplicates()
            .sink { [weak self] in self?.setInteractivePresented($0) }
        if controller == nil {
            setInteractivePresented(false)
        }
    }

    private func setInteractivePresented(_ isPresented: Bool) {
        guard isInteractivePresented != isPresented else { return }
        isInteractivePresented = isPresented
        onInteractivePresentationChange?(isPresented)
    }

    @discardableResult
    private func updateEligibility() -> Bool {
        guard let target, let browserState else {
            onEligibilityChanged?(false)
            return false
        }
        let isCurrentlyDragging = isDragging
            || browserState.tabDraggingSession.snapshot.isDragging
        let isEligible = !isCurrentlyDragging
            && resolver.isEligible(
                target,
                in: browserState,
                previewsEnabled: PhiPreferences.GeneralSettings.showTabPreviews.loadValue()
            )
        onEligibilityChanged?(isEligible)
        return isEligible
    }

    private func subscribeToHoveredState(_ browserState: BrowserState) {
        hoverStateCancellables.removeAll()
        browserState.$focusingTab
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &hoverStateCancellables)
        browserState.$splits
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &hoverStateCancellables)
        browserState.$tabs
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.liveTabSetChanged() }
            .store(in: &hoverStateCancellables)
        browserState.$pinnedTabs
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &hoverStateCancellables)
        // The first hover asks Mirage what it previews; re-evaluate once it answers.
        SitePreviewStore.shared.$capabilities
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &hoverStateCancellables)
        browserState.tabDraggingSession.isDraggingPublisher
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isDragging in
                guard let self else { return }
                self.isDragging = isDragging
                if isDragging {
                    self.updateEligibility()
                    self.dismissImmediately()
                } else {
                    self.refreshIfHovering()
                }
            }
            .store(in: &hoverStateCancellables)
    }

    private func subscribe(to target: TabPreviewTarget) {
        targetCancellables.removeAll()
        liveTabCancellables.removeAll()
        observedLiveTab = nil

        switch target {
        case .tab(let tab):
            tab.$title
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            tab.$url
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            tab.$isActive
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            tab.$cachedFaviconData
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            tab.$liveFaviconData
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
        case .bookmark(let bookmark):
            bookmark.$title
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$url
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$isActive
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$isOpened
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.liveTabBindingChanged() }
                .store(in: &targetCancellables)
            bookmark.$secondaryUrl
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$isEditing
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$cachedFaviconData
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
            bookmark.$liveFaviconData
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshIfHovering() }
                .store(in: &targetCancellables)
        }

        subscribeToResolvedLiveTab()
    }

    private func liveTabSetChanged() {
        subscribeToResolvedLiveTab()
        refreshIfHovering()
    }

    private func liveTabBindingChanged() {
        subscribeToResolvedLiveTab()
        refreshIfHovering()
    }

    private func subscribeToResolvedLiveTab() {
        guard let target, let browserState else {
            liveTabCancellables.removeAll()
            observedLiveTab = nil
            return
        }
        let nextLiveTab = resolver.liveTab(for: target, in: browserState)
        if let observedLiveTab, observedLiveTab === nextLiveTab {
            return
        }
        if observedLiveTab == nil,
           nextLiveTab == nil,
           liveTabCancellables.isEmpty {
            return
        }

        liveTabCancellables.removeAll()
        observedLiveTab = nextLiveTab
        guard let nextLiveTab else { return }
        Publishers.CombineLatest(nextLiveTab.$isDiscarded, nextLiveTab.$isUnloaded)
            .map { $0 || $1 }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)

        if case .tab(let targetTab) = target, targetTab === nextLiveTab {
            return
        }

        nextLiveTab.$title
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)
        nextLiveTab.$url
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)
        nextLiveTab.$isActive
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)
        nextLiveTab.$cachedFaviconData
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)
        nextLiveTab.$liveFaviconData
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfHovering() }
            .store(in: &liveTabCancellables)
    }
}

@MainActor
protocol TabPreviewInteractionCancelling: AnyObject {
    func cancelTabPreviewForInteraction()
}

private var tabPreviewControllerKey: UInt8 = 0

@MainActor
extension NSWindow {
    var tabPreviewController: TabPreviewController {
        if let controller = objc_getAssociatedObject(
            self,
            &tabPreviewControllerKey
        ) as? TabPreviewController {
            return controller
        }

        let controller = TabPreviewController(window: self)
        objc_setAssociatedObject(
            self,
            &tabPreviewControllerKey,
            controller,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return controller
    }
}
