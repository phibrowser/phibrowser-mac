// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// A split bookmark's pane after `url` and `secondaryUrl`. In a file of its
/// own, which names neither SwiftData nor the data core, so that every
/// hostless package and harness that compiles the legacy models or the
/// bookmark values links the same file for it.
struct SplitBookmarkExtraPane: Codable, Equatable, Hashable, Sendable {
    var url: String
    var title: String?
}
