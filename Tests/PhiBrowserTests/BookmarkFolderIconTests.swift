// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftData
import XCTest
@testable import Phi

@MainActor
final class BookmarkFolderIconTests: XCTestCase {
    func testSplitBookmarkContextMenuOffersLayoutConversion() {
        let bookmark = Bookmark(title: "Split",
                                url: "https://left.example",
                                secondaryUrl: "https://right.example",
                                layout: .vertical)
        let menu = NSMenu()

        bookmark.makeContextMenu(on: menu, source: .sidebar)

        let title = NSLocalizedString(
            "sidebar.tabContextMenu.convertToVerticalSplit",
            value: "Convert to Vertical Split",
            comment: "Split context menu - Switch a side-by-side split to a stacked split"
        )
        XCTAssertTrue(menu.items.contains { $0.title == title })
    }

    func testStackedSplitBookmarkContextMenusUseTopAndBottomCopyTitles() {
        let bookmark = Bookmark(title: "Split",
                                url: "https://top.example",
                                secondaryUrl: "https://bottom.example",
                                layout: .horizontal)
        let topTitle = NSLocalizedString(
            "sidebar.bookmarkContextMenu.copyTopPrimaryUrl",
            value: "Copy Top URL",
            comment: "Bookmark context menu - Copy the top (primary) URL of a stacked split-view bookmark"
        )
        let bottomTitle = NSLocalizedString(
            "sidebar.bookmarkContextMenu.copyBottomSecondaryUrl",
            value: "Copy Bottom URL",
            comment: "Bookmark context menu - Copy the bottom (secondary) URL of a stacked split-view bookmark"
        )

        for source in [BookmarkMenuSource.sidebar, .bookmarkBar] {
            let menu = NSMenu()

            bookmark.makeContextMenu(on: menu, source: source)

            XCTAssertEqual(Array(menu.items.prefix(2).map(\.title)), [topTitle, bottomTitle])
        }
    }

    private var editAppearanceTitle: String {
        NSLocalizedString(
            "sidebar.bookmarkContextMenu.editFolderAppearanceAction",
            value: "Edit Appearance...",
            comment: "Bookmark folder context menu - Opens the folder icon and color picker"
        )
    }

    func testSidebarFolderContextMenuOffersOneAppearanceItemAfterRename() throws {
        let menu = NSMenu()
        Bookmark(folderTitle: "Folder").makeContextMenu(on: menu, source: .sidebar)
        let titles = menu.items.map(\.title)

        let renameTitle = NSLocalizedString(
            "sidebar.bookmarkContextMenu.renameAction",
            value: "Rename...",
            comment: "Bookmark Rename menu item"
        )
        let rename = try XCTUnwrap(titles.firstIndex(of: renameTitle))
        XCTAssertEqual(titles.indices.filter { titles[$0] == editAppearanceTitle }, [rename + 1])
    }

    func testEditAppearanceRequestsThePickerForTheFolder() throws {
        let folder = Bookmark(folderTitle: "Folder")
        let menu = NSMenu()
        folder.makeContextMenu(on: menu, source: .sidebar)
        let item = try XCTUnwrap(menu.items.first { $0.title == editAppearanceTitle })
        let request = expectation(forNotification: .bookmarkFolderAppearancePickerRequested, object: folder)

        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))

        wait(for: [request], timeout: 1)
    }

    func testOnlyFoldersOfferEditAppearance() {
        let menu = NSMenu()
        Bookmark(title: "Page", url: "https://page.example").makeContextMenu(on: menu, source: .sidebar)
        XCTAssertFalse(menu.items.contains { $0.title == editAppearanceTitle })
    }

    func testStoredColorRoundTripsAndRejectsUnreadableValues() {
        for color in BookmarkFolderColor.presets {
            XCTAssertEqual(BookmarkFolderColor(storedValue: color.storedValue), color)
        }
        XCTAssertEqual(BookmarkFolderColor(hex: 0x1A).storedValue, "#00001A")
        for value in [nil, "", "red", "#FFF", "#GGGGGG", "F25E6BF", "#-12345"] {
            XCTAssertNil(BookmarkFolderColor(storedValue: value), value ?? "nil")
        }
    }

    func testFolderWithoutAColorKeepsTheThemePalette() {
        let theme = ThemePalette(hue: 0.4, saturation: 0.5).applying(to: .pure)
        func assertHSB(_ color: NSColor, _ saturation: CGFloat, _ brightness: CGFloat, line: UInt = #line) {
            let hsb = color.toHSBComponents()
            XCTAssertEqual(hsb.h, 0.4, accuracy: 0.01, line: line)
            XCTAssertEqual(hsb.s, saturation, accuracy: 0.01, line: line)
            XCTAssertEqual(hsb.b, brightness, accuracy: 0.01, line: line)
        }

        let light = BookmarkFolderIconPalette(color: nil, theme: theme, appearance: .light)
        assertHSB(light.frontFill, 0.20, 1.00)
        assertHSB(light.backFill, 0.65, 0.45)
        assertHSB(light.stroke, 0.65, 0.30)

        let dark = BookmarkFolderIconPalette(color: nil, theme: theme, appearance: .dark)
        assertHSB(dark.frontFill, 0.57, 0.61)
        XCTAssertEqual(dark.backFill, theme.color(for: .windowBackground, appearance: .dark))
        XCTAssertEqual(dark.stroke, .white)
    }

    func testColorPresetsLeaveOutTheGrays() {
        XCTAssertEqual(BookmarkFolderColor.presets.count, 27)
        XCTAssertFalse(BookmarkFolderColor.presets.contains { $0.nsColor.toHSBComponents().s == 0 })
    }

    func testFolderColorMatchesAThemeSetToThatColor() {
        for appearance in [Appearance.light, .dark] {
            for color in BookmarkFolderColor.presets {
                let theme = ThemePalette(presetColor: color.nsColor).applying(to: .pure)
                let expected = BookmarkFolderIconPalette(theme: theme, appearance: appearance)
                let palette = BookmarkFolderIconPalette(color: color, theme: .pure, appearance: appearance)
                XCTAssertEqual(palette.frontFill, expected.frontFill, color.storedValue)
                XCTAssertEqual(palette.backFill, expected.backFill, color.storedValue)
                XCTAssertEqual(palette.stroke, expected.stroke, color.storedValue)
            }
        }
    }

    func testResourceMapCoversEveryIconWithUniqueAssets() {
        XCTAssertEqual(Set(BookmarkFolderIcon.resourceMap.keys), Set(BookmarkFolderIcon.allCases))

        let pickerIconNames = Set(BookmarkFolderIcon.allCases.map(\.rawValue))
        XCTAssertTrue(
            pickerIconNames.isSuperset(of: ["discord", "x", "reddit", "facebook", "thumb-up", "chart-bar"])
        )

        let pickerNames = BookmarkFolderIcon.allCases.map(\.resources.pickerAssetName)
        let animationNames = BookmarkFolderIcon.allCases.map(\.resources.animationResourceName)
        XCTAssertEqual(Set(pickerNames).count, BookmarkFolderIcon.allCases.count)
        XCTAssertEqual(Set(animationNames).count, BookmarkFolderIcon.allCases.count)
    }

    func testEveryMappedAssetIsBundled() {
        for icon in BookmarkFolderIcon.allCases {
            XCTAssertNotNil(
                NSImage(named: NSImage.Name(icon.resources.pickerAssetName)),
                "Missing picker asset for \(icon.rawValue)"
            )
            XCTAssertNotNil(
                Bundle.main.url(
                    forResource: icon.resources.animationResourceName,
                    withExtension: "json",
                    subdirectory: "LottieFiles/BookmarkFolderIcons"
                ),
                "Missing animation asset for \(icon.rawValue)"
            )
        }
    }

    func testEveryLottieUsesEnglishFolderAndSymbolNames() throws {
        for icon in BookmarkFolderIcon.allCases {
            let url = try XCTUnwrap(
                Bundle.main.url(
                    forResource: icon.resources.animationResourceName,
                    withExtension: "json",
                    subdirectory: "LottieFiles/BookmarkFolderIcons"
                )
            )
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            let names = lottieNames(in: object)

            XCTAssertTrue(names.contains("Folder1"), "Missing Folder1 in \(icon.rawValue)")
            XCTAssertTrue(names.contains("Folder2"), "Missing Folder2 in \(icon.rawValue)")
            if let symbolGroupName = icon.resources.symbolGroupName {
                XCTAssertTrue(names.contains(symbolGroupName), "Missing symbol group in \(icon.rawValue)")
            }
        }

        let animationURLs = try XCTUnwrap(
            Bundle.main.urls(
                forResourcesWithExtension: "json",
                subdirectory: "LottieFiles/BookmarkFolderIcons"
            )
        )
        for url in animationURLs {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            let names = lottieNames(in: object)

            XCTAssertFalse(
                names.contains { $0.range(of: #"\p{Han}"#, options: .regularExpression) != nil },
                "Chinese Lottie property name remains in \(url.lastPathComponent)"
            )
        }
    }

    func testEveryLottieSymbolLayerContainsOnlyMappedGroup() throws {
        for icon in BookmarkFolderIcon.allCases {
            guard let expectedGroupName = icon.resources.symbolGroupName else { continue }
            let url = try XCTUnwrap(
                Bundle.main.url(
                    forResource: icon.resources.animationResourceName,
                    withExtension: "json",
                    subdirectory: "LottieFiles/BookmarkFolderIcons"
                )
            )
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            )
            let layers = try XCTUnwrap(object["layers"] as? [[String: Any]])
            let symbolLayers = layers.filter {
                ($0["nm"] as? String)?.hasPrefix("Icon_") == true
            }

            XCTAssertEqual(symbolLayers.count, 1, "Unexpected symbol layers in \(icon.rawValue)")
            let symbolLayer = try XCTUnwrap(symbolLayers.first)
            let shapes = try XCTUnwrap(symbolLayer["shapes"] as? [[String: Any]])
            let groupNames = shapes.compactMap { shape -> String? in
                guard shape["ty"] as? String == "gr" else { return nil }
                return shape["nm"] as? String
            }

            XCTAssertEqual(
                groupNames,
                [expectedGroupName],
                "Unmapped symbol group in \(icon.rawValue)"
            )
        }
    }

    func testStoredIconFallsBackToDefault() {
        XCTAssertEqual(BookmarkFolderIcon.resolve(nil), .standard)
        XCTAssertEqual(BookmarkFolderIcon.resolve("unknown"), .standard)
        XCTAssertEqual(BookmarkFolderIcon.resolve("github"), .github)
    }

    func testFolderStateSelectsMatchingAnimationEndpoint() {
        XCTAssertEqual(BookmarkFolderIcon.animationProgress(isExpanded: false), 0)
        XCTAssertEqual(BookmarkFolderIcon.animationProgress(isExpanded: true), 1)
    }

    func testTabDataModelDefaultsToDefaultIcon() {
        let now = Date()
        let model = TabDataModel(
            title: "Folder",
            guid: "folder",
            index: 0,
            url: URL(string: "https://bookmark.phi/folder")!,
            favicon: nil,
            createdDate: now,
            updatedDate: now
        )

        XCTAssertEqual(model.icon, BookmarkFolderIcon.standard.rawValue)
    }

    func testVersionNineStoreMigratesWithDefaultIcon() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let storeURL = directory.appendingPathComponent("LocalStore.sqlite")
        try createVersionNineStore(at: storeURL)

        let configuration = ModelConfiguration(url: storeURL)
        let container = try ModelContainer(
            for: TabDataModel.self,
            ProfileModel.self,
            SpaceModel.self,
            SpaceURLRule.self,
            BrowserDataSettingsModel.self,
            TabArchiveModel.self,
            TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: configuration
        )
        let models = try container.mainContext.fetch(FetchDescriptor<TabDataModel>())

        XCTAssertEqual(try XCTUnwrap(models.first).icon, BookmarkFolderIcon.standard.rawValue)
    }

    private func createVersionNineStore(at url: URL) throws {
        let configuration = ModelConfiguration(url: url)
        let container = try ModelContainer(
            for: TabDataModelSchemaV9.ProfileModel.self,
            TabDataModelSchemaV9.TabDataModel.self,
            TabDataModelSchemaV9.SpaceModel.self,
            TabDataModelSchemaV9.SpaceURLRule.self,
            TabDataModelSchemaV9.BrowserDataSettingsModel.self,
            configurations: configuration
        )
        let now = Date()
        let folder = TabDataModelSchemaV9.TabDataModel(
            title: "Legacy Folder",
            guid: "legacy-folder",
            index: 0,
            url: URL(string: "https://bookmark.phi/folder")!,
            favicon: nil,
            createdDate: now,
            updatedDate: now
        )
        folder.type = TabDataType.bookmarkFolder.rawValue
        container.mainContext.insert(folder)
        try container.mainContext.save()
    }

    private func lottieNames(in value: Any) -> [String] {
        if let dictionary = value as? [String: Any] {
            return dictionary.flatMap { key, child in
                (key == "nm" ? [child as? String].compactMap { $0 } : []) + lottieNames(in: child)
            }
        }
        if let array = value as? [Any] {
            return array.flatMap { lottieNames(in: $0) }
        }
        return []
    }

}
