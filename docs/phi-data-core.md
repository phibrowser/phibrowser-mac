# Phi data core integration

Status: **integration branch only.** This page describes the branch
`integration/phi-data-core`. Nothing here ships: the branch stays local, unmerged
and unpushed until the coordinated delivery of both clients (milestone M7 of
`phi-data-core`). No production account uses the new store before that.

## What the core is

`phi-data-core` is the shared Rust library that replaces the Phi-owned local data
store and the native sync engine of the Mac and Windows clients. Its documents are
the authority: `README.md`, `docs/architecture.md`, `docs/migration.md` and
`docs/m5-plan.md` in that repository.

## Dependency

| Item | Value |
| --- | --- |
| Package | `PhiDataCore`, the Swift binding at `bindings/swift` of the sibling checkout `../phi-data-core` |
| Declared in | `PackageCollection/Package.swift`, as a local path package and a product of the `Dependencies` target |
| Binary | `PhiCore.xcframework` inside the binding package. It is a build product of the core checkout, not a file of this repository |
| Pinned revision | `PackageCollection/PhiDataCore.pin.json` |

Build the binary before the first client build, and again after the pin moves:

```bash
# In the sibling checkout, once:
bash scripts/setup_host_tools.sh
# After every change of the core revision:
bash scripts/test-swift-binding.sh
# Here, before a client build:
python3 scripts/check_phi_data_core.py
```

`scripts/check_phi_data_core.py` fails when the binary is missing, when it was built
from a tree with uncommitted changes, or when its revision or one of its versions
(ABI, host schema, data schema) differs from the pin. No build phase runs the check
yet.

## Rules for code on this branch

Owner decision (2026-11-13): on this branch the core replaces the legacy store and
the native sync engine outright. There is no runtime switch and no per-family
switch. An account that has legacy data cannot run on this branch before the
legacy import of the core (its milestone M6) exists. The development machine of
this branch builds the client and does not run it.

- The app reads Phi-owned data only from snapshots of `AccountSession` and writes it
  only through commands. It never opens the core's database.
- A command has one operation ID for its whole life. After an interruption the app
  asks for the receipt of that operation; it never sends the command again under a
  new ID.
- Legacy store and sync code stays only as the import source and as a test
  reference. A direct writer that remains after a family has moved is a defect.

## Call sites

[The call-site list](phi-data-core-call-sites.md) names the legacy store's callers by
family, what replaces each of them, the operations that the core has no message
for yet, and the flows without an answer (cold start, guest mode, backup, Time
Machine).

## Open points

- How the binary reaches CI and the release builder (the library is about 48 MB and
  is not checked in).
- Intel builds: the core script builds arm64 only.
- The open-source build (`PHI_OSS_BUILD`) cannot use the private core. The one call
  site is compiled out there; the package dependency itself is not yet.
- New source files under `Sources/` need project-file entries; register them with
  the `xcodeproj` gem (1.27.0).

## State (2026-11-13)

| Item | State |
| --- | --- |
| Core | Pinned `232f93c`: 26 commands and six snapshot families (Profiles, Spaces, Pins, bookmarks, URL rules, settings). The first rows of an empty account take the app's current value of the ten synced settings |
| Build | `PhiBrowser-canary`, `Debug-Canary`, arm64, without code signing: succeeds with the package, last built at that pin. The app's debug library holds the fourteen `phi_core_*` calls and has minimum macOS 14.0 |
| Use | One call site: `AppController` logs the linked core versions after launch. The call is stateless and opens no store |
| Run | Not run. A local build shares the installed Canary's user data, and no account may use the new store before the coordinated delivery |
| Data | Every Phi-owned family is still read and written by the legacy store and engine |
