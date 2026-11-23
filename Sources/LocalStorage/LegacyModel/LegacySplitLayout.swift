// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

// Moved unchanged from the legacy engine's BookmarkKind.swift (docs/phi-data-core.md,
// "The removal of the legacy layers"): the legacy store's split-layout comparison uses them.

/// The wire form of a split's local `TabDataModel.layout`, shared by bookmarks and pins: "" for the
/// default side-by-side orientation (nil or "vertical"), otherwise the stored value verbatim, so an
/// orientation a newer build adds round-trips unchanged.
func wireSplitLayout(_ layout: String?) -> String {
    guard let layout, !layout.isEmpty, layout != "vertical" else { return "" }
    return layout
}

/// The local `TabDataModel.layout` for a wire `split_layout`: nil for the default.
func localSplitLayout(_ wire: String) -> String? {
    wire.isEmpty ? nil : wire
}
