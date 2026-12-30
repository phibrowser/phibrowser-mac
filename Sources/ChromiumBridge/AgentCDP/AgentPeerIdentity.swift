// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Darwin
import Foundation
import Security

/// Who is on the other end of an agent CDP connection. Resolved from the
/// connected socket's peer pid: we walk the process ancestry to the
/// "responsible" process (the agent, not the `node`/shell that launched it),
/// verify its code signature, and reduce it to a stable identity the user can
/// grant once and have remembered.
///
/// This is an *identification* aid for the consent prompt, not a security
/// boundary — the boundary is the same-uid check plus the user's decision.
/// A same-user process can always launch a genuinely-signed agent to inherit
/// its grant; the prompt and the revocable grants list are the mitigation.
struct AgentIdentity: Equatable {
    /// Stable key for remembering a grant: "teamId:signingId" when the
    /// responsible process is validly signed, else "unsigned:<path>".
    let key: String
    /// Human-readable name for the consent prompt (signing identifier or
    /// process name).
    let displayName: String
    /// Team identifier from the code signature, nil when unsigned.
    let teamId: String?
    /// Signing identifier from the code signature ("com.apple.login"), nil
    /// when unsigned. Apple's own platform binaries carry no team identifier,
    /// so on a launch chain full of them this is the only thing that says what
    /// a verified process actually IS — which is the whole reason the chain is
    /// on screen.
    let signingId: String?
    /// True when the responsible process carries a valid code signature.
    let verified: Bool
    /// Absolute path of the responsible process's executable.
    let executablePath: String
    /// Pid of the responsible/branded agent process, nil when the identity is
    /// a fallback with no real agent behind it. Echoed to `/phi-agent` clients
    /// (see AgentDirectConnection) so a SANDBOXED skill round — which cannot
    /// walk its own ancestry (Codex's seatbelt denies the sysctls `ps` needs)
    /// — still learns the agent pid to record for its detached daemon and
    /// watchers to claim.
    let pid: pid_t?
    /// True only for the browser's own agent runtime, recognized by
    /// `AgentPeerIdentity.firstPartyAgent` rather than resolved from an
    /// arbitrary peer's ancestry. It connects without the user's consent (see
    /// `AgentCDPListener.evaluate`), as does a verified `companion` — and
    /// nothing else does.
    let firstParty: Bool
    /// The first-party companion app this peer was verified as, recognized by
    /// `AgentPeerIdentity.firstPartyCompanion`; nil for every other peer. A
    /// companion connects without consent, but only on the terms its
    /// `AgentCompanion` entry sets.
    let companion: AgentCompanion?
    /// The first-party companion app that spawned this peer, recognized by
    /// `AgentPeerIdentity.firstPartyCompanion` from the process macOS holds
    /// responsible for it; nil for every other peer. It settles consent — the
    /// app is part of the product, so its agent runner is admitted without a
    /// prompt — and nothing else: the peer is an ordinary agent, with the
    /// agent surface rather than the companion's allowlist, named in the
    /// roster and severed with the other agents when the master switch goes.
    let companionLauncher: AgentCompanion?

    /// The initializer every resolved peer goes through. `firstParty`,
    /// `companion` and `companionLauncher` are deliberately not parameters:
    /// being the browser's own runtime, one of its companion apps, or a
    /// process one spawned is something this file establishes from the
    /// connection, never something a caller can assert.
    init(key: String, displayName: String, teamId: String?,
         signingId: String? = nil, verified: Bool,
         executablePath: String, pid: pid_t?) {
        self.init(key: key, displayName: displayName, teamId: teamId,
                  signingId: signingId, verified: verified,
                  executablePath: executablePath, pid: pid, firstParty: false,
                  companion: nil)
    }

    fileprivate init(key: String, displayName: String, teamId: String?,
                     signingId: String?, verified: Bool,
                     executablePath: String, pid: pid_t?, firstParty: Bool,
                     companion: AgentCompanion?, companionLauncher: AgentCompanion? = nil) {
        self.key = key
        self.displayName = displayName
        self.teamId = teamId
        self.signingId = signingId
        self.verified = verified
        self.executablePath = executablePath
        self.pid = pid
        self.firstParty = firstParty
        self.companion = companion
        self.companionLauncher = companionLauncher
    }

    /// Key of the identity below. Its own constant because the rule attached
    /// to it — never admitted, never remembered, never interchangeable with
    /// another peer wearing it — is enforced in more than one file, and a
    /// literal "unknown" spread across them is a rule waiting to be missed.
    static let unresolvedKey = "unknown"

    /// The stand-in for a peer whose process could not be resolved at all:
    /// the socket would not name a pid, so there is no ancestry to walk, no
    /// signature to check, and nothing to tell the user.
    ///
    /// It is not an identity but the absence of one, and every unidentifiable
    /// peer that ever connects wears exactly this key. That is what makes it
    /// unanswerable: an "Always Allow" against it would not approve a program,
    /// it would approve the *condition* of being unidentifiable, permanently
    /// and for everyone. `AgentCDPListener.evaluate` refuses it outright
    /// instead of asking (see there for why that is safe).
    static let unresolved = AgentIdentity(
        key: unresolvedKey, displayName: "Unknown process", teamId: nil,
        verified: false, executablePath: "", pid: nil)

    /// The same absence reached a second way: the ancestry walk ran, but
    /// everything it found was the phi-browser skill's own plumbing — its
    /// heredoc runner, its CLI, its detached mirror daemon — with no agent
    /// above them to name.
    ///
    /// That is not an agent called "phi-browser", which is what this used to
    /// resolve to and what the prompt then asked the user about. The skill's
    /// scripts act for whoever drives them; when the walk can see nothing but
    /// them, what it has established is that it could not find the driver.
    /// Saying so is both truer and safer: the old name was keyed to the skill
    /// directory, so one "Always Allow" would have been inherited by every
    /// future process running anything out of it.
    ///
    /// A helper in this position has a way in that does not depend on the
    /// walk — the capability its spawning round delegates joins the agent's
    /// session directly, and a connection carrying one is evaluated as that
    /// session and never arrives here. Reaching this point means none was
    /// presented. `executablePath` is kept for the log line that says so.
    static func unresolvedOwnPlumbing(executablePath: String) -> AgentIdentity {
        AgentIdentity(key: unresolvedKey,
                      displayName: "the phi-browser skill's own plumbing",
                      teamId: nil, verified: false,
                      executablePath: executablePath, pid: nil)
    }

    /// The same absence reached a third way: the peer is Phi's OWN signed code
    /// — Sentinel's bundled runtime — that did not pass the first-party check,
    /// because whatever launched it is not Phi-signed.
    ///
    /// Resolved normally it is worse than nameless. `signingIdentity` reports
    /// the outermost bundle a binary sits in, which for anything under
    /// `Phi.app/Contents/Library/LoginItems/…` is the browser itself, so the
    /// prompt asks whether to let "Phi" control Phi Browser — the browser
    /// asking the user to approve it to itself. There is no answer to that, and
    /// the two on offer are both bad: "Deny" turns off a built-in feature, and
    /// "Always Allow" records a grant keyed to a bare interpreter's signature
    /// (`87DQ3HMK5G:node`), which from then on silently admits anything at all
    /// that Sentinel's node is ever pointed at. Named by its script instead
    /// (`interpreterIdentity`) it is no better: an "unsigned" `phi-agent.bundle`
    /// whose grant key embeds the component version, so it admits nothing
    /// after the next update and the prompt simply comes back.
    ///
    /// So it is refused instead of asked about, exactly like the other two. A
    /// component genuinely started by the browser passes the first-party check
    /// and never arrives here. One that arrives here was either started by
    /// something that is not Phi, or — the shape seen in the field — is a
    /// phi-agent whose `runner` died without stopping it, leaving it running
    /// under launchd with no Sentinel in its ancestry. Refusing it costs
    /// nothing: the live runner's own phi-agent still passes, and the orphan
    /// is Sentinel's to reap, not the user's to approve.
    static func unresolvedOwnCode(executablePath: String) -> AgentIdentity {
        AgentIdentity(key: unresolvedKey,
                      displayName: "Phi's own runtime, started outside the browser",
                      teamId: nil, verified: false,
                      executablePath: executablePath, pid: nil)
    }

    /// Whether this is that stand-in, in any of its forms.
    var isUnresolved: Bool { key == Self.unresolvedKey }

    /// Secondary line for the prompt, e.g. "Team 87DQ3HMK5G · verified".
    ///
    /// A verified process always names what it is signed as: its team when it
    /// has one, and otherwise its signing identifier — Apple's own binaries
    /// have no team, and a launch chain of bare "verified" rows says nothing
    /// the user can act on.
    var detail: String {
        let trust = verified
            ? NSLocalizedString("agentControl.connectionApproval.identity.verifiedStatus", value: "verified", comment: "CDP consent - signature verified")
            : NSLocalizedString("agentControl.connectionApproval.identity.unsignedStatus", value: "unsigned", comment: "CDP consent - no valid signature")
        if let teamId, !teamId.isEmpty {
            return String(
                format: NSLocalizedString("agentControl.connectionApproval.identity.teamSummary", value: "Team %@ · %@",
                                          comment: "CDP consent - team and trust"),
                teamId, trust)
        }
        if let signingId, !signingId.isEmpty {
            return String(
                format: NSLocalizedString("agentControl.connectionApproval.identity.signingIdSummary", value: "%@ · %@",
                                          comment: "CDP consent - signing identifier and trust, for a signature that carries no team identifier (Apple's own binaries); first %@ is the signing identifier, second is the trust word"),
                signingId, trust)
        }
        return trust
    }
}

/// One entry in the Developer settings "Allowed agents" list: an identity the
/// user has granted CDP access, either persisted ("Always Allow") or for this
/// session only ("Allow Once").
///
/// Unlike `AgentDenial` this never carries the "all agents" scope: a blanket
/// grant is not one entry among many but the switch above the whole list
/// (`AgentCDPListener.allAgentsGranted`), because while it stands the entries
/// below decide nothing.
struct AgentGrant: Identifiable {
    let key: String
    let remembered: Bool
    var id: String { key }

    /// The name the agent was last seen with (its app bundle's name — the
    /// consent prompt showed the same), else the signing identifier, or a
    /// friendly name derived from the path for an unsigned/script peer (e.g.
    /// a `node` CLI agent named by the script it runs, not the interpreter
    /// binary).
    var displayName: String {
        if let label = AgentIdentityLabels.label(forKey: key) { return label }
        if key.hasPrefix("unsigned:") {
            let path = String(key.dropFirst("unsigned:".count))
            return AgentPeerIdentity.deriveAgentName(fromPath: path)
        }
        if let range = key.range(of: ":") {
            return String(key[range.upperBound...])
        }
        return key
    }

    /// Team identifier when the key encodes one ("teamId:signingId").
    var teamId: String? {
        guard !key.hasPrefix("unsigned:"), !key.hasPrefix("signed:"),
              let range = key.range(of: ":") else { return nil }
        return String(key[..<range.lowerBound])
    }
}

/// The user-facing names behind grant and denial keys.
///
/// A grant remembers only `AgentIdentity.key`, the stable, verifiable part —
/// but for a modern app build that is an opaque signing id ("com.anysphere.sand"
/// is Grok Bot, "com.todesktop.230313…" is Cursor), so a list decoded from
/// keys alone names the agent by something the user never saw. The consent
/// prompt, by contrast, showed the app bundle's name. Record that name against
/// the key whenever an identity is resolved, and let the lists read it back.
/// Names only; nothing here decides access.
enum AgentIdentityLabels {
    private static let lock = NSLock()
    private static var cache: [String: String]?

    /// Remembers `identity.displayName` for its key when the name says more
    /// than the key does — a verified peer named by its bundle rather than by
    /// its signing id. Unsigned peers are already named from their path, and
    /// the unresolved/first-party sentinels are never listed.
    static func note(_ identity: AgentIdentity) {
        guard identity.verified, !identity.firstParty, identity.companion == nil,
              identity.key != AgentIdentity.unresolvedKey,
              identity.displayName != identity.signingId,
              !identity.displayName.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var labels = loadLocked()
        guard labels[identity.key] != identity.displayName else { return }
        labels[identity.key] = identity.displayName
        cache = labels
        PhiPreferences.AgentSpaces.agentIdentityLabels = labels
    }

    static func label(forKey key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return loadLocked()[key]
    }

    /// Drops a remembered name (tests, or a revoked key nothing refers to).
    static func forget(key: String) {
        lock.lock(); defer { lock.unlock() }
        var labels = loadLocked()
        guard labels.removeValue(forKey: key) != nil else { return }
        cache = labels
        PhiPreferences.AgentSpaces.agentIdentityLabels = labels
    }

    private static func loadLocked() -> [String: String] {
        if let cache { return cache }
        let loaded = PhiPreferences.AgentSpaces.agentIdentityLabels
        cache = loaded
        return loaded
    }
}

/// A standing refusal recorded from the consent prompt's deny options: the
/// peer is turned away with no prompt at all until `expires` — or forever, for
/// "Never ask again". `key` is an `AgentIdentity.key`, or nil for the
/// "all agents" scope, which turns away every agent including ones never seen.
///
/// Unlike `CredentialGrant`, timed entries are persisted rather than dropped at
/// relaunch. The asymmetry is deliberate: forgetting a *grant* fails safe (the
/// agent must ask again), while forgetting a *denial* fails open (the agent the
/// user just silenced starts prompting again after an unrelated restart).
struct AgentDenial: Codable, Equatable, Identifiable {
    /// nil = every agent.
    let key: String?
    /// nil = never expires.
    let expires: Date?

    var id: String {
        (key ?? "*") + "@" + (expires.map { String($0.timeIntervalSince1970) } ?? "never")
    }

    var appliesToAllAgents: Bool { key == nil }
    var isPermanent: Bool { expires == nil }
    var isExpired: Bool { (expires ?? .distantFuture) <= Date() }

    /// Whether this entry turns away the agent identified by `identityKey`.
    func covers(_ identityKey: String) -> Bool { key == nil || key == identityKey }

    /// Whether this entry makes `other` redundant — at least as broad in scope
    /// and standing at least as long.
    func supersedes(_ other: AgentDenial) -> Bool {
        (key == nil || key == other.key)
            && (expires ?? .distantFuture) >= (other.expires ?? .distantFuture)
    }

    /// Display name for the Developer settings "Blocked agents" list, reusing
    /// `AgentGrant`'s key decoding so a blocked agent reads the same as an
    /// allowed one.
    var displayName: String {
        guard let key else {
            return NSLocalizedString("settings.developer.agentControl.blockedAgents.allAgentsName", value: "All agents", comment: "Developer settings - name of the blocked-agents entry that covers every agent")
        }
        return AgentGrant(key: key, remembered: false).displayName
    }
}

/// One process in the chain that led to an agent connecting, as shown behind
/// the consent prompt's "Details" disclosure.
///
/// The prompt names an agent; this is the evidence for that name. It matters
/// most when the agent is unsigned, where the name is derived from a script
/// path or an `argv[0]` the process chose for itself and there is no signature
/// standing behind it — the command and the chain above it are then the only
/// things the user can actually check.
struct AgentProcessNode: Equatable, Identifiable {
    let pid: pid_t
    /// Short name for the row, e.g. "node" or the brand in `argv[0]`.
    let name: String
    /// Full command line, or the executable path when argv is unreadable.
    let command: String
    /// True for the one process the prompt is naming as the agent.
    let isAgent: Bool
    /// Who this process is by its code signature — the same question the
    /// prompt's Identity row answers about the agent, asked of the thing that
    /// launched it. It is also what a decision retargeted onto this row would
    /// be recorded under, so a user who does not recognise an unsigned script
    /// can answer about the signed app above it instead. Nil when the process
    /// has no readable executable to check.
    let identity: AgentIdentity?

    var id: pid_t { pid }

    /// Whether the prompt will let the user answer about this row. The root of
    /// every process on the machine is not a meaningful "who is asking":
    /// allowing launchd would admit anything the user ever runs, which is what
    /// the alert's "Apply to all agents" switch says out loud and Settings can
    /// take back — reaching the same power through an innocuous-looking row is
    /// the trap this closes.
    var isSelectableSubject: Bool { identity != nil && pid > 1 }
}

/// What the consent prompt shows behind "Details": the asking agent's own
/// command line and the ancestry that launched it.
struct AgentProcessDetails: Equatable {
    /// The agent's command line, or its executable path as a fallback.
    let command: String
    let executablePath: String
    /// Oldest ancestor first, the agent process last, so the list reads as a
    /// tree from the top down. Empty when the ancestry can't be read.
    let tree: [AgentProcessNode]
}

/// A separate Phi-signed app that is part of the product and reaches the
/// browser over the agent socket — today Folio's helper. It is admitted
/// without the consent prompt (see `AgentPeerIdentity.firstPartyCompanion`),
/// but unlike the browser's own agent runtime it is scoped: on the
/// `/phi-agent` channel it may send only `allowedMessageTypes`. Stock CDP is
/// not restricted.
///
/// The table is the whole allowlist, so the next companion app is one more
/// entry in `all`. See docs/companion-apps.md.
struct AgentCompanion: Equatable {
    /// One shipping flavor of the companion, paired with one Phi flavor.
    struct Channel: Equatable {
        /// The Phi bundle id this flavor pairs with.
        let phiBundleId: String
        /// The companion app's signing identifier (also its bundle id).
        let appIdentifier: String
        /// The signing identifier of the helper binary that connects.
        let helperIdentifier: String
    }

    /// Stable identity key, the same for every channel of the app, so the
    /// app is one principal however it was built.
    let key: String
    /// The principal of an agent the app spawns
    /// (`AgentPeerIdentity.companionSpawnedChild`), apart from the app's own
    /// scoped channel: driver sessions are anchored by key and process, and
    /// the app and its runner share a process, so one key would hand the
    /// runner the app's session and with it the allowlist.
    var agentKey: String { key + ":agent" }
    /// Shown wherever the driving peer is named.
    let displayName: String
    let channels: [Channel]
    /// The script a runtime helper runs, relative to the app bundle. A helper
    /// that is a general-purpose runtime (Node) proves nothing about the code
    /// it runs by its signature; this and `launchIsUntampered` do. A native
    /// helper runs with no arguments and does not use it.
    let helperScript: String
    /// The `/phi-agent` message types the companion may send. Anything else
    /// is refused at once by the channel (`AgentDirectConnection`).
    let allowedMessageTypes: Set<String>

    func allows(messageType: String) -> Bool {
        allowedMessageTypes.contains(messageType)
    }

    /// Whether the helper was started the way its app starts it: argv is the
    /// runtime plus exactly the bundled script, and the exec-time environment
    /// carries nothing the runtime loads code or libraries from. Whoever
    /// launches the app chooses its environment (`open --env`, `launchctl
    /// setenv`), and the app hands its helper an allowlisted one; a
    /// `NODE_OPTIONS=--require …` or an extra `--import` here means someone
    /// else's code would run as the signed helper.
    static func launchIsUntampered(argv: [String], env: [String],
                                   expectedScript: String) -> Bool {
        let argumentsMatch = argv.count == 1 || (argv.count == 2 && argv[1] == expectedScript)
        return argumentsMatch && environmentIsClean(env, runtimeVariables: true)
    }

    /// Whether an exec-time environment carries nothing that loads code into
    /// the process: no `DYLD_*`, and for a runtime helper no `NODE_*` but
    /// `NODE_ENV`. The companion app itself is native code, so the runtime's
    /// variables mean nothing to it and are not held against it.
    static func environmentIsClean(_ env: [String], runtimeVariables: Bool) -> Bool {
        for entry in env {
            let name = entry.split(separator: "=", maxSplits: 1).first.map(String.init) ?? entry
            if name.hasPrefix("DYLD_") { return false }
            if runtimeVariables, name.hasPrefix("NODE_"), name != "NODE_ENV" { return false }
        }
        return true
    }

    /// The channels this build accepts: the one paired with Phi's own bundle
    /// id. A DEBUG build accepts every channel, so a locally built Phi can
    /// pair with either flavor of the companion.
    var acceptedChannels: [Channel] { acceptedChannels(for: FileSystemUtils.bundleId) }

    func acceptedChannels(for bundleID: String) -> [Channel] {
        #if DEBUG
        return channels
        #else
        return channels.filter { $0.phiBundleId == bundleID }
        #endif
    }

    /// The app is Athena. It was called Folio until 2026-10-30 and signed
    /// with Folio's identifiers until 2026-11-11, so each Phi flavor pairs
    /// with two channels: the app under its current identifier, and under the
    /// one a build from before the rename carries. The key stays Folio's: it
    /// names the principal, and the same app must stay the same principal.
    static let folio = AgentCompanion(
        key: "phi:companion:com.phibrowser.folio",
        displayName: "Athena",
        channels: [
            Channel(phiBundleId: "com.phibrowser.Mac",
                    appIdentifier: "com.phibrowser.athena",
                    helperIdentifier: "com.phibrowser.athena.service"),
            Channel(phiBundleId: "com.phibrowser.canary.Mac",
                    appIdentifier: "com.phibrowser.canary.athena",
                    helperIdentifier: "com.phibrowser.canary.athena.service"),
            Channel(phiBundleId: "com.phibrowser.Mac",
                    appIdentifier: "com.phibrowser.folio",
                    helperIdentifier: "com.phibrowser.folio.service"),
            Channel(phiBundleId: "com.phibrowser.canary.Mac",
                    appIdentifier: "com.phibrowser.canary.folio",
                    helperIdentifier: "com.phibrowser.canary.folio.service"),
        ],
        helperScript: "Contents/Resources/folio-service/folio-service.mjs",
        allowedMessageTypes: [
            "agentSpace.shadow.create",
            "agentSpace.shadow.list",
            "agentSpace.shadow.openTab",
            "agentSpace.shadow.ping",
            "agentSpace.shadow.close",
            "agentSpace.listProfiles",
            "agentSpace.spaces.list",
            "agentSpace.spaces.listTabs",
            "agentSpace.spaces.openTab",
            "notification.show",
            "notification.working",
            "notification.revoke",
            "pageActions.register",
        ])

    static let all: [AgentCompanion] = [.folio]
}

enum AgentPeerIdentity {
    /// Tools that merely *carry* an agent's work — interpreters, shells,
    /// process wrappers, and the transports an agent reaches the socket
    /// through. Never the identity we present: the walk skips past these to
    /// the real launcher. Membership is checked through `canonicalToolName`,
    /// so versioned binaries ("python3.11") match their base entry.
    ///
    /// `curl` earns its place the hard way — being Apple-signed, it looked
    /// like a perfectly good identity and every hand-run or scripted request
    /// resolved to "com.apple.curl", naming the pipe instead of whoever was
    /// on the other end of it.
    private static let passthroughNames: Set<String> = [
        "node", "deno", "bun", "npm", "npx", "pnpm", "yarn", "corepack",
        "tsx", "ts-node", "uv", "uvx",
        "python", "ruby", "perl", "php",
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh",
        "env", "login", "sudo", "xargs", "timeout", "curl",
    ]

    /// The subset of `passthroughNames` that run a SCRIPT as their first real
    /// argument. When the responsible process is one of these (a bare CLI agent
    /// with no signed-app ancestor), we name it by the script it runs rather
    /// than by the interpreter's meaningless ad-hoc signing id ("node-<cdhash>").
    private static let scriptInterpreters: Set<String> = [
        "node", "deno", "bun", "tsx", "ts-node",
        "python", "ruby", "perl", "php", "uv", "uvx",
    ]

    /// Tool names matched with any trailing version stripped: a venv's
    /// `python3` is a symlink whose process reads back (proc_pidpath) as the
    /// real versioned binary — a uv-managed python is `python3.11` — and an
    /// exact-name lookup then mistakes the interpreter for the agent itself.
    /// "python3.11" → "python", "node18" → "node".
    private static func canonicalToolName(_ name: String) -> String {
        var stem = Substring(name.lowercased())
        while let last = stem.last, last.isNumber || last == "." {
            stem = stem.dropLast()
        }
        return stem.isEmpty ? name.lowercased() : String(stem)
    }

    private static func isPassthroughName(_ name: String) -> Bool {
        let canonical = canonicalToolName(name)
        if passthroughNames.contains(canonical) { return true }
        // Homebrew's coreutils installs the GNU builds under a "g" prefix
        // (gtimeout, gxargs, genv), which no more identifies an agent than
        // the BSD tool it shadows. Only a name whose de-prefixed form is
        // ALREADY passthrough matches, so "git" ("it") and "go" ("o") — and
        // any other agent that happens to start with g — are untouched.
        guard canonical.hasPrefix("g") else { return false }
        return passthroughNames.contains(String(canonical.dropFirst()))
    }

    private static func isScriptInterpreterName(_ name: String) -> Bool {
        scriptInterpreters.contains(canonicalToolName(name))
    }

    /// Resolves the identity of the process connected on `socketFD`, or nil
    /// when the peer pid can't be read. Runs synchronous filesystem and
    /// Security calls — call it off the main thread.
    static func resolve(socketFD: Int32) -> AgentIdentity? {
        guard let peerPID = peerProcessID(socketFD: socketFD) else { return nil }
        return resolve(pid: peerPID)
    }

    /// Identity of a process the connecting client CLAIMS to act for. A
    /// client whose ancestry no longer reaches its driving agent — the
    /// skill's detached mirror daemon, a hand-back watcher orphaned by a
    /// backgrounding shell — names the agent's pid in the request instead
    /// (an `agentPid` query or `X-Phi-Agent-Pid` header, on any route).
    /// Honored only for a live process of the same user; a claim is an
    /// identification aid exactly like argv[0] branding (see the header
    /// note), not a security boundary.
    static func resolveClaimed(pid: pid_t) -> AgentIdentity? {
        guard pid > 0, processUID(pid) == getuid() else { return nil }
        return resolve(pid: pid, claimed: true)
    }

    // MARK: - First-party pass

    /// The browser's own code, which Sentinel starts as a component of the
    /// product rather than as an outside agent the user invited in:
    ///
    ///     Phi Sentinel.app → runner → node → phi-agent.bundle
    ///
    /// It is recognized instead of prompted for, and `AgentCDPListener` admits
    /// it without consent and without the two master switches — a built-in
    /// feature must not ask the user to turn on Developer mode to work. That
    /// makes this the one identity where the code signature IS the boundary
    /// rather than an aid to naming the agent, so all of these must hold and
    /// the same-uid gate still applies before any of them:
    ///
    ///   1. the connecting process is Phi-signed — team 87DQ3HMK5G under an
    ///      Apple-issued chain — pinned to this socket by its peer audit token;
    ///   2. its command line names the phi-agent bundle, the one component this
    ///      pass exists for;
    ///   3. it descends from the `Phi Sentinel.app` of THIS browser bundle, and
    ///      that ancestor is Phi-signed too.
    ///
    /// (3) is what carries the check. A signature on the peer cannot say who
    /// started it: `node` and `runner` ship inside the app bundle and are
    /// readable and executable by every process of this user, so a same-uid
    /// process can run them itself. Requiring a Phi-signed *parent* did not
    /// close that, which is why it is no longer what this rests on — the
    /// parent can be a second copy of our own `node`, launched by the same
    /// outsider, and both halves of that pair then pass honestly. What an
    /// outsider cannot do is arrange to be forked by the Sentinel this browser
    /// launched: ppid is set by the kernel at fork, so descent is the one
    /// thing here a peer cannot assert about itself.
    ///
    /// (2) is matched on the NAME only, never on the file existing. Requiring
    /// the file on disk misfired in the field, dropping genuine first-party
    /// connections into the consent prompt under the outermost bundle's name —
    /// asking the user whether to let "Phi" control Phi Browser, which is not
    /// a question anyone can answer — because Sentinel's updater renames the
    /// live install directory before swapping the new one in and prunes old
    /// versions behind it, so a component still running out of the old
    /// directory carries an argv path that no longer resolves. The name is
    /// matched as a whole path component, so the sibling `pi-agent` bundle —
    /// same interpreter, same runner — cannot satisfy it. On its own an
    /// argument the peer chose for itself is no evidence about the peer; it
    /// narrows *which* component is admitted, while (3) decides *who* may
    /// present it.
    ///
    /// Returns nil for every other connection, which then resolves normally.
    /// Phi's own code that fails these checks does not reach the consent
    /// prompt either: `resolve` reports it as `unresolvedOwnCode` and the
    /// listener refuses it, rather than asking the user to approve Phi to Phi.
    static func firstPartyAgent(socketFD: Int32) -> AgentIdentity? {
        guard let auditToken = peerAuditToken(socketFD: socketFD) else { return nil }
        // The audit token's sixth word is the pid. `audit_token_to_pid` lives
        // in libbsm, which has no module map to import from Swift.
        let peerPID = pid_t(bitPattern: auditToken.val.5)
        guard peerPID > 0 else { return nil }

        let tokenData = withUnsafeBytes(of: auditToken) { Data($0) } as CFData
        guard isFirstPartyCode(guestAttributes: [kSecGuestAttributeAudit: tokenData],
                               pid: peerPID) else {
            return nil
        }
        // Falls back to the kernel's recorded exec path for the same reason
        // `isFirstPartyCode` does: a rebuild or an update can unlink the binary
        // a long-lived component is still running from.
        let executable = executablePath(peerPID) ?? recordedExecutablePath(peerPID)
        let name = executable.map { ($0 as NSString).lastPathComponent }
            ?? "pid \(peerPID)"

        guard runsPhiAgentBundle(peerPID) else {
            AppLogWarn("[AgentCDP] \(name) is Phi-signed but is not running the "
                       + "\(phiAgentComponentName) bundle; falling back to the ancestry walk")
            return nil
        }
        guard sentinelAncestor(of: peerPID) != nil else {
            AppLogWarn("[AgentCDP] \(name) is Phi-signed and runs the "
                       + "\(phiAgentComponentName) bundle but does not descend from this "
                       + "browser's Phi Sentinel; falling back to the ancestry walk")
            return nil
        }

        return AgentIdentity(
            key: firstPartyKey,
            displayName: firstPartyDisplayName,
            teamId: FileSystemUtils.teamId,
            signingId: FileSystemUtils.bundleId,
            verified: true,
            executablePath: executable ?? "",
            pid: peerPID,
            firstParty: true,
            companion: nil)
    }

    /// Identity key for the pass. Deliberately a constant: the key a normal
    /// resolve would produce embeds the bundle's version and the signed-in
    /// account (".../phi-agent/2026.8.21.1619/arm64/phi-agent.bundle.js"), so
    /// it would name a different agent after every component update.
    static let firstPartyKey = "phi:phi-agent"

    /// Shown wherever a driving agent is named — the Space switcher, the
    /// transcript, the pill over a driven tab — so the browser's own agent
    /// reads as itself rather than as the "phi-agent.bundle" script an
    /// ancestry walk would call it. (Left to the walk it reads worse than
    /// that: `AgentDriverBadge.friendlyName` keeps only the text after the
    /// last dot, so "phi-agent.bundle" reaches the pill as "bundle".)
    ///
    /// The product's name, not the component's: to the user this is Phi
    /// driving itself, and every other badge here names a product too.
    static let firstPartyDisplayName = "Phi"

    /// Path component naming the runtime this pass exists for. Sentinel runs
    /// several components on the same interpreter under the same runner
    /// (`pi-agent`, `phi-memory`, `im-server`, …); only this one drives CDP.
    ///
    /// It is the component that discovers the browser's `CDPAgentSocket`
    /// pointer and connects — see phi-agent's `api/tasks/phi-browser-channel.ts`,
    /// which pins the channel it belongs to and refuses the other one. Its
    /// siblings never open the socket at all, which is why naming the wrong
    /// one here does not merely narrow the pass, it disables it: the real
    /// agent then falls through to `resolve`, comes back as
    /// `unresolvedOwnCode`, and is refused outright.
    static let phiAgentComponentName = "phi-agent"

    /// True when `pid`'s command line names the phi-agent bundle. Nil argv — a
    /// process that exited mid-check, or one whose arguments the kernel will
    /// not hand over — is not a match: this gate only ever admits.
    private static func runsPhiAgentBundle(_ pid: pid_t) -> Bool {
        guard let argv = processArgv(pid) else { return false }
        return runsPhiAgentBundle(argv: argv)
    }

    /// The same test on a command line already in hand. argv[0] is skipped: it
    /// is the interpreter (or whatever brand the process gave itself), and the
    /// bundle is only ever an argument to it. Internal for unit coverage.
    static func runsPhiAgentBundle(argv: [String]) -> Bool {
        argv.dropFirst().contains(where: namesPhiAgentComponent)
    }

    /// Whether an argument names the phi-agent component: any whole path
    /// component whose name before the first "." is exactly it. Both the
    /// bundle file and the directory version it sits in match
    /// ("…/third_party/phi-agent/<version>/arm64/phi-agent.bundle.js"), while
    /// the sibling "pi-agent.bundle.mjs" does not — which is the whole reason
    /// this compares components instead of searching the string. Internal for
    /// unit coverage.
    static func namesPhiAgentComponent(_ argument: String) -> Bool {
        for component in argument.split(separator: "/") {
            let stem = component.prefix { $0 != "." }
            if String(stem) == phiAgentComponentName { return true }
        }
        return false
    }

    /// The `Phi Sentinel.app` process this connection descends from, or nil
    /// when the ancestry reaches no Sentinel of ours that is also Phi-signed.
    ///
    /// Bounded like every other walk here. `parentPID` falls back to the
    /// world-readable kernel process table, so a setuid ancestor cannot end
    /// the walk early and hide the Sentinel above it.
    private static func sentinelAncestor(of peerPID: pid_t) -> pid_t? {
        var pid = peerPID
        var guardCount = 0
        while pid > 1 && guardCount < 32 {
            guardCount += 1
            if let path = executablePath(pid) ?? recordedExecutablePath(pid),
               isOurSentinelExecutable(path),
               isFirstPartyCode(guestAttributes: [kSecGuestAttributePid: pid],
                                pid: pid) {
                return pid
            }
            guard let parent = parentPID(pid), parent != pid else { break }
            pid = parent
        }
        return nil
    }

    /// The Sentinel login item shipped inside the RUNNING browser bundle.
    ///
    /// Pinned to this bundle rather than matched by name, because
    /// `Phi Sentinel.app` is as readable as the rest of the bundle: a copy
    /// dropped somewhere writable would otherwise be an ancestor anyone could
    /// produce, and the point of the ancestry check is that it cannot be.
    private static let sentinelExecutablePath: String? = canonicalPath(
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LoginItems/Phi Sentinel.app",
                                    isDirectory: true)
            .appendingPathComponent("Contents/MacOS/Phi Sentinel", isDirectory: false)
            .path)

    private static func isOurSentinelExecutable(_ path: String) -> Bool {
        guard let sentinelExecutablePath, let candidate = canonicalPath(path) else {
            return false
        }
        return candidate == sentinelExecutablePath
    }

    // MARK: - Companion pass

    /// A first-party companion app (`AgentCompanion`), or its helper: a
    /// separate Phi-signed app that ships as part of the product and reaches
    /// the browser only over this socket. Recognized instead of prompted for, and
    /// `AgentCDPListener` admits it without consent and without the master
    /// switches, like the browser's own agent — but scoped to its entry's
    /// allowlist on the private channel. As with the first-party pass, the
    /// code signature is the boundary here, so all of these must hold, after
    /// the same-uid gate the listener applies first:
    ///
    ///   1. the connecting process, pinned by its audit token, satisfies
    ///      `anchor apple generic and certificate leaf[subject.OU] = "<team>"
    ///      and identifier "<helper id>"` for a channel this build accepts;
    ///   2. the process macOS holds responsible for it
    ///      (`responsibility_get_pid_responsible_for_pid`) is an app whose
    ///      code satisfies the same requirement with that channel's app
    ///      identifier;
    ///   3. the connecting executable lies inside that app's bundle;
    ///   4. it was started as its app starts it (`launchIsUntampered`): no
    ///      arguments, or exactly the bundled script, and nothing in its
    ///      exec-time environment that loads code into it.
    ///
    /// (2) is what carries the check. The helper may be a signed interpreter
    /// that any same-user process can run with any script; what such a
    /// process cannot arrange is for the companion app to be held responsible
    /// for it, because responsibility is recorded by the kernel at spawn. (3)
    /// keeps a copy of the signed helper run from elsewhere out, even when the
    /// real app happens to be its responsible process. (4) keeps out code fed
    /// to the real helper through the app's environment, which whoever
    /// launches the app chooses (`open --env`, `launchctl setenv`).
    ///
    /// The companion app may also connect itself, with its backend in the app
    /// rather than a helper: a peer satisfying the app's own requirement and
    /// running as that bundle's main executable is admitted, with no `DYLD_*`
    /// in its environment. Native code signed as the app is the app, whoever
    /// launched it.
    ///
    /// A process the companion app spawned that is signed as neither — the
    /// phi-browser skill's runner on the user's `node` — is admitted on the
    /// app's account as an agent it vouches for (`companionSpawnedChild`).
    ///
    /// Returns nil for every other connection, which then resolves normally —
    /// including a companion's helper that fails (2) to (4): it is then just
    /// Phi-signed code started outside its app, and gets no pass.
    static func firstPartyCompanion(socketFD: Int32) -> AgentIdentity? {
        guard let auditToken = peerAuditToken(socketFD: socketFD) else { return nil }
        let peerPID = pid_t(bitPattern: auditToken.val.5)
        guard peerPID > 0 else { return nil }
        let tokenData = withUnsafeBytes(of: auditToken) { Data($0) } as CFData

        for companion in AgentCompanion.all {
            for channel in companion.acceptedChannels {
                if isFirstPartyCode(
                        guestAttributes: [kSecGuestAttributeAudit: tokenData], pid: peerPID,
                        requirement: companionRequirements[channel.appIdentifier]) {
                    return companionApp(companion, channel: channel, pid: peerPID)
                }
                guard isFirstPartyCode(
                        guestAttributes: [kSecGuestAttributeAudit: tokenData], pid: peerPID,
                        requirement: companionRequirements[channel.helperIdentifier]) else {
                    continue
                }
                let executable = executablePath(peerPID) ?? recordedExecutablePath(peerPID)
                guard let appPID = responsibleProcess(of: peerPID), appPID != peerPID,
                      isFirstPartyCode(
                        guestAttributes: [kSecGuestAttributePid: appPID], pid: appPID,
                        requirement: companionRequirements[channel.appIdentifier]),
                      let appExecutable = executablePath(appPID) ?? recordedExecutablePath(appPID),
                      let bundleRoot = appBundleRoot(forExecutablePath: appExecutable) else {
                    AppLogWarn("[AgentCDP] \(channel.helperIdentifier) (pid \(peerPID)) is not "
                               + "the responsibility of a verified \(channel.appIdentifier); "
                               + "not admitting it as \(companion.displayName)")
                    return nil
                }
                guard let executable, let candidate = canonicalPath(executable),
                      candidate.hasPrefix(bundleRoot + "/") else {
                    AppLogWarn("[AgentCDP] \(channel.helperIdentifier) (pid \(peerPID)) runs from "
                               + "outside \(bundleRoot); not admitting it as \(companion.displayName)")
                    return nil
                }
                let expectedScript = canonicalPath(bundleRoot + "/" + companion.helperScript)
                    ?? bundleRoot + "/" + companion.helperScript
                guard let launch = processArgsAndEnv(peerPID),
                      AgentCompanion.launchIsUntampered(
                        argv: launch.argv.enumerated().map { index, argument in
                            index == 1 ? (canonicalPath(argument) ?? argument) : argument
                        },
                        env: launch.env, expectedScript: expectedScript) else {
                    AppLogWarn("[AgentCDP] \(channel.helperIdentifier) (pid \(peerPID)) was not "
                               + "started as \(companion.displayName) starts it (arguments or "
                               + "runtime environment differ); not admitting it")
                    return nil
                }
                return AgentIdentity(
                    key: companion.key,
                    displayName: companion.displayName,
                    teamId: FileSystemUtils.teamId,
                    signingId: channel.helperIdentifier,
                    verified: true,
                    executablePath: executable,
                    pid: peerPID,
                    firstParty: false,
                    companion: companion)
            }
        }
        return companionSpawnedChild(peerPID: peerPID)
    }

    /// The third shape: a process the companion app spawned that is signed
    /// as nothing of the companion's. Folio driving Spaces through the
    /// phi-browser skill runs the user's own `node` on the skill's runner,
    /// straight from the app. What names that process is the kernel: the app
    /// is held responsible for it, and the app must be what the app shape
    /// above accepts (the channel's requirement, its bundle's main
    /// executable, a clean environment); the child's own exec-time
    /// environment must load no code into it either, since the app chose it.
    ///
    /// It is admitted as an agent the companion vouches for, not as the
    /// companion: `companionLauncher` settles consent, `companion` stays
    /// nil, so the runner gets the agent surface the skill needs rather than
    /// the helper's allowlist. Left to the walk, the same connection reads as
    /// Phi's own code started outside the browser — a team-signed app above
    /// an unsigned runtime — and is refused without a prompt, which is the
    /// one answer that cannot be right for a part of the product.
    private static func companionSpawnedChild(peerPID: pid_t) -> AgentIdentity? {
        guard let appPID = responsibleProcess(of: peerPID), appPID != peerPID else { return nil }
        for companion in AgentCompanion.all {
            for channel in companion.acceptedChannels
            where isFirstPartyCode(guestAttributes: [kSecGuestAttributePid: appPID], pid: appPID,
                                   requirement: companionRequirements[channel.appIdentifier]) {
                guard let app = companionApp(companion, channel: channel, pid: appPID) else { return nil }
                let executable = executablePath(peerPID) ?? recordedExecutablePath(peerPID) ?? "pid-\(peerPID)"
                let name = (executable as NSString).lastPathComponent
                guard let launch = processArgsAndEnv(peerPID),
                      AgentCompanion.environmentIsClean(launch.env, runtimeVariables: true) else {
                    AppLogWarn("[AgentCDP] \(name) (pid \(peerPID)), spawned by \(channel.appIdentifier), "
                               + "carries a code-loading environment; not admitting it as "
                               + "\(companion.displayName)")
                    return nil
                }
                AppLogInfo("[AgentCDP] \(name) (pid \(peerPID)) is the responsibility of "
                           + "\(channel.appIdentifier) (pid \(appPID)); an agent of \(companion.displayName)")
                // The app is the agent: its pid is what the channel echoes
                // for the skill's session check and what anchors the driver
                // session, so every round the app runs shares one principal
                // and sees the same tasks, as an agent's rounds do under the
                // walk, which names the responsible process the same way.
                // The key is the app's agent key, not its companion key: the
                // app's own scoped channel is anchored on the same process.
                return AgentIdentity(
                    key: companion.agentKey,
                    displayName: companion.displayName,
                    teamId: FileSystemUtils.teamId,
                    signingId: channel.appIdentifier,
                    verified: true,
                    executablePath: app.executablePath,
                    pid: appPID,
                    firstParty: false,
                    companion: nil,
                    companionLauncher: companion)
            }
        }
        if isFirstPartyCode(guestAttributes: [kSecGuestAttributePid: appPID], pid: appPID) {
            AppLogWarn("[AgentCDP] pid \(peerPID) was spawned by Phi-signed "
                       + "\(executablePath(appPID) ?? "pid \(appPID)") which is no companion channel of this build")
        }
        return nil
    }

    /// The companion app connecting itself: it must run as its bundle's main
    /// executable, with no `DYLD_*` in its exec-time environment.
    private static func companionApp(_ companion: AgentCompanion,
                                     channel: AgentCompanion.Channel,
                                     pid: pid_t) -> AgentIdentity? {
        guard let executable = executablePath(pid) ?? recordedExecutablePath(pid),
              appBundleRoot(forExecutablePath: executable) != nil,
              let launch = processArgsAndEnv(pid),
              AgentCompanion.environmentIsClean(launch.env, runtimeVariables: false) else {
            AppLogWarn("[AgentCDP] \(channel.appIdentifier) (pid \(pid)) is not running as "
                       + "its app's main executable with a clean environment; not admitting it "
                       + "as \(companion.displayName)")
            return nil
        }
        return AgentIdentity(
            key: companion.key,
            displayName: companion.displayName,
            teamId: FileSystemUtils.teamId,
            signingId: channel.appIdentifier,
            verified: true,
            executablePath: executable,
            pid: pid,
            firstParty: false,
            companion: companion)
    }

    /// The code requirement for one companion signing identifier — the
    /// first-party requirement narrowed to that identifier. Compiled once for
    /// every helper and app identifier in the table.
    static func companionRequirementText(identifier: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(FileSystemUtils.teamId)\""
            + " and identifier \"\(identifier)\""
    }

    #if ATHENA_CANARY_TRIAL
    /// Apply the channel signing requirement before installing or opening the companion.
    static func verifiesCompanion(at url: URL, identifier: String) -> Bool {
        var code: SecStaticCode?
        guard let requirement = companionRequirements[identifier],
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func verifiesRunningCompanion(pid: pid_t, identifier: String) -> Bool {
        satisfies(companionRequirements[identifier], guestAttributes: [kSecGuestAttributePid: pid])
    }
    #endif

    private static let companionRequirements: [String: SecRequirement] = {
        var requirements: [String: SecRequirement] = [:]
        let identifiers = AgentCompanion.all.flatMap(\.channels)
            .flatMap { [$0.helperIdentifier, $0.appIdentifier] }
        for identifier in identifiers {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(
                    companionRequirementText(identifier: identifier) as CFString,
                    [], &requirement) == errSecSuccess,
                  let requirement else {
                AppLogError("[AgentCDP] could not compile the companion requirement for \(identifier)")
                continue
            }
            requirements[identifier] = requirement
        }
        return requirements
    }()

    /// The process macOS holds responsible for `pid`: the app that spawned it
    /// (and everything it spawns in turn) unless a spawn disclaimed it. Set by
    /// the kernel at spawn, so the process cannot change it afterwards. The
    /// call is resolved at runtime; nil when it is unavailable or the process
    /// is gone, which fails the companion pass closed.
    private static func responsibleProcess(of pid: pid_t) -> pid_t? {
        guard let lookup = responsibilityLookup else { return nil }
        let responsible = lookup(pid)
        return responsible > 0 ? responsible : nil
    }

    private typealias ResponsibilityLookup = @convention(c) (pid_t) -> pid_t

    private static let responsibilityLookup: ResponsibilityLookup? = {
        // RTLD_DEFAULT ((void *)-2): search every image already loaded. The
        // call lives in libquarantine, which libSystem re-exports.
        let everyLoadedImage = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(everyLoadedImage,
                                 "responsibility_get_pid_responsible_for_pid") else {
            AppLogError("[AgentCDP] responsibility_get_pid_responsible_for_pid is unavailable")
            return nil
        }
        return unsafeBitCast(symbol, to: ResponsibilityLookup.self)
    }()

    /// The `.app` bundle an app's main executable belongs to, symlinks
    /// resolved, or nil when `path` is not an app's main executable.
    /// Internal for unit coverage.
    static func appBundleRoot(forExecutablePath path: String) -> String? {
        guard let range = path.range(of: ".app/Contents/MacOS/", options: .backwards) else {
            return nil
        }
        return canonicalPath(String(path[..<range.lowerBound]) + ".app")
    }

    /// True when `path` is inside the running browser's own app bundle.
    private static func isInsideRunningAppBundle(_ path: String) -> Bool {
        guard let root = canonicalPath(Bundle.main.bundleURL.path),
              let candidate = canonicalPath(path) else {
            return false
        }
        return candidate.hasPrefix(root + "/")
    }

    /// Symlink-resolved absolute path, so the two spellings the kernel hands
    /// back for one file ("/tmp/…" and "/private/tmp/…", which a build under
    /// the temporary directory produces routinely) compare equal.
    private static func canonicalPath(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Peer credentials as an audit token, which names the process on the
    /// other end of `socketFD` unambiguously. `LOCAL_PEERPID` gives only a pid,
    /// and a pid can be recycled onto an unrelated process between reading it
    /// and checking its signature.
    private static func peerAuditToken(socketFD: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        let rc = withUnsafeMutablePointer(to: &token) {
            getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERTOKEN, $0, &len)
        }
        guard rc == 0, len == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return token
    }

    /// Whether a process is Phi's own code. `guestAttributes` locates the
    /// running process (an audit token where we have one, else a pid); `pid`
    /// is only for the fallback below. `requirement` defaults to "any Phi
    /// code"; the companion pass narrows it to one signing identifier.
    private static func isFirstPartyCode(guestAttributes: [CFString: Any],
                                         pid: pid_t,
                                         requirement: SecRequirement? = firstPartyRequirement) -> Bool {
        if satisfies(requirement, guestAttributes: guestAttributes) { return true }
        // The running process can be unreadable because its executable was
        // replaced on disk since it launched — routine during development,
        // where a rebuild unlinks the binary that a long-lived Sentinel is
        // still running from and the dynamic query then fails with ENOENT.
        // Fall back to the exec path the kernel recorded, which the process
        // itself cannot rewrite: it still takes a Phi-signed binary to have
        // been launched from one. What lapses is only the assurance that the
        // copy on disk is the code the process is running.
        //
        // That lapse is why the fallback is bounded to our own bundle. The
        // kernel records the PATH, but the FILE at it can be replaced
        // afterwards, and the dynamic check fails with exactly that ("the code
        // on disk does not match what is running") — so without the bound, a
        // process running anything at all could exec from a directory it
        // controls, drop our signed binary there, and satisfy a check its
        // running code never passed. Inside the app bundle the same move takes
        // write access to the installed app, which is a different threat than
        // the one this pass defends against.
        guard let path = recordedExecutablePath(pid),
              isInsideRunningAppBundle(path) else { return false }
        var staticCode: SecStaticCode?
        guard let requirement,
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL,
                                          [], &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }
        return SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess
    }

    private static func satisfies(_ requirement: SecRequirement?,
                                  guestAttributes: [CFString: Any]) -> Bool {
        guard let requirement else { return false }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(
                nil, guestAttributes as CFDictionary, [], &code) == errSecSuccess,
              let code else {
            return false
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Valid signature, Apple-issued chain, Phi's team. `anchor apple generic`
    /// is what makes the team identifier mean anything: without it a
    /// self-signed certificate carrying "87DQ3HMK5G" in its OU would satisfy
    /// the check.
    private static let firstPartyRequirement: SecRequirement? = {
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(FileSystemUtils.teamId)\"" as CFString
        guard SecRequirementCreateWithString(text, [], &requirement) == errSecSuccess else {
            AppLogError("[AgentCDP] could not compile the first-party code requirement")
            return nil
        }
        return requirement
    }()

    /// Identity of an arbitrary same-user process — the socket peer, or a
    /// pid the peer claims to act for (`claimed`).
    private static func resolve(pid peerPID: pid_t, claimed: Bool = false) -> AgentIdentity? {
        let responsible = responsiblePID(startingAt: peerPID)
        let path = executablePath(responsible) ?? "pid-\(responsible)"
        let exeName = (path as NSString).lastPathComponent
        // A script-run agent is named by the interpreter that runs it, found
        // between the peer and the responsible process: a bare interpreter
        // agent (responsible falls back to the peer, whose ad-hoc id like
        // "node-<cdhash>" is meaningless), or a script CLI under a terminal
        // (hermes is `python3.11 …/venv/bin/hermes` under Terminal.app —
        // naming the terminal would tell the user nothing). The walk stops
        // below a real responsible process, so a signed agent app above the
        // peer is never overridden by its own helper scripts.
        let responsibleIsInterpreter = isScriptInterpreterName(exeName)
        if let scripted = scriptIdentity(
                startingAt: peerPID,
                stopBefore: responsibleIsInterpreter ? nil : responsible) {
            return scripted
        }
        // Pi running under a launcher (herdr, tmux, a supervisor daemon) the
        // responsible-process walk stops on, masking pi behind the launcher's
        // identity. Recover pi SPECIFICALLY from its self-brand, so this can
        // only ever yield pi — never override another agent's signed grant.
        if let pi = piIdentity(startingAt: peerPID, claimed: claimed) {
            return pi
        }
        // Phi's own signed code, reached here only by failing the first-party
        // check above. Naming it from its signature would name the browser
        // itself and key a grant to a bare interpreter, so it is refused rather
        // than presented (see AgentIdentity.unresolvedOwnCode). Checked last,
        // so a nameable script or a pi session running on our runtime still
        // resolves to what it actually is — with one exception the walk above
        // handles itself: the phi-agent bundle, which is Phi whatever runs it,
        // and which `interpreterIdentity` therefore refuses before it can be
        // named as a script.
        if isFirstPartyCode(guestAttributes: [kSecGuestAttributePid: responsible],
                            pid: responsible) {
            return .unresolvedOwnCode(executablePath: path)
        }
        return signingIdentity(pid: responsible, executablePath: path)
    }

    /// Pi identity when this connection belongs to a pi coding-agent session
    /// masked by a non-passthrough launcher, else nil. Pi self-identifies two
    /// ways, and which is visible depends on the process being resolved:
    ///   • It exports PI_CODING_AGENT=true, then spawns its tools — so every
    ///     child that connects (the mirror heredoc, the tool shell, the
    ///     detached daemon) inherits the marker at exec. But pi's OWN environ
    ///     snapshot lacks it: pi sets it at runtime, after exec, and
    ///     KERN_PROCARGS2 reflects only the exec-time environment. So the
    ///     marker proves a pi session from the CONNECTING PEER, never from pi.
    ///   • It rewrites argv[0] to its app name ("pi"), visible on the pi
    ///     process itself — how we locate pi in the ancestry, and how we accept
    ///     a detached daemon's claim of pi's pid (`claimed`, its own environ
    ///     carrying the marker but out of reach behind the pid).
    /// Requiring the "pi" brand on the located process keeps an unrelated
    /// process that merely inherited the marker from being taken for pi.
    private static func piIdentity(startingAt peerPID: pid_t,
                                   claimed: Bool) -> AgentIdentity? {
        guard let piPid = piBrandedAncestor(startingAt: peerPID),
              environHasPiMarker(peerPID) || (claimed && piPid == peerPID) else {
            return nil
        }
        return unsignedIdentity(name: "pi", path: "pi",
                                exe: executablePath(piPid) ?? "pi", pid: piPid)
    }

    /// The nearest ancestor (from the peer up) that is a pi process — a script
    /// interpreter branded argv[0]=="pi" — or nil.
    private static func piBrandedAncestor(startingAt peerPID: pid_t) -> pid_t? {
        var pid = peerPID
        var guardCount = 0
        while pid > 1 && guardCount < 32 {
            guardCount += 1
            if isPiBranded(pid) { return pid }
            guard let parent = parentPID(pid), parent != pid else { break }
            pid = parent
        }
        return nil
    }

    /// Walks the ancestry for the nearest interpreter that identifies a real
    /// agent — by a custom `argv[0]` (an agent that runs `node` but renames
    /// itself "pi"), the script it runs, or the module it runs (`python -m
    /// hermes_cli.main`) — skipping this skill's own plumbing. So a
    /// `node`-based agent shows as "pi" rather than "node". `stopBefore`
    /// bounds the walk below the responsible process (exclusive), keeping a
    /// launcher's or a signed agent app's own scripts out of consideration;
    /// nil walks the full ancestry — the bare-interpreter fallback, where a
    /// walk finding only the skill's own scripts (a detached mirror daemon
    /// whose spawning session's ancestry is gone) identifies the skill
    /// itself, stably keyed by its directory, rather than the interpreter's
    /// meaningless ad-hoc id. Returns nil when nothing better is found.
    private static func scriptIdentity(startingAt peerPID: pid_t,
                                       stopBefore boundary: pid_t? = nil) -> AgentIdentity? {
        var pid = peerPID
        var guardCount = 0
        var ownPlumbingExe: String?
        while pid > 1 && guardCount < 32 {
            guardCount += 1
            if let boundary, pid == boundary { break }
            if let exe = executablePath(pid),
               isScriptInterpreterName((exe as NSString).lastPathComponent),
               let argv = processArgv(pid) {
                if let identity = interpreterIdentity(argv: argv, exe: exe, pid: pid) {
                    return identity
                }
                if ownPlumbingExe == nil, isOwnPlumbing(argv: argv) {
                    ownPlumbingExe = exe
                }
            }
            guard let parent = parentPID(pid), parent != pid else { break }
            pid = parent
        }
        // Below a real responsible process, the launcher above is the better
        // identity than the skill's own plumbing.
        guard boundary == nil, let ownPlumbingExe else { return nil }
        // Nothing but our own scripts, all the way up: the walk did not find
        // an agent, so it says that rather than naming the scripts as one
        // (see AgentIdentity.unresolvedOwnPlumbing).
        return .unresolvedOwnPlumbing(executablePath: ownPlumbingExe)
    }

    /// Identity of one interpreter process: prefers a custom `argv[0]` the
    /// agent branded itself with (e.g. Pi launches `node` with argv[0]="pi"),
    /// else the script file it runs, else the module it runs. Returns nil for
    /// a plain interpreter or this skill's own plumbing, so the walk keeps
    /// looking upward.
    ///
    /// The one interpreter it refuses to name is Phi's own agent runtime: our
    /// signed `node` running the phi-agent bundle. That process reaches the
    /// walk only by failing the first-party pass (`firstPartyAgent`), which
    /// in the field means its `runner` died and left it orphaned under
    /// launchd. Named by its script it would prompt as an "unsigned"
    /// `phi-agent.bundle` — the browser asking the user to approve Phi to
    /// Phi — and an "Always Allow" would be keyed to a version-stamped path
    /// that admits nothing after the next update. So it resolves to
    /// `unresolvedOwnCode` right here, whatever sits above it, and the
    /// listener refuses it without a prompt. Every other script on our
    /// runtime is still named as what it is (a pi session, a dev checkout).
    private static func interpreterIdentity(argv: [String], exe: String,
                                            pid: pid_t) -> AgentIdentity? {
        guard let arg0 = argv.first else { return nil }
        if isOwnPlumbing(argv: argv) { return nil }
        if runsPhiAgentBundle(argv: argv),
           isFirstPartyCode(guestAttributes: [kSecGuestAttributePid: pid], pid: pid) {
            return .unresolvedOwnCode(executablePath: exe)
        }
        let interpreterName = (exe as NSString).lastPathComponent
        let arg0Name = (arg0 as NSString).lastPathComponent
        // (1) Custom argv[0] branding: a bare name (not a path) that isn't the
        //     interpreter's own — the agent's self-declared identity.
        if !arg0.contains("/"), !arg0Name.isEmpty, arg0Name != interpreterName,
           !isScriptInterpreterName(arg0Name) {
            return unsignedIdentity(name: arg0Name, path: arg0Name, exe: exe, pid: pid)
        }
        // (2) Otherwise the script it runs.
        if let script = scriptArgument(in: argv) {
            return unsignedIdentity(
                name: deriveAgentName(fromPath: script), path: script, exe: exe, pid: pid)
        }
        // (3) Otherwise a python-style module run (`python -m hermes_cli.main`,
        //     the hermes gateway) — no script file on disk to name it by.
        if let module = moduleArgument(in: argv) {
            let name = moduleAgentName(module)
            return unsignedIdentity(name: name, path: name, exe: exe, pid: pid)
        }
        return nil
    }

    /// The module of a `python -m <module>` invocation: `-m`'s value, but
    /// only when no positional (script/command) argument precedes it.
    private static func moduleArgument(in argv: [String]) -> String? {
        var expectModule = false
        for arg in argv.dropFirst() {
            if expectModule { return arg.isEmpty ? nil : arg }
            if arg == "-m" { expectModule = true; continue }
            if arg.hasPrefix("-") { continue }
            return nil
        }
        return nil
    }

    /// A readable agent name from a module path: the top package, shorn of a
    /// CLI-wrapper suffix. "hermes_cli.main" → "hermes".
    private static func moduleAgentName(_ module: String) -> String {
        var name = module.split(separator: ".").first.map(String.init) ?? module
        for suffix in ["_cli", "-cli", "_agent", "-agent"]
        where name.hasSuffix(suffix) && name.count > suffix.count {
            name = String(name.dropLast(suffix.count))
            break
        }
        return name
    }

    /// This skill's own plumbing is never presented as the agent. The heredoc
    /// runner is recognized by the script it runs; the mirror-tailer daemon
    /// by its argv[0] brand — its `process.title` rewrite overwrites the argv
    /// block, so the script path is unreadable for it.
    private static func isOwnPlumbing(argv: [String]) -> Bool {
        if let arg0 = argv.first,
           ownBrandNames.contains((arg0 as NSString).lastPathComponent) {
            return true
        }
        if let script = scriptArgument(in: argv) { return isOwnRunner(script) }
        return false
    }

    /// argv[0] brands used by the skill's own daemons (see mirror-tailer.mjs)
    /// and the phibrowser CLI (a thin command surface over the same helper
    /// lib — like the heredoc runner, it acts for whoever drives it).
    private static let ownBrandNames: Set<String> = [
        "phi-mirror-tailer", "phibrowser-cli",
    ]

    /// The script an interpreter runs: its first existing non-flag argument,
    /// else the first one that still reads as a path to a script.
    ///
    /// Existing on disk is the reliable signal and stays the first choice, but
    /// it cannot be a requirement. Sentinel's updater renames the live install
    /// directory out from under running components before swapping the new one
    /// in, and prunes old versions behind them, so a long-lived agent's argv
    /// routinely names a path that is gone. Insisting the file be there made
    /// such an agent unnameable, and an unnameable script-run agent falls all
    /// the way through to the signature of the interpreter running it — which
    /// is how a stale `phi-agent.bundle` came to introduce itself as "Phi".
    private static func scriptArgument(in argv: [String]) -> String? {
        var vanished: String?
        for arg in argv.dropFirst() {
            if arg.hasPrefix("-") { continue }
            if FileManager.default.fileExists(atPath: arg) { return arg }
            if vanished == nil, looksLikeScriptPath(arg) { vanished = arg }
        }
        return vanished
    }

    /// Whether an argument reads as the path of a script file. Only consulted
    /// for arguments that are NOT on disk, where there is nothing left to check
    /// but the shape of the string — so it has to be strict enough that a
    /// flag's value is not mistaken for a vanished script. `node -e "…"` is the
    /// case that matters: its inline program is a positional argument by the
    /// time it is seen here, and naming an agent after a fragment of source
    /// would be worse than not naming it.
    private static func looksLikeScriptPath(_ argument: String) -> Bool {
        guard !argument.isEmpty else { return false }
        // A script extension is enough on its own, spaces in the path included.
        if scriptFileExtensions.contains((argument as NSString).pathExtension.lowercased()) {
            return true
        }
        // Otherwise only directory structure says "path", and inline source can
        // contain slashes too — so anything carrying whitespace is left alone.
        return argument.contains("/")
            && argument.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    /// Extensions that name a script file rather than a flag's value. `bundle`
    /// covers the browser's own packaged runtimes (`pi-agent.bundle`), which
    /// are the ones the updater strands most often.
    private static let scriptFileExtensions: Set<String> = [
        "js", "mjs", "cjs", "ts", "mts", "cts", "py", "rb", "pl", "php", "bundle",
    ]

    private static func unsignedIdentity(name: String, path: String,
                                         exe: String, pid: pid_t?) -> AgentIdentity {
        AgentIdentity(key: "unsigned:\(path)", displayName: name,
                      teamId: nil, verified: false, executablePath: exe, pid: pid)
    }

    /// This skill's own plumbing (heredoc runner, mirror-tailer daemon) —
    /// skipped when walking for the agent so we identify the launcher above
    /// it, not our own scripts. Matches both the installed skill directory
    /// ("phi-browser") and a repo checkout ("phi-browser-skill"), which Node
    /// exposes via realpath when the install is a symlink.
    private static func isOwnRunner(_ scriptPath: String) -> Bool {
        scriptPath.contains("/phi-browser/scripts/")
            || scriptPath.contains("/phi-browser-skill/scripts/")
    }

    /// A readable agent name from a script/executable path: the npm package
    /// name when under `node_modules`, else a meaningful file stem, else the
    /// nearest meaningful parent directory. `.../pi/cli.js` → "pi".
    static func deriveAgentName(fromPath path: String) -> String {
        if let r = path.range(of: "/node_modules/") {
            let comps = path[r.upperBound...].split(separator: "/").map(String.init)
            if let first = comps.first {
                if first.hasPrefix("@"), comps.count >= 2 { return comps[1] }
                return first
            }
        }
        let generic: Set<String> = [
            "cli", "index", "main", "bin", "dist", "build", "src", "lib",
            "run", "start", "runner", "server", "app", "out", "node_modules",
        ]
        let base = (path as NSString).lastPathComponent
        let stem = (base as NSString).deletingPathExtension
        if !stem.isEmpty, !generic.contains(stem.lowercased()) { return stem }
        var dir = (path as NSString).deletingLastPathComponent
        for _ in 0..<5 {
            let comp = (dir as NSString).lastPathComponent
            if comp.isEmpty { break }
            let bare = comp.hasPrefix(".") ? String(comp.dropFirst()) : comp
            if !bare.isEmpty, !generic.contains(bare.lowercased()) { return bare }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return stem.isEmpty ? base : stem
    }

    /// A process's argv (see processArgsAndEnv).
    private static func processArgv(_ pid: pid_t) -> [String]? {
        processArgsAndEnv(pid)?.argv
    }

    /// The executable path the kernel recorded for `pid` when it exec'd.
    /// Unlike `proc_pidpath` this still answers after the binary is unlinked
    /// or replaced on disk, which is what the first-party fallback needs.
    private static func recordedExecutablePath(_ pid: pid_t) -> String? {
        guard let path = processArgsAndEnv(pid)?.execPath, !path.isEmpty else { return nil }
        return path
    }

    /// True when `pid`'s exec-time environment carries pi's session marker
    /// (`PI_CODING_AGENT=true`). Pi sets it at runtime, so it is ABSENT from
    /// pi's own snapshot but inherited by every child pi spawns — read it from
    /// the connecting peer, not from pi (see piIdentity).
    private static func environHasPiMarker(_ pid: pid_t) -> Bool {
        processArgsAndEnv(pid)?.env.contains("PI_CODING_AGENT=true") ?? false
    }

    /// True when `pid` is a pi process: a script interpreter that rewrote its
    /// argv[0] to the bare name "pi" (pi's `process.title = APP_NAME`, whose
    /// default is "pi"). The brand is visible on pi itself, so this identifies
    /// the pi pid a detached daemon claims, where the env marker is not (see
    /// piIdentity).
    private static func isPiBranded(_ pid: pid_t) -> Bool {
        guard let exe = executablePath(pid),
              isScriptInterpreterName((exe as NSString).lastPathComponent),
              let arg0 = processArgsAndEnv(pid)?.argv.first,
              !arg0.contains("/") else { return false }
        return (arg0 as NSString).lastPathComponent == "pi"
    }

    /// A process's argv and environment via `KERN_PROCARGS2` (same-uid
    /// processes only, which the ancestry always is). Layout: Int32 argc,
    /// exec_path, null padding, argc null-terminated argv strings, then the
    /// null-terminated environment strings ("KEY=VALUE"). The environment is
    /// the EXEC-time one: a variable a process sets on itself after exec is
    /// absent, but everything it inherited (and hands to its children) is
    /// present. Nil when unreadable — a process that exited, or a sandboxed
    /// peer whose seatbelt denies the sysctl.
    private static func processArgsAndEnv(_ pid: pid_t)
        -> (execPath: String, argv: [String], env: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 4 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        var argc: Int32 = 0
        withUnsafeMutableBytes(of: &argc) { dst in
            buffer.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[0..<4]))
            }
        }
        var pos = MemoryLayout<Int32>.size
        func nextString() -> String? {
            guard pos < size else { return nil }
            let start = pos
            while pos < size && buffer[pos] != 0 { pos += 1 }
            let s = String(decoding: buffer[start..<pos], as: UTF8.self)
            pos += 1  // skip the null terminator
            return s
        }
        let execPath = nextString() ?? ""
        while pos < size && buffer[pos] == 0 { pos += 1 } // padding before argv[0]
        var args: [String] = []
        for _ in 0..<Int(argc) {
            guard let s = nextString() else { break }
            args.append(s)
        }
        var env: [String] = []
        while let s = nextString() {
            if !s.isEmpty { env.append(s) }
        }
        return (execPath, args, env)
    }

    /// True when the socket peer runs under the same uid as this process. The
    /// coarse gate that keeps other local users out before any consent logic.
    static func peerIsSameUser(socketFD: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(socketFD, &uid, &gid) == 0 else { return false }
        return uid == getuid()
    }

    /// Stable for one launch of the resolved driving agent, including when
    /// several short-lived/sandboxed helper processes connect on its behalf.
    /// The start timestamp prevents a recycled pid from inheriting the prior
    /// agent session's task principal.
    static func processSessionAnchor(for identity: AgentIdentity) -> String? {
        guard let pid = identity.pid else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard rc == size else { return nil }
        return "\(identity.key)|\(pid)|\(info.pbi_start_tvsec)|\(info.pbi_start_tvusec)"
    }

    // MARK: - Consent prompt details

    /// How far up the ancestry the prompt's tree goes. Deep enough for the
    /// shapes agents actually arrive in (agent → shell → terminal → launchd,
    /// or an editor's helper stack) without letting a pathological chain push
    /// the alert past the height it scrolls at.
    private static let maxTreeDepth = 10

    /// The command line and launch chain behind `identity`, for the consent
    /// prompt's "Details" disclosure — or nil when there is nothing to show.
    ///
    /// Read at prompt time rather than at resolve time: the peer is blocked on
    /// the answer, so its ancestry is still live, and the many connections an
    /// agent makes per task would otherwise each pay for a walk nobody looks
    /// at. Runs synchronous sysctls — call it off the main thread.
    ///
    /// Everything here is best effort. A process that exits mid-walk, or one
    /// whose argv the kernel won't hand over, drops to its executable path
    /// rather than dropping the whole disclosure: a partial chain still tells
    /// the user more than "unsigned" alone.
    static func processDetails(for identity: AgentIdentity) -> AgentProcessDetails? {
        guard let agentPID = identity.pid else {
            // No live process behind the identity (the skill's own plumbing,
            // or a peer that has gone). The executable is all that is left,
            // and an empty path is not worth a disclosure row.
            guard !identity.executablePath.isEmpty else { return nil }
            return AgentProcessDetails(command: identity.executablePath,
                                       executablePath: identity.executablePath,
                                       tree: [])
        }

        var chain: [AgentProcessNode] = []
        var pid = agentPID
        var guardCount = 0
        while pid > 0 && guardCount < maxTreeDepth {
            guardCount += 1
            chain.append(processNode(pid, agentIdentity: pid == agentPID ? identity : nil))
            guard let parent = parentPID(pid), parent != pid else { break }
            pid = parent
        }

        let agentCommand = chain.first?.command
            ?? (identity.executablePath.isEmpty ? nil : identity.executablePath)
        guard let agentCommand else { return nil }
        return AgentProcessDetails(
            command: agentCommand,
            executablePath: executablePath(agentPID) ?? identity.executablePath,
            // Walked from the agent upward; shown from the top down.
            tree: chain.reversed())
    }

    /// One row of the tree. Named by `argv[0]` when the process branded itself
    /// with a bare name (how pi and other agents present themselves, and the
    /// same signal the identity walk trusts), else by its executable.
    ///
    /// `agentIdentity` is non-nil for the one row that IS the agent, and is
    /// the identity already resolved for it — which is better than what a
    /// signature check on that pid alone would say, since the resolve walk
    /// names a script-run agent by its script rather than by its interpreter's
    /// meaningless ad-hoc id. Every other row is identified from its signature
    /// here, and pays a `SecCode` check for it; that cost is why this runs on
    /// the about-to-prompt path and not per connection.
    private static func processNode(_ pid: pid_t,
                                    agentIdentity: AgentIdentity?) -> AgentProcessNode {
        let exe = executablePath(pid) ?? recordedExecutablePath(pid)
        let exeName = exe.map { ($0 as NSString).lastPathComponent }
        let argv = processArgv(pid)
        var name = exeName ?? "pid \(pid)"
        if let arg0 = argv?.first, !arg0.contains("/"), !arg0.isEmpty {
            name = arg0
        }
        let command = argv.map(commandLine(from:)).flatMap { $0.isEmpty ? nil : $0 }
            ?? exe
            ?? NSLocalizedString("agentControl.connectionApproval.details.commandUnavailable", value: "(command unavailable)", comment: "CDP consent - shown in the details disclosure when a process's command line cannot be read")
        return AgentProcessNode(
            pid: pid,
            name: name,
            command: command,
            isAgent: agentIdentity != nil,
            identity: agentIdentity ?? exe.map { signingIdentity(pid: pid, executablePath: $0) })
    }

    /// Every identity this connection could be decided by, most specific
    /// first: the agent that asked, then the processes that launched it,
    /// nearest first.
    ///
    /// The list exists because the prompt lets the user answer about an
    /// ancestor instead of the agent — the useful move when the agent is an
    /// unsigned script and the signed app above it is the thing they actually
    /// recognise. An answer recorded that way is only worth anything if the
    /// next connection finds it, which is what `AgentCDPListener` walks this
    /// list to do.
    ///
    /// Deduped by key, keeping the most specific occurrence: an agent whose
    /// signature matches its launcher's is one decision, not two.
    /// Non-selectable rows are left out — a grant can never be recorded under
    /// one, so matching against it could only ever surprise.
    static func decisionCandidates(for identity: AgentIdentity,
                                   details: AgentProcessDetails?) -> [AgentIdentity] {
        var seen = Set([identity.key])
        var candidates = [identity]
        // The tree is stored oldest-first for drawing; specificity runs the
        // other way.
        for node in (details?.tree ?? []).reversed() {
            guard node.isSelectableSubject, let nodeIdentity = node.identity,
                  seen.insert(nodeIdentity.key).inserted else {
                continue
            }
            candidates.append(nodeIdentity)
        }
        return candidates
    }

    /// argv rendered as a copyable one-liner. Arguments carrying whitespace are
    /// quoted, so a single path with a space in it doesn't read as two
    /// arguments — the detail that decides whether a command looks right.
    /// Internal for unit coverage.
    static func commandLine(from argv: [String]) -> String {
        argv.map { argument in
            guard argument.rangeOfCharacter(from: .whitespacesAndNewlines) != nil else {
                return argument
            }
            return "\"\(argument.replacingOccurrences(of: "\"", with: "\\\""))\""
        }
        .joined(separator: " ")
    }

    // MARK: - Peer credentials

    private static func peerProcessID(socketFD: Int32) -> pid_t? {
        var pid: pid_t = -1
        var len = socklen_t(MemoryLayout<pid_t>.size)
        let rc = getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERPID, &pid, &len)
        guard rc == 0, pid > 0 else { return nil }
        return pid
    }

    // MARK: - Ancestry walk

    /// The responsible process is the nearest ancestor (starting at the peer)
    /// that is either a signed `.app` bundle or a non-interpreter binary — the
    /// launcher (agent CLI, its app, or the terminal running it), not the
    /// `node`/shell plumbing in between. An Electron/Chromium helper bundle
    /// nested inside another app is plumbing too — passed through to the
    /// outer app, and used only as the fallback when no real launcher sits
    /// above it (an orphaned helper). Falls back to the peer itself.
    private static func responsiblePID(startingAt peerPID: pid_t) -> pid_t {
        var pid = peerPID
        var guardCount = 0
        var helperFallback: pid_t?
        while pid > 1 && guardCount < 32 {
            guardCount += 1
            let path = executablePath(pid)
            if isResponsible(pid: pid, executablePath: path) {
                return pid
            }
            if helperFallback == nil, let path, isNestedHelperBundle(path) {
                helperFallback = pid
            }
            guard let parent = parentPID(pid), parent != pid else { break }
            pid = parent
        }
        return helperFallback ?? peerPID
    }

    private static func isResponsible(pid: pid_t, executablePath path: String?) -> Bool {
        guard let path else { return false }
        // A helper bundle nested inside another app hosts that app's work —
        // and Electron builds often leave it generically signed (Cursor's
        // plugin helper is literally "com.github.Electron.helper"). The outer
        // app is the identity.
        if isNestedHelperBundle(path) { return false }
        // A signed application bundle is a strong, verifiable identity.
        if path.contains(".app/Contents/MacOS/") { return true }
        let name = (path as NSString).lastPathComponent
        return !isPassthroughName(name)
    }

    /// True for an executable whose bundle is nested inside another app
    /// bundle (…/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/
    /// Contents/MacOS/…) — the Electron/Chromium helper-process shape.
    private static func isNestedHelperBundle(_ path: String) -> Bool {
        guard let outer = path.range(of: ".app/Contents/") else { return false }
        return path[outer.upperBound...].contains(".app/Contents/MacOS/")
    }

    private static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        if rc == size { return pid_t(info.pbi_ppid) }
        // proc_pidinfo is denied (EPERM) for another user's process — notably
        // the setuid-root `login` that sits above every Terminal tab, which
        // would end the walk before the terminal application is reached and
        // misresolve a terminal-run CLI. The kernel process table via sysctl
        // is world-readable (it is what `ps` uses), so fall back to it.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var kpSize = MemoryLayout<kinfo_proc>.stride
        let ok = withUnsafeMutablePointer(to: &kp) { kpPtr in
            sysctl(&mib, 4, kpPtr, &kpSize, nil, 0)
        }
        guard ok == 0, kpSize > 0 else { return nil }
        return kp.kp_eproc.e_ppid
    }

    /// Effective uid of a process, nil when it can't be read (process gone).
    private static func processUID(_ pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard rc == size else { return nil }
        return uid_t(info.pbi_uid)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: - Code signature

    private static func signingIdentity(pid: pid_t,
                                        executablePath path: String) -> AgentIdentity {
        // Prompts show the app's user-facing bundle name when there is one:
        // signing identifiers of modern app builds are often opaque ids the
        // user would not recognize (Cursor's is "com.todesktop.230313…"), and
        // for a helper-bundle fallback the OUTERMOST bundle is the product
        // ("Cursor", not "Cursor Helper (Plugin)"). Grant keys stay on the
        // signature, which is the stable, verifiable part.
        let bundleName = appBundleName(forExecutablePath: path)
        let fallbackName = bundleName ?? (path as NSString).lastPathComponent
        let unsigned = AgentIdentity(
            key: "unsigned:\(path)",
            displayName: fallbackName,
            teamId: nil,
            verified: false,
            executablePath: path,
            pid: pid)

        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else {
            return unsigned
        }
        // Reject an invalid/broken signature; an unsigned-but-running binary
        // also lands here and is reported as unsigned.
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess else {
            return unsigned
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return unsigned
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return unsigned
        }

        // An ad-hoc signature attests nothing: any locally built binary
        // carries one (linker-signed), and uv-managed pythons even share the
        // literal identifier "-" — presenting that as a verified name would
        // both mislead the prompt and key one agent's remembered grant to
        // every other ad-hoc binary. Report it as unsigned instead, keyed by
        // executable path.
        if let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value,
           SecCodeSignatureFlags(rawValue: flags).contains(.adhoc) {
            return unsigned
        }
        let signingId = (info[kSecCodeInfoIdentifier as String] as? String)
            .flatMap { $0 == "-" ? nil : $0 }
        let teamId = info[kSecCodeInfoTeamIdentifier as String] as? String
        let key: String
        if let teamId, !teamId.isEmpty, let signingId, !signingId.isEmpty {
            key = "\(teamId):\(signingId)"
        } else if let signingId, !signingId.isEmpty {
            key = "signed:\(signingId)"
        } else {
            return unsigned
        }
        return AgentIdentity(
            key: key,
            displayName: bundleName
                ?? signedBinaryName(signingId: signingId, teamId: teamId, path: path)
                ?? fallbackName,
            teamId: teamId,
            signingId: signingId,
            verified: true,
            executablePath: path,
            pid: pid)
    }

    /// Signed agents that are bare binaries with a signing identifier that
    /// names nothing the user would recognize. Keyed by "teamId:signingId" —
    /// the same key a grant is remembered under, so this can never rename an
    /// agent signed by anyone else. Names only; nothing here decides access.
    private static let knownSignedAgentNames: [String: String] = [
        // Google's Antigravity CLI (`agy`) is signed simply "cli".
        "EQHXZ8M8AV:cli": "Antigravity",
    ]

    /// Signing identifiers that say what KIND of thing a binary is, not which
    /// one: shown on their own, the prompt reads "“cli” wants to control…".
    private static let genericSigningIds: Set<String> = [
        "cli", "app", "main", "bin", "agent", "index", "server", "tool",
    ]

    /// The name for a verified bare binary (no app bundle): a known product
    /// name for its signature, else its signing identifier unless that is a
    /// generic word — then the friendlier name its path offers ("agy" for
    /// ~/.local/bin/agy), which is at least what the user typed to launch it.
    static func signedBinaryName(signingId: String?, teamId: String?,
                                 path: String) -> String? {
        if let teamId, let signingId,
           let known = knownSignedAgentNames["\(teamId):\(signingId)"] {
            return known
        }
        guard let signingId else { return nil }
        if genericSigningIds.contains(signingId.lowercased()) {
            return deriveAgentName(fromPath: path)
        }
        return signingId
    }

    /// The outermost `.app` bundle's user-facing name for an executable
    /// inside one ("Cursor", "Terminal"), nil for a bare binary.
    private static func appBundleName(forExecutablePath path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        let bundlePath = String(path[..<range.lowerBound]) + ".app"
        let info = Bundle(path: bundlePath)?.infoDictionary
        if let name = (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String), !name.isEmpty {
            return name
        }
        let dirName = ((bundlePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension
        return dirName.isEmpty ? nil : dirName
    }
}

extension AgentPeerIdentity {
    // A companion can own arbitrary subprocesses. Narrow the verified
    // launcher relationship to its installed Runner and runtime. The
    // supervisor's live-process response must still match both PIDs.
    struct AthenaDriver {
        let host: pid_t
        let runner: pid_t
        let service: pid_t
        let session: String

        var isLive: Bool {
            parentPID(service) == runner && parentPID(runner) == host &&
                processStamp(service) == session
        }

        func matches(requester: pid_t?, fields: [String: Any]) -> Bool {
            host == requester && runner == fields["runnerPid"] as? pid_t &&
                service == fields["driverPid"] as? pid_t && isLive
        }
    }

    // Called only for an explicit grant from the authenticated parent.
    // Pin the process start time here. At connection time the actual peer
    // still has to prove its audit token, executable, signatures and ancestry.
    static func pinAthenaDriver(host: pid_t, runner: pid_t, driver: pid_t) -> AthenaDriver? {
        guard host > 1, runner > 1, driver > 1, let stamp = processStamp(driver) else { return nil }
        let pin = AthenaDriver(host: host, runner: runner, service: driver, session: stamp)
        return pin.isLive ? pin : nil
    }

    // macOS can attribute a supervised service to a launcher other than
    // Athena. The isolated browser instead knows its authenticated parent
    // and the exact Runner/service pair that parent explicitly granted.
    static func verifiedPinnedDriver(socketFD: Int32, pin: AthenaDriver) -> AgentIdentity? {
        let companion = AgentCompanion.folio
        guard pin.host == getppid(), pin.isLive, let token = peerAuditToken(socketFD: socketFD),
              pid_t(bitPattern: token.val.5) == pin.service,
              let channel = companion.acceptedChannels.first(where: {
                  $0.appIdentifier == "com.phibrowser.canary.athena" || $0.appIdentifier == "com.phibrowser.athena"
              }),
              let host = companionApp(companion, channel: channel, pid: pin.host),
              let launch = processArgsAndEnv(pin.service),
              AgentCompanion.environmentIsClean(launch.env, runtimeVariables: true) else { return nil }
        let identity = AgentIdentity(key: companion.agentKey, displayName: companion.displayName,
                                     teamId: FileSystemUtils.teamId, signingId: channel.appIdentifier,
                                     verified: true, executablePath: host.executablePath, pid: pin.host,
                                     firstParty: false, companion: nil, companionLauncher: companion)
        guard let verified = verifiedAthenaDriver(socketFD: socketFD, peer: identity),
              verified.host == pin.host, verified.runner == pin.runner, verified.service == pin.service,
              verified.session == pin.session, verified.isLive else { return nil }
        return identity
    }

    static func verifiedAthenaDriver(socketFD: Int32, peer: AgentIdentity) -> AthenaDriver? {
        guard peer.companionLauncher == .folio, let host = peer.pid, let identifier = peer.signingId,
              ["com.phibrowser.athena", "com.phibrowser.canary.athena"].contains(identifier),
              let token = peerAuditToken(socketFD: socketFD),
              let root = appBundleRoot(forExecutablePath: peer.executablePath) else { return nil }
        let service = pid_t(bitPattern: token.val.5)
        let tokenData = withUnsafeBytes(of: token) { Data($0) } as CFData
        guard service > 1, let stamp = processStamp(service), let runner = parentPID(service),
              runner > 1, parentPID(runner) == host, runsPhiAgentBundle(service),
              let nodePath = executablePath(service), let runnerPath = executablePath(runner),
              canonicalPath(nodePath) == root + "/Contents/MacOS/runtime/node/bin/node",
              canonicalPath(runnerPath) == root + "/Contents/MacOS/runner",
              satisfies(companionCodeRequirement("node"), guestAttributes: [kSecGuestAttributeAudit: tokenData]),
              satisfies(companionCodeRequirement("runner"), guestAttributes: [kSecGuestAttributePid: runner]),
              satisfies(companionRequirements[identifier], guestAttributes: [kSecGuestAttributePid: host]),
              processStamp(service) == stamp else { return nil }
        return AthenaDriver(host: host, runner: runner, service: service, session: stamp)
    }

    private static func companionCodeRequirement(_ identifier: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(companionRequirementText(identifier: identifier) as CFString,
                                             [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    private static func processStamp(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return "\(pid)|\(info.pbi_start_tvsec)|\(info.pbi_start_tvusec)"
    }
}
