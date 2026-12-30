// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine

/// A card's store subscription. Persisted models are copied on delivery, never
/// retained by views across account changes or store teardown.
@MainActor
final class LibrarySpaceContents: ObservableObject {
    struct Item: Identifiable {
        let pin: Tab
        let secondaryPin: Tab?
        /// Panes after `secondaryPin` of a pinned split of three or four panes.
        var extraPins: [Tab] = []
        var id: String { pin.guidInLocalDB! }
        var title: String { pin.title }
        var secondaryID: String? { secondaryPin?.guidInLocalDB }
        /// Every pane's id in order; one entry for a solo pin.
        var memberIDs: [String] {
            ([pin, secondaryPin].compactMap { $0 } + extraPins).compactMap(\.guidInLocalDB)
        }
    }

    // Actions resolve IDs against this exact source collection.
    let scope: BookmarkManagementScope
    let storeIdentifier: UUID
    @Published private(set) var pins: [Item] = []
    let bookmarkManager: BookmarkManager
    private(set) weak var store: LocalStore?
    private var subscriptions = Set<AnyCancellable>()

    init(store: LocalStore, space: Space) {
        self.store = store
        scope = BookmarkManagementScope(accountId: store.account.userID,
                                        profileId: space.profileId, spaceId: space.spaceId)
        storeIdentifier = store.identifier
        bookmarkManager = BookmarkManager(store: store, scope: scope)
        store.pinStore.pinUpdates(at: PinPlace(profileId: space.profileId, spaceId: space.spaceId))
            .sink { [weak self] delivery in
                guard let self else { return }
                pins = Self.pinnedItems(delivery.list.rows)
                AppLogInfo("[LibrarySpaces] contents.pins space=\(scope.spaceId) sourceRows=\(delivery.list.rows.count) displayedRows=\(pins.count)")
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: LocalStore.willCloseNotification, object: store)
            .sink { [weak self] _ in
                self?.store = nil
                self?.subscriptions.removeAll()
                self?.pins = []
            }
            .store(in: &subscriptions)
    }

    func bookmarksDidArrive() async {
        for await arrived in bookmarkManager.$didApplyFirstStoreDelivery.values where arrived { return }
    }

    /// One item per unit of the Pin facade (`PinList.units(of:)`).
    static func pinnedItems(_ rows: [PinRecord]) -> [Item] {
        PinList.units(of: rows).map { unit in
            Item(pin: Tab(pin: unit[0]),
                 secondaryPin: unit.count >= 2 ? Tab(pin: unit[1]) : nil,
                 extraPins: unit.dropFirst(2).map { Tab(pin: $0) })
        }
    }

    /// The place whose Pins this card shows.
    var pinPlace: PinPlace { PinPlace(profileId: scope.profileId, spaceId: scope.spaceId) }

}
