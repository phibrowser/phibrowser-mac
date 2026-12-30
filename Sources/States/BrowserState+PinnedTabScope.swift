// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

extension BrowserState {
    /// The Pin facade of this window's store.
    var pinStore: PinStore { localStore.pinStore }

    /// Where this window stands for its Pins.
    var pinPlace: PinPlace { PinPlace(profileId: profileId, spaceId: spaceId) }

    /// Gives the Pins that `ticket` creates the custom icons of the tabs they
    /// came from, by position (`nil` keeps the favicon). The dev line carries
    /// the icon inside its legacy creation write (`3ecf19f3`, `d9d43aef`); the
    /// core's creation and conversion commands write no icon, which is
    /// device-local data that `setPinIcon` sets (core ABI 1.37). So the icon
    /// follows once the creation is in the lists, as a second write of the
    /// Pin facade, `.setIcon`, which refuses a Pin the place does not show.
    func carryPinIcons(_ icons: [String?], to ticket: PinWriteTicket, at place: PinPlace? = nil) {
        let writes = zip(ticket.ids, icons).compactMap { id, icon in icon.map { (id, $0) } }
        guard !writes.isEmpty else { return }
        let place = place ?? pinPlace
        let store = pinStore
        Task { @MainActor in
            guard await ticket.answer().isTaken else { return }
            for (id, icon) in writes {
                store.submit(.setIcon(id: id, at: place, icon: icon))
            }
        }
    }

    /// Matches a fetched pinned collection against the runtime collection by
    /// row ID, so a record whose row is unchanged keeps its `Tab` and its live
    /// web contents. Rows that a write replaced (a scope application, a
    /// transfer between owners) were rebound to their new IDs first, from the
    /// write's answer (`rebindPinIdentifiers`).
    func pinnedTabScopeSyncMatches(
        localTabs: [Tab],
        existingTabs: [Tab]
    ) -> [Int: Tab] {
        var matches: [Int: Tab] = [:]
        var unmatchedExisting = Set(existingTabs.indices)
        for (localIndex, local) in localTabs.enumerated() {
            guard let localGuid = local.guidInLocalDB,
                  let existingIndex = existingTabs.indices.first(where: {
                      unmatchedExisting.contains($0) && existingTabs[$0].guidInLocalDB == localGuid
                  }) else { continue }
            matches[localIndex] = existingTabs[existingIndex]
            unmatchedExisting.remove(existingIndex)
        }
        return matches
    }

    /// Enforces the invariant every consumer of `pinnedTabs` already assumes:
    /// **one runtime `Tab` per physical row, and never the same object twice.**
    ///
    /// A scope migration is where this can break. `handlePinnedTabsChanged` keeps
    /// the pre-migration `Tab` objects alive so their live WebContents survives,
    /// re-pointing each at its new row in place; a stale or repeated entry there
    /// propagates straight into the sidebar, whose diffable data source treats a
    /// repeated identifier as a hard error rather than a glitch. Keeping the first
    /// occurrence matches the "first row wins" rule the store-side guid lookups use.
    ///
    /// R12: the warning carries counts only, no guid, title or url.
    func dedupedPinnedRuntimeTabs(_ candidates: [Tab]) -> [Tab] {
        var seenObjects = Set<ObjectIdentifier>()
        var seenGuids = Set<String>()
        var unique: [Tab] = []
        unique.reserveCapacity(candidates.count)
        var droppedObjects = 0
        var droppedGuids = 0
        for tab in candidates {
            guard seenObjects.insert(ObjectIdentifier(tab)).inserted else {
                droppedObjects += 1
                continue
            }
            if let guid = tab.guidInLocalDB, !guid.isEmpty {
                guard seenGuids.insert(guid).inserted else {
                    droppedGuids += 1
                    continue
                }
            }
            unique.append(tab)
        }
        if droppedObjects > 0 || droppedGuids > 0 {
            AppLogWarn("[BrowserState] pinned tabs: dropped \(droppedObjects) repeated runtime "
                       + "tab(s) and \(droppedGuids) row(s) already bound to another tab")
        }
        return unique
    }

    /// Writes a record's favicon snapshots to its row through the facade.
    func installPinImageWriter(on tab: Tab, id: String) {
        tab.setFaviconSnapshotUpdater { [weak self] data, sourceURLString in
            _ = self?.pinStore.submit(.setImage(id: id, image: data, expectedURL: sourceURLString,
                                                onlyIfMissing: false))
        }
    }

    /// The one place where Pin IDs that a write replaced reach the window: the
    /// pinned records, the live tabs and their Chromium custom values, and the
    /// AI chat that follows a tab's identifier. Fed by the answers of a
    /// transfer between owners and of a scope application (the delivery that
    /// carries its new rows), never by a guess. A live tab is rebound through
    /// `setBinding`, the one entry for a tab's binding.
    func rebindPinIdentifiers(_ newIdByOld: [String: String]) {
        for (oldId, newId) in newIdByOld where oldId != newId {
            migrateAIChatTab(fromIdentifier: oldId, toIdentifier: newId)
            for record in pinnedTabs where record.guidInLocalDB == oldId {
                record.guidInLocalDB = newId
                installPinImageWriter(on: record, id: newId)
            }
            for liveTab in tabs where liveTab.guidInLocalDB == oldId {
                setBinding(newId, for: liveTab)
            }
        }
    }
}

@MainActor
extension BrowserState {
    func replacementPageForPinnedTab(_ tab: Tab) -> SavedPageReplacement? {
        guard !isIncognito,
              pinnedTabs.contains(where: { $0 === tab }),
              tab.isOpenned,
              splitMembership(forCellTab: tab) == nil,
              let guid = tab.guidInLocalDB,
              let current = tab.webContentWrapper?.urlString, !current.isEmpty,
              let url = localStore.normalizedURL(from: current),
              url.absoluteString != pinnedTabEditingURL(for: guid, fallbackURL: tab.pinnedUrl) else { return nil }
        return .init(url: url, title: tab.webContentWrapper?.title, savedTitle: tab.storedTitle)
    }

    func replaceSavedURLForPinnedTab(_ tab: Tab, includingTitle: Bool = false) async {
        guard let page = replacementPageForPinnedTab(tab), let guid = tab.guidInLocalDB else { return }
        await ReplaceSavedPageUndoCommand.replace(.pinnedTab, guid: guid, page: page, includingTitle: includingTitle, in: self)
    }
}
