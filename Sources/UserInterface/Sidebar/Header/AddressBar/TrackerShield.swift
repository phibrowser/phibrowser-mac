// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// What the address bar's shield popover shows: how much Chromium's content
/// blocking has stopped for this profile, whether it is working, and the
/// switches that change it. Chromium counts blocked requests per profile and
/// per session only, so there is no per-page or per-tracker breakdown here.
struct TrackerShieldView: View {
    @ObservedObject var settings: ContentBlockingSettings
    let siteToggle: SiteContentBlockingToggle?
    let siteName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            categoryToggle(
                NSLocalizedString("addressBar.trackerShield.ads", value: "Block ads", comment: "Tracker shield popover - Switch for ad blocking"),
                category: .ads, isOn: settings.state?.blockAds)
            categoryToggle(
                NSLocalizedString("addressBar.trackerShield.trackers", value: "Block trackers", comment: "Tracker shield popover - Switch for tracker blocking"),
                category: .trackers, isOn: settings.state?.blockTrackers)
            categoryToggle(
                NSLocalizedString("addressBar.trackerShield.cookieBanners", value: "Hide cookie banners", comment: "Tracker shield popover - Switch for cookie banner blocking"),
                category: .cookieBanners, isOn: settings.state?.blockCookieBanners)
            if let siteToggle {
                Divider()
                Toggle(isOn: Binding(
                    get: { siteToggle.isBlocking ?? true },
                    set: { _ in siteToggle.toggle() }
                )) {
                    Text(String(format: NSLocalizedString("addressBar.trackerShield.site", value: "Blocking on %@", comment: "Tracker shield popover - Switch that turns blocking off or on for one site; %@ is the site's name"), siteName))
                }
                .disabled(siteToggle.isBlocking == nil)
            }
        }
        .padding(16)
        .frame(width: 280)
        .onAppear { settings.refresh() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(settings.state?.sessionBlockedCount ?? 0)")
                .font(.system(size: 34, weight: .semibold, design: .rounded))
            Text(NSLocalizedString("addressBar.trackerShield.blockedCount", value: "requests blocked this session", comment: "Tracker shield popover - Caption under the number of requests content blocking stopped in this profile since it was loaded"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusLine: String {
        guard let state = settings.state else {
            return NSLocalizedString("addressBar.trackerShield.status.loading", value: "Reading blocking status…", comment: "Tracker shield popover - Status while the profile's blocking state is being read")
        }
        switch state.status {
        case .active:
            return NSLocalizedString("addressBar.trackerShield.status.active", value: "Blocking is active", comment: "Tracker shield popover - Status when content blocking is working")
        case .building:
            return NSLocalizedString("addressBar.trackerShield.status.building", value: "Updating block lists…", comment: "Tracker shield popover - Status while the rule set is being rebuilt")
        case .degraded:
            return state.statusDetail.isEmpty
                ? NSLocalizedString("addressBar.trackerShield.status.degraded", value: "Blocking is partly working", comment: "Tracker shield popover - Status when blocking works only in part")
                : state.statusDetail
        case .disabled:
            return NSLocalizedString("addressBar.trackerShield.status.disabled", value: "Blocking is off", comment: "Tracker shield popover - Status when every blocking switch is off")
        case .noLists:
            return NSLocalizedString("addressBar.trackerShield.status.noLists", value: "Download a block list in Settings to start blocking", comment: "Tracker shield popover - Status when a switch is on but no block list is downloaded")
        }
    }

    private func categoryToggle(_ title: String, category: ContentBlockingCategory, isOn: Bool?) -> some View {
        Toggle(title, isOn: Binding(
            get: { isOn ?? false },
            set: { settings.setCategory(category, enabled: $0) }
        ))
        .disabled(isOn == nil)
    }
}

@MainActor
enum TrackerShieldPresenter {
    private static var popover: NSPopover?

    /// Shows the shield for the page at `urlString`, anchored under `anchor`.
    /// Does nothing for a private window or a URL that is not a site: the
    /// bridge addresses a profile by its on-disk name, so a private window's
    /// changes would land in the regular profile.
    static func present(browserState: BrowserState?, urlString: String, anchor: NSView) {
        guard let browserState, !browserState.isIncognito, !browserState.profileId.isEmpty else { return }
        popover?.close()
        let settings = ContentBlockingSettings(profileId: browserState.profileId)
        // Share `settings` so the site switch redraws when its state changes.
        let toggle = SiteContentBlockingToggle(urlString: urlString,
                                               profileId: browserState.profileId,
                                               isIncognito: browserState.isIncognito,
                                               settings: settings)
        let siteName = URL(string: urlString)?.host ?? urlString
        let view = TrackerShieldView(settings: settings, siteToggle: toggle, siteName: siteName)
        let controller = NSHostingController(rootView: view)
        let newPopover = NSPopover()
        newPopover.behavior = .transient
        newPopover.contentViewController = controller
        newPopover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        popover = newPopover
    }

    /// True for the pages the shield means something on.
    static func isShieldable(_ urlString: String?) -> Bool {
        guard let urlString, let scheme = URL(string: urlString)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}
