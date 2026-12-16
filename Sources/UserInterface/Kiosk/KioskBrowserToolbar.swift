// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SnapKit
import SwiftUI

private enum KioskToolbarStyle {
    static let borderWidth: CGFloat = 0.5
    static let borderColorOpacity: CGFloat = 0.12
    static let hoverColorOpacity: CGFloat = 0.06
    static let controlBackgroundOpacity: CGFloat = 0.55
    static let controlHeight: CGFloat = 28
}

private final class KioskToolbarHoverTrackingView: NSView {
    var onHoverChange: ((Bool) -> Void)?

    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }

        let hoverTrackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(hoverTrackingArea)
        self.hoverTrackingArea = hoverTrackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
    }
}

/// Draws its single line vertically centered, so the field can span the
/// address bar's full height as one click target.
private final class KioskAddressFieldCell: NSTextFieldCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        let titleRect = super.titleRect(forBounds: rect)
        let textHeight = cellSize(forBounds: rect).height
        guard textHeight < titleRect.height else { return titleRect }
        return titleRect.insetBy(dx: 0, dy: (titleRect.height - textHeight) / 2)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: titleRect(forBounds: cellFrame), in: controlView)
    }
}

private final class KioskAddressField: NSTextField {
    var onActivate: (() -> Void)?

    override class var cellClass: AnyClass? {
        get { KioskAddressFieldCell.self }
        set {}
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onActivate?()
    }
}

/// Hosts the Kiosk window controls above its single Chromium content view.
final class KioskBrowserToolbar: NSVisualEffectView {
    private enum Layout {
        static let trafficLightInset: CGFloat = 80
        static let navigationButtonSize: CGFloat = 24
        static let navigationButtonSpacing: CGFloat = 8
        static let navigationButtonAnimationDuration: TimeInterval = 0.18
        static let addressBarHeight = KioskToolbarStyle.controlHeight
        static let addressBarAccessoryInset: CGFloat = 2
        static let addressBarAccessoryHeight = addressBarHeight
            - 2 * addressBarAccessoryInset
        static let toolbarActionsWidth: CGFloat = 50
        static let spaceMenuMaximumWidth: CGFloat = 220
    }

    static let preferredHeight: CGFloat = 38
    /// The native traffic lights are held on the toolbar's center line.
    static let trafficLightCenterFromWindowTop = preferredHeight / 2

    private let browserState: KioskBrowserState
    private let addressBarContainer = KioskToolbarHoverTrackingView()
    private let addressBarHoverLayer = CALayer()
    private let addressField = KioskAddressField()
    private var addressBarLeadingConstraint: Constraint?
    private var isAddressBarHovered = false
    private var canGoBack = false
    private var isScrollDirectionDecided = false
    private weak var spaceMenuAnchor: KioskSpaceMenuAnchorView?

    private var onProfileSelection: ((String) -> Void)?
    private var onSpaceSelection: ((String) -> Void)?
    private var onOmniBoxRequest: (() -> Void)?

    private lazy var profileHostingView = NSHostingView(
        rootView: KioskProfileMenu(
            currentProfileId: browserState.profileId,
            showsPrivateIdentity: browserState.isWebAuthenticationSession && browserState.isIncognito,
            canSwitch: !browserState.isWebAuthenticationSession ||
                ChromiumLauncher.sharedInstance().bridge?.responds(
                    to: #selector(PhiChromiumBridgeProtocol.switchAuthenticationProfile(windowId:profileId:completion:))
                ) == true,
            onSelect: { [weak self] profileId in
                self?.onProfileSelection?(profileId)
            }
        )
    )

    private lazy var toolbarActionsHostingView = ThemedHostingView(
        rootView: KioskToolbarActions(
            state: browserState
        ),
        themeSource: browserState.themeContext
    )

    private lazy var backButtonHostingView = ThemedHostingView(
        rootView: NavigationButton(
            systemName: "chevron.left",
            accessibilityLabel: NSLocalizedString(
                "browser.webContentHeader.backButton.accessibilityLabel",
                value: "Back",
                comment: "Web content header - Accessibility description for back navigation button"
            ),
            action: { [weak self] in
                self?.browserState.focusingTab?.goBack()
            }
        ),
        themeSource: browserState.themeContext
    )

    private lazy var spaceHostingView = NSHostingView(
        rootView: KioskSpaceMenu(
            state: browserState,
            onResolveMenuAnchor: { [weak self] anchor in
                self?.spaceMenuAnchor = anchor
            },
            onShowMenu: { [weak self] in
                self?.showSpaceSelectionMenu()
            },
            onSelect: { [weak self] spaceId in
                self?.onSpaceSelection?(spaceId)
            }
        )
    )

    init(state: KioskBrowserState) {
        browserState = state
        super.init(frame: .zero)
        configureView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAddressBarAppearance()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !browserState.isWebAuthenticationSession,
              NSEvent.isSwipeTrackingFromScrollEventsEnabled else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began {
            isScrollDirectionDecided = false
        }
        // The first event of a gesture may carry no delta, so the direction is
        // decided by the first one that does.
        guard event.phase == .began || event.phase == .changed,
              !isScrollDirectionDecided,
              event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        isScrollDirectionDecided = true
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else {
            super.scrollWheel(with: event)
            return
        }
        trackNavigationSwipe(with: event)
    }

    /// Swiping back on the first page closes the Kiosk.
    private func trackNavigationSwipe(with event: NSEvent) {
        let canGoForward = browserState.focusingTab?.canGoForward == true
        event.trackSwipeEvent(
            options: .lockDirection,
            dampenAmountThresholdMin: canGoForward ? -1 : 0,
            max: 1
        ) { [weak self] gestureAmount, phase, _, _ in
            guard phase == .ended, gestureAmount != 0, let self else { return }
            navigateForSwipe(isBack: gestureAmount > 0)
        }
    }

    /// `PhiApplication.sendEvent` turns swipe events (three-finger page swipes)
    /// into page Back/Forward before any window sees them. Over a Kiosk
    /// toolbar they come here instead. Returns false when the pointer isn't
    /// over one.
    @objc static func routeSwipe(_ event: NSEvent) -> Bool {
        guard event.type == .swipe, event.deltaX != 0,
              let hit = event.window?.contentView?.superview?.hitTest(event.locationInWindow),
              let toolbar = sequence(first: hit as NSResponder, next: { $0.nextResponder })
                .lazy.compactMap({ $0 as? KioskBrowserToolbar }).first,
              !toolbar.browserState.isWebAuthenticationSession else {
            return false
        }
        toolbar.navigateForSwipe(isBack: event.deltaX > 0)
        return true
    }

    private func navigateForSwipe(isBack: Bool) {
        let tab = browserState.focusingTab
        if isBack {
            if tab?.canGoBack == true {
                tab?.goBack()
            } else {
                AppLogInfo("[Kiosk] Close window on back swipe from the first page")
                window?.performClose(nil)
            }
        } else if tab?.canGoForward == true {
            tab?.goForward()
        }
    }

    func configureActions(
        onProfileSelection: @escaping (String) -> Void,
        onSpaceSelection: ((String) -> Void)? = nil,
        onOmniBoxRequest: (() -> Void)? = nil
    ) {
        self.onProfileSelection = onProfileSelection
        self.onSpaceSelection = onSpaceSelection
        self.onOmniBoxRequest = onOmniBoxRequest
    }

    func updateAddress(with url: String?, committedOrigin: String? = nil) {
        if browserState.isWebAuthenticationSession {
            // An opaque committed origin is serialized by Chromium as "null".
            addressField.stringValue = committedOrigin ?? ""
        } else {
            addressField.stringValue = displayAddressText(for: url)
        }
    }

    func showSpaceSelectionMenu() {
        guard !browserState.isIncognito,
              PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue() else {
            return
        }
        spaceMenuAnchor?.showMenu()
    }

    func updateCanGoBack(_ canGoBack: Bool) {
        guard !browserState.isWebAuthenticationSession, self.canGoBack != canGoBack else { return }
        self.canGoBack = canGoBack

        if canGoBack, backButtonHostingView.isHidden {
            backButtonHostingView.alphaValue = 0
            backButtonHostingView.isHidden = false
        }
        addressBarLeadingConstraint?.update(
            offset: Layout.trafficLightInset + (canGoBack
                ? Layout.navigationButtonSize + Layout.navigationButtonSpacing
                : 0)
        )

        guard window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            backButtonHostingView.alphaValue = canGoBack ? 1 : 0
            backButtonHostingView.isHidden = !canGoBack
            layoutSubtreeIfNeeded()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Layout.navigationButtonAnimationDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            backButtonHostingView.animator().alphaValue = canGoBack ? 1 : 0
            layoutSubtreeIfNeeded()
        } completionHandler: { [weak self] in
            guard let self, self.canGoBack == canGoBack else { return }
            self.backButtonHostingView.isHidden = !canGoBack
        }
    }

    var addressBarAnchorView: NSView {
        browserState.isWebAuthenticationSession ? addressField : addressBarContainer
    }

    var controlCenterYsForTesting: [CGFloat] {
        [
            backButtonHostingView.frame.midY,
            addressBarContainer.frame.midY,
            spaceHostingView.frame.midY,
        ]
    }

    var isBackButtonVisibleForTesting: Bool {
        !backButtonHostingView.isHidden
    }

    private func configureView() {
        material = .headerView
        blendingMode = .withinWindow
        state = .active

        if browserState.isWebAuthenticationSession {
            addressField.isEditable = false
            addressField.isSelectable = false
            addressField.isBezeled = false
            addressField.drawsBackground = false
            addressField.alignment = .center
            addressField.lineBreakMode = .byTruncatingHead
            profileHostingView.identifier = NSUserInterfaceItemIdentifier("authenticationProfileMenu")
            profileHostingView.safeAreaRegions = []
            addSubview(profileHostingView)
            profileHostingView.snp.makeConstraints { make in
                make.trailing.equalToSuperview().inset(8)
                make.centerY.equalToSuperview()
                make.width.lessThanOrEqualTo(160)
                make.height.equalTo(Layout.addressBarHeight)
            }
            addSubview(addressField)
            addressField.snp.makeConstraints { make in
                make.leading.equalToSuperview().offset(Layout.trafficLightInset)
                make.trailing.equalTo(profileHostingView.snp.leading).offset(-6)
                make.centerY.equalToSuperview()
                make.height.equalTo(Layout.addressBarHeight)
            }
            return
        }

        addressBarContainer.wantsLayer = true
        addressBarContainer.layer?.cornerCurve = .circular
        addressBarContainer.layer?.cornerRadius = Layout.addressBarHeight / 2
        addressBarContainer.layer?.borderWidth = KioskToolbarStyle.borderWidth
        addressBarContainer.layer?.masksToBounds = true
        addressBarHoverLayer.autoresizingMask = [
            .layerWidthSizable,
            .layerHeightSizable,
        ]
        addressBarContainer.layer?.insertSublayer(addressBarHoverLayer, at: 0)
        addressBarContainer.onHoverChange = { [weak self] isHovered in
            guard let self, isAddressBarHovered != isHovered else { return }
            isAddressBarHovered = isHovered
            updateAddressBarAppearance()
        }
        updateAddressBarAppearance()

        addressField.placeholderString = NSLocalizedString(
            "addressBar.input.placeholder",
            value: "Search or Enter URL",
            comment: "Address bar - Text field placeholder prompting the user to search or enter a URL"
        )
        addressField.font = .systemFont(ofSize: 13)
        addressField.focusRingType = .none
        addressField.lineBreakMode = .byTruncatingMiddle
        addressField.alignment = .center
        addressField.isBezeled = false
        addressField.drawsBackground = false
        addressField.isEditable = false
        addressField.isSelectable = false
        addressField.onActivate = { [weak self] in
            self?.onOmniBoxRequest?()
        }

        // The toolbar owns titlebar placement, so SwiftUI must not add safe-area offsets.
        profileHostingView.safeAreaRegions = []
        backButtonHostingView.safeAreaRegions = []
        toolbarActionsHostingView.safeAreaRegions = []
        spaceHostingView.safeAreaRegions = []

        backButtonHostingView.isHidden = true
        addSubview(backButtonHostingView)
        addSubview(addressBarContainer)
        addressBarContainer.addSubview(profileHostingView)
        addressBarContainer.addSubview(addressField)
        addressBarContainer.addSubview(toolbarActionsHostingView)
        addSubview(spaceHostingView)

        spaceHostingView.setContentHuggingPriority(.required, for: .horizontal)
        spaceHostingView.setContentCompressionResistancePriority(
            .defaultLow,
            for: .horizontal
        )
        spaceHostingView.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(12)
            make.centerY.equalToSuperview()
            make.width.lessThanOrEqualTo(Layout.spaceMenuMaximumWidth)
            make.height.equalTo(KioskToolbarStyle.controlHeight)
        }
        backButtonHostingView.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(Layout.trafficLightInset)
            make.centerY.equalToSuperview()
            make.size.equalTo(Layout.navigationButtonSize)
        }
        addressBarContainer.snp.makeConstraints { make in
            addressBarLeadingConstraint = make.leading.equalToSuperview()
                .offset(Layout.trafficLightInset)
                .constraint
            make.trailing.equalTo(spaceHostingView.snp.leading).offset(-8)
            make.centerY.equalToSuperview()
            make.height.equalTo(Layout.addressBarHeight)
        }
        profileHostingView.setContentHuggingPriority(.required, for: .horizontal)
        profileHostingView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        profileHostingView.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(Layout.addressBarAccessoryInset)
            make.centerY.equalToSuperview()
            make.height.equalTo(Layout.addressBarAccessoryHeight)
            make.width.lessThanOrEqualTo(138)
        }
        toolbarActionsHostingView.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(Layout.addressBarAccessoryInset)
            make.centerY.equalToSuperview()
            make.width.equalTo(Layout.toolbarActionsWidth)
            make.height.equalTo(Layout.addressBarAccessoryHeight)
        }
        addressField.setContentCompressionResistancePriority(
            .defaultLow - 1,
            for: .horizontal
        )
        addressField.snp.makeConstraints { make in
            make.leading.equalTo(profileHostingView.snp.trailing).offset(6)
            make.trailing.equalTo(toolbarActionsHostingView.snp.leading).offset(-6)
            make.top.bottom.equalToSuperview()
        }

        browserState.extensionManager.refreshExtensions()
    }

    private func updateAddressBarAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            addressBarContainer.layer?.backgroundColor = NSColor.controlBackgroundColor
                .withAlphaComponent(KioskToolbarStyle.controlBackgroundOpacity)
                .cgColor
            addressBarContainer.layer?.borderColor = NSColor.labelColor
                .withAlphaComponent(KioskToolbarStyle.borderColorOpacity)
                .cgColor
            addressBarHoverLayer.backgroundColor = NSColor.labelColor
                .withAlphaComponent(
                    isAddressBarHovered ? KioskToolbarStyle.hoverColorOpacity : 0
                )
                .cgColor
        }
    }

    private func displayAddressText(for url: String?) -> String {
        guard let url,
              !url.isEmpty,
              url != "about:blank",
              !url.isNTP else { return "" }
        return URLProcessor.displayName(
            for: URLProcessor.phiBrandEnsuredUrlString(url)
        )
    }
}

private struct KioskProfileMenu: View {
    @ObservedObject private var profileManager: ProfileManager
    let currentProfileId: String
    let canSwitch: Bool
    let showsPrivateIdentity: Bool
    let onSelect: (String) -> Void
    @State private var menuPresenter = KioskProfileMenuPresenter()

    init(
        currentProfileId: String,
        showsPrivateIdentity: Bool,
        canSwitch: Bool,
        profileManager: ProfileManager = .shared,
        onSelect: @escaping (String) -> Void
    ) {
        self.currentProfileId = currentProfileId
        self.canSwitch = canSwitch
        self.showsPrivateIdentity = showsPrivateIdentity
        self.profileManager = profileManager
        self.onSelect = onSelect
    }

    /// The glyph cropped out of the asset's padded 32-point canvas, so the
    /// label centers the visible icon against the name.
    private static let profileIcon: NSImage = {
        let source = NSImage(resource: .settingProfileIcon)
        let glyphRect = NSRect(x: 7, y: 9, width: 18, height: 15)
        let scale: CGFloat = 0.7
        let icon = NSImage(
            size: NSSize(width: glyphRect.width * scale, height: glyphRect.height * scale),
            flipped: false
        ) { rect in
            source.draw(in: rect, from: glyphRect, operation: .sourceOver, fraction: 1)
            return true
        }
        icon.isTemplate = true
        return icon
    }()

    private var currentProfileName: String {
        let name = profileManager.profile(for: currentProfileId)?.displayName ?? currentProfileId
        guard showsPrivateIdentity else { return name }
        if currentProfileId == SpaceManager.incognitoProfileId {
            return NSLocalizedString("spaces.builtIn.incognito.singleSpaceName", value: "Incognito", comment: "Built-in Incognito Space name when only one is open")
        }
        return String(format: NSLocalizedString(
            "kiosk.authentication.privateProfile", value: "%@ (Incognito)",
            comment: "Authentication toolbar - Name of the Profile used for a private sign-in"
        ), name)
    }

    var body: some View {
        Button {
            menuPresenter.anchorView?.showMenu()
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: Self.profileIcon)
                    .accessibilityHidden(true)
                Text(verbatim: currentProfileName)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
            KioskProfileMenuAnchor(
                profiles: profileManager.userAssignableProfiles,
                currentProfileId: currentProfileId,
                onSelect: onSelect,
                presenter: menuPresenter
            )
        }
        .accessibilityLabel(NSLocalizedString(
            "kiosk.toolbar.profileMenu.accessibilityLabel",
            value: "Switch Profile",
            comment: "Kiosk toolbar - Accessibility label for the current-profile menu"
        ))
        .disabled(!canSwitch)
        .accessibilityValue(Text(verbatim: currentProfileName))
        .onAppear {
            profileManager.refresh()
        }
    }
}

private final class KioskProfileMenuPresenter {
    weak var anchorView: KioskProfileMenuAnchorView?
}

private struct KioskProfileMenuAnchor: NSViewRepresentable {
    let profiles: [PhiBrowserProfile]
    let currentProfileId: String
    let onSelect: (String) -> Void
    let presenter: KioskProfileMenuPresenter

    func makeNSView(context: Context) -> KioskProfileMenuAnchorView {
        let view = KioskProfileMenuAnchorView()
        presenter.anchorView = view
        return view
    }

    func updateNSView(_ view: KioskProfileMenuAnchorView, context: Context) {
        view.profiles = profiles
        view.currentProfileId = currentProfileId
        view.onSelect = onSelect
    }
}

private final class KioskProfileMenuAnchorView: NSView {
    var profiles: [PhiBrowserProfile] = []
    var currentProfileId = ""
    var onSelect: ((String) -> Void)?

    func showMenu() {
        guard window != nil, !profiles.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for profile in profiles {
            let item = NSMenuItem(
                title: profile.displayName,
                action: #selector(selectProfile(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = profile.profileId
            let isCurrent = profile.profileId == currentProfileId
            item.state = isCurrent ? .on : .off
            item.isEnabled = !isCurrent
            menu.addItem(item)
        }
        let bottomLeading = NSPoint(
            x: bounds.minX,
            y: isFlipped ? bounds.maxY : bounds.minY
        )
        menu.popUp(positioning: nil, at: bottomLeading, in: self)
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let profileId = sender.representedObject as? String else { return }
        onSelect?(profileId)
    }
}

private struct KioskToolbarActions: View {
    let state: KioskBrowserState
    @State private var isExtensionPopoverShown = false
    @State private var copyButtonAnchorView: NSView?
    @State private var showCopyConfirmation = false

    var body: some View {
        HStack(spacing: 2) {
            HeaderExtensionMenuButton(
                extensionManager: state.extensionManager,
                browserState: state,
                isPopoverShown: $isExtensionPopoverShown,
                showsManagement: false
            )
            KioskCopyURLButtonView(
                state: state,
                showCopyConfirmation: $showCopyConfirmation,
                dismissTooltip: {
                    copyButtonAnchorView?.window?.customTooltipController
                        .dismissAll()
                }
            )
            .background(
                AddressBarAnchorView { view in
                    copyButtonAnchorView = view
                }
                .allowsHitTesting(false)
            )
            .customTooltip {
                KioskCopyURLTooltipContent(state: state)
            }
        }
        .frame(height: 24)
    }
}

/// Observes `SpaceManager` only while the tooltip is hosted, so Space changes
/// don't re-render the toolbar actions row.
private struct KioskCopyURLTooltipContent: View {
    let state: KioskBrowserState
    @ObservedObject private var spaceManager: SpaceManager = .shared

    var body: some View {
        CommandShortcutTooltipContent(
            title: NSLocalizedString(
                "browser.webContentAddressBar.copyURLTooltip",
                value: "Copy URL",
                comment: "Copy URL shortcut tooltip title"
            ),
            command: .PHI_COPY_URL
        )
        .kioskPrimarySpaceTheme(
            KioskSpaceMenuTargetResolver.primarySpaceTheme(
                for: state,
                preferredSpaceId: state.preferredSpaceId,
                in: spaceManager
            )
        )
    }
}

private extension View {
    /// Overrides the tooltip's theme with the Kiosk's primary Space theme;
    /// nil keeps the Kiosk window's fixed palette.
    @ViewBuilder
    func kioskPrimarySpaceTheme(_ theme: Theme?) -> some View {
        if let theme {
            environment(\.phiTheme, theme)
        } else {
            self
        }
    }
}

private struct KioskCopyURLButtonView: View {
    let state: KioskBrowserState
    @Binding var showCopyConfirmation: Bool
    let dismissTooltip: () -> Void

    @State private var isButtonHovering = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        let iconName = showCopyConfirmation ? "checkmark" : "link"
        let iconColor = showCopyConfirmation
            ? ThemedColor.textPrimary.swiftUIColor(
                theme: theme,
                appearance: appearance
            )
            : ThemedColor.textPrimary.swiftUIColor(
                theme: theme,
                appearance: appearance
            )

        Button {
            dismissTooltip()
            // The page in front of the toolbar: a presented peek's, not the
            // opener hidden behind the panel — as the Copy URL command
            // resolves it, so the button and ⌘⇧C agree.
            guard let urlString = state.addressBarCopyURLString(for: state.focusingTab) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urlString, forType: .string)
            showCopyConfirmation = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                showCopyConfirmation = false
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(.sidebarTabHovered))
                    .frame(width: 24, height: 24)
                    .opacity(isButtonHovering ? 1 : 0)

                Image(systemName: iconName)
                    .contentTransition(
                        .symbolEffect(.replace, options: .speed(3))
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(iconColor)
            }
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .accessibilityLabel(NSLocalizedString(
            "browser.webContentAddressBar.copyURLTooltip",
            value: "Copy URL",
            comment: "Copy URL shortcut tooltip title"
        ))
        .onHover { hovering in
            isButtonHovering = hovering
        }
        .animation(.easeInOut(duration: 0.15), value: isButtonHovering)
    }
}

enum KioskSpaceMenuTargetResolver {
    /// Spaces a Kiosk can hand its page to: none while incognito or with the
    /// Spaces feature turned off.
    @MainActor
    static func availableSpaces(for state: KioskBrowserState, in spaceManager: SpaceManager) -> [Space] {
        guard !state.isIncognito,
              PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue() else {
            return []
        }
        return spaceManager.spaces
    }

    /// Theme of the Space the toolbar's "Open in" action targets, or nil when
    /// there is none. The Kiosk window keeps a fixed palette; its toolbar
    /// tooltips take this theme instead so they match the Space they point at.
    @MainActor
    static func primarySpaceTheme(
        for state: KioskBrowserState,
        preferredSpaceId: String?,
        in spaceManager: SpaceManager
    ) -> Theme? {
        primarySpace(
            in: availableSpaces(for: state, in: spaceManager),
            preferredSpaceId: preferredSpaceId,
            activeSpaceId: spaceManager.activeSpaceId
        ).map { spaceManager.resolvedTheme(forSpaceId: $0.spaceId) }
    }

    static func primarySpace(
        in spaces: [Space],
        preferredSpaceId: String? = nil,
        activeSpaceId: String?
    ) -> Space? {
        if let preferredSpaceId,
           let preferredSpace = spaces.first(where: {
               $0.spaceId == preferredSpaceId
           }) {
            return preferredSpace
        }
        if let activeSpaceId,
           let activeSpace = spaces.first(where: {
               $0.spaceId == activeSpaceId
           }) {
            return activeSpace
        }
        return spaces.first(where: {
            $0.spaceId == SpaceManager.shared.currentDefaultSpaceId
        }) ?? spaces.first
    }
}

private struct KioskSpaceMenu: View {
    private enum Layout {
        static let height = KioskToolbarStyle.controlHeight
        static let iconSize: CGFloat = 14
        static let primaryActionPadding: CGFloat = 10
        static let menuButtonWidth: CGFloat = 24
    }

    @ObservedObject private var spaceManager: SpaceManager
    @State private var isPrimaryActionHovered = false
    @State private var isSpaceListHovered = false
    @State private var preferredSpaceId: String?
    let state: KioskBrowserState
    let onResolveMenuAnchor: (KioskSpaceMenuAnchorView) -> Void
    let onShowMenu: () -> Void
    let onSelect: (String) -> Void

    init(
        spaceManager: SpaceManager = .shared,
        state: KioskBrowserState,
        onResolveMenuAnchor: @escaping (KioskSpaceMenuAnchorView) -> Void,
        onShowMenu: @escaping () -> Void,
        onSelect: @escaping (String) -> Void
    ) {
        self.spaceManager = spaceManager
        self.state = state
        self.onResolveMenuAnchor = onResolveMenuAnchor
        self.onShowMenu = onShowMenu
        _preferredSpaceId = State(initialValue: state.preferredSpaceId)
        self.onSelect = onSelect
    }

    private var availableSpaces: [Space] {
        KioskSpaceMenuTargetResolver.availableSpaces(for: state, in: spaceManager)
    }

    private var primarySpace: Space? {
        KioskSpaceMenuTargetResolver.primarySpace(
            in: availableSpaces,
            preferredSpaceId: preferredSpaceId,
            activeSpaceId: spaceManager.activeSpaceId
        )
    }

    private var title: String {
        NSLocalizedString(
            "kiosk.toolbar.openInSpace",
            value: "Open in",
            comment: "Kiosk toolbar - Prefix before the active Space name in the primary open action"
        )
    }

    private var primaryActionTooltipTitle: String {
        guard let primarySpace else { return title }
        return "\(title) \(primarySpace.name)"
    }

    private var spaceListTitle: String {
        NSLocalizedString(
            "kiosk.toolbar.spaceList.accessibilityLabel",
            value: "Choose Space",
            comment: "Kiosk toolbar - Accessibility label and tooltip for the button that shows the Space list"
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: openInPrimarySpace) {
                Group {
                    if let primarySpace {
                        SpaceIconView(
                            storedValue: primarySpace.iconName,
                            size: Layout.iconSize,
                            symbolWeight: .medium,
                            tint: .primary
                        )
                        .fixedSize()
                    } else {
                        Text(title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.leading, Layout.primaryActionPadding)
                .padding(.trailing, Layout.primaryActionPadding - 2)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(
                KioskSpaceMenuSegmentButtonStyle(
                    isHovered: isPrimaryActionHovered
                )
            )
            .disabled(primarySpace == nil)
            .accessibilityLabel(primaryActionTooltipTitle)
            .onHover { isPrimaryActionHovered = $0 }
            .customTooltip {
                CommandShortcutTooltipContent(
                    title: primaryActionTooltipTitle,
                    command: .PHI_KIOSK_OPEN_IN_SPACE
                )
                .kioskPrimarySpaceTheme(primarySpace.map { spaceManager.resolvedTheme(forSpaceId: $0.spaceId) })
            }

            Divider()
                .frame(height: 14)

            Button(action: onShowMenu) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(
                        width: Layout.menuButtonWidth,
                        height: Layout.height
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(
                KioskSpaceMenuSegmentButtonStyle(
                    isHovered: isSpaceListHovered
                )
            )
            .disabled(availableSpaces.isEmpty)
            .accessibilityLabel(spaceListTitle)
            .customTooltip {
                CommandShortcutTooltipContent(
                    title: spaceListTitle,
                    command: .PHI_KIOSK_CHOOSE_SPACE
                )
                .kioskPrimarySpaceTheme(primarySpace.map { spaceManager.resolvedTheme(forSpaceId: $0.spaceId) })
            }
            .onHover { isSpaceListHovered = $0 }
            .background {
                KioskSpaceMenuAnchor(
                    spaces: availableSpaces,
                    primarySpaceId: primarySpace?.spaceId,
                    onSelect: onSelect,
                    onResolve: onResolveMenuAnchor
                )
            }
        }
        .frame(height: Layout.height)
        .background {
            Capsule()
                .fill(
                    Color(nsColor: .controlBackgroundColor)
                        .opacity(KioskToolbarStyle.controlBackgroundOpacity)
                )
        }
        .overlay {
            Capsule()
                .strokeBorder(
                    Color.primary.opacity(KioskToolbarStyle.borderColorOpacity),
                    lineWidth: KioskToolbarStyle.borderWidth
                )
        }
        .clipShape(Capsule())
        .onReceive(state.$preferredSpaceId.receive(on: DispatchQueue.main)) {
            preferredSpaceId = $0
        }
    }

    private func openInPrimarySpace() {
        guard let primarySpace else { return }
        select(primarySpace)
    }

    private func select(_ space: Space) {
        guard SpaceManager.shared.acceptsStoreAction(from: space.storeIdentifier) else { return }
        onSelect(space.spaceId)
    }
}

/// Shares the dropdown's native anchor between mouse and keyboard opening.
private struct KioskSpaceMenuAnchor: NSViewRepresentable {
    let spaces: [Space]
    let primarySpaceId: String?
    let onSelect: (String) -> Void
    let onResolve: (KioskSpaceMenuAnchorView) -> Void

    func makeNSView(context: Context) -> KioskSpaceMenuAnchorView {
        let view = KioskSpaceMenuAnchorView()
        onResolve(view)
        return view
    }

    func updateNSView(_ view: KioskSpaceMenuAnchorView, context: Context) {
        view.spaces = spaces
        view.primarySpaceId = primarySpaceId
        view.onSelect = onSelect
    }
}

private final class KioskSpaceMenuAnchorView: NSView {
    var spaces: [Space] = []
    var primarySpaceId: String?
    var onSelect: ((String) -> Void)?
    private var isShowingMenu = false

    func showMenu() {
        guard window != nil, !spaces.isEmpty, !isShowingMenu else { return }
        let menu = NSMenu()
        for space in spaces {
            let item = NSMenuItem(
                title: space.name,
                action: #selector(selectSpace(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = space
            item.image = SpaceIconView.menuImage(for: space.iconName, size: 12)
            item.state = space.spaceId == primarySpaceId ? .on : .off
            menu.addItem(item)
        }
        window?.customTooltipController.dismissAll()
        isShowingMenu = true
        defer { isShowingMenu = false }
        let bottomLeading = NSPoint(
            x: bounds.minX,
            y: isFlipped ? bounds.maxY : bounds.minY
        )
        menu.popUp(positioning: nil, at: bottomLeading, in: self)
    }

    @objc private func selectSpace(_ sender: NSMenuItem) {
        guard let space = sender.representedObject as? Space,
              SpaceManager.shared.acceptsStoreAction(from: space.storeIdentifier) else { return }
        onSelect?(space.spaceId)
    }
}

private struct KioskSpaceMenuSegmentButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Color.primary.opacity(
                    configuration.isPressed
                        ? 0.10
                        : isHovered ? KioskToolbarStyle.hoverColorOpacity : 0
                )
            )
    }
}
