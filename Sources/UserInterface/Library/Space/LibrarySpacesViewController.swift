// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SnapKit
import SwiftUI

/// Library's Spaces: a row of cards, each kept once built, so that scrolling only moves them.
final class LibrarySpacesViewController: NSViewController, NSCollectionViewDataSource {
    struct Source {
        let spaces: () -> [Space]
        let store: () -> LocalStore?
        let changes: AnyPublisher<Void, Never>

        static func live(_ manager: SpaceManager) -> Source {
            Source(spaces: { manager.spaces.filter { !$0.isAgentSpace && !SpaceManager.isIncognitoSpaceId($0.spaceId) } },
                   store: { AccountController.shared.localDataAccount?.localStorage },
                   changes: Publishers.Merge(manager.$spaces.map { _ in }, manager.$storeIdentifier.map { _ in }).eraseToAnyPublisher())
        }
    }

    enum Row: Hashable {
        /// A Space that changes its Profile or store gets a new card.
        case space(id: String, profileID: String, storeID: UUID)
        case creation(Int)
        case add

        /// One per row: a card taken out of view comes back as it was, never as another Space's.
        var identifier: NSUserInterfaceItemIdentifier {
            switch self {
            case .space(let id, let profileID, let storeID): return .init("\(storeID)/\(profileID)/\(id)")
            case .creation(let number): return .init("creation/\(number)")
            case .add: return .init("add")
            }
        }

        var spaceID: String? {
            if case .space(let id, _, _) = self { return id }
            return nil
        }
    }

    private final class CollectionView: NSCollectionView {
        var builtRect: () -> NSRect = { .zero }
        override var mouseDownCanMoveWindow: Bool { false }

        /// Outside the prepared rect cards are hidden, and each would redraw all its rows as it scrolls back in.
        override func prepareContent(in rect: NSRect) {
            super.prepareContent(in: rect.union(builtRect()))
        }
    }

    private struct Drag {
        let row: Row
        let originIndex: Int
        let originX: CGFloat
    }

    var collectionView: NSCollectionView { cardsView }
    private let cardsView = CollectionView()
    private(set) var rows: [Row] = []
    private(set) var cards: [Row: LibrarySpaceCard] = [:]
    private let browserState: BrowserState
    private let manager: SpaceManager
    private let source: Source
    private let topInset: CGFloat
    private let scrollView = NSScrollView()
    private let layout = LibrarySpacesLayout()
    private var spaces: [String: Space] = [:]
    private var storeID: UUID?
    private var drag: Drag?
    private var creationNumber = 0
    private var pendingCreatedID: String?
    private var building: Task<Void, Never>?
    private var builtLists: [Row: LibrarySpaceManagementController] = [:]
    private var placedRows = Set<Row>()
    private var lastScroll: ContinuousClock.Instant?
    private var subscriptions = Set<AnyCancellable>()

    init(browserState: BrowserState, topInset: CGFloat = 0, manager: SpaceManager = .shared, source: Source? = nil) {
        self.browserState = browserState
        self.topInset = topInset
        self.manager = manager
        self.source = source ?? .live(manager)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { building?.cancel() }

    override func loadView() {
        view = LibrarySpaceSurface()
        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = false
        collectionView.dataSource = self
        cardsView.builtRect = { [weak self] in self?.builtRect ?? .zero }
        scrollView.documentView = collectionView
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        view.addSubview(scrollView)
        scrollView.snp.makeConstraints { make in
            make.top.equalToSuperview().offset(topInset)
            make.leading.trailing.bottom.equalToSuperview()
        }

        updateRows()
        source.changes.receive(on: DispatchQueue.main).sink { [weak self] in self?.updateRows() }.store(in: &subscriptions)
        browserState.themeContext.appearancePublisher.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateThemes() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .themeDidChange)
            .sink { [weak self] _ in self?.updateThemes() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .spaceThemeDidChange)
            .sink { [weak self] in self?.updateThemes(spaceID: $0.userInfo?["spaceId"] as? String) }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification, object: scrollView)
            .sink { [weak self] _ in self?.lastScroll = .now }.store(in: &subscriptions)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if scrollView.contentSize != layout.visibleSize { layout.invalidateLayout() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        AppLogInfo("[LibrarySpaces] appear store=\(storeID?.uuidString ?? "none") ids=\(rows.compactMap(\.spaceID))")
        buildNextCard()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        AppLogInfo("[LibrarySpaces] disappear dragging=\(drag?.row.spaceID ?? "none")")
        building?.cancel()
        building = nil
        if drag != nil {
            endDrag()
            updateRows()
        }
    }

    // MARK: - Rows

    private func updateRows() {
        let store = source.store()
        if store?.identifier != storeID {
            storeID = store?.identifier
            closeCreation()
            pendingCreatedID = nil
        }
        let current = source.spaces().filter { $0.storeIdentifier == storeID }
        spaces = Dictionary(current.map { ($0.spaceId, $0) }, uniquingKeysWith: { first, _ in first })
        let spaceRows = current.compactMap { space in
            storeID.map { Row.space(id: space.spaceId, profileID: space.profileId, storeID: $0) }
        }
        // The Spaces changing invalidates a drag in progress; its own drop is the same order again.
        if drag != nil, Set(spaceRows) != Set(rows.filter { $0.spaceID != nil }) { endDrag() }
        if drag == nil { show(spaceRows + rows.filter { if case .creation = $0 { true } else { false } } + [.add]) }
        if let id = pendingCreatedID, let row = rows.first(where: { $0.spaceID == id }) {
            pendingCreatedID = nil
            scroll(to: row)
        }
        buildNextCard()
    }

    private func show(_ newRows: [Row]) {
        guard newRows != rows else { return }
        guard !rows.isEmpty else {
            rows = newRows
            collectionView.reloadData()
            return
        }
        let removed = Set(rows).subtracting(newRows)
        let changes = newRows.difference(from: rows).inferringMoves()
        collectionView.performBatchUpdates {
            rows = newRows
            for change in changes {
                switch change {
                case .remove(let offset, _, nil): collectionView.deleteItems(at: [[0, offset]])
                case .insert(let offset, _, nil): collectionView.insertItems(at: [[0, offset]])
                case .insert(let offset, _, let old?): collectionView.moveItem(at: [0, old], to: [0, offset])
                case .remove: break
                }
            }
        }
        for row in removed {
            builtLists[row] = nil
            placedRows.remove(row)
            cards.removeValue(forKey: row)?.clear()
        }
    }

    private func scroll(to row: Row) {
        guard let index = rows.firstIndex(of: row) else { return }
        collectionView.layoutSubtreeIfNeeded()
        guard let frame = layout.layoutAttributesForItem(at: [0, index])?.frame else { return }
        let clip = scrollView.contentView
        let furthest = max(0, layout.collectionViewContentSize.width - clip.bounds.width)
        let origin = NSPoint(x: min(max(0, frame.maxX - clip.bounds.width), furthest), y: 0)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(origin)
        } completionHandler: { [scrollView] in
            scrollView.reflectScrolledClipView(clip)
        }
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let row = rows[indexPath.item]
        let itemClass: NSCollectionViewItem.Type
        switch row {
        case .space: itemClass = LibrarySpaceCard.self
        case .creation: itemClass = LibrarySpaceCreationItem.self
        case .add: itemClass = LibrarySpaceAddItem.self
        }
        collectionView.register(itemClass, forItemWithIdentifier: row.identifier)
        let item = collectionView.makeItem(withIdentifier: row.identifier, for: indexPath)
        if let card = item as? LibrarySpaceCard {
            if cards[row] !== card { configure(card, row: row) }
        } else if let form = item as? LibrarySpaceCreationItem {
            if form.content == nil { form.content = makeCreationForm() }
        } else if let add = item as? LibrarySpaceAddItem {
            add.follow(browserState.themeContext)
            add.isEnabled = creationRow == nil
            add.action = { [weak self] in self?.openCreation() }
        }
        return item
    }

    private func configure(_ card: LibrarySpaceCard, row: Row) {
        guard let space = row.spaceID.flatMap({ spaces[$0] }) else { return }
        card.show(space, manager: manager)
        // Without its lists yet, a card shows its header at once: building them here would hold up Library's opening or a scroll.
        if let lists = builtLists.removeValue(forKey: row) { card.add(lists) }
        card.update(theme: manager.resolvedTheme(forSpaceId: space.spaceId), appearance: browserState.themeContext.currentAppearance)
        card.handle.onBegin = { [weak self] in self?.beginDrag(row) }
        card.handle.onMove = { [weak self] in self?.moveDrag(row, by: $0) }
        card.handle.onEnd = { [weak self] in self?.finishDrag(row, commit: $0) }
        cards[row] = card
    }

    private func updateThemes(spaceID: String? = nil) {
        let appearance = browserState.themeContext.currentAppearance
        for (row, card) in cards {
            guard let id = row.spaceID, spaceID == nil || spaceID == id else { continue }
            card.update(theme: manager.resolvedTheme(forSpaceId: id), appearance: appearance)
        }
    }

    // MARK: - Building the lists

    /// Builds the lists one at a time while nothing else goes on, those in sight first.
    private func buildNextCard() {
        guard building == nil, view.window != nil, let row = nextRowToBuild else { return }
        building = Task { [weak self] in
            await self?.waitUntilFree()
            guard !Task.isCancelled else { return }
            if let lists = self?.makeLists(for: row) {
                await lists.contents.bookmarksDidArrive()
                guard !Task.isCancelled else { return }
                self?.prepare(lists, for: row)
                await self?.waitUntilFree()
                guard !Task.isCancelled else { return }
            }
            self?.place(row)
            self?.building = nil
            self?.buildNextCard()
        }
    }

    private var nextRowToBuild: Row? {
        let visible = scrollView.documentVisibleRect
        func distance(_ index: Int) -> CGFloat {
            guard let frame = layout.layoutAttributesForItem(at: [0, index])?.frame else { return .infinity }
            return max(0, frame.minX - visible.maxX, visible.minX - frame.maxX)
        }
        return rows.indices
            .filter { rows[$0].spaceID != nil && cards[rows[$0]]?.lists == nil && !placedRows.contains(rows[$0]) }
            .min { distance($0) < distance($1) }
            .map { rows[$0] }
    }

    /// The cards in sight and the built ones on both sides, up to the first that is not built yet.
    private var builtRect: NSRect {
        let visible = collectionView.visibleRect
        let frames = rows.indices.map { layout.layoutAttributesForItem(at: [0, $0])?.frame ?? .zero }
        guard let first = frames.firstIndex(where: { $0.maxX > visible.minX }) else { return visible }
        func isBuilt(_ index: Int) -> Bool { rows[index].spaceID == nil || cards[rows[index]] != nil }
        let before = rows.indices[..<first].reversed().prefix(while: isBuilt)
        let after = rows.indices[first...].prefix(while: isBuilt)
        return (Array(before) + after).reduce(visible) { $0.union(frames[$1]) }
    }

    private func makeLists(for row: Row) -> LibrarySpaceManagementController? {
        guard cards[row]?.lists == nil, let space = row.spaceID.flatMap({ spaces[$0] }), let store = source.store() else { return nil }
        let id = space.spaceId
        let lists = LibrarySpaceManagementController(contents: LibrarySpaceContents(store: store, space: space),
                                                     theme: manager.resolvedTheme(forSpaceId: id),
                                                     appearance: browserState.themeContext.currentAppearance)
        // Without it a change of the global theme replaces the Space's own colors.
        lists.themeSource.spaceThemeResolver = { [weak manager] in manager?.resolvedTheme(forSpaceId: id) }
        return lists
    }

    /// In the window a list makes no rows while it is out of sight, and would make them all as it scrolls in.
    private func prepare(_ lists: LibrarySpaceManagementController, for row: Row) {
        guard cards[row]?.lists == nil, rows.contains(row) else { return }
        lists.view.setFrameSize(LibrarySpaceCard.listsSize(in: layout.cardSize))
        lists.view.layoutSubtreeIfNeeded()
        builtLists[row] = lists
    }

    private func place(_ row: Row) {
        placedRows.insert(row)
        if let card = cards[row] {
            guard card.lists == nil, let id = row.spaceID, let lists = builtLists.removeValue(forKey: row) else { return }
            card.add(lists)
            card.update(theme: manager.resolvedTheme(forSpaceId: id), appearance: browserState.themeContext.currentAppearance)
            return
        }
        guard let index = rows.firstIndex(of: row),
              let frame = layout.layoutAttributesForItem(at: [0, index])?.frame else { return }
        collectionView.prepareContent(in: collectionView.visibleRect.union(frame))
        collectionView.layoutSubtreeIfNeeded()
    }

    private func waitUntilFree() async {
        var wait = Duration.zero
        repeat {
            wait = await ContinuousClock().measure { try? await Task.sleep(for: .milliseconds(30)) }
        } while !Task.isCancelled && (wait > .milliseconds(50) || NSEvent.pressedMouseButtons != 0
                                      || isScrolling)
    }

    private var isScrolling: Bool {
        lastScroll.map { .now - $0 < .milliseconds(150) } ?? false
    }

    // MARK: - Reordering

    private func beginDrag(_ row: Row) {
        guard let index = rows.firstIndex(of: row), let card = cards[row] else { return }
        drag = Drag(row: row, originIndex: index, originX: card.view.frame.minX)
        layout.dragged = (index, card.view.frame.minX)
        card.view.layer?.zPosition = 1
        AppLogInfo("[LibrarySpaces] drag.begin space=\(row.spaceID ?? "") index=\(index) ids=\(rows.compactMap(\.spaceID))")
    }

    private func moveDrag(_ row: Row, by delta: CGFloat) {
        guard let drag, drag.row == row, let card = cards[row], let current = rows.firstIndex(of: row) else { return }
        let x = drag.originX + delta
        layout.dragged = (current, x)
        card.view.setFrameOrigin(NSPoint(x: x, y: card.view.frame.minY))
        let last = rows.lastIndex { $0.spaceID != nil } ?? 0
        let steps = delta / (layout.cardSize.width + LibrarySpacesLayout.spacing)
        let target = min(max(0, Int((CGFloat(drag.originIndex) + steps).rounded())), last)
        guard target != current else { return }
        AppLogInfo("[LibrarySpaces] drag.target space=\(row.spaceID ?? "") from=\(current) to=\(target) deltaX=\(delta)")
        rows.remove(at: current)
        rows.insert(row, at: target)
        layout.dragged = (target, x)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            collectionView.animator().moveItem(at: [0, current], to: [0, target])
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
    }

    private func finishDrag(_ row: Row, commit: Bool) {
        guard drag?.row == row else {
            AppLogInfo("[LibrarySpaces] drag.endIgnored space=\(row.spaceID ?? "") active=\(drag?.row.spaceID ?? "none")")
            return
        }
        endDrag()
        guard commit else {
            AppLogInfo("[LibrarySpaces] order.cancel space=\(row.spaceID ?? "")")
            updateRows()
            return
        }
        let ids = rows.compactMap(\.spaceID)
        AppLogInfo("[LibrarySpaces] order.commit space=\(row.spaceID ?? "") accepted=\(manager.acceptsStoreAction(from: storeID)) ids=\(ids)")
        manager.reorder(spaceIds: ids, expectedStoreIdentifier: storeID)
    }

    private func endDrag() {
        if let row = drag?.row { cards[row]?.view.layer?.zPosition = 0 }
        drag = nil
        layout.dragged = nil
        layout.invalidateLayout()
    }

    // MARK: - New Space

    private var creationRow: Row? {
        rows.first { if case .creation = $0 { true } else { false } }
    }

    private var addItem: LibrarySpaceAddItem? {
        rows.firstIndex(of: .add).flatMap { collectionView.item(at: $0) as? LibrarySpaceAddItem }
    }

    private func openCreation() {
        guard creationRow == nil else { return }
        AppLogInfo("[LibrarySpaces] create.open count=\(spaces.count)")
        creationNumber += 1
        let row = Row.creation(creationNumber)
        show(rows.filter { $0 != .add } + [row, .add])
        addItem?.isEnabled = false
        scroll(to: row)
    }

    private func closeCreation() {
        guard let row = creationRow else { return }
        // Focus leaves the form before the form leaves the window, so the responder chain never keeps
        // a focus proxy of it (PHI-1968).
        if let window = view.window, window.firstResponder !== window { window.makeFirstResponder(nil) }
        let form = rows.firstIndex(of: row).flatMap { collectionView.item(at: $0) as? LibrarySpaceCreationItem }
        show(rows.filter { $0 != row })
        form?.content = nil
        addItem?.isEnabled = true
    }

    private func makeCreationForm() -> NSView {
        let form = LibrarySpaceCreationCard(browserState: browserState, manager: manager, onClose: { [weak self] restorePreview in
            AppLogInfo("[LibrarySpaces] create.close restorePreview=\(restorePreview)")
            self?.closeCreation()
        }, onCreated: { [weak self] id in
            AppLogInfo("[LibrarySpaces] create.completed space=\(id)")
            self?.pendingCreatedID = id
            self?.updateRows()
        })
        let host = ThemedHostingView(rootView: form, themeSource: browserState.themeContext)
        host.sizingOptions = []
        return host
    }
}

/// One row of cards as tall as the view, with the add button after them.
/// A flow layout only because AppKit makes no collection view wider than its clip view for any other.
final class LibrarySpacesLayout: NSCollectionViewFlowLayout {
    static let spacing: CGFloat = 22
    private static let maximumCardWidth: CGFloat = 240
    private static let padding: CGFloat = 12
    private static let addButtonSize: CGFloat = 48
    private static let verticalPadding: CGFloat = 40

    /// The width that shows every card and the add button without scrolling.
    static func fittingWidth(cardCount: Int) -> CGFloat {
        2 * padding + CGFloat(cardCount) * (maximumCardWidth + spacing) + addButtonSize
    }

    /// The card that follows the pointer instead of its place, and its left edge.
    var dragged: (index: Int, x: CGFloat)?
    private(set) var visibleSize = NSSize.zero
    private(set) var cardSize = NSSize.zero
    private var attributes: [NSCollectionViewLayoutAttributes] = []
    private var contentSize = NSSize.zero

    override init() {
        super.init()
        scrollDirection = .horizontal
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var collectionViewContentSize: NSSize { contentSize }

    override func prepare() {
        super.prepare()
        guard let collectionView, let scrollView = collectionView.enclosingScrollView else { return }
        visibleSize = scrollView.contentSize
        // Narrower than a full card, one card fills the visible width.
        cardSize = NSSize(width: min(Self.maximumCardWidth, max(160, visibleSize.width - 2 * Self.padding)),
                          height: max(0, visibleSize.height - 2 * Self.verticalPadding))
        let count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        attributes = (0..<count).map { index in
            let item = NSCollectionViewLayoutAttributes(forItemWith: [0, index])
            let x = Self.padding + CGFloat(index) * (cardSize.width + Self.spacing)
            if index == count - 1 {
                item.frame = NSRect(x: x, y: Self.verticalPadding + ((cardSize.height - Self.addButtonSize) / 2).rounded(),
                                    width: Self.addButtonSize, height: Self.addButtonSize)
            } else {
                item.frame = NSRect(origin: NSPoint(x: x, y: Self.verticalPadding), size: cardSize)
            }
            if let dragged, dragged.index == index {
                item.frame.origin.x = dragged.x
                item.zIndex = 1
            }
            return item
        }
        contentSize = NSSize(width: Self.padding + CGFloat(max(0, count - 1)) * (cardSize.width + Self.spacing)
                                + Self.addButtonSize + Self.padding,
                             height: visibleSize.height)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        attributes.filter { $0.frame.intersects(rect) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        attributes.indices.contains(indexPath.item) ? attributes[indexPath.item] : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        collectionView?.enclosingScrollView.map { $0.contentSize != visibleSize } ?? false
    }
}

final class LibrarySpaceAddItem: NSCollectionViewItem {
    private final class Button: NSButton {
        override var mouseDownCanMoveWindow: Bool { false }
    }

    var action: () -> Void = {}
    var isEnabled: Bool {
        get { button.isEnabled }
        set { button.isEnabled = newValue }
    }
    private let button = Button()
    private var themeSubscription: AnyObject?

    override func loadView() {
        let material = LibrarySpaceBackdropView()
        material.material = .fullScreenUI
        material.blendingMode = .withinWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 24
        material.layer?.masksToBounds = true
        view = material

        let title = NSLocalizedString("library.spaces.create", value: "New Space", comment: "Library Spaces - add card button")
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 23, weight: .medium))
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = self
        button.action = #selector(click)
        view.addSubview(button)
        button.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    func follow(_ context: BrowserThemeContext) {
        guard themeSubscription == nil else { return }
        themeSubscription = context.subscribe { [weak self] theme, appearance in
            self?.button.contentTintColor = ThemedColor.textPrimary.resolve(theme: theme, appearance: appearance)
        }
    }

    @objc private func click() { action() }
}

final class LibrarySpaceCreationItem: NSCollectionViewItem {
    var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            guard let content else { return }
            view.addSubview(content)
            content.snp.makeConstraints { $0.edges.equalToSuperview() }
        }
    }

    override func loadView() { view = LibrarySpaceSurface() }
}

/// The sidebar's form for a new Space. Owns the draft theme, so palette edits refresh only this card.
private struct LibrarySpaceCreationCard: View {
    let browserState: BrowserState
    let manager: SpaceManager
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .themedForeground(.textPrimary)
            .tint(ThemedColor.themeColor.swiftUIColor(theme: browserState.themeContext.currentTheme, appearance: appearance))
            .background(LibrarySpaceBackdrop(theme: theme, appearance: appearance))
            .clipShape(.rect(cornerRadius: 18))
            .shadow(color: .black.opacity(appearance.isDark ? 0.28 : 0.14), radius: 8, y: 4)
            .environment(\.phiTheme, theme)
    }
}

private struct LibrarySpaceBackdrop: NSViewRepresentable {
    let theme: Theme
    let appearance: Appearance
    func makeNSView(context: Context) -> LibrarySpaceBackdropView { LibrarySpaceBackdropView() }
    func updateNSView(_ view: LibrarySpaceBackdropView, context: Context) { view.show(theme, appearance) }
}

/// `Theme` equality compares only ids, which a palette draft shares with its
/// base theme; comparing the palette too lets each edit update the card.
private struct DraftTheme: Equatable {
    let theme: Theme

    static func == (lhs: DraftTheme, rhs: DraftTheme) -> Bool {
        lhs.theme.id == rhs.theme.id && lhs.theme.navigationPalette == rhs.theme.navigationPalette
    }
}
