// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class ThemePaletteTests: XCTestCase {
    func testWindowBackgroundStaysNeutralAcrossThemesAndAdjustments() {
        let custom = Theme(id: "custom-background", name: "Custom Background")
        custom.setColor(light: .red, dark: .blue, for: .windowBackground)
        let palette = ThemePalette(hue: 0.6, saturation: 0.8, colorCount: 3)

        for base in Theme.builtInThemes + [.incognito, custom] {
            let variants = [
                base,
                palette.applying(to: base),
                base.makeSnapshot().makeTheme(),
                ThemeColorAdjustment.applyingSaturation(
                    light: 0.9, dark: 0.9, darkWindowBackground: 0.9, to: base
                ),
                ThemeColorAdjustment.applyingPureBrightness(sliderValue: 100, to: base)
            ]
            for theme in variants {
                XCTAssertEqual(theme.colorPair(for: .windowBackground),
                               ColorPair(light: NSColor(hex: 0xFFFFFF), dark: NSColor(hex: 0x212121)))
                XCTAssertEqual(ThemedColor.windowBackground.resolve(theme: theme, appearance: .light),
                               NSColor(hex: 0xFFFFFF))
                XCTAssertEqual(ThemedColor.windowBackground.resolve(theme: theme, appearance: .dark),
                               NSColor(hex: 0x212121))
            }
        }
    }

    func testSettingsIndicatorUsesSavedLegacyColorsWithoutCreatingPalette() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = Account(userID: "theme-indicator-test-" + UUID().uuidString)
        let store = LocalStore(account: account, storeDirectoryURL: directory, presentsCompatibilityAlerts: false)
        account.localStorage = store
        let manager = SpaceManager.makeForTesting(boundTo: account)
        let spaceId = "legacy-theme-space"
        let registry = ThemeManager.shared
        let previous = registry.registeredThemes[Theme.mint.id]
        defer {
            if let previous { registry.registerTheme(previous) }
        }

        // A pre-palette saved theme can differ from the built-in preset.
        let saved = Theme.mint.duplicating()
        saved.setColor(light: NSColor(hue: 0.73, saturation: 0.4, brightness: 0.92, alpha: 0.8),
                       dark: NSColor(hue: 0.67, saturation: 0.5, brightness: 0.31, alpha: 0.8),
                       for: .windowOverlayBackground)
        let data = try JSONEncoder().encode(saved.makeSnapshot())
        registry.registerTheme(try JSONDecoder().decode(ThemeSnapshot.self, from: data)
            .makeTheme(matching: Theme.mint))
        account.userDefaults.setSpaceThemeIds([spaceId: saved.id])
        manager.setOverlaySaturation(0.27, forSpaceId: spaceId, appearance: .light)
        manager.setOverlaySaturation(0.61, forSpaceId: spaceId, appearance: .dark)

        for (appearance, saturation) in [(Appearance.light, CGFloat(0.27)), (.dark, CGFloat(0.61))] {
            let colors = ThemeColorSettingsRow.indicatorColors(
                theme: manager.resolvedTheme(forSpaceId: spaceId), appearance: appearance)
            XCTAssertEqual(colors.count, 1)
            let actual = try XCTUnwrap(colors[0].usingColorSpace(.sRGB))
            let expected = try XCTUnwrap(saved.color(for: .windowOverlayBackground, appearance: appearance)
                .usingColorSpace(.sRGB))
            XCTAssertEqual(actual.hueComponent, expected.hueComponent, accuracy: 0.00001)
            XCTAssertEqual(actual.brightnessComponent, expected.brightnessComponent, accuracy: 0.00001)
            XCTAssertEqual(actual.saturationComponent, saturation, accuracy: 0.00001)
            XCTAssertEqual(actual.alphaComponent, 1)
        }
        XCTAssertNil(manager.themePalette(forSpaceId: spaceId))
        try await store.closeForAccountDirectoryRemoval()
        try FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: account.userDataStorage)
    }

    func testSettingsIndicatorShowsPaletteGradientInBothAppearances() {
        for harmony in ThemePalette.Harmony.allCases {
            let palette = ThemePalette(hue: 0.85, saturation: 0.65, harmony: harmony)
            for appearance in [Appearance.light, .dark] {
                let colors = ThemeColorSettingsRow.indicatorColors(
                    theme: palette.applying(to: .mint), appearance: appearance)
                let endpoints = palette.colors(for: appearance).map { $0.withAlphaComponent(1) }
                XCTAssertEqual(colors.first, endpoints.first)
                XCTAssertEqual(colors.last, endpoints.last)
                XCTAssertEqual(colors.count, harmony.colorCount)
            }
        }
    }

    func testRebindingUnchangedThemeSourceDoesNotInvalidateReusedRows() {
        let configuration = BrowserThemeConfiguration(
            currentTheme: ThemeManager.shared.currentTheme,
            userAppearanceChoice: .light,
            mirrorsSharedTheme: false,
            mirrorsSharedAppearance: false
        )
        let first = BrowserThemeContext(configuration: configuration)
        let second = BrowserThemeContext(configuration: configuration)
        let observer = ThemeObserver(themeSource: first)
        drainThemeUpdates()
        var changes = 0
        let subscription = observer.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        for _ in 0..<100 { observer.rebind(to: first) }
        drainThemeUpdates()
        XCTAssertEqual(changes, 0)

        // A different window must still replace the subscription even when
        // its initial appearance matches the old window.
        observer.rebind(to: second)
        drainThemeUpdates()
        first.setUserAppearanceChoice(.dark)
        drainThemeUpdates()
        XCTAssertEqual(observer.appearance, .light)
        second.setUserAppearanceChoice(.dark)
        drainThemeUpdates()
        XCTAssertEqual(observer.appearance, .dark)
    }

    func testCenterSnapCentersEveryLinkedHandleAndPreservesPaletteSettings() {
        for harmony in ThemePalette.Harmony.allCases {
            let count = harmony.colorCount
            let original = ThemePalette(hue: 0.73, saturation: 0.8, brightness: 0.4, harmony: harmony)
            for draggedIndex in 0..<count {
                for point in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.524, y: 0.5), CGPoint(x: 0.49, y: 0.51)] {
                    let snapped = original.movingHandle(at: draggedIndex, to: point, snappingToCenter: true)
                    XCTAssertEqual(snapped.hue, original.hue)
                    XCTAssertEqual(snapped.colorCount, count)
                    XCTAssertEqual(snapped.harmony, harmony)
                    XCTAssertEqual(snapped.brightness, original.brightness)
                    XCTAssertEqual(snapped.saturation, 0)
                    for index in 0..<count {
                        XCTAssertEqual(snapped.handlePosition(at: index), CGPoint(x: 0.5, y: 0.5))
                    }
                }
            }
        }
    }

    func testCenteredPaletteUsesDefaultAccentRegardlessOfRetainedHueOrBase() {
        let tinted = ThemePalette(hue: 0.3, saturation: 0.5)
        XCTAssertNotEqual(tinted.applying(to: .mint).colorPair(for: .themeColor), DefaultColors.themeColor)
        // Editor previews layer the new palette over a theme that already
        // carries the stored palette's accent.
        for base in [Theme.mint, tinted.applying(to: .mint)] {
            for hue in [0.0, 0.3, 0.73] {
                let theme = ThemePalette(hue: hue, saturation: 0).applying(to: base)
                XCTAssertEqual(theme.colorPair(for: .themeColor), DefaultColors.themeColor)
                XCTAssertEqual(theme.colorPair(for: .themeColorOnHover), DefaultColors.themeColorOnHover)
            }
        }
    }

    func testCenterSnapIsSmallCircularAndDoesNotFlattenColorSampling() {
        let original = ThemePalette(hue: 0.4, saturation: 0.7, colorCount: 3)
        for point in [CGPoint(x: 0.526, y: 0.5), CGPoint(x: 0.524, y: 0.524)] {
            let moved = original.movingHandle(at: 1, to: point, snappingToCenter: true)
            XCTAssertGreaterThan(moved.saturation, 0)
            XCTAssertEqual(moved, original.movingHandle(at: 1, to: point))
            XCTAssertEqual(moved.handlePosition(at: 1).x, point.x, accuracy: 0.000001)
            XCTAssertEqual(moved.handlePosition(at: 1).y, point.y, accuracy: 0.000001)
        }
        let nearCenter = CGPoint(x: 0.51, y: 0.5)
        XCTAssertEqual(original.movingHandle(at: 0, to: nearCenter, snappingToCenter: true).saturation, 0)
        XCTAssertGreaterThan(original.movingHandle(at: 0, to: nearCenter).saturation, 0)
        XCTAssertGreaterThan(original.color(at: nearCenter, appearance: .light).saturationComponent, 0,
                             "Rendering must remain continuous inside the interaction snap radius.")
        let centered = original.movingHandle(at: 2, to: nearCenter, snappingToCenter: true)
        let destination = CGPoint(x: 0.7, y: 0.4)
        XCTAssertEqual(centered.movingHandle(at: 2, to: destination, snappingToCenter: true),
                       original.movingHandle(at: 2, to: destination),
                       "Dragging beyond the snap radius must resume normal linked tracking.")
    }

    func testColorCountBoundsAndHarmony() {
        let palette = ThemePalette(hue: 0.9, saturation: 0.6)
        XCTAssertEqual(palette.settingColorCount(0).colorCount, 1)
        XCTAssertEqual(palette.settingColorCount(4).colorCount, 3)
        let complementary = palette.settingColorCount(2)
        XCTAssertEqual(complementary.hue(at: 1), 0.4, accuracy: 0.000001)
        let splitComplementary = palette.settingColorCount(3)
        XCTAssertEqual(splitComplementary.hue(at: 0), palette.hue)
        XCTAssertEqual(splitComplementary.hue(at: 1), 0.3166666667, accuracy: 0.000001)
        XCTAssertEqual(splitComplementary.hue(at: 2), 0.4833333333, accuracy: 0.000001)
    }

    func testSplitComplementaryNeighborsWrapAcrossTheHueBoundary() {
        let nearCyan = ThemePalette(hue: 0.52, saturation: 0.8, colorCount: 3)
        XCTAssertEqual(nearCyan.hue(at: 1), 0.9366666667, accuracy: 0.000001)
        XCTAssertEqual(nearCyan.hue(at: 2), 0.1033333333, accuracy: 0.000001)
        let distance = (nearCyan.hue(at: 2) - nearCyan.hue(at: 1) + 1)
            .truncatingRemainder(dividingBy: 1)
        XCTAssertEqual(distance, 60 / 360, accuracy: 0.000001)
    }

    func testDraggingAnyHandleMovesEntireHarmonyToThePointer() {
        for harmony in ThemePalette.Harmony.allCases {
            let count = harmony.colorCount
            for index in 0..<count {
                let original = ThemePalette(hue: 0.93, saturation: 0.5, harmony: harmony)
                let destination = ThemePalette(hue: 0.08, saturation: 0.8, harmony: harmony)
                let pointer = destination.handlePosition(at: index)
                let moved = original.movingHandle(at: index, to: pointer)
                XCTAssertEqual(moved.hue, destination.hue, accuracy: 0.000001)
                XCTAssertEqual(moved.saturation, destination.saturation, accuracy: 0.000001)
                XCTAssertEqual(moved.brightness, original.brightness)
                XCTAssertEqual(moved.harmony, harmony)
                for other in 0..<count {
                    XCTAssertEqual(moved.hue(at: other), destination.hue(at: other), accuracy: 0.000001)
                    XCTAssertEqual(moved.handlePosition(at: other).x, destination.handlePosition(at: other).x, accuracy: 0.000001)
                    XCTAssertEqual(moved.handlePosition(at: other).y, destination.handlePosition(at: other).y, accuracy: 0.000001)
                }
            }
        }
    }

    func testAnalogousColorsStayFortyDegreesApartAcrossTheHueBoundary() {
        let palette = ThemePalette(hue: 0.96, saturation: 0.65, brightness: 0.4, harmony: .analogous)
        XCTAssertEqual(palette.colorCount, 2)
        XCTAssertEqual(palette.hue(at: 0), 0.96, accuracy: 0.000001)
        XCTAssertEqual(palette.hue(at: 1), (0.96 + 40 / 360 - 1), accuracy: 0.000001)
        XCTAssertEqual(palette.rotatingHue(by: 0.1).harmony, .analogous)
        XCTAssertEqual(palette.settingBrightness(0.8).harmony, .analogous)
        for harmony in ThemePalette.Harmony.allCases {
            let switched = palette.settingHarmony(harmony)
            XCTAssertEqual(switched.hue, palette.hue)
            XCTAssertEqual(switched.saturation, palette.saturation)
            XCTAssertEqual(switched.brightness, palette.brightness)
            XCTAssertEqual(switched.harmony, harmony)
        }
    }

    func testEveryHarmonySurvivesEncodingAndLegacyCountsKeepTheirMeaning() throws {
        for harmony in ThemePalette.Harmony.allCases {
            let palette = ThemePalette(hue: 0.7, saturation: 0.45, brightness: 0.6, harmony: harmony)
            let encoded = try JSONEncoder().encode(palette)
            XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: encoded), palette)
        }
        for (count, harmony) in [(1, ThemePalette.Harmony.single), (2, .complementary), (3, .splitComplementary)] {
            let old = Data("{\"version\":2,\"hue\":0.4,\"saturation\":0.6,\"brightness\":0.7,\"colorCount\":\(count)}".utf8)
            let decoded = try JSONDecoder().decode(ThemePalette.self, from: old)
            XCTAssertEqual(decoded.harmony, harmony)
            XCTAssertEqual(decoded.brightness, 0.7)
        }
        let unknown = Data(#"{"version":3,"hue":0.4,"saturation":0.6,"brightness":0.7,"colorCount":2,"harmony":"unknown"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: unknown).harmony, .complementary)
    }

    func testFieldCenterAndOutsideDragsAreStable() {
        let palette = ThemePalette(hue: 0.7, saturation: 0.5, colorCount: 3)
        let center = palette.movingHandle(at: 2, to: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(center.hue, palette.hue, accuracy: 0.000001)
        XCTAssertEqual(center.saturation, 0)
        let outside = palette.movingHandle(at: 1, to: CGPoint(x: -10, y: 20))
        XCTAssertEqual(outside.saturation, 1)
        for index in 0..<3 {
            let point = outside.handlePosition(at: index)
            XCTAssertTrue((0...1).contains(point.x))
            XCTAssertTrue((0...1).contains(point.y))
        }
    }

    func testPaletteSurvivesAccountPreferenceReloadWithoutChangingOtherSpaces() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("defaults.plist")
        let account = Account(userID: UUID().uuidString)
        let preferences = AccountUserDefaults(account: account, storeURL: url)
        let first = ThemePalette(hue: 0.95, saturation: 0.65, brightness: 0.4, colorCount: 3)
        let second = ThemePalette(hue: 0.3, saturation: 0.2, brightness: 0.8, harmony: .analogous)
        XCTAssertTrue(preferences.setSpaceThemePalettes(["first": first, "second": second]))
        let reloaded = AccountUserDefaults(account: account, storeURL: url)
        XCTAssertEqual(reloaded.spaceThemePalettes(), ["first": first, "second": second])
        var palettes = reloaded.spaceThemePalettes()
        palettes["first"] = first.rotatingHue(by: 0.2)
        XCTAssertTrue(reloaded.setSpaceThemePalettes(palettes))
        XCTAssertEqual(reloaded.spaceThemePalettes()["second"], second)
        XCTAssertTrue(reloaded.spaceThemeIds().isEmpty)
    }

    func testDerivedPalettePreservesBaseAndWindowContextCopies() {
        let base = Theme(id: "palette-base", name: "Palette base")
        base.setColor(ColorPair(.red), for: .windowOverlayBackground)
        let palette = ThemePalette(hue: 0.2, saturation: 0.7, colorCount: 3)
        let derived = palette.applying(to: base)
        XCTAssertNil(base.navigationPalette)
        XCTAssertEqual(base.color(for: .windowOverlayBackground, appearance: .light).redComponent, 1)
        XCTAssertEqual(ThemeColorAdjustment.applyingStandardAlpha(to: derived).navigationPalette, palette)
        for appearance in [Appearance.light, .dark] {
            XCTAssertEqual(palette.colors(for: appearance).count, 3)
            XCTAssertEqual(derived.windowOverlayOpacity(for: appearance), palette.resolvedOpacity(for: appearance))
            XCTAssertEqual(derived.color(for: .windowBackground, appearance: appearance).alphaComponent, 1)
            XCTAssertEqual(derived.color(for: .windowBackground, appearance: appearance),
                           base.color(for: .windowBackground, appearance: appearance),
                           "Navigation palettes must not tint ordinary page fallback backgrounds.")
        }
    }

    func testDecodedPaletteClampsInvalidCountAndComponents() throws {
        let data = Data(#"{"version":7,"hue":-0.2,"saturation":2,"brightness":-1,"colorCount":100}"#.utf8)
        let palette = try JSONDecoder().decode(ThemePalette.self, from: data)
        XCTAssertEqual(palette.hue, 0.8, accuracy: 0.000001)
        XCTAssertEqual(palette.saturation, 1)
        XCTAssertEqual(palette.brightness, 0)
        XCTAssertEqual(palette.colorCount, 3)
    }

    func testRemovedBrightnessSliderMigratesLegacyPalettesToItsRightEndpoint() throws {
        let legacy = Data(#"{"hue":0.3,"saturation":0.7,"brightness":0.2,"colorCount":3}"#.utf8)
        let palette = try JSONDecoder().decode(ThemePalette.self, from: legacy)
        XCTAssertEqual(palette.brightness, 1)
        XCTAssertEqual(palette.hue, 0.3)
        XCTAssertEqual(palette.colorCount, 3)
        let atRightEndpoint = Data(#"{"version":3,"hue":0.3,"saturation":0.7,"brightness":1,"colorCount":3}"#.utf8)
        XCTAssertEqual(palette, try JSONDecoder().decode(ThemePalette.self, from: atRightEndpoint))
        let encoded = try JSONEncoder().encode(palette)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: encoded), palette)
        XCTAssertEqual(ThemePalette(hue: 0.3, saturation: 0.7).brightness, 1)
    }

    func testVersion3PalettesKeepTheirLightBackdrop() throws {
        func decodeVersion3(hue: Double, radius: Double, brightness: Double) throws -> ThemePalette {
            try JSONDecoder().decode(ThemePalette.self, from: Data("""
                {"version":3,"hue":\(hue),"saturation":\(radius),"brightness":\(brightness),"colorCount":1}
                """.utf8))
        }
        let samples: [(hue: Double, radius: Double, brightness: Double)] = [
            (0.595, 0.25, 0.86), (0.6, 0.5, 1), (0, 1, 1), (0.33, 0.6, 0.6), (0, 0.001, 0.2),
        ]
        for sample in samples {
            let palette = try decodeVersion3(hue: sample.hue, radius: sample.radius, brightness: sample.brightness)
            let legacy = try XCTUnwrap(NSColor(hue: sample.hue, saturation: sample.radius * 0.52,
                                               brightness: 0.65 + sample.brightness * 0.35, alpha: 1).usingColorSpace(.sRGB))
            let resolved = try XCTUnwrap(palette.colors(for: .light)[0].usingColorSpace(.sRGB))
            XCTAssertEqual(resolved.alphaComponent, ThemeColorAdjustment.defaultOverlayAlpha, accuracy: 0.001)
            for (old, new) in [(legacy.redComponent, resolved.redComponent), (legacy.greenComponent, resolved.greenComponent),
                               (legacy.blueComponent, resolved.blueComponent)] {
                XCTAssertEqual(new, old, accuracy: 1.0 / 255, "\(sample)")
            }
            XCTAssertEqual(palette.hue, sample.hue, accuracy: 0.000001)
            XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: JSONEncoder().encode(palette)), palette)
        }

        let center = try decodeVersion3(hue: 0.82, radius: 0, brightness: 1)
        XCTAssertEqual(center.colorSaturation, 0, accuracy: 0.000001)
        XCTAssertEqual(center.accentColor, DefaultColors.themeColor)
        // White sits just past the light range's 0.97 lightness ceiling.
        let white = try XCTUnwrap(center.colors(for: .light)[0].usingColorSpace(.sRGB))
        for channel in [white.redComponent, white.greenComponent, white.blueComponent] {
            XCTAssertEqual(channel, 0.9775, accuracy: 0.001)
        }

        // Near-gray and too-dark handles were off-center in 2.19 and kept a hue accent there.
        for palette in [try decodeVersion3(hue: 0, radius: 0.005, brightness: 0.5),
                        try decodeVersion3(hue: 0.33, radius: 1, brightness: 0)] {
            XCTAssertNotEqual(palette.accentColor, DefaultColors.themeColor)
            XCTAssertNotEqual(palette.accentHoverColor, DefaultColors.themeColorOnHover)
            let replaced = palette.movingHandle(at: 0, to: palette.handlePosition(at: 0), snappingToCenter: true)
            XCTAssertEqual(replaced.accentColor, palette.accentColor)
        }
    }

    func testArcAppearanceRangesAndIndependentSaturation() {
        for appearance in [Appearance.light, .dark] {
            for radius in [0.0, 0.25, 0.5, 1.0] {
                for hue in [0.0, 0.3, 0.6, 0.9] {
                    let palette = ThemePalette(hue: hue, saturation: radius, colorSaturation: 0.6)
                    let selected = palette.selectionColors(for: appearance)[0]
                    let lightness = (max(selected.redComponent, selected.greenComponent, selected.blueComponent)
                        + min(selected.redComponent, selected.greenComponent, selected.blueComponent)) / 2
                    let expected = appearance.isDark ? 0.02 + 0.405 * radius : 0.575 + 0.395 * radius
                    XCTAssertEqual(lightness, expected, accuracy: 0.000001)
                    XCTAssertEqual(palette.settingOpacity(0).selectionColors(for: appearance),
                                   palette.settingOpacity(1).selectionColors(for: appearance))
                }
            }
        }
    }

    func testPresetRangeSurvivesDraggingAndReloading() throws {
        for (seed, lower, upper) in [(0.16, 0.01, 0.41), (0.88, 0.63, 0.97)] {
            let halfChroma = min(seed, 1 - seed) / 2
            let seedColor = NSColor(srgbRed: seed + halfChroma, green: seed - halfChroma,
                                    blue: seed - halfChroma, alpha: 1)
            let preset = ThemePalette(presetColor: seedColor).settingOpacity(0.8)
            let center = preset.movingHandle(at: 0, to: CGPoint(x: 0.5, y: 0.5))
            let edited = center.movingHandle(at: 0, to: CGPoint(x: 1, y: 0.5))
                .settingHarmony(.analogous)
            let reloaded = try JSONDecoder().decode(ThemePalette.self, from: JSONEncoder().encode(edited))
            XCTAssertEqual(reloaded.opacity, 0.8)
            XCTAssertEqual(reloaded.harmony, .analogous)

            for appearance in [Appearance.light, .dark] {
                for (palette, expected) in [(preset, seed), (center, lower), (reloaded, upper)] {
                    let color = palette.selectionColors(for: appearance)[0]
                    XCTAssertEqual((color.redComponent + color.blueComponent) / 2, expected, accuracy: 0.000001)
                    XCTAssertEqual(color.redComponent - color.blueComponent, min(expected, 1 - expected),
                                   accuracy: 0.000001)
                }
            }
        }
    }

    func testArcIntensityCompositeMatchesReferenceChannels() {
        for (appearance, expectedAlpha) in [(Appearance.light, 0.724375), (.dark, 0.56228125)] {
            let palette = ThemePalette(hue: 0, saturation: 0)
            let color = palette.colors(for: appearance)[0]
            let raw = palette.selectionColors(for: appearance)[0]
            let alpha = 0.475
            let neutral = appearance.isDark ? 0.0 : 1.0
            XCTAssertEqual(color.alphaComponent, expectedAlpha, accuracy: 0.000001)
            for (actual, selected) in [(color.redComponent, raw.redComponent),
                                       (color.greenComponent, raw.greenComponent),
                                       (color.blueComponent, raw.blueComponent)] {
                XCTAssertEqual(actual, (selected * alpha + neutral * (expectedAlpha - alpha)) / expectedAlpha,
                               accuracy: 0.000001)
            }
        }
    }

    func testPaletteOpacityReachesSolidAndGradientBackdropLayers() throws {
        for appearance in [Appearance.light, .dark] {
            for count in [1, 3] {
                for opacity in [0.0, 0.25, 0.5, 1.0] {
                    let palette = ThemePalette(hue: 0.3, saturation: 0.4, opacity: opacity, colorCount: count)
                    let alpha = 0.2 + 0.55 * opacity
                    let expectedOpacity = alpha + min(alpha, 0.5) * (appearance.isDark ? 0.35 : 1) * (1 - alpha)
                    let theme = palette.applying(to: Theme(id: "opacity-test", name: "Opacity test"))
                    XCTAssertEqual(theme.windowOverlayOpacity(for: appearance), expectedOpacity, accuracy: 0.000001)
                    let context = BrowserThemeContext(configuration: BrowserThemeConfiguration(
                        currentTheme: theme,
                        userAppearanceChoice: appearance.isDark ? .dark : .light,
                        mirrorsSharedTheme: false, mirrorsSharedAppearance: false
                    ))
                    XCTAssertEqual(context.currentTheme.windowOverlayOpacity(for: appearance), expectedOpacity, accuracy: 0.000001)
                    context.setTheme(theme)
                    XCTAssertEqual(context.currentTheme.windowOverlayOpacity(for: appearance), expectedOpacity, accuracy: 0.000001)
                    let view = ColoredVisualEffectView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
                    view.subtreeThemeSource = context
                    view.themedBackgroundColor = .windowOverlayBackground
                    view.usesThemePalette = true
                    let layer = try XCTUnwrap(view.subviews.first?.layer?.sublayers?.first as? NavigationPaletteLayer)
                    XCTAssertEqual(Double(layer.opacity), expectedOpacity, accuracy: 0.000001,
                                   "The slider controls opacity after the accent layers are composed.")
                    let adjusted = palette.settingOpacity(1 - opacity)
                    context.setTheme(adjusted.applying(to: theme))
                    XCTAssertEqual(Double(layer.opacity), adjusted.resolvedOpacity(for: appearance), accuracy: 0.000001,
                                   "The backdrop must follow live slider previews.")
                }
            }
        }
        let legacy = Theme(id: "legacy-opacity", name: "Legacy opacity")
        legacy.setColor(light: .clear, dark: .clear, for: .windowOverlayBackground)
        XCTAssertEqual(legacy.windowOverlayOpacity(for: .dark), ThemeColorAdjustment.defaultOverlayAlpha)
    }

    func testArcIntensityPersistsAndSurvivesPaletteEdits() throws {
        let palette = ThemePalette(hue: 0.3, saturation: 0.4, opacity: 0.8, harmony: .analogous)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: JSONEncoder().encode(palette)), palette)
        XCTAssertEqual(palette.rotatingHue(by: 0.1).opacity, 0.8)
        XCTAssertEqual(palette.settingBrightness(0.7).opacity, 0.8)
        XCTAssertEqual(palette.settingHarmony(.complementary).opacity, 0.8)
        XCTAssertEqual(palette.movingHandle(at: 0, to: CGPoint(x: 0.7, y: 0.6)).opacity, 0.8)
        XCTAssertEqual(palette.movingHandle(at: 0, to: CGPoint(x: 0.5, y: 0.5), snappingToCenter: true).opacity, 0.8)
        XCTAssertEqual(palette.settingOpacity(0).colors(for: .dark)[0].alphaComponent, 0.256, accuracy: 0.000001)
        XCTAssertEqual(palette.settingOpacity(1).colors(for: .dark)[0].alphaComponent, 0.79375, accuracy: 0.000001)
        let legacy = Data(#"{"version":4,"hue":0.3,"saturation":0.4,"brightness":1,"intensity":0.8,"colorCount":1}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: legacy).opacity, 0.766, accuracy: 0.000001)

    }

    func testNoisePersistsAndCompositesOverSolidNavigationFill() throws {
        let legacy = Data(#"{"version":7,"hue":0.3,"saturation":0.4,"brightness":1,"colorCount":1}"#.utf8)
        let palette = try JSONDecoder().decode(ThemePalette.self, from: legacy)
        XCTAssertEqual(palette.noise, 0)
        let adjusted = palette.settingNoise(0.75)
        XCTAssertEqual(try JSONDecoder().decode(ThemePalette.self, from: JSONEncoder().encode(adjusted)), adjusted)
        XCTAssertEqual(adjusted.settingOpacity(0.2).settingHarmony(.analogous).noise, 0.75)
        XCTAssertEqual(adjusted.colors(for: .light), palette.colors(for: .light))
        XCTAssertEqual(palette.settingNoise(-1).noise, 0)
        XCTAssertEqual(palette.settingNoise(2).noise, 1)

        let base = Theme(id: "noise", name: "Noise")
        let theme = adjusted.applying(to: base)
        let backdrop = ColoredVisualEffectView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        backdrop.setStaticFill(theme.color(for: .windowOverlayBackground, appearance: .light),
                               paletteColors: theme.navigationColors(for: .light), noise: theme.navigationNoise)
        let layer = try XCTUnwrap(backdrop.subviews.first?.layer?.sublayers?.first as? NavigationPaletteLayer)
        let fill = try XCTUnwrap(layer.presentedFill)
        XCTAssertFalse(layer.isHidden)
        XCTAssertGreaterThan(fill.noiseOpacity, 0)
        layer.setNoise(1)
        XCTAssertGreaterThan(try XCTUnwrap(layer.presentedFill).noiseOpacity, fill.noiseOpacity)
        XCTAssertEqual(fill.primary.alpha, adjusted.resolvedOpacity(for: .light), accuracy: 0.000001)
    }

    func testGrainUsesTheBackingLayerResolution() throws {
        for scale: CGFloat in [1, 2] {
            let backing = CALayer()
            backing.contentsScale = scale
            let palette = NavigationPaletteLayer()
            backing.addSublayer(palette)
            palette.setNoise(1)
            let grain = try XCTUnwrap(palette.sublayers?.last)
            XCTAssertEqual(grain.contentsScale, scale)
            palette.frame.size = CGSize(width: 384, height: 384)
            palette.layoutIfNeeded()
            let tile = try XCTUnwrap(grain.sublayers?.first)
            XCTAssertEqual(tile.frame.width * scale, 256)
            XCTAssertEqual(tile.magnificationFilter, .nearest)
        }
    }

    func testGrainStaysStationaryAndDoesNotRepeatAcrossTheBackdrop() throws {
        let palette = NavigationPaletteLayer()
        palette.frame = CGRect(x: 0, y: 0, width: 384, height: 384)
        palette.setNoise(1)
        let grain = try XCTUnwrap(palette.sublayers?.last)

        func sample(x: Int, y: Int) throws -> [UInt8] {
            palette.layoutIfNeeded()
            let side = 32
            let context = try XCTUnwrap(CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            context.translateBy(x: -CGFloat(x), y: -CGFloat(y))
            let opacity = grain.opacity
            grain.opacity = 1
            defer { grain.opacity = opacity }
            grain.render(in: context)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return Array(UnsafeBufferPointer(start: bytes, count: side * side))
        }

        let origin = try sample(x: 0, y: 0)
        for offset in [64, 128, 256] {
            for block in [try sample(x: offset, y: 0), try sample(x: 0, y: offset)] {
                let mean = Double(block.reduce(0) { $0 + Int($1) }) / Double(block.count)
                let referenceMean = Double(origin.reduce(0) { $0 + Int($1) }) / Double(origin.count)
                XCTAssertEqual(mean, referenceMean, accuracy: 6)
                let difference = zip(origin, block).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                XCTAssertGreaterThan(difference / block.count, 20)
            }
        }
        palette.setNoise(0.5)
        let firstTile = try XCTUnwrap(grain.sublayers?.first)
        palette.frame.size = CGSize(width: 640, height: 640)
        XCTAssertEqual(try sample(x: 0, y: 0), origin)
        XCTAssertTrue(grain.sublayers?.first === firstTile)
        let expanded = try sample(x: 512, y: 512)
        XCTAssertGreaterThan(Set(expanded).count, 1)
    }

    func testCompositedGrainRemainsVisibleOnDarkAndLightBackdrops() throws {
        let side = 128
        for white in [0.19, 0.85] {
            let palette = NavigationPaletteLayer()
            palette.frame = CGRect(x: 0, y: 0, width: side, height: side)
            palette.setColors([NSColor(srgbRed: white, green: white, blue: white, alpha: 0.79)])

            func contrast(at strength: Double) throws -> Double {
                palette.setNoise(strength)
                palette.layoutIfNeeded()
                palette.sublayers?.forEach { $0.displayIfNeeded() }
                let context = try XCTUnwrap(CGContext(
                    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ))
                context.setFillColor(gray: white, alpha: 1)
                context.fill(palette.bounds)
                palette.render(in: context)
                let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                let values = (0..<(side * side)).map { Double(bytes[$0 * 4]) }
                let mean = values.reduce(0, +) / Double(values.count)
                return sqrt(values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count))
            }

            let off = try contrast(at: 0)
            let half = try contrast(at: 0.5)
            let full = try contrast(at: 1)
            XCTAssertLessThan(off, 1)
            XCTAssertGreaterThan(half, 3)
            let shadow = Float(max(0, 1 - 2 * white))
            let previousEightyPercent: Float = 0.8 * (66.0 / 255.0) * (1 + 1.8 * shadow * 0.8)
            XCTAssertEqual(try XCTUnwrap(palette.presentedFill).noiseOpacity, previousEightyPercent, accuracy: 0.00001)
            XCTAssertGreaterThan(full, 7)
            XCTAssertGreaterThan(full, half * 1.5)
            XCTAssertLessThan(full, 30)
        }
    }

    func testFieldSamplesMatchEveryLinkedHandleColor() throws {
        for brightness in [0.0, 0.35, 1.0] {
            for saturation in [0.0, 0.02, 0.5, 1.0] {
                for step in 0..<24 {
                    let palette = ThemePalette(
                        hue: Double(step) / 24, saturation: saturation,
                        brightness: brightness, colorCount: 3
                    )
                    for appearance in [Appearance.light, .dark] {
                        for (index, handle) in palette.colors(for: appearance).enumerated() {
                            let field = try XCTUnwrap(palette.color(
                                at: palette.handlePosition(at: index), appearance: appearance
                            ).usingColorSpace(.sRGB))
                            let expected = try XCTUnwrap(handle.usingColorSpace(.sRGB))
                            XCTAssertEqual(field.redComponent, expected.redComponent, accuracy: 0.000001)
                            XCTAssertEqual(field.greenComponent, expected.greenComponent, accuracy: 0.000001)
                            XCTAssertEqual(field.blueComponent, expected.blueComponent, accuracy: 0.000001)
                        }
                    }
                }
            }
        }
    }

    func testRenderedPickerGridIsTransparent() throws {
        for appearance in [Appearance.light, .dark] {
            let image = try XCTUnwrap(ThemeEditorPaletteRenderer.image(appearance: appearance))
            let bitmap = NSBitmapImageRep(cgImage: image)
            XCTAssertEqual(image.bitsPerComponent, 16)
            let empty = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0))
            let dot = try XCTUnwrap(bitmap.colorAt(x: 6, y: 6))
            XCTAssertEqual(empty.alphaComponent, 0, accuracy: 0.0001)
            XCTAssertGreaterThan(dot.alphaComponent, 0)
            XCTAssertLessThan(dot.alphaComponent, 0.11)
            let other = try XCTUnwrap(ThemeEditorPaletteRenderer.image(appearance: appearance))
            XCTAssertEqual(image.dataProvider?.data as Data?, other.dataProvider?.data as Data?)
        }
    }

    func testPickerGridSharesCachedImageAcrossRequests() {
        let rendered = expectation(description: "field rendered")
        rendered.expectedFulfillmentCount = 2
        var images: [CGImage] = []
        for _ in 0..<2 {
            ThemeEditorPaletteRenderer.field(appearance: .dark) { image in
                images.append(image)
                rendered.fulfill()
            }
        }
        wait(for: [rendered], timeout: 10)
        XCTAssertEqual(images.count, 2)
        XCTAssertTrue(images.first === images.last, "Concurrent requests share one render.")

        var cached: CGImage?
        ThemeEditorPaletteRenderer.field(appearance: .dark) { cached = $0 }
        XCTAssertTrue(cached === images.first, "Cached fields are delivered synchronously.")
    }

    private final class ThemeBroadcastMessenger: ExtensionMessagingProtocol {
        var broadcasts: [(type: String, payload: String)] = []

        func sendResponse(_ response: String, requestId: String) {}
        func sendError(_ error: String, requestId: String) {}
        func broadcast(type: String, payload: String) {
            broadcasts.append((type, payload))
        }
        func broadcastToAgent(type: String, payload: String, principalId: String) {}
    }

    func testExtensionThemeBroadcastLeavesInTheSamePassAsTheWindowTheme() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = Account(userID: "theme-broadcast-test-" + UUID().uuidString)
        let store = LocalStore(account: account, storeDirectoryURL: directory, presentsCompatibilityAlerts: false)
        let state = BrowserState(windowId: 4242, localStore: store, profileId: "Default")
        let messenger = ThemeBroadcastMessenger()
        let router = WindowThemeMessageRouter(messenger: messenger)
        router.observeWindow(state)

        let palette = ThemePalette(hue: 0.3, saturation: 0.5, colorCount: 2)
        state.themeContext.setTheme(palette.applying(to: state.themeContext.currentTheme))
        XCTAssertEqual(messenger.broadcasts.map(\.type), ["windowThemechanged"],
                       "Extensions must not trail the native re-theme by a run-loop pass.")
        for color in palette.colors(for: .light) + palette.colors(for: .dark) {
            XCTAssertTrue(messenger.broadcasts.first?.payload.contains(color.hexRGBString) == true)
        }

        router.stopObservingWindow(windowId: state.windowId)
        try await store.closeForAccountDirectoryRemoval()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: account.userDataStorage)
    }

    func testDarkFieldHasNoColorSeamOrAbruptSteps() throws {
        let palette = ThemePalette(hue: 0, saturation: 0)
        for radius in [0.01, 0.2, 0.42, 0.6] {
            var previous: NSColor?
            for step in 0...720 {
                let angle = Double(step) / 720 * 2 * .pi
                let color = try XCTUnwrap(palette.color(at: CGPoint(
                    x: 0.5 + cos(angle) * radius, y: 0.5 + sin(angle) * radius
                ), appearance: .dark).usingColorSpace(.sRGB))
                if let previous {
                    XCTAssertLessThan(abs(color.redComponent - previous.redComponent), 0.015)
                    XCTAssertLessThan(abs(color.greenComponent - previous.greenComponent), 0.015)
                    XCTAssertLessThan(abs(color.blueComponent - previous.blueComponent), 0.015)
                }
                previous = color
            }
        }
    }

    func testNavigationBackdropUpdatesLiveAndReturnsToSolidColor() throws {
        let base = Theme(id: "palette-backdrop", name: "Palette backdrop")
        let context = BrowserThemeContext(configuration: BrowserThemeConfiguration(
            currentTheme: base, userAppearanceChoice: .light,
            mirrorsSharedTheme: false, mirrorsSharedAppearance: false
        ))
        let backdrop = ColoredVisualEffectView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        backdrop.subtreeThemeSource = context
        backdrop.themedBackgroundColor = .windowOverlayBackground
        backdrop.usesThemePalette = true
        backdrop.layoutSubtreeIfNeeded()
        let backing = try XCTUnwrap(backdrop.subviews.first)
        let gradient = try XCTUnwrap(backing.layer?.sublayers?.first as? NavigationPaletteLayer)
        XCTAssertEqual(gradient.presentedFill?.upperAccent?.alpha, 0)
        XCTAssertEqual(gradient.presentedFill?.lowerAccent?.alpha, 0)

        let palette = ThemePalette(hue: 0.95, saturation: 0.6, colorCount: 3)
        context.setTheme(palette.applying(to: base))
        drainThemeUpdates()
        XCTAssertFalse(gradient.isHidden)
        XCTAssertNil(backing.layer?.backgroundColor)
        XCTAssertEqual(gradient.backgroundColor, palette.colors(for: .light)[0].cgColor.copy(alpha: 1))
        let accents = try XCTUnwrap(gradient.sublayers as? [CAGradientLayer])
        let original = try XCTUnwrap(accents.first?.colors as? [CGColor])
        XCTAssertGreaterThan(original[1].alpha, 0)

        context.setTheme(palette.applying(to: base))
        drainThemeUpdates()
        let repeated = try XCTUnwrap(accents.first?.colors as? [CGColor])
        XCTAssertTrue(zip(original, repeated).allSatisfy { $0 === $1 },
                      "Repeated theme notifications must reuse unchanged gradient colors.")

        context.setUserAppearanceChoice(.dark)
        drainThemeUpdates()
        XCTAssertEqual(gradient.backgroundColor, palette.colors(for: .dark)[0].cgColor.copy(alpha: 1))

        context.setTheme(palette.settingColorCount(1).applying(to: base))
        drainThemeUpdates()
        XCTAssertEqual(gradient.presentedFill?.upperAccent?.alpha, 0)
        XCTAssertEqual(gradient.presentedFill?.lowerAccent?.alpha, 0)
        context.setTheme(base)
        drainThemeUpdates()
        XCTAssertEqual(gradient.presentedFill?.upperAccent?.alpha, 0)
    }

    func testSplitNavigationBackdropsShareOnePaletteCoordinateSpace() throws {
        let sidebar = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 800))
        let header = ColoredVisualEffectView(frame: NSRect(x: 0, y: 700, width: 300, height: 100))
        let form = ColoredVisualEffectView(frame: NSRect(x: 0, y: 0, width: 300, height: 700))
        sidebar.addSubview(header)
        sidebar.addSubview(form)

        for backdrop in [header, form] {
            backdrop.paletteCoordinateView = sidebar
            backdrop.layoutSubtreeIfNeeded()
            let backing = try XCTUnwrap(backdrop.subviews.first)
            let gradient = try XCTUnwrap(backing.layer?.sublayers?.first as? NavigationPaletteLayer)
            let frameInSidebar = sidebar.convert(gradient.frame, from: backing)
            XCTAssertEqual(frameInSidebar, sidebar.bounds)
        }
    }

    private func drainThemeUpdates() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testThreeColorGradientFadesAccentsVerticallyOverPrimary() throws {
        let palette = ThemePalette(hue: 0, saturation: 0.5, harmony: .analogousThree)
        XCTAssertEqual(palette.hue(at: 1), 40 / 360, accuracy: 0.000001)
        XCTAssertEqual(palette.hue(at: 2), 320 / 360, accuracy: 0.000001)
        let layer = NavigationPaletteLayer()
        let colors = palette.colors(for: .light)
        layer.setColors(colors)
        XCTAssertEqual(layer.backgroundColor, colors[0].cgColor.copy(alpha: 1))
        let accents = try XCTUnwrap(layer.sublayers as? [CAGradientLayer])
        XCTAssertEqual(accents.count, 2)
        XCTAssertEqual(accents[0].endPoint, CGPoint(x: 0.5, y: 1))
        XCTAssertEqual(accents[1].endPoint, CGPoint(x: 0.5, y: 0))
        for (index, accent) in accents.enumerated() {
            XCTAssertEqual(accent.startPoint.x, accent.endPoint.x)
            let stops = try XCTUnwrap(accent.colors as? [CGColor])
            XCTAssertEqual(stops.first?.alpha, 0)
            let end = try XCTUnwrap(stops.last)
            XCTAssertGreaterThan(end.alpha, 0)
            XCTAssertLessThan(end.alpha, 1)
            XCTAssertEqual(end.copy(alpha: 1), colors[index + 1].cgColor.copy(alpha: 1))
        }
    }

    func testAppearanceSwitchAnimatesSolidAndGradientWindowBackdrops() throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            throw XCTSkip("Appearance transitions respect Reduce Motion.")
        }
        let manager = ThemeManager.shared
        let previousChoice = manager.userAppearanceChoice
        defer { manager.setUserAppearanceChoice(previousChoice) }
        manager.setUserAppearanceChoice(.light)

        let base = Theme(id: "appearance-transition", name: "Appearance transition")
        let palettes = [1, 3].map { ThemePalette(hue: 0.3, saturation: 0.7, colorCount: $0) }
        let contexts = palettes.map { palette in
            BrowserThemeContext(configuration: BrowserThemeConfiguration(
                currentTheme: palette.applying(to: base), userAppearanceChoice: .light,
                mirrorsSharedTheme: false, mirrorsSharedAppearance: true
            ))
        }
        let backdrops = contexts.map { context in
            let view = ColoredVisualEffectView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            view.subtreeThemeSource = context
            view.themedBackgroundColor = .windowOverlayBackground
            view.usesThemePalette = true
            return view
        }
        let windows = backdrops.enumerated().map { index, view in
            let window = NSWindow(
                contentRect: NSRect(x: index * 310, y: 0, width: 300, height: 200),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFront(nil)
            // Only a window-backed layer has a render clock. Pause it so
            // test-host startup cannot finish the ramp before inspection.
            view.subviews.first?.layer?.speed = 0
            return window
        }
        defer { windows.forEach { $0.close() } }
        let lightGradient = try XCTUnwrap(backdrops[1].subviews.first?.layer?.sublayers?.first as? NavigationPaletteLayer)
        let lightGradientColor = try XCTUnwrap(lightGradient.backgroundColor)
        let observers = contexts.map { ThemeObserver(themeSource: $0) }
        manager.setUserAppearanceChoice(.dark)
        for index in contexts.indices {
            XCTAssertEqual(contexts[index].currentAppearance, .dark, "Window appearance updates in the click handler.")
            XCTAssertEqual(observers[index].appearance, .dark, "The editor receives immediate selection feedback.")
            let backing = try XCTUnwrap(backdrops[index].subviews.first?.layer)
            let target = try XCTUnwrap(backing.sublayers?.first as? NavigationPaletteLayer)
            XCTAssertNotNil(target.animation(forKey: "phi.appearanceRamp"), "The transition starts without queueing.")
        }
        drainThemeUpdates()

        for index in backdrops.indices {
            let backing = try XCTUnwrap(backdrops[index].subviews.first?.layer)
            let target = try XCTUnwrap(backing.sublayers?.first as? NavigationPaletteLayer)
            XCTAssertEqual(contexts[index].currentAppearance, .dark)
            XCTAssertEqual(observers[index].appearance, .dark, "Deferred initial binding cannot restore stale appearance.")
            let ramp = try XCTUnwrap(target.animation(forKey: "phi.appearanceRamp") as? CABasicAnimation,
                                    "Backdrop \(index) should interpolate its appearance colors.")
            XCTAssertEqual(ramp.duration, 0.3)
            XCTAssertEqual(ramp.keyPath, "backgroundColor")
            let lightColor = index == 0 ? palettes[index].colors(for: .light)[0].cgColor.copy(alpha: 1)
                : lightGradientColor
            XCTAssertEqual(try XCTUnwrap(ramp.fromValue) as! CGColor, lightColor)
            XCTAssertEqual(try XCTUnwrap(ramp.toValue) as! CGColor, target.backgroundColor)
            target.removeFillAnimation(forKey: "phi.appearanceRamp")
            contexts[index].setTheme(palettes[index].rotatingHue(by: 0.1).applying(to: base))
        }
        drainThemeUpdates()
        for (index, view) in backdrops.enumerated() {
            let backing = try XCTUnwrap(view.subviews.first?.layer)
            let target = try XCTUnwrap(backing.sublayers?.first as? NavigationPaletteLayer)
            XCTAssertNil(target.animation(forKey: "phi.appearanceRamp"), "Direct color edits stay immediate.")
        }
    }

    func testSpacePaletteResolvesThroughLegacyControlsAndPresetClearsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = Account(userID: "theme-palette-test-" + UUID().uuidString)
        let store = LocalStore(account: account, storeDirectoryURL: directory, presentsCompatibilityAlerts: false)
        account.localStorage = store
        let manager = SpaceManager.makeForTesting(boundTo: account)
        let spaceId = "palette-test-space"
        let palette = ThemePalette(hue: 0.95, saturation: 0.6, colorCount: 3)
        manager.previewThemePalette(palette, forSpaceId: spaceId, expectedStoreIdentifier: manager.storeIdentifier)
        XCTAssertNil(manager.themePalette(forSpaceId: spaceId), "Pointer previews must not persist intermediate edits.")
        manager.setThemePalette(palette, forSpaceId: spaceId)
        XCTAssertEqual(manager.resolvedTheme(forSpaceId: spaceId).navigationPalette, palette)
        manager.setOverlaySaturation(0.5, forSpaceId: spaceId, appearance: .light)
        XCTAssertEqual(manager.themePalette(forSpaceId: spaceId)?.saturation ?? -1, 0.5, accuracy: 0.000001)
        XCTAssertEqual(manager.themePalette(forSpaceId: spaceId)?.colorCount, 3)
        manager.setPureThemeSliderValue(25, forSpaceId: spaceId)
        XCTAssertEqual(manager.themePalette(forSpaceId: spaceId)?.brightness, 0.75)
        manager.setTheme(forSpaceId: spaceId, themeId: Theme.mint.id)
        XCTAssertNil(manager.themePalette(forSpaceId: spaceId))
        XCTAssertNil(manager.resolvedTheme(forSpaceId: spaceId).navigationPalette)
        XCTAssertEqual(manager.resolvedThemeId(forSpaceId: spaceId), Theme.mint.id)
        try await store.closeForAccountDirectoryRemoval()
        try FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: account.userDataStorage)
    }
}
