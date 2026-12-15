// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

extension Notification.Name {
    static let agentCDPPeerDidDisconnect = Notification.Name("agentCDPPeerDidDisconnect")
}

/// Direct Swift-side transport for `agentSpace.*` calls.
///
/// The management and lifecycle surface (Spaces, profiles, URL rules,
/// bookmarks, pinned tabs, ownership, ping, …) is owned entirely by the Mac
/// client — Chromium holds none of that state. Historically the skill still
/// reached it by tunnelling every message through Chromium's DevTools server
/// (the `PhiAgentSpace.sendMessage` CDP command), a needless hop out to
/// Chromium and back. Now that the app owns the CDP socket, an agent that
/// upgrades to `GET /phi-agent` is served here instead: frames are routed
/// straight into `ExtensionMessageRouter` (as sender "cdp", same as the
/// tunnel), and `agentSpace.*` broadcasts are pushed back over the same
/// socket. Page automation (stock CDP) still goes to Chromium untouched; the
/// framework keeps the legacy tunnel command only for older tooling that
/// still routes `agentSpace.*` through the DevTools server.
///
/// Wire protocol (JSON text frames):
///   request  → {"id": N, "type": "agentSpace.…", "payloadJson": "…"}
///   response ← {"id": N, "responseJson": "…"}  or  {"id": N, "error": "…"}
///   event    ← {"event": "agentSpace.…", "payloadJson": "…"}

/// One app-issued logical driver session. `capability` is a bearer secret
/// returned on the first `/phi-agent` upgrade and presented by sandboxed or
/// detached helpers on later connections. It keeps process churn from
/// collapsing authorization back to a caller-supplied pid or display name.
struct AgentDriverSession {
    let principalId: String
    let capability: String
    let identity: AgentIdentity
    /// The owning process's session anchor at issuance (see
    /// `AgentPeerIdentity.processSessionAnchor`), nil when the identity had
    /// no resolvable process. Re-resolving it answers "is the owner still
    /// that same process launch?" for adoption and pruning.
    let processAnchor: String?
    /// Issuance time — the prune sweep's grace reference, so a session can't
    /// be dropped between being minted on the auth queue and its connection
    /// or task becoming visible.
    let createdAt: Date
}

/// App-session registry for logical driver principals. A live agent process
/// gets one principal across its short-lived helper connections; a detached
/// helper must prove delegation by presenting the issued capability.
final class AgentDriverSessionRegistry {
    static let shared = AgentDriverSessionRegistry()

    private let lock = NSLock()
    private var sessionsByCapability: [String: AgentDriverSession] = [:]
    private var capabilityByProcessAnchor: [String: String] = [:]
    private var sweepTimer: DispatchSourceTimer?

    private static let sweepInterval: TimeInterval = 60
    /// A session younger than this is never pruned, covering the gap between
    /// issuance on the auth queue and its connection/task becoming visible to
    /// the sweep's retention query.
    static let pruneGraceSeconds: TimeInterval = 120

    private init() {}

    func session(forCapability capability: String) -> AgentDriverSession? {
        lock.lock(); defer { lock.unlock() }
        return sessionsByCapability[capability]
    }

    func session(for identity: AgentIdentity) -> AgentDriverSession {
        lock.lock(); defer { lock.unlock() }
        ensureSweepScheduledLocked()
        let anchor = AgentPeerIdentity.processSessionAnchor(for: identity)
        if let anchor,
           let capability = capabilityByProcessAnchor[anchor],
           let existing = sessionsByCapability[capability] {
            return existing
        }

        let session = AgentDriverSession(
            principalId: UUID().uuidString,
            capability: Self.makeCapability(),
            identity: identity,
            processAnchor: anchor,
            createdAt: Date())
        sessionsByCapability[session.capability] = session
        if let anchor {
            capabilityByProcessAnchor[anchor] = session.capability
        }
        return session
    }

    /// Bounds capability lifetime and registry growth: drops every session
    /// whose owning process launch is gone — invalidating its capability —
    /// EXCEPT principals named in `retaining` (live task owners and live
    /// connections), so a mirror daemon can finish its deferred completion
    /// after its agent exits and a dead owner's task stays adoptable until
    /// the task itself ends. `now` is injectable for tests.
    func prune(retaining retainedPrincipals: Set<String>, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        for (capability, session) in sessionsByCapability {
            guard now.timeIntervalSince(session.createdAt) > Self.pruneGraceSeconds,
                  !retainedPrincipals.contains(session.principalId),
                  !Self.ownerProcessAlive(session) else { continue }
            sessionsByCapability[capability] = nil
            if let anchor = session.processAnchor,
               capabilityByProcessAnchor[anchor] == capability {
                capabilityByProcessAnchor[anchor] = nil
            }
        }
    }

    /// Lazy periodic sweep, armed once the first session exists. Retention
    /// state lives on the main thread (task records) and behind the channel
    /// registry's own lock, so the gather hops to main before pruning.
    private func ensureSweepScheduledLocked() {
        guard sweepTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + Self.sweepInterval,
                       repeating: Self.sweepInterval)
        timer.setEventHandler {
            DispatchQueue.main.async {
                let retained = AgentSpaceManager.shared.liveDriverPrincipalIds
                    .union(AgentDirectChannelRegistry.shared.livePrincipalIds)
                AgentDriverSessionRegistry.shared.prune(retaining: retained)
            }
        }
        timer.resume()
        sweepTimer = timer
    }

    /// The restart-recovery rule: `callerPrincipalId` may adopt a task owned
    /// by `taskPrincipalId` only when the owning session's process is GONE
    /// (its anchor no longer resolves to the same launch) and the caller is
    /// the same consent identity that owned it. Never true while the owner
    /// still runs — a live task stays isolated to its own principal — and
    /// never true for the unresolvable "unknown" identity, which would make
    /// every unidentified peer interchangeable.
    func canAdopt(taskPrincipalId: String, callerPrincipalId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard taskPrincipalId != callerPrincipalId,
              let owner = sessionsByCapability.values
                .first(where: { $0.principalId == taskPrincipalId }),
              let caller = sessionsByCapability.values
                .first(where: { $0.principalId == callerPrincipalId }),
              owner.identity.key == caller.identity.key,
              !owner.identity.isUnresolved else {
            return false
        }
        return !Self.ownerProcessAlive(owner)
    }

    /// True while the session's owning process is still the launch the
    /// session was issued to. A nil anchor (identity with no resolvable
    /// process) can never be revalidated and counts as gone.
    private static func ownerProcessAlive(_ session: AgentDriverSession) -> Bool {
        guard let anchor = session.processAnchor else { return false }
        return AgentPeerIdentity.processSessionAnchor(for: session.identity) == anchor
    }

    private static func makeCapability() -> String {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Tracks live `/phi-agent` connections and routes app responses/broadcasts to
/// them. `ExtensionMessaging` consults this before falling back to the Chromium
/// bridge, so a response for a direct-channel request never leaves the app.
/// Thread-safe; methods are called from both connection queues and the main
/// thread.
final class AgentDirectChannelRegistry {
    static let shared = AgentDirectChannelRegistry()

    private struct Pending {
        let connectionId: String
        let clientId: Int
        let timeout: DispatchWorkItem
    }

    private let lock = NSLock()
    private var connections: [String: AgentDirectConnection] = [:]
    @MainActor private var discoveries: [String: Discovery] = [:]
    @MainActor private var selections: [String: [Selection]] = [:]
    @MainActor private var previews: [String: HostedTab] = [:]
    @MainActor private var sidebarTabs: [String: SidebarTab] = [:]
    @MainActor private var sidebarExchange = SidebarExchange()
    @MainActor private var pendingSidebarSpaces: [String: (id: String, store: UUID)] = [:]
    @MainActor private var claims: [String: TabClaim] = [:]
    private var pending: [String: Pending] = [:]

    private var menuObserver: NSObjectProtocol?
    private var filePanelObserver: NSObjectProtocol?

    private init() {
        filePanelObserver = NotificationCenter.default.addObserver(
            forName: .init("PhiPageFilePanelRequest"), object: nil, queue: nil
        ) { [weak self] notification in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { self?.requestSidebarPanel(notification) }
        }
        menuObserver = NotificationCenter.default.addObserver(
            forName: .init("PhiPageContextMenuRequest"), object: nil, queue: nil
        ) { [weak self] notification in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { self?.requestSidebarMenu(notification) }
        }
    }

    deinit {
        if let filePanelObserver { NotificationCenter.default.removeObserver(filePanelObserver) }
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
    }

    var hasConnections: Bool {
        lock.lock(); defer { lock.unlock() }
        return !connections.isEmpty
    }

    /// Principals with at least one live `/phi-agent` connection — retained
    /// by the driver-session registry's prune sweep.
    var livePrincipalIds: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(connections.values.map(\.driverPrincipalId))
    }

    func add(_ connection: AgentDirectConnection) {
        lock.lock()
        let companionArrived = connection.companion.map { !hasCompanionLocked(key: $0.key) } ?? false
        connections[connection.id] = connection
        lock.unlock()
        if companionArrived { Self.postCompanionsDidChange() }
    }

    func remove(_ connection: AgentDirectConnection) {
        lock.lock()
        let removed = connections.removeValue(forKey: connection.id) != nil
        for (requestId, p) in pending where p.connectionId == connection.id {
            p.timeout.cancel()
            pending[requestId] = nil
        }
        let companionLeft = removed
            && (connection.companion.map { !hasCompanionLocked(key: $0.key) } ?? false)
        lock.unlock()
        if companionLeft { Self.postCompanionsDidChange() }
        // A driver's paired browser connection can reset compositor overrides
        // as it detaches, including on hidden Chat tabs that do not emit the
        // user-Space operating callbacks. Reconcile app-owned page state after
        // the connection teardown has returned to the main queue.
        let closedID = connection.id
        DispatchQueue.main.async { [weak self] in
            if let self {
                self.discoveries[closedID] = nil
                self.sidebarExchange.disconnected(closedID)
                #if ATHENA_LIVE_QA
                self.sidebarTabs[closedID]?.report("socket-closed")
                #endif
                self.sidebarTabs.removeValue(forKey: closedID)?.finish(activate: false)
                self.abandonSidebarCreation(closedID)
                self.selections[closedID] = nil
                for page in Array(self.previews.values) where page.requester == closedID || page.driver == closedID {
                    _ = self.endPreview(page, activate: false)
                }
            }
            NotificationCenter.default.post(name: .agentCDPPeerDidDisconnect, object: nil)
        }
    }

    /// Closes every live channel. `sparingCompanions` leaves first-party
    /// companion apps' channels open (the agent master switch is not theirs).
    func closeAll(sparingCompanions: Bool = false) {
        lock.lock()
        let conns = connections.values.filter { !sparingCompanions || $0.companion == nil }
        lock.unlock()
        for c in conns { c.close() }
    }

    /// Whether at least one channel of the companion app keyed `key` is open.
    /// Thread-safe, and cheap enough for per-call feature checks
    /// (`SaveForLaterService.featureEnabled` reads it).
    func hasCompanionChannel(key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return hasCompanionLocked(key: key)
    }

    private func hasCompanionLocked(key: String) -> Bool {
        connections.values.contains { $0.companion?.key == key }
    }

    /// Whether the channel `connectionId` is still open.
    private func sidebarPeer(_ id: String) -> pid_t? {
        lock.lock(); defer { lock.unlock() }
        return connections[id]?.agentPid
    }

    func isLive(connectionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return connections[connectionId] != nil
    }

    /// Posted when a companion app's first channel opens or its last one
    /// closes; observers re-read whatever depends on it.
    private static func postCompanionsDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .agentCompanionsDidChange, object: nil)
        }
    }

    /// Registers a request awaiting an async app reply, arming a timeout that
    /// fails it if the handler never responds.
    func registerPending(requestId: String, connectionId: String, clientId: Int,
                         timeoutSeconds: TimeInterval = 60) {
        let timeout = DispatchWorkItem { [weak self] in
            _ = self?.deliverError(requestId: requestId, error: "timed out")
        }
        lock.lock()
        pending[requestId] = Pending(connectionId: connectionId, clientId: clientId,
                                     timeout: timeout)
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
    }

    /// Delivers an app response to the originating direct connection. Returns
    /// false when `requestId` isn't ours, so `ExtensionMessaging` falls through
    /// to the Chromium bridge.
    @discardableResult
    func deliverResponse(requestId: String, response: String) -> Bool {
        deliver(requestId: requestId) { conn, clientId in
            conn.sendResult(clientId: clientId, responseJson: response)
        }
    }

    @discardableResult
    func deliverError(requestId: String, error: String) -> Bool {
        deliver(requestId: requestId) { conn, clientId in
            conn.sendError(clientId: clientId, error: error)
        }
    }

    private func deliver(requestId: String,
                         write: (AgentDirectConnection, Int) -> Void) -> Bool {
        lock.lock()
        guard let p = pending.removeValue(forKey: requestId) else {
            lock.unlock(); return false
        }
        p.timeout.cancel()
        let conn = connections[p.connectionId]
        lock.unlock()
        guard let conn else { return true }  // ours, but the client vanished
        write(conn, p.clientId)
        return true
    }

    /// Pushes a task event only to connections authorized as its owning
    /// logical driver. Several round/helper connections may share a principal.
    func broadcast(type: String, payloadJson: String, principalId: String) {
        lock.lock()
        let conns = connections.values.filter { $0.driverPrincipalId == principalId }
        lock.unlock()
        for c in conns { c.sendEvent(type: type, payloadJson: payloadJson) }
    }

    /// Pushes an event to one channel only — for state that belongs to the
    /// channel itself rather than to its principal (page actions, which a
    /// channel registers and which end with it). Returns false when the
    /// channel has closed.
    @discardableResult
    func send(type: String, payloadJson: String, connectionId: String) -> Bool {
        lock.lock(); let conn = connections[connectionId]; lock.unlock()
        guard let conn else { return false }
        conn.sendEvent(type: type, payloadJson: payloadJson)
        return true
    }

    /// App-global, non-task event fan-out retained for existing extension-style
    /// broadcasts. Task/user-content events must use the principal overload.
    func broadcast(type: String, payloadJson: String) {
        lock.lock(); let conns = Array(connections.values); lock.unlock()
        for c in conns { c.sendEvent(type: type, payloadJson: payloadJson) }
    }
}

/// One `/phi-agent` WebSocket connection: a minimal server-side RFC 6455
/// endpoint (the mirror of the skill's client codec) that decodes agent
/// requests and encodes responses/events. Owns its fd for its whole lifetime.
final class AgentDirectConnection {
    let id = UUID().uuidString
    let driverPrincipalId: String
    /// The first-party companion app this channel belongs to, from its
    /// session's identity; nil for agents. A companion may send only its
    /// entry's allowlisted types here (see `dispatchMessage`).
    let companion: AgentCompanion?
    @MainActor fileprivate var usedPreview = false
    let handoffRole: HandoffRole
    let athenaDriver: AgentPeerIdentity.AthenaDriver?

    // This channel alone owns the protocol. A delegated session, a
    // companion helper and a consented third-party agent cannot use it.
    enum HandoffRole {
        case none, athena, nikai

        init(peer: AgentIdentity) {
            if peer.firstParty {
                self = .nikai
            } else if peer.companion == .folio, let identifier = peer.signingId,
                      ["com.phibrowser.athena", "com.phibrowser.canary.athena"].contains(identifier) {
                self = .athena
            } else {
                self = .none
            }
        }
    }

    private let fd: Int32
    /// The authenticated identity of the connecting code agent, forwarded to
    /// `agentSpace.create` so the Space it opens is badged with who drives it.
    private let agentName: String
    /// Bearer capability for this logical driver session. Echoed on the 101
    /// response so the skill can delegate it to its sandboxed/detached helpers.
    private let agentCapability: String
    /// Pid of the resolved agent process, echoed back on the 101 upgrade
    /// (X-Phi-Agent-Pid) — the authoritative ancestry answer for a skill
    /// round that cannot walk its own (Codex's seatbelt denies the sysctls
    /// `ps` needs). The skill records it for its detached daemon and
    /// watchers to claim on later connections.
    fileprivate let agentPid: pid_t?
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var handshakeDone = false
    private var closed = false
    private var fragOpcode: UInt8 = 0
    private var fragData = Data()

    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let maxFrameBytes = 8 * 1024 * 1024

    /// How long one write may wait for a client that has stopped reading.
    /// Generous, because the alternative is dropping a reply the caller is
    /// still waiting on, and bounded, because a wedged client must not pin
    /// this connection's queue forever.
    private static let writeStallTimeoutMs = 15_000

    init(fd: Int32, agentName: String = "", agentPid: pid_t? = nil,
         driverPrincipalId: String, agentCapability: String,
         companion: AgentCompanion? = nil, handoffRole: HandoffRole = .none,
         athenaDriver: AgentPeerIdentity.AthenaDriver? = nil) {
        self.fd = fd
        self.agentName = agentName
        self.agentPid = agentPid
        self.driverPrincipalId = driverPrincipalId
        self.agentCapability = agentCapability
        self.companion = companion
        self.handoffRole = handoffRole
        self.athenaDriver = athenaDriver
        self.queue = DispatchQueue(label: "com.phibrowser.cdp.direct.\(fd)")
    }

    func start() {
        AgentDirectChannelRegistry.shared.add(self)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.onReadable() }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            Darwin.close(self.fd)
        }
        readSource = source
        source.resume()
    }

    func close() {
        queue.async { [weak self] in self?.teardown() }
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        readSource?.cancel()
        readSource = nil
        AgentDirectChannelRegistry.shared.remove(self)
        // After the registry drops the channel, so a registration racing
        // this close is either cleared here or refused as no longer live.
        PageActionRegistry.shared.removeAll(channelId: id)
    }

    // MARK: - Reading

    private func onReadable() {
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                continue
            }
            if n == 0 { teardown(); return }        // peer closed
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            if errno == EINTR { continue }
            teardown(); return
        }
        if !handshakeDone {
            guard processHandshake() else { return }
        }
        drainFrames()
    }

    /// Completes the WebSocket upgrade once the request headers have arrived.
    private func processHandshake() -> Bool {
        guard let headerEnd = range(of: "\r\n\r\n") else { return false }
        let header = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        buffer.removeSubrange(..<headerEnd.upperBound)

        guard let key = Self.headerValue("Sec-WebSocket-Key", in: header) else {
            writeRaw("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            teardown()
            return false
        }
        let accept = Self.acceptKey(for: key)
        let claim = agentPid.map { "X-Phi-Agent-Pid: \($0)\r\n" } ?? ""
        let capability = "X-Phi-Agent-Capability: \(agentCapability)\r\n"
        writeRaw(
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
            claim +
            capability +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n")
        handshakeDone = true
        return true
    }

    private func drainFrames() {
        while true {
            guard buffer.count >= 2 else { return }
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0f
            let masked = (b1 & 0x80) != 0
            var len = Int(b1 & 0x7f)
            var offset = 2
            if len == 126 {
                guard buffer.count >= 4 else { return }
                len = Int(buffer[buffer.startIndex + 2]) << 8
                    | Int(buffer[buffer.startIndex + 3])
                offset = 4
            } else if len == 127 {
                guard buffer.count >= 10 else { return }
                var v = 0
                for i in 0..<8 { v = (v << 8) | Int(buffer[buffer.startIndex + 2 + i]) }
                len = v
                offset = 10
            }
            if len > Self.maxFrameBytes { teardown(); return }
            // Client frames MUST be masked (RFC 6455 §5.1).
            guard masked else { teardown(); return }
            guard buffer.count >= offset + 4 + len else { return }
            let maskStart = buffer.startIndex + offset
            let mask = Array(buffer[maskStart..<maskStart + 4])
            let payloadStart = maskStart + 4
            var payload = [UInt8](repeating: 0, count: len)
            for i in 0..<len {
                payload[i] = buffer[payloadStart + i] ^ mask[i & 3]
            }
            buffer.removeSubrange(buffer.startIndex..<(payloadStart + len))
            handleFrame(fin: fin, opcode: opcode, payload: payload)
        }
    }

    private func handleFrame(fin: Bool, opcode: UInt8, payload: [UInt8]) {
        switch opcode {
        case 0x8:                                   // close
            writeFrame(opcode: 0x8, payload: payload)
            teardown()
        case 0x9:                                   // ping -> pong
            writeFrame(opcode: 0xa, payload: payload)
        case 0xa:                                   // pong
            break
        case 0x0:                                   // continuation
            fragData.append(contentsOf: payload)
            if fin { dispatchMessage(opcode: fragOpcode, data: fragData); fragData = Data() }
        default:                                    // text (0x1) / binary (0x2)
            if fin {
                dispatchMessage(opcode: opcode, data: Data(payload))
            } else {
                fragOpcode = opcode
                fragData = Data(payload)
            }
        }
    }

    private func dispatchMessage(opcode: UInt8, data: Data) {
        guard opcode == 0x1 else { return }         // JSON is text only
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientId = obj["id"] as? Int,
              let type = obj["type"] as? String else { return }
        // Intercept before extension routing. Only this direct socket can
        // originate a request or acknowledge its own drain challenge.
        if type.hasPrefix("agentSpace.athena.") {
            let limit = type.hasPrefix("agentSpace.athena.browser.") ? 16_384 : 2048
            guard let payload = obj["payloadJson"] as? String, payload.utf8.count <= limit else {
                sendError(clientId: clientId, error: Self.typeNotAllowedError)
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                AgentDirectChannelRegistry.shared.handoff(self, clientId: clientId, type: type, payload: payload)
            }
            return
        }
        // A companion app is held to its allowlist. Anything else is refused
        // here, at once, rather than reaching a handler or being left for the
        // transport's timeout to fail a minute later.
        if let companion, !companion.allows(messageType: type) {
            AppLogWarn("[AgentCDP] refused \(type) from \(companion.displayName): "
                       + "not on its companion allowlist")
            sendError(clientId: clientId, error: Self.typeNotAllowedError)
            return
        }
        let payloadJson = obj["payloadJson"] as? String ?? "{}"
        DispatchQueue.main.async { [weak self] in
            self?.route(clientId: clientId, type: type, payloadJson: payloadJson)
        }
    }

    /// The error a companion gets for a type outside its allowlist.
    static let typeNotAllowedError = "type_not_allowed"

    /// Main-thread: run the request through the same router the CDP tunnel uses,
    /// then reply synchronously or await the async app response.
    private func route(clientId: Int, type: String, payloadJson: String) {
        let requestId = "agentdirect:\(id):\(clientId)"
        // Credential requests can legitimately sit behind the 60s approval
        // prompt AND a 60s in-flow unlock prompt; don't let the transport kill
        // them under the user's nose. Everything else keeps the tight timeout.
        let timeout: TimeInterval = type.hasPrefix("credentials.") ? 180 : 60
        AgentDirectChannelRegistry.shared.registerPending(
            requestId: requestId, connectionId: id, clientId: clientId,
            timeoutSeconds: timeout)
        let sync = ExtensionMessageRouter.shared.handle(
            type: type, payload: payloadJson, requestId: requestId, senderId: "cdp",
            agentName: agentName, driverPrincipalId: driverPrincipalId,
            directChannelId: id, isCompanion: companion != nil)
        if let sync {
            AgentDirectChannelRegistry.shared.deliverResponse(
                requestId: requestId, response: sync)
        }
        // Otherwise the handler replies later via ExtensionMessaging, which
        // routes back through the registry (or the timeout fires).
    }

    // MARK: - Writing (any thread; serialized on `queue`)

    func sendResult(clientId: Int, responseJson: String) {
        let obj: [String: Any] = ["id": clientId, "responseJson": responseJson]
        sendJSON(obj)
    }

    func sendError(clientId: Int, error: String) {
        let obj: [String: Any] = ["id": clientId, "error": error]
        sendJSON(obj)
    }

    func sendEvent(type: String, payloadJson: String) {
        let obj: [String: Any] = ["event": type, "payloadJson": payloadJson]
        sendJSON(obj)
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        queue.async { [weak self] in
            self?.writeFrame(opcode: 0x1, payload: [UInt8](data))
        }
    }

    /// Server frames are never masked (RFC 6455 §5.1).
    private func writeFrame(opcode: UInt8, payload: [UInt8]) {
        guard !closed else { return }
        var frame = [UInt8]()
        frame.append(0x80 | opcode)
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len < 65536 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xff))
            frame.append(UInt8(len & 0xff))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len >> shift) & 0xff))
            }
        }
        frame.append(contentsOf: payload)
        writeAll(frame)
    }

    private func writeRaw(_ text: String) {
        writeAll([UInt8](text.utf8))
    }

    private func writeAll(_ bytes: [UInt8]) {
        var offset = 0
        var completed = true
        bytes.withUnsafeBytes { raw in
            while offset < bytes.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK),
                   waitWritable() {
                    continue
                }
                completed = false
                break
            }
        }
        guard !completed else { return }
        // A frame's length prefix promises bytes that will now never arrive,
        // so the client would misread this frame and every one after it. A
        // closed connection is recoverable; a desynchronised one is not.
        teardown()
    }

    /// Waits for the socket to accept more bytes.
    ///
    /// The fd is non-blocking, so any response larger than the send buffer
    /// hits EAGAIN partway through a frame — a big page snapshot or an
    /// extracted article will do it. This runs on the connection's own serial
    /// queue, so the wait delays only this connection's later writes and never
    /// the app. False means the peer stopped reading for longer than a stalled
    /// client is worth, or the socket failed.
    private func waitWritable() -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, Int32(Self.writeStallTimeoutMs))
        if ready > 0 {
            return (descriptor.revents & Int16(POLLOUT)) != 0
        }
        // A signal is not the peer's fault; anything else is give-up.
        return ready < 0 && errno == EINTR
    }

    // MARK: - Buffer helpers

    private func range(of marker: String) -> Range<Data.Index>? {
        buffer.range(of: Data(marker.utf8))
    }

    private static func headerValue(_ name: String, in header: String) -> String? {
        for line in header.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame
            else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func acceptKey(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + wsGUID).utf8))
        return Data(digest).base64EncodedString()
    }
}

extension Notification.Name {
    /// Posted on the main thread when a first-party companion app's first
    /// `/phi-agent` channel opens or its last one closes. Whatever a companion
    /// takes over while it is connected (Folio's, see
    /// `SaveForLaterService.featureEnabled`) re-reads its state on it.
    static let agentCompanionsDidChange = Notification.Name("agentCompanionsDidChange")
}

// Experimental. Only one authenticated driver may hold the target. A
// challenge correlates a reply on that exact connection, never authorizes it.
extension AgentDirectChannelRegistry {
    private struct TabClaim {
        let target: String
        let profile: String
        let attachment: UUID
        let tabID: Int
        let clientID: Int
        let requester: String
        let driver: String
        let challenge = UUID().uuidString
        let deadline = ContinuousClock.now + .seconds(7)
        var acknowledged = false

        var event: String {
            Self.encode(["targetId": target, "challenge": challenge])
        }

        static func encode(_ fields: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func soleHandoffDriver() -> AgentDirectConnection? {
        lock.lock()
        defer { lock.unlock() }
        let agents = connections.values.filter { $0.companion == nil }
        guard agents.count == 1, let driver = agents.first,
              driver.handoffRole == .nikai || driver.athenaDriver?.isLive == true else { return nil }
        return driver
    }

    // Each authenticated Athena socket may host a single existing target.
    // Keep UI references weak. A tab close must never be undone by a return.
    @MainActor
    private final class HostedTab {
        let request: PreviewRequest
        let requester: String
        let driver: String
        let session: AnyObject
        let lease: WebContentHostView.RemotePresentation
        weak var tab: Tab?
        weak var container: WebContentHostView?
        weak var view: NSView?
        weak var window: NSWindow?

        init?(request: PreviewRequest, requester: String, driver: String, tab: Tab) {
            guard let size = request.size, let service = request.serviceName,
                  service == request.expectedService, let view = tab.webContentView,
                  let container = view.superview as? WebContentHostView, !container.isFrameSyncPaused,
                  let window = view.window, view.translatesAutoresizingMaskIntoConstraints,
                  !view.isHidden, let lease = container.beginRemotePresentation(of: view)
            else { return nil }
            guard let session = PhiAttachPairedView(view, service, size.0, size.1) else {
                lease.finish(restore: true)
                return nil
            }
            self.lease = lease
            self.request = request
            self.requester = requester
            self.driver = driver
            self.session = session as AnyObject
            self.tab = tab
            self.container = container
            self.view = view
            self.window = window
            if let current = window.firstResponder as? NSView, current.isDescendant(of: view) {
                window.makeFirstResponder(nil)
            }
            view.isHidden = true
        }

        func matches(_ tab: Tab?) -> Bool {
            guard let tab, let view, let container, let window else { return false }
            return self.tab === tab && tab.webContentView === view &&
                view.superview === container && view.window === window && lease.matches(view) && PhiPairedViewConnected(session)
        }

        func restore(sameTab: Bool, activate: Bool) -> Bool {
            let valid = sameTab && tab?.webContentView === view
            let success = lease.finish(restore: valid) { PhiDetachGuest(session) }
            guard let view, let window else { return false }
            if activate && success {
                guard ApplicationState.promoteAthenaBrowser() else { return false }
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                window.makeFirstResponder(view)
            }
            return success && view.window === window
        }

    }

    // Per-socket, short-lived native menu choices. The nonce only indexes
    // this connection's record. It cannot be used to access another socket.
    private struct Selection {
        let selectionID = UUID().uuidString.lowercased()
        let target: String
        let profile: String
        let host: String
        let driver: String
        weak var tab: Tab?
        let expires = ContinuousClock.now + .seconds(30)

        var row: [String: String] {
            ["selectionId": selectionID, "targetId": target, "profileId": profile, "host": host]
        }
    }

    private struct Discovery {
        let challenge = UUID().uuidString
        let driver: String
        let clientID: Int
        weak var requester: AgentDirectConnection?
    }

    @MainActor
    private func discover(_ client: AgentDirectConnection, id: Int, fields: [String: Any]) {
        guard !client.usedPreview, discoveries[client.id] == nil else {
            client.sendError(clientId: id, error: "handoff_unavailable")
            return
        }
        selections[client.id] = nil
        guard let driver = soleHandoffDriver(),
              driver.athenaDriver?.matches(requester: client.agentPid, fields: fields)
                ?? (fields["runnerPid"] == nil && fields["driverPid"] == nil) else {
            client.sendResult(clientId: id, responseJson: "{\"tabs\":[]}")
            return
        }
        let query = Discovery(driver: driver.id, clientID: id, requester: client)
        discoveries[client.id] = query
        driver.sendEvent(type: "agentSpace.athena.identify",
                         payloadJson: TabClaim.encode(["challenge": query.challenge]))
        let requester = client.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.discoveries[requester]?.challenge == query.challenge else { return }
            self.discoveries[requester] = nil
            query.requester?.sendError(clientId: id, error: "handoff_unavailable")
        }
    }

    @MainActor
    private func identified(_ driver: AgentDirectConnection, id: Int, fields: [String: Any]) {
        guard let challenge = fields["challenge"] as? String,
              let targets = fields["targetIds"] as? [String], targets.count <= 32,
              let query = discoveries.values.first(where: { $0.challenge == challenge && $0.driver == driver.id }),
              let client = query.requester, isLive(connectionId: client.id),
              soleHandoffDriver()?.id == driver.id else {
            driver.sendError(clientId: id, error: "handoff_unavailable")
            return
        }
        discoveries[client.id] = nil
        let drives = AgentUserSpaceDriveRegistry.shared
        var choices = [Selection]()
        for window in BrowserWindowControllersManager.shared.getAllWindows() {
            let state = window.browserState
            guard let tab = state.focusingTab, drives.isDriven(tabId: tab.guid), !drives.isReclaimed(tabId: tab.guid),
                  let target = tab.webContentWrapper?.devToolsTargetId, targets.contains(target),
                  previews[target] == nil, claims[target] == nil,
                  !sidebarTabs.values.contains(where: { $0.target == target }),
                  liveTab(target: target, profile: state.profileId) === tab,
                  let host = displayHost(tab), let view = tab.webContentView,
                  let container = view.superview as? WebContentHostView,
                  !container.isFrameSyncPaused, !view.isHidden, view.window != nil,
                  view.translatesAutoresizingMaskIntoConstraints else { continue }
            choices.append(Selection(target: target, profile: state.profileId, host: host, driver: driver.id, tab: tab))
        }
        selections[client.id] = choices
        client.sendResult(clientId: query.clientID, responseJson: TabClaim.encode(["tabs": choices.map(\.row)]))
        driver.sendResult(clientId: id, responseJson: "{}")
    }

    @MainActor
    private func displayHost(_ tab: Tab) -> String? {
        guard let address = tab.url, let host = URL(string: address)?.host?.lowercased(),
              !host.isEmpty, host.utf8.count <= 255 else { return nil }
        return host
    }

    private struct PreviewRequest: Decodable {
        let selectionId: String?
        let attachmentId: UUID
        let targetId: String
        let profileId: String
        let runnerPid: Int32?
        let driverPid: Int32?
        let serviceName: String?
        let width: Int32?
        let height: Int32?

        var expectedService: String { "com.phibrowser.athena.view." + attachmentId.uuidString.lowercased() }

        var size: (Int32, Int32)? {
            guard let width, let height, (1...4096).contains(width), (1...4096).contains(height) else { return nil }
            return (width, height)
        }

        var identity: [String: Any] {
            ["attachmentId": attachmentId.uuidString.lowercased(), "targetId": targetId, "profileId": profileId]
        }

        func matches(_ other: Self) -> Bool {
            attachmentId == other.attachmentId && targetId.utf8.elementsEqual(other.targetId.utf8)
                && profileId.utf8.elementsEqual(other.profileId.utf8)
        }

        func result(_ phase: String) -> String {
            var payload = identity
            payload["phase"] = phase
            if let size, phase != "returned" {
                payload["width"] = size.0
                payload["height"] = size.1
            }
            return TabClaim.encode(payload)
        }
    }

    @MainActor
    private func liveTab(target: String, profile: String) -> Tab? {
        guard !target.isEmpty, !profile.isEmpty, ChromiumLauncher.sharedInstance().bridge != nil,
              let profiles = ProfileManager.readProfiles(),
              ProfileManager.userAssignableProfiles(in: profiles).contains(where: {
                  $0.profileId.utf8.elementsEqual(profile.utf8)
              })
        else { return nil }
        for window in BrowserWindowControllersManager.shared.getAllWindows() {
            let state = window.browserState
            guard !state.isIncognito, !state.isAgentSpace, !state.isKioskWindow,
                  state.profileId.utf8.elementsEqual(profile.utf8),
                  (state.contentSurfaceView == nil || PhiSupportsPairedSurface()),
                  let tab = state.focusingTab, tab.guid >= 0, !tab.devToolsAttached, !tab.isInContentFullscreen,
                  tab.webContentWrapper?.devToolsTargetId == target,
                  // A live bridge tab carries its Chromium window ID. Its
                  // optional profile field can be absent on fresh tabs.
                  window.windowId != 0, tab.windowId == window.windowId,
                  state.tabs.contains(where: { $0 === tab }),
                  tab.profileId.map({ $0.utf8.elementsEqual(profile.utf8) }) ?? true,
                  !state.splits.contains(where: { $0.tabIds.contains(tab.guid) }),
                  let address = tab.url, let scheme = URL(string: address)?.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { continue }
            return tab
        }
        return nil
    }

    @MainActor
    private func endPreview(_ page: HostedTab, activate: Bool) -> Bool {
        let request = page.request
        guard previews[request.targetId] === page else { return false }
        previews[request.targetId] = nil
        let tab = liveTab(target: request.targetId, profile: request.profileId)
        let restored = page.restore(sameTab: tab != nil && tab === page.tab, activate: activate)
        if !activate || !restored {
            _ = send(type: "agentSpace.athena.revoked", payloadJson: TabClaim.encode(request.identity),
                     connectionId: page.requester)
        }
        return restored
    }

    @MainActor
    private func observePreview(_ page: HostedTab) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak page] in
            guard let self, let page else { return }
            let request = page.request
            guard self.previews[request.targetId] === page else { return }
            let tab = self.liveTab(target: request.targetId, profile: request.profileId)
            let registry = AgentUserSpaceDriveRegistry.shared
            guard let tab, page.matches(tab), self.isLive(connectionId: page.requester),
                  self.soleHandoffDriver()?.id == page.driver,
                  self.claims[request.targetId] == nil
                    ? registry.isDriven(tabId: tab.guid) && !registry.isReclaimed(tabId: tab.guid)
                    : registry.isReclaimed(tabId: tab.guid) else {
                _ = self.endPreview(page, activate: false)
                return
            }
            self.observePreview(page)
        }
    }

    @MainActor
    fileprivate func handoff(_ connection: AgentDirectConnection, clientId: Int, type: String, payload: String) {
        func reject() { connection.sendError(clientId: clientId, error: "handoff_unavailable") }
        guard isLive(connectionId: connection.id),
              let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        else { return reject() }
        if type == SidebarCommand.prefix + "openRelated" {
            guard connection.handoffRole == .nikai || connection.athenaDriver?.isLive == true else { return reject() }
            return openRelated(connection, clientID: clientId, fields: fields)
        }
        if type.hasPrefix(SidebarCommand.prefix) {
            guard connection.handoffRole == .athena,
                  let command = SidebarCommand(type: type, fields: fields) else { return reject() }
            return sidebar(connection, clientID: clientId, command: command)
        }
        if type == "agentSpace.athena.list", connection.handoffRole == .athena {
            return discover(connection, id: clientId, fields: fields)
        }
        if type == "agentSpace.athena.identified", connection.handoffRole == .nikai || connection.athenaDriver != nil {
            return identified(connection, id: clientId, fields: fields)
        }
        guard let target = fields["targetId"] as? String else { return reject() }
        let registry = AgentUserSpaceDriveRegistry.shared
        switch (connection.handoffRole, type) {
        case (.athena, "agentSpace.athena.preview"):
            guard let request = try? JSONDecoder().decode(PreviewRequest.self, from: Data(payload.utf8)),
                  let selection = selections.removeValue(forKey: connection.id)?.first(where: {
                      $0.selectionID == request.selectionId && $0.target == target &&
                      $0.profile.utf8.elementsEqual(request.profileId.utf8)
                  }), ContinuousClock.now < selection.expires,
                  request.serviceName == request.expectedService, request.size != nil,
                  !connection.usedPreview, claims[target] == nil, previews[target] == nil,
                  !previews.values.contains(where: { $0.request.attachmentId == request.attachmentId }),
                  !sidebarTabs.values.contains(where: { $0.usedServices.contains(request.attachmentId) || $0.target == target }),
                  let driver = soleHandoffDriver(),
                  driver.athenaDriver?.matches(requester: connection.agentPid, fields: fields)
                    ?? (fields["runnerPid"] == nil && fields["driverPid"] == nil),
                  driver.id == selection.driver,
                  let tab = liveTab(target: target, profile: request.profileId),
                  tab === selection.tab, displayHost(tab) == selection.host,
                  registry.isDriven(tabId: tab.guid), !registry.isReclaimed(tabId: tab.guid),
                  let page = HostedTab(request: request, requester: connection.id, driver: driver.id, tab: tab)
            else { return reject() }
            connection.usedPreview = true
            previews[target] = page
            guard page.matches(tab) else {
                _ = endPreview(page, activate: false)
                return reject()
            }
            observePreview(page)
            connection.sendResult(clientId: clientId, responseJson: request.result("preview"))
        case (.athena, "agentSpace.athena.resize"), (.athena, "agentSpace.athena.return"):
            guard let request = try? JSONDecoder().decode(PreviewRequest.self, from: Data(payload.utf8)),
                  request.serviceName == nil, let page = previews[target], page.requester == connection.id,
                  page.request.matches(request), let claim = claims[target], claim.acknowledged,
                  claim.attachment == request.attachmentId, claim.requester == connection.id,
                  claim.driver == page.driver, soleHandoffDriver()?.id == page.driver,
                  page.matches(liveTab(target: target, profile: request.profileId)),
                  registry.isReclaimed(tabId: claim.tabID) else { return reject() }
            if type == "agentSpace.athena.resize" {
                guard let size = request.size, PhiResizeGuest(page.session, size.0, size.1) else { return reject() }
                connection.sendResult(clientId: clientId, responseJson: request.result("interactive"))
            } else {
                guard endPreview(page, activate: true) else { return reject() }
                connection.sendResult(clientId: clientId, responseJson: request.result("returned"))
            }
        case (.athena, "agentSpace.athena.pauseAndDrain"):
            guard let request = try? JSONDecoder().decode(PreviewRequest.self, from: Data(payload.utf8)),
                  let page = previews[target], page.requester == connection.id, page.request.matches(request),
                  request.runnerPid == page.request.runnerPid, request.driverPid == page.request.driverPid,
                  request.serviceName == nil, claims[target] == nil,
                  let driver = soleHandoffDriver(), driver.id == page.driver,
                  let tab = liveTab(target: target, profile: request.profileId), page.matches(tab),
                  registry.isDriven(tabId: tab.guid), !registry.isReclaimed(tabId: tab.guid)
            else { return reject() }
            let claim = TabClaim(target: target, profile: request.profileId, attachment: request.attachmentId,
                                 tabID: tab.guid, clientID: clientId, requester: connection.id, driver: driver.id)
            claims[target] = claim
            registry.takeControl(tabId: tab.guid)
            driver.sendEvent(type: "agentSpace.athena.drain", payloadJson: claim.event)
            observe(claim)
        case (.nikai, "agentSpace.athena.drained"),
             (.none, "agentSpace.athena.drained") where connection.athenaDriver != nil:
            guard var claim = claims[target], !claim.acknowledged, claim.driver == connection.id,
                  fields["challenge"] as? String == claim.challenge,
                  ContinuousClock.now < claim.deadline, soleHandoffDriver()?.id == claim.driver,
                  let page = previews[target], page.request.attachmentId == claim.attachment,
                  page.matches(liveTab(target: target, profile: claim.profile)),
                  registry.isReclaimed(tabId: claim.tabID), isLive(connectionId: claim.requester)
            else { return reject() }
            claim.acknowledged = true
            claims[target] = claim
            deliverHandoffResult(claim, success: true)
            connection.sendResult(clientId: clientId, responseJson: "{}")
        default: reject()
        }
    }

    @MainActor
    private func deliverHandoffResult(_ claim: TabClaim, success: Bool) {
        lock.lock()
        let requester = connections[claim.requester]
        lock.unlock()
        if success {
            guard let page = previews[claim.target] else { return }
            var fields = page.request.identity
            fields["drained"] = true
            fields["runnerPid"] = page.request.runnerPid
            fields["driverPid"] = page.request.driverPid
            requester?.sendResult(clientId: claim.clientID, responseJson: TabClaim.encode(fields))
        } else if claim.acknowledged {
            if let page = previews[claim.target] {
                requester?.sendEvent(type: "agentSpace.athena.revoked", payloadJson: TabClaim.encode(page.request.identity))
            }
        } else {
            requester?.sendError(clientId: claim.clientID, error: "handoff_unavailable")
        }
    }

    @MainActor
    private func observe(_ original: TabClaim) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let claim = self.claims[original.target],
                  claim.challenge == original.challenge else { return }
            let reclaimed = AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: claim.tabID)
            let attached = self.liveTab(target: claim.target, profile: claim.profile)?.guid == claim.tabID
            let driver = self.soleHandoffDriver()?.id == claim.driver
            if !reclaimed || !attached || !driver || !claim.acknowledged && ContinuousClock.now >= claim.deadline {
                self.deliverHandoffResult(claim, success: false)
                if let page = self.previews[claim.target] { _ = self.endPreview(page, activate: false) }
                self.claims.removeValue(forKey: claim.target)
                if !reclaimed {
                    _ = self.send(type: "agentSpace.athena.release", payloadJson: claim.event, connectionId: claim.driver)
                }
                return
            }
            self.observe(claim)
        }
    }
}

// MARK: - Athena sidebar commands

extension Notification.Name {
    static let athenaSidebarAvailabilityChanged = Notification.Name("athenaSidebarAvailabilityChanged")
}

/// Existing tabs require a one-use browser offer. No target ID is accepted.
private struct SidebarCommand {
    static let prefix = "agentSpace.athena.browser."
    enum Operation: String {
        case spaces, watch, authorizeDriver, accept, createIncognito, open, info, resize, takeOver, handBackToAgent, contextMenuAction, navigate, back, forward, reload, stop, park, resume, close, restore = "return"
    }
    let operation: Operation
    let id: UUID?
    var url: String?
    var size: (Int32, Int32)?
    var profile: String?
    var spaceID: String?
    var incognito = false
    var service: String?
    var newServiceID: UUID?
    var menuID: UUID?
    var menuCommand: String?
    var initiallyParked = false
    var offerID: UUID?
    var requestID: UUID?
    var runner: pid_t?
    var driver: pid_t?

    static func uuid(_ raw: Any?) -> UUID? {
        guard let text = raw as? String, let uuid = UUID(uuidString: text),
              text == uuid.uuidString.lowercased() else { return nil }
        return uuid
    }

    static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let result = n as? Int, result >= 0 else { return nil }
        return result
    }

    init?(type: String, fields: [String: Any]) {
        guard type.hasPrefix(Self.prefix), let operation = Operation(rawValue: String(type.dropFirst(Self.prefix.count)))
        else { return nil }
        self.operation = operation
        if operation == .authorizeDriver {
            guard fields.count == 2,
                  let r = Self.integer(fields["runnerPid"]), let runner = pid_t(exactly: r), runner > 1,
                  let d = Self.integer(fields["driverPid"]), let driver = pid_t(exactly: d), driver > 1 else { return nil }
            self.runner = runner
            self.driver = driver
            id = nil
            return
        }
        if operation == .spaces || operation == .createIncognito || operation == .watch {
            guard fields.isEmpty else { return nil }
            id = nil
            return
        }
        guard let raw = fields["attachmentId"] as? String, let uuid = UUID(uuidString: raw),
              uuid.uuidString.lowercased() == raw else { return nil }
        id = uuid
        var count = fields.count
        if operation == .open || operation == .accept, let parked = fields["parked"] {
            guard CFGetTypeID(parked as CFTypeRef) == CFBooleanGetTypeID(), let flag = parked as? Bool else { return nil }
            initiallyParked = flag
            count -= 1
        }
        if operation == .open, let rawRequest = fields["requestId"] {
            guard let key = Self.uuid(rawRequest) else { return nil }
            requestID = key
            count -= 1
        }
        if operation == .open || operation == .navigate {
            guard let value = fields["url"] as? String,
                  Self.http(value) || (operation == .open && value == "about:blank") else { return nil }
            url = value
        }
        if operation == .open || operation == .accept || operation == .resize || operation == .resume {
            guard let w = Self.dimension(fields["width"]), let h = Self.dimension(fields["height"]) else { return nil }
            size = (w, h)
        }
        switch operation {
        case .accept:
            guard count == 5, let key = Self.uuid(fields["offerId"]),
                  let service = fields["serviceName"] as? String,
                  service == "com.phibrowser.athena.view." + raw else { return nil }
            offerID = key
            self.service = service
        case .open:
            guard count == 8, let space = fields["spaceId"] as? String,
                  (1...256).contains(space.utf8.count), !space.utf8.contains(0),
                  let profile = fields["profileId"] as? String,
                  (1...256).contains(profile.utf8.count), !profile.contains("/"), !profile.utf8.contains(0),
                  let mode = fields["mode"] as? String, mode == "regular" || mode == "incognito",
                  let service = fields["serviceName"] as? String, service == "com.phibrowser.athena.view." + raw
            else { return nil }
            self.profile = profile
            self.spaceID = space
            self.service = service
            incognito = mode == "incognito"
        case .resume:
            let prefix = "com.phibrowser.athena.view."
            guard fields.count == 4, let service = fields["serviceName"] as? String,
                  let next = UUID(uuidString: String(service.dropFirst(prefix.count))), next != uuid,
                  service == prefix + next.uuidString.lowercased() else { return nil }
            self.service = service
            newServiceID = next
        case .contextMenuAction:
            guard fields.count == 3, let key = Self.uuid(fields["menuId"]),
                  let command = fields["command"] as? String, !command.isEmpty,
                  command.utf8.count <= 32 else { return nil }
            menuID = key
            menuCommand = command
        case .navigate: guard fields.count == 2 else { return nil }
        case .resize: guard fields.count == 3 else { return nil }
        default: guard fields.count == 1 else { return nil }
        }
    }

    private static func dimension(_ value: Any?) -> Int32? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let size = n as? Int32, (1...4096).contains(size) else { return nil }
        return size
    }

    static func http(_ text: String) -> Bool {
        guard text.utf8.count <= 8192, !text.contains("\\"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return url.port.map { (1...65535).contains($0) } ?? true
    }
}

// MARK: - Athena sidebar ownership

extension AgentDirectChannelRegistry {
    @MainActor private(set) static var returnedTemporarySpace = false

    // Both callbacks originate in the loaded Chromium framework. Only the
    // inert menu ID and a bounded set of menu fields go over the socket.
    private final class SidebarMenu {
        typealias Claim = @convention(block) () -> Void
        typealias Perform = @convention(block) (NSString) -> Void
        static let allowed: Set<String> = [
            "undo", "redo", "cut", "copy", "paste", "pastePlain", "delete", "selectAll",
            "copyLink", "copyLinkText", "saveLink", "copyImage", "copyImageURL", "saveImage", "savePage"
        ]

        let id = UUID()
        let deadline = ContinuousClock.now + .seconds(30)
        let commands: Set<String>
        let perform: Perform
        weak var source: NSView?
        var invalidation: AnyCancellable?

        init(source: NSView, commands: Set<String>, perform: @escaping Perform) {
            self.source = source
            self.commands = commands
            self.perform = perform
        }

        // Foundation erases Objective-C block signatures in dictionaries.
        // Only cast objects from the native block class hierarchy, using
        // the exact signatures agreed with the in-process menu provider.
        static func block(_ value: Any?) -> AnyObject? {
            guard let object = value as? NSObject, let type = NSClassFromString("NSBlock"),
                  object.isKind(of: type) else { return nil }
            return object
        }
    }

    @MainActor
    fileprivate func requestSidebarPanel(_ notification: Notification) {
        guard let parent = notification.object as? NSWindow,
              let request = notification.userInfo?["request"] as? NSMutableDictionary,
              let panel = request["panel"] as? NSSavePanel else { return }
        let matches = sidebarTabs.values.filter { $0.hosted?.view?.window === parent }
        guard !matches.isEmpty else { return }
        request["cancel"] = true
        let drives = AgentUserSpaceDriveRegistry.shared
        guard matches.count == 1, let page = matches.first, let host = page.hosted,
              page.permitted(), let tab = page.current(), page.filePanel == nil,
              !drives.isDriven(tabId: tab.guid), let pid = sidebarPeer(page.owner),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }

        page.filePanel = panel
        let tabID = tab.guid
        page.panelChanges = Publishers.Merge3(
            tab.$url.removeDuplicates().dropFirst().map { _ in () },
            tab.$isLoading.removeDuplicates().dropFirst().map { _ in () },
            drives.driveStateChanged.filter { $0 == tabID }.map { _ in () }
        ).sink { [weak page] _ in page?.cancelPanel() }

        // The original Chromium delegate retains the security checks and
        // file selection callback. Never send a file URL over the agent socket.
        let validate: @convention(block) () -> Bool = { [weak self, weak page, weak host, weak tab, weak panel] in
            guard let self, let page, let panel, page.filePanel === panel else { return false }
            page.filePanel = nil
            page.panelChanges = nil
            guard let host, let tab, page.hosted === host, self.sidebarPeer(page.owner) == pid,
                  page.permitted(), page.current() === tab, !drives.isDriven(tabId: tabID) else { return false }
            return true
        }
        request["validate"] = validate as AnyObject
        request["cancel"] = false
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        DispatchQueue.main.async { [weak page, weak panel] in
            guard let panel, let page, page.filePanel === panel else { return }
            panel.orderFrontRegardless()
            if let app = NSApp as? PhiBackgroundApplication {
                app.activateFilePanel(panel)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    @MainActor
    fileprivate func requestSidebarMenu(_ notification: Notification) {
        guard let source = notification.object as? NSView,
              let request = notification.userInfo?["request"] as? [String: Any],
              let claim = SidebarMenu.block(request["claim"]) else { return }
        let matches = sidebarTabs.values.filter { $0.ownsMenuSource(source) }
        guard matches.count == 1, let page = matches.first, page.permitted(),
              let tab = page.current(), isLive(connectionId: page.owner) else { return }

        // Claim synchronously even if a drive just started. In particular,
        // never let a denied request pop a native menu on the hidden shell.
        unsafeBitCast(claim, to: SidebarMenu.Claim.self)()
        page.menu = nil
        let drives = AgentUserSpaceDriveRegistry.shared
        guard !drives.isDriven(tabId: tab.guid),
              let x = SidebarCommand.integer(request["x"]), x <= 4096,
              let y = SidebarCommand.integer(request["y"]), y <= 4096,
              let offered = request["commands"] as? [String],
              let editable = request["isEditable"] as? Bool,
              let raw = SidebarMenu.block(request["perform"]) else { return }
        let commands = offered.filter { SidebarMenu.allowed.contains($0) }
        let menu = SidebarMenu(source: source, commands: Set(commands),
                               perform: unsafeBitCast(raw, to: SidebarMenu.Perform.self))
        var payload: [String: Any] = [
            "attachmentId": page.id.uuidString.lowercased(), "menuId": menu.id.uuidString.lowercased(),
            "x": x, "y": y, "commands": commands, "isEditable": editable
        ]
        for key in ["linkURL", "imageURL"] {
            if let value = request[key] as? String, SidebarCommand.http(value) { payload[key] = value }
        }
        if let text = request["linkText"] as? String { payload["linkText"] = String(text.prefix(1024)) }
        if let selected = request["hasSelection"] as? Bool { payload["hasSelection"] = selected }

        page.menu = menu
        // A reload can commit the same URL. Likewise a drive can start and
        // stop while a menu is open. Invalidate on the transitions themselves.
        let tabID = tab.guid
        menu.invalidation = Publishers.Merge3(
            tab.$url.removeDuplicates().dropFirst().map { _ in () },
            tab.$isLoading.removeDuplicates().dropFirst().map { _ in () },
            drives.driveStateChanged.filter { $0 == tabID }.map { _ in () }
        ).sink { [weak page, weak menu] _ in
            if page?.menu === menu { page?.menu = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak page, weak menu] in
            if page?.menu === menu { page?.menu = nil }
        }
        if !send(type: SidebarCommand.prefix + "contextMenu", payloadJson: TabClaim.encode(payload),
                 connectionId: page.owner) {
            page.menu = nil
        }
    }

    @MainActor
    private final class SidebarExchange {
        weak var watcher: AgentDirectConnection?
        var offers: [UUID: Offer] = [:]
        var requests: [UUID: Related] = [:]

        struct Offer {
            weak var tab: Tab?
            weak var controller: BrowserWindowController?
            let space: Space
            let target: String
            let store: UUID
            let watcher: String
            let expires = ContinuousClock.now + .seconds(15)
        }

        struct Related {
            weak var requester: AgentDirectConnection?
            weak var parent: SidebarTab?
            let watcher: String
            let clientID: Int
            let url: String
            var child: UUID?
        }

        func disconnected(_ owner: String) {
            if watcher?.id == owner {
                watcher = nil
                NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            }
            offers = offers.filter { $0.value.watcher != owner }
            for (key, request) in requests where request.requester?.id == owner || request.watcher == owner {
                fail(key)
            }
        }

        func fail(_ key: UUID) {
            guard let request = requests.removeValue(forKey: key) else { return }
            request.requester?.sendError(clientId: request.clientID, error: "browser_unavailable")
        }
    }

    // Local Chromium delegate callbacks only. Never expose a source or
    // DevTools WebContents through the sidebar protocol. A window can have
    // multiple parked tabs, so only the exact active attachment can qualify.
    @MainActor
    func sidebarInspectionTab(windowID: Int, tabID: Int) -> Tab? {
        guard let page = sidebarTabs.values.first(where: {
            $0.windowID == windowID && $0.original?.guid == tabID && $0.hosted != nil
        }), page.permitted(), let tab = page.current(), tab.guid == tabID else { return nil }
        return tab
    }

    @MainActor
    func sidebarSourceOwner(windowID: Int, url: String, openerID: Int?) -> Tab? {
        guard url.hasPrefix("view-source:") else { return nil }
        let source = String(url.dropFirst("view-source:".count))
        guard SidebarCommand.http(source) else { return nil }
        let matches = sidebarTabs.values.compactMap { page -> Tab? in
            guard page.windowID == windowID, page.hosted != nil, page.permitted(),
                  let tab = page.current(), openerID == nil || openerID == tab.guid,
                  tab.url?.utf8.elementsEqual(source.utf8) == true else { return nil }
            return tab
        }
        return matches.count == 1 ? matches[0] : nil
    }

    @MainActor
    func canOfferToAthena(_ tab: Tab) -> Bool {
        guard let watcher = sidebarExchange.watcher, isLive(connectionId: watcher.id),
              !sidebarTabs.values.contains(where: { $0.original === tab }),
              let target = tab.webContentWrapper?.devToolsTargetId, !target.isEmpty,
              previews[target] == nil, !tab.isInContentFullscreen, !tab.devToolsAttached,
              let controller = BrowserWindowControllersManager.shared.controller(for: tab.windowId),
              controller.browserState.focusingTab === tab, controller.slot != nil,
              !controller.browserState.isAgentSpace, !controller.browserState.isKioskWindow,
              let url = tab.url, SidebarCommand.http(url) else { return false }
        return true
    }

    @MainActor
    func offerToAthena(_ tab: Tab, parentTabID: Int? = nil) {
        guard canOfferToAthena(tab), let watcher = sidebarExchange.watcher,
              let target = tab.webContentWrapper?.devToolsTargetId,
              let controller = BrowserWindowControllersManager.shared.controller(for: tab.windowId),
              let store = SpaceManager.shared.storeIdentifier,
              let choice = SidebarTab.catalog().first(where: {
                  $0.space.spaceId == controller.spaceId && $0.space.profileId == controller.profileId &&
                  $0.incognito == controller.browserState.isIncognito
              }) else { return }
        let token = UUID()
        sidebarExchange.offers = sidebarExchange.offers.filter {
            $0.value.tab != nil && $0.value.tab !== tab && $0.value.expires > .now
        }
        guard sidebarExchange.offers.count < 32 else { return }
        sidebarExchange.offers[token] = .init(tab: tab, controller: controller, space: choice.space,
                                              target: target, store: store, watcher: watcher.id)
        var payload: [String: Any] = [
            "offerId": token.uuidString.lowercased(), "tabId": tab.guid, "windowId": tab.windowId,
            "profileId": controller.profileId, "spaceId": controller.spaceId,
            "mode": choice.incognito ? "incognito" : "regular",
            "reason": parentTabID == nil ? "control" : "child",
            "url": tab.url ?? "", "title": String(tab.title.prefix(512))
        ]
        if let parentTabID { payload["parentTabId"] = parentTabID }
        watcher.sendEvent(type: SidebarCommand.prefix + "offer", payloadJson: TabClaim.encode(payload))
        AppLogInfo("[AthenaSidebar] offer=\(token) tab=\(tab.guid) window=\(tab.windowId)")
    }

    // Called before the foreground-tab notification can unmount its
    // opener. A browser-created child must carry a real opener identity.
    @MainActor
    func sidebarChildCreated(_ child: Tab, openerID: Int, foreground: Bool) {
        guard let parent = sidebarTabs.values.first(where: { $0.original?.guid == openerID }),
              let opener = parent.original, parent.permitted(), child !== opener,
              child.windowId == opener.windowId, child.guid >= 0,
              let watcher = sidebarExchange.watcher, isLive(connectionId: watcher.id) else { return }
        if foreground && !parent.parked && !parent.park(opener) { return }
        // Registration of the new tab and its target follows this callback.
        let deadline = ContinuousClock.now + .seconds(3)
        func offerWhenReady() {
            guard sidebarTabs[parent.owner] === parent, parent.permitted(),
                  sidebarExchange.watcher === watcher,
                  child.windowId == opener.windowId, ContinuousClock.now < deadline else { return }
            if canOfferToAthena(child) {
                offerToAthena(child, parentTabID: openerID)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { offerWhenReady() }
        }
        DispatchQueue.main.async { offerWhenReady() }
    }

    @MainActor
    private func acceptOffer(_ command: SidebarCommand, client: AgentDirectConnection, id: UUID) -> SidebarTab? {
        guard let key = command.offerID, let offer = sidebarExchange.offers[key],
              let watcher = sidebarExchange.watcher, watcher.id == offer.watcher,
              let pid = client.agentPid, pid == watcher.agentPid, offer.expires > .now,
              let tab = offer.tab, let controller = offer.controller,
              let slot = controller.slot, tab.webContentWrapper?.devToolsTargetId == offer.target,
              canOfferToAthena(tab) else { return nil }
        sidebarExchange.offers[key] = nil
        var request = command
        request.incognito = controller.browserState.isIncognito
        let page = SidebarTab(id: id, request: request, owner: client.id, profile: controller.profileId,
                              space: offer.space, storeID: offer.store)
        page.controller = controller
        page.slot = slot
        page.windowID = controller.windowId
        page.original = tab
        page.target = offer.target
        guard page.permitted(), page.candidate() === tab else { return nil }
        AppLogInfo("[AthenaSidebar] accepted=\(key) attachment=\(id) tab=\(tab.guid)")
        return page
    }

    @MainActor
    private func openRelated(_ driver: AgentDirectConnection, clientID: Int, fields: [String: Any]) {
        func fail() { driver.sendError(clientId: clientID, error: "browser_unavailable") }
        guard fields.count == 2, let parentID = SidebarCommand.integer(fields["parentTabId"]),
              let url = fields["url"] as? String, SidebarCommand.http(url) || url == "about:blank",
              !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: parentID) else { return fail() }
        guard let parent = sidebarTabs.values.first(where: { $0.original?.guid == parentID }) else {
            guard let controller = BrowserWindowControllersManager.shared.getAllWindows().first(where: { controller in
                controller.browserState.tabs.contains(where: { $0.guid == parentID && $0.windowId == controller.windowId })
            }), !controller.browserState.isAgentSpace, !controller.browserState.isKioskWindow,
                  SidebarTab.catalog().contains(where: {
                      $0.space.spaceId == controller.spaceId && $0.space.profileId == controller.profileId
                  }) else { return fail() }
            driver.sendResult(clientId: clientID, responseJson: TabClaim.encode([
                "sidebar": false, "parentTabId": parentID, "windowId": controller.windowId,
                "profileId": controller.profileId, "spaceId": controller.spaceId]))
            return
        }
        guard parent.permitted(), let tab = parent.current(), tab.guid == parentID,
              let watcher = sidebarExchange.watcher, isLive(connectionId: watcher.id),
              driver.athenaDriver == nil || driver.athenaDriver?.host == watcher.agentPid,
              sidebarExchange.requests.count < 32 else { return fail() }
        let key = UUID()
        sidebarExchange.requests[key] = .init(requester: driver, parent: parent, watcher: watcher.id,
                                               clientID: clientID, url: url)
        watcher.sendEvent(type: SidebarCommand.prefix + "openRelated", payloadJson: TabClaim.encode([
            "requestId": key.uuidString.lowercased(), "parentTabId": parentID, "url": url,
            "windowId": tab.windowId, "profileId": parent.profile, "spaceId": parent.space.spaceId,
            "mode": parent.request.incognito ? "incognito" : "regular"]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.sidebarExchange.fail(key) }
    }

    @MainActor
    private func validateRelated(_ child: SidebarTab, client: AgentDirectConnection) -> Bool {
        guard let key = child.request.requestID else { return true }
        guard let pending = sidebarExchange.requests[key], pending.child == nil,
              let watcher = sidebarExchange.watcher, watcher.id == pending.watcher,
              let host = client.agentPid, host == watcher.agentPid,
              let driver = pending.requester, isLive(connectionId: driver.id),
              let parent = pending.parent, sidebarTabs[parent.owner] === parent, parent.permitted(),
              let tab = parent.current(), !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: tab.guid),
              parent.space === child.space, parent.profile == child.profile,
              parent.request.incognito == child.request.incognito, pending.url == child.request.url else { return false }
        sidebarExchange.requests[key]?.child = child.id
        return true
    }

    @MainActor
    private func completeRelated(_ child: SidebarTab, tab: Tab) {
        guard let key = child.request.requestID, let pending = sidebarExchange.requests[key],
              pending.child == child.id else { return }
        guard let parent = pending.parent, sidebarTabs[parent.owner] === parent, parent.permitted(),
              let original = parent.current(), !AgentUserSpaceDriveRegistry.shared.isReclaimed(tabId: original.guid)
        else { return sidebarExchange.fail(key) }
        sidebarExchange.requests[key] = nil
        pending.requester?.sendResult(clientId: pending.clientID, responseJson: TabClaim.encode([
            "sidebar": true, "tabId": tab.guid, "windowId": tab.windowId,
            "profileId": child.profile, "spaceId": child.space.spaceId, "parentTabId": original.guid]))
        AppLogInfo("[AthenaSidebar] related=\(key) parent=\(original.guid) child=\(tab.guid)")
    }


    @MainActor
    private final class SidebarTab {
        let id: UUID
        let request: SidebarCommand
        let owner: String
        let profile: String
        let space: Space
        let storeID: UUID
        weak var slot: SpaceWindowSlot?
        let deadline = ContinuousClock.now + .seconds(10)
        var windowID: Int?
        weak var createdWindow: NSWindow?
        private weak var preparedTab: Tab?
        private enum Presentation { case opening, attached(HostedTab), parked }
        private var presentation = Presentation.opening
        var menu: SidebarMenu?
        weak var filePanel: NSSavePanel?
        var panelChanges: AnyCancellable?

        func cancelPanel() {
            let current = filePanel
            filePanel = nil
            panelChanges = nil
            current?.cancel(nil)
        }

        func ownsMenuSource(_ source: NSView) -> Bool {
            guard hosted != nil, let view = originalView, let window = originalWindow,
                  source.window === window, view.window === window else { return false }
            // Never accept a shared window root. The original direct host
            // is the only ancestor dedicated to this view.
            return source === view || source.isDescendant(of: view) ||
                (source === originalContainer && view.superview === source)
        }

        func performMenu(_ request: SidebarCommand, tab: Tab) -> Bool {
            guard let menu, request.menuID == menu.id else { return false }
            self.menu = nil // Consume before Chromium can synchronously re-enter.
            guard menu.deadline > .now, let source = menu.source, ownsMenuSource(source),
                  let action = request.menuCommand,
                  !AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tab.guid) else { return false }
            if action == "consume" || action == "cancel" {
                // Athena validates its local actions here before dispatching them.
                menu.perform("cancel")
                return action == "consume"
            }
            guard menu.commands.contains(action) else { return false }
            menu.perform(action as NSString)
            return true
        }

        var target: String?
        private(set) var usedServices = Set<UUID>()
        private weak var originalView: NSView?
        private weak var originalContainer: NSView?
        private weak var originalWindow: NSWindow?
        private var carrier: AthenaTabCarrier?
        private var concealedWindow = false
        var hosted: HostedTab? {
            if case .attached(let page) = presentation { return page }
            return nil
        }
        var parked: Bool {
            if case .parked = presentation { return true }
            return false
        }
        weak var controller: BrowserWindowController?
        weak var original: Tab?

        init(id: UUID, request: SidebarCommand, owner: String, profile: String, space: Space, storeID: UUID) {
            self.id = id
            self.request = request
            self.owner = owner
            self.profile = profile
            self.space = space
            self.storeID = storeID
            usedServices.insert(id)
        }

        static func profiles() -> [PhiBrowserProfile] {
            guard let profiles = ProfileManager.readProfiles() else { return [] }
            return ProfileManager.userAssignableProfiles(in: profiles)
        }

        static func catalog() -> [(space: Space, name: String, incognito: Bool)] {
            let manager = SpaceManager.shared
            guard manager.acceptsStoreAction() else { return [] }
            let profiles = profiles()
            return manager.spaces.compactMap { space in
                if SpaceManager.isIncognitoSpaceId(space.spaceId) {
                    guard space.profileId == SpaceManager.incognitoProfileId else { return nil }
                    return (space, space.name, true)
                }
                guard !space.isAnyAgentSpace, let match = profiles.first(where: {
                    $0.profileId.utf8.elementsEqual(space.profileId.utf8)
                }) else { return nil }
                return (space, match.displayName, false)
            }
        }

        func permitted() -> Bool {
            let manager = SpaceManager.shared
            return manager.acceptsStoreAction(from: storeID) && space.profileId.utf8.elementsEqual(profile.utf8)
                && Self.catalog().contains { $0.space === space && $0.incognito == request.incognito }
        }

        var browserType: ChromiumBrowserType { request.incognito ? .incognitoSpace : .normal }
        var borrowed: Bool { request.operation == .accept }

        func spawn() -> Bool {
            guard windowID == nil, permitted(), let url = request.url, let bridge = ChromiumLauncher.sharedInstance().bridge
            else { return false }
            let manager = SpaceManager.shared
            let created = manager.createSlot(initialSpaceId: space.spaceId)
            slot = created
            guard let result = created.spawnSidebarBrowser(space: space, bridge: bridge),
                  let number = result["windowId"] as? NSNumber, number.intValue > 0,
                  let window = result["window"] as? NSWindow else {
                manager.reclaimMintedSlot(created, mintedForThisAttempt: true)
                return false
            }
            guard let actual = result["profileId"] as? String, actual.utf8.elementsEqual(profile.utf8),
                  (result["windowType"] as? NSNumber)?.uintValue == browserType.rawValue,
                  bridge.createNewTabStrictly(withUrl: url, windowId: number.int64Value, focusAfterCreate: true) else {
                window.close()
                return false
            }
            windowID = number.intValue
            createdWindow = window
            return true
        }

        func candidate() -> Tab? {
            guard let windowID, let current = BrowserWindowControllersManager.shared.controller(for: windowID),
                  current.browserType == browserType, current.windowId == windowID,
                  let slot, current.slot === slot, current.spaceId.utf8.elementsEqual(space.spaceId.utf8),
                  current.browserState.spaceId.utf8.elementsEqual(space.spaceId.utf8),
                  current.profileId.utf8.elementsEqual(profile.utf8),
                  controller == nil || controller === current else { return nil }
            let state = current.browserState
            guard state.isIncognito == request.incognito, !state.isAgentSpace, !state.isKioskWindow,
                  state.profileId.utf8.elementsEqual(profile.utf8),
                  state.contentSurfaceView == nil || PhiSupportsPairedSurface(),
                  let tab = (parked || carrier != nil) ? original : state.focusingTab, tab.guid >= 0, tab.windowId == windowID,
                  state.tabs.contains(where: { $0 === tab }),
                  tab.profileId.map({ $0.utf8.elementsEqual(profile.utf8) }) ?? true,
                  !tab.devToolsAttached, !tab.isInContentFullscreen,
                  !state.splits.contains(where: { $0.tabIds.contains(tab.guid) }),
                  let url = tab.url, SidebarCommand.http(url) || (request.url == "about:blank" && url == "about:blank")
            else { return nil }
            return tab
        }

        #if ATHENA_LIVE_QA
        private var previousStatus = ""
        func report(_ event: String = "mount") {
            guard CommandLine.arguments.dropFirst().first == "--athena-live-check" else { return }
            let manager = BrowserWindowControllersManager.shared
            let current = windowID.flatMap { manager.controller(for: $0) }
            let state = current?.browserState
            let tab = state?.focusingTab
            let view = tab?.webContentView
            let container = view?.superview as? WebContentHostView
            var status = "SidebarQA windows=\(manager.getAllWindows().count) created=\(windowID != nil)" +
                " registered=\(current != nil) type=\(current?.browserType == browserType)" +
                " profile=\(current?.profileId == profile) incognito=\(state?.isIncognito == request.incognito)" +
                " presented=\(current?.isPresentedOrLegacy == true) visible=\(current?.window?.isVisible == true)" +
                " tabs=\(state?.tabs.count ?? 0) focused=\(tab != nil) eligible=\(candidate() != nil)" +
                " shared=\(state?.contentSurfaceView != nil) target=\(tab?.webContentWrapper?.devToolsTargetId != nil)" +
                " native=\(view != nil) mounted=\(view?.window != nil) container=\(container != nil)" +
                " paused=\(container?.isFrameSyncPaused == true) hidden=\(view?.isHidden == true)" +
                " autoresize=\(view?.translatesAutoresizingMaskIntoConstraints == true) attached=\(hosted != nil)"
            status += " event=\(event) window=\(windowID ?? 0) permitted=\(permitted())"
            status += " sameController=\(current === controller) sameSlot=\(current?.slot === slot)"
            status += " sameSpace=\(current?.spaceId == space.spaceId) sameTab=\(original === tab)"
            if let hosted {
                status += " sameView=\(view === hosted.view) sameHost=\(container === hosted.container)"
                status += " sameWindow=\(view?.window === hosted.window) sameTarget=\(tab?.webContentWrapper?.devToolsTargetId == hosted.request.targetId)"
                status += " connected=\(PhiPairedViewConnected(hosted.session))"
                if let view { status += " lease=\(hosted.lease.matches(view))" }
            }
            if previousStatus != status {
                previousStatus = status
                FileHandle.standardError.write(Data((status + "\n").utf8))
            }
        }
        #endif

        func attach() -> Bool {
            #if ATHENA_LIVE_QA
            defer { report() }
            #endif
            guard let windowID, let tab = candidate(), let size = request.size,
                  let current = BrowserWindowControllersManager.shared.controller(for: windowID),
                  (borrowed ? original === tab : current.browserState.tabs.count == 1),
                  let target = tab.webContentWrapper?.devToolsTargetId,
                  self.target == nil || self.target == target,
                  !target.isEmpty else { return false }
            // A never-shown shell misses AppKit's appearance callback. Use
            // the existing off-screen restore path once, while this exact
            // tab is focused, then allow a layout pass before lending it.
            guard let session = current as? SpaceSessionWindowController,
                  session.isPresentedOrLegacy, let view = tab.webContentView else { return false }
            if view.window == nil && preparedTab !== tab {
                preparedTab = tab
                session.mainSplitViewController.phiHandleRestoreFromMinimized()
                session.mainSplitViewController.view.layoutSubtreeIfNeeded()
                return false
            }
            guard view.window != nil, view.window === session.window else { return false }
            let loan = borrowed ? AthenaTabCarrier(page: view) : nil
            if borrowed && loan == nil { return false }
            // Roll back a failed native attachment before retrying it.
            defer {
                if carrier == nil { loan?.releasePage(restoreHere: true) }
            }
            if request.initiallyParked {
                guard !WebContentHostView.isRemotelyPresented(view) else { return false }
                presentation = .parked
            } else {
                let preview = PreviewRequest(selectionId: nil, attachmentId: id, targetId: target,
                                             profileId: profile, runnerPid: nil, driverPid: nil,
                                             serviceName: request.service, width: size.0, height: size.1)
                guard let page = HostedTab(request: preview, requester: owner, driver: "", tab: tab) else { return false }
                presentation = .attached(page)
            }
            controller = current
            original = tab
            originalView = view
            originalContainer = view.superview
            originalWindow = view.window
            self.target = target
            if let loan {
                carrier = loan
                tab.isLentToAthena = true
                let state = current.browserState
                state.updateNormalTabs()
                if let next = state.tabs.first(where: { !$0.isLentToAthena }) {
                    next.webContentWrapper?.setAsActiveTab()
                    state.focusTabWithTabId(next.guid)
                } else {
                    concealedWindow = current.window?.isVisible == true
                    current.window?.orderOut(nil)
                }
            }
            return true
        }

        func current() -> Tab? {
            guard let tab = candidate(), original === tab, let target, let controller,
                  let window = originalWindow,
                  controller.window === (carrier?.sourceWindow ?? window),
                  tab.webContentWrapper?.devToolsTargetId == target else { return nil }
            // A parked tab may be unmounted when its foreground child opens.
            // Keep the exact model and Chromium target, never a replacement.
            if parked && carrier == nil && controller.browserState.focusingTab !== tab { return tab }
            guard let view = originalView, let container = originalContainer,
                  tab.webContentView === view, view.window === window,
                  view.superview === container else { return nil }
            switch presentation {
            case .opening: return nil
            case .attached(let page): return page.matches(tab) ? tab : nil
            case .parked:
                guard borrowed || !window.isVisible, !view.isHiddenOrHasHiddenAncestor,
                      !WebContentHostView.isRemotelyPresented(view) else { return nil }
                return tab
            }
        }

        func park(_ tab: Tab) -> Bool {
            menu = nil
            cancelPanel()
            if parked { return current() === tab }
            guard let page = hosted, borrowed || originalWindow?.isVisible == false,
                  page.restore(sameTab: true, activate: false) else { return false }
            presentation = .parked
            return current() === tab
        }

        func resume(_ tab: Tab, command: SidebarCommand) -> Bool {
            guard parked, let target, let size = command.size, let serviceID = command.newServiceID,
                  usedServices.insert(serviceID).inserted else { return false }
            if carrier == nil, let controller, controller.browserState.focusingTab !== tab {
                controller.browserState.focusTabWithTabId(tab.guid)
                guard controller.browserState.focusingTab === tab else { return false }
                if let session = controller as? SpaceSessionWindowController {
                    session.mainSplitViewController.phiHandleRestoreFromMinimized()
                    session.mainSplitViewController.view.layoutSubtreeIfNeeded()
                }
                guard let view = tab.webContentView, view === originalView,
                      view.window === originalWindow else { return false }
                originalContainer = view.superview
            }
            // The pipe receives a new one-shot rendezvous name. The page,
            // its authenticated socket and its public attachment ID stay put.
            let next = PreviewRequest(selectionId: nil, attachmentId: serviceID, targetId: target,
                                      profileId: profile, runnerPid: nil, driverPid: nil,
                                      serviceName: command.service, width: size.0, height: size.1)
            guard let page = HostedTab(request: next, requester: owner, driver: "", tab: tab) else { return false }
            presentation = .attached(page)
            return current() === tab
        }

        func result(_ tab: Tab, state: String? = nil, menuPerformed: Bool? = nil) -> String {
            let drives = AgentUserSpaceDriveRegistry.shared
            let driven = drives.isDriven(tabId: tab.guid)
            let awaiting = !driven && !drives.isReclaimedWithDriver(tabId: tab.guid) && drives.isReclaimed(tabId: tab.guid)
            let reclaimed = !driven && (awaiting || drives.isReclaimedWithDriver(tabId: tab.guid))
            var fields: [String: Any] = ["attachmentId": id.uuidString.lowercased(), "profileId": profile, "spaceId": space.spaceId,
                             "mode": request.incognito ? "incognito" : "regular",
                             "state": state ?? (parked ? "parked" : "attached"),
                             "tabId": tab.guid, "windowId": tab.windowId, "themeColor": Self.themeColor(space),
                             "agentDriven": driven, "agentReclaimed": reclaimed, "agentAwaitingAuthorization": awaiting,
                             "url": tab.url ?? "", "title": String(tab.title.prefix(512)),
                             "canGoBack": tab.canGoBack, "canGoForward": tab.canGoForward, "loading": tab.isLoading]
            if let menuPerformed { fields["menuPerformed"] = menuPerformed }
            return TabClaim.encode(fields)
        }

        static func themeColor(_ space: Space) -> String {
            let raw = space.colorHex.lowercased()
            let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            guard hex.count == 6 && hex.allSatisfy({ $0.isHexDigit }) else { return "#808080" }
            return "#" + hex
        }

        @discardableResult
        func finish(activate: Bool) -> Bool {
            menu = nil
            cancelPanel()
            guard let windowID else { return false }
            self.windowID = nil
            let window = BrowserWindowControllersManager.shared.controller(for: windowID)
            let tab = original
            if carrier == nil && parked && activate, let tab, window === controller {
                window?.browserState.focusTabWithTabId(tab.guid)
            }
            let same = window === controller && tab != nil &&
                (window?.browserState.focusingTab === tab ||
                 ((carrier != nil || parked && !activate) &&
                  window?.browserState.tabs.contains(where: { $0 === tab }) == true))
            let restored = parked || hosted?.restore(sameTab: same, activate: false) == true
            presentation = .opening
            if borrowed {
                // Even a lost remote channel must release the local loan.
                // Never close, replace or navigate a tab the user lent us.
                let stillFocused = same && window?.browserState.focusingTab === tab
                carrier?.releasePage(restoreHere: stillFocused)
                carrier = nil
                tab?.isLentToAthena = false
                controller?.browserState.updateNormalTabs()
                guard same, let tab, let window else { return false }
                if activate || concealedWindow {
                    if !stillFocused {
                        tab.webContentWrapper?.setAsActiveTab()
                        window.browserState.focusTabWithTabId(tab.guid)
                    }
                    if activate {
                        guard ApplicationState.promoteAthenaBrowser() else { return false }
                        window.window?.makeKeyAndOrderFront(nil)
                        NSApp.activate(ignoringOtherApps: true)
                    } else {
                        window.window?.orderFront(nil)
                    }
                }
                return restored
            }
            if activate && restored && same, let session = controller as? SpaceSessionWindowController,
               slot?.returnSidebarSession(session) == true {
                // The native drive mask owns focus while the agent is operating.
                if let tab, !AgentUserSpaceDriveRegistry.shared.isDriven(tabId: tab.guid),
                   let view = tab.webContentView { session.window?.makeFirstResponder(view) }
                return true
            }
            // A failed explicit promotion must also release the hidden tab.
            if let window {
                if same { tab?.webContentWrapper?.close() }
                else if controller == nil && window.browserState.tabs.count <= 1 &&
                          window.lifecycleWindow === createdWindow { window.closeChromiumWindow() }
            } else if controller == nil {
                createdWindow?.close()
            }
            return !activate && restored && same
        }
    }

    @MainActor
    private func abandonSidebarCreation(_ owner: String) {
        guard let pending = pendingSidebarSpaces.removeValue(forKey: owner) else { return }
        SpaceManager.shared.discardUnopenedSidebarSpace(pending.id, storeID: pending.store)
    }

    @MainActor
    private func sidebar(_ client: AgentDirectConnection, clientID: Int, command: SidebarCommand) {
        func reject() {
            #if ATHENA_LIVE_QA
            if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
                let page = sidebarTabs[client.id]
                let status = "SidebarQA reject=\(command.operation.rawValue) owner=\(page != nil) sameID=\(page?.id == command.id)\n"
                FileHandle.standardError.write(Data(status.utf8))
                page?.report("command-rejected")
            }
            #endif
            client.sendError(clientId: clientID, error: "browser_unavailable")
        }
        func row(_ choice: (space: Space, name: String, incognito: Bool)) -> [String: String] {
            let space = choice.space
            return ["spaceId": space.spaceId, "name": space.name.isEmpty ? space.spaceId : space.name,
                    "profileId": space.profileId, "profileName": choice.name.isEmpty ? space.profileId : choice.name,
                    "mode": choice.incognito ? "incognito" : "regular"]
        }
        let manager = SpaceManager.shared
        let mayCreate = !client.usedPreview && manager.acceptsStoreAction() &&
            pendingSidebarSpaces[client.id] == nil && pendingSidebarSpaces.count + sidebarTabs.count < 32
        if command.operation == .watch {
            guard !client.usedPreview else { return reject() }
            sidebarExchange.watcher = client
            NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            client.sendResult(clientId: clientID, responseJson: TabClaim.encode(["watching": true]))
            return
        }
        if command.operation == .authorizeDriver {
            guard let host = client.agentPid, let runner = command.runner, let driver = command.driver,
                  AgentCDPListener.shared.authorizeTemporaryDriver(host: host, runner: runner, driver: driver)
            else { return reject() }
            client.sendResult(clientId: clientID, responseJson: TabClaim.encode(["authorized": true]))
            return
        }
        if command.operation == .spaces {
            let choices = SidebarTab.catalog().filter { choice in
                !pendingSidebarSpaces.contains { $0.key != client.id && $0.value.id == choice.space.spaceId }
            }
            client.sendResult(clientId: clientID, responseJson: TabClaim.encode([
                "spaces": choices.map(row), "incognito": choices.contains(where: { $0.incognito }),
                "canCreateIncognito": mayCreate, "temporary": false
            ]))
            return
        }
        if command.operation == .createIncognito {
            guard mayCreate, let store = manager.storeIdentifier,
                  ChromiumLauncher.sharedInstance().bridge != nil else { return reject() }
            let fresh = manager.createIncognitoSpace()
            pendingSidebarSpaces[client.id] = (fresh, store)
            guard manager.acceptsStoreAction(from: store), isLive(connectionId: client.id),
                  let choice = SidebarTab.catalog().first(where: { $0.incognito && $0.space.spaceId == fresh })
            else {
                abandonSidebarCreation(client.id)
                return reject()
            }
            client.sendResult(clientId: clientID, responseJson: TabClaim.encode(row(choice)))
            return
        }
        guard let id = command.id else { return reject() }
        if command.operation == .open || command.operation == .accept {
            guard !client.usedPreview, sidebarTabs.count < 32, sidebarTabs[client.id] == nil,
                  !sidebarTabs.values.contains(where: { $0.usedServices.contains(id) }),
                  !previews.values.contains(where: { $0.request.attachmentId == id }) else { return reject() }
        }
        if command.operation == .accept {
            guard let page = acceptOffer(command, client: client, id: id) else { return reject() }
            client.usedPreview = true
            sidebarTabs[client.id] = page
            observeSidebar(page, client: client, opening: clientID)
            return
        }
        if command.operation == .open {
            guard let profile = command.profile, let bridge = ChromiumLauncher.sharedInstance().bridge else { return reject() }
            guard let spaceID = command.spaceID, let storeID = SpaceManager.shared.storeIdentifier,
                  let space = SidebarTab.catalog().first(where: {
                      $0.space.spaceId.utf8.elementsEqual(spaceID.utf8) && $0.incognito == command.incognito
                  })?.space else { return reject() }
            if let pending = pendingSidebarSpaces[client.id] {
                guard pending.store == storeID, pending.id == spaceID, command.incognito else { return reject() }
            } else if pendingSidebarSpaces.values.contains(where: { $0.id == spaceID }) { return reject() }
            let page = SidebarTab(id: id, request: command, owner: client.id, profile: profile,
                                  space: space, storeID: storeID)
            guard page.permitted(), validateRelated(page, client: client) else { return reject() }
            client.usedPreview = true
            sidebarTabs[client.id] = page
            let loadedProfile: (Bool) -> Void = { [weak self, weak page] loaded in
                DispatchQueue.main.async {
                    guard let self, let page, self.sidebarTabs[page.owner] === page,
                          self.isLive(connectionId: page.owner) else { return }
                    if !loaded || ContinuousClock.now >= page.deadline || !page.spawn() {
                        self.sidebarTabs[page.owner] = nil
                        page.finish(activate: false)
                        self.abandonSidebarCreation(page.owner)
                        reject()
                    } else {
                        // From this point normal Space and window lifetime applies.
                        self.pendingSidebarSpaces[page.owner] = nil
                    }
                }
            }
            if command.incognito { bridge.ensureIncognitoSpaceProfileLoaded(loadedProfile) }
            else { bridge.ensureProfileLoaded(profile, completion: loadedProfile) }
            observeSidebar(page, client: client, opening: clientID)
            return
        }
        guard let page = sidebarTabs[client.id], page.id == id,
              let tab = page.current(), page.permitted() else { return reject() }
        let drives = AgentUserSpaceDriveRegistry.shared
        if page.parked {
            switch command.operation {
            case .info, .contextMenuAction, .takeOver, .handBackToAgent, .park, .resume, .restore, .close: break
            default: return reject()
            }
        }
        // A drive changes input ownership only. A toolbar click may race the
        // first drive report, so return current state without navigating.
        switch command.operation {
        case .navigate, .back, .forward, .reload, .stop:
            page.menu = nil
            if drives.isDriven(tabId: tab.guid) {
                client.sendResult(clientId: clientID, responseJson: page.result(tab))
                return
            }
        default: break
        }
        switch command.operation {
        case .spaces, .watch, .authorizeDriver, .createIncognito, .open, .accept: return reject()
        case .park:
            guard page.park(tab) else { return reject() }
            client.sendResult(clientId: clientID, responseJson: page.result(tab, state: "parked"))
            return
        case .resume:
            guard let fresh = command.newServiceID,
                  !previews.values.contains(where: { $0.request.attachmentId == fresh }),
                  !sidebarTabs.values.contains(where: { $0.usedServices.contains(fresh) }),
                  page.resume(tab, command: command) else { return reject() }
        case .close, .restore:
            let returning = command.operation == .restore
            let result = page.result(tab, state: returning ? "returned" : "closed")
            sidebarTabs[client.id] = nil
            guard page.finish(activate: returning) else { return reject() }
            // The same driver still owns the tab. No drive-state change
            // announces that its view can now be sent back to Athena.
            NotificationCenter.default.post(name: .athenaSidebarAvailabilityChanged, object: nil)
            if returning && ApplicationState.isTemporarySpace {
                // The parent closes stdin only after receiving this response.
                // Closing the listener here could race the terminal write.
                Self.returnedTemporarySpace = true
            }
            client.sendResult(clientId: clientID, responseJson: result)
            return
        case .info: break
        case .contextMenuAction:
            let performed = page.performMenu(command, tab: tab)
            client.sendResult(clientId: clientID, responseJson: page.result(tab, menuPerformed: performed))
            return
        case .takeOver:
            // Resolve the tab from this socket's validated attachment. A
            // delayed click after driving ended must not create a new hold.
            if drives.isDriven(tabId: tab.guid) { drives.takeControl(tabId: tab.guid) }
        case .handBackToAgent:
            if !drives.isDriven(tabId: tab.guid) {
                if drives.isReclaimedWithDriver(tabId: tab.guid) {
                    drives.handBack(tabId: tab.guid)
                } else {
                    drives.authorizeAfterDisconnect(tabId: tab.guid)
                }
            }
        case .resize:
            guard let size = command.size, let hosted = page.hosted, PhiResizeGuest(hosted.session, size.0, size.1)
            else { return reject() }
        case .navigate:
            guard let url = command.url else { return reject() }
            #if ATHENA_LIVE_QA
            page.report("navigate-accepted")
            #endif
            tab.webContentWrapper?.navigate(toURL: url)
        case .back: if tab.canGoBack { tab.goBack() }
        case .forward: if tab.canGoForward { tab.goForward() }
        case .reload: tab.reload()
        case .stop: tab.stopLoading()
        }
        client.sendResult(clientId: clientID, responseJson: page.result(tab))
    }

    @MainActor
    private func observeSidebar(_ page: SidebarTab, client: AgentDirectConnection, opening: Int?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (opening == nil ? 0.25 : 0.05)) {
            [weak self, weak page, weak client] in
            guard let self, let page, let client, self.sidebarTabs[client.id] === page else { return }
            if !self.isLive(connectionId: client.id) || (opening != nil && ContinuousClock.now >= page.deadline) {
                #if ATHENA_LIVE_QA
                page.report("disconnected-or-expired")
                #endif
                self.sidebarTabs[client.id] = nil
                page.finish(activate: false)
                self.abandonSidebarCreation(client.id)
                if let opening { client.sendError(clientId: opening, error: "browser_unavailable") }
                return
            }
            if let opening, !page.attach() {
                self.observeSidebar(page, client: client, opening: opening)
                return
            }
            guard let tab = page.current(), page.permitted() else {
                #if ATHENA_LIVE_QA
                page.report("observer-revoked")
                #endif
                self.sidebarTabs[client.id] = nil
                page.finish(activate: false)
                self.abandonSidebarCreation(client.id)
                if let opening { client.sendError(clientId: opening, error: "browser_unavailable") }
                return
            }
            if let opening {
                self.completeRelated(page, tab: tab)
                client.sendResult(clientId: opening, responseJson: page.result(tab))
            }
            self.observeSidebar(page, client: client, opening: nil)
        }
    }
}
