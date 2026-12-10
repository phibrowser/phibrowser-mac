// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SitePreviewTests: XCTestCase {
    private static let describeJSON = """
    {"requestId":"d1","protocolVersion":1,"capabilitiesVersion":"1","services":[
      {"service":"gmail","match":[{"host":"mail.google.com","pathPrefix":"/mail"}],"sections":["unread"]},
      {"service":"notion","match":[{"host":"app.notion.com"},{"host":"www.notion.so"}],"sections":["recent"]},
      {"service":"linear","match":[{"host":"linear.app"}],"sections":["assigned","created"]},
      {"service":"calendar","match":[{"host":"calendar.google.com"}],"sections":["upcoming"]}
    ]}
    """

    private static let gmailResult = """
    {"requestId":"REQ","capabilitiesVersion":"1","fetchedAt":"2026-12-02T08:00:00.000Z","preview":{
      "service":"gmail","status":{"state":"ok"},"accounts":[{
        "status":{"state":"ok"},
        "account":{"key":"ada@example.com","email":"ada@example.com","displayName":"Ada",
                   "avatar":{"kind":"url","url":"https://lh3.googleusercontent.com/a"},"matchesUrl":true,"authUser":1},
        "inboxUrl":"https://mail.google.com/mail/u/1/#inbox",
        "composeUrl":"https://mail.google.com/mail/u/1/#inbox?compose=new","unreadCount":42,
        "messages":[{"id":"1789","subject":"Q4","snippet":"Numbers","from":{"name":"Grace","email":"g@example.com"},
                     "receivedAt":"2026-12-02T07:58:00Z","url":"https://mail.google.com/mail?message_id=1"}]
      }]
    }}
    """

    /// Store tests read settings from a fresh suite, not the test host's saved preferences.
    private func makeDefaults() throws -> UserDefaults {
        let suite = "SitePreviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func spin(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func decodeDescribe() throws -> SitePreviewCapabilities {
        let result = try JSONDecoder().decode(
            SitePreviewDescribeResult.self, from: Data(Self.describeJSON.utf8))
        return SitePreviewCapabilities(
            capabilitiesVersion: result.capabilitiesVersion, services: result.services)
    }

    func testCapabilitiesMatchHostAndPathPrefix() throws {
        let capabilities = try decodeDescribe()
        XCTAssertEqual(capabilities.capability(for: "https://mail.google.com/mail/u/0/#inbox")?.service, .gmail)
        XCTAssertNil(capabilities.capability(for: "https://mail.google.com/chat"))
        XCTAssertEqual(capabilities.capability(for: "https://app.notion.com/abc")?.service, .notion)
        XCTAssertEqual(capabilities.capability(for: "https://linear.app/phi/my-issues")?.sections, ["assigned", "created"])
        XCTAssertNil(capabilities.capability(for: "https://calendar.google.com/"), "unknown services have no UI")
        XCTAssertNil(capabilities.capability(for: "https://example.com/"))
    }

    func testDecodesEachServicePreview() throws {
        let gmail = try JSONDecoder().decode(
            SitePreviewQueryResult.self,
            from: Data(Self.gmailResult.replacingOccurrences(of: "REQ", with: "q").utf8))
        guard case .gmail(let preview) = gmail.preview else { return XCTFail("expected gmail") }
        XCTAssertEqual(preview.accounts.first?.unreadCount, 42)
        XCTAssertEqual(
            preview.accounts.first?.composeUrl?.absoluteString,
            "https://mail.google.com/mail/u/1/#inbox?compose=new")
        XCTAssertEqual(preview.accounts.first?.account.title, "Ada")
        XCTAssertEqual(preview.accounts.first?.messages.first?.from.name, "Grace")
        XCTAssertNotNil(SitePreviewDate.parse(preview.accounts.first?.messages.first?.receivedAt))

        let notion = """
        {"requestId":"n","capabilitiesVersion":"1","fetchedAt":"x","preview":{"service":"notion","status":{"state":"ok"},
          "workspaces":[{"status":{"state":"ok"},"account":{"key":"u","matchesUrl":false},
            "workspace":{"id":"s","name":"Phi","url":"https://app.notion.com"},
            "newPageUrl":"https://app.notion.com/new",
            "pages":[{"id":"p","title":"","icon":{"kind":"emoji","value":"📄"},"kind":"database",
                      "visitedAt":"2026-12-02T07:00:00.000Z","url":"https://app.notion.com/p"}]}]}}
        """
        guard case .notion(let notionPreview) = try JSONDecoder().decode(
            SitePreviewQueryResult.self, from: Data(notion.utf8)).preview else {
            return XCTFail("expected notion")
        }
        XCTAssertEqual(notionPreview.workspaces.first?.pages.first?.kind, .database)
        XCTAssertEqual(notionPreview.workspaces.first?.newPageUrl?.absoluteString, "https://app.notion.com/new")
        XCTAssertEqual(notionPreview.workspaces.first?.pages.first?.icon, .emoji("📄"))

        let linear = """
        {"requestId":"l","capabilitiesVersion":"1","fetchedAt":"x","preview":{"service":"linear",
          "status":{"state":"signedOut","signInUrl":"https://linear.app/login"},"workspaces":[]}}
        """
        let linearResult = try JSONDecoder().decode(SitePreviewQueryResult.self, from: Data(linear.utf8))
        XCTAssertEqual(linearResult.preview?.status, .signedOut(signInURL: URL(string: "https://linear.app/login")!))
    }

    func testDecodesInlinedImage() throws {
        let json = #"{"kind":"data","dataUrl":"data:image/png;base64,AAEC"}"#
        XCTAssertEqual(
            try JSONDecoder().decode(SitePreviewImage.self, from: Data(json.utf8)),
            .data(Data([0, 1, 2])))
    }

    func testUnreadableImageIsDroppedWithoutFailingThePreview() throws {
        let json = """
        {"requestId":"n","capabilitiesVersion":"1","preview":{"service":"notion","status":{"state":"ok"},
          "workspaces":[{"status":{"state":"ok"},
            "account":{"key":"u","avatar":{"kind":"svg","markup":"<svg/>"},"matchesUrl":false},
            "workspace":{"id":"s","name":"Phi","icon":{"kind":"url","url":""},"url":"https://app.notion.com"},
            "pages":[{"id":"p","title":"Roadmap","icon":{"kind":"data","dataUrl":"not a data URL"},"kind":"page",
                      "visitedAt":"2026-12-02T07:00:00.000Z","url":"https://app.notion.com/p"},
                     {"id":"q","title":"Notes","icon":{"kind":"emoji","value":"📄"},"kind":"page",
                      "visitedAt":"2026-12-02T06:00:00.000Z","url":"https://app.notion.com/q"}]}]}}
        """
        guard case .notion(let preview) = try decodePreview(json) else { return XCTFail("expected notion") }
        let section = try XCTUnwrap(preview.workspaces.first)
        XCTAssertNil(section.account.avatar)
        XCTAssertNil(section.workspace.icon)
        XCTAssertEqual(section.pages.map(\.title), ["Roadmap", "Notes"])
        XCTAssertEqual(section.pages.map(\.icon), [nil, .emoji("📄")])
    }

    func testUnknownLinearStateTypeDoesNotFailThePreview() throws {
        let json = """
        {"requestId":"l","capabilitiesVersion":"1","preview":{"service":"linear","status":{"state":"ok"},"workspaces":[{
          "status":{"state":"ok"},"account":{"key":"a","matchesUrl":true},
          "organization":{"id":"o","name":"Phi","urlKey":"phi"},
          "assigned":{"url":"https://linear.app/phi/my-issues/assigned","issues":[
            {"id":"1","identifier":"PHI-1","title":"t","url":"https://linear.app/phi/issue/PHI-1",
             "state":{"id":"s","name":"Duplicate","type":"duplicate","color":"#95a2b3"},"priority":0,
             "team":{"id":"t","key":"PHI","name":"Phi"},"labels":[],"updatedAt":"2026-12-02T07:30:00Z"},
            {"id":"2","identifier":"PHI-2","title":"t","url":"https://linear.app/phi/issue/PHI-2",
             "state":{"id":"s2","name":"In Progress","type":"started","color":"#f2c94c"},"priority":0,
             "team":{"id":"t","key":"PHI","name":"Phi"},"labels":[],"updatedAt":"2026-12-02T07:00:00Z"}]}}]}}
        """
        guard case .linear(let preview) = try decodePreview(json) else { return XCTFail("expected linear") }
        XCTAssertEqual(preview.workspaces.first?.assigned?.issues.map(\.state.type), [.unknown, .started])
        XCTAssertEqual(preview.workspaces.first?.assigned?.issues.first?.state.name, "Duplicate")
    }

    func testStoreDescribesThenQueriesAndCachesTheResult() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        var clock = Date(timeIntervalSince1970: 1_000)
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            now: { clock },
            defaults: try makeDefaults()
        )
        let url = "https://mail.google.com/mail/u/1/"
        let key = SitePreviewStore.Key(profileID: "Default", url: url)

        XCTAssertNil(store.capability(for: url, windowID: 3))
        XCTAssertEqual(sent.map(\.type), [SitePreviewStore.describeType])
        XCTAssertEqual(sent[0].payload["windowId"] as? Int, 3)
        let describeID = try XCTUnwrap(sent[0].payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        XCTAssertEqual(store.capability(for: url, windowID: 3)?.service, .gmail)

        store.refreshIfNeeded(key: key, windowID: 3)
        spin(until: { sent.count == 2 })
        let query = try XCTUnwrap(sent.last)
        XCTAssertEqual(query.type, SitePreviewStore.queryType)
        XCTAssertEqual(query.payload["service"] as? String, "gmail")
        XCTAssertEqual(query.payload["sections"] as? [String], ["unread"])
        XCTAssertEqual(store.entry(for: key)?.isLoading, true)

        let queryID = try XCTUnwrap(query.payload["requestId"] as? String)
        store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        spin(until: { store.entry(for: key)?.isLoading == false })
        XCTAssertEqual(store.entry(for: key)?.isLoading, false)
        XCTAssertNotNil(store.entry(for: key)?.preview)

        let sentBefore = sent.count
        store.refreshIfNeeded(key: key, windowID: 3)
        XCTAssertEqual(sent.count, sentBefore, "a fresh result is reused")
        clock = clock.addingTimeInterval(31)
        store.refreshIfNeeded(key: key, windowID: 3)
        spin(until: { sent.count == sentBefore + 1 })
        XCTAssertEqual(sent.count, sentBefore + 1)
    }

    func testWatchedItemsAreQueriedOnceDescribedAndGmailReportsUnread() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            isAppVisible: { true },
            defaults: try makeDefaults())
        let gmailKey = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let notionKey = SitePreviewStore.Key(profileID: "Default", url: "https://app.notion.com/x")
        let otherKey = SitePreviewStore.Key(profileID: "Default", url: "https://example.com/")

        let watches = [
            store.watch(key: gmailKey, windowID: 3),
            store.watch(key: notionKey, windowID: 3),
            store.watch(key: otherKey, windowID: 3),
        ]
        XCTAssertEqual(sent.map(\.type), [SitePreviewStore.describeType])
        let describeID = try XCTUnwrap(sent[0].payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 3 })
        XCTAssertEqual(Set(sent.dropFirst().map { $0.payload["url"] as? String }), [gmailKey.url, notionKey.url],
                       "URLs that match no service are not queried")
        let now = try XCTUnwrap(SitePreviewDate.parse("2026-12-02T08:00:00Z"))
        XCTAssertNil(SitePreviewActivity(store.entry(for: gmailKey)?.preview, now: now))

        let gmailQuery = try XCTUnwrap(sent.first { $0.payload["url"] as? String == gmailKey.url })
        let queryID = try XCTUnwrap(gmailQuery.payload["requestId"] as? String)
        store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        spin(until: { store.entry(for: gmailKey)?.preview != nil })
        XCTAssertEqual(SitePreviewActivity(store.entry(for: gmailKey)?.preview, now: now), .recentUnreadMail(1))
        XCTAssertNil(SitePreviewActivity(store.entry(for: notionKey)?.preview, now: now))
        watches.forEach { $0.cancel() }
    }

    func testPollingWaitsForTheServiceIntervalAndAVisibleWindow() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var visible = true
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            now: { clock },
            isAppVisible: { visible },
            defaults: try makeDefaults())
        let key = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let watch = store.watch(key: key, windowID: 3)
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 2 })
        let queryID = try XCTUnwrap(sent.last?.payload["requestId"] as? String)
        store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        spin(until: { store.entry(for: key)?.isLoading == false })

        clock += 60
        store.pollWatched()
        XCTAssertEqual(sent.count, 2, "Gmail's interval has not passed")

        // Past the interval even in Low Power Mode.
        clock += 3 * SitePreviewStore.pollInterval(for: .gmail)
        visible = false
        store.pollWatched()
        XCTAssertEqual(sent.count, 2, "no polling while every window is hidden")

        visible = true
        store.pollWatched()
        spin(until: { sent.count == 3 })
        XCTAssertEqual(sent.last?.type, SitePreviewStore.queryType)
        watch.cancel()
    }

    func testLeavingATabRequeriesWatchedItemsOfItsServiceAtOnce() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            isAppVisible: { true },
            defaults: try makeDefaults())
        let gmailKey = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let otherProfileKey = SitePreviewStore.Key(profileID: "Work", url: "https://mail.google.com/mail/u/0/")
        let notionKey = SitePreviewStore.Key(profileID: "Default", url: "https://app.notion.com/x")
        let watches = [
            store.watch(key: gmailKey, windowID: 3),
            store.watch(key: otherProfileKey, windowID: 4),
            store.watch(key: notionKey, windowID: 3),
        ]
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 4 })
        // Any decodable preview settles each entry; the payload's service does not matter here.
        for query in sent.dropFirst() {
            let queryID = try XCTUnwrap(query.payload["requestId"] as? String)
            store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        }
        let keys = [gmailKey, otherProfileKey, notionKey]
        spin(until: { keys.allSatisfy { store.entry(for: $0)?.fetchedAt != nil } })
        XCTAssertTrue(keys.allSatisfy { store.entry(for: $0)?.isLoading == false })
        let isLoading = { keys.map { store.entry(for: $0)?.isLoading == true } }

        store.refreshWatched(leaving: "https://example.com/", profileID: "Default")
        XCTAssertEqual(isLoading(), [false, false, false], "a tab with no service re-queries nothing")

        store.refreshWatched(leaving: "https://mail.google.com/mail/u/1/#inbox/abc", profileID: "Default")
        XCTAssertEqual(isLoading(), [true, false, false],
                       "only the same service in the same profile, even with a fresh result")
        watches.forEach { $0.cancel() }
    }

    func testATurnedOffSiteIsNeverQueriedAndLosesItsData() throws {
        let defaults = try makeDefaults()
        var sent: [(type: String, payload: [String: Any])] = []
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            isAppVisible: { true },
            defaults: defaults)
        let gmailKey = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let notionKey = SitePreviewStore.Key(profileID: "Default", url: "https://app.notion.com/x")
        let watches = [store.watch(key: gmailKey, windowID: 3), store.watch(key: notionKey, windowID: 3)]
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 3 })
        let queryID = { (url: String) in sent.last { $0.payload["url"] as? String == url }?.payload["requestId"] as? String }
        let reply = { (id: String?) in
            store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: id ?? ""))
        }
        reply(queryID(gmailKey.url))
        spin(until: { store.entry(for: gmailKey)?.preview != nil })
        let firstNotionQuery = queryID(notionKey.url)

        // Settings reach the store through the defaults notification.
        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.gmail))
        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.notion))
        spin(until: { store.fetchingServices == [.googleCalendar, .linear] })
        XCTAssertEqual(store.fetchingServices, [.googleCalendar, .linear])
        XCTAssertNil(store.entry(for: gmailKey), "a turned-off site's data is dropped")
        XCTAssertNil(store.capability(for: gmailKey.url, windowID: 3), "hover cards skip a turned-off site")

        reply(firstNotionQuery)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(store.entry(for: notionKey), "a late reply for a turned-off site is dropped")

        let sentBefore = sent.count
        store.refreshIfNeeded(key: notionKey, windowID: 3)
        store.refreshWatched(leaving: "https://app.notion.com/y", profileID: "Default")
        store.pollWatched()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(sent.count, sentBefore, "nothing queries a turned-off site")

        defaults.set(true, forKey: SitePreviewSiteSettings.fetchesKey(.gmail))
        spin(until: { sent.count == sentBefore + 1 })
        XCTAssertEqual(store.entry(for: gmailKey)?.isLoading, true, "a site turned back on is queried at once")
        let replacedQuery = queryID(gmailKey.url)

        // Off and on again while that query is out: only the newest reply counts.
        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.gmail))
        spin(until: { !store.fetchingServices.contains(.gmail) })
        defaults.set(true, forKey: SitePreviewSiteSettings.fetchesKey(.gmail))
        spin(until: { sent.count == sentBefore + 2 })
        let latestQuery = queryID(gmailKey.url)
        XCTAssertNotEqual(replacedQuery, latestQuery)
        reply(replacedQuery)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(store.entry(for: gmailKey)?.isLoading, true, "an older reply does not settle the entry")
        reply(latestQuery)
        spin(until: { store.entry(for: gmailKey)?.preview != nil })
        XCTAssertNotNil(store.entry(for: gmailKey)?.preview)
        XCTAssertNil(store.entry(for: notionKey))
        watches.forEach { $0.cancel() }
    }

    func testARefreshQueuedJustBeforeTheSiteIsTurnedOffSendsNothing() throws {
        let defaults = try makeDefaults()
        var sent: [(type: String, payload: [String: Any])] = []
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            defaults: defaults)
        let key = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        XCTAssertNil(store.capability(for: key.url, windowID: 3))
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        XCTAssertNotNil(store.capability(for: key.url, windowID: 3))

        store.refreshIfNeeded(key: key, windowID: 3)
        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.gmail))
        spin(until: { store.entry(for: key) == nil })
        XCTAssertNil(store.entry(for: key))
        XCTAssertEqual(sent.map(\.type), [SitePreviewStore.describeType], "the queued query never went out")
    }

    func testTurningOffTheDotKeepsQueryingEverySite() throws {
        let defaults = try makeDefaults()
        let store = SitePreviewStore(broadcast: { _, _ in true }, defaults: defaults)
        XCTAssertTrue(store.showsDot)

        defaults.set(false, forKey: SitePreviewSiteSettings.showsDotKey)
        store.siteSettingsChanged()
        XCTAssertFalse(store.showsDot)
        XCTAssertEqual(store.fetchingServices, Set(SitePreviewService.allCases))
    }

    func testTheMasterSwitchTurnsOffEverySite() throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.notion))
        XCTAssertEqual(SitePreviewSiteSettings.fetchingServices(in: defaults), [.gmail, .googleCalendar, .linear])

        defaults.set(false, forKey: SitePreviewSiteSettings.enabledKey)
        XCTAssertEqual(SitePreviewSiteSettings.fetchingServices(in: defaults), [])

        defaults.set(true, forKey: SitePreviewSiteSettings.enabledKey)
        XCTAssertEqual(SitePreviewSiteSettings.fetchingServices(in: defaults), [.gmail, .googleCalendar, .linear],
                       "each site keeps its own switch")
    }

    func testTurningEverySiteOffTurnsTheMasterSwitchOffAndBack() throws {
        let defaults = try makeDefaults()
        let enabled = { defaults.object(forKey: SitePreviewSiteSettings.enabledKey) as? Bool ?? true }

        for service in [SitePreviewService.gmail, .googleCalendar, .linear] {
            defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(service))
            SitePreviewSiteSettings.syncMasterSwitchAfterSiteChange(in: defaults)
        }
        XCTAssertTrue(enabled(), "one site is still on")

        defaults.set(false, forKey: SitePreviewSiteSettings.fetchesKey(.notion))
        SitePreviewSiteSettings.syncMasterSwitchAfterSiteChange(in: defaults)
        XCTAssertFalse(enabled())

        defaults.set(true, forKey: SitePreviewSiteSettings.enabledKey)
        SitePreviewSiteSettings.syncSitesAfterMasterChange(in: defaults)
        XCTAssertEqual(SitePreviewSiteSettings.fetchingServices(in: defaults), Set(SitePreviewService.allCases))
    }

    func testWatchingWhileHiddenWaitsForAVisibleWindow() throws {
        var sent: [String] = []
        var visible = false
        let store = SitePreviewStore(
            broadcast: { type, _ in
                sent.append(type)
                return true
            },
            isAppVisible: { visible },
            defaults: try makeDefaults())
        let key = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/0/")
        let watch = store.watch(key: key, windowID: 3)
        XCTAssertTrue(sent.isEmpty)

        visible = true
        store.pollWatched()
        XCTAssertEqual(sent, [SitePreviewStore.describeType])
        watch.cancel()
    }

    func testQueriesGoThroughAWatchingWindowThatHasABrowser() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        let dormantWindow = 7
        var visible = false
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            isAppVisible: { visible },
            windowHasBrowser: { $0 != dormantWindow },
            defaults: try makeDefaults())
        let key = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let liveWatch = store.watch(key: key, windowID: 3)
        let dormantWatch = store.watch(key: key, windowID: dormantWindow)
        XCTAssertTrue(sent.isEmpty)

        // A poll started from the dormant window still describes through window 3.
        visible = true
        let secondDormantWatch = store.watch(key: key, windowID: dormantWindow)
        XCTAssertEqual(sent.map(\.type), [SitePreviewStore.describeType])
        XCTAssertEqual(sent.first?.payload["windowId"] as? Int, 3)
        let describeID = try XCTUnwrap(sent[0].payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 2 })
        XCTAssertEqual(sent.last?.payload["windowId"] as? Int, 3)
        let queryID = try XCTUnwrap(sent.last?.payload["requestId"] as? String)
        store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        spin(until: { store.entry(for: key)?.isLoading == false })

        store.refreshWatched(leaving: "https://mail.google.com/mail/u/1/#inbox", profileID: "Default")
        spin(until: { sent.count == 3 })
        XCTAssertEqual(sent.dropFirst().map { $0.payload["windowId"] as? Int }, [3, 3])
        dormantWatch.cancel()
        secondDormantWatch.cancel()
        liveWatch.cancel()
    }

    func testPresentingASpaceRequeriesItsItemsUnlessJustFetched() throws {
        var sent: [(type: String, payload: [String: Any])] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return true
            },
            now: { clock },
            isAppVisible: { true },
            defaults: try makeDefaults())
        let gmailKey = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        let notionKey = SitePreviewStore.Key(profileID: "Default", url: "https://app.notion.com/x")
        let watches = [
            store.watch(key: gmailKey, windowID: 3),
            store.watch(key: gmailKey, windowID: 4),
            store.watch(key: notionKey, windowID: 4),
        ]
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))
        spin(until: { sent.count == 3 })
        for query in sent.dropFirst() {
            let queryID = try XCTUnwrap(query.payload["requestId"] as? String)
            store.handleQueryResult(payload: Self.gmailResult.replacingOccurrences(of: "REQ", with: queryID))
        }
        spin(until: { [gmailKey, notionKey].allSatisfy { store.entry(for: $0)?.isLoading == false } })

        store.refreshWatched(inWindow: 3)
        XCTAssertEqual(store.entry(for: gmailKey)?.isLoading, false, "a result fetched within maxAge is reused")
        XCTAssertEqual(sent.count, 3)

        clock += 31
        store.refreshWatched(inWindow: 3)
        spin(until: { sent.count == 4 })
        XCTAssertEqual(sent.dropFirst(3).map { $0.payload["url"] as? String }, [gmailKey.url],
                       "only the items the presented window watches")
        watches.forEach { $0.cancel() }
    }

    func testAnUndeliveredQueryFailsAtOnce() throws {
        var delivers = true
        var sent: [(type: String, payload: [String: Any])] = []
        let store = SitePreviewStore(
            broadcast: { type, payload in
                let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
                sent.append((type, object ?? [:]))
                return delivers
            },
            defaults: try makeDefaults())
        let key = SitePreviewStore.Key(profileID: "Default", url: "https://mail.google.com/mail/u/1/")
        XCTAssertNil(store.capability(for: key.url, windowID: 3))
        let describeID = try XCTUnwrap(sent.first?.payload["requestId"] as? String)
        store.handleDescribeResult(payload: Self.describeJSON.replacingOccurrences(of: "\"d1\"", with: "\"\(describeID)\""))

        delivers = false
        store.refreshIfNeeded(key: key, windowID: 3)
        spin(until: { store.entry(for: key)?.failed == true })
        XCTAssertEqual(store.entry(for: key)?.failed, true)
        XCTAssertEqual(store.entry(for: key)?.isLoading, false, "no wait for the reply timeout")
    }

    func testDecodesGoogleCalendarPreview() throws {
        let json = """
        {"requestId":"c","capabilitiesVersion":"2","fetchedAt":"x","preview":{"service":"googleCalendar","status":{"state":"ok"},
          "accounts":[{"status":{"state":"ok"},"account":{"key":"a@example.com","email":"a@example.com","matchesUrl":true,"authUser":0},
            "calendarUrl":"https://calendar.google.com/calendar/u/0/r",
            "newEventUrl":"https://calendar.google.com/calendar/u/0/r/eventedit",
            "events":[{"id":"e","title":"Standup","start":"2026-12-04T10:00:00+08:00","end":"2026-12-04T10:30:00+08:00",
                       "color":"#039be5","url":"https://www.google.com/calendar/event?eid=e"}]}]}}
        """
        let result = try JSONDecoder().decode(SitePreviewQueryResult.self, from: Data(json.utf8))
        guard case .googleCalendar(let preview) = result.preview else { return XCTFail("expected calendar") }
        XCTAssertEqual(preview.accounts.first?.events.first?.title, "Standup")
        XCTAssertEqual(
            preview.accounts.first?.newEventUrl?.absoluteString,
            "https://calendar.google.com/calendar/u/0/r/eventedit")
    }

    private func calendarEvent(_ id: String, _ start: Date, minutes: Double) -> GoogleCalendarEvent {
        let formatter = ISO8601DateFormatter()
        return GoogleCalendarEvent(
            id: id, title: id,
            start: formatter.string(from: start),
            end: formatter.string(from: start.addingTimeInterval(minutes * 60)),
            color: nil, url: URL(string: "https://calendar.google.com")!)
    }

    func testCalendarLayoutShowsTodayFromTheCurrentHour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        let layout = SitePreviewCalendarLayout(
            events: [
                calendarEvent("a", day.addingTimeInterval(16 * 3600), minutes: 60),
                calendarEvent("b", day.addingTimeInterval(16.5 * 3600), minutes: 60),
                calendarEvent("late", day.addingTimeInterval(22 * 3600), minutes: 30),
                calendarEvent("tomorrow", day.addingTimeInterval(33 * 3600), minutes: 30),
            ],
            now: day.addingTimeInterval(14.5 * 3600), calendar: calendar)
        XCTAssertEqual(layout.windowStart, day.addingTimeInterval(14 * 3600))
        XCTAssertEqual(layout.blocks.map(\.id), ["a", "b"])
        XCTAssertEqual(layout.blocks.map(\.column), [0, 1])
        XCTAssertEqual(layout.columns, 2)
    }

    func testCalendarLayoutIgnoresLaterDaysAndKeepsTheWindowInToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        let layout = SitePreviewCalendarLayout(
            events: [calendarEvent("tomorrow", day.addingTimeInterval(33 * 3600), minutes: 30)],
            now: day.addingTimeInterval(22.5 * 3600), calendar: calendar)
        XCTAssertEqual(layout.windowStart, day.addingTimeInterval(18 * 3600))
        XCTAssertTrue(layout.blocks.isEmpty)
    }

    func testCalendarLayoutKeepsTheCurrentHourDuringALongEvent() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        let layout = SitePreviewCalendarLayout(
            events: [
                calendarEvent("long", day.addingTimeInterval(8 * 3600), minutes: 9 * 60),
                calendarEvent("short1", day.addingTimeInterval(15 * 3600), minutes: 15),
                calendarEvent("short2", day.addingTimeInterval(15.25 * 3600), minutes: 15),
            ],
            now: day.addingTimeInterval(14 * 3600), calendar: calendar)
        XCTAssertEqual(layout.windowStart, day.addingTimeInterval(14 * 3600))
        XCTAssertEqual(layout.blocks.map(\.id), ["long", "short1", "short2"])
        XCTAssertEqual(layout.blocks.map(\.column), [0, 1, 2], "short events take 30 minutes on screen")
    }

    // MARK: Activity

    private func decodePreview(_ json: String) throws -> SitePreview? {
        try JSONDecoder().decode(SitePreviewQueryResult.self, from: Data(json.utf8)).preview
    }

    func testActivityCountsUnreadMailFromTheLastHour() throws {
        let now = try XCTUnwrap(SitePreviewDate.parse("2026-12-02T08:00:00Z"))
        let message = { (id: String, receivedAt: String) in
            """
            {"id":"\(id)","subject":"s","snippet":"","from":{"email":"g@example.com"},"receivedAt":"\(receivedAt)","url":""}
            """
        }
        let preview = try decodePreview("""
        {"requestId":"g","capabilitiesVersion":"1","preview":{"service":"gmail","status":{"state":"ok"},"accounts":[{
          "status":{"state":"ok"},"account":{"key":"a","matchesUrl":true},
          "inboxUrl":"https://mail.google.com/mail/u/0/#inbox","unreadCount":3,"messages":[
            \(message("1", "2026-12-02T07:58:00Z")),
            \(message("2", "2026-12-02T07:00:00.000Z")),
            \(message("3", "2026-12-02T06:59:00Z"))]}]}}
        """)

        XCTAssertEqual(SitePreviewActivity(preview, now: now), .recentUnreadMail(2))
        XCTAssertEqual(SitePreviewActivity(preview, now: now.addingTimeInterval(3 * 3600)), .olderUnreadMail)
        let allRead = try decodePreview("""
        {"requestId":"g","capabilitiesVersion":"1","preview":{"service":"gmail","status":{"state":"ok"},"accounts":[{
          "status":{"state":"ok"},"account":{"key":"a","matchesUrl":true},
          "inboxUrl":"https://mail.google.com/mail/u/0/#inbox","unreadCount":0,"messages":[]}]}}
        """)
        XCTAssertNil(SitePreviewActivity(allRead, now: now))
    }

    func testActivityCountsEachRecentlyUpdatedIssueOnce() throws {
        let now = try XCTUnwrap(SitePreviewDate.parse("2026-12-02T08:00:00Z"))
        let issue = { (id: String, updatedAt: String) in
            """
            {"id":"\(id)","identifier":"PHI-\(id)","title":"t","url":"https://linear.app/phi/issue/PHI-\(id)",
             "state":{"id":"s","name":"Todo","type":"unstarted","color":"#e2e2e2"},"priority":0,
             "team":{"id":"t","key":"PHI","name":"Phi"},"labels":[],"updatedAt":"\(updatedAt)"}
            """
        }
        let preview = try decodePreview("""
        {"requestId":"l","capabilitiesVersion":"1","preview":{"service":"linear","status":{"state":"ok"},"workspaces":[{
          "status":{"state":"ok"},"account":{"key":"a","matchesUrl":true},
          "organization":{"id":"o","name":"Phi","urlKey":"phi"},
          "assigned":{"url":"https://linear.app/phi/my-issues/assigned","issues":[
            \(issue("1", "2026-12-02T07:30:00Z")), \(issue("2", "2026-12-01T08:00:00Z"))]},
          "created":{"url":"https://linear.app/phi/my-issues/created","issues":[
            \(issue("1", "2026-12-02T07:30:00Z")), \(issue("3", "2026-12-02T07:45:00Z"))]}}]}}
        """)

        XCTAssertEqual(SitePreviewActivity(preview, now: now), .recentlyUpdatedIssues(2))
    }

    func testActivityCountsEventsStartingInTheNextHour() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            calendarEvent("ongoing", now.addingTimeInterval(-600), minutes: 60),
            calendarEvent("soon", now.addingTimeInterval(600), minutes: 30),
            calendarEvent("edge", now.addingTimeInterval(3599), minutes: 30),
            calendarEvent("later", now.addingTimeInterval(3600), minutes: 30),
        ]
        let preview = SitePreview.googleCalendar(GoogleCalendarPreview(status: .ok, accounts: [
            GoogleCalendarAccountSection(
                status: .ok,
                account: SitePreviewAccount(key: "a", email: nil, displayName: nil, avatar: nil, matchesUrl: true),
                calendarUrl: URL(string: "https://calendar.google.com")!,
                newEventUrl: nil,
                events: events)
        ]))

        XCTAssertEqual(SitePreviewActivity(preview, now: now), .upcomingEvents(2))
        XCTAssertNil(SitePreviewActivity(nil, now: now))
    }
}
