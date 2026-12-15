// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

import Foundation

@main
enum GuestRole {
    static func main() {
        let role = CommandLine.arguments.dropFirst().first
        let document = role == "--athena-page-guest"
        let temporary = role == "--athena-temporary-space"
        let fixture = role == "--athena-live-check"
        precondition(ApplicationState.isAthenaDocumentGuest == document)
        precondition(ApplicationState.isTemporarySpace == temporary)
        precondition(ApplicationState.isAthenaPage == (document || temporary || fixture))
    }
}
