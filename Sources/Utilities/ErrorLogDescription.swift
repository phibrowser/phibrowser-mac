// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// An error's type, domain and code for a log line, never its message or
/// content. The general case of the legacy sync engine's `PhiSyncLog.describe`,
/// kept for the store writes that logged through it (docs/phi-data-core.md,
/// "The removal of the legacy layers").
enum ErrorLogDescription {
    static func describe(_ error: Error) -> String {
        let bridged = error as NSError
        return "\(type(of: error))(domain=\(bridged.domain) code=\(bridged.code))"
    }
}
