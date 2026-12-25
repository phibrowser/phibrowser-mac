import Foundation

@main struct NativeHistoryTests {
    static var passed = 0
    static func check(_ condition: Bool, _ name: String) {
        precondition(condition, name)
        passed += 1
        print("PASS \(name)")
    }
    static func main() async throws {
        if CommandLine.arguments.contains("--check-mock-gate") {
            check(NativeHistoryDemo.isEnabled, "debug mock requires explicit activation")
            return
        }
        check(!NativeHistoryDemo.isEnabled, "mock defaults off without activation flag")
        let now = Date(timeIntervalSince1970: 1_792_670_400)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let query = try HistoryQuery(profileID: "demo-work", filter: .init(), now: now, calendar: calendar)
        let provider = MockHistoryProvider(now: now, delay: .zero)
        let first = try await provider.visits(query, cursor: nil, limit: 150)
        check(first.items.count == 150 && first.next != nil, "history pagination")
        let second = try await provider.visits(query, cursor: first.next, limit: 150)
        check(Set(first.items.map(\.id)).isDisjoint(with: second.items.map(\.id)), "pages never overlap")
        check(first.items.allSatisfy { $0.profileID == "demo-work" }, "profile isolation")
        let groups = try await provider.groups(query, cursor: nil, limit: 150)
        let group = groups.items.first { $0.count > 1 }!
        let children = try await provider.groupVisits(group, query: query, cursor: nil)
        check(children.items.count == group.count, "expanded group matches count")
        let removed = children.items[1]
        let report = try await provider.delete([removed.id], profileID: query.profileID)
        let remaining = await provider.existing(Set(children.items.map(\.id)), profileID: query.profileID)
        check(report.removed == [removed.id] && remaining.count == children.items.count - 1, "delete only the selected visit")
        do {
            _ = try await provider.visits(query, cursor: first.next, limit: 150)
            preconditionFailure("stale cursor accepted")
        } catch HistoryFailure.staleCursor { check(true, "deletion invalidates cursor") }
        let wrongProfile = try await provider.delete([first.items[0].id], profileID: "demo-personal")
        check(wrongProfile.removed.isEmpty, "cross-profile deletion rejected")
        var filter = HistoryFilter()
        filter.host = "https://EXAMPLE.com./ignored?secret=x"
        filter.keyword = "CACHE 缓存"
        let narrow = try HistoryQuery(profileID: "demo-work", filter: filter, now: now, calendar: calendar)
        let matches = try await provider.visits(narrow, cursor: nil, limit: 150)
        check(!matches.items.isEmpty && matches.items.allSatisfy { $0.host == "example.com" }, "keyword and exact host intersection")
        let context = try await provider.context(matches.items[0], query: narrow)
        check((context.before.items + context.after.items).contains { $0.host != "example.com" }, "context lifts filters but keeps profile")
        check((context.before.items + context.after.items).allSatisfy { $0.profileID == narrow.profileID }, "context profile isolation")
        do {
            _ = try await provider.visits(narrow, cursor: second.next, limit: 150)
            preconditionFailure("foreign cursor accepted")
        } catch HistoryFailure.staleCursor { check(true, "cursor cannot cross queries") }
        var dates = HistoryFilter()
        dates.range = .custom
        dates.start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        dates.end = dates.start
        let spring = try HistoryQuery(profileID: "demo-work", filter: dates, now: now, calendar: calendar)
        check(spring.end.timeIntervalSince(spring.begin!) == 23 * 3600, "DST day uses calendar boundaries")
        dates.end = calendar.date(byAdding: .day, value: -1, to: dates.start)!
        do { _ = try HistoryQuery(profileID: "demo-work", filter: dates, now: now); preconditionFailure("invalid dates") }
        catch HistoryFailure.invalidDates { check(true, "invalid date range is not widened") }
        check(!historyURLIsSafe("javascript:alert(1)") && historyURLIsSafe("https://example.com"), "unsafe activation blocked")
        let archives = MockArchiveProvider(now: now, delay: .zero)
        let archivePage = try await archives.archives(query, cursor: nil, limit: 150)
        check(archivePage.items.count == 150 && archivePage.next != nil, "archive pagination")
        let split = archivePage.items.first { $0.isSplit }!
        _ = try await archives.restore([split], targetSpace: "Research")
        let kept = await archives.existing([split.id], profileID: split.profileID)
        check(kept.isEmpty, "a complete restore removes the archive")
        let unknown = MockHistoryProvider(now: now, scenario: .unknownDelete, delay: .zero)
        let unknownResult = try await unknown.delete(["demo-work-1"], profileID: "demo-work")
        let unknownRemaining = await unknown.existing(unknownResult.unknown, profileID: "demo-work")
        check(unknownResult.unknown == ["demo-work-1"] && unknownRemaining.isEmpty, "unknown mutation can be reconciled by identity")
        let failingPage = MockHistoryProvider(now: now, scenario: .nextPageError, delay: .zero)
        let fp = try await failingPage.visits(query, cursor: nil, limit: 150)
        do { _ = try await failingPage.visits(query, cursor: fp.next, limit: 150); preconditionFailure("next page should fail") }
        catch HistoryFailure.unavailable { check(true, "next page failure preserves the first page contract") }
        let duplicateRecords = (0..<120).map { HistoryVisit(id: "same-\($0)", profileID: "demo-work", url: "https://example.com/repeated", title: "Repeated", date: now.addingTimeInterval(-60)) }
        let duplicates = MockHistoryProvider(now: now, records: duplicateRecords, delay: .zero)
        let duplicateGroups = try await duplicates.groups(query, cursor: nil, limit: 150)
        let dg = duplicateGroups.items[0]
        let d1 = try await duplicates.groupVisits(dg, query: query, cursor: nil)
        let d2 = try await duplicates.groupVisits(dg, query: query, cursor: d1.next)
        let d3 = try await duplicates.groupVisits(dg, query: query, cursor: d2.next)
        check(dg.count == 120 && d1.items.count == 50 && d2.items.count == 50 && d3.items.count == 20, "group pagination returns all same-time visits")
        check(Set((d1.items + d2.items + d3.items).map(\.id)).count == 120, "same timestamp keeps stable distinct visit identities")
        let dual = MockArchiveProvider(now: now, scenario: .partialRestore, delay: .zero)
        let dualItem = try await dual.archives(query, cursor: nil, limit: 150).items.first { $0.isSplit }!
        let partial = try await dual.restore([dualItem], targetSpace: "Research")
        let redirected = try await dual.restore([dualItem], targetSpace: "Reading")
        check(redirected.restored.isEmpty &&
              redirected.messages == ["Failed: \(HistoryFailure.restoreDestinationChanged.localizedDescription)"],
              "partial restore destination is pinned")
        let retry = try await dual.restore([dualItem], targetSpace: "Research")
        check(partial.restored.isEmpty && retry.restored == [dualItem.id] &&
              retry.messages.count == 1 && retry.messages[0].contains("1 page(s)"),
              "split retry creates only the missing pane")
        var archiveFilter = HistoryFilter(); archiveFilter.host = "docs.example.com"
        let aq = try HistoryQuery(profileID: "demo-work", filter: archiveFilter, now: now)
        let archiveMatches = try await archives.archives(aq, cursor: nil, limit: 150)
        check(!archiveMatches.items.isEmpty && archiveMatches.items.allSatisfy { $0.members.count == 2 }, "one matching archive member retains the whole split")
        var kioskFilter = HistoryFilter(); kioskFilter.source = .kiosk
        let kioskMatches = try await archives.archives(try HistoryQuery(profileID: "demo-work", filter: kioskFilter, now: now), cursor: nil, limit: 150)
        check(!kioskMatches.items.isEmpty && kioskMatches.items.allSatisfy(\.fromKiosk), "Kiosk source lists only Kiosk archives")
        var spaceFilter = HistoryFilter(); spaceFilter.source = .space("research")
        let spaceMatches = try await archives.archives(try HistoryQuery(profileID: "demo-work", filter: spaceFilter, now: now), cursor: nil, limit: 150)
        check(spaceMatches.items.allSatisfy { $0.spaceID == "research" } && spaceMatches.items.contains(where: \.fromKiosk),
              "a Space source keeps the Kiosk archives listed under it")
        let clearing = MockHistoryProvider(now: now, delay: .zero)
        let all = Set(MockHistoryProvider.fixtures(now: now).map(\.id))
        try await clearing.clear(.lastHour, includeSiteData: false, profileID: "demo-work")
        let left = await clearing.existing(all, profileID: "demo-work")
        let recent = MockHistoryProvider.fixtures(now: now).filter { $0.profileID == "demo-work" && $0.date >= now.addingTimeInterval(-3600) }
        check(!recent.isEmpty && left.isDisjoint(with: recent.map(\.id)) && !left.isEmpty, "clear removes only the chosen time range")
        check(await clearing.existing(all, profileID: "demo-personal").count == 780, "clear keeps other profiles")
        try calendarTests()
        hostSuggestionTests()
        try await modelTests(now: now)
        await narrowingTests(now: now)
        print("\(passed) checks passed")
    }

    static func hostSuggestionTests() {
        check(HistoryQuery.suggestedHost("github.com") == "github.com", "plain host is suggested")
        check(HistoryQuery.suggestedHost(" https://Docs.Example.com:8443/a?b=1 ") == "docs.example.com",
              "pasted URL suggests its exact host without port")
        check(HistoryQuery.suggestedHost("www.example.com.") == "www.example.com", "trailing dot is dropped and www kept")
        check(HistoryQuery.suggestedHost("192.168.1.10") == "192.168.1.10", "IPv4 host is suggested")
        check(HistoryQuery.suggestedHost("http://localhost:3000") == "localhost", "localhost URL is suggested")
        for text in ["cache", "v1.2", "notes 2.0", "cache github.com", "javascript:alert(1)", "例子", ""] {
            check(HistoryQuery.suggestedHost(text) == nil, "no website suggestion for \"\(text)\"")
        }
    }

    static func calendarTests() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day))!
        }
        var selection = HistoryCalendarSelection(filter: HistoryFilter(), now: day(2026, 1, 15), calendar: calendar)
        selection.setMode(.range)
        selection.choose(day(2025, 12, 29))
        check(selection.awaitingEnd, "calendar range waits for second date")
        selection.choose(day(2026, 1, 3))
        check(selection.start == day(2025, 12, 29) && selection.end == day(2026, 1, 3) && selection.dayCount == 6, "calendar range crosses month and year")
        check(selection.contains(day(2026, 1, 1)) && !selection.contains(day(2026, 1, 4)), "calendar highlights only inclusive range")
        selection.choose(day(2026, 1, 5)); selection.choose(day(2025, 12, 31))
        check(selection.start == day(2025, 12, 31) && selection.end == day(2026, 1, 5), "reverse date selection normalizes endpoints")
        selection.setMode(.single); selection.choose(day(2026, 3, 8).addingTimeInterval(12 * 3600))
        check(selection.start == day(2026, 3, 8) && selection.end == selection.start && selection.dayCount == 1, "single-day selection uses local midnight")
        let query = try HistoryQuery(profileID: "demo-work", filter: selection.applying(to: HistoryFilter()), now: day(2026, 4, 1), calendar: calendar)
        check(query.end.timeIntervalSince(query.begin!) == 23 * 3600, "calendar applied day preserves DST boundary")
        let dayStarts = historyDayStarts(from: day(2026, 3, 7).addingTimeInterval(12 * 3600), to: day(2026, 3, 10), calendar: calendar)
        check(dayStarts == [day(2026, 3, 7), day(2026, 3, 8), day(2026, 3, 9)]
              && dayStarts[2].timeIntervalSince(dayStarts[1]) == 23 * 3600, "day starts follow local midnights across DST")
        check(historyDayStarts(from: day(2026, 3, 9), to: day(2026, 3, 9), calendar: calendar).isEmpty, "empty range has no day starts")
        let december = day(2025, 12, 1)
        selection.month = december; selection.moveMonth(1)
        check(selection.month == day(2026, 1, 1), "calendar navigation crosses year")
        let cells = selection.cells(in: selection.month).compactMap { $0 }
        check(cells.count == 31 && cells.first == day(2026, 1, 1) && cells.last == day(2026, 1, 31), "calendar grid contains every day once")
        selection.setMode(.range); selection.showToday(now: day(2026, 3, 10))
        check(selection.month == day(2026, 2, 1), "range calendar shows today in the right-hand month")
        selection.setMode(.single); selection.showToday(now: day(2026, 3, 10))
        check(selection.month == day(2026, 3, 1), "single-day calendar shows today's month")
        var combined = HistoryFilter(); combined.keyword = "cache"; combined.host = "example.com"
        let applied = selection.applying(to: combined)
        check(applied.keyword == "cache" && applied.host == "example.com" && applied.range == .custom, "calendar preserves keyword and host filters")
    }

    @MainActor static func narrowingTests(now: Date) async {
        let model = NativeHistoryModel(now: { now }, delay: .zero)
        model.grouped = false
        await model.reload()
        let todayStart = Calendar.current.startOfDay(for: now)
        let loadedToday = model.visits.filter { $0.date >= todayStart && $0.date < now }
        model.filter.range = .today
        model.beginQueryChange()
        check(!loadedToday.isEmpty && model.visits == loadedToday && model.loading,
              "narrowing to Today shows the loaded visits of today before the query returns")
        await model.reload()
        check(model.visits.map(\.id) == loadedToday.map(\.id), "the narrowed rows match Chromium's results")
        model.filter.range = .yesterday
        model.beginQueryChange()
        await model.reload()
        let yesterdayRows = model.visits
        model.filter.range = .today
        model.beginQueryChange()
        check(model.visits == yesterdayRows, "a range the loaded rows don't cover keeps them until the query returns")
        model.filter.range = .all
        model.beginQueryChange()
        await model.reload()
        let calendar = Calendar.current
        guard let partialDay = calendar.date(byAdding: .day, value: -3, to: todayStart) else { return }
        model.filter.range = .custom
        model.filter.start = partialDay
        model.filter.end = partialDay
        model.beginQueryChange()
        let prefix = model.visits
        check(!prefix.isEmpty && prefix.allSatisfy { calendar.isDate($0.date, inSameDayAs: partialDay) },
              "a partly loaded day shows its loaded visits at once")
        await model.reload()
        check(model.visits.count > prefix.count && Array(model.visits.prefix(prefix.count)) == prefix,
              "the loaded visits are the start of that day's results")
    }

    @MainActor static func modelTests(now: Date) async throws {
        let model = NativeHistoryModel(now: { now }, delay: .zero)
        await model.reload()
        check(!model.groups.isEmpty, "model loads groups")
        model.grouped = false
        await model.reload()
        let loadedCount = model.visits.count
        model.suspend()
        check(model.hasLoadedResults && model.visits.count == loadedCount, "leaving the page keeps loaded results without a reload")
        let topRow = model.loadedIDs[3]
        model.scrollID = topRow
        model.setTab(.archives)
        model.beginQueryChange()
        model.setTab(.visits)
        model.beginQueryChange()
        check(model.scrollID == topRow, "switching tabs keeps each tab's scroll position")
        model.beginQueryChange()
        check(model.scrollID == nil, "a filter change starts at the top")
        await model.reload()
        let checkedID = model.loadedIDs[0]
        model.check(checkedID)
        check(model.selecting && model.selected == [checkedID] && !model.visits.isEmpty, "first checkbox enters selection without reloading")
        model.check(checkedID)
        check(!model.selecting && model.selected.isEmpty, "clearing the last checkbox leaves selection")
        let (first, second) = (model.loadedIDs[0], model.loadedIDs[1])
        model.setSelection([first], focusedID: first)
        check(!model.selecting && model.selected.isEmpty && model.focusedID == first, "single table selection only focuses")
        model.setSelection([first, second], focusedID: second)
        check(model.selecting && model.selected == [first, second], "Command-click adds the focused row to the selection")
        model.setSelection([second], focusedID: second)
        check(!model.selecting && model.selected.isEmpty && model.focusedID == second, "plain click leaves multi-selection")
        model.grouped = true
        await model.reload()
        model.selecting = true
        await model.reload()
        model.selectLoaded()
        check(model.selected.count == 150, "select loaded excludes future pages")
        await model.loadMore()
        check(model.visits.count == 300 && model.selected.count == 150, "loading does not auto-select")
        await model.loadMore()
        await model.loadMore()
        model.selectLoaded()
        check(model.selected.count == 500, "selection caps at 500 loaded visits")
        for id in model.loadedIDs[300..<500] { model.toggle(id) }
        let firstID = model.loadedIDs[0]
        model.toggle(firstID); model.toggle(firstID)
        model.toggle(model.loadedIDs[499], extending: true)
        check(model.selected.count == 500, "Shift range counts new IDs rather than already selected IDs")
        model.setProfile("demo-personal")
        check(model.selected.isEmpty && model.visits.isEmpty, "profile change clears stale results synchronously")
        await model.reload()
        check(model.visits.allSatisfy { $0.profileID == "demo-personal" }, "new profile queries correct source")
        model.setProfile("demo-work")
        await model.reload()
        model.selecting = true
        await model.reload()
        model.toggle("demo-work-1")
        model.prepareDelete()
        check(model.pendingDelete?.ids == ["demo-work-1"], "confirmation freezes exact selection")
        await model.confirmDelete()
        check(!model.visits.contains { $0.id == "demo-work-1" }, "confirmed deletion refreshes results")
        model.selecting = true
        await model.reload()
        model.selectLoaded()
        model.beginQueryChange()
        check(model.selected.isEmpty && !model.visits.isEmpty && model.loading,
              "filter change clears selection and keeps the rows until the new results arrive")
        model.selecting = false
        await model.reload()
        if let group = model.groups.first(where: { $0.count > 1 }) {
            await model.expand(group)
            let child = model.groupPages[group.id]!.items[0]
            model.prepareDelete(ids: [child.id])
            check(model.pendingDelete?.ids == [child.id], "expanded visit can be deleted individually")
            model.pendingDelete = nil
        }
        await model.resetFixtures()
        check(!model.groups.isEmpty, "reset fixtures reloads even when scenario is unchanged")
        model.setScenario(.partialDelete)
        model.selecting = true
        await model.reload()
        model.selectLoaded()
        model.prepareDelete()
        await model.confirmDelete()
        check(model.failedDeletion?.ids.count == 75, "partial deletion retains exact failed IDs")
        model.retryFailedDeletion()
        check(model.pendingDelete?.details.count == 75, "retry confirmation lists only failed records")
        model.pendingDelete = nil
        model.setScenario(.normal)
        let slow = NativeHistoryModel(now: { now }, delay: .milliseconds(60))
        let stale = Task { await slow.reload() }
        try await Task.sleep(for: .milliseconds(10))
        slow.setProfile("demo-personal")
        await slow.reload()
        await stale.value
        check(!slow.groups.isEmpty && slow.groups.allSatisfy { $0.latest.profileID == "demo-personal" }, "late replies never cross Profile")
        let fiftyOne = (0..<51).map { HistoryVisit(id: "url-\($0)", profileID: "demo-personal", url: "https://example.com/\($0)", title: "", date: now) }
        model.prepareOpen(visits: fiftyOne)
        check(model.pendingOpen == nil, "51 distinct pages are rejected")
        model.prepareOpen(visits: Array(fiftyOne.prefix(11)))
        check(model.pendingOpen?.pageCount == 11, "11 pages require explicit confirmation")
        model.pendingOpen = nil
        model.prepareOpen(visits: Array(repeating: fiftyOne[0], count: 10))
        check(model.pendingOpen?.pageCount == 1 && model.pendingOpen?.selectedCount == 10, "open deduplicates exact URLs without changing selection count")
        model.pendingOpen = nil
        model.selecting = true
        check(!model.allowsFocusedActivation, "Return cannot activate selected records")
        model.selecting = false
        model.setScenario(.partialRestore)
        model.setTab(.archives)
        await model.reload()
        let lostSpace = model.archives.first { $0.isSplit && $0.spaceID == "deleted" }!
        model.prepareOpen(archives: [lostSpace])
        model.targetSpace = "Research"
        await model.runOpenQueue()
        check(model.failedOpen?.targetSpaces[lostSpace.id] == "Research", "unfinished restore freezes destination")
        model.retryFailedOpen()
        check(model.pendingOpen?.needsSpace == false, "retry does not ask for a different destination")
        model.targetSpace = "Reading"
        await model.runOpenQueue()
        check(model.failedOpen == nil && model.receipts.last?.contains("Research") == true, "retry uses original destination despite changed picker")
        model.setTab(.visits)
        model.setScenario(.error)
        await model.reload()
        check(model.error != nil && !model.loading, "read failure is distinct from empty")
        model.setScenario(.empty)
        await model.reload()
        check(model.error == nil && model.visits.isEmpty && model.groups.isEmpty, "empty is a successful query")
    }
}
