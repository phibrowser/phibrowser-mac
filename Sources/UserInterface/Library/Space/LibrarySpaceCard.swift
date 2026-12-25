// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SnapKit
import SwiftUI

final class LibrarySpaceCard: NSCollectionViewItem, NSTextFieldDelegate {
    private static let headerHeight: CGFloat = 34
    private static let verticalPadding: CGFloat = 20
    private static let headerSpacing: CGFloat = 18
    private static let listsPadding: CGFloat = 8

    static func listsSize(in card: NSSize) -> NSSize {
        NSSize(width: max(0, card.width - 2 * listsPadding),
               height: max(0, card.height - 2 * verticalPadding - headerHeight - headerSpacing))
    }

    let handle = LibrarySpaceDragHandle()
    private(set) var lists: LibrarySpaceManagementController?
    private let backdrop = LibrarySpaceBackdropView()
    private let iconButton = NSButton()
    private let themeButton = NSButton()
    private let nameButton = NSButton()
    /// Takes the button's place while the name is edited.
    private let nameField = NSTextField()
    private var space: Space?
    private var manager: SpaceManager?
    private var contentSubscription: AnyCancellable?
    private var popover: NSPopover?

    override func loadView() {
        view = LibrarySpaceSurface()
        view.wantsLayer = true
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 18
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true

        iconButton.setAccessibilityLabel(NSLocalizedString("library.spaces.editIcon", value: "Change Space icon", comment: "Library Space card - icon picker button"))
        iconButton.action = #selector(showIconPicker)
        let themeTitle = NSLocalizedString("library.spaces.editTheme", value: "Edit Theme…", comment: "Library Space card - theme editor button")
        themeButton.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        themeButton.toolTip = themeTitle
        themeButton.setAccessibilityLabel(themeTitle)
        themeButton.action = #selector(showThemeEditor)
        for button in [iconButton, themeButton] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.target = self
        }
        nameButton.isBordered = false
        nameButton.alignment = .left
        nameButton.font = .systemFont(ofSize: 17, weight: .semibold)
        nameButton.lineBreakMode = .byTruncatingTail
        nameButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameButton.target = self
        nameButton.action = #selector(beginEditingName)
        let nameTitle = NSLocalizedString("library.spaces.name", value: "Space name", comment: "Library Space card - inline name editor")
        nameField.placeholderString = nameTitle
        nameField.setAccessibilityLabel(nameTitle)
        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.font = nameButton.font
        nameField.usesSingleLineMode = true
        nameField.isHidden = true
        nameField.delegate = self

        view.addSubview(backdrop)
        [iconButton, nameButton, nameField, themeButton, handle].forEach(backdrop.addSubview)
        backdrop.snp.makeConstraints { $0.edges.equalToSuperview() }
        iconButton.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(20)
            make.centerY.equalTo(backdrop.snp.top).offset(Self.verticalPadding + Self.headerHeight / 2)
            make.size.equalTo(32)
        }
        for name in [nameButton, nameField] {
            name.snp.makeConstraints { make in
                make.leading.equalTo(iconButton.snp.trailing).offset(10)
                make.trailing.equalTo(themeButton.snp.leading).offset(-10)
                make.centerY.equalTo(iconButton)
            }
        }
        themeButton.snp.makeConstraints { make in
            make.trailing.equalToSuperview().offset(-20)
            make.centerY.equalTo(iconButton)
            make.size.equalTo(28)
        }
        handle.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(20)
            make.bottom.equalToSuperview().offset(-Self.verticalPadding)
            make.size.equalTo(24)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        view.layer?.shadowPath = CGPath(roundedRect: view.bounds, cornerWidth: 18, cornerHeight: 18, transform: nil)
    }

    func show(_ space: Space, manager: SpaceManager) {
        clear()
        self.space = space
        self.manager = manager
        handle.spaceID = space.spaceId
        contentSubscription = space.$content.sink { [weak self] in self?.show($0) }
    }

    func add(_ lists: LibrarySpaceManagementController) {
        self.lists = lists
        view.subtreeThemeSource = lists.themeSource
        addChild(lists)
        backdrop.addSubview(lists.view, positioned: .below, relativeTo: handle)
        lists.view.snp.makeConstraints { make in
            make.top.equalToSuperview().offset(Self.verticalPadding + Self.headerHeight + Self.headerSpacing)
            make.leading.trailing.equalToSuperview().inset(Self.listsPadding)
            make.bottom.equalToSuperview().offset(-Self.verticalPadding)
        }
    }

    /// Lets go of the Space, whose card will not come back.
    func clear() {
        popover?.close()
        contentSubscription = nil
        lists?.view.removeFromSuperview()
        lists?.removeFromParent()
        lists = nil
        space = nil
    }

    func update(theme: Theme, appearance: Appearance) {
        lists?.themeSource.setTheme(theme)
        lists?.themeSource.setUserAppearanceChoice(appearance.isDark ? .dark : .light)
        // Not on the layer, where AppKit writes the view's own shadow again when the appearance changes.
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(appearance.isDark ? 0.28 : 0.14)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        view.shadow = shadow
        backdrop.show(theme, appearance)
        let text = ThemedColor.textPrimary.resolve(theme: theme, appearance: appearance)
        iconButton.contentTintColor = text
        themeButton.contentTintColor = text
        nameButton.contentTintColor = text
        nameField.textColor = text
        handle.symbol.contentTintColor = ThemedColor.textSecondary.resolve(theme: theme, appearance: appearance)
        handle.hoveredColor = ThemedColor.hover.resolve(theme: theme, appearance: appearance)
        handle.needsDisplay = true
    }

    private func show(_ content: Space.Content) {
        nameButton.title = content.name
        nameButton.toolTip = content.name
        iconButton.image = Self.icon(for: content.iconName)
    }

    private static func icon(for storedValue: String) -> NSImage? {
        switch IconPickerSelection.fromStorageValue(storedValue) {
        case .phiIcon(let id):
            let icon = NSImage(named: id)?.copy() as? NSImage
            icon?.size = NSSize(width: 28.75, height: 28.75)
            icon?.isTemplate = false
            return icon
        case let emoji?:
            return emoji.image(size: 24.7)
        case nil:
            break
        }
        return (NSImage(systemSymbolName: storedValue, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: nil))?
            .withSymbolConfiguration(.init(pointSize: 23, weight: .medium))
    }

    // MARK: - Popovers

    @objc private func showIconPicker() {
        guard let space, let manager else { return }
        AppLogInfo("[LibrarySpaces] icon.open space=\(space.spaceId)")
        let picker = IconPicker(selected: IconPickerSelection.fromStorageValue(space.iconName), showsGroups: true) { [weak self] selection in
            AppLogInfo("[LibrarySpaces] icon.commit space=\(space.spaceId) accepted=\(manager.acceptsStoreAction(from: space.storeIdentifier)) value=\(selection.storageValue)")
            manager.changeIcon(spaceId: space.spaceId, iconName: selection.storageValue, expectedStoreIdentifier: space.storeIdentifier)
            self?.popover?.close()
        }
        present(picker.padding(12), from: iconButton)
    }

    @objc private func showThemeEditor() {
        guard let space else { return }
        present(SpaceThemeEditorView(spaceId: space.spaceId) { [weak self] in self?.popover?.close() }, from: themeButton)
    }

    private func present(_ content: some View, from button: NSButton) {
        guard let lists else { return }
        popover?.close()
        let host = ThemedHostingController(rootView: content, themeSource: lists.themeSource)
        host.sizingOptions = .preferredContentSize
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        self.popover = popover
    }

    // MARK: - Name

    @objc private func beginEditingName() {
        guard let space else { return }
        AppLogInfo("[LibrarySpaces] name.begin space=\(space.spaceId)")
        nameField.stringValue = space.name
        nameField.isHidden = false
        nameButton.isHidden = true
        view.window?.makeFirstResponder(nameField)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            view.window?.makeFirstResponder(nil)
        case #selector(NSResponder.cancelOperation(_:)):
            AppLogInfo("[LibrarySpaces] name.cancel space=\(space?.spaceId ?? "")")
            nameField.stringValue = space?.name ?? ""
            view.window?.makeFirstResponder(nil)
        default:
            return false
        }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        nameField.isHidden = true
        nameButton.isHidden = false
        guard let space, let manager else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != space.name else { return }
        AppLogInfo("[LibrarySpaces] name.commit space=\(space.spaceId) accepted=\(manager.acceptsStoreAction(from: space.storeIdentifier)) length=\(name.count)")
        nameButton.title = name
        manager.renameSpace(spaceId: space.spaceId, to: name, expectedStoreIdentifier: space.storeIdentifier)
    }
}

/// The browser window moves by its background, which every transparent view is by default.
class LibrarySpaceSurface: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Uses the sidebar's material and resolved overlay color, including saturation.
final class LibrarySpaceBackdropView: ColoredVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { false }

    func show(_ theme: Theme, _ appearance: Appearance) {
        material = .fullScreenUI
        blendingMode = .withinWindow
        setStaticFill(ThemedColor.windowOverlayBackground.resolve(theme: theme, appearance: appearance),
                      paletteColors: theme.navigationColors(for: appearance), noise: theme.navigationNoise)
    }
}
