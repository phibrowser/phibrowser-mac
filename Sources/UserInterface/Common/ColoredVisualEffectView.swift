// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine

/// Paints a primary color with up to two accents fading in from the top and bottom.
/// Group opacity applies to the composed fill, so accents don't increase window opacity.
final class NavigationPaletteLayer: CALayer, CALayerDelegate, NSViewLayerContentScaleDelegate {
    struct Fill {
        let primary: CGColor
        var upperAccent: CGColor? = nil
        var lowerAccent: CGColor? = nil
        var noiseOpacity: Float = 0
    }

    private let upperAccent = CAGradientLayer()
    private let lowerAccent = CAGradientLayer()
    private let noiseLayer = NavigationPaletteNoiseLayer()
    private let translucentNoiseLayer = NavigationPaletteNoiseLayer()
    private var requestedGrain: Double = 0
    private var shadowAmount: Float = 0

    override init() {
        super.init()
        allowsGroupOpacity = true
        upperAccent.startPoint = CGPoint(x: 0.5, y: 0.48)
        upperAccent.endPoint = CGPoint(x: 0.5, y: 1)
        lowerAccent.startPoint = CGPoint(x: 0.5, y: 0.62)
        lowerAccent.endPoint = CGPoint(x: 0.5, y: 0)
        for accent in [upperAccent, lowerAccent] {
            accent.contentsFormat = .RGBA16Float
            accent.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            addSublayer(accent)
        }
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setColors(_ colors: [NSColor]) {
        guard let primary = colors.first else { return }
        let base = primary.cgColor
        backgroundColor = base.copy(alpha: 1)
        opacity = Float(base.alpha)
        if let rgb = primary.usingColorSpace(.sRGB) {
            let luma = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
            shadowAmount = Float(max(0, 1 - 2 * luma))
        } else {
            shadowAmount = 0
        }
        if requestedGrain > 0 { setNoise(requestedGrain) }
        let upper = colors.count > 1 ? colors[1].cgColor : base
        let lower = colors.count > 2 ? colors[2].cgColor : base
        func weight(_ color: CGColor) -> CGFloat {
            base.alpha > 0 ? min(color.alpha / base.alpha, 1) : 0
        }
        upperAccent.colors = Self.fade(upper, strength: colors.count > 1 ? 0.72 * weight(upper) : 0)
        lowerAccent.colors = Self.fade(lower, strength: colors.count > 2 ? 0.56 * weight(lower) : 0)
    }

    func setNoise(_ strength: Double) {
        requestedGrain = strength
        if noiseLayer.superlayer == nil {
            guard strength > 0 else { return }
            noiseLayer.compositingFilter = "multiplyBlendMode"
            for layer in [noiseLayer, translucentNoiseLayer] {
                layer.contentsScale = superlayer?.contentsScale ?? contentsScale
                layer.delegate = self
                layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                layer.allowsGroupOpacity = true
                layer.masksToBounds = true
                layer.frame = bounds
                addSublayer(layer)
            }
        }
        // Multiply has little contrast in deep shadows. Give the upper end of
        // the slider extra coverage there while preserving the fine texture.
        let amount = Float(strength * 0.8)
        let grain = amount * (66.0 / 255.0) * (1 + 1.8 * shadowAmount * amount)
        noiseLayer.opacity = grain
        translucentNoiseLayer.opacity = Self.translucentGrainOpacity(grain: grain, tint: opacity)
    }

    // Multiply against a translucent tint, keeping the window's final group opacity.
    // Its uncovered fraction receives the grain color directly.
    private static func translucentGrainOpacity(grain: Float, tint: Float) -> Float {
        let uncovered = grain * (1 - tint)
        return uncovered > 0 ? uncovered / (tint + uncovered) : 0
    }

    // AppKit asks custom layers to opt into scale changes when a window moves between screens.
    func layer(_ layer: CALayer, shouldInheritContentsScale newScale: CGFloat, from window: NSWindow) -> Bool {
        layer === noiseLayer || layer === translucentNoiseLayer
    }

    private static func fade(_ color: CGColor, strength: CGFloat) -> [CGColor] {
        [color.copy(alpha: 0) ?? color, color.copy(alpha: strength) ?? color]
    }

    var presentedFill: Fill? {
        let layer = presentation() ?? self
        guard let primary = layer.backgroundColor?.copy(alpha: CGFloat(layer.opacity)) else { return nil }
        return Fill(primary: primary,
                    upperAccent: ((upperAccent.presentation() ?? upperAccent).colors as? [CGColor])?.last,
                    lowerAccent: ((lowerAccent.presentation() ?? lowerAccent).colors as? [CGColor])?.last,
                    noiseOpacity: noiseLayer.superlayer == nil ? 0 : (noiseLayer.presentation() ?? noiseLayer).opacity)
    }

    func animate(from fill: Fill, duration: TimeInterval, startTime: CFTimeInterval,
                 timing: CAMediaTimingFunction, key: String) {
        func ramp(_ layer: CALayer, _ path: String, from: Any?, to: Any?, key: String) {
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.beginTime = layer.convertTime(startTime, from: nil)
            animation.timingFunction = timing
            layer.add(animation, forKey: key)
        }
        ramp(self, "backgroundColor", from: fill.primary.copy(alpha: 1), to: backgroundColor, key: key)
        ramp(self, "opacity", from: Float(fill.primary.alpha), to: opacity, key: key + ".opacity")
        if fill.noiseOpacity != noiseLayer.opacity {
            ramp(noiseLayer, "opacity", from: fill.noiseOpacity, to: noiseLayer.opacity, key: key)
        }
        let previousTranslucent = Self.translucentGrainOpacity(grain: fill.noiseOpacity, tint: Float(fill.primary.alpha))
        if translucentNoiseLayer.superlayer != nil, previousTranslucent != translucentNoiseLayer.opacity {
            ramp(translucentNoiseLayer, "opacity", from: previousTranslucent, to: translucentNoiseLayer.opacity, key: key)
        }
        for (layer, previous) in [(upperAccent, fill.upperAccent), (lowerAccent, fill.lowerAccent)] {
            // A flat fill starts with transparent accents in the destination hues.
            let destination = layer.colors as? [CGColor]
            guard let color = previous ?? destination?.last else { continue }
            let fade = Self.fade(color, strength: previous?.alpha ?? 0)
            ramp(layer, "colors", from: fade, to: destination, key: key)
        }
    }

    func removeFillAnimation(forKey key: String) {
        removeAnimation(forKey: key)
        removeAnimation(forKey: key + ".opacity")
        upperAccent.removeAnimation(forKey: key)
        lowerAccent.removeAnimation(forKey: key)
        noiseLayer.removeAnimation(forKey: key)
        translucentNoiseLayer.removeAnimation(forKey: key)
    }
}

/// Each cached patch samples the same stationary field at different pixel coordinates.
private final class NavigationPaletteNoiseLayer: CALayer {
    private static let side = 256
    private static let patches: NSCache<NSNumber, CGImage> = {
        let cache = NSCache<NSNumber, CGImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private var tiles: [SIMD2<Int>: CALayer] = [:]
    private var tileRegion = CGRect.null
    private var tileSize: CGFloat = 0

    override var bounds: CGRect {
        didSet { if bounds != oldValue { setNeedsLayout() } }
    }

    override var contentsScale: CGFloat {
        didSet { if contentsScale != oldValue { setNeedsLayout() } }
    }

    private static func patch(column: Int, row: Int) -> CGImage? {
        let rowBits = UInt64(UInt32(truncatingIfNeeded: row)) << 32
        let key = NSNumber(value: rowBits | UInt64(UInt32(truncatingIfNeeded: column)))
        if let image = patches.object(forKey: key) { return image }

        // Include one neighboring sample on every edge so filtering crosses patch boundaries.
        let stride = side + 2
        var samples = [SIMD3<Int16>](repeating: .zero, count: stride * stride)
        for y in 0..<stride {
            // CGImage scanlines run from the top of the destination rectangle down.
            let worldY = UInt32(truncatingIfNeeded: (row + 1) * side - y)
            var coordinate = worldY &* 0x9e37_79b9 &+ UInt32(truncatingIfNeeded: column * side - 1)
            for x in 0..<stride {
                // MurmurHash3's finalizer decorrelates adjacent coordinates.
                var hash = (coordinate ^ (coordinate >> 16)) &* 0x85eb_ca6b
                hash = (hash ^ (hash >> 13)) &* 0xc2b2_ae35
                hash ^= hash >> 16
                samples[y * stride + x] = SIMD3(Int16(hash & 255), Int16((hash >> 8) & 255), Int16((hash >> 16) & 255))
                coordinate &+= 1
            }
        }

        // A one-pixel neighborhood gives the independent color channels a little
        // local continuity. The bright distribution modulates the tint in multiply.
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y + 1) * stride + x + 1
                let neighbors = samples[i - 1] &+ samples[i + 1] &+ samples[i - stride] &+ samples[i + stride]
                let weighted = samples[i] &* 6 &+ neighbors
                let rgb = SIMD3<UInt8>(clamping: 201 &+ (weighted &- 1275) / 6)
                let pixel = (y * side + x) * 4
                pixels[pixel] = rgb.x
                pixels[pixel + 1] = rgb.y
                pixels[pixel + 2] = rgb.z
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        patches.setObject(image, forKey: key, cost: pixels.count)
        return image
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        let size = CGFloat(Self.side) / contentsScale
        let region = bounds.isEmpty ? .zero : CGRect(
            x: bounds.minX / size, y: bounds.minY / size, width: bounds.width / size, height: bounds.height / size
        ).integral
        guard region != tileRegion || size != tileSize else { return }
        tileRegion = region
        tileSize = size

        // Let Core Animation composite the images. Resizing within the same tile
        // region clips the existing layers without drawing a backdrop-sized image.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let columns = Int(region.minX)..<Int(region.maxX)
        let rows = Int(region.minY)..<Int(region.maxY)
        for (key, tile) in tiles where !columns.contains(key.x) || !rows.contains(key.y) {
            tile.removeFromSuperlayer()
            tiles.removeValue(forKey: key)
        }
        for row in rows {
            for column in columns {
                let key = SIMD2(column, row)
                let tile: CALayer
                if let existing = tiles[key] {
                    guard existing.contentsScale != contentsScale else { continue }
                    tile = existing
                } else {
                    guard let image = Self.patch(column: column, row: row) else { continue }
                    tile = CALayer()
                    tile.contents = image
                    tile.magnificationFilter = .nearest
                    tile.minificationFilter = .nearest
                    addSublayer(tile)
                    tiles[key] = tile
                }
                tile.contentsScale = contentsScale
                tile.frame = CGRect(x: CGFloat(column) * size, y: CGFloat(row) * size, width: size, height: size)
            }
        }
    }
}

class ColoredVisualEffectView: NSVisualEffectView {
    // Dedicated backing view that carries the resolved color fill.
    private let colorView = NSView()
    private let paletteLayer = NavigationPaletteLayer()
    private var themeSubscription: AnyCancellable?
    private weak var subscribedProvider: ThemeStateProvider?
    private var renderedAppearance: Appearance?
    private var renderedPaletteColors: [NSColor]?

    /// Opt in only for navigation backdrops; ordinary themed surfaces keep
    /// resolving their existing semantic solid color.
    var usesThemePalette = false {
        didSet { updateColor() }
    }

    /// Align split navigation backdrops to one continuous palette.
    weak var paletteCoordinateView: NSView? {
        didSet { needsLayout = true }
    }

    /// Static background color synced onto the backing view.
    /// The alpha channel still participates in the visual-effect blend.
    var backgroundColor: NSColor? {
        didSet {
            updateColor()
        }
    }
    
    private var staticPaletteColors: [NSColor]?
    private var staticPaletteNoise: Double = 0

    /// Static fill for backdrops that render an explicit theme rather than
    /// their window's. The gradient and grain land in the same update as the
    /// base color so appearance ramps start with the full fill.
    func setStaticFill(_ color: NSColor, paletteColors: [NSColor]?, noise: Double = 0) {
        staticPaletteColors = paletteColors
        staticPaletteNoise = noise
        // Assigned last: its observer runs the single color update.
        backgroundColor = color
    }

    /// Theme-driven background color. Takes precedence over `backgroundColor`.
    var themedBackgroundColor: ThemedColor? {
        didSet {
            if themedBackgroundColor != nil {
                subscribeToThemeChanges()
            } else {
                themeSubscription?.cancel()
                themeSubscription = nil
            }
            updateColor()
        }
    }
    
    /// Optional alpha override applied after color resolution.
    var colorAlphaComponent: CGFloat? {
        didSet {
            updateColor()
        }
    }

    // MARK: - Overrides

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }
    
    deinit {
        themeSubscription?.cancel()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keep the color view behind all visual-effect content.
        if colorView.superview != self {
            addSubview(colorView, positioned: .below, relativeTo: nil)
        }
        if themedBackgroundColor != nil {
            themeSubscription?.cancel()
            themeSubscription = nil
            subscribedProvider = nil
            subscribeToThemeChanges()
        }
        updateColor()
    }

    private func commonInit() {
        colorView.wantsLayer = true
        colorView.layer?.masksToBounds = true
        colorView.layer?.backgroundColor = makeBackgroundColor().cgColor
        paletteLayer.isHidden = true
        colorView.layer?.addSublayer(paletteLayer)
        
        colorView.autoresizingMask = [.width, .height]
        colorView.frame = self.bounds
        
        addSubview(colorView, positioned: .below, relativeTo: nil)
    }
    
    /// Re-resolves the theme provider this view follows. The provider is
    /// found through the responder chain, so a view whose provider changes
    /// without the view moving — the shell's sidebar backdrop when the
    /// presented session changes — asks for it again here.
    func rebindThemeProvider() {
        guard themedBackgroundColor != nil else { return }
        themeSubscription?.cancel()
        themeSubscription = nil
        subscribedProvider = nil
        subscribeToThemeChanges()
        updateColor()
    }

    private func subscribeToThemeChanges() {
        let provider = themeStateProvider
        if let subscribedProvider, subscribedProvider === provider, themeSubscription != nil {
            return
        }
        
        subscribedProvider = provider
        themeSubscription = provider.themeAppearancePublisher
            .map { _ in () }
        .sink { [weak self] _ in
            if Thread.isMainThread {
                self?.updateColor()
            } else {
                DispatchQueue.main.async { [weak self] in self?.updateColor() }
            }
        }
    }

    private func updateColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let provider = themeStateProvider
        let appearance = provider.currentAppearance
        let changesAppearance = renderedAppearance.map { $0 != appearance } ?? false
        renderedAppearance = appearance
        let previousFill = changesAppearance ? presentedFill : nil
        // Keep a layered fill on navigation backdrops even for a solid theme,
        // so Space switches can fade accents in and out on the same clock.
        let resolvesThemePalette = usesThemePalette && themedBackgroundColor != nil
        let noise = resolvesThemePalette ? provider.currentTheme.navigationNoise : staticPaletteNoise
        let navigationColors = resolvesThemePalette
            ? provider.currentTheme.navigationColors(for: appearance) ?? [makeBackgroundColor()]
            : staticPaletteColors ?? (noise > 0 ? [makeBackgroundColor()] : nil)
        if let navigationColors {
            colorView.layer?.backgroundColor = nil
            let colors = navigationColors.map {
                $0.withAlphaComponent(colorAlphaComponent ?? $0.alphaComponent)
            }
            if colors != renderedPaletteColors {
                paletteLayer.setColors(colors)
                renderedPaletteColors = colors
            }
            paletteLayer.setNoise(noise)
            paletteLayer.isHidden = false
        } else {
            paletteLayer.isHidden = true
            renderedPaletteColors = nil
            colorView.layer?.backgroundColor = makeBackgroundColor().cgColor
        }
        guard changesAppearance, let previousFill, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        animateFill(from: previousFill, duration: 0.3, startTime: CACurrentMediaTime(),
                    timing: CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1), key: "phi.appearanceRamp")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paletteLayer.frame = paletteCoordinateView.map {
            colorView.convert($0.bounds, from: $0)
        } ?? colorView.bounds
        CATransaction.commit()
    }

    /// The fill as it shows right now, including any running layer animation.
    var presentedFill: NavigationPaletteLayer.Fill? {
        if !paletteLayer.isHidden { return paletteLayer.presentedFill }
        guard let layer = colorView.layer,
              let color = layer.presentation()?.backgroundColor ?? layer.backgroundColor else { return nil }
        return NavigationPaletteLayer.Fill(primary: color)
    }

    var presentedFillColor: CGColor? { presentedFill?.primary }

    /// Core Animation keeps the fill ramp in step with the caller's clock.
    func animateFill(from: NavigationPaletteLayer.Fill, duration: TimeInterval, startTime: CFTimeInterval,
                     timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut),
                     key: String = "phi.fillRamp") {
        guard duration > 0 else { return }
        if !paletteLayer.isHidden {
            paletteLayer.animate(from: from, duration: duration, startTime: startTime, timing: timing, key: key)
        } else if let layer = colorView.layer {
            let ramp = CABasicAnimation(keyPath: "backgroundColor")
            ramp.fromValue = from.primary
            ramp.toValue = layer.backgroundColor
            ramp.duration = duration
            ramp.timingFunction = timing
            ramp.beginTime = layer.convertTime(startTime, from: nil)
            layer.add(ramp, forKey: key)
        }
    }

    private func makeBackgroundColor() -> NSColor {
        // Prefer the theme-driven color when present.
        if let themedColor = themedBackgroundColor {
            let resolvedColor = themedColor.resolve(in: self)
            if let alpha = colorAlphaComponent {
                return resolvedColor.withAlphaComponent(alpha)
            }
            return resolvedColor
        }
        
        // Fall back to the static background color.
        guard let backgroundColor else {
            return .clear
        }
        if let alpha = colorAlphaComponent {
            return backgroundColor.withAlphaComponent(alpha)
        }
        return backgroundColor
    }
}

/// A plain view whose themed vibrancy backdrop is its bottom-most subview
/// rather than the view itself, so turning the backdrop off hides only that
/// subview. An `NSVisualEffectView` root could hide its material only behind
/// a `maskImage`, which AppKit re-renders at the view's full size on every
/// resize; each masked page-area view then stalled the sidebar's collapse
/// animation on every frame.
class BackdropContainerView: NSView {
    /// Created the first time the view paints a backdrop, so a view that
    /// never paints one (a hosted session's page tree) never has one.
    private(set) var backdrop: ColoredVisualEffectView?
    private let configureBackdrop: (ColoredVisualEffectView) -> Void

    var paintsBackdrop: Bool {
        didSet {
            guard paintsBackdrop != oldValue else { return }
            applyBackdropPainting()
        }
    }

    init(paintsBackdrop: Bool = true,
         configureBackdrop: @escaping (ColoredVisualEffectView) -> Void = BackdropContainerView.configureNavigationBackdrop) {
        self.paintsBackdrop = paintsBackdrop
        self.configureBackdrop = configureBackdrop
        super.init(frame: .zero)
        wantsLayer = true
        applyBackdropPainting()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// An unhandled scroll passes up the responder chain, to the owning view
    /// controller (the sidebar's swipe-to-switch-Space handler), as it did
    /// while the root was an `NSVisualEffectView`. A plain `NSView` would
    /// instead hand it to the view behind it under the pointer.
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    static func configureNavigationBackdrop(_ backdrop: ColoredVisualEffectView) {
        backdrop.themedBackgroundColor = .windowOverlayBackground
        backdrop.usesThemePalette = true
        backdrop.material = .fullScreenUI
    }

    private func applyBackdropPainting() {
        if paintsBackdrop, backdrop == nil {
            let backdrop = BackdropEffectView(frame: bounds)
            backdrop.autoresizingMask = [.width, .height]
            configureBackdrop(backdrop)
            addSubview(backdrop, positioned: .below, relativeTo: nil)
            self.backdrop = backdrop
        }
        backdrop?.isHidden = !paintsBackdrop
    }
}

/// Leaves hits to its container, which received them while it was itself
/// the visual-effect view.
private final class BackdropEffectView: ColoredVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
