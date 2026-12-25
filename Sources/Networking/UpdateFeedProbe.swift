// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import Sparkle

/// Reads the newest build the update feed offers, without asking Sparkle.
///
/// Once Sparkle holds an update it fetched earlier, every further check resumes
/// that update and never loads the feed again, so Sparkle cannot say whether a
/// newer build has been published since. This probe answers only that question;
/// `StagedUpdateRefresh` acts on it, and Sparkle still does the real check,
/// download and signature validation afterwards.
///
/// Not routed through `APIClient`: the feed is a public static file that carries
/// no Phi identity, and Sparkle itself fetches it without a token.
struct UpdateFeedProbe {
    /// Short, because the user is waiting on a click and the fallback (offer the
    /// update already fetched) is always available.
    private static let requestTimeout: TimeInterval = 4

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// The newest build number in the feed that this Mac can install, or nil
    /// when the feed cannot be read.
    func newestVersion(at feedURL: URL) async -> String? {
        let request = URLRequest(url: feedURL,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.requestTimeout)
        guard let (data, response) = try? await session.data(for: request) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return nil
        }
        return Self.newestVersion(inAppcast: data, systemVersion: Self.currentSystemVersion)
    }

    /// Whether `candidate` is a later build than `version`, by Sparkle's own ordering.
    static func isVersion(_ candidate: String, newerThan version: String) -> Bool {
        SUStandardVersionComparator.default.compareVersion(version, toVersion: candidate) == .orderedAscending
    }

    /// The newest build number among the items this Mac can plainly install: a
    /// downloadable update with no gate other than the system version range.
    ///
    /// An item that carries any other gate (a channel, a phased rollout, a
    /// minimum update version, hardware requirements, information only) is
    /// ignored instead of judged, so it can never count as newer. Sparkle might
    /// refuse such a build after the client had dropped the update it already
    /// holds; ignoring it only keeps today's behaviour for that build.
    static func newestVersion(inAppcast data: Data, systemVersion: String) -> String? {
        let reader = AppcastReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else { return nil }

        var newest: String?
        for item in reader.items {
            guard let version = item.version, !version.isEmpty, !item.isGated else { continue }
            if let minimum = item.minimumSystemVersion, isVersion(minimum, newerThan: systemVersion) { continue }
            if let maximum = item.maximumSystemVersion, isVersion(systemVersion, newerThan: maximum) { continue }
            if let current = newest, !isVersion(version, newerThan: current) { continue }
            newest = version
        }
        return newest
    }

    private static var currentSystemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

private final class AppcastReader: NSObject, XMLParserDelegate {
    struct Item {
        /// Nil for an item without a downloadable enclosure.
        var version: String?
        var elementVersion: String?
        var minimumSystemVersion: String?
        var maximumSystemVersion: String?
        var isGated = false
    }

    private static let gates: Set<String> = [
        "sparkle:channel",
        "sparkle:phasedRolloutInterval",
        "sparkle:minimumUpdateVersion",
        "sparkle:hardwareRequirements",
        "sparkle:informationalUpdate",
    ]

    private(set) var items: [Item] = []
    private var current: Item?
    private var hasEnclosure = false
    private var text = ""
    /// Delta enclosures describe a patch from an older build, not the item.
    private var deltaDepth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        switch elementName {
        case "item":
            current = Item()
            hasEnclosure = false
        case "sparkle:deltas":
            deltaDepth += 1
        case "enclosure" where deltaDepth == 0:
            hasEnclosure = true
            current?.version = attributeDict["sparkle:version"]
        case _ where Self.gates.contains(elementName):
            current?.isGated = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        switch elementName {
        case "item":
            if var item = current {
                // The enclosure attribute wins over the element, as it does in Sparkle.
                item.version = hasEnclosure ? (item.version ?? item.elementVersion) : nil
                items.append(item)
            }
            current = nil
        case "sparkle:deltas":
            deltaDepth -= 1
        case "sparkle:version" where deltaDepth == 0:
            if !value.isEmpty { current?.elementVersion = value }
        case "sparkle:minimumSystemVersion":
            if !value.isEmpty { current?.minimumSystemVersion = value }
        case "sparkle:maximumSystemVersion":
            if !value.isEmpty { current?.maximumSystemVersion = value }
        default:
            break
        }
    }
}
#endif
