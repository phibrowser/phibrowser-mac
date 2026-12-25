// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import SwiftUI

final class OverlayToastCenter: ObservableObject {
    static let shared = OverlayToastCenter()

    typealias TargetResolver = (OverlayToastTarget) -> Int?
    typealias Scheduler = (_ delay: TimeInterval, _ action: @escaping () -> Void) -> AnyCancellable
    typealias IDFactory = () -> UUID

    private struct WindowQueue {
        var active: [OverlayToastPlacement: OverlayToastItem] = [:]
        var queued: [OverlayToastPlacement: [OverlayToastItem]] = [:]

        var isEmpty: Bool {
            active.isEmpty && queued.values.allSatisfy(\.isEmpty)
        }
    }

    static let defaultDuration: TimeInterval = 3

    private let targetResolver: TargetResolver
    private let scheduler: Scheduler
    private let idFactory: IDFactory

    private var queuesByWindowId: [Int: WindowQueue] = [:]
    private var dismissalsByToastId: [UUID: AnyCancellable] = [:]

    @Published private var visibleToastsByWindowId: [Int: [OverlayToastItem]] = [:]

    init(
        targetResolver: @escaping TargetResolver = OverlayToastCenter.resolveTarget,
        scheduler: @escaping Scheduler = { delay, action in
            OverlayToastCenter.scheduleOnMainQueue(delay: delay, action: action)
        },
        idFactory: @escaping IDFactory = UUID.init
    ) {
        self.targetResolver = targetResolver
        self.scheduler = scheduler
        self.idFactory = idFactory
    }

    func visibleToastsPublisher(for windowId: Int) -> AnyPublisher<[OverlayToastItem], Never> {
        performOnMainQueue {
            $visibleToastsByWindowId
                .map { $0[windowId] ?? [] }
                .removeDuplicates()
                .eraseToAnyPublisher()
        }
    }

    func visibleToasts(for windowId: Int) -> [OverlayToastItem] {
        performOnMainQueue {
            visibleToastsByWindowId[windowId] ?? []
        }
    }

    @discardableResult
    func show(
        title: String,
        message: String? = nil,
        duration: TimeInterval = OverlayToastCenter.defaultDuration,
        placement: OverlayToastPlacement = .topCenter,
        shareURLs: [URL] = [],
        in target: OverlayToastTarget = .activeWindow,
        action: OverlayToastAction? = nil,
        secondaryAction: OverlayToastAction? = nil,
        id: UUID? = nil,
        messageKeycap: String? = nil,
        colorScheme: ColorScheme? = nil
    ) -> UUID? {
        performOnMainQueue {
            showOnMainQueue(
                title: title,
                message: message,
                duration: duration,
                placement: placement,
                shareURLs: shareURLs,
                in: target,
                action: action,
                secondaryAction: secondaryAction,
                id: id,
                messageKeycap: messageKeycap,
                colorScheme: colorScheme
            )
        }
    }

    @discardableResult
    func show(
        title: String,
        message: String? = nil,
        duration: TimeInterval = OverlayToastCenter.defaultDuration,
        placement: OverlayToastPlacement = .topCenter,
        shareURLs: [URL] = [],
        in browserState: BrowserState
    ) -> UUID? {
        performOnMainQueue {
            showOnMainQueue(
                title: title,
                message: message,
                duration: duration,
                placement: placement,
                shareURLs: shareURLs,
                in: .windowId(browserState.windowId)
            )
        }
    }

    @discardableResult
    func dismiss(id: UUID) -> Bool {
        performOnMainQueue {
            dismissOnMainQueue(id: id)
        }
    }

    func clearWindow(windowId: Int) {
        performOnMainQueue {
            clearWindowOnMainQueue(windowId: windowId)
        }
    }

    func pauseDismissal(id: UUID) {
        performOnMainQueue {
            dismissalsByToastId[id]?.cancel()
            dismissalsByToastId[id] = nil
        }
    }

    private func showOnMainQueue(
        title: String,
        message: String?,
        duration: TimeInterval,
        placement: OverlayToastPlacement,
        shareURLs: [URL],
        in target: OverlayToastTarget,
        action: OverlayToastAction? = nil,
        secondaryAction: OverlayToastAction? = nil,
        id: UUID? = nil,
        messageKeycap: String? = nil,
        colorScheme: ColorScheme? = nil
    ) -> UUID? {
        guard let windowId = targetResolver(target) else {
            AppLogWarn("[OverlayToast] Drop toast without target window: title=\(title)")
            return nil
        }

        let toast = OverlayToastItem(
            id: id ?? idFactory(),
            title: title,
            message: message,
            duration: duration > 0 ? duration : Self.defaultDuration,
            placement: placement,
            shareURLs: shareURLs,
            action: action,
            secondaryAction: secondaryAction,
            messageKeycap: messageKeycap,
            colorScheme: colorScheme
        )
        enqueueOnMainQueue(toast, for: windowId)
        return toast.id
    }

    private func dismissOnMainQueue(id: UUID) -> Bool {
        for (windowId, windowQueue) in queuesByWindowId {
            if let placement = windowQueue.active.first(where: { $0.value.id == id })?.key {
                dismissalsByToastId[id]?.cancel()
                dismissalsByToastId[id] = nil

                var updatedQueue = windowQueue
                updatedQueue.active[placement] = nil
                queuesByWindowId[windowId] = updatedQueue
                presentNextToastOnMainQueue(for: windowId, placement: placement)
                return true
            }

            var updatedQueue = windowQueue
            for placement in OverlayToastPlacement.allCases {
                guard var queuedToasts = updatedQueue.queued[placement],
                      let index = queuedToasts.firstIndex(where: { $0.id == id })
                else {
                    continue
                }
                queuedToasts.remove(at: index)
                updatedQueue.queued[placement] = queuedToasts
                queuesByWindowId[windowId] = updatedQueue
                publishVisibleToastsOnMainQueue(for: windowId)
                return true
            }
        }

        return false
    }

    private func clearWindowOnMainQueue(windowId: Int) {
        guard let queue = queuesByWindowId.removeValue(forKey: windowId) else {
            setVisibleToastsOnMainQueue(nil, for: windowId)
            return
        }

        for toast in queue.active.values {
            dismissalsByToastId[toast.id]?.cancel()
            dismissalsByToastId[toast.id] = nil
        }
        setVisibleToastsOnMainQueue(nil, for: windowId)
    }

    private func enqueueOnMainQueue(_ toast: OverlayToastItem, for windowId: Int) {
        var queue = queuesByWindowId[windowId] ?? WindowQueue()

        if let activeToast = queue.active[toast.placement] {
            dismissalsByToastId[activeToast.id]?.cancel()
            dismissalsByToastId[activeToast.id] = nil
            queue.active[toast.placement] = nil
        }

        queue.queued[toast.placement] = [toast]
        queuesByWindowId[windowId] = queue
        presentNextToastOnMainQueue(for: windowId, placement: toast.placement)
    }

    private func presentNextToastOnMainQueue(for windowId: Int, placement: OverlayToastPlacement) {
        var queue = queuesByWindowId[windowId] ?? WindowQueue()
        guard queue.active[placement] == nil else {
            publishVisibleToastsOnMainQueue(for: windowId)
            return
        }
        guard var queuedToasts = queue.queued[placement], !queuedToasts.isEmpty else {
            queuesByWindowId[windowId] = queue
            publishVisibleToastsOnMainQueue(for: windowId)
            return
        }

        let nextToast = queuedToasts.removeFirst()
        queue.queued[placement] = queuedToasts
        queue.active[placement] = nextToast
        queuesByWindowId[windowId] = queue

        // An infinite duration keeps the toast until one of its actions runs.
        if nextToast.duration.isFinite {
            dismissalsByToastId[nextToast.id] = scheduler(nextToast.duration) { [weak self] in
                _ = self?.dismiss(id: nextToast.id)
            }
        }

        publishVisibleToastsOnMainQueue(for: windowId)
    }

    private func publishVisibleToastsOnMainQueue(for windowId: Int) {
        guard let queue = queuesByWindowId[windowId] else {
            setVisibleToastsOnMainQueue(nil, for: windowId)
            return
        }

        let visibleToasts = OverlayToastPlacement.allCases.compactMap { queue.active[$0] }
        if visibleToasts.isEmpty, queue.isEmpty {
            queuesByWindowId[windowId] = nil
            setVisibleToastsOnMainQueue(nil, for: windowId)
        } else {
            setVisibleToastsOnMainQueue(visibleToasts, for: windowId)
        }
    }

    private func setVisibleToastsOnMainQueue(_ toasts: [OverlayToastItem]?, for windowId: Int) {
        var updatedVisibleToasts = visibleToastsByWindowId
        updatedVisibleToasts[windowId] = toasts
        visibleToastsByWindowId = updatedVisibleToasts
    }

    private func performOnMainQueue<T>(_ action: () -> T) -> T {
        if Thread.isMainThread {
            return action()
        }
        return DispatchQueue.main.sync(execute: action)
    }

    private static func resolveTarget(_ target: OverlayToastTarget) -> Int? {
        switch target {
        case .activeWindow:
            return BrowserWindowControllersManager.shared.getActiveWindowState()?.windowId
        case .windowId(let windowId):
            return windowId
        }
    }

    private static func scheduleOnMainQueue(delay: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
        let workItem = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        return AnyCancellable {
            workItem.cancel()
        }
    }
}

extension OverlayToastCenter {
    static let fullscreenHintOptOutTitle = NSLocalizedString(
        "browser.fullscreenHint.dontShowAgain",
        value: "Don't show again",
        comment: "Button that hides future exit tips on this Mac for the current full screen mode (browser window or web page).")

    /// An opt-out consumes the request so Chromium won't show its own bubble.
    func showBrowserFullscreenExitHint(message: String, keycap: String, id: UUID,
                                       windowId: Int, defaults: UserDefaults = .standard) -> Bool {
        let preference = PhiPreferences.GeneralSettings.suppressBrowserFullscreenExitHint
        guard !preference.loadValue(from: defaults) else { return true }
        // A held Esc can request the same hint again after timeout or replacement.
        if visibleToasts(for: windowId).contains(where: { $0.id == id }) { return true }

        return show(
            title: "", message: message, duration: 3.8, placement: .topCenter,
            in: .windowId(windowId),
            action: OverlayToastAction(title: Self.fullscreenHintOptOutTitle, isBordered: true) {
                defaults.set(true, forKey: preference.rawValue)
            },
            id: id, messageKeycap: keycap) != nil
    }

    @MainActor
    @discardableResult
    func showBackgroundTabCreation(_ tab: Tab, in browserState: BrowserState) -> UUID? {
        guard !browserState.isKioskWindow,
              !browserState.layoutMode.isTraditional,
              browserState.sidebarCollapsed,
              browserState.windowController?.isPresentedOrLegacy != false,
              browserState.normalTabs.contains(where: { $0 === tab }) else { return nil }

        let title = NSLocalizedString(
            "tabs.backgroundCreation.confirmation",
            value: "New Tab Created",
            comment: "Clickable toast shown when a link opens in a background tab while the sidebar is collapsed; clicking switches to the new tab")
        return show(
            title: title,
            placement: .topTrailing,
            in: .windowId(browserState.windowId),
            action: OverlayToastAction(title: title, usesWholeToast: true) { [weak browserState, weak tab] in
                guard let browserState, let tab,
                      browserState.tabs.contains(where: { $0 === tab }) else { return }
                tab.makeSelfActive()
            })
    }

    @MainActor
    @discardableResult
    func showAutoArchivedTabs(_ count: Int, in browserState: BrowserState) -> UUID? {
        guard count > 0 else { return nil }
        let format = NSLocalizedString("tabArchive.toast.confirmation", value: "%d tabs auto archived.",
            comment: "Auto Archive toast - %d is the number of tabs successfully archived in this scan")
        let viewArchive = NSLocalizedString("tabArchive.toast.viewArchive", value: "View Archive",
            comment: "Auto Archive toast - Button opening the Archived section of History")
        let profileId = browserState.profileId
        return show(title: String.localizedStringWithFormat(format, count),
                    placement: .topTrailing, in: .windowId(browserState.windowId),
                    action: OverlayToastAction(title: viewArchive, isBordered: true) { [weak browserState] in
                        guard let browserState, browserState.profileId == profileId else { return }
                        browserState.createTab(HistoryRoute.archivedURL)
                    })
    }

    @discardableResult
    func showClearedTabsConfirmation(in browserState: BrowserState) -> UUID? {
        let format = NSLocalizedString(
            "tabs.clearAll.confirmation",
            value: "Cleared Tabs. Use %@ to undo.",
            comment: "Tab cleanup toast - Confirmation after tabs close; %@ is the Undo keyboard shortcut")
        return showUndoConfirmation(format, in: browserState)
    }

    @discardableResult
    func showFolderDeletedConfirmation(in browserState: BrowserState) -> UUID? {
        let format = NSLocalizedString(
            "common.bookmarkDeletion.folderDeleted",
            value: "Folder deleted. Use %@ to undo.",
            comment: "Toast after deleting a bookmark folder; %@ is the Undo keyboard shortcut")
        return showUndoConfirmation(format, in: browserState)
    }

    private func showUndoConfirmation(_ format: String, in browserState: BrowserState) -> UUID? {
        let shortcut = "⌘Z"
        return show(
            title: "", message: String(format: format, shortcut),
            placement: .topTrailing, in: .windowId(browserState.windowId),
            messageKeycap: shortcut)
    }

    /// The entry on top of the Space history no longer matches what is there
    /// (a tab or bookmark changed elsewhere), so it was dropped.
    @discardableResult
    func showSpaceUndoUnavailable(actionName: String, redo: Bool, in browserState: BrowserState) -> UUID? {
        let format = redo
            ? NSLocalizedString("spaceUndo.unavailable.redo", value: "Can't redo %@. It changed since then.", comment: "Space Undo toast - A redo could not run because its tabs or bookmarks changed; %@ is the action name, such as Close Tab")
            : NSLocalizedString("spaceUndo.unavailable.undo", value: "Can't undo %@. It changed since then.", comment: "Space Undo toast - An undo could not run because its tabs or bookmarks changed; %@ is the action name, such as Close Tab")
        return show(title: "", message: String(format: format, actionName),
                    placement: .topTrailing, in: .windowId(browserState.windowId))
    }

    @discardableResult
    func showHighlightLinkCopyConfirmation(url: URL, in browserState: BrowserState) -> UUID? {
        let title = NSLocalizedString(
            "browser.highlightLink.copied",
            value: "Link copied to highlight",
            comment: "Toast shown after copying a link to highlighted text, including when a short link is unavailable")
        return show(title: title, placement: .topTrailing, shareURLs: [url], in: browserState)
    }

    /// Shown after Cmd+D instead of an editor, so saving never blocks the page.
    @discardableResult
    func showBookmarkSavedConfirmation(alreadyBookmarked: Bool,
                                       in browserState: BrowserState,
                                       onEdit: @escaping @MainActor () -> Void) -> UUID? {
        let title = alreadyBookmarked
            ? NSLocalizedString("browser.bookmarkShortcut.alreadySavedToast", value: "Already Bookmarked", comment: "Toast shown when the bookmark shortcut is used on a page or split that is already bookmarked")
            : NSLocalizedString("browser.bookmarkShortcut.savedToast", value: "Added to Bookmarks", comment: "Toast shown after the bookmark shortcut saves the current page or split as a bookmark")
        let editTitle = NSLocalizedString(
            "browser.bookmarkShortcut.editAction",
            value: "Edit",
            comment: "Button on the bookmark-saved toast that opens the editor for the bookmark's name, URL and folder")
        return show(
            title: title,
            placement: .topTrailing,
            in: .windowId(browserState.windowId),
            action: OverlayToastAction(title: editTitle, handler: onEdit))
    }

    @discardableResult
    func showURLCopyConfirmation(copiedURLs: [String], in browserState: BrowserState) -> UUID? {
        let title = copiedURLs.count > 1
            ? NSLocalizedString("app.copyTabURLsToast.multiple", value: "URLs Copied", comment: "Toast shown after copying selected tab URLs to the clipboard")
            : NSLocalizedString("app.copyTabURLsToast.single", value: "URL Copied", comment: "Toast shown after copying the selected tab URL to the clipboard")
        return show(title: title, placement: .topTrailing, shareURLs: copiedURLs.compactMap(URL.init(string:)), in: browserState)
    }
}
