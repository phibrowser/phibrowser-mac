// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

@MainActor
final class AthenaPagePool: NSObject {
    static let shared = AthenaPagePool()
    private var quitting = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(quitRequested),
                           name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)
        center.addObserver(self, selector: #selector(quitCancelled),
                           name: .init("PhiDidCancelTerminateApplicationNotification"), object: nil)
    }

    @objc private func quitRequested(_ note: Notification) { quitting = true }
    @objc private func quitCancelled(_ note: Notification) { quitting = false }

    private enum Page {
        case pending(AthenaPageCommand.Document)
        case attached(AnyObject)
    }
    private enum Reply: String {
        case attached, failed, closed
    }

    private struct Request {
        let page: String
        let resource: Bool
        let deadline: TimeInterval
        let reply: (Data?) -> Void
    }
    private let output = DispatchQueue(label: "Phi.AthenaDocumentWriter")
    private var queuedBytes = 0
    private var requests = [String: Request]()
    private var channel: AnyObject?
    private var pages = [String: Page]()
    #if !PHI_DOCUMENT_HOST
    private var stableWindow: Int64?
    #endif
    private var deadline: TimeInterval = 0

    func start(parent: pid_t) {
        deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick(parent: parent) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let status = AthenaPageCommand.readCommands { command in
                DispatchQueue.main.sync { self.receive(command) }
            }
            DispatchQueue.main.async { self.finish(status) }
        }
    }

    private func tick(parent: pid_t) {
        guard getppid() == parent else { finish(0) }
        // Chromium closes its windows before AppKit's termination delegate
        // runs. Let Chromium finish guest teardown without racing exit(37).
        guard !quitting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for (key, request) in requests where now >= request.deadline {
            requests.removeValue(forKey: key)?.reply(nil)
        }
        if channel == nil && now > deadline { finish(55) }
        // The document helper starts after AppKit finishes launching. Only
        // the legacy browser entry point waits for a stable browser window.
        #if !PHI_DOCUMENT_HOST
        let windows = BrowserWindowControllersManager.shared.getAllWindows()
        guard windows.count <= 1 else { finish(39) }
        guard let controller = windows.first, controller.windowId != 0 else {
            if channel != nil { finish(37) }
            stableWindow = nil
            return
        }
        if let window = controller.window, window.isVisible { window.orderOut(nil) }
        let id = Int64(controller.windowId)
        if channel == nil {
            guard ChromiumLauncher.sharedInstance().bridge != nil,
                  controller.browserState.focusingTab != nil, stableWindow == id else {
                stableWindow = id
                return
            }
        }
        #endif
        if channel == nil {
            guard let pool = PhiConnectAthenaPool() else { finish(56) }
            channel = pool as AnyObject
            for (key, page) in pages {
                if case .pending(let doc) = page { attach(key, doc) }
            }
        } else {
            #if !PHI_DOCUMENT_HOST
            guard stableWindow == id else { finish(37) }
            #endif
            for (key, page) in pages {
                if case .attached(let child) = page, !PhiPairedViewConnected(child) {
                    end(key, .failed)
                }
            }
        }
    }

    private func receive(_ command: AthenaPageCommand) {
        switch command {
        case let .refuseDevelopment(id):
            guard pages[id] == nil else { finish(54) }
            reply(id, .failed)
        case let .open(id, document):
            guard pages[id] == nil else { finish(54) }
            if document.developmentBootstrap != nil && pages.count >= 32 { return reply(id, .failed) }
            guard pages.count < 32 else { finish(54) }
            pages[id] = .pending(document)
            if channel != nil { attach(id, document) }
        case let .resize(id, size):
            // A resize or close can already be in flight when a child disconnects.
            switch pages[id] {
            case .pending(var document):
                document.size = size
                pages[id] = .pending(document)
            case .attached(let child):
                if !PhiResizeGuest(child, size.width, size.height) { end(id, .failed) }
            case nil: break
            }
        case .close(let id):
            end(id, .closed)
        case let .reply(id, key, data):
            guard let request = requests[key], request.page == id else { return }
            requests.removeValue(forKey: key)
            let limit = request.resource ? AthenaPageCommand.resourceLimit : AthenaPageCommand.messageLimit
            request.reply((data?.count ?? 0) <= limit ? data : nil)
        case let .event(id, json):
            guard case .attached(let child) = pages[id] else { return }
            if !PhiPushAthenaEvent(child, json) { end(id, .failed) }
        }
    }

    private func attach(_ id: String, _ doc: AthenaPageCommand.Document) {
        guard let channel else { return end(id, .failed) }
        let send: PhiDocumentSend = { [weak self] method, data, reply in
            guard let self else { reply(nil); return }
            self.send(id, method: method, data: data, reply: reply)
        }
        let service = "com.phibrowser.athena.view." + id
        let child: Any?
        if let bootstrap = doc.developmentBootstrap {
            child = PhiOpenDevelopmentView(channel, doc.url, bootstrap, send, service, doc.size.width, doc.size.height)
        } else {
            child = PhiOpenAthenaView(channel, doc.url, doc.playerURL, send, service,
                                       doc.reader, doc.size.width, doc.size.height)
        }
        guard let child else {
            end(id, .failed)
            return
        }
        pages[id] = .attached(child as AnyObject)
        guard PhiPairedViewConnected(child) else { end(id, .failed); return }
        reply(id, .attached)
    }

    private func send(_ id: String, method: String, data: Data, reply: @escaping (Data?) -> Void) {
        guard pages[id] != nil, ["resource", "request", "ready", "open"].contains(method),
              data.count <= AthenaPageCommand.messageLimit, requests.count < 256 else {
            reply(nil)
            return
        }
        let requestID = UUID().uuidString.lowercased()
        let fields = ["op": "send", "id": id, "requestID": requestID,
                      "method": method, "data": data.base64EncodedString()]
        guard let frame = try? JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes),
              queuedBytes + frame.count < AthenaPageCommand.frameLimit else {
            reply(nil)
            return
        }
        // The host can extend a picker request for up to ten minutes.
        let timeout: TimeInterval = method == "request" ? 610 : 60
        requests[requestID] = Request(page: id, resource: method == "resource",
                                     deadline: ProcessInfo.processInfo.systemUptime + timeout, reply: reply)
        write(frame)
    }

    private func cancelRequests(_ id: String) {
        for (key, request) in requests where request.page == id {
            requests.removeValue(forKey: key)?.reply(nil)
        }
    }

    private func end(_ id: String, _ state: Reply) {
        guard let page = pages.removeValue(forKey: id) else { return }
        cancelRequests(id)
        // A terminal reply permits Athena to unmap the remote view immediately.
        if case .attached(let child) = page, !PhiDetachGuest(child) { finish(57) }
        reply(id, state)
    }

    private func reply(_ id: String, _ state: Reply) {
        write(Data("{\"id\":\"\(id)\",\"state\":\"\(state.rawValue)\"}".utf8))
    }

    // Keep the UI thread available to drain input while stdout is full.
    // A single writer preserves order across lifecycle and document frames.
    private func write(_ frame: Data) {
        let line = frame + Data([10])
        queuedBytes += line.count
        guard queuedBytes <= AthenaPageCommand.frameLimit else { finish(58) }
        output.async {
            do { try FileHandle.standardOutput.write(contentsOf: line) }
            catch { DispatchQueue.main.async { self.finish(58) }; return }
            DispatchQueue.main.async { self.queuedBytes -= line.count }
        }
    }

    private func finish(_ status: Int32) -> Never {
        while let id = pages.keys.first, let page = pages.removeValue(forKey: id) {
            cancelRequests(id)
            if case .attached(let child) = page { _ = PhiDetachGuest(child) }
        }
        channel = nil
        exit(status)
    }
}
