// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Internal pages Phi renders natively in place of their Chromium WebUI.
enum NativeTabPage: Equatable {
    case bookmarkManager
    case history(NativeHistoryTab)

    init?(url: String?) {
        if BookmarkManagerRoute.matches(url) {
            self = .bookmarkManager
        } else if let tab = HistoryRoute.tab(for: url) {
            self = .history(tab)
        } else {
            return nil
        }
    }

    var tabTitle: String {
        switch self {
        case .bookmarkManager: return BookmarkManagerRoute.tabTitle
        case .history: return HistoryRoute.tabTitle
        }
    }
}
