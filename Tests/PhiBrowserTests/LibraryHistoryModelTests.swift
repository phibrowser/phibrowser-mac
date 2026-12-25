// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class LibraryHistoryModelTests: XCTestCase {
    private let profileID = "work"
    private let now = Date(timeIntervalSince1970: 1_792_670_400)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func visit(_ id: String, _ url: String, daysAgo: Int = 0, minutesAgo: Int = 1) -> HistoryVisit {
        HistoryVisit(id: id, profileID: profileID, url: url, title: id,
                     date: now.addingTimeInterval(-Double(daysAgo * 86_400 + minutesAgo * 60)))
    }

    private func makeModel(_ records: [HistoryVisit]) -> (LibraryHistoryModel, MockHistoryProvider) {
        let provider = MockHistoryProvider(now: now, records: records, delay: .zero)
        let now = now
        return (LibraryHistoryModel(provider: provider, archive: MockArchiveProvider(now: now, delay: .zero), calendar: calendar, now: { now }), provider)
    }

    private var today: String { LibraryHistoryView.title(for: now, now: now, calendar: calendar) }
    private var yesterday: String { LibraryHistoryView.title(for: now.addingTimeInterval(-86_400), now: now, calendar: calendar) }

    private func titles(_ model: LibraryHistoryModel) -> [String] {
        model.rows.map { row in
            switch row {
            case .day(let day): return LibraryHistoryView.title(for: day, now: now, calendar: calendar)
            case .page(let page): return page.latest.url
            case .archive(let archive): return archive.id
            }
        }
    }

    func testRepeatedVisitsShareOneRowPerDay() async {
        let (model, _) = makeModel([
            visit("a1", "https://a.com/", minutesAgo: 1),
            visit("b1", "https://b.com/", minutesAgo: 2),
            visit("a2", "https://a.com/", minutesAgo: 3),
            visit("a3", "https://a.com/", daysAgo: 1),
        ])
        await model.load(.visits, profileID: profileID, keyword: "")
        XCTAssertEqual(titles(model), [today, "https://a.com/", "https://b.com/", yesterday, "https://a.com/"])
        XCTAssertEqual(Set(model.rows.map(\.id)).count, model.rows.count)
    }

    func testDeletingARowRemovesAllItsVisitsButNotOtherDays() async throws {
        let repeated = (0..<120).map { visit("a\($0)", "https://a.com/", minutesAgo: $0 + 1) }
        let (model, provider) = makeModel(repeated + [visit("old", "https://a.com/", daysAgo: 1)])
        await model.load(.visits, profileID: profileID, keyword: "")
        guard case .page(let page)? = model.rows.dropFirst().first else { return XCTFail("Expected a page row") }
        try await model.delete(page)
        XCTAssertEqual(titles(model), [yesterday, "https://a.com/"])
        let remaining = await provider.existing(Set(repeated.map(\.id) + ["old"]), profileID: profileID)
        XCTAssertEqual(remaining, ["old"])
    }

    func testRefreshKeepsLoadedPagesAndShowsNewVisits() async {
        let (model, provider) = makeModel((0..<200).map { visit("\($0)", "https://a.com/\($0)", minutesAgo: $0 + 1) })
        await model.load(.visits, profileID: profileID, keyword: "")
        XCTAssertNotNil(model.next)
        await model.loadMore()
        XCTAssertNil(model.next)
        let count = model.rows.count
        await provider.addDemoVisit(profileID: profileID, now: now.addingTimeInterval(-1))
        await model.load(.visits, profileID: profileID, keyword: "")
        XCTAssertEqual(model.rows.count, count + 1)
        XCTAssertEqual(titles(model).prefix(2), [today, "https://example.com/new-fixture"])
    }

    func testSearchAndFailure() async {
        let (model, _) = makeModel([visit("alpha", "https://a.com/"), visit("beta", "https://b.com/")])
        await model.load(.visits, profileID: profileID, keyword: "beta")
        XCTAssertEqual(titles(model), [today, "https://b.com/"])

        let failing = LibraryHistoryModel(provider: MockHistoryProvider(now: now, scenario: .error, delay: .zero),
                                          archive: MockArchiveProvider(now: now, delay: .zero))
        await failing.load(.visits, profileID: profileID, keyword: "")
        XCTAssertNotNil(failing.error)
        XCTAssertTrue(failing.rows.isEmpty)
    }

    func testArchivedTabsListByDayAndLeaveOnceRestoredOrDeleted() async throws {
        let (model, _) = makeModel([visit("a", "https://a.com/")])
        await model.load(.visits, profileID: "demo-work", keyword: "")
        await model.load(.archives, profileID: "demo-work", keyword: "")
        XCTAssertEqual(model.tab, .archives)
        XCTAssertEqual(titles(model).first, today)
        XCTAssertNotNil(model.next)
        await model.loadMore()
        XCTAssertNil(model.next)
        var archives: [ArchivedHistoryTab] {
            model.rows.compactMap { if case .archive(let archive) = $0 { return archive } else { return nil } }
        }
        XCTAssertEqual(archives.count, 185)
        XCTAssertGreaterThan(model.rows.count, archives.count + 5, "Every day has a header")

        let restored = try XCTUnwrap(archives.first(where: \.spaceAvailable))
        try await model.restore(restored, to: restored.spaceID)
        let deleted = try XCTUnwrap(archives.first)
        try await model.delete(deleted)
        XCTAssertEqual(archives.count, 183)
        await model.load(.archives, profileID: "demo-work", keyword: "")
        XCTAssertFalse(archives.contains { $0.id == restored.id || $0.id == deleted.id })
    }

    func testArchivesFilterBySpaceAndKiosk() async {
        let (model, _) = makeModel([])
        func archives(_ source: ArchiveSource) async -> [ArchivedHistoryTab] {
            await model.load(.archives, profileID: "demo-work", keyword: "", source: source)
            while model.next != nil { await model.loadMore() }
            return model.rows.compactMap { if case .archive(let archive) = $0 { return archive } else { return nil } }
        }
        let all = await archives(.all)
        XCTAssertEqual(Set(model.sourceSpaces.map(\.id)), ["research", "deleted"])

        let space = await archives(.space("research"))
        XCTAssertEqual(space.map(\.id), all.filter { $0.spaceID == "research" }.map(\.id))
        let kiosk = await archives(.kiosk)
        XCTAssertFalse(kiosk.isEmpty)
        XCTAssertEqual(kiosk.map(\.id), all.filter(\.fromKiosk).map(\.id))
        XCTAssertEqual(model.sourceSpaces.count, 2, "Every Space stays listed while filtered")
    }

    func testDayTitlesShowNoTimeAndOnlyOtherYears() throws {
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let lastYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 3, day: 8)))
        XCTAssertFalse(LibraryHistoryView.title(for: day, now: now, calendar: calendar).contains("2026"))
        XCTAssertTrue(LibraryHistoryView.title(for: lastYear, now: now, calendar: calendar).contains("2025"))
        XCTAssertFalse(LibraryHistoryView.title(for: day, now: now, calendar: calendar).contains(":"))
    }
}
