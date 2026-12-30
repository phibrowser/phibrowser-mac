// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The Space themes in the core (docs/phi-data-core.md, "The Space themes").
@MainActor
final class SpaceThemeTests: XCTestCase {
    private func started(_ store: TemporaryStore) async -> DataCoreReadModel {
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await eventually { model.isLoaded(.spaces) }
        return model
    }

    private func theme(_ model: DataCoreReadModel, _ space: String) -> DataCoreSpaceTheme? {
        DataCoreSpaceRows.themes(model.spaces)?[space]
    }

    /// Every edit's optimistic value is what the core then holds.
    func testTheOptimisticThemeIsWhatTheCoreKeeps() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let made = try await store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = made.kind else { return XCTFail("\(made)") }
        await eventually { self.theme(model, work.id) != nil }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        var expected = try XCTUnwrap(theme(model, work.id))
        XCTAssertEqual(expected, .none)
        enum Step { case pin(String?), present(DataCoreSpacePresentation) }
        let palette = DataCoreSpaceTheme.Palette(hue: 0.25, saturation: 0.5, brightness: 0.75, harmony: .analogous)
        var native = palette
        native.macJSON = #"{"version":7,"hue":0.25,"saturation":0.5,"brightness":0.75,"harmony":"analogous","colorCount":2,"opacity":0.81}"#
        var translucent = native
        translucent.macJSON = native.macJSON?.replacingOccurrences(of: "0.81", with: "0.23")
        let steps: [Step] = [
            .pin("ocean"),
            .present(.overlayLightSaturation(0.35)),
            .present(.overlayDarkSaturation(0.95)),
            .present(.pureThemeSlider(140)),
            .present(.palette(palette)),
            .present(.palette(native)),
            .present(.palette(translucent)),
            .present(.pureThemeSlider(30)),
            .present(.overlayDarkSaturation(0.5)),
            .pin("forest"),
            .present(.overlayLightSaturation(0.05)),
            .pin(nil),
        ]
        for step in steps {
            let outcome: Phi_Host_V1_Outcome?
            switch step {
            case .pin(let id):
                expected = expected.pinning(id)
                outcome = try await writer.setTheme(space: work.id, themeId: id, resolvedColorHex: "#112233",
                                                    creations: nil)
            case .present(let value):
                expected = expected.presenting(value)
                outcome = try await writer.setPresentation(space: work.id, value, creations: nil)
            }
            XCTAssertNotNil(outcome, "\(step)")
            let want = expected
            await eventually { self.theme(model, work.id) == want }
            XCTAssertEqual(theme(model, work.id), want, "\(step)")
        }
        // The pinned colour is the Space's colour.
        XCTAssertEqual(model.spaces?.spaces.last?.colorHex, "#112233")
        model.end()
        await store.close()
    }

    /// A theme set right after a creation lands on the new Space.
    func testAThemeSetRightAfterACreationLandsOnTheNewSpace() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let creations = DataCoreSpaceCreations()
        let id = try XCTUnwrap(writer.create(profile: "Default", name: "New", colorHex: "#FF9500",
                                             iconName: "phi:phi-icon-star", rootTitle: "Bookmarks", after: nil,
                                             creations: creations, optimistic: { _ in }))
        let outcome = try await writer.setTheme(space: id, themeId: "sunset", resolvedColorHex: "#AA5500",
                                                creations: creations)
        XCTAssertTrue(DataCoreSpaceWrites.taken(outcome))
        await eventually { self.theme(model, id)?.themeId == "sunset" }
        model.end()
        await store.close()
    }

    /// Five Spaces with a palette each and no pinned theme, and the palettes.
    private func tunedSpaces(_ store: TemporaryStore, _ model: DataCoreReadModel,
                             _ writer: DataCoreSpaceWriter) async throws -> [(String, DataCoreSpaceTheme.Palette)] {
        var tuned: [(String, DataCoreSpaceTheme.Palette)] = []
        for number in 1...5 {
            let made = try await store.session.execute(operation: UUID(), createSpace("Space \(number)"))
            guard case .spaceCreated(let space)? = made.kind else {
                XCTFail("\(made)")
                continue
            }
            await eventually { self.theme(model, space.id) != nil }
            var palette = DataCoreSpaceTheme.Palette(hue: Double(number) / 8, saturation: 0.5, brightness: 0.75,
                                                     harmony: .analogous)
            palette.macJSON = #"{"version":7,"hue":\#(Double(number) / 8),"saturation":0.5,"brightness":0.75,"harmony":"analogous","colorCount":3,"opacity":0.23}"#
            let outcome = try await writer.setPresentation(space: space.id, .palette(palette), creations: nil)
            XCTAssertTrue(DataCoreSpaceWrites.taken(outcome))
            await eventually { self.theme(model, space.id)?.palette == palette }
            XCTAssertNil(theme(model, space.id)?.themeId)
            tuned.append((space.id, palette))
        }
        return tuned
    }

    /// The launch's pins of the global theme keep the palette of every Space
    /// that has one and no pinned theme, its text included, and pin a Space
    /// without a palette; each is one write, after which the model holds
    /// what the app showed ahead of it. A theme that the user chooses drops
    /// the palette.
    func testTheLaunchPinsKeepPalettesThatAPlainPinDrops() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let tuned = try await tunedSpaces(store, model, writer)
        let themes = try XCTUnwrap(DataCoreSpaceRows.themes(model.spaces))
        let spaces = ["default-space"] + tuned.map(\.0)
        XCTAssertEqual(DataCoreSpaceRows.unpinned(spaces, themes: themes, skips: { _ in false }), spaces)

        // What the app shows ahead of the answer: the pin, and the palette as it was.
        for (space, palette) in tuned {
            XCTAssertEqual(themes[space]?.pinning("ocean", keepingPalette: true),
                           DataCoreSpaceTheme(themeId: "ocean", palette: palette))
            XCTAssertEqual(themes[space]?.pinning("ocean"), DataCoreSpaceTheme(themeId: "ocean"))
        }
        let revision = model.revision
        let pins = spaces.map { DataCoreLaunchPin(space: $0, resolvedColorHex: "#3366AA") }
        let unsettled = await writer.pinThemes(pins, themeId: "ocean", creations: nil)
        XCTAssertEqual(unsettled, [])
        await eventually {
            tuned.allSatisfy { self.theme(model, $0.0) == DataCoreSpaceTheme(themeId: "ocean", palette: $0.1) }
                && self.theme(model, "default-space")?.themeId == "ocean"
        }
        for (space, palette) in tuned {
            XCTAssertEqual(theme(model, space), DataCoreSpaceTheme(themeId: "ocean", palette: palette))
        }
        XCTAssertEqual(theme(model, "default-space"), DataCoreSpaceTheme(themeId: "ocean"))
        XCTAssertEqual(DataCoreSpaceRows.unpinned(spaces, themes: try XCTUnwrap(DataCoreSpaceRows.themes(model.spaces)),
                                                  skips: { _ in false }), [])
        // One write for each Space: no second write puts a palette back.
        XCTAssertEqual(model.revision, revision + Int64(spaces.count))

        // The control: a theme that the user chooses drops the palette.
        let chosen = try await writer.setTheme(space: tuned[0].0, themeId: "forest", resolvedColorHex: "#225533",
                                               creations: nil)
        XCTAssertTrue(DataCoreSpaceWrites.taken(chosen))
        await eventually { self.theme(model, tuned[0].0)?.themeId == "forest" }
        XCTAssertNil(theme(model, tuned[0].0)?.palette)
        model.end()
        await store.close()
    }

    /// Pins of five Spaces sent at once make each other stale; each is sent
    /// again until the store takes it, and every Space ends pinned with its
    /// palette. With one round (the write helper's attempts alone) a busy
    /// store leaves pins untaken, which the count of rounds is there for.
    func testLaunchPinsSentAtOnceAllSettleWithTheirPalettes() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let tuned = try await tunedSpaces(store, model, writer)
        let unsettled = await withTaskGroup(of: [String].self) { group in
            for (space, palette) in tuned {
                group.addTask { @MainActor in
                    await writer.pinThemes([DataCoreLaunchPin(space: space, resolvedColorHex: "#3366AA")],
                                           themeId: "ocean", creations: nil)
                }
            }
            return await group.reduce(into: [String]()) { $0 += $1 }
        }
        XCTAssertEqual(unsettled, [])
        await eventually {
            tuned.allSatisfy { self.theme(model, $0.0) == DataCoreSpaceTheme(themeId: "ocean", palette: $0.1) }
        }
        for (space, palette) in tuned {
            XCTAssertEqual(theme(model, space), DataCoreSpaceTheme(themeId: "ocean", palette: palette))
        }
        model.end()
        await store.close()
    }

    func testThemesBeforeLoadChangesAndTheSpacesThatGetTheGlobalTheme() async throws {
        XCTAssertNil(DataCoreSpaceRows.themes(nil))
        let pinned = DataCoreSpaceTheme(themeId: "ocean")
        let old: [String: DataCoreSpaceTheme] = ["a": .none, "b": pinned, "gone": .none]
        let new: [String: DataCoreSpaceTheme] = ["a": .none, "b": pinned.presenting(.pureThemeSlider(10)), "c": .none]
        XCTAssertEqual(DataCoreSpaceRows.themeChanges(old, new), ["b", "gone", "c"])
        XCTAssertEqual(DataCoreSpaceRows.unpinned(["a", "b", "agent", "c"], themes: ["a": .none, "b": pinned,
                                                                                    "agent": .none],
                                                  skips: { $0 == "agent" }), ["a", "c"])
        XCTAssertFalse(DataCoreSpaceTheme.none.isCustomized)
        XCTAssertTrue(DataCoreSpaceTheme.none.presenting(.overlayLightSaturation(0.5)).isCustomized)
        // The default Space of first rows follows the global theme until it is pinned.
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        await eventually { model.spaces?.spaces.isEmpty == false }
        XCTAssertEqual(theme(model, "default-space"), DataCoreSpaceTheme.none)
        model.end()
        await store.close()
    }

    func testTheThemeOfARuntimeSpaceIsKeptAcrossDeliveries() {
        let incognito = DataCoreSpaceTheme(themeId: "night")
        let current: [String: DataCoreSpaceTheme] = ["space.incognito.1": incognito, "gone": .none]
        let delivered: [String: DataCoreSpaceTheme] = ["a": .none]
        let kept = DataCoreSpaceRows.keepingRuntimeThemes(delivered, from: current,
                                                          isRuntime: { $0.hasPrefix("space.incognito") })
        XCTAssertEqual(kept, ["a": .none, "space.incognito.1": incognito])
    }

    func testOnlyAChangedOutcomeIsTaken() {
        var changed = Phi_Host_V1_Outcome()
        changed.changed = Phi_Host_V1_Empty()
        var rejected = Phi_Host_V1_Outcome()
        rejected.rejected.code = .staleRevision
        var unchanged = Phi_Host_V1_Outcome()
        unchanged.unchanged = Phi_Host_V1_Empty()
        XCTAssertTrue(DataCoreSpaceWrites.taken(changed))
        XCTAssertFalse(DataCoreSpaceWrites.taken(rejected))
        XCTAssertFalse(DataCoreSpaceWrites.taken(unchanged))
        XCTAssertFalse(DataCoreSpaceWrites.taken(nil))
    }
}
