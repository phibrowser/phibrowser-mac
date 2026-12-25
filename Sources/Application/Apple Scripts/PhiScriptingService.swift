// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Foundation

enum PhiScriptingTabScope: Equatable {
    case all
    case current
    case space(String)

    init(scope: String?, spaceId: String?) throws {
        switch scope?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "all" {
        case "all", "":
            self = .all
        case "current":
            self = .current
        case "space":
            guard let spaceId = Self.nonEmpty(spaceId) else {
                throw PhiScriptingError.invalidArgument
            }
            self = .space(spaceId)
        default:
            throw PhiScriptingError.invalidArgument
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

enum PhiScriptingError: Error, Equatable {
    case invalidArgument
    case noWindows
    case noActiveWindow
    case spaceNotFound
    case tabNotFound
    case windowNotFound
    case operationFailed
    /// Reported as `operation_failed` with a `split_full` reason, so clients
    /// that predate the reason still read a known code.
    case splitFull

    var code: String {
        switch self {
        case .invalidArgument: "invalid_argument"
        case .noWindows: "no_windows"
        case .noActiveWindow: "no_active_window"
        case .spaceNotFound: "space_not_found"
        case .tabNotFound: "tab_not_found"
        case .windowNotFound: "window_not_found"
        case .operationFailed, .splitFull: "operation_failed"
        }
    }

    var reason: String? {
        switch self {
        case .splitFull: "split_full"
        default: nil
        }
    }

    var message: String {
        switch self {
        case .invalidArgument:
            "One or more command arguments are invalid."
        case .noWindows:
            "Phi has no open browser windows."
        case .noActiveWindow:
            "Phi has no active normal browser window."
        case .spaceNotFound:
            "The selected Space is no longer available."
        case .tabNotFound:
            "The selected tab or saved item is no longer available."
        case .windowNotFound:
            "The selected window is no longer available."
        case .operationFailed:
            "Phi could not complete the requested operation."
        case .splitFull:
            "The split already has the most panes it can hold."
        }
    }
}

private func phiScriptingURLJSONObject(_ url: String?) -> Any {
    url.map(URLProcessor.phiBrandEnsuredUrlString) ?? NSNull()
}

struct PhiScriptingSpaceSnapshot: Equatable {
    let id: String
    let title: String
    let profileId: String
    let profileName: String
    let colorHex: String
    let iconData: String?
    let isActive: Bool
    let isOpen: Bool

    var jsonObject: [String: Any] {
        [
            "id": id,
            "title": title,
            "profileId": profileId,
            "profileName": profileName,
            "colorHex": colorHex,
            "iconData": iconData ?? NSNull(),
            "isActive": isActive,
            "isOpen": isOpen,
        ]
    }
}

/// The live split a tab is a pane of.
struct PhiScriptingTabSplitSnapshot: Equatable {
    let id: String
    /// The name the user gave the split; nil when it has none.
    let title: String?
    /// Zero-based slot of the tab in the split.
    let paneIndex: Int
    let paneCount: Int

    var jsonObject: [String: Any] {
        [
            "id": id,
            "title": title ?? NSNull(),
            "paneIndex": paneIndex,
            "paneCount": paneCount,
        ]
    }
}

struct PhiScriptingTabGroupSnapshot: Equatable {
    let id: String
    /// The name the user gave the group; nil when it has none.
    let title: String?

    var jsonObject: [String: Any] {
        [
            "id": id,
            "title": title ?? NSNull(),
        ]
    }
}

struct PhiScriptingTabSnapshot: Equatable {
    let id: String
    let windowId: String
    let spaceId: String
    let title: String
    let url: String?
    let isActive: Bool
    let isPinned: Bool
    var systemWindowId: Int? = nil
    var split: PhiScriptingTabSplitSnapshot? = nil
    var group: PhiScriptingTabGroupSnapshot? = nil

    var jsonObject: [String: Any] {
        var object: [String: Any] = [
            "id": id,
            "windowId": windowId,
            "systemWindowId": systemWindowId ?? NSNull(),
            "spaceId": spaceId,
            "title": title,
            "isActive": isActive,
            "isPinned": isPinned,
            "split": split?.jsonObject ?? NSNull(),
            "group": group?.jsonObject ?? NSNull(),
        ]
        object["url"] = phiScriptingURLJSONObject(url)
        return object
    }
}

struct PhiScriptingSavedPaneSnapshot: Equatable {
    let id: String
    let title: String
    let url: String?

    var jsonObject: [String: Any] {
        [
            "id": id,
            "title": title,
            "url": phiScriptingURLJSONObject(url),
        ]
    }
}

/// Every pane of a saved item in slot order: the item itself, then
/// `secondary`, then the panes of a split of three or four.
private func phiScriptingPanesJSONObject(
    id: String,
    title: String,
    url: String?,
    secondary: PhiScriptingSavedPaneSnapshot?,
    extraPanes: [PhiScriptingSavedPaneSnapshot]
) -> [[String: Any]] {
    let primary = PhiScriptingSavedPaneSnapshot(id: id, title: title, url: url)
    guard let secondary else { return [primary.jsonObject] }
    return ([primary, secondary] + extraPanes).map(\.jsonObject)
}

struct PhiScriptingPinnedTabSnapshot: Equatable {
    let id: String
    let scope: PinnedTabScope
    let ownerSpaceId: String?
    let spaceIds: [String]
    let title: String
    let url: String?
    /// Kept beside `panes` for clients that read only a pair.
    let secondary: PhiScriptingSavedPaneSnapshot?
    var extraPanes: [PhiScriptingSavedPaneSnapshot] = []

    var jsonObject: [String: Any] {
        [
            "id": id,
            "scope": scope.rawValue,
            "ownerSpaceId": ownerSpaceId ?? NSNull(),
            "spaceIds": spaceIds,
            "title": title,
            "url": phiScriptingURLJSONObject(url),
            "secondary": secondary?.jsonObject ?? NSNull(),
            "panes": phiScriptingPanesJSONObject(
                id: id,
                title: title,
                url: url,
                secondary: secondary,
                extraPanes: extraPanes
            ),
        ]
    }
}

struct PhiScriptingBookmarkSnapshot: Equatable {
    let id: String
    let spaceId: String
    let title: String
    let url: String?
    /// Kept beside `panes` for clients that read only a pair.
    let secondary: PhiScriptingSavedPaneSnapshot?
    var extraPanes: [PhiScriptingSavedPaneSnapshot] = []
    /// Titles of the folders holding the bookmark, outermost first.
    var folderPath: [String] = []

    var jsonObject: [String: Any] {
        [
            "id": id,
            "spaceId": spaceId,
            "title": title,
            "url": phiScriptingURLJSONObject(url),
            "secondary": secondary?.jsonObject ?? NSNull(),
            "panes": phiScriptingPanesJSONObject(
                id: id,
                title: title,
                url: url,
                secondary: secondary,
                extraPanes: extraPanes
            ),
            "folderPath": folderPath,
        ]
    }
}

/// Groups saved pinned rows into the items the sidebar shows: a solo pin, or
/// a split of two to `SplitGroup.maxPaneCount` pins. Membership follows
/// `BrowserState.pinnedSplitDBGuids`, reading persisted links only.
enum PhiScriptingPinnedSplitGrouping {
    struct Row: Equatable {
        let guid: String
        let partnerGuid: String?
        let paneGuids: [String]
    }

    /// Row indices of each item in row order; an item's first index is the
    /// row that names it.
    static func items(_ rows: [Row]) -> [[Int]] {
        var consumed = Set<Int>()
        var items: [[Int]] = []
        for (index, row) in rows.enumerated() where !consumed.contains(index) {
            let members = Set(memberGuids(of: row, in: rows))
            var memberIndices = rows.indices.filter {
                !consumed.contains($0) && members.contains(rows[$0].guid)
            }
            if !(2...SplitGroup.maxPaneCount).contains(memberIndices.count)
                || memberIndices.first != index {
                memberIndices = [index]
            }
            consumed.formUnion(memberIndices)
            items.append(memberIndices)
        }
        return items
    }

    private static func memberGuids(of row: Row, in rows: [Row]) -> [String] {
        // A half-written list may be missing from this row, so any row that
        // names this one counts.
        let listed = row.paneGuids.isEmpty
            ? rows.first(where: { $0.paneGuids.contains(row.guid) })?.paneGuids ?? []
            : row.paneGuids
        if !listed.isEmpty {
            return listed
        }
        if let partner = row.partnerGuid, !partner.isEmpty {
            return [row.guid, partner]
        }
        if let reverse = rows.first(where: { $0.partnerGuid == row.guid }) {
            return [row.guid, reverse.guid]
        }
        return []
    }
}

/// One Space's Chromium Browser. Its `id` is the opaque `windowId` the tab
/// commands take; every Space shown in the same on-screen window shares that
/// window's `systemWindowId`.
struct PhiScriptingWindowSnapshot: Equatable {
    let id: String
    let spaceId: String
    let tabs: [PhiScriptingTabSnapshot]
    var systemWindowId: Int? = nil
}

/// One on-screen browser window, identified by its window server number
/// (`CGWindowID`), the id window managers and Safari scripting use.
struct PhiScriptingSystemWindowSnapshot: Equatable {
    let systemWindowId: Int
    let title: String
    /// Screen coordinates with the origin at the top left of the main display.
    let bounds: CGRect
    let isActive: Bool
    let isFullScreen: Bool
    let isMiniaturized: Bool
    let activeSpaceId: String?
    let spaceIds: [String]
    let sessionWindowIds: [String]

    var jsonObject: [String: Any] {
        [
            "systemWindowId": systemWindowId,
            "title": title,
            "bounds": [
                "x": Double(bounds.origin.x),
                "y": Double(bounds.origin.y),
                "width": Double(bounds.width),
                "height": Double(bounds.height),
            ],
            "isActive": isActive,
            "isFullScreen": isFullScreen,
            "isMiniaturized": isMiniaturized,
            "activeSpaceId": activeSpaceId ?? NSNull(),
            "spaceIds": spaceIds,
            "windowIds": sessionWindowIds,
        ]
    }
}

struct PhiScriptingSnapshot: Equatable {
    let spaces: [PhiScriptingSpaceSnapshot]
    let windows: [PhiScriptingWindowSnapshot]
    let systemWindows: [PhiScriptingSystemWindowSnapshot]
    let pinnedTabs: [PhiScriptingPinnedTabSnapshot]
    let bookmarks: [PhiScriptingBookmarkSnapshot]
    let activeWindowId: String?

    init(
        spaces: [PhiScriptingSpaceSnapshot],
        windows: [PhiScriptingWindowSnapshot],
        systemWindows: [PhiScriptingSystemWindowSnapshot] = [],
        pinnedTabs: [PhiScriptingPinnedTabSnapshot] = [],
        bookmarks: [PhiScriptingBookmarkSnapshot] = [],
        activeWindowId: String?
    ) {
        self.spaces = spaces
        self.windows = windows
        self.systemWindows = systemWindows
        self.pinnedTabs = pinnedTabs
        self.bookmarks = bookmarks
        self.activeWindowId = activeWindowId
    }
}

struct PhiScriptingSavedItemsSnapshot: Equatable {
    let pinnedTabs: [PhiScriptingPinnedTabSnapshot]
    let bookmarks: [PhiScriptingBookmarkSnapshot]
}

enum PhiScriptingOperationResult: String {
    case completed
    case accepted
    case failed
}

enum PhiScriptingWindowCreation: Equatable {
    case ready(systemWindowId: Int)
    /// The window was requested but did not appear before the wait ended.
    case pending
    case failed
}

enum PhiScriptingSlotRouting {
    static func preferredSlot<Slot>(
        focusedSlot: Slot?,
        slots: [Slot],
        containsTargetSpace: (Slot) -> Bool
    ) -> Slot? {
        focusedSlot
            ?? slots.first(where: containsTargetSpace)
            ?? slots.first
    }
}

@MainActor
struct PhiScriptingDependencies {
    var snapshot: () -> PhiScriptingSnapshot
    var savedItems: (_ targetSpaceId: String?) -> PhiScriptingSavedItemsSnapshot
    var activateSpace: (String) -> PhiScriptingOperationResult
    var activateWindow: (_ systemWindowId: Int) -> PhiScriptingOperationResult
    var activateTab: (String, String) -> PhiScriptingOperationResult
    var closeTab: (String, String) -> PhiScriptingOperationResult
    var reloadTab: (String, String) -> PhiScriptingOperationResult
    var forceReloadTab: (String, String) -> PhiScriptingOperationResult
    var addSplitView: (String, String) -> PhiScriptingOperationResult
    var openPinnedTab: (String, String) -> PhiScriptingOperationResult
    var openBookmark: (String, String) -> PhiScriptingOperationResult
    var openTab: (_ address: String, _ spaceId: String?, _ systemWindowId: Int?) -> PhiScriptingOperationResult
    /// Reports through the callback once the window exists, after returning
    /// `.accepted`; never calls it when returning `.failed`.
    var createWindow: (
        _ spaceId: String?,
        _ address: String?,
        _ completion: @escaping @MainActor (PhiScriptingWindowCreation) -> Void
    ) -> PhiScriptingOperationResult
    var createIncognitoWindow: () -> PhiScriptingOperationResult
    var createKioskWindow: (String) -> PhiScriptingOperationResult
    var createIncognitoSpace: () -> PhiScriptingOperationResult
    var applicationVersion: () -> (version: String, build: String)
    var chromiumDataDirectory: () -> String
}

@MainActor
final class PhiScriptingService {
    static let schemaVersion = 1
    static let apiVersion = 3
    static let spaceIconPointSize: CGFloat = 20
    static let spaceIconScale: CGFloat = 2
    static let shared = PhiScriptingService(dependencies: .live)

    private let dependencies: PhiScriptingDependencies

    init(dependencies: PhiScriptingDependencies) {
        self.dependencies = dependencies
    }

    static func spaceIconData(for storedValue: String) -> String? {
        SpaceIconView.rasterizedImage(
            for: storedValue,
            canvasSize: spaceIconPointSize,
            scale: spaceIconScale
        )?
        .pngData()?
        .base64EncodedString()
    }

    static func shouldBlockIncognitoSpaceCreation(
        isSessionRestoreInFlight: Bool,
        isLazyReopenArmed: Bool
    ) -> Bool {
        SpaceManager.reopenDropsActivations(
            isSessionRestoreInFlight: isSessionRestoreInFlight,
            isLazyReopenArmed: isLazyReopenArmed
        )
    }

    func listSpaces() -> [String: Any] {
        let spaces = dependencies.snapshot().spaces.map(\.jsonObject)
        return success(["spaces": spaces])
    }

    func listWindows() -> [String: Any] {
        let windows = dependencies.snapshot().systemWindows.map(\.jsonObject)
        return success(["windows": windows])
    }

    func listTabs(scope: PhiScriptingTabScope) -> [String: Any] {
        let snapshot = dependencies.snapshot()

        let targetSpaceId: String?
        let windows: [PhiScriptingWindowSnapshot]
        switch scope {
        case .all:
            targetSpaceId = nil
            windows = snapshot.windows
        case .current:
            guard let activeWindowId = snapshot.activeWindowId,
                  let activeWindow = snapshot.windows.first(where: { $0.id == activeWindowId }) else {
                return failure(.noActiveWindow)
            }
            targetSpaceId = activeWindow.spaceId
            windows = snapshot.windows.filter { $0.spaceId == activeWindow.spaceId }
        case .space(let spaceId):
            guard snapshot.spaces.contains(where: { $0.id == spaceId }) else {
                return failure(.spaceNotFound)
            }
            targetSpaceId = spaceId
            windows = snapshot.windows.filter { $0.spaceId == spaceId }
        }

        let savedItems = dependencies.savedItems(targetSpaceId)
        return success([
            "tabs": windows.flatMap(\.tabs).map(\.jsonObject),
            "pinnedTabs": savedItems.pinnedTabs.map(\.jsonObject),
            "bookmarks": savedItems.bookmarks.map(\.jsonObject),
            "targetSpaceId": targetSpaceId ?? NSNull(),
        ])
    }

    func getActiveSpace() -> [String: Any] {
        let snapshot = dependencies.snapshot()
        guard let activeWindowId = snapshot.activeWindowId,
              let activeWindow = snapshot.windows.first(where: { $0.id == activeWindowId }),
              let activeSpace = snapshot.spaces.first(where: { $0.id == activeWindow.spaceId }) else {
            return failure(.noActiveWindow)
        }
        return success(["space": activeSpace.jsonObject])
    }

    func activateSpace(spaceId: String?) -> [String: Any] {
        guard let spaceId = nonEmpty(spaceId) else {
            return failure(.invalidArgument)
        }
        let snapshot = dependencies.snapshot()
        guard snapshot.spaces.contains(where: { $0.id == spaceId }) else {
            return failure(.spaceNotFound)
        }
        guard !snapshot.windows.isEmpty else {
            return failure(.noWindows)
        }
        return response(for: dependencies.activateSpace(spaceId))
    }

    func activateWindow(systemWindowId: Int) -> [String: Any] {
        guard dependencies.snapshot().systemWindows.contains(where: {
            $0.systemWindowId == systemWindowId
        }) else {
            return failure(.windowNotFound)
        }
        return response(for: dependencies.activateWindow(systemWindowId))
    }

    func activateTab(windowId: String?, tabId: String?) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId, action: dependencies.activateTab)
    }

    func closeTab(windowId: String?, tabId: String?) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId, action: dependencies.closeTab)
    }

    func reloadTab(windowId: String?, tabId: String?) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId, action: dependencies.reloadTab)
    }

    func forceReloadTab(windowId: String?, tabId: String?) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId, action: dependencies.forceReloadTab)
    }

    /// Pairs a plain tab with a new tab, or adds a new pane after the tab when
    /// it is already in a split.
    func addSplitView(windowId: String?, tabId: String?) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId) { windowId, tabId, tab in
            if let split = tab.split, split.paneCount >= SplitGroup.maxPaneCount {
                return failure(.splitFull)
            }
            return response(for: dependencies.addSplitView(windowId, tabId))
        }
    }

    func openPinnedTab(spaceId: String?, pinnedTabId: String?) -> [String: Any] {
        guard let spaceId = nonEmpty(spaceId),
              let pinnedTabId = nonEmpty(pinnedTabId) else {
            return failure(.invalidArgument)
        }
        let snapshot = dependencies.snapshot()
        guard snapshot.spaces.contains(where: { $0.id == spaceId }) else {
            return failure(.spaceNotFound)
        }
        guard dependencies.savedItems(spaceId).pinnedTabs.contains(where: {
            $0.id == pinnedTabId && $0.spaceIds.contains(spaceId)
        }) else {
            return failure(.tabNotFound)
        }
        return response(for: dependencies.openPinnedTab(spaceId, pinnedTabId))
    }

    func openBookmark(spaceId: String?, bookmarkId: String?) -> [String: Any] {
        guard let spaceId = nonEmpty(spaceId),
              let bookmarkId = nonEmpty(bookmarkId) else {
            return failure(.invalidArgument)
        }
        let snapshot = dependencies.snapshot()
        guard snapshot.spaces.contains(where: { $0.id == spaceId }) else {
            return failure(.spaceNotFound)
        }
        guard dependencies.savedItems(spaceId).bookmarks.contains(where: {
            $0.id == bookmarkId && $0.spaceId == spaceId
        }) else {
            return failure(.tabNotFound)
        }
        return response(for: dependencies.openBookmark(spaceId, bookmarkId))
    }

    func openTab(address: String?, spaceId: String?, systemWindowId: Int? = nil) -> [String: Any] {
        guard let address = nonEmpty(address) else {
            return failure(.invalidArgument)
        }
        let requestedSpaceId = nonEmpty(spaceId)
        let snapshot = dependencies.snapshot()
        if let requestedSpaceId,
           !snapshot.spaces.contains(where: { $0.id == requestedSpaceId }) {
            return failure(.spaceNotFound)
        }
        if let systemWindowId {
            guard let window = snapshot.systemWindows.first(where: {
                $0.systemWindowId == systemWindowId
            }) else {
                return failure(.windowNotFound)
            }
            // A window showing an Incognito Space has no normal Space to fall
            // back to, so the caller has to name one.
            guard requestedSpaceId != nil || window.activeSpaceId != nil else {
                return failure(.invalidArgument)
            }
        }
        return response(for: dependencies.openTab(address, requestedSpaceId, systemWindowId))
    }

    func newWindow(
        spaceId: String? = nil,
        address: String? = nil,
        completion: @escaping @MainActor ([String: Any]) -> Void
    ) {
        let requestedSpaceId = nonEmpty(spaceId)
        if let requestedSpaceId,
           !dependencies.snapshot().spaces.contains(where: { $0.id == requestedSpaceId }) {
            completion(failure(.spaceNotFound))
            return
        }
        var didComplete = false
        let result = dependencies.createWindow(requestedSpaceId, nonEmpty(address)) { [weak self] creation in
            guard let self, !didComplete else { return }
            didComplete = true
            switch creation {
            case .ready(let systemWindowId):
                completion(self.success([
                    "outcome": PhiScriptingOperationResult.completed.rawValue,
                    "systemWindowId": systemWindowId,
                ]))
            case .pending:
                completion(self.success([
                    "outcome": PhiScriptingOperationResult.accepted.rawValue,
                    "systemWindowId": NSNull(),
                ]))
            case .failed:
                completion(self.failure(.operationFailed))
            }
        }
        if result == .failed, !didComplete {
            didComplete = true
            completion(failure(.operationFailed))
        }
    }

    func newIncognitoWindow() -> [String: Any] {
        response(for: dependencies.createIncognitoWindow())
    }

    func newKioskWindow(url: String?) -> [String: Any] {
        let targetURL = normalizedKioskURL(url)
        return response(for: dependencies.createKioskWindow(targetURL))
    }

    func newIncognitoSpace() -> [String: Any] {
        response(for: dependencies.createIncognitoSpace())
    }

    func getVersion() -> [String: Any] {
        let version = dependencies.applicationVersion()
        return success([
            "apiVersion": Self.apiVersion,
            "version": version.version,
            "build": version.build,
        ])
    }

    func getChromiumDataDirectory() -> [String: Any] {
        success([
            "chromiumDataDirectory": dependencies.chromiumDataDirectory(),
        ])
    }

    func invalidArgumentResponse() -> [String: Any] {
        failure(.invalidArgument)
    }

    private func performTabAction(
        windowId: String?,
        tabId: String?,
        action: (String, String) -> PhiScriptingOperationResult
    ) -> [String: Any] {
        performTabAction(windowId: windowId, tabId: tabId) { windowId, tabId, _ in
            response(for: action(windowId, tabId))
        }
    }

    private func performTabAction(
        windowId: String?,
        tabId: String?,
        action: (String, String, PhiScriptingTabSnapshot) -> [String: Any]
    ) -> [String: Any] {
        guard let windowId = nonEmpty(windowId),
              let tabId = nonEmpty(tabId) else {
            return failure(.invalidArgument)
        }
        let snapshot = dependencies.snapshot()
        guard let window = snapshot.windows.first(where: { $0.id == windowId }),
              let tab = window.tabs.first(where: { $0.id == tabId }) else {
            return failure(.tabNotFound)
        }
        return action(windowId, tabId, tab)
    }

    private func response(for result: PhiScriptingOperationResult) -> [String: Any] {
        switch result {
        case .completed, .accepted:
            return success(["outcome": result.rawValue])
        case .failed:
            return failure(.operationFailed)
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private func normalizedKioskURL(_ value: String?) -> String {
        guard let value = nonEmpty(value) else {
            return "about:blank"
        }
        guard let scheme = URLComponents(string: value)?.scheme else {
            return URLProcessor.processUserInput(value)
        }
        guard scheme.caseInsensitiveCompare("phi") == .orderedSame else {
            return value
        }
        return "chrome:" + String(value.dropFirst(scheme.count + 1))
    }

    private func success(_ payload: [String: Any] = [:]) -> [String: Any] {
        var response = payload
        response["schemaVersion"] = Self.schemaVersion
        response["ok"] = true
        return response
    }

    private func failure(_ error: PhiScriptingError) -> [String: Any] {
        var details: [String: Any] = [
            "code": error.code,
            "message": error.message,
        ]
        details["reason"] = error.reason
        return [
            "schemaVersion": Self.schemaVersion,
            "ok": false,
            "error": details,
        ]
    }
}

extension PhiScriptingDependencies {
    static var live: PhiScriptingDependencies {
        PhiScriptingDependencies(
            snapshot: makeLiveSnapshot,
            savedItems: makeLiveSavedItemsSnapshot,
            activateSpace: activateLiveSpace,
            activateWindow: activateLiveWindow,
            activateTab: activateLiveTab,
            closeTab: closeLiveTab,
            reloadTab: reloadLiveTab,
            forceReloadTab: forceReloadLiveTab,
            addSplitView: addLiveSplitView,
            openPinnedTab: openLivePinnedTab,
            openBookmark: openLiveBookmark,
            openTab: openLiveTab,
            createWindow: createLiveWindow,
            createIncognitoWindow: createLiveIncognitoWindow,
            createKioskWindow: createLiveKioskWindow,
            createIncognitoSpace: createLiveIncognitoSpace,
            applicationVersion: {
                let info = Bundle.main.infoDictionary
                return (
                    info?["CFBundleShortVersionString"] as? String ?? "unknown",
                    info?["CFBundleVersion"] as? String ?? "unknown"
                )
            },
            chromiumDataDirectory: FileSystemUtils.applicationSupportDirctory
        )
    }

    private static func makeLiveSnapshot() -> PhiScriptingSnapshot {
        let spaceManager = SpaceManager.shared
        let windowManager = BrowserWindowControllersManager.shared
        let userSpaces = spaceManager.userSpaces
        let userSpaceIds = Set(userSpaces.map(\.spaceId))
        let controllers = eligibleControllers(
            from: windowManager.getAllWindows(),
            userSpaceIds: userSpaceIds
        )
        let openSpaceIds = Set(controllers.map(\.spaceId))
        let activeController = windowManager.activeWindowController.flatMap { controller in
            controllers.contains(where: { $0 === controller }) ? controller : nil
        }
        let activeSpaceId = activeController?.spaceId

        let spaces = userSpaces.map { space in
            PhiScriptingSpaceSnapshot(
                id: space.spaceId,
                title: space.name,
                profileId: space.profileId,
                profileName: ProfileManager.shared.profile(for: space.profileId)?.displayName ?? space.profileId,
                colorHex: space.colorHex,
                iconData: PhiScriptingService.spaceIconData(for: space.iconName),
                isActive: space.spaceId == activeSpaceId,
                isOpen: openSpaceIds.contains(space.spaceId)
            )
        }

        let windows = controllers
            .sorted { $0.windowId < $1.windowId }
            .map { controller in
                let state = controller.browserState
                let systemWindowId = controller.slot.flatMap(liveSystemWindowId(of:))
                let tabs = state.tabs.map { tab in
                    PhiScriptingTabSnapshot(
                        id: String(tab.guid),
                        windowId: String(controller.windowId),
                        spaceId: controller.spaceId,
                        title: tab.title,
                        url: tab.url,
                        isActive: state.focusingTab?.guid == tab.guid,
                        isPinned: tab.isPinned,
                        systemWindowId: systemWindowId,
                        split: liveSplit(of: tab, in: state),
                        group: liveGroup(of: tab, in: state)
                    )
                }
                return PhiScriptingWindowSnapshot(
                    id: String(controller.windowId),
                    spaceId: controller.spaceId,
                    tabs: tabs,
                    systemWindowId: systemWindowId
                )
            }

        let activeWindowId = activeController.map { String($0.windowId) }
        return PhiScriptingSnapshot(
            spaces: spaces,
            windows: windows,
            systemWindows: makeLiveSystemWindowSnapshots(
                slots: spaceManager.slots,
                controllers: controllers,
                userSpaceIds: userSpaceIds,
                activeSlot: windowManager.activeWindowController?.slot
            ),
            activeWindowId: activeWindowId
        )
    }

    private static func makeLiveSystemWindowSnapshots(
        slots: [SpaceWindowSlot],
        controllers: [BrowserWindowController],
        userSpaceIds: Set<String>,
        activeSlot: SpaceWindowSlot?
    ) -> [PhiScriptingSystemWindowSnapshot] {
        let primaryScreenMaxY = PhiScriptingObjectRules.primaryScreenMaxY

        return liveOrderedWindowSlots(slots).map { entry in
            let slot = entry.slot
            let window = entry.window
            let slotControllers = controllers
                .filter { $0.slot === slot }
                .sorted { $0.windowId < $1.windowId }
            let activeSpaceId = slot.activeSpaceId.flatMap {
                userSpaceIds.contains($0) ? $0 : nil
            }
            return PhiScriptingSystemWindowSnapshot(
                systemWindowId: entry.systemWindowId,
                title: PhiScriptingObjectRules.windowName(
                    title: window.title,
                    activeSpaceId: slot.activeSpaceId,
                    presentedSpaceId: slot.visibleController?.spaceId,
                    userSpaceIds: userSpaceIds
                ),
                bounds: PhiScriptingObjectRules.topLeftOriginRect(
                    window.frame,
                    primaryScreenMaxY: primaryScreenMaxY
                ),
                isActive: slot === activeSlot,
                isFullScreen: window.styleMask.contains(.fullScreen),
                isMiniaturized: window.isMiniaturized,
                activeSpaceId: activeSpaceId,
                spaceIds: slotControllers.map(\.spaceId),
                sessionWindowIds: slotControllers.map { String($0.windowId) }
            )
        }
    }

    private static func liveSplit(of tab: Tab, in state: BrowserState) -> PhiScriptingTabSplitSnapshot? {
        guard let split = state.splitGroup(forTabId: tab.guid),
              let paneIndex = split.slot(of: tab.guid) else {
            return nil
        }
        return PhiScriptingTabSplitSnapshot(
            id: split.id,
            title: split.title,
            paneIndex: paneIndex,
            paneCount: split.paneCount
        )
    }

    private static func liveGroup(of tab: Tab, in state: BrowserState) -> PhiScriptingTabGroupSnapshot? {
        guard let token = tab.groupToken, let group = state.groups[token] else {
            return nil
        }
        return PhiScriptingTabGroupSnapshot(
            id: token,
            title: group.hasUserSetTitle ? group.title : nil
        )
    }

    /// Slots whose shell window has a window server number, front to back.
    static func liveOrderedWindowSlots(
        _ slots: [SpaceWindowSlot] = SpaceManager.shared.slots
    ) -> [(slot: SpaceWindowSlot, window: NSWindow, systemWindowId: Int)] {
        let entries = slots.compactMap { slot -> (slot: SpaceWindowSlot, window: NSWindow, systemWindowId: Int)? in
            guard let window = slot.shell?.window,
                  let systemWindowId = liveSystemWindowId(of: slot) else {
                return nil
            }
            return (slot, window, systemWindowId)
        }
        return PhiScriptingObjectRules.frontToBack(
            entries,
            windowNumber: { $0.systemWindowId },
            orderedWindowNumbers: NSApp.orderedWindows.map(\.windowNumber)
        )
    }

    private static func liveSystemWindowId(of slot: SpaceWindowSlot) -> Int? {
        guard let windowNumber = slot.shell?.window.windowNumber,
              windowNumber > 0 else {
            return nil
        }
        return windowNumber
    }

    private static func liveSlot(forSystemWindowId systemWindowId: Int) -> SpaceWindowSlot? {
        SpaceManager.shared.slots.first { liveSystemWindowId(of: $0) == systemWindowId }
    }

    private static func makeLiveSavedItemsSnapshot(
        targetSpaceId: String?
    ) -> PhiScriptingSavedItemsSnapshot {
        guard let store = AccountController.shared.localDataAccount?.localStorage
        else {
            return PhiScriptingSavedItemsSnapshot(
                pinnedTabs: [],
                bookmarks: []
            )
        }

        let allSpaces = SpaceManager.shared.userSpaces
        let selectedSpaces: [Space]
        if let targetSpaceId {
            selectedSpaces = allSpaces.filter { $0.spaceId == targetSpaceId }
        } else {
            selectedSpaces = allSpaces
        }
        return PhiScriptingSavedItemsSnapshot(
            pinnedTabs: makeLivePinnedTabSnapshots(
                store: store,
                selectedSpaces: selectedSpaces,
                allSpaces: allSpaces
            ),
            bookmarks: makeLiveBookmarkSnapshots(
                store: store,
                spaces: selectedSpaces
            )
        )
    }

    private static func makeLivePinnedTabSnapshots(
        store: LocalStore,
        selectedSpaces: [Space],
        allSpaces: [Space]
    ) -> [PhiScriptingPinnedTabSnapshot] {
        guard !selectedSpaces.isEmpty else { return [] }

        let pins = store.pinStore
        let scope = pins.displayedScope
        func rows(_ space: Space) -> [PinRecord] {
            pins.pins(at: PinPlace(profileId: space.profileId, spaceId: space.spaceId)).rows
        }
        switch scope {
        case .space:
            return selectedSpaces.flatMap { space in
                makePinnedTabSnapshots(
                    from: rows(space),
                    scope: scope,
                    ownerSpaceId: space.spaceId,
                    spaceIds: [space.spaceId]
                )
            }
        case .profile:
            var seenProfileIds = Set<String>()
            var snapshots: [PhiScriptingPinnedTabSnapshot] = []
            for space in selectedSpaces
                where seenProfileIds.insert(space.profileId).inserted {
                let profileSpaceIds = allSpaces
                    .filter { $0.profileId == space.profileId }
                    .map(\.spaceId)
                snapshots.append(
                    contentsOf: makePinnedTabSnapshots(
                        from: rows(space),
                        scope: scope,
                        ownerSpaceId: nil,
                        spaceIds: profileSpaceIds
                    )
                )
            }
            return snapshots
        case .app:
            guard let representative = selectedSpaces.first else { return [] }
            return makePinnedTabSnapshots(
                from: rows(representative),
                scope: scope,
                ownerSpaceId: nil,
                spaceIds: allSpaces.map(\.spaceId)
            )
        }
    }

    private static func makePinnedTabSnapshots(
        from rows: [PinRecord],
        scope: PinnedTabScope,
        ownerSpaceId: String?,
        spaceIds: [String]
    ) -> [PhiScriptingPinnedTabSnapshot] {
        let groupingRows = rows.map {
            PhiScriptingPinnedSplitGrouping.Row(
                guid: $0.id,
                partnerGuid: $0.splitPartnerId,
                paneGuids: $0.splitPaneIds
            )
        }
        return PhiScriptingPinnedSplitGrouping.items(groupingRows).map { indices in
            let row = rows[indices[0]]
            let panes = indices.dropFirst().map { index in
                PhiScriptingSavedPaneSnapshot(
                    id: rows[index].id,
                    title: rows[index].title,
                    url: rows[index].url
                )
            }
            return PhiScriptingPinnedTabSnapshot(
                id: row.id,
                scope: scope,
                ownerSpaceId: ownerSpaceId,
                spaceIds: spaceIds,
                title: row.title,
                url: row.url,
                secondary: panes.first,
                extraPanes: Array(panes.dropFirst())
            )
        }
    }

    private static func makeLiveBookmarkSnapshots(
        store: LocalStore,
        spaces: [Space]
    ) -> [PhiScriptingBookmarkSnapshot] {
        // The bookmarks of the Spaces through the bookmark facade, most
        // recently opened first; a bookmark never opened comes last.
        var trees: [BookmarkOwner: BookmarkTree] = [:]
        let bookmarks = spaces.flatMap { space -> [BookmarkRecord] in
            let tree = store.bookmarkStore.tree(of: BookmarkOwner(profileId: space.profileId, spaceId: space.spaceId))
            trees[tree.owner] = tree
            return tree.rows.filter { !$0.isFolder }
        }
        let ordered = bookmarks.enumerated().sorted { lhs, rhs in
            switch (lhs.element.lastSeen, rhs.element.lastSeen) {
            case let (left?, right?) where left != right: return left > right
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
        return ordered.map { bookmark in
            let secondary = bookmark.secondaryUrl.map {
                PhiScriptingSavedPaneSnapshot(
                    id: "\(bookmark.id):secondary",
                    title: bookmark.secondaryTitle.flatMap { $0.isEmpty ? nil : $0 } ?? $0,
                    url: $0
                )
            }
            let extraPanes = secondary == nil ? [] : bookmark.extraPanes
                .enumerated()
                .map { offset, pane in
                    PhiScriptingSavedPaneSnapshot(
                        id: "\(bookmark.id):pane\(offset + 2)",
                        title: pane.title.flatMap { $0.isEmpty ? nil : $0 } ?? pane.url,
                        url: pane.url
                    )
                }
            return PhiScriptingBookmarkSnapshot(
                id: bookmark.id,
                spaceId: bookmark.owner.spaceId,
                title: bookmark.title,
                url: bookmark.url,
                secondary: secondary,
                extraPanes: extraPanes,
                folderPath: bookmarkFolderPath(of: bookmark, in: trees[bookmark.owner] ?? .empty(bookmark.owner))
            )
        }
    }

    /// The titles of the folders that hold the bookmark, outermost first. The
    /// Space's bookmark root is not a row of the facade's tree, so it is left
    /// out, as on the dev line.
    private static func bookmarkFolderPath(of bookmark: BookmarkRecord, in tree: BookmarkTree) -> [String] {
        var path: [String] = []
        var folderId = bookmark.parentId
        while let id = folderId, let folder = tree.record(id) {
            path.append(folder.title)
            folderId = folder.parentId
        }
        return path.reversed()
    }

    private static func eligibleControllers(
        from controllers: [BrowserWindowController],
        userSpaceIds: Set<String>
    ) -> [BrowserWindowController] {
        controllers.filter {
            $0.browserType == .normal && userSpaceIds.contains($0.spaceId)
        }
    }

    private static func activateLiveSpace(_ spaceId: String) -> PhiScriptingOperationResult {
        let manager = SpaceManager.shared
        guard manager.keySlot != nil || !manager.slots.isEmpty else {
            return .failed
        }
        manager.activateInFocusedWindow(spaceId: spaceId)
        return .accepted
    }

    private static func activateLiveWindow(_ systemWindowId: Int) -> PhiScriptingOperationResult {
        guard let window = liveSlot(forSystemWindowId: systemWindowId)?.shell?.window else {
            return .failed
        }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        return .completed
    }

    private static func activateLiveTab(
        windowId: String,
        tabId: String
    ) -> PhiScriptingOperationResult {
        guard let target = liveTab(windowId: windowId, tabId: tabId),
              let slot = target.controller.slot,
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return .failed
        }

        let focus: () -> Bool = { [weak controller = target.controller] in
            guard let controller,
                  controller.browserState.tabs.contains(where: { String($0.guid) == tabId }),
                  let numericTabId = Int64(tabId) else {
                return false
            }
            controller.window?.makeKeyAndOrderFront(nil)
            return bridge.activateSearchTab(
                withTabId: numericTabId,
                windowId: Int64(controller.windowId)
            )
        }

        if slot.activeSpaceId == target.controller.spaceId {
            return focus() ? .completed : .failed
        }
        slot.activate(spaceId: target.controller.spaceId, onSwapSettled: {
            _ = focus()
        })
        return .accepted
    }

    private static func closeLiveTab(
        windowId: String,
        tabId: String
    ) -> PhiScriptingOperationResult {
        guard let target = liveTab(windowId: windowId, tabId: tabId) else {
            return .failed
        }
        target.tab.close()
        return .completed
    }

    private static func reloadLiveTab(
        windowId: String,
        tabId: String
    ) -> PhiScriptingOperationResult {
        guard let target = liveTab(windowId: windowId, tabId: tabId) else {
            return .failed
        }
        target.tab.reload()
        return .completed
    }

    private static func forceReloadLiveTab(
        windowId: String,
        tabId: String
    ) -> PhiScriptingOperationResult {
        guard let target = liveTab(windowId: windowId, tabId: tabId) else {
            return .failed
        }
        target.tab.reloadBypassingCache()
        return .completed
    }

    private static func addLiveSplitView(
        windowId: String,
        tabId: String
    ) -> PhiScriptingOperationResult {
        guard let target = liveTab(windowId: windowId, tabId: tabId) else {
            return .failed
        }
        let state = target.controller.browserState
        guard let split = state.splitGroup(forTabId: target.tab.guid) else {
            return state.openNewTabAsSplit(partnerTabId: target.tab.guid) ? .completed : .failed
        }
        guard let slot = split.slot(of: target.tab.guid),
              state.openNewTabIntoSplit(splitId: split.id, slot: slot + 1, navigateURL: nil) else {
            return .failed
        }
        return .completed
    }

    private static func openLivePinnedTab(
        spaceId: String,
        pinnedTabId: String
    ) -> PhiScriptingOperationResult {
        performLiveSavedItemAction(spaceId: spaceId) { state in
            guard let tab = state.pinnedTabs.first(where: {
                $0.guidInLocalDB == pinnedTabId
            }) else {
                return false
            }
            state.openOrFocusPinnedTab(tab)
            return true
        }
    }

    private static func openLiveBookmark(
        spaceId: String,
        bookmarkId: String
    ) -> PhiScriptingOperationResult {
        performLiveSavedItemAction(spaceId: spaceId) { state in
            guard let bookmark = state.bookmarkManager.bookmark(withGuid: bookmarkId) else {
                return false
            }
            state.openBookmark(bookmark)
            return true
        }
    }

    private static func performLiveSavedItemAction(
        spaceId: String,
        action: @escaping (BrowserState) -> Bool
    ) -> PhiScriptingOperationResult {
        let manager = SpaceManager.shared
        guard manager.userSpaces.contains(where: { $0.spaceId == spaceId }) else {
            return .failed
        }

        let routedSlot = PhiScriptingSlotRouting.preferredSlot(
            focusedSlot: manager.keySlot,
            slots: manager.slots,
            containsTargetSpace: { $0.windowController(for: spaceId) != nil }
        )
        // Nil only when the app holds no slot at all, so every path below that
        // ends without a window has to reclaim what this mints — see
        // `SpaceManager.reclaimsMintedSlot` for what a stranded mint costs.
        let slot = routedSlot ?? manager.createSlot(initialSpaceId: spaceId)
        let didMintSlot = routedSlot == nil
        let retryWhenReady = {
            retryLiveSavedItemAction(
                in: slot,
                spaceId: spaceId,
                action: action,
                attemptsRemaining: 10
            )
        }

        if slot.activeSpaceId == spaceId,
           let controller = slot.windowController(for: spaceId) {
            controller.window?.makeKeyAndOrderFront(nil)
            if action(controller.browserState) {
                return .completed
            }
            retryWhenReady()
            return .accepted
        }
        guard slot.windowController(for: spaceId) != nil
                || ChromiumLauncher.sharedInstance().bridge != nil else {
            manager.reclaimMintedSlot(slot, mintedForThisAttempt: didMintSlot)
            return .failed
        }
        slot.activate(
            spaceId: spaceId,
            onActivationFailed: {
                manager.reclaimMintedSlot(slot, mintedForThisAttempt: didMintSlot)
            },
            onSwapSettled: retryWhenReady
        )
        return .accepted
    }

    private static func retryLiveSavedItemAction(
        in slot: SpaceWindowSlot,
        spaceId: String,
        action: @escaping (BrowserState) -> Bool,
        attemptsRemaining: Int
    ) {
        if let controller = slot.windowController(for: spaceId) {
            controller.window?.makeKeyAndOrderFront(nil)
            if action(controller.browserState) {
                return
            }
        }
        guard attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            retryLiveSavedItemAction(
                in: slot,
                spaceId: spaceId,
                action: action,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }

    private static func openLiveTab(
        _ address: String,
        spaceId: String?,
        systemWindowId: Int?
    ) -> PhiScriptingOperationResult {
        let manager = SpaceManager.shared

        if let systemWindowId {
            // A window that is already on screen needs no launch deferral or
            // slot minting.
            guard let slot = liveSlot(forSystemWindowId: systemWindowId),
                  ChromiumLauncher.sharedInstance().bridge != nil else {
                return .failed
            }
            return openLiveTab(
                address,
                spaceId: spaceId,
                in: slot,
                didMintSlot: false,
                requiresExactWindow: true
            )
        }

        if ChromiumLauncher.sharedInstance().bridge == nil
            || shouldDeferOpenTabUntilLaunchIsReady(manager) {
            retryOpenLiveTabAfterLaunch(
                address,
                spaceId: spaceId,
                attemptsRemaining: 40
            )
            return .accepted
        }

        let preferredSlot = PhiScriptingSlotRouting.preferredSlot(
            focusedSlot: manager.keySlot,
            slots: manager.slots,
            containsTargetSpace: { slot in
                guard let spaceId else { return false }
                return slot.windowController(for: spaceId) != nil
            }
        )
        let targetSpaceId = spaceId
            ?? preferredSlot?.activeSpaceId
            ?? [manager.activeSpaceId, manager.persistedActiveSpaceId]
                .compactMap { $0 }
                .first(where: { candidate in
                    manager.userSpaces.contains(where: { $0.spaceId == candidate })
                })
            ?? manager.userSpaces.first?.spaceId
        guard let targetSpaceId,
              manager.userSpaces.contains(where: { $0.spaceId == targetSpaceId }) else {
            return .failed
        }
        // Same pairing as `performLiveSavedItemAction` above. The bounded retry
        // below cannot stand in for it — that only polls for a window a refused
        // activation will never produce.
        let slot = preferredSlot ?? manager.createSlot(initialSpaceId: targetSpaceId)
        return openLiveTab(
            address,
            spaceId: targetSpaceId,
            in: slot,
            didMintSlot: preferredSlot == nil,
            requiresExactWindow: false
        )
    }

    /// `requiresExactWindow` keeps the tab in the addressed window even for
    /// URLs Chromium would otherwise send to the profile's last active window.
    private static func openLiveTab(
        _ address: String,
        spaceId: String?,
        in slot: SpaceWindowSlot,
        didMintSlot: Bool,
        requiresExactWindow: Bool
    ) -> PhiScriptingOperationResult {
        let manager = SpaceManager.shared
        guard let targetSpaceId = spaceId ?? slot.activeSpaceId,
              manager.userSpaces.contains(where: { $0.spaceId == targetSpaceId }) else {
            manager.reclaimMintedSlot(slot, mintedForThisAttempt: didMintSlot)
            return .failed
        }
        let processedAddress = URLProcessor.processUserInput(address)

        var didOpen = false
        var didCreateTab = true
        let openWhenReady: () -> Bool = { [weak slot] in
            if didOpen {
                return true
            }
            guard let slot,
                  slot.activeSpaceId == targetSpaceId,
                  ChromiumLauncher.sharedInstance().bridge != nil,
                  let controller = slot.windowController(for: targetSpaceId) else {
                return false
            }

            didOpen = true
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
            if requiresExactWindow {
                didCreateTab = createLiveTabStrictly(processedAddress, windowId: controller.windowId)
            } else {
                controller.browserState.createTab(
                    processedAddress,
                    focusAfterCreate: true
                )
            }
            return true
        }

        if openWhenReady() {
            return didCreateTab ? .completed : .failed
        }

        let hadRegisteredController = slot.windowController(for: targetSpaceId) != nil
        slot.activate(
            spaceId: targetSpaceId,
            onActivationFailed: {
                manager.reclaimMintedSlot(slot, mintedForThisAttempt: didMintSlot)
            }
        ) {
            _ = openWhenReady()
        }
        if !hadRegisteredController {
            // Window creation normally invokes the completion after synchronous
            // registration. Keep a bounded fallback for Chromium callbacks that
            // register on a later run-loop turn and cannot invoke that completion.
            retryOpenLiveTabWhenWindowIsReady(
                openWhenReady,
                attemptsRemaining: 40
            )
        }
        return .accepted
    }

    static func createLiveTabStrictly(_ address: String, windowId: Int) -> Bool {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return false }
        let windowId = Int64(windowId)
        let created: Bool
        if address.hasPrefix("https://") || address.hasPrefix("http://") {
            // Strict creation alone still lets URL rules redirect the first load.
            // An ordinary web tab can bypass them without falling back to another window.
            created = bridge.responds(to: #selector(PhiChromiumBridgeProtocol.createOrdinaryTab(
                withUrl:windowId:activateWindow:bypassSpaceRouting:
            ))) && bridge.createOrdinaryTab(
                withUrl: address, windowId: windowId, activateWindow: false, bypassSpaceRouting: true
            )
        } else {
            // Internal URLs can be rehomed by ordinary tab creation.
            created = bridge.createNewTabStrictly(withUrl: address, windowId: windowId, focusAfterCreate: true)
        }
        if !created {
            AppLogWarn("[PhiScripting] could not open a tab in the addressed window \(windowId)")
        }
        return created
    }

    private static func shouldDeferOpenTabUntilLaunchIsReady(
        _ manager: SpaceManager
    ) -> Bool {
        manager.userSpaces.isEmpty
            || (
                manager.slots.isEmpty
                    && !manager.hasEverHostedSlotWindow
                    && !manager.hasLoadedURLRules
            )
    }

    private static func retryOpenLiveTabAfterLaunch(
        _ address: String,
        spaceId: String?,
        attemptsRemaining: Int
    ) {
        guard attemptsRemaining > 0 else {
            AppLogWarn("[PhiScripting] open tab timed out waiting for launch readiness")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let manager = SpaceManager.shared
            guard !shouldDeferOpenTabUntilLaunchIsReady(manager),
                  ChromiumLauncher.sharedInstance().bridge != nil else {
                retryOpenLiveTabAfterLaunch(
                    address,
                    spaceId: spaceId,
                    attemptsRemaining: attemptsRemaining - 1
                )
                return
            }

            if openLiveTab(address, spaceId: spaceId, systemWindowId: nil) == .failed {
                AppLogWarn("[PhiScripting] deferred open tab could not be routed")
            }
        }
    }

    private static func retryOpenLiveTabWhenWindowIsReady(
        _ openWhenReady: @escaping () -> Bool,
        attemptsRemaining: Int
    ) {
        guard attemptsRemaining > 0 else {
            AppLogWarn("[PhiScripting] open tab timed out waiting for a browser window")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard !openWhenReady() else { return }
            retryOpenLiveTabWhenWindowIsReady(
                openWhenReady,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }

    static func createLiveWindow(
        spaceId: String?,
        address: String?,
        completion: @escaping @MainActor (PhiScriptingWindowCreation) -> Void
    ) -> PhiScriptingOperationResult {
        guard ChromiumLauncher.sharedInstance().bridge != nil else {
            return .failed
        }
        let manager = SpaceManager.shared
        let userSpaces = manager.userSpaces
        guard let targetSpaceId = spaceId
                ?? [manager.activeSpaceId, manager.persistedActiveSpaceId]
                    .compactMap({ $0 })
                    .first(where: { candidate in
                        userSpaces.contains(where: { $0.spaceId == candidate })
                    })
                ?? userSpaces.first?.spaceId,
              userSpaces.contains(where: { $0.spaceId == targetSpaceId }) else {
            return .failed
        }
        let processedAddress = address.map(URLProcessor.processUserInput)
        let slot = manager.createSlot(initialSpaceId: targetSpaceId)

        var didFinish = false
        let finishWhenReady: () -> Bool = { [weak slot] in
            if didFinish {
                return true
            }
            guard let slot,
                  let controller = slot.windowController(for: targetSpaceId),
                  let systemWindowId = liveSystemWindowId(of: slot) else {
                return false
            }
            didFinish = true
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
            if let processedAddress, !createLiveTabStrictly(processedAddress, windowId: controller.windowId) {
                completion(.failed)
                return true
            }
            completion(.ready(systemWindowId: systemWindowId))
            return true
        }

        slot.activate(
            spaceId: targetSpaceId,
            onActivationFailed: {
                guard manager.reclaimMintedSlot(slot, mintedForThisAttempt: true),
                      !didFinish else { return }
                didFinish = true
                completion(.failed)
            },
            onSwapSettled: { _ = finishWhenReady() }
        )
        if !finishWhenReady() {
            // Stay under the 5 s AppleScript timeout the Raycast extension uses.
            waitForCreatedLiveWindow(
                finishWhenReady,
                attemptsRemaining: 30
            ) {
                guard !didFinish else { return }
                didFinish = true
                completion(.pending)
            }
        }
        return .accepted
    }

    private static func waitForCreatedLiveWindow(
        _ finishWhenReady: @escaping () -> Bool,
        attemptsRemaining: Int,
        onTimeout: @escaping () -> Void
    ) {
        guard attemptsRemaining > 0 else {
            AppLogWarn("[PhiScripting] create window timed out waiting for the window")
            onTimeout()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard !finishWhenReady() else { return }
            waitForCreatedLiveWindow(
                finishWhenReady,
                attemptsRemaining: attemptsRemaining - 1,
                onTimeout: onTimeout
            )
        }
    }

    private static func createLiveIncognitoWindow() -> PhiScriptingOperationResult {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return .failed
        }
        return bridge.createBrowser(
            withWindowType: .incognito,
            profileId: nil,
            hidden: false
        ) != nil ? .completed : .failed
    }

    private static func createLiveKioskWindow(
        _ url: String
    ) -> PhiScriptingOperationResult {
        guard let appController = AppController.shared else {
            return .failed
        }
        return appController.openNewKioskWindow(
            url: url,
            bringToFront: true
        ) ? .completed : .failed
    }

    private static func createLiveIncognitoSpace() -> PhiScriptingOperationResult {
        let spaceManager = SpaceManager.shared
        guard !PhiScriptingService.shouldBlockIncognitoSpaceCreation(
                  isSessionRestoreInFlight: spaceManager.isSessionRestoreInFlight,
                  isLazyReopenArmed: spaceManager.lastReopenArmedLazyRestore
              ),
              PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              ApplicationState.shared.canUseBrowser,
              !BrowserWindowControllersManager.shared.isGuestTransitionInteractionBlocked,
              ChromiumLauncher.sharedInstance().bridge != nil,
              let appController = AppController.shared else {
            return .failed
        }
        appController.openNewIncognitoSpace()
        return .accepted
    }

    private static func liveTab(
        windowId: String,
        tabId: String
    ) -> (controller: BrowserWindowController, tab: Tab)? {
        guard let numericWindowId = Int(windowId),
              let numericTabId = Int(tabId),
              let controller = BrowserWindowControllersManager.shared.controller(for: numericWindowId),
              controller.browserType == .normal,
              SpaceManager.shared.userSpaces.contains(where: { $0.spaceId == controller.spaceId }),
              let tab = controller.browserState.tabs.first(where: { $0.guid == numericTabId }) else {
            return nil
        }
        return (controller, tab)
    }
}

enum PhiScriptingJSON {
    static func string(from object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{\"error\":{\"code\":\"serialization_failed\",\"message\":\"Phi could not serialize the scripting response.\"},\"ok\":false,\"schemaVersion\":1}"
        }
        return string
    }
}
