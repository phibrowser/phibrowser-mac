// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// Production documents use the shared pool. Only the QA fixture can lend a synthetic tab.
@MainActor
enum AthenaPageGuest {
    #if ATHENA_LIVE_QA
    private static var rendezvous: String?
    private static var restore: (() -> Bool)?
    private static var session: AnyObject?
    #endif

    // Never run exit handlers on the pipe thread. C++ process statics
    // include the widget registry still used by the main-thread compositor.
    private static func finish(_ status: Int32) -> Never {
        #if ATHENA_LIVE_QA
        if ApplicationState.launchRole == .liveCheck {
            AgentCDPListener.shared.stopDisposableListener()
        }
        if let session { _ = PhiDetachGuest(session) }
        session = nil
        #endif
        if ApplicationState.launchRole == .temporarySpace { AgentCDPListener.shared.stopDisposableListener() }
        exit(status)
    }

    static func start() {
        guard let profile = FileSystemUtils.launchUserDataDirectory, profile.hasSuffix("/profile"),
              URL(fileURLWithPath: profile).deletingLastPathComponent().lastPathComponent.hasPrefix("AthenaPage-")
        else { exit(32) }
        let parent = getppid()
        switch ApplicationState.launchRole {
        case .document(multiPage: true):
            AthenaPagePool.shared.start(parent: parent)
        case .temporarySpace:
            startTemporarySpace(parent: parent)
        case .backgroundFixture:
            AgentCDPListener.shared.start()
            #if ATHENA_LIVE_QA
            let root = URL(fileURLWithPath: profile).deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("restore-check").path) {
                Task { await SpaceManager.shared.checkSidebarRestore(root) }
            }
            #endif
        #if ATHENA_LIVE_QA
        case .liveCheck:
            DispatchQueue.global(qos: .userInitiated).async {
                guard let address = readLine(), let url = URL(string: address),
                      url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
                      url.path == "/native-handoff", url.user == nil, url.password == nil
                else { DispatchQueue.main.async { finish(48) }; return }
                DispatchQueue.main.async { bind(address, parent: parent) }
                if let service = readLine() {
                    DispatchQueue.main.async { rendezvous = service }
                }
                while let line = readLine() {
                    DispatchQueue.main.async {
                        guard session != nil, line == "return",
                              restore?() == true else { finish(49) }
                        self.session = nil
                        restore = nil
                    }
                }
                DispatchQueue.main.async { finish(0) }
            }
        #endif
        default:
            finish(33)
        }
    }

    /// This browser has its own empty data directory and one control
    /// connection to the verified parent. The initial shell stays hidden.
    /// Handing back keeps the guest alive until its last user window closes.
    private static func startTemporarySpace(parent: pid_t) {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        var shell: Int?
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                if let shell {
                    if AgentDirectChannelRegistry.returnedTemporarySpace && !windows.contains(where: { $0.windowId != shell }) { finish(0) }
                    return
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else { finish(60) }
                guard let first = windows.first, first.windowId != 0,
                      first.browserState.focusingTab != nil,
                      ChromiumLauncher.sharedInstance().bridge != nil,
                      SpaceManager.shared.acceptsStoreAction() else { return }
                first.window?.orderOut(nil)
                shell = first.windowId
                AgentCDPListener.shared.start()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let command = readLine()
            DispatchQueue.main.async {
                guard AgentDirectChannelRegistry.returnedTemporarySpace else { finish(0) }
                // Athena keeps stdin open across handback while it owns the
                // driver. Losing that pipe revokes the remaining agent access.
                AgentCDPListener.shared.stop()
                #if ATHENA_LIVE_QA
                // A signed fixture can exercise closing the returned guest
                // without ever targeting an installed browser or its tabs.
                if command == "qa-close-returned-space" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        for controller in BrowserWindowControllersManager.shared.getAllWindows()
                            where controller.browserState.isIncognito && controller.window?.isVisible == true {
                            controller.window?.performClose(nil)
                        }
                    }
                }
                #endif
            }
        }
    }

    #if ATHENA_LIVE_QA
    private static func bind(_ address: String, parent: pid_t) {
        var requested = false
        var announced = false
        var stage: Int32 = 41
        var stableWindow: Int64?
        var attached: Tab?
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                // Once the signed fixture has advertised its socket, its
                // owner may run unrelated workspace checks before attaching
                // a driver. The parent pipe and watchdog still bound its life.
                let waitingForStartup = attached == nil && !announced
                if waitingForStartup && ProcessInfo.processInfo.systemUptime > deadline { finish(stage) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                guard let controller = windows.first, controller.windowId != 0 else {
                    if attached != nil { finish(37) }
                    return
                }
                if !requested {
                    guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
                    stage = 42
                    let id = Int64(controller.windowId)
                    guard controller.browserState.focusingTab != nil, stableWindow == id else {
                        stableWindow = id
                        return
                    }
                    stage = 43
                    requested = bridge.createNewTabStrictly(withUrl: address, windowId: id,
                                                            focusAfterCreate: true)
                    if requested { stage = 44 }
                    return
                }
                guard let tab = controller.browserState.focusingTab, tab.url == address else {
                    if attached != nil { finish(38) }
                    return
                }
                if let attached {
                    if attached !== tab || windows.count != 1 { finish(39) }
                    return
                }
                stage = 45
                guard let view = tab.webContentView, let window = view.window else { return }
                let shared = CommandLine.arguments.contains("--enable-features=PhiContentSurface")
                guard !tab.isLoading, tab.title == "Session handoff" else { return }
                guard (controller.browserState.contentSurfaceView != nil) == shared,
                      !shared || PhiSupportsPairedSurface() else { finish(51) }
                if !announced {
                    announced = true
                    AgentCDPListener.shared.start()
                    FileHandle.standardOutput.write(Data("ready\n".utf8))
                }
                guard let rendezvous else { return }
                guard let container = view.superview as? WebContentHostView,
                      let lease = container.beginRemotePresentation(of: view),
                      let handle = PhiAttachPairedView(view, rendezvous, 580, 520) else { finish(50) }
                restore = {
                    guard controller.browserState.focusingTab === tab, tab.webContentView === view,
                          container.window === window else { return false }
                    let success = lease.finish(restore: true) { PhiDetachGuest(handle) }
                    window.orderBack(nil)
                    return success && view.window === window
                }
                view.isHidden = true
                session = handle as AnyObject
                attached = tab
                window.orderOut(nil)
            }
        }
    }
    #endif
}
