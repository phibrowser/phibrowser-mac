// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

private struct SpaceThemeEditorGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active

        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct ThemeEditorControlBoundsKey: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

/// Transparent dot grid matching the Zen picker; handles carry the colors.
enum ThemeEditorPaletteRenderer {
    static func image(appearance: Appearance, pixelSize: Int = 512) -> CGImage? {
        guard pixelSize > 0 else { return nil }
        // Match Zen's transparent six-point grid. Only dots are painted;
        // the editor's existing glass supplies the material underneath.
        var pixels = [UInt16](repeating: 0, count: pixelSize * pixelSize * 4)
        let scale = Double(pixelSize) / Double(SpaceThemeEditorView.colorFieldSize)
        let spacing = 6 * scale
        let radius = scale
        for y in 0..<pixelSize {
            for x in 0..<pixelSize {
                let dx = (Double(x) + 0.5).truncatingRemainder(dividingBy: spacing) - spacing / 2
                let dy = (Double(y) + 0.5).truncatingRemainder(dividingBy: spacing) - spacing / 2
                let coverage = min(max(radius + 0.5 - hypot(dx, dy), 0), 1)
                let alpha = UInt16((coverage * (appearance.isDark ? 0.05 : 0.10) * 65535).rounded())
                let offset = (y * pixelSize + x) * 4
                pixels[offset] = appearance.isDark ? alpha : 0
                pixels[offset + 1] = appearance.isDark ? alpha : 0
                pixels[offset + 2] = appearance.isDark ? alpha : 0
                pixels[offset + 3] = alpha
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard let image = CGImage(
            width: pixelSize, height: pixelSize, bitsPerComponent: 16, bitsPerPixel: 64,
            bytesPerRow: pixelSize * 8, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                .union(.byteOrder16Little),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ) else { return nil }

        return image
    }

    /// The grid depends on appearance only, so two entries
    /// cover every Space. NSCache drops them under memory pressure.
    private static let renderedFields: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 2
        return cache
    }()
    @MainActor private static var waitingFieldHandlers: [NSString: [(CGImage) -> Void]] = [:]

    private static func fieldKey(appearance: Appearance) -> NSString {
        "\(appearance.rawValue)" as NSString
    }

    /// Renders the fields a palette opens with, so the first editor does not
    /// wait for them.
    @MainActor static func prewarmFields() {
        for appearance in [Appearance.light, .dark] {
            field(appearance: appearance, qos: .utility) { _ in }
        }
    }

    /// Delivers a cached field synchronously. Otherwise renders it once off
    /// the main thread and delivers it to every caller waiting for that key.
    @MainActor static func field(
        appearance: Appearance,
        qos: DispatchQoS.QoSClass = .userInitiated,
        completion: @escaping (CGImage) -> Void
    ) {
        let key = fieldKey(appearance: appearance)
        if let image = renderedFields.object(forKey: key) {
            completion(image)
            return
        }
        guard waitingFieldHandlers[key] == nil else {
            waitingFieldHandlers[key]?.append(completion)
            return
        }
        waitingFieldHandlers[key] = [completion]
        DispatchQueue.global(qos: qos).async {
            let rendered = Self.image(appearance: appearance)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let handlers = waitingFieldHandlers.removeValue(forKey: key) ?? []
                    guard let rendered else { return }
                    renderedFields.setObject(rendered, forKey: key)
                    handlers.forEach { $0(rendered) }
                }
            }
        }
    }
}

private struct ThemeEditorPaletteField: NSViewRepresentable {
    let appearance: Appearance

    func makeNSView(context: Context) -> FieldView {
        let view = FieldView()
        view.imageScaling = .scaleAxesIndependently
        view.wantsLayer = true
        view.layer?.contentsFormat = .RGBA16Float
        return view
    }

    func updateNSView(_ view: FieldView, context: Context) {
        // The transparent grid stays cached while palette controls change.
        guard view.requestedAppearance != appearance else { return }
        view.requestedAppearance = appearance
        ThemeEditorPaletteRenderer.field(appearance: appearance) { [weak view] image in
            guard let view, view.requestedAppearance == appearance else { return }
            let size = SpaceThemeEditorView.colorFieldSize
            view.image = NSImage(cgImage: image, size: NSSize(width: size, height: size))
        }
    }

    final class FieldView: NSImageView {
        var requestedAppearance: Appearance?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Crossfades between the cached appearance grids.
private struct ThemeEditorPaletteBackground: View {
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ThemeEditorPaletteField(appearance: .light)
                .opacity(appearance.isDark ? 0 : 1)
            ThemeEditorPaletteField(appearance: .dark)
                .opacity(appearance.isDark ? 1 : 0)
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.3), value: appearance)
        .accessibilityHidden(true)
    }
}

/// The settings indicator and preset swatches share the window's gradient layer.
struct NavigationPaletteSwatch: View, Equatable {
    let colors: [NSColor]

    var body: some View {
        if colors.count > 1 {
            LayerView(colors: colors).clipShape(Circle())
        } else {
            Circle().fill(colors.first.map { Color(nsColor: $0) } ?? .clear)
        }
    }

    private struct LayerView: NSViewRepresentable {
        let colors: [NSColor]

        func makeNSView(context: Context) -> SwatchView {
            let view = SwatchView()
            view.wantsLayer = true
            return view
        }

        func updateNSView(_ view: SwatchView, context: Context) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (view.layer as? NavigationPaletteLayer)?.setColors(colors)
            CATransaction.commit()
        }

        final class SwatchView: NSView {
            override func makeBackingLayer() -> CALayer { NavigationPaletteLayer() }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}

/// Claims only blank editor background. Controls keep their native/SwiftUI
/// mouse tracking, while AppKit owns window dragging outside their bounds.
private struct ThemeEditorWindowDragSurface: NSViewRepresentable {
    let controlRects: [CGRect]

    func makeNSView(context: Context) -> DragView {
        DragView()
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.controlRects = controlRects
    }

    final class DragView: NSView {
        var controlRects: [CGRect] = []
        private var mouseDownLocation: NSPoint?
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let window, window.isMovable, !isHidden else { return nil }
            let localPoint = convert(point, from: superview)
            guard bounds.contains(localPoint),
                  !controlRects.contains(where: { $0.contains(localPoint) }) else { return nil }
            switch NSApp.currentEvent?.type {
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                return self
            default:
                return nil
            }
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownLocation = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let mouseDownLocation,
                  hypot(event.locationInWindow.x - mouseDownLocation.x,
                        event.locationInWindow.y - mouseDownLocation.y) >= 3 else { return }
            self.mouseDownLocation = nil
            // On macOS 27.2 WindowServer moves a dragged child window about
            // 10 times a second, against about 100 for the same panel
            // unparented, so the panel leaves its browser window for the
            // drag and rejoins it on release.
            let parent = window.parent
            parent?.removeChildWindow(window)
            // Start after the drag threshold: on macOS 27 a mouse-down
            // performDrag call can return before tracking begins.
            window.performDrag(with: event)
            guard let parent else { return }
            if NSEvent.pressedMouseButtons & 1 == 0 {
                reattach(window, to: parent)
            } else {
                awaitDragEnd(reattaching: window, to: parent)
            }
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownLocation = nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { removeDragEndMonitor() }
        }

        /// Watches for the release of a window drag. On macOS 27 performDrag
        /// returns while the button is still down, and the release reaches
        /// no view, only a local monitor. The monitor removes itself on that
        /// release, or when the editor closes first.
        private var dragEndMonitor: Any?

        private func awaitDragEnd(reattaching window: NSWindow, to parent: NSWindow) {
            removeDragEndMonitor()
            dragEndMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self, weak window, weak parent] event in
                MainActor.assumeIsolated {
                    self?.removeDragEndMonitor()
                    if let window, let parent { self?.reattach(window, to: parent) }
                }
                return event
            }
        }

        private func removeDragEndMonitor() {
            guard let dragEndMonitor else { return }
            NSEvent.removeMonitor(dragEndMonitor)
            self.dragEndMonitor = nil
        }

        /// Rejoins the browser window unless the editor closed during the
        /// drag: adding a child orders it in, which would bring it back.
        private func reattach(_ window: NSWindow, to parent: NSWindow) {
            guard window.isVisible, window.parent == nil, parent.isVisible else { return }
            parent.addChildWindow(window, ordered: .above)
        }
    }
}

/// Lands the latest pointer preview once per display frame. A slow main
/// thread drops intermediate palettes instead of queueing a window re-theme
/// for every mouse event.
@MainActor
private final class ThemeEditorPreviewThrottle: NSObject {
    private var pendingPreview: (() -> Void)?
    private var displayLink: CADisplayLink?

    func schedule(_ preview: @escaping () -> Void) {
        pendingPreview = preview
        guard displayLink == nil else { return }
        guard let link = NSScreen.main?.displayLink(target: self, selector: #selector(displayLinkFired(_:))) else {
            flush()
            return
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func flush() {
        let preview = pendingPreview
        pendingPreview = nil
        preview?()
    }

    func cancel() {
        pendingPreview = nil
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        guard pendingPreview != nil else {
            cancel()
            return
        }
        flush()
    }
}

private struct ThemeEditorEffectSlider: View {
    private let height: CGFloat = 36
    private let thumbDiameter: CGFloat = 28

    let value: Double
    let asset: String
    let label: String
    let identifier: String
    let tickCount: Int
    let onChange: (Double, Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isDragging = false
    @State private var lastTick: Int?
    @State private var lastFeedbackTime: ContinuousClock.Instant?

    var body: some View {
        GeometryReader { geometry in
            let inset = height / 2
            let travel = geometry.size.width - inset * 2
            let thumbX = inset + value * travel
            let centerY = geometry.size.height / 2
            let position = { (x: CGFloat) in min(max(Double((x - inset) / travel), 0), 1) }

            ZStack(alignment: .topLeading) {
                Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                ForEach(0..<tickCount, id: \.self) { tick in
                    let x = inset + travel * CGFloat(tick) / CGFloat(tickCount - 1)
                    let distance = abs(x - thumbX)
                    let proximity = min(max((44 - distance) / 30, 0), 1)
                    let scale = 1 + 0.55 * proximity * proximity * (3 - 2 * proximity)
                    Image("theme-editor-slider-dot")
                        .scaleEffect(isDragging && !reduceMotion ? scale : 1)
                        .opacity(min(max((distance - thumbDiameter / 2) / 4, 0), 1))
                        .position(x: x, y: centerY)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isDragging)
                }
                Image(asset)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .background {
                        if asset == "theme-editor-intensity" {
                            Circle().fill(Color.primary.opacity(0.06))
                        }
                    }
                    .position(x: thumbX, y: centerY)
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($isDragging) { _, dragging, _ in dragging = true }
                .onChanged { drag in
                    let value = position(drag.location.x)
                    emitFeedback(from: position(drag.startLocation.x), to: value)
                    onChange(value, true)
                }
                .onEnded { onChange(position($0.location.x), false) })
        }
        .frame(height: height)
        .onChange(of: isDragging) { _, dragging in
            if !dragging {
                lastTick = nil
                lastFeedbackTime = nil
            }
        }
        .focusable()
        .onKeyPress(.leftArrow) { adjust(by: -0.05); return .handled }
        .onKeyPress(.rightArrow) { adjust(by: 0.05); return .handled }
        .help(label)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: { onChange($0, false) }), in: 0...1, step: 0.05) {
                Text(verbatim: label)
            }
            .accessibilityIdentifier(identifier)
            .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
        }
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
    }

    private func adjust(by delta: Double) {
        onChange(value + delta, false)
    }

    private func emitFeedback(from start: Double, to value: Double) {
        let intervals = Double(tickCount - 1)
        let tick = Int((value * intervals).rounded())
        let previous = lastTick ?? Int((start * intervals).rounded())
        guard tick != previous else { return }
        lastTick = tick
        let now = ContinuousClock.now
        if let lastFeedbackTime, lastFeedbackTime.duration(to: now) < .milliseconds(45) { return }
        lastFeedbackTime = now
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .drawCompleted)
    }
}

/// The existing Space theme editor, with a linked palette and live window updates.
struct SpaceThemeEditorView: View {
    static let contentSize = NSSize(width: 298, height: 240)
    static let advancedContentSize = NSSize(width: 300, height: 393)
    nonisolated static let colorFieldSize: CGFloat = 284
    private static let handleHitRadius: CGFloat = 20
    private static let fieldTopPadding: CGFloat = 8
    private static let fieldBottomPadding: CGFloat = 12

    let spaceId: String?
    let allowsWindowDragging: Bool
    let onResize: (NSSize) -> Void
    let onDismiss: () -> Void

    @ObservedObject private var spaceManager = SpaceManager.shared
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var palette: ThemePalette
    @State private var draggedHandle: Int?
    @State private var dragOrigin: CGPoint?
    @State private var isAdjustingEffect = false
    @State private var showsAdvancedEditor = false
    @State private var isHoveringCollapse = false
    @FocusState private var isDisclosureFocused: Bool
    @State private var hoveredHarmony: ThemePalette.Harmony?
    @State private var previewThrottle = ThemeEditorPreviewThrottle()
    @AppStorage(PhiPreferences.ThemeSettings.savedPalettes.rawValue) private var savedPaletteData = Data()
    @State private var savedPalettes: [ThemePalette]
    @State private var presetPage = 0
    @State private var hoveredPreset: Int?
    @State private var deletablePreset: Int?
    @State private var uneditedPalette: ThemePalette?
    private let storeIdentifier: UUID?
    /// New Spaces edit the form's draft until creation commits it.
    private let draftPalette: Binding<ThemePalette>?

    init(spaceId: String, allowsWindowDragging: Bool = false, onResize: @escaping (NSSize) -> Void = { _ in },
         onDismiss: @escaping () -> Void) {
        self.spaceId = spaceId
        draftPalette = nil
        self.allowsWindowDragging = allowsWindowDragging
        self.onResize = onResize
        self.onDismiss = onDismiss
        let manager = SpaceManager.shared
        storeIdentifier = manager.storeIdentifier
        _savedPalettes = State(initialValue: Self.loadSavedPalettes())
        let appearance = ThemeManager.shared.currentAppearance
        _palette = State(initialValue: manager.themePalette(forSpaceId: spaceId) ?? ThemePalette(
            color: manager.resolvedTheme(forSpaceId: spaceId).color(for: .windowOverlayBackground, appearance: appearance),
            appearance: appearance
        ).settingBrightness(1))
    }

    init(palette: Binding<ThemePalette>, onDismiss: @escaping () -> Void) {
        spaceId = nil
        allowsWindowDragging = false
        onResize = { _ in }
        self.onDismiss = onDismiss
        storeIdentifier = nil
        draftPalette = palette
        _palette = State(initialValue: palette.wrappedValue)
        _savedPalettes = State(initialValue: Self.loadSavedPalettes())
    }

    var body: some View {
        let size = showsAdvancedEditor ? Self.advancedContentSize : Self.contentSize
        Group {
            if showsAdvancedEditor {
                advancedEditor
            } else {
                compactEditor
            }
        }
        .frame(width: size.width, height: size.height)
        .background { SpaceThemeEditorGlassBackground() }
        // Standalone panels use AppKit's system window mask, shared with the
        // browser. Embedded editors still need a continuous content mask.
        .clipShape(RoundedRectangle(
            cornerRadius: allowsWindowDragging ? 0 : LiquidGlassCompatible.cornerRadius,
            style: .continuous
        ))
        .overlayPreferenceValue(ThemeEditorControlBoundsKey.self) { anchors in
            if allowsWindowDragging {
                GeometryReader { geometry in
                    ThemeEditorWindowDragSurface(controlRects: anchors.map { geometry[$0] })
                }
            }
        }
        .onAppear {
            syncControls()
            focusSelectedPreset()
        }
        .onDisappear {
            if draggedHandle != nil || isAdjustingEffect { update(palette) }
            previewThrottle.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .spaceThemeDidChange)) { notification in
            guard let spaceId,
                  notification.userInfo?["spaceId"] as? String == spaceId else { return }
            syncControls()
        }
        .onReceive(NotificationCenter.default.publisher(for: .themeDidChange)) { _ in syncControls() }
        .onReceive(NotificationCenter.default.publisher(for: .appearanceDidChange)) { _ in syncControls() }
        .onChange(of: spaceManager.storeIdentifier) { _, _ in onDismiss() }
        .onChange(of: spaceManager.spaces.map(\.spaceId)) { _, ids in
            if let spaceId, !ids.contains(spaceId) { onDismiss() }
        }
        .onChange(of: draftPalette?.wrappedValue) { _, _ in syncControls() }
        .onChange(of: savedPaletteData) { _, data in
            savedPalettes = Self.decodeSavedPalettes(data)
            presetPage = min(presetPage, pageCount - 1)
            hoveredPreset = nil
            deletablePreset = nil
        }
    }

    private var compactEditor: some View {
        let availablePresets = presets
        let builtInCount = Self.recommendedPalettes.count
        let savedIndices = Array((builtInCount..<availablePresets.count).reversed())
        let builtInIndices = Array(0..<builtInCount)

        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    if !savedIndices.isEmpty {
                        presetGrid(availablePresets, indices: savedIndices)
                        separator
                            .padding(.horizontal, 3)
                            .padding(.vertical, 4)
                            .accessibilityHidden(true)
                    }
                    presetGrid(availablePresets, indices: builtInIndices)
                }
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, 13)
            .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }

            panelDisclosure(expanded: false)
        }
        .padding(.top, 13)
    }

    private var advancedEditor: some View {
        VStack(spacing: 0) {
            presetStrip
            panelDisclosure(expanded: true)
            colorField
                .overlay(alignment: .top) { appearanceControls.padding(.top, Self.fieldTopPadding) }
                .overlay(alignment: .bottom) { harmonyControls.padding(.bottom, Self.fieldBottomPadding) }
                .overlay(alignment: .topTrailing) { editActions.padding(Self.fieldTopPadding) }
            effectControls
                .padding(.top, 10)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func panelDisclosure(expanded: Bool) -> some View {
        let showsArrow = !expanded || isHoveringCollapse || isDisclosureFocused
        return Button {
            setAdvancedEditor(!expanded)
        } label: {
            Image("theme-editor-expand")
                .rotationEffect(.degrees(expanded ? 90 : -90))
                .opacity(showsArrow ? 1 : 0)
                .frame(width: 36, height: expanded ? 21 : 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isDisclosureFocused)
        .accessibilityLabel(expanded ? NSLocalizedString(
            "theme.editor.collapse", value: "Show color presets",
            comment: "Theme editor - collapses the advanced editor to the preset color grid"
        ) : NSLocalizedString(
            "theme.editor.customize", value: "Customize colors",
            comment: "Theme editor - opens the advanced color, intensity, and noise controls"
        ))
        .accessibilityIdentifier(expanded ? "theme.editor.collapse" : "theme.editor.customize")
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
        .frame(maxWidth: .infinity)
        .background {
            HStack(spacing: showsArrow ? 36 : 0) {
                separator
                separator
            }
            .padding(.horizontal, expanded ? 0 : 16)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onHover { if expanded { isHoveringCollapse = $0 } }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsArrow)
    }

    private func setAdvancedEditor(_ expanded: Bool) {
        if draggedHandle != nil || isAdjustingEffect { update(palette) }
        draggedHandle = nil
        dragOrigin = nil
        isAdjustingEffect = false
        hoveredPreset = nil
        deletablePreset = nil
        hoveredHarmony = nil
        isHoveringCollapse = false
        if expanded { focusSelectedPreset() }
        showsAdvancedEditor = expanded
        onResize(expanded ? Self.advancedContentSize : Self.contentSize)
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(height: 1)
    }

    private var appearanceControls: some View {
        HStack(spacing: 0) {
            appearanceButton(.light, asset: "sun", label: NSLocalizedString(
                "themes.appearance.lightOption", value: "Light", comment: "Appearance choice: always light mode"
            ))
            appearanceButton(.dark, asset: "moon", label: NSLocalizedString(
                "themes.appearance.darkOption", value: "Dark", comment: "Appearance choice: always dark mode"
            ))
        }
        .padding(1)
    }

    private var harmonyControls: some View {
        HStack(spacing: 0) {
            ForEach(ThemePalette.Harmony.allCases.filter { $0 != .splitComplementary }, id: \.self) { harmony in
                harmonyButton(harmony)
            }
        }
        .padding(1)
    }

    @ViewBuilder
    private var editActions: some View {
        if uneditedPalette != nil {
            HStack(spacing: 2) {
                editorButton(asset: "reset", label: NSLocalizedString(
                    "theme.editor.reset", value: "Reset",
                    comment: "Theme editor - restore the palette before manual adjustments"
                ), identifier: "theme.editor.reset") {
                    guard let original = uneditedPalette else { return }
                    uneditedPalette = nil
                    update(original, animated: true)
                }
                editorButton(asset: "save", label: NSLocalizedString(
                    "theme.editor.save", value: "Save color",
                    comment: "Theme editor - save the current solid or gradient palette as a custom swatch"
                ), identifier: "theme.editor.save", action: savePalette)
            }
        }
    }

    private func harmonyButton(_ harmony: ThemePalette.Harmony) -> some View {
        let selected = palette.harmony == harmony
            || (harmony == .analogousThree && palette.harmony == .splitComplementary)
        let mode = appearance.isDark ? "dark" : "light"
        let label: String
        let assetName: String
        switch harmony {
        case .single:
            label = NSLocalizedString(
                "theme.editor.singleColor", value: "Single color",
                comment: "Theme editor - select a palette with one color"
            )
            assetName = "theme-editor-one-ring-" + mode
        case .analogous:
            label = NSLocalizedString(
                "theme.editor.analogousColors", value: "Analogous colors",
                comment: "Theme editor - select two linked neighboring colors separated by 45 degrees"
            )
            assetName = "theme-editor-analogous-" + mode
        case .complementary:
            label = NSLocalizedString(
                "theme.editor.twoColors", value: "Two colors",
                comment: "Theme editor - select two linked complementary colors"
            )
            assetName = "theme-editor-count-two-" + mode
        case .splitComplementary, .analogousThree:
            label = NSLocalizedString(
                "theme.editor.threeColors", value: "Three colors",
                comment: "Theme editor - select three linked colors"
            )
            assetName = "theme-editor-count-three"
        }
        return Button {
            if palette.harmony != harmony { edit(palette.settingHarmony(harmony)) }
        } label: {
            ZStack {
                Image(assetName)
                    .renderingMode(harmony.colorCount == 3 ? .template : .original)
                    .foregroundStyle(appearance.isDark ? Color.white : .black)
                if harmony == .single {
                    Image("theme-editor-one-dot")
                        .renderingMode(.template)
                        .foregroundStyle(Color.primary)
                }
            }
            .frame(width: 22, height: 22)
            .background {
                Circle().fill(Color.primary.opacity(selected
                    ? (appearance.isDark ? 0.2 : 0.06)
                    : (hoveredHarmony == harmony ? 0.04 : 0)))
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredHarmony = $0 ? harmony : nil }
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(harmony == .analogous
            ? "theme.editor.harmony.analogous"
            : "theme.editor.colorCount.\(harmony.colorCount)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func appearanceButton(_ choice: UserAppearanceChoice, asset: String, label: String) -> some View {
        let selected = appearance.isDark == (choice == .dark)
        return Button {
            ThemeManager.shared.setUserAppearanceChoice(choice)
        } label: {
            Image("theme-editor-" + asset)
                .renderingMode(.template)
                .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.3))
                .frame(width: 22, height: 22)
                .background { Circle().fill(Color.primary.opacity(selected ? (appearance.isDark ? 0.2 : 0.06) : 0)) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var colorField: some View {
        GeometryReader { geometry in
            let colors = palette.selectionColors(for: appearance)
            // Map the full normalized palette into the gap between the control
            // rows. Match the larger margin on both ends to keep the center fixed.
            let verticalInset = Self.fieldBottomPadding + 24 + Self.handleHitRadius + 4
            let travel = geometry.frame(in: .local).insetBy(dx: Self.handleHitRadius, dy: verticalInset)
            let displayPoint = { (point: CGPoint) in
                CGPoint(x: travel.minX + point.x * travel.width, y: travel.minY + point.y * travel.height)
            }
            ZStack {
                ThemeEditorPaletteBackground()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                ForEach(0..<palette.colorCount, id: \.self) { index in
                    let point = displayPoint(palette.handlePosition(at: index))
                    let diameter: CGFloat = index == 0 ? 38 : (index == 1 ? 28 : 14)
                    Circle()
                        .fill(Color(nsColor: colors[index].withAlphaComponent(1)))
                        .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.3), value: appearance)
                        .frame(width: diameter, height: diameter)
                        .frame(width: Self.handleHitRadius * 2, height: Self.handleHitRadius * 2)
                        .contentShape(Circle())
                        .focusable()
                        .focusEffectDisabled()
                        .onKeyPress(.leftArrow) { edit(palette.rotatingHue(by: -1 / 360)); return .handled }
                        .onKeyPress(.rightArrow) { edit(palette.rotatingHue(by: 1 / 360)); return .handled }
                        .accessibilityElement()
                        .accessibilityLabel(String(format: NSLocalizedString(
                            "theme.editor.colorHandle", value: "Color %d",
                            comment: "Theme editor - accessible color handle label; placeholder is the color number, from one to three"
                        ), index + 1))
                        .accessibilityValue(colors[index].hexRGBString)
                        .accessibilityAdjustableAction { direction in
                            edit(palette.rotatingHue(by: direction == .increment ? 1 / 360 : -1 / 360))
                        }
                        .position(point)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                if draggedHandle == nil {
                    guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
                    let handles = (0..<palette.colorCount).map { index in
                        let point = displayPoint(palette.handlePosition(at: index))
                        return (index: index, distance: hypot(
                            point.x - value.startLocation.x,
                            point.y - value.startLocation.y
                        ))
                    }
                    guard let handle = handles.filter({ $0.distance <= Self.handleHitRadius })
                        .min(by: { $0.distance < $1.distance }) else { return }
                    draggedHandle = handle.index
                    dragOrigin = palette.handlePosition(at: handle.index)
                }
                moveDraggedHandle(by: value.translation, in: travel.size, preview: true)
            }.onEnded { value in
                if draggedHandle != nil {
                    moveDraggedHandle(by: value.translation, in: travel.size, preview: false)
                } else if hypot(value.translation.width, value.translation.height) < 3 {
                    let point = CGPoint(x: (value.location.x - travel.minX) / travel.width,
                                        y: (value.location.y - travel.minY) / travel.height)
                    edit(palette.movingHandle(at: 0, to: point, snappingToCenter: true), animated: true)
                }
                draggedHandle = nil
                dragOrigin = nil
            })
        }
        .frame(width: Self.colorFieldSize, height: Self.colorFieldSize)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
        .accessibilityIdentifier("theme.editor.palette")
    }

    private func moveDraggedHandle(by translation: CGSize, in field: CGSize, preview: Bool) {
        guard let index = draggedHandle, let origin = dragOrigin else { return }
        let point = CGPoint(x: origin.x + translation.width / field.width,
                            y: origin.y + translation.height / field.height)
        edit(palette.movingHandle(at: index, to: point, snappingToCenter: true), preview: preview)
    }

    private var effectControls: some View {
        HStack(spacing: 6) {
            ThemeEditorEffectSlider(value: palette.opacity, asset: "theme-editor-intensity", label: NSLocalizedString(
                "theme.editor.intensity", value: "Intensity",
                comment: "Theme editor - strength of the theme color over the translucent window background"
            ), identifier: "theme.editor.intensity", tickCount: 20) { value, preview in
                isAdjustingEffect = preview
                edit(palette.settingOpacity(value), preview: preview)
            }
            .frame(width: 172)

            ThemeEditorEffectSlider(value: palette.noise, asset: "theme-editor-noise", label: NSLocalizedString(
                "theme.editor.noise", value: "Noise",
                comment: "Theme editor - amount of grain in the Space background"
            ), identifier: "theme.editor.noise", tickCount: 9) { value, preview in
                isAdjustingEffect = preview
                edit(palette.settingNoise(value), preview: preview)
            }
        }
    }

    private static func loadSavedPalettes() -> [ThemePalette] {
        decodeSavedPalettes(UserDefaults.standard.data(forKey: PhiPreferences.ThemeSettings.savedPalettes.rawValue) ?? Data())
    }

    private static func decodeSavedPalettes(_ data: Data) -> [ThemePalette] {
        (try? JSONDecoder().decode([ThemePalette].self, from: data)) ?? []
    }

    private var presets: [ThemePalette] { Self.recommendedPalettes + savedPalettes }
    private var pageCount: Int { Self.pageCount(for: presets.count) }

    private static let swatchesPerPage = 7
    private static let swatchSlotWidth: CGFloat = 24

    private static func pageCount(for swatchCount: Int) -> Int {
        (swatchCount + swatchesPerPage - 1) / swatchesPerPage
    }

    /// Brand, pastel, muted, and grayscale colors. Bookmark folders offer them too.
    static let solidPresetColors = [
        0xF2EAE4, 0xF29BBB, 0xA6729D, 0xF25E6B, 0xFF3C19, 0xF8D558, 0x34E895, 0x6CBAD9, 0x666789,
        0xFEFBFA, 0xFFE9F3, 0xF1D1EC, 0xFFCBD1, 0xFFE0D3, 0xFFF9E5, 0xDEFDEB, 0xDCF3FC, 0xC5C6E5,
        0x4E3A5A, 0x693558, 0x8F4042, 0xB16D40, 0xD7B35D, 0xCDCCA4, 0x7AA982, 0x226149, 0x26456B,
        0xFFFFFF, 0xE6E6E6, 0xCCCCCC, 0xB2B2B2, 0x808080, 0x666666, 0x333333, 0x1A1A1A, 0x000000
    ]

    private static let recommendedPalettes: [ThemePalette] = {
        // The solid colors, followed by gradients.
        let solids = solidPresetColors.map { makePreset($0, harmony: .single) }
        let gradients = [
            makePreset(0xD58B78, harmony: .analogous),
            makePreset(0x65A9AF, harmony: .analogous),
            makePreset(0x8795C9, harmony: .analogous),
            makePreset(0x86AE79, harmony: .analogous),
            makePreset(0xC98FA4, harmony: .analogous),
            makePreset(0x8993A9, harmony: .analogous),
            makePreset(0xC59762, harmony: .analogousThree),
            makePreset(0x6AA38E, harmony: .analogousThree),
            makePreset(0x7779A9, harmony: .analogousThree)
        ]
        return solids + gradients
    }()

    private static func makePreset(_ hex: Int, harmony: ThemePalette.Harmony) -> ThemePalette {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        return ThemePalette(presetColor: NSColor(srgbRed: red, green: green, blue: blue, alpha: 1))
            .settingHarmony(harmony)
    }

    private var presetStrip: some View {
        HStack(spacing: 0) {
            editorButton(asset: "previous", label: NSLocalizedString(
                "theme.editor.previousColors", value: "Previous colors",
                comment: "Theme editor - show the previous group of color swatches"
            ), identifier: "theme.editor.previousColors", isEnabled: presetPage > 0) { changePage(by: -1) }
            presetPages
            editorButton(asset: "next", label: NSLocalizedString(
                "theme.editor.nextColors", value: "Next colors",
                comment: "Theme editor - show the next group of color swatches"
            ), identifier: "theme.editor.nextColors", isEnabled: presetPage < pageCount - 1) { changePage(by: 1) }
        }
        .frame(height: 24)
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
    }

    /// All pages sit side by side and slide under the clip; offscreen pages
    /// stay out of hit testing, keyboard focus and accessibility.
    private var presetPages: some View {
        let availablePresets = presets
        let indices = Array(availablePresets.indices)
        return GeometryReader { geometry in
            let pageWidth = geometry.size.width
            HStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { page in
                    presetRow(availablePresets, indices: Self.swatchIndices(in: indices, page: page))
                        .padding(.horizontal, 10)
                        .frame(width: pageWidth)
                        .disabled(page != presetPage)
                        .allowsHitTesting(page == presetPage)
                        .accessibilityHidden(page != presetPage)
                }
            }
            .offset(x: -CGFloat(presetPage) * pageWidth)
            .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.3), value: presetPage)
        }
        .clipped()
    }

    private func presetGrid(_ availablePresets: [ThemePalette], indices: [Int]) -> some View {
        let rows = (0..<Self.pageCount(for: indices.count)).map { Self.swatchIndices(in: indices, page: $0) }
        return ForEach(rows, id: \.first) { row in
            presetRow(availablePresets, indices: row)
        }
    }

    private static func swatchIndices(in indices: [Int], page: Int) -> ArraySlice<Int> {
        indices.dropFirst(page * swatchesPerPage).prefix(swatchesPerPage)
    }

    private func presetRow(_ availablePresets: [ThemePalette], indices: ArraySlice<Int>) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<Self.swatchesPerPage, id: \.self) { slot in
                if slot > 0 { Spacer(minLength: 0) }
                if let index = indices.dropFirst(slot).first {
                    presetButton(availablePresets[index], at: index)
                } else {
                    Color.clear.frame(width: Self.swatchSlotWidth, height: 24)
                }
            }
        }
    }

    private func applyingCurrentEffects(to preset: ThemePalette) -> ThemePalette {
        preset.settingOpacity(palette.opacity).settingNoise(palette.noise)
    }

    private func presetButton(_ preset: ThemePalette, at index: Int) -> some View {
        let isBuiltIn = index < Self.recommendedPalettes.count
        let hoverWidth = Self.swatchSlotWidth + (isBuiltIn ? 0 : 7)
        let appliedPreset = isBuiltIn ? applyingCurrentEffects(to: preset) : preset
        let selected = appliedPreset == palette
        let swatchColors = preset.colorCount > 1
            ? appliedPreset.colors(for: appearance).map { $0.withAlphaComponent(1) }
            : preset.selectionColors(for: appearance)
        let borderColor = appearance.isDark ? Color.white : Color.black
        let label = String(format: NSLocalizedString(
            "theme.editor.presetColor", value: "Color palette %d",
            comment: "Theme editor - accessible swatch label; placeholder is its one-based position"
        ), index + 1)
        let deleteLabel = NSLocalizedString(
            "theme.editor.deleteColor", value: "Delete saved color",
            comment: "Theme editor - remove a user-created palette from the saved swatches"
        )
        return ZStack(alignment: .leading) {
            Button {
                uneditedPalette = nil
                update(appliedPreset, animated: true)
            } label: {
                ZStack(alignment: .center) {
                    NavigationPaletteSwatch(colors: swatchColors)
                        .equatable()
                        .overlay {
                            Circle().strokeBorder(borderColor.opacity(appearance.isDark ? 0.3 : 0.1), lineWidth: 1)
                        }
                        .frame(width: 18, height: 18)
                    Circle()
                        .strokeBorder(borderColor.opacity(selected ? (appearance.isDark ? 0.3 : 0.18) : 0), lineWidth: 1)
                        .frame(width: Self.swatchSlotWidth, height: 24)
                }
                .frame(width: Self.swatchSlotWidth, height: 24, alignment: .center)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(label)
            .accessibilityLabel(label)
            .accessibilityIdentifier("theme.editor.preset.\(index)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityActions {
                if !isBuiltIn {
                    Button(deleteLabel) { deletePalette(at: index) }
                }
            }
            if !isBuiltIn {
                Button {
                    deletePalette(at: index)
                } label: {
                    Image("theme-editor-remove")
                        .renderingMode(.original)
                        .environment(\.colorScheme, appearance.isDark ? .dark : .light)
                        .frame(width: 18, height: 18, alignment: .bottom)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Keep the swatch center available for selection and extend
                // the delete target into the space to its right.
                .frame(width: hoverWidth, height: 24, alignment: .bottomTrailing)
                .opacity(hoveredPreset == index ? 1 : 0)
                .allowsHitTesting(hoveredPreset == index && deletablePreset == index)
                .help(deleteLabel)
                .accessibilityLabel(deleteLabel)
                .accessibilityIdentifier("theme.editor.deletePreset.\(index)")
            }
        }
        .frame(width: hoverWidth, height: 24, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { isHovered in
            if isHovered {
                deletablePreset = nil
                hoveredPreset = index
            } else if hoveredPreset == index {
                hoveredPreset = nil
                deletablePreset = nil
            }
        }
        .task(id: hoveredPreset == index) {
            guard hoveredPreset == index, !isBuiltIn else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard !Task.isCancelled, hoveredPreset == index else { return }
            deletablePreset = index
        }
        .frame(width: Self.swatchSlotWidth, height: 24, alignment: .leading)
    }

    private func editorButton(asset: String, label: String, identifier: String, isEnabled: Bool = true,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image("theme-editor-" + asset)
                .rotationEffect(.degrees(asset == "next" ? 180 : 0))
                .opacity(isEnabled ? 1 : 0.3)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .anchorPreference(key: ThemeEditorControlBoundsKey.self, value: .bounds) { [$0] }
    }

    private func changePage(by delta: Int) {
        let target = presetPage + delta
        guard (0..<pageCount).contains(target) else { return }
        hoveredPreset = nil
        deletablePreset = nil
        presetPage = target
    }

    private func focusSelectedPreset() {
        let builtInIndex = Self.recommendedPalettes.firstIndex { applyingCurrentEffects(to: $0) == palette }
        if let index = builtInIndex ?? presets.firstIndex(of: palette) { presetPage = index / Self.swatchesPerPage }
    }

    private func savePalette() {
        let saved = savedPalettes + [palette]
        guard let data = try? JSONEncoder().encode(saved) else { return }
        savedPalettes = saved
        savedPaletteData = data
        uneditedPalette = nil
        presetPage = (Self.recommendedPalettes.count + saved.count - 1) / Self.swatchesPerPage
        hoveredPreset = nil
        deletablePreset = nil
    }

    private func deletePalette(at index: Int) {
        var saved = savedPalettes
        let savedIndex = index - Self.recommendedPalettes.count
        guard saved.indices.contains(savedIndex) else { return }
        saved.remove(at: savedIndex)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        savedPalettes = saved
        savedPaletteData = data
        presetPage = min(presetPage, (Self.recommendedPalettes.count + saved.count - 1) / Self.swatchesPerPage)
        hoveredPreset = nil
        deletablePreset = nil
    }

    private func edit(_ newPalette: ThemePalette, animated: Bool = false, preview: Bool = false) {
        if newPalette != palette, uneditedPalette == nil { uneditedPalette = palette }
        if newPalette == uneditedPalette { uneditedPalette = nil }
        update(newPalette, animated: animated, preview: preview)
    }

    private func update(_ newPalette: ThemePalette, animated: Bool = false, preview: Bool = false) {
        guard draftPalette != nil || spaceManager.acceptsStoreAction(from: storeIdentifier) else {
            onDismiss()
            return
        }
        if preview {
            guard newPalette != palette else { return }
            palette = newPalette
            previewThrottle.schedule { publish(newPalette, preview: true) }
            return
        }
        // Land the pending preview first so windows see the same sequence as
        // an unthrottled drag before the commit. Ending the link here keeps one
        // that stopped firing from holding back the next drag's previews.
        previewThrottle.flush()
        previewThrottle.cancel()
        withAnimation(animated && !reduceMotion ? .timingCurve(0.22, 1, 0.36, 1, duration: 0.3) : nil) {
            palette = newPalette
            publish(newPalette, preview: false)
        }
    }

    private func publish(_ newPalette: ThemePalette, preview: Bool) {
        if let draftPalette {
            draftPalette.wrappedValue = newPalette
        } else if let spaceId {
            if preview {
                spaceManager.previewThemePalette(newPalette, forSpaceId: spaceId, expectedStoreIdentifier: storeIdentifier)
            } else {
                spaceManager.setThemePalette(newPalette, forSpaceId: spaceId, expectedStoreIdentifier: storeIdentifier)
            }
        }
    }

    private func syncControls() {
        if let draftPalette {
            // Throttled previews reach the draft up to a frame late; keep the
            // handle on the pointer until the drag ends.
            guard draggedHandle == nil, !isAdjustingEffect else { return }
            palette = draftPalette.wrappedValue
            return
        }
        guard let spaceId, spaceManager.acceptsStoreAction(from: storeIdentifier) else { onDismiss(); return }
        guard draggedHandle == nil, !isAdjustingEffect else { return }
        palette = spaceManager.themePalette(forSpaceId: spaceId) ?? ThemePalette(
            color: spaceManager.resolvedTheme(forSpaceId: spaceId).color(for: .windowOverlayBackground, appearance: appearance),
            appearance: appearance
        ).settingBrightness(1)
    }
}
