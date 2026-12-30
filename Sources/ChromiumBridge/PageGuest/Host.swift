// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

import Foundation

@MainActor
@_cdecl("PhiStartDocumentPool")
func startDocumentPool(_ parent: pid_t) {
    AthenaPagePool.shared.start(parent: parent)
}
