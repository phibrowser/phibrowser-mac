// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

import Foundation

@main
enum PoolMain {
    @MainActor static func main() {
        let pool = AthenaPagePool.shared
        if CommandLine.arguments.contains("--quit-before-start") {
            NotificationCenter.default.post(name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)
        }
        pool.start(parent: getppid())
        RunLoop.main.run()
    }
}
