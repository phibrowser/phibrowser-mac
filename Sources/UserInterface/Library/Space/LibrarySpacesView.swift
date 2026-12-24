// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

struct LibrarySpacesView: View {
    let browserState: BrowserState
    @ObservedObject private var manager = SpaceManager.shared
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var orderedIDs: [String] = []
    @State private var draggingID: String?
    @State private var dragOriginIndex = 0
    @State private var dragTranslation: CGFloat = 0
    @State private var isCreating = false
    @State private var themeRevision = 0
    @State private var pendingCreatedID: String?
    private static let maximumCardWidth: CGFloat = 240
    private static let cardSpacing: CGFloat = 22
    private static let contentPadding: CGFloat = 12
    private static let createButtonSize: CGFloat = 48
    /// Narrower than a full card, as in the Library sidebar, one card fills the visible width.
    @State private var cardWidth = Self.maximumCardWidth
    private static let creationID = "library.create-space"

    /// The width that shows every card and the add button without scrolling.
    static func fittingWidth(cardCount: Int) -> CGFloat {
        2 * contentPadding + CGFloat(cardCount) * (maximumCardWidth + cardSpacing) + createButtonSize
    }

    private var spaces: [Space] {
        manager.spaces.filter { !$0.isAgentSpace && !SpaceManager.isIncognitoSpaceId($0.spaceId) }
    }

    private var orderedSpaces: [Space] {
        let byID = Dictionary(uniqueKeysWithValues: spaces.map { ($0.spaceId, $0) })
        let known = Set(orderedIDs)
        return orderedIDs.compactMap { byID[$0] } + spaces.filter { !known.contains($0.spaceId) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    // Lazy: each card holds a native pin grid and bookmark outline.
                    LazyHStack(spacing: Self.cardSpacing) {
                        ForEach(orderedSpaces) { space in
                            if let store = AccountController.shared.localDataAccount?.localStorage,
                               store.identifier == space.storeIdentifier {
                                card(space, store: store)
                                    .id(space.spaceId)
                            }
                        }
                        if isCreating {
                            creationCard
                                .id(Self.creationID)
                        }
                        Button {
                            AppLogInfo("[LibrarySpaces] create.open count=\(spaces.count)")
                            isCreating = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 23, weight: .medium))
                                .frame(width: Self.createButtonSize, height: Self.createButtonSize)
                                .background(.thinMaterial, in: .circle)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .disabled(isCreating)
                        .help(NSLocalizedString("library.spaces.create", value: "New Space", comment: "Library Spaces - add card button"))
                        .accessibilityLabel(NSLocalizedString("library.spaces.create", value: "New Space", comment: "Library Spaces - add card button"))
                    }
                    .padding(Self.contentPadding)
                    .frame(height: max(0, geometry.size.height - 14))
                }
                .onChange(of: geometry.size.width, initial: true) { _, width in
                    cardWidth = min(Self.maximumCardWidth, max(160, width - 2 * Self.contentPadding))
                }

            }
            .onChange(of: isCreating) { _, creating in
                if creating { scroll(proxy, to: Self.creationID) }
            }
            .onChange(of: spaces.map(\.spaceId)) { _, ids in
                AppLogInfo("[LibrarySpaces] order.received ids=\(ids) preview=\(orderedIDs) dragging=\(draggingID ?? "none")")
                // A changed collection invalidates any in-flight reorder snapshot.
                draggingID = nil
                orderedIDs = ids
                if let id = pendingCreatedID, ids.contains(id) {
                    pendingCreatedID = nil
                    scroll(proxy, to: id)
                }
            }
            .onChange(of: pendingCreatedID) { _, id in
                if let id, spaces.contains(where: { $0.spaceId == id }) {
                    pendingCreatedID = nil
                    scroll(proxy, to: id)
                }
            }
        }
        .onAppear {
            orderedIDs = spaces.map(\.spaceId)
            AppLogInfo("[LibrarySpaces] appear store=\(manager.storeIdentifier?.uuidString ?? "none") ids=\(orderedIDs)")
        }
        .onDisappear {
            AppLogInfo("[LibrarySpaces] disappear dragging=\(draggingID ?? "none")")
            draggingID = nil
            orderedIDs = spaces.map(\.spaceId)
        }
        .onChange(of: manager.storeIdentifier) { _, _ in
            AppLogInfo("[LibrarySpaces] store.changed store=\(manager.storeIdentifier?.uuidString ?? "none")")
            draggingID = nil
            orderedIDs = spaces.map(\.spaceId)
            isCreating = false
            pendingCreatedID = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .spaceThemeDidChange)) { _ in themeRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .themeDidChange)) { _ in themeRevision += 1 }
    }

    func card(_ space: Space, store: LocalStore) -> some View {
        let _ = themeRevision
        let theme = manager.resolvedTheme(forSpaceId: space.spaceId)
        return LibrarySpaceCard(space: space, store: store, manager: manager, onDragBegin: {
            orderedIDs = spaces.map(\.spaceId)
            dragOriginIndex = orderedIDs.firstIndex(of: space.spaceId) ?? 0
            dragTranslation = 0
            draggingID = space.spaceId
            AppLogInfo("[LibrarySpaces] drag.begin space=\(space.spaceId) index=\(dragOriginIndex) ids=\(orderedIDs)")
        }, onDragMove: { delta in
            guard draggingID == space.spaceId else { return }
            dragTranslation = delta
            let target = min(max(0, Int((CGFloat(dragOriginIndex) + delta / (cardWidth + Self.cardSpacing)).rounded())), orderedIDs.count - 1)
            guard let current = orderedIDs.firstIndex(of: space.spaceId), target != current else { return }
            AppLogInfo("[LibrarySpaces] drag.target space=\(space.spaceId) from=\(current) to=\(target) deltaX=\(delta)")
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                orderedIDs.move(fromOffsets: IndexSet(integer: current), toOffset: target > current ? target + 1 : target)
            }
            NSHapticFeedbackManager.defaultPerformer.perform(
                .alignment, performanceTime: .drawCompleted)
        }, onDragEnd: { didDrop in
            guard draggingID == space.spaceId else {
                AppLogInfo("[LibrarySpaces] drag.endIgnored space=\(space.spaceId) active=\(draggingID ?? "none")")
                return
            }
            draggingID = nil
            dragTranslation = 0
            if didDrop {
                AppLogInfo("[LibrarySpaces] order.commit space=\(space.spaceId) accepted=\(manager.acceptsStoreAction(from: space.storeIdentifier)) ids=\(orderedIDs)")
                manager.reorder(spaceIds: orderedIDs, expectedStoreIdentifier: space.storeIdentifier)
            } else {
                AppLogInfo("[LibrarySpaces] order.cancel space=\(space.spaceId)")
                orderedIDs = spaces.map(\.spaceId)
            }
        })
        // Recreate subscriptions when a Space is reassigned or an account changes.
        .id("\(store.identifier)/\(space.profileId)/\(space.spaceId)")
        .frame(width: cardWidth)
        .frame(maxHeight: .infinity)
        .background(LibrarySpaceBackdrop(theme: theme, appearance: appearance))
        .clipShape(.rect(cornerRadius: 18))
        .shadow(color: .black.opacity(appearance.isDark ? 0.28 : 0.14), radius: 8, y: 4)
        .environment(\.phiTheme, theme)
        .offset(x: draggingID == space.spaceId
                ? dragTranslation + CGFloat(dragOriginIndex - (orderedIDs.firstIndex(of: space.spaceId) ?? dragOriginIndex)) * (cardWidth + Self.cardSpacing)
                : 0)
        .zIndex(draggingID == space.spaceId ? 1 : 0)

    }

    private var creationCard: some View {
        LibrarySpaceCreationCard(browserState: browserState, manager: manager, width: cardWidth, onClose: { restorePreview in
            AppLogInfo("[LibrarySpaces] create.close restorePreview=\(restorePreview)")
            // End editing and take focus off the form before SwiftUI removes it,
            // so the window's responder chain never keeps a focus proxy of the
            // removed card (PHI-1968: KeyViewProxy read after its host was freed).
            if let window = NSApp.keyWindow, window.firstResponder !== window {
                window.makeFirstResponder(nil)
            }
            isCreating = false
        }, onCreated: {
            AppLogInfo("[LibrarySpaces] create.completed space=\($0)")
            pendingCreatedID = $0
        })
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            proxy.scrollTo(id, anchor: .trailing)
        }
    }
}

/// Owns the draft theme so palette edits refresh only this card, not the list.
private struct LibrarySpaceCreationCard: View {
    let browserState: BrowserState
    let manager: SpaceManager
    let width: CGFloat
    let onClose: (_ restorePreviewTheme: Bool) -> Void
    let onCreated: (String) -> Void
    @Environment(\.phiAppearance) private var appearance
    @State private var draft: DraftTheme?

    var body: some View {
        let theme = draft?.theme ?? browserState.themeContext.currentTheme
        CreateSpacePanel(style: .library, manager: manager, profileManager: .shared,
                         initialProfileId: browserState.profileId,
                         initialThemeId: browserState.themeContext.currentTheme.id,
                         afterSpaceId: browserState.spaceId,
                         onClose: onClose,
                         onThemeSelectionChange: { draft = DraftTheme(theme: $0) },
                         onCreated: onCreated)
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .background(LibrarySpaceBackdrop(theme: theme, appearance: appearance))
            .clipShape(.rect(cornerRadius: 18))
            .shadow(color: .black.opacity(appearance.isDark ? 0.28 : 0.14), radius: 8, y: 4)
            .environment(\.phiTheme, theme)
    }
}

/// `Theme` equality compares only ids, which a palette draft shares with its
/// base theme; comparing the palette too lets each edit update the card.
private struct DraftTheme: Equatable {
    let theme: Theme

    static func == (lhs: DraftTheme, rhs: DraftTheme) -> Bool {
        lhs.theme.id == rhs.theme.id && lhs.theme.navigationPalette == rhs.theme.navigationPalette
    }
}
