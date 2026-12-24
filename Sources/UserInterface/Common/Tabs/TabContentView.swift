// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import Combine
import AppKit
import Lottie

// MARK: - Atomic Components

enum TabCornerBadgeMetrics {
    static let visualSize: CGFloat = 12
    static let overhang: CGFloat = 2
    static let discardedOutlineInset: CGFloat = 1
    static let discardedOutlineLineWidth: CGFloat = 1

    /// Insets the circle around the rounded-square favicon's circumradius
    /// to leave room for the adjacent open indicator.
    static func discardedOutlineSize(
        for faviconSize: CGFloat,
        cornerRadius: CGFloat
    ) -> CGFloat {
        let normalizedCornerRadius = min(max(cornerRadius, 0), faviconSize / 2)
        let cornerCenterOffset = faviconSize / 2 - normalizedCornerRadius
        let faviconCircumradius = hypot(cornerCenterOffset, cornerCenterOffset)
            + normalizedCornerRadius
        let outlineRadius = faviconCircumradius
            - discardedOutlineInset
            + discardedOutlineLineWidth / 2

        return ceil(outlineRadius * 2)
    }
}

enum TabFaviconPresentation {
    static func showsDashedOutline(
        isDiscarded: Bool,
        isUnloaded: Bool,
        dimmingEnabled: Bool = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.loadValue()
    ) -> Bool {
        dimmingEnabled && (isDiscarded || isUnloaded)
    }

    static func scale(
        isDiscarded: Bool,
        isUnloaded: Bool,
        dimmingEnabled: Bool = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.loadValue()
    ) -> CGFloat {
        showsDashedOutline(
            isDiscarded: isDiscarded,
            isUnloaded: isUnloaded,
            dimmingEnabled: dimmingEnabled
        ) ? 0.8 : 1
    }

    static let reclaimedOpacity: CGFloat = 0.3

    static var dimmingEnabledPublisher: AnyPublisher<Bool, Never> {
        PhiPreferences.GeneralSettings.showUnloadedTabIndicators.sharedValuePublisher
    }

    static func opacity(
        isDiscarded: Bool,
        isUnloaded: Bool,
        dimmingEnabled: Bool = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.loadValue()
    ) -> CGFloat {
        dimmingEnabled && (isDiscarded || isUnloaded) ? reclaimedOpacity : 1
    }

    static func showsOpenIndicator(isOpened: Bool, isActive: Bool) -> Bool {
        isOpened && !isActive
    }
}

/// Keeps the favicon slot stable while scaling only its image and rounded corners.
final class TabFaviconImageView: NSView {
    private let imageView = NSImageView()
    var cornerRadius: CGFloat {
        didSet { needsLayout = true }
    }
    private var imageScale: CGFloat = 1
    private var scaleSubscription: AnyCancellable?

    var image: NSImage? {
        get { imageView.image }
        set { imageView.image = newValue }
    }

    init(model: TabStatusModel, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerCurve = .continuous
        imageView.layer?.masksToBounds = true
        addSubview(imageView)
        imageScale = TabFaviconPresentation.scale(
            isDiscarded: model.isDiscarded,
            isUnloaded: model.isUnloaded
        )

        scaleSubscription = Publishers.CombineLatest3(
            model.$isDiscarded,
            model.$isUnloaded,
            TabFaviconPresentation.dimmingEnabledPublisher
        )
        .map { isDiscarded, isUnloaded, dimmingEnabled in
            TabFaviconPresentation.scale(
                isDiscarded: isDiscarded,
                isUnloaded: isUnloaded,
                dimmingEnabled: dimmingEnabled
            )
        }
        .removeDuplicates()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] scale in
            self?.imageScale = scale
            self?.needsLayout = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds.insetBy(
            dx: bounds.width * (1 - imageScale) / 2,
            dy: bounds.height * (1 - imageScale) / 2
        )
        imageView.layer?.cornerRadius = cornerRadius * imageScale
    }
}

enum TabOpenIndicatorMetrics {
    static let diameter: CGFloat = 2
    static let pinnedSpacing: CGFloat = 3
    static let comfortablePinnedSpacing: CGFloat = 2
    static let bookmarkSpacing: CGFloat = 2
}

/// Every use gives the decoration its frame, so it measures neither its
/// content's size nor safe-area insets: a window resize would otherwise redo
/// both for each tab's decorations on every step.
final class TabDecorativeHostingView: ThemedHostingView {
    override init<Content: View>(rootView content: Content, themeSource: ThemeStateProvider? = nil) {
        super.init(rootView: content, themeSource: themeSource)
        sizingOptions = []
    }

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }

    override var safeAreaRect: NSRect { bounds }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct TabCornerBadgeView: View {
    @ObservedObject var model: TabStatusModel
    var isSuppressed = false

    var body: some View {
        TabCornerBadgeVisual(
            status: isSuppressed ? nil : model.cornerBadgeStatus
        )
    }
}

/// One corner badge for a split: every pane's status model feeds it and the
/// pane with the highest-priority status wins, so the visual matches the
/// single-tab badge for whichever pane currently has the strongest status.
struct MergedTabCornerBadgeView: View {
    /// The panes' status models, two to four.
    let models: [TabStatusModel]
    var isSuppressed = false

    var body: some View {
        MergedTabCornerBadgeContent(
            aggregate: MergedTabStatusAggregate(models: models),
            isSuppressed: isSuppressed
        )
        // A different set of panes starts a fresh aggregate.
        .id(models.map { ObjectIdentifier($0) })
    }
}

/// Re-publishes every pane model's change as one, so the merged badge
/// re-resolves its winner whenever any pane's status moves.
@MainActor
final class MergedTabStatusAggregate: ObservableObject {
    let models: [TabStatusModel]
    private var cancellables = Set<AnyCancellable>()

    init(models: [TabStatusModel]) {
        self.models = models
        for model in models {
            model.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }

    /// The status to show, or nil when no pane has one.
    var winningStatus: TabCornerBadgeStatus? {
        TabCornerBadgeStatus.highestPriority(models.map(\.cornerBadgeStatus))
    }
}

private struct MergedTabCornerBadgeContent: View {
    @StateObject var aggregate: MergedTabStatusAggregate
    var isSuppressed = false

    var body: some View {
        TabCornerBadgeVisual(status: isSuppressed ? nil : aggregate.winningStatus)
    }
}

private struct TabCornerBadgeVisual: View {
    let status: TabCornerBadgeStatus?

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        Group {
            if let status {
                badge(for: status)
            }
        }
        .frame(width: TabCornerBadgeMetrics.visualSize,
               height: TabCornerBadgeMetrics.visualSize)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func badge(for status: TabCornerBadgeStatus) -> some View {
        switch status {
        case .agent:
            lottieBadge(named: "agent", fallbackSystemName: "sparkle")
        case .inputting:
            lottieBadge(named: "inputting", fallbackSystemName: "ellipsis")
        case .chat:
            lottieBadge(
                named: "inputting",
                fallbackSystemName: "ellipsis",
                playbackMode: .paused(at: .progress(0))
            )
        }
    }

    @ViewBuilder
    private func lottieBadge(
        named name: String,
        fallbackSystemName: String,
        playbackMode: LottiePlaybackMode = .playing(
            .fromProgress(0, toProgress: 1, loopMode: .loop)
        )
    ) -> some View {
        if let animation = LottieAnimation.named(
            name,
            bundle: .main,
            subdirectory: "LottieFiles"
        ) {
            LottieView(animation: animation)
                .configuration(LottieConfiguration(renderingEngine: .mainThread))
                .playbackMode(playbackMode)
                .configure { animationView in
                    animationView.setValueProvider(
                        ColorValueProvider(badgeColor.lottieColor),
                        keypath: AnimationKeypath(keypath: "**.Color")
                    )
                }
                .id("\(name)-\(theme.id)-\(appearance.description)")
        } else {
            Image(systemName: fallbackSystemName)
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color(nsColor: badgeColor))
        }
    }

    private var badgeColor: NSColor {
        BookmarkFolderIcon.strokeColor(theme: theme, appearance: appearance)
    }
}

struct TabDiscardedFaviconOutline: View {
    @AppStorage(PhiPreferences.GeneralSettings.showUnloadedTabIndicators.rawValue)
    private var showUnloadedTabIndicators = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.interfaceTextSizeKey)
    private var interfaceTextSize: InterfaceTextSize = .standard
    @AppStorage(Tinker.Key.sidebarTextSize.rawValue)
    private var sidebarTitleSize: Int?
    @ObservedObject var model: TabStatusModel
    let faviconSize: CGFloat
    let faviconCornerRadius: CGFloat
    /// Treats `faviconSize` and `faviconCornerRadius` as base values that
    /// scale with the sidebar text size.
    var scalesWithTextSize = false

    private var outlineSize: CGFloat {
        let textSize = sidebarTitleSize.map(InterfaceTextSize.init(titleSize:)) ?? interfaceTextSize
        let scale = scalesWithTextSize ? textSize.faviconSize(faviconSize) / faviconSize : 1
        return TabCornerBadgeMetrics.discardedOutlineSize(
            for: faviconSize * scale,
            cornerRadius: faviconCornerRadius * scale
        )
    }

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    private var strokeColor: NSColor {
        appearance.isLight
            ? BookmarkFolderIcon.strokeColor(theme: theme, appearance: appearance)
                .withAlphaComponent(0.13)
            : NSColor.white.withAlphaComponent(0.06)
    }

    var body: some View {
        if TabFaviconPresentation.showsDashedOutline(
            isDiscarded: model.isDiscarded,
            isUnloaded: model.isUnloaded,
            dimmingEnabled: showUnloadedTabIndicators
        ) {
            Circle()
                .stroke(
                    Color(nsColor: strokeColor),
                    style: StrokeStyle(
                        lineWidth: TabCornerBadgeMetrics.discardedOutlineLineWidth,
                        lineCap: .round,
                        dash: [3, 3]
                    )
                )
                .frame(width: outlineSize, height: outlineSize)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct TabOpenIndicatorView: View {
    @AppStorage(PhiPreferences.GeneralSettings.showOpenTabIndicators.rawValue)
    private var showOpenTabIndicators = PhiPreferences.GeneralSettings.showOpenTabIndicators.defaultValue

    @Environment(\.phiAppearance) private var appearance

    var body: some View {
        Circle()
            .fill(appearance.isLight ? Color.black : Color.white)
            .frame(
                width: TabOpenIndicatorMetrics.diameter,
                height: TabOpenIndicatorMetrics.diameter
            )
            .opacity(showOpenTabIndicators ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct UnifiedTabTitleView: View {
    let viewModel: TabViewModel

    var body: some View {
        UnifiedTabTitleTextView(
            displayTitle: viewModel.displayTitle,
            isShimmering: viewModel.isShimmering,
            isPressed: viewModel.isPressed
        )
    }
}

struct UnifiedTabTitleTextView: View {
    let displayTitle: String
    let isShimmering: Bool
    let isPressed: Bool

    @AppStorage(PhiPreferences.GeneralSettings.interfaceTextSizeKey)
    private var textSize: InterfaceTextSize = .standard

    private static let fadeWidth: CGFloat = 24

    var body: some View {
        titleContent
            .frame(height: textSize.lineHeight(InterfaceTextSize.Base.Font.title))
            .frame(maxWidth: .infinity, alignment: .leading)
            .tabTitleShimmer(
                active: isShimmering,
                gradient: Gradient(colors: [
                    .black,
                    .black.opacity(0.1),
                    .black
                ]),
                bandSize: 0.5
            )
            .mask(
                TabTitleTrailingFadeMask(
                    fadeWidth: Self.fadeWidth
                )
            )
            .scaleEffect(isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.1), value: isPressed)
            .ignoresSafeArea()
    }

    private var titleContent: some View {
        GeometryReader { proxy in
            titleText
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
                .clipped()
        }
    }

    private var titleText: some View {
        Text(displayTitle)
            .font(.system(size: textSize.fontSize(InterfaceTextSize.Base.Font.title)))
            .lineLimit(1)
            .transaction { transaction in
                transaction.animation = nil
            }
    }
}

private struct TabTitleTrailingFadeMask: View {
    let fadeWidth: CGFloat

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                Rectangle().fill(.black)
                LinearGradient(
                    colors: [.black, .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: min(fadeWidth, proxy.size.width))
            }
        }
    }
}

private extension View {
    func tabTitleShimmer(
        active: Bool,
        gradient: Gradient,
        bandSize: CGFloat
    ) -> some View {
        modifier(
            TabTitleShimmerModifier(active: active, gradient: gradient, bandSize: bandSize)
        )
    }
}

private struct TabTitleShimmerModifier: ViewModifier {
    let active: Bool
    let gradient: Gradient
    let bandSize: CGFloat

    func body(content: Content) -> some View {
        content.mask {
            TabTitleShimmerMask(active: active, gradient: gradient, bandSize: bandSize)
        }
    }
}

private struct TabTitleShimmerMask: View {
    let active: Bool
    let gradient: Gradient
    let bandSize: CGFloat

    @Environment(\.layoutDirection) private var layoutDirection

    private let duration: TimeInterval = 1.5

    var body: some View {
        if active {
            TimelineView(.animation) { context in
                LinearGradient(
                    gradient: gradient,
                    startPoint: startPoint(at: context.date),
                    endPoint: endPoint(at: context.date)
                )
            }
        } else {
            Rectangle().fill(.black)
        }
    }

    private func startPoint(at date: Date) -> UnitPoint {
        let phase = phase(at: date)
        let min = 0 - bandSize
        let x = min + (1 - min) * phase

        if layoutDirection == .rightToLeft {
            return UnitPoint(x: 1 - x, y: min)
        }
        return UnitPoint(x: x, y: min)
    }

    private func endPoint(at date: Date) -> UnitPoint {
        let phase = phase(at: date)
        let max = 1 + bandSize
        let x = max * phase

        if layoutDirection == .rightToLeft {
            return UnitPoint(x: 1 - x, y: max)
        }
        return UnitPoint(x: x, y: max)
    }

    private func phase(at date: Date) -> CGFloat {
        let elapsed = date.timeIntervalSinceReferenceDate
        let normalized = elapsed.truncatingRemainder(dividingBy: duration) / duration
        return CGFloat(normalized)
    }
}

/// Size of the favicon image a tab strip cell shows in each favicon slot.
final class TabFaviconSlot: ObservableObject {
    @Published var imageSize = TabStripMetrics.Content.baseFaviconImageSize
}

struct UnifiedTabFaviconView: View {
    let viewModel: TabViewModel
    @AppStorage(PhiPreferences.GeneralSettings.showUnloadedTabIndicators.rawValue)
    private var showUnloadedTabIndicators = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.defaultValue
    @ObservedObject private var statusModel: TabStatusModel
    @Environment(\.phiAppearance) private var phiAppearance

    @ObservedObject private var slot: TabFaviconSlot

    private static let cornerRadiusToSizeRatio: CGFloat = 3 / 14

    init(viewModel: TabViewModel, slot: TabFaviconSlot = TabFaviconSlot()) {
        self.viewModel = viewModel
        _statusModel = ObservedObject(wrappedValue: viewModel.status)
        _slot = ObservedObject(wrappedValue: slot)
    }

    var body: some View {
        favicon(size: slot.imageSize)
            .ignoresSafeArea()
    }

    private func favicon(size: CGFloat) -> some View {
        let cornerRadius = size * Self.cornerRadiusToSizeRatio
        return Group {
            if let icon = viewModel.customIcon,
               let selection = IconPickerSelection.fromStorageValue(icon) {
                IconPickerSelectionView(selection: selection, size: size)
            } else if let liveFaviconImage = viewModel.liveFaviconImage {
                Image(nsImage: liveFaviconImage)
                    .resizable()
                    .scaledToFit()
            } else if let profileFaviconImage = viewModel.profileFaviconImage {
                Image(nsImage: profileFaviconImage)
                    .resizable()
                    .scaledToFit()
            } else {
                Image.favicon(for: viewModel.faviconLoadURL ?? viewModel.url, configuration: .init(cornerRadius: cornerRadius))
                    .id(viewModel.faviconRevision)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .scaleEffect(TabFaviconPresentation.scale(
            isDiscarded: statusModel.isDiscarded,
            isUnloaded: statusModel.isUnloaded,
            dimmingEnabled: showUnloadedTabIndicators
        ))
        .overlay {
            TabDiscardedFaviconOutline(
                model: viewModel.status,
                faviconSize: size,
                faviconCornerRadius: cornerRadius
            )
        }
        .overlay(alignment: .topTrailing) {
            if !viewModel.hidesRecordingBadge {
                UnifiedTabFaviconCaptureBadgesView(viewModel: viewModel)
                    .offset(
                        x: TabCaptureBadgeMetrics.topTrailingOffset.width,
                        y: TabCaptureBadgeMetrics.topTrailingOffset.height
                    )
            }
        }
        .scaleEffect(viewModel.isPressed ? 0.985 : 1.0)
        .animation(.easeOut(duration: 0.1), value: viewModel.isPressed)
    }
}

struct UnifiedTabCloseButton: View {
    var systemImage = "xmark"
    /// Lets the button narrow below 24 points with its host, for a split
    /// pane too narrow for the full button.
    var shrinksToFit = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .frame(minWidth: shrinksToFit ? 0 : 24, idealWidth: 24, maxWidth: 24)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .themedFill(.hover)
                .opacity(isHovered ? 1 : 0)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .ignoresSafeArea()
    }
}

struct UnifiedTabMuteButton: View {
    let viewModel: TabViewModel
    @State private var isHovered = false

    private var isMuteInteractive: Bool {
        !viewModel.isHorizontalCompactMode || viewModel.isActive
    }

    var body: some View {
        Button {
            viewModel.onToggleMute?()
        } label: {
            Image(viewModel.isMuted ? .speakerMute : .speakerWave)
                .renderingMode(.template)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .themedFill(.hover)
                .opacity(isHovered ? 1 : 0)
        )
//        .help(viewModel.isMuted ?
//                NSLocalizedString("Unmute", comment: "Tab mute button tooltip - unmute") :
//                NSLocalizedString("Mute", comment: "Tab mute button tooltip - mute")
//        )
        .onHover { hovering in
            isHovered = hovering
        }
        .allowsHitTesting(isMuteInteractive)
        .onHover { hovering in
            guard isMuteInteractive else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .ignoresSafeArea()
    }
}

/// Standalone mute toggle used by the split-pair sidebar cell. Mirrors
/// `UnifiedTabMuteButton`'s appearance but is parameter-driven so the
/// merged cell can drive two of them without running a full TabViewModel
/// per pane.
struct SplitPaneMuteButton: View {
    let isMuted: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(isMuted ? .speakerMute : .speakerWave)
                .renderingMode(.template)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .themedFill(.hover)
                .opacity(isHovered ? 1 : 0)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .ignoresSafeArea()
    }
}

/// Shown left of the close button on a hovered tab while a tab share runs:
/// shares this tab instead, keeping the same share running.
struct UnifiedTabShareInsteadButton: View {
    let offer: BrowserTabSharingState.ShareInsteadOffer
    let action: () -> Void
    @State private var isHovered = false

    static var title: String {
        NSLocalizedString(
            "tabs.screenShare.shareThisTabInstead",
            value: "Share this tab instead",
            comment: "Tab row button - Tooltip and accessibility label on a hovered tab while another tab is being shared; switches the share to this tab"
        )
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "rectangle.2.swap")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .themedFill(.hover)
                .opacity(isHovered ? 1 : 0)
        )
        .help(Self.title)
        .accessibilityLabel(Self.title)
        .id(offer)
        .onHover { hovering in
            isHovered = hovering
        }
        .ignoresSafeArea()
    }
}

enum TabCaptureBadgeMetrics {
    static let recordingDotSize: CGFloat = 8
    static let sharePillSize: CGFloat = 11
    static let sharedOutlineExpansion: CGFloat = 2.5
    static let sharedOutlineLineWidth: CGFloat = 2
    static let topTrailingOffset = CGSize(width: 4, height: -4)
    static let bottomTrailingOffset = CGSize(width: 3, height: 3)
    /// Inset of a pinned split's capture dot from the cell's bottom-trailing corner.
    static let pinnedSplitCornerInset: CGFloat = 4
}

/// Yellow outline on tabs whose content is mirrored to a remote capture.
struct TabBeingSharedFaviconOutline: View {
    let faviconSize: CGFloat
    let faviconCornerRadius: CGFloat
    @State private var isAnimating = false

    var body: some View {
        RoundedRectangle(cornerRadius: faviconCornerRadius + 1, style: .continuous)
            .strokeBorder(
                Color.yellow.opacity(isAnimating ? 0.55 : 0.95),
                lineWidth: TabCaptureBadgeMetrics.sharedOutlineLineWidth
            )
            .frame(
                width: faviconSize + TabCaptureBadgeMetrics.sharedOutlineExpansion * 2,
                height: faviconSize + TabCaptureBadgeMetrics.sharedOutlineExpansion * 2
            )
            .animation(
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    ? nil
                    : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                value: isAnimating
            )
            .onAppear {
                isAnimating = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
            .help(NSLocalizedString(
                "tabs.captureBadge.beingShared",
                value: "Others can see this tab while you share.",
                comment: "Tab favicon badge - Tooltip when this tab's content is mirrored to a remote screen share"
            ))
    }
}

/// Yellow outline around a sidebar tab row or tab strip item while its content
/// is mirrored to a remote screen share (#259).
struct TabBeingSharedRowOutline: View {
    var cornerRadius: CGFloat = 8
    @State private var isAnimating = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                Color.yellow.opacity(isAnimating ? 0.55 : 0.95),
                lineWidth: TabCaptureBadgeMetrics.sharedOutlineLineWidth
            )
            .animation(
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    ? nil
                    : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                value: isAnimating
            )
            .onAppear {
                isAnimating = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
            .allowsHitTesting(false)
            .help(NSLocalizedString(
                "tabs.captureBadge.beingShared",
                value: "Others can see this tab while you share.",
                comment: "Tab row outline - Tooltip when this tab's content is mirrored to a remote screen share"
            ))
    }
}

/// Pulsing dot on a tab's favicon: red while the tab uses the microphone or
/// camera, yellow while it is shared, alternating between the two for both.
struct UnifiedTabRecordingIcon: View {
    var isCapturingMedia = true
    var isBeingShared = false

    private enum Phase {
        case red, redDim, yellow, yellowDim

        var redOpacity: Double {
            switch self {
            case .red: 1
            case .redDim: 0.2
            case .yellow, .yellowDim: 0
            }
        }

        var yellowOpacity: Double {
            switch self {
            case .yellow: 1
            case .yellowDim: 0.2
            case .red, .redDim: 0
            }
        }
    }

    private var phases: [Phase] {
        switch (isCapturingMedia, isBeingShared) {
        case (true, true): [.red, .redDim, .yellow, .yellowDim]
        case (false, true): [.yellow, .yellowDim]
        default: [.red, .redDim]
        }
    }

    private var helpText: String {
        let recording = NSLocalizedString(
            "tabs.captureBadge.microphoneOrCamera",
            value: "This tab is using the microphone or camera.",
            comment: "Tab favicon badge - Tooltip on the red recording dot for microphone or camera capture"
        )
        let shared = NSLocalizedString(
            "tabs.captureBadge.beingShared",
            value: "Others can see this tab while you share.",
            comment: "Tab favicon badge - Tooltip when this tab's content is mirrored to a remote screen share"
        )
        switch (isCapturingMedia, isBeingShared) {
        case (true, true): return recording + "\n" + shared
        case (false, true): return shared
        default: return recording
        }
    }

    var body: some View {
        let iconSize = TabCaptureBadgeMetrics.recordingDotSize
        Circle()
            .fill(.white)
            .frame(width: iconSize, height: iconSize)
            .overlay {
                PhaseAnimator(phases) { phase in
                    ZStack {
                        Circle().fill(Color.red).opacity(phase.redOpacity)
                        Circle().fill(Color.yellow).opacity(phase.yellowOpacity)
                    }
                    .frame(width: iconSize - 2, height: iconSize - 2)
                } animation: { _ in
                    .easeInOut(duration: 1)
                }
                .id(phases)
            }
            .help(helpText)
    }
}

/// Tab that is presenting screen content to a call or other capture consumer.
struct UnifiedTabPresentingScreenShareIcon: View {
    private let pillSize = TabCaptureBadgeMetrics.sharePillSize
    @State private var isAnimating = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.yellow)
            Circle()
                .strokeBorder(.white.opacity(0.95), lineWidth: 1)
            Image(systemName: "arrow.up.forward")
                .font(.system(size: pillSize * 0.45, weight: .black))
                .foregroundStyle(.black.opacity(0.82))
        }
        .frame(width: pillSize, height: pillSize)
        .shadow(color: .black.opacity(0.35), radius: 0.5, x: 0, y: 0.5)
        .opacity(isAnimating ? 0.65 : 1.0)
        .animation(
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? nil
                : .easeInOut(duration: 1.1).repeatForever(autoreverses: true),
            value: isAnimating
        )
        .onAppear {
            isAnimating = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        .help(NSLocalizedString(
            "tabs.captureBadge.presentingScreenShare",
            value: "This tab is sharing screen content.",
            comment: "Tab favicon badge - Tooltip when this tab is the presenter in a screen share session"
        ))
    }
}

struct UnifiedTabFaviconCaptureCornerBadges: View {
    let isCapturingMedia: Bool
    var isBeingShared = false

    var body: some View {
        if isCapturingMedia || isBeingShared {
            UnifiedTabRecordingIcon(isCapturingMedia: isCapturingMedia, isBeingShared: isBeingShared)
        }
    }
}

struct UnifiedTabFaviconCaptureBadgesView: View {
    let viewModel: TabViewModel

    var body: some View {
        UnifiedTabFaviconCaptureCornerBadges(
            isCapturingMedia: viewModel.isCapturingMedia,
            isBeingShared: viewModel.isBeingSharedRemotely
        )
    }
}

struct UnifiedTabFaviconCaptureBadgesViewFromTab: View {
    let isCapturingMedia: Bool
    let isPresentingScreenShare: Bool
    let isBeingSharedRemotely: Bool
    let faviconSize: CGFloat
    let faviconCornerRadius: CGFloat

    init(
        isCapturingMedia: Bool,
        isPresentingScreenShare: Bool,
        isBeingSharedRemotely: Bool,
        faviconSize: CGFloat = 16,
        faviconCornerRadius: CGFloat = 3
    ) {
        self.isCapturingMedia = isCapturingMedia
        self.isPresentingScreenShare = isPresentingScreenShare
        self.isBeingSharedRemotely = isBeingSharedRemotely
        self.faviconSize = faviconSize
        self.faviconCornerRadius = faviconCornerRadius
    }

    var body: some View {
        if isCapturingMedia {
            UnifiedTabFaviconCaptureCornerBadges(isCapturingMedia: true)
        }
    }
}

/// One strip icon for the capture state of every tab in `viewModels`: the
/// centred icon of a compact tab, or the corner dot of a pinned split.
struct UnifiedTabCaptureCenterIndicator: View {
    let viewModels: [TabViewModel]

    var body: some View {
        UnifiedTabFaviconCaptureCornerBadges(
            isCapturingMedia: viewModels.contains { $0.isCapturingMedia },
            isBeingShared: viewModels.contains { $0.isBeingSharedRemotely }
        )
    }
}

/// Hosts a `UnifiedTabRecordingIcon` only while the host is shown.
///
/// SwiftUI keeps driving the icon's `repeatForever` pulse inside a hidden
/// `NSHostingView`, so a tab cell that only hid its badge re-rendered it on
/// every frame for as long as the cell lived. Cells keep this host in their
/// tree and toggle `isHidden` as before; the host drops the icon on hide and
/// builds a fresh one on show, which also restarts the pulse. A hidden
/// ancestor (a dragged item, a covering overlay) counts as hidden too. The
/// host owns `rootView`: callers set `isHidden`, never `rootView`.
final class TabRecordingIconHostingView: ZeroSafeAreaHostingView<AnyView> {
    private var makeIcon: () -> AnyView = { AnyView(EmptyView()) }
    private var showsIcon = false

    convenience init(makeIcon: @escaping () -> AnyView) {
        self.init(rootView: AnyView(EmptyView()))
        self.makeIcon = makeIcon
        isHidden = true
    }

    override var isHidden: Bool {
        didSet { updateIcon() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateIcon()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateIcon()
    }

    private func updateIcon() {
        let showsIcon = !isHiddenOrHasHiddenAncestor
        guard showsIcon != self.showsIcon else { return }
        self.showsIcon = showsIcon
        rootView = showsIcon ? makeIcon() : AnyView(EmptyView())
    }
}

extension TabRecordingIconHostingView {
    /// A host whose dot shows the combined capture state of `tabs()`.
    static func combiningCaptureState(of tabs: @escaping () -> [Tab]) -> TabRecordingIconHostingView {
        TabRecordingIconHostingView {
            let tabs = tabs()
            return AnyView(UnifiedTabFaviconCaptureCornerBadges(
                isCapturingMedia: tabs.contains(where: \.isCapturingMedia),
                isBeingShared: tabs.contains(where: \.isBeingSharedRemotely)
            ))
        }
    }

    /// Whether any of `tabs` captures or is shared, now and whenever their
    /// capture flags change.
    static func captureStatePublisher(of tabs: [Tab]) -> AnyPublisher<Bool, Never> {
        Publishers.MergeMany(tabs.map { tab in
            Publishers.CombineLatest3(tab.$isCapturingAudio, tab.$isCapturingVideo, tab.$isBeingMirrored)
                .removeDuplicates { $0 == $1 }
                .map { _ in () }
        })
        .receive(on: DispatchQueue.main)
        .map { tabs.contains { $0.isCapturingMedia || $0.isBeingSharedRemotely } }
        .eraseToAnyPublisher()
    }

    /// Hiding first rebuilds the dot for the current capture flags.
    func showCaptureState(_ isCapturing: Bool) {
        isHidden = true
        isHidden = !isCapturing
    }
}
