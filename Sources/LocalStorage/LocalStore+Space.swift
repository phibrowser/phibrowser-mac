// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData

extension LocalStore {
    /// Stable id of the implicit "Default" space created on first launch so
    /// existing pinned tabs and bookmarks (where `TabDataModel.spaceId` is
    /// nil) can be attributed to a real Space row at migration time.
    static let defaultSpaceId = "default-space"

    static let defaultSpaceName = "Default"
    static let defaultSpaceColorHex = "#3A6FF8"
    // Keep the existing view-grid-add artwork while using the semantic asset
    // name written by the current icon chooser.
    static let defaultSpaceIconName = "phi:phi-icon-view-grid-add"
}
