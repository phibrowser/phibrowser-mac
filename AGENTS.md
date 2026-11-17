This document defines both general engineering rules and
Phi Browser–specific architectural constraints.

All code, comments, and documentation must be written in English.
No Chinese text is allowed except inside i18n translation files.

---

# Core Engineering Philosophy

Stability over perfection.  
Consistency over novelty.  
Clarity over abstraction.  

Long-term architectural stability is more important than local optimization.

---

# Pattern Stability Rule

Do NOT introduce new architectural patterns unless:

1. The existing pattern clearly fails to solve the problem
2. The limitation is explicitly identified
3. The new pattern replaces the old one (not coexist with it)

Avoid parallel patterns for the same responsibility.
Architectural drift is more dangerous than small imperfections.

---

# Ownership Rule

Every module must have a clear responsibility boundary.

Before adding logic to a file or module, verify:

- Is this responsibility already owned elsewhere?
- Does this violate separation of concerns?
- Is this the correct architectural layer?

Avoid cross-layer leakage.

---

# Complexity Control

Do not introduce abstraction unless it:

- Removes real duplication
- Clarifies ownership
- Reduces measurable complexity

Avoid:

- Base classes without multiple concrete implementations
- Protocols with a single implementation
- Indirection without a clear benefit
- “Future-proofing” abstractions

Premature abstraction increases long-term maintenance cost.

---

# Refactor Discipline

Architectural refactoring requires explicit intent.

Do NOT:

- Restructure core folders
- Rename foundational components
- Change ownership boundaries
- Move responsibilities across layers

Unless explicitly instructed.

Silent architectural shifts are prohibited.

---

# Git Rules

## Commit Messages
- Single concise summary line
- Describe what changed, not how
- No bullet lists
- No long explanations

---

# Documentation Rules

Documentation must support engineering stability, not create overhead.

Document only:

- Architectural decisions
- Non-obvious behavior
- Integration boundaries
- Security-sensitive logic

Update documentation when:

- Architecture changes
- Public APIs change
- Core business rules change

Never allow documentation to diverge from actual behavior.

---

# Localization Rules

Before adding or modifying localized strings, read and follow
[Localization Guidelines](docs/i18n/localization-guidelines.md).

---

# Phi Browser — Project-Specific Architecture

## System Nature

Phi Browser is a hybrid system:

- Native macOS client (Swift + AppKit)
- Embedded custom Chromium framework (Phi Framework.framework)

Clear separation between these layers is critical.

---

# Architectural Boundaries

## UI Layer
- AppKit-based macOS UI
- Owns presentation and user interaction only
- Must not contain Chromium internal logic
- Never enter a nested modal run loop (`NSApp.runModal`, `beginModalSession`) from
  inside a main-actor task or a `DispatchQueue.main.async` block. The main dispatch
  queue is serial and non-reentrant, so a nested loop started from inside one of its
  blocks never drains it again and every main-actor continuation the modal is waiting
  for is starved until the modal returns. Schedule the session with
  `RunLoop.main.perform(inModes:)` instead — see `AppModalPairingHost` in
  `Sources/Sync/Keys/UI/ProfilePairingGate.swift`. The window presents `SyncSetupView` (`Sources/Sync/Keys/UI/KeyLayerView.swift`),
  which retains one host through device verification and `PairingWizardView`
  (Profile/Space matching and overwrite review). Closing or Escape defers setup
  except during confirmed writes or recovery-code acknowledgement. A synchronous `NSAlert.runModal()` that
  awaits nothing while it is up is exempt.

## Chromium Integration Layer
- Interacts with Phi Framework.framework
- Acts as boundary adapter between UI and Chromium
- Must remain isolated from presentation logic

On the integration branch `integration/phi-data-core` only, the data core's record
of native Profiles reaches past the bridge in two ways
(`Sources/DataCore/DataCoreProfileRecord.swift`, `DataCoreChromiumProfiles.swift`):
it reads the file identity (file number and birth time) of each Profile's directory
in Chromium's user data directory, to tell physical Profiles apart, and it keeps one
file of its own there, `Phi Native Profiles.json`, beside `Local State`. It writes
nothing else in that directory and reads no Chromium file
(`docs/phi-data-core.md`, "The native Profile record").

Do not blur these boundaries.

---

# State Model

## BrowserState
- Exactly one instance per window
- Owns tab state and browser lifecycle
- Window-scoped responsibility only

## AppState
- Application-scoped UI state only
- Must not contain per-window logic

Rules:

- Do not introduce additional global state containers
- Do not move window responsibility into AppState
- Do not create parallel state hierarchies

---

# Networking Constraint

Ordinary remote API communication must go through:

Sources/Networking/APIClient.swift

Rules:

- No direct URLSession usage outside networking layer
- No parallel networking abstractions
- Authentication logic must remain centralized
- The sole local-transport exception is
  `Sources/Networking/ServiceBroker/`: it implements the documented
  request-scoped extension bridge and authenticated Unix-domain-socket client.
  It must not become a general remote HTTP client or bypass the shared-auth and
  extension-authorization boundaries.

Exception — dedicated per-backend clients:

A feature that talks to a distinct backend (not `account`/`connector`/`phi-agent`)
and needs an injectable `URLSession` for testability MAY own its own client
(e.g. `IMChannelAPIClient`, `KeyEnvelopeAPIClient` for the sync `/keys/v1`
backend). Such a client must still source its bearer token from `AuthManager`,
must not duplicate calls already served by `APIClient`, and must not reimplement
the shared `Response<T>` envelope handling. Authentication stays centralized in
`AuthManager`; only the transport is local.

`KeyEnvelopeAPIClient` also owns the device-lifecycle calls on that backend
(`POST /keys/v1/devices/{id}/revoke`, M3-2's self-revoke). No second client is
introduced for them: the exception is per BACKEND, not per endpoint, and the
bearer token still comes from `AuthManager`.

On the integration branch `integration/phi-data-core` only, the data core's
effect transport (`Sources/DataCore/DataCoreHTTP.swift`, `DataCoreStream.swift`)
sends the requests that the core names to the same sync backend, with the token
from `AuthManager` through `SyncKeyStack.boundToken`. It is the core's client
that replaces `KeyEnvelopeAPIClient` and `PhiSyncHTTPClient` when the legacy
engine is removed (`docs/phi-data-core.md`).

---

# Architectural Stability Rules

- Do not mix lifecycle control with presentation logic
- Do not allow Chromium concepts to leak into UI naming
- Keep ownership explicit and traceable
- Favor predictable state flow over reactive complexity

---

# Stability Enforcement Principle

Do not optimize architecture for theoretical elegance.
Optimize for predictability, ownership clarity, and team stability.

Consistency across time is more important than short-term improvement.
