# Service Broker Extension Boundary

Phi Browser exposes the Sentinel service broker to the packaged Sidecar,
Lexington, and Kensington extensions through a pinned native-extension
boundary. The browser, rather than an extension, discovers the account-scoped
Unix domain socket and negotiates broker limits.

```text
Sidecar request-scoped adapter
  -> chrome.phinomenonPrivate.sendMessageToApp
  -> Phi Browser service-broker extension protocol
  -> account-scoped Sentinel broker UDS
  -> phi-agent
```

Replies use the request-scoped `sendMessageToApp` return value because the existing native-to-extension event is broadcast to every extension context. Authenticated bodies, headers, credentials, stream chunks, and WebSocket frames must never cross that broadcast channel.

## Trust and transport invariants

- Only the exact pinned Sidecar (`fenmfiepnpdlhplemgijlimpbebebljo`),
  Lexington (`pjgdkljlcbjgedgeppodjijjphfcplno`), and Kensington
  (`pjlnhbfabokjejbhmgghmjiaknfhnima`) extension IDs are authorized. These IDs
  derive from the manifest keys shared by internal dev, Canary, and Stable
  deployment variants; the `allowedCanary...` source names are historical, not
  channel-specific identities. Standalone keyless builds, empty/debug/CDP
  senders, differently cased IDs, and all other extensions are rejected before
  transport access.
- Service requests use `/<service>/<upstream-path>`. The native boundary
  consumes one exact known service prefix before validating and forwarding the
  upstream path; lookalike prefixes are rejected. The legacy unprefixed
  phi-agent `/api`, `/v1`, and `/ws` shape remains available only to Sidecar.
- Release-Canary Swift sources must compile with the `NIGHTLY_BUILD` condition. This keeps shared authentication, locks, heartbeats, API endpoints, and Auth0 configuration on Canary-specific accounts and endpoints; a C/Objective-C preprocessor definition alone does not affect Swift `#if` branches.
- Extensions select only an allowed relative request path and method. They cannot supply a socket path, host, port, service name, or extension identity header.
- Phi Browser resolves the account-scoped broker socket from shared authentication state. The preferred `/tmp/phi-sentinel-<hash>/sockets` path is used only when each existing short-path component is a real directory owned by the current uid; otherwise both Sentinel and the browser select `<storage>/state/sockets`. There is no TCP host/port fallback.
- Sentinel reports the transport mode it currently applies to clients (`legacy`, `uds`, or `full_uds`) as an additive `transport_mode` string on the response of the `getComponentExports` IPC the browser already makes; no IPC method is added for it. The browser accepts the field at the response envelope root or inside the exports object, and reads an absent, non-string, or unrecognised value as `uds` — the behaviour of every Sentinel released before the field existed. Removing that one key from the exports object is the single deliberate exception to forwarding exports verbatim: `transport_mode` is a browser-facing routing signal, not a component export, so extensions and `PhiAgentEndpointResolver` never see a bare string among the component-ID objects. Every other entry is forwarded unchanged.
- A successful UDS connect is not proof of broker identity. Before sending a request, credential, or WebSocket handshake byte, the browser requires the peer uid to match its effective uid and validates the `LOCAL_PEERPID` process against the signed `service-broker` code requirement for Team ID `87DQ3HMK5G`. Failure is terminal and never falls back to another transport.
- The browser enforces the broker's negotiated request, response, streaming, and WebSocket limits.
- Chromium keeps the legacy 1 MiB native-message JSON limit for non-broker traffic. `broker.*` envelopes admit exactly `ceil(16 MiB / 3) * 4 + 64 KiB` bytes so a negotiated 16 MiB raw request plus bounded base64/JSON overhead reaches the browser protocol; the Mac layer remains the semantic and decoded-size enforcement point.
- Each HTTP connect/write/response-head sequence, and each WebSocket handshake, send, and close, has one monotonic 30-second I/O budget. The WebSocket receive budget is 30 seconds since the last inbound frame of any kind — data, continuation, ping, or pong — and after 10 seconds of read silence the browser sends its own WebSocket ping, so an idle-but-alive channel stays open while a dead peer is still detected within 30 seconds. The Sentinel broker answers these bridge-side pings itself, so keepalive never depends on the upstream service. Both the receive budget and the ping timer live inside one `receive()` call, so a channel paused by backpressure is not being timed and does not ping: it is by definition a channel whose peer is producing faster than the bridge drains, and the channel idle timer, not the receive budget, bounds how long it may stay paused. Streaming HTTP body reads have no per-read deadline, matching Chromium fetch semantics; they are bounded only by cancellation, EOF, and the channel idle timer. Swift task cancellation closes the UDS descriptor so a stalled peer cannot leave a detached poll/read/write running indefinitely.
- `/broker` is reserved for broker-owned management routes. Only `broker.http.request` admits exact `GET /broker/healthz` with no body and maps it to broker service path `/healthz`. Query suffixes, encoded spellings, path variations, other methods, bodies, streaming attempts, `/broker/version`, and every other extension-supplied `/broker` path are rejected.
- `broker.capabilities` is the explicit bridge handshake. After exact sender
  authorization and payload validation, the browser reads Sentinel's current
  `transport_mode` and answers `unsupported_message` when — and only when — that
  mode is exactly `legacy`; for `uds`, `full_uds`, an absent field, an
  unrecognised value, a failed lookup, or a lookup that outruns its budget it
  returns `protocolVersion: 1` without requiring account auth or Sentinel
  runtime resolution. The mode read carries its own browser-local 500 ms
  budget, well inside the extension's 1_500 ms per-attempt capability probe:
  a hung-but-connectable Sentinel must never stall the handshake until the
  extension's probe ladder gives up, because an exhausted ladder is cached as
  "unsupported" — the opposite of what a failed lookup must mean. The budget
  bounds the answer but not the work — the IPC blocks in `connect`, which no
  socket timeout covers — so two further limits bound the work itself:
  genuinely concurrent handshakes are **coalesced onto one lookup**, and after
  a lookup expires the browser **stops asking Sentinel for 5 seconds** and
  answers from the fallback without starting new IPC. Neither is a cache of the
  mode: the shared lookup is released as it completes, and the first handshake
  after the pause pays for a fresh read, so a `uds` to `legacy` switch still
  converges. This lets newer
  extensions distinguish an older browser from a supported broker before
  selecting a business transport, and lets Sentinel's staged rollout withdraw
  the broker path from every maintained extension at once. The mode is re-read
  on every handshake and is never cached with the negotiated runtime, so a
  `uds` to `legacy` switch converges on the next handshake. The legacy answer is
  recorded as `ServiceBrokerFallbackReason.protocolUnsupported`, whose
  `allowsLoopback` is true; no other transport-mode value permits fallback.

### Transport-mode compatibility

| Sentinel reports | Browser answer to `broker.capabilities` | Extension transport |
| --- | --- | --- |
| `transport_mode` absent (every Sentinel released before the staged rollout) | `protocolVersion: 1` | Native broker, unchanged |
| `transport_mode: "uds"` | `protocolVersion: 1` | Native broker |
| `transport_mode: "full_uds"` | `protocolVersion: 1` | Native broker |
| `transport_mode: "legacy"` | `unsupported_message` | `getServiceExports` plus direct loopback HTTP and WebSocket |
| an unrecognised `transport_mode` value | `protocolVersion: 1` | Native broker |
| the `getComponentExports` lookup failed (Sentinel not running, socket missing) | `protocolVersion: 1` | Native broker, which then fails on its own terms |
| nobody is signed in (no Auth0 subject ⇒ no account-scoped socket path ⇒ `socketNotFound`, thrown before any IPC) | `protocolVersion: 1` | Native broker; the extension's 30 s capability TTL re-probes and converges once auth lands |
| the lookup outran its browser-local 500 ms budget (hung-but-connectable Sentinel) | `protocolVersion: 1` | Native broker, which then fails on its own terms |

An older browser, which never reads `transport_mode`, keeps answering
`protocolVersion: 1` against a `legacy` Sentinel; that stays correct because a
`legacy` Sentinel still runs the broker and every managed service still listens
on both its socket and loopback. Browser and Sentinel therefore ship
independently in either order.

## Athena sidebar (internal trial, 2026-12-14)

Only `ATHENA_CANARY_TRIAL` admits the pinned Sidecar ID to the
`athena-sidebar` service, only via `broker.http.request` in signed-in
[Athena mode](companion-apps.md#athena-canary-internal-trial). The browser
accepts only these explicit methods and literal paths (no query):

- `GET /athena-sidebar/v1/manifest`, no body: what the files of the page
  are named now, each by the SHA-256 of its bytes.
- `GET /athena-sidebar/v1/files/<name>`, no body, the name being exactly 64
  lowercase hexadecimal digits. Since 2026-12-16 Sidecar keeps each file and
  asks only for the manifest when it has them; the browser keeps nothing.
- `GET /athena-sidebar/v1/page`, no body: both files in one JSON answer, for
  a Sidecar or an Athena from before the two above.
- `POST /athena-sidebar/v1/open`, `Content-Type: application/json`, a JSON
  object encoded as canonical `bodyBase64`. The decoded body may not exceed
  16 KiB or the negotiated JSON request limit, whichever is smaller.

Sidecar must send `X-Phi-Sidebar-Account` as standard padded base64 of the
raw UTF-8 Auth0 subject, not a storage path component. The browser compares
it against its authenticated snapshot and checks the active native account,
mode, runtime and snapshot before dispatch and before returning a result.
It rebuilds the headers with that canonical account, the pinned
`X-Phi-Extension-ID` and (for POST) the JSON content type only. Neither a
bearer nor cookies are forwarded. Connection and upgrade requests, streams
and WebSockets are forbidden. Ordinary negotiated non-streaming response
limits apply. The Runner and Athena app must independently enforce their
side of the boundary. There is no loopback fallback.

## Sentinel management route (experimental, 2026-10-19)

`BrokerService.sentinelApp` adds the exact `/sentinel-app/` prefix to
both HTTP path parsing and logical WebSocket routing. The phase-2 Phi Chat
tracer uses only WebSocket `/sentinel-app/bridge`; prefix recognition is not a
promise that Sentinel implements an ordinary HTTP API at that address.

The browser still pins `X-Phi-Extension-ID` to the actual extension sender and
uses the existing authenticated, account-scoped broker connection. It does not
hand a socket path or service capability to JavaScript. The management listener
additionally accepts only the pinned Sidecar ID, so generic broker access for
Lexington or Kensington is not management authorization. No new native message
name or protocol version is introduced.

The corresponding Sentinel and api-base changes must be present for this
experimental route to work. An older browser rejects the unknown prefix; a
missing listener or unsupported native transport fails rather than selecting
TCP. Do not interpret a route failure as permission to weaken peer verification.

`ServiceBrokerExtensionProtocolTests` covers the exact HTTP prefix and logical
WebSocket target/sender pinning. The Canary `build-for-testing` target compiled
on 2026-10-19; the app-hosted XCTest suite is still unrun. A separately
authorized run on 2026-10-19 to 2026-10-20 passed the real Phi Chat status read,
polling-backed events, and concurrent Phi Chat/popup connections through a
private, matching-154 development-signed app. The installed environment was
restored afterwards. Exact evidence and untested account/Runner lifecycle
boundaries are recorded in Sentinel `docs/management-bridge-test-report.md`.

## Native in-app broker clients

Extensions are not the only broker clients. Every in-app Swift caller of
phi-agent — the Phi Link settings page (`IMChannelAPIClient`) and `APIClient`'s
agent-persona avatar and agent-space presence/handoff calls — goes through
`PhiAgentTransport`. The default route uses the account-scoped broker socket;
explicit `legacy` mode selects direct loopback HTTP through the same transport
owner. Feature callers must not independently choose a host or port.

- `PhiAgentEndpointResolver` maps Sentinel's `transport_mode` to a route with
  the same table semantics as the capability handshake above: `legacy` selects
  direct loopback HTTP against `phi-agent.api_base`; `uds`, `full_uds`, an
  absent field, an unrecognised value, and a failed lookup all select the
  account-scoped broker socket. With no signed-in account there is no socket to
  scope, and the request fails as "session expired" rather than falling back to
  loopback.
- Peer authentication, the negotiated broker limits, and the 30-second I/O
  budget documented above apply unchanged; in-app callers use the
  `ServiceBrokerClient` defaults (16 MiB non-streaming cap, 30-second budget,
  production peer authenticator).
- There is no `/broker/version` negotiation for in-app callers. These are small
  JSON exchanges well inside the default cap, the broker enforces its own limits
  regardless, and broker-level failures such as `E_BROKER_SERVICE_UNAVAILABLE`
  arrive as HTTP 5xx JSON bodies that the settings page already reports as a
  service issue. A handshake round trip would buy nothing and add a failure mode.
- A transport-level failure (connection closed, timeout, peer authentication,
  malformed response; the loopback equivalents for the `legacy` route)
  invalidates the resolver cache and re-resolves the route exactly once. The
  request is retried only if the route actually changed, so a request is never
  attempted more than twice. Every other error — a broker size or validation
  failure, a decoding failure — reaches the caller unchanged.

## Request and channel lifecycle

Ordinary readiness and bounded HTTP calls use `broker.http.request`. Streaming HTTP and WebSocket calls use sender-owned opaque channels with one outstanding long-pull at a time. A pull waits for data, a terminal event, an error, or a bounded timeout; timeout keeps the channel alive and permits the next pull.

A pull reply always carries an ordered `events` array, and a WebSocket pull fills
it with as much of the channel queue as fits: at most **64 events** and at most
**512 KiB** of frame payload, always at least one event, and never past a
terminal event. One pull is a full round trip across the extension bridge, while
phi-agent emits one frame per model delta, so a one-event-per-pull channel cannot
keep up with a long streamed reply. Sequence numbers stay contiguous and in
order across a batch, so the extension's per-frame sequence check is unchanged;
the array shape is the shape it has always parsed. A pull that finds the queue
empty still waits and returns the single event that ends the wait. HTTP stream
pulls remain one chunk per pull — `bridgeChunkBytes` already batches there.

Every generic request captures one nonempty immutable shared-auth snapshot before runtime resolution. The runtime account must match that snapshot, and channel ownership includes the exact extension ID, account ID, and opaque auth revision. After every asynchronous transport or channel operation, the protocol revalidates the complete snapshot before returning the request-scoped reply. Logout, account change, or same-account token rotation therefore rejects an in-flight result; a channel created by an older revision cannot be reused by the newer revision. The current Chromium sender API does not expose a distinct browser profile identity, so the owner profile field remains unset until that identity is carried across the bridge.

For extension phi-agent HTTP and execute WebSocket requests, the snapshot
selects the runtime and owns the channel. It never replaces the extension's
bearer. For the trial Sidecar's `x-phi-surface: athena` requests, the
bridge also requires the current bearer and active Athena account before
dispatch. This rejects a queued call across account changes or token
renewal instead of forwarding it to a replacement runtime. Other calls
retain upstream validation. Sidecar pins token reads to its session;
WebSocket frame bytes pass through unchanged.

End, close, failure, explicit cancel/close, idle expiry, UDS loss, and browser shutdown are terminal. Once the terminal event has been delivered, the channel is removed. Later pull, send, cancel, or close requests return `channel_not_found`; they cannot resurrect the channel.

Terminal HTTP and WebSocket events are not ordinary queued data: EOF, close,
and failure remain enqueueable when the 128-event data window is full. This
preserves the actual terminal reason instead of replacing it with a synthetic
flow-control timeout.

A WebSocket channel that fills its queue applies backpressure instead of dying.
The high-water mark is 128 queued events or the negotiated
`unacknowledged_window_bytes`, whichever comes first. On reaching it the browser
stops reading the upstream socket — it does not close it, fail the channel, or
drop the frame that crossed the mark, which was already read and is queued. The
kernel socket buffer then fills and the broker, and through it phi-agent, feels
the stall. Reads resume as soon as pulls bring the queue back to half of both
marks. `flow_control_timeout` is therefore unreachable for `broker.ws.pull`; it
stays in the stable error set and remains the HTTP-stream behaviour, where a
producer that outruns its queue still fails the channel. The 60-second idle
timer is the safety net for a paused channel: an extension that stops pulling
still expires it, which tears down the upstream socket and releases the paused
read loop.

The exact stable extension error set is `unauthorized_sender`, `unsupported_message`, `invalid_payload`, `invalid_path`, `unsupported_method`, `invalid_base64`, `request_too_large`, `response_too_large`, `channel_not_found`, `owner_mismatch`, `pull_already_pending`, `flow_control_timeout`, `upstream_error`, and `protocol_error`. These codes are protocol failures, including transport failures normalized as `upstream_error` and malformed upstream/protocol state normalized as `protocol_error`. HTTP statuses such as `401` remain successful broker envelopes so Sidecar can perform its normal token refresh. Only the capability handshake may select legacy discovery. After protocol support is confirmed, a bridge or business error is terminal for transport selection and must never fall back to loopback TCP.

## Development and packet capture

Standalone, build-time, and explicit test/debug overrides may use direct networking. An explicitly empty WebSocket base is also a debug seam: it creates a relative URL, which is not guaranteed to connect from a `chrome-extension://` origin. Packaged production always uses the native logical WebSocket channel.

Packet-capture verification must identify the Stable and Canary phi-agent ports separately. Traffic on Stable does not prove Canary Sidecar used the broker, and a Canary capture must show no Sidecar connection to Canary's loopback phi-agent port.

## Native image previews

### Request acknowledgement

`imagePreview` settles each request through `ExtensionMessaging` after
main-actor presentation. An empty object confirms that preview state was opened;
it does not confirm image loading or user dismissal. Invalid payloads and empty
image lists reject explicitly. Errors do not echo image URLs, inline bytes or raw
payloads, and replies are never broadcast.

Previews open in a standalone window and activate the app, including requests
while no browser window is open. `windowId` remains a required integer in the
wire payload for compatibility but does not select a presentation host.
Legacy object-form items, index clamping and sender authorization still apply.
A timeout does not prove presentation failed; callers must not blindly retry
opening a preview or swallow all native timeouts.

`ImagePreviewMessageHandlerTests` exercises request-scoped success/error routing.
A live extension test must separately verify presentation, acknowledgement and
visible loading failures with the matching framework.

### Image loading and authorization

The Sidecar may send a normalized relative phi-agent file address, under `/api/v1/files/` or `/v1/files/`, to the existing native image-preview message. This address is privileged only when the message sender exactly matches the pinned Sidecar ID.

For an authorized file address, `ImagePreviewLoader` asks `ServiceBrokerExtensionProtocol` to fetch the bytes from phi-agent through the negotiated service-broker UDS. The loader passes an opaque authenticated scope containing the account identity and auth revision. The protocol requires the current immutable shared-auth snapshot to match that exact scope, derives the socket/runtime from that snapshot's account, supplies that snapshot's access token as a Bearer credential, and pins `X-Phi-Extension-ID` to the authorized sender. Path validation and the negotiated non-streaming response-size limit are applied before image decoding.

Every browser shared-token upsert persists a fresh opaque revision in the same Keychain payload as `auth0Sub` and the access token. Legacy payloads written without a revision receive a process-local opaque revision that remains stable only while the exact raw payload is unchanged. This preserves mixed-version compatibility without using the wall-clock `updatedAt` value as a security generation.

Privileged preview cache and preload keys include the current nonempty account identity and opaque auth revision. Cache hits are revalidated immediately before return. Runtime negotiation and broker requests use the expected account rather than independently resolving a later current account, and the protocol revalidates the full authenticated snapshot after each awaited boundary. The loader validates the scope again after loading and decoding, before bytes may be cached or returned. Logout, account changes, same-account token rotation, and A-to-B-to-A transitions therefore fail closed; bearer tokens and legacy raw-payload digests are never included in cache keys or logs. Non-privileged preview cache keys and auth-read behavior are unchanged.

Other image-preview sources preserve their existing behavior: `http` and `https` use the image preview's URL session, `data:` is decoded inline, and local/file addresses read from disk. Unauthorized senders do not gain broker file access; a matching-looking relative path retains the prior local-file interpretation and fails normally if it does not exist.

Image bytes are never base64-encoded through the extension bridge. Blob object URLs remain renderer-local and therefore are not sent to the native preview.
