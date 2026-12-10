// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// A Space's theme as the core keeps it (docs/phi-data-core.md, "The Space
/// themes"): the members of `SpaceAppearance` that the app reads. The
/// opacities are not read: the app's windows use the standard overlay alpha.
struct DataCoreSpaceTheme: Equatable, Sendable {
    /// The pinned theme; nil follows the global theme.
    var themeId: String?
    var overlayLightSaturation: Double?
    var overlayDarkSaturation: Double?
    var windowBackgroundDarkSaturation: Double?
    var pureThemeSlider: Double?
    var palette: Palette?

    struct Palette: Equatable, Sendable {
        var hue: Double
        var saturation: Double
        var brightness: Double
        var harmony: Phi_Host_V1_PaletteHarmony
        var macJSON: String?
    }

    static let none = DataCoreSpaceTheme()

    init(themeId: String? = nil, overlayLightSaturation: Double? = nil, overlayDarkSaturation: Double? = nil,
         windowBackgroundDarkSaturation: Double? = nil, pureThemeSlider: Double? = nil, palette: Palette? = nil) {
        self.themeId = themeId
        self.overlayLightSaturation = overlayLightSaturation
        self.overlayDarkSaturation = overlayDarkSaturation
        self.windowBackgroundDarkSaturation = windowBackgroundDarkSaturation
        self.pureThemeSlider = pureThemeSlider
        self.palette = palette
    }

    init(_ appearance: Phi_Host_V1_SpaceAppearance?) {
        guard let appearance else {
            self.init()
            return
        }
        self.init(
            themeId: appearance.hasTheme ? appearance.theme : nil,
            overlayLightSaturation: appearance.hasOverlayLightSaturation ? appearance.overlayLightSaturation : nil,
            overlayDarkSaturation: appearance.hasOverlayDarkSaturation ? appearance.overlayDarkSaturation : nil,
            windowBackgroundDarkSaturation: appearance.hasWindowBackgroundDarkSaturation
                ? appearance.windowBackgroundDarkSaturation : nil,
            pureThemeSlider: appearance.hasPureThemeSlider ? appearance.pureThemeSlider : nil,
            palette: appearance.hasPalette
                ? Palette(hue: appearance.palette.hue, saturation: appearance.palette.saturation,
                          brightness: appearance.palette.brightness, harmony: appearance.palette.harmony,
                          macJSON: appearance.palette.hasMacJson ? appearance.palette.macJson : nil)
                : nil)
    }

    /// Whether the Space's windows must pin its own theme.
    var isCustomized: Bool {
        palette != nil || themeId != nil || overlayLightSaturation != nil || overlayDarkSaturation != nil
            || windowBackgroundDarkSaturation != nil || pureThemeSlider != nil
    }

    /// What `SetSpaceTheme` leaves: the pin (or none), and no palette; the
    /// saturations and the slider stay, as the native `setTheme` does.
    func pinning(_ themeId: String?) -> DataCoreSpaceTheme {
        var next = self
        next.themeId = themeId
        next.palette = nil
        return next
    }

    /// What `SetSpacePresentation` leaves, by the core's rules: with a
    /// palette, the slider and the saturations edit the palette; without one,
    /// their own values (clamped; the dark saturation also sets the dark
    /// window background).
    func presenting(_ value: DataCoreSpacePresentation) -> DataCoreSpaceTheme {
        var next = self
        switch value {
        case .palette(let palette):
            next.palette = Palette(hue: Self.hue(palette.hue), saturation: Self.unit(palette.saturation),
                                   brightness: Self.unit(palette.brightness), harmony: palette.harmony, macJSON: palette.macJSON)
        case .pureThemeSlider(let slider):
            if var palette = next.palette {
                let brightness = Self.unit(1 - slider / 100)
                if palette.brightness != brightness { palette.macJSON = nil }
                palette.brightness = brightness
                next.palette = palette
            } else {
                let clamped = min(max(slider, 0), 100)
                next.pureThemeSlider = clamped == 0 ? 0 : clamped
            }
        case .overlayLightSaturation(let saturation), .overlayDarkSaturation(let saturation):
            let clamped = min(max(saturation, 0.1), 0.9)
            if var palette = next.palette {
                let position = Self.unit((clamped - 0.1) / (0.9 - 0.1) * 100 / 100)
                if palette.saturation != position { palette.macJSON = nil }
                palette.saturation = position
                next.palette = palette
            } else if case .overlayLightSaturation = value {
                next.overlayLightSaturation = clamped
            } else {
                next.overlayDarkSaturation = clamped
                next.windowBackgroundDarkSaturation = clamped
            }
        }
        return next
    }

    private static func hue(_ value: Double) -> Double {
        value.isFinite ? value - value.rounded(.down) : 0
    }

    private static func unit(_ value: Double) -> Double {
        (!value.isFinite || value <= 0) ? 0 : min(value, 1)
    }
}

/// One appearance edit of a Space (`SetSpacePresentation`).
enum DataCoreSpacePresentation: Equatable, Sendable {
    case pureThemeSlider(Double)
    case overlayLightSaturation(Double)
    case overlayDarkSaturation(Double)
    case palette(DataCoreSpaceTheme.Palette)
}

extension DataCoreSpaceRows {
    /// Each Space's theme in the strip, or nil while it is not loaded.
    static func themes(_ strip: DataCoreSpaceStrip?) -> [String: DataCoreSpaceTheme]? {
        strip.map { strip in
            Dictionary(strip.spaces.map { ($0.id, DataCoreSpaceTheme($0.appearance)) },
                       uniquingKeysWith: { first, _ in first })
        }
    }

    /// The Spaces whose theme differs between two deliveries, a Space that
    /// came or went included.
    static func themeChanges(_ old: [String: DataCoreSpaceTheme],
                             _ new: [String: DataCoreSpaceTheme]) -> Set<String> {
        Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
    }

    /// A delivery's themes with the themes of the app's runtime Spaces kept:
    /// an Incognito Space has no row in the core, so its theme lives only in
    /// the app for as long as the Space does, as its Space does.
    static func keepingRuntimeThemes(_ delivered: [String: DataCoreSpaceTheme],
                                     from current: [String: DataCoreSpaceTheme],
                                     isRuntime: (String) -> Bool) -> [String: DataCoreSpaceTheme] {
        var themes = delivered
        for (space, theme) in current where isRuntime(space) && themes[space] == nil {
            themes[space] = theme
        }
        return themes
    }

    /// The Spaces that the app pins to the global theme at the first delivery
    /// of a launch, as `migrateLegacyFollowGlobalPinsIfNeeded` does: every
    /// Space without a pinned theme that `skips` does not exclude (agent
    /// Spaces), in the strip's order.
    static func unpinned(_ spaces: [String], themes: [String: DataCoreSpaceTheme],
                         skips: (String) -> Bool) -> [String] {
        spaces.filter { themes[$0]?.themeId == nil && !skips($0) }
    }
}

extension DataCoreSpaceCommands {
    /// Pins `themeId` (nil follows the global theme) with the colour that
    /// the host resolved for it.
    static func setTheme(space: String, themeId: String?, resolvedColorHex: String) -> Fill {
        { command in
            command.setSpaceTheme.space = space
            if let themeId {
                command.setSpaceTheme.pinned.theme = themeId
                command.setSpaceTheme.pinned.resolvedColorHex = resolvedColorHex
            }
        }
    }

    static func presentation(space: String, _ value: DataCoreSpacePresentation) -> Fill {
        { command in
            command.setSpacePresentation.space = space
            switch value {
            case .pureThemeSlider(let v): command.setSpacePresentation.pureThemeSlider = v
            case .overlayLightSaturation(let v): command.setSpacePresentation.overlayLightSaturation = v
            case .overlayDarkSaturation(let v): command.setSpacePresentation.overlayDarkSaturation = v
            case .palette(let p):
                var palette = Phi_Host_V1_ThemePalette()
                palette.hue = p.hue
                palette.saturation = p.saturation
                palette.brightness = p.brightness
                palette.harmony = p.harmony
                if let json = p.macJSON { palette.macJson = json }
                command.setSpacePresentation.themePalette = palette
            }
        }
    }
}

/// The creations of the bound account's Spaces that are in flight, so that a
/// write that names a Space just created (its theme, set right after) goes
/// after the creation. One per mount.
final class DataCoreSpaceCreations: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]

    func started(_ space: String, _ task: Task<Void, Never>) {
        lock.withLock { running[space] = task }
    }

    func finished(_ space: String) {
        lock.withLock { _ = running.removeValue(forKey: space) }
    }

    /// Waits for the creation of `space` when one is in flight.
    func settled(_ space: String) async {
        let task = lock.withLock { running[space] }
        await task?.value
    }
}

/// Whether a write of the core took effect (`changed`): what a caller that
/// waits for the answer acts on. A rejection, `unchanged`, a write that was
/// not sent (nil) and a failure are not taken.
enum DataCoreSpaceWrites {
    static func taken(_ outcome: Phi_Host_V1_Outcome?) -> Bool {
        if case .changed? = outcome?.kind { return true }
        return false
    }
}

extension DataCoreSpaceWriter {
    /// Pins a theme through the write path. The Space need not be in the
    /// model yet: a creation of it in flight is waited for first.
    func setTheme(space: String, themeId: String?, resolvedColorHex: String,
                  creations: DataCoreSpaceCreations?) async throws -> Phi_Host_V1_Outcome? {
        await creations?.settled(space)
        return try await model.write(decide: {
            DataCoreSpaceCommands.setTheme(space: space, themeId: themeId, resolvedColorHex: resolvedColorHex)
        })
    }

    /// Pins a theme and keeps the Space's palette: `SetSpaceTheme` drops a
    /// palette, as a theme that the user chooses must, so the palette is
    /// written back as it was, its text included, right after the pin. For
    /// the pin that the app makes by itself at a launch
    /// (`migrateLegacyFollowGlobalPinsIfNeeded`), through which the legacy
    /// store kept the palette. Answers the pin's outcome when the pin was not
    /// taken, else the palette's.
    func setThemeKeepingPalette(space: String, themeId: String, resolvedColorHex: String,
                                palette: DataCoreSpaceTheme.Palette,
                                creations: DataCoreSpaceCreations?) async throws -> Phi_Host_V1_Outcome? {
        let pinned = try await setTheme(space: space, themeId: themeId, resolvedColorHex: resolvedColorHex,
                                        creations: creations)
        guard DataCoreSpaceWrites.taken(pinned) else { return pinned }
        return try await setPresentation(space: space, .palette(palette), creations: creations)
    }

    /// One appearance edit through the write path, after a creation of the
    /// Space in flight.
    func setPresentation(space: String, _ value: DataCoreSpacePresentation,
                         creations: DataCoreSpaceCreations?) async throws -> Phi_Host_V1_Outcome? {
        await creations?.settled(space)
        return try await model.write(decide: { DataCoreSpaceCommands.presentation(space: space, value) })
    }
}
