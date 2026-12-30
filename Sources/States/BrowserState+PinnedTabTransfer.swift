// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

enum CrossWindowPinnedDropError: LocalizedError {
    case incompatibleWindows
    case tabNotFound(Int)
    case missingWebContents(Int)
    case invalidURL(Int)

    var errorDescription: String? {
        switch self {
        case .incompatibleWindows:
            return "The source and target windows cannot exchange tabs."
        case .tabNotFound(let tabId):
            return "Tab \(tabId) is no longer available in the source window."
        case .missingWebContents(let tabId):
            return "Tab \(tabId) no longer has web contents to move."
        case .invalidURL(let tabId):
            return "Tab \(tabId) does not have a URL that can be pinned."
        }
    }
}

extension BrowserState {
    /// Commits the persisted pinned unit to the target owner before retargeting
    /// any live Chromium tabs. A closed pinned tab completes as a storage-only
    /// move; a live split uses either pane's wrapper to move both panes.
    @MainActor
    func commitCrossWindowPinnedDrop(
        pinnedGuid: String,
        to targetState: BrowserState,
        destinationIndex: Int,
        destinationIndexIncludesSourceUnit: Bool = false
    ) async throws {
        guard targetState.canAcceptCrossWindowDrag(from: self) else {
            throw CrossWindowPinnedDropError.incompatibleWindows
        }

        var liveTabsByPinnedGuid: [String: Tab] = [:]
        for tab in tabs {
            guard let localGuid = tab.guidInLocalDB else { continue }
            liveTabsByPinnedGuid[localGuid] = tab
        }
        var anticipatedTransferGuids = [pinnedGuid]
        var memberGuidsHint: [String]?
        if let sourcePinned = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }),
           let dbGuids = pinnedSplitDBGuids(forPinnedTab: sourcePinned) {
            anticipatedTransferGuids = [pinnedGuid] + dbGuids
            memberGuidsHint = dbGuids
        }
        var seenAnticipatedGuids = Set<String>()
        let anticipatedLiveTabs = anticipatedTransferGuids.compactMap { guid -> Tab? in
            guard seenAnticipatedGuids.insert(guid).inserted else { return nil }
            return liveTabsByPinnedGuid[guid]
        }
        if !anticipatedLiveTabs.isEmpty,
           anticipatedLiveTabs.allSatisfy({ $0.webContentWrapper == nil }) {
            throw CrossWindowPinnedDropError.missingWebContents(
                anticipatedLiveTabs.first?.guid ?? -1
            )
        }
        // The new IDs of a move between owners are known only from the answer,
        // so the live tabs are rebound after it, in the one rebind place.
        let answer = await targetState.pinStore.perform(.transfer(
            id: pinnedGuid, from: pinPlace, to: targetState.pinPlace, index: destinationIndex,
            members: memberGuidsHint, indexIncludesSource: destinationIndexIncludesSourceUnit))
        if case .refused(let refusal) = answer.outcome { throw refusal }
        rebindPinIdentifiers(answer.remap.single)

        let draggedLiveHandle = liveTabsByPinnedGuid[pinnedGuid].flatMap { tab in
            tab.webContentWrapper == nil ? nil : tab
        }
        let moveHandle = draggedLiveHandle
            ?? answer.affected.compactMap { guid -> Tab? in
                guard let tab = liveTabsByPinnedGuid[guid],
                      tab.webContentWrapper != nil else { return nil }
                return tab
            }.first
        guard let moveHandle else { return }
        guard let wrapper = moveHandle.webContentWrapper else {
            throw CrossWindowPinnedDropError.missingWebContents(moveHandle.guid)
        }
        wrapper.moveSplit(
            toWindow: targetState.windowId.int64Value,
            at: max(0, targetState.tabs.count)
        )
    }

    /// Pins a normal source tab directly into the target owner. When the tab is
    /// one pane of a live split, every pane is persisted and retargeted
    /// as one unit before Chromium moves the split to the destination window.
    @MainActor
    func commitCrossWindowNormalTabDropToPinned(
        tabId: Int,
        to targetState: BrowserState,
        destinationIndex: Int
    ) async throws {
        guard targetState.canAcceptCrossWindowDrag(from: self) else {
            throw CrossWindowPinnedDropError.incompatibleWindows
        }
        guard let sourceTab = tabs.first(where: { $0.guid == tabId }) else {
            throw CrossWindowPinnedDropError.tabNotFound(tabId)
        }
        guard let moveWrapper = sourceTab.webContentWrapper else {
            throw CrossWindowPinnedDropError.missingWebContents(tabId)
        }

        let splitGroup = splitGroup(forTabId: tabId).flatMap { $0.isPinned ? nil : $0 }
        let transferTabs: [Tab]
        if let splitGroup {
            transferTabs = try splitGroup.tabIds.map { paneId in
                guard let pane = tabs.first(where: { $0.guid == paneId }) else {
                    throw CrossWindowPinnedDropError.tabNotFound(tabId)
                }
                return pane
            }
        } else {
            transferTabs = [sourceTab]
        }

        let panes = try transferTabs.map { tab -> PinContent in
            guard let url = tab.url, !url.isEmpty else {
                throw CrossWindowPinnedDropError.invalidURL(tab.guid)
            }
            return PinContent(url: url, title: tab.title)
        }
        // The IDs come with the submission; they are bound once the unit is
        // durable, so a refused drop leaves the tabs as they are.
        let answer = await targetState.pinStore.perform(.create(
            PinUnitContent(panes, layout: splitGroup?.layout.rawValue),
            at: targetState.pinPlace, position: .index(destinationIndex)))
        if case .refused(let refusal) = answer.outcome { throw refusal }
        guard answer.ids.count == transferTabs.count else {
            throw CrossWindowPinnedDropError.tabNotFound(tabId)
        }
        // The dev line carries each tab's custom icon inside its legacy
        // creation write; the core's creation writes none, so the icons follow
        // the durable unit (`carryPinIcons`).
        for (id, icon) in zip(answer.ids, transferTabs.map(\.customIcon)) {
            if let icon {
                targetState.pinStore.submit(.setIcon(id: id, at: targetState.pinPlace, icon: icon))
            }
        }

        applyCrossWindowPinnedIdentifiers(
            Dictionary(uniqueKeysWithValues: zip(transferTabs.map(\.guid), answer.ids)),
            splitId: splitGroup?.id
        )
        moveWrapper.moveSplit(
            toWindow: targetState.windowId.int64Value,
            at: max(0, targetState.tabs.count)
        )
    }
}
