// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// URL policy for the native History renderer.
///
/// `phi://history` is normalized to `chrome://history` by `URLProcessor`, and
/// the native page renders it instead of Chromium's WebUI.
enum HistoryRoute {
    private static let archivedPath = "/archived"
    static let archivedURL = "chrome://history" + archivedPath

    static let tabTitle = NSLocalizedString(
        "history.tab.title",
        value: "History",
        comment: "History - Title shown for the native history tab"
    )

    static func tab(for rawURLString: String?) -> NativeHistoryTab? {
        guard let rawURLString = rawURLString?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURLString.isEmpty,
              let components = URLComponents(string: rawURLString),
              components.scheme?.lowercased() == "chrome",
              components.host?.lowercased() == "history",
              components.user == nil,
              components.password == nil,
              components.port == nil else {
            return nil
        }
        return components.path == archivedPath ? .archives : .visits
    }
}
