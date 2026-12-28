# Native sync contracts

> **This page describes the legacy sync.** The legacy key layer, the pairing UI, the legacy
> Devices pane and the legacy sync engine are removed, and so are their harnesses; the Rust
> core syncs instead. This page
> stays the record of the legacy design, except "Shared device item", which describes the item
> as the app writes it now. See [Phi data core integration](phi-data-core.md),
> "The removal of the legacy layers".

Scope: account-scoped native sync, pairing and the public framework bridge.
Official sync services and a compatible framework are prerequisites; a self-built
open-source app does not enable Phi account sync. Server implementation and
framework internals are outside this repository.

For manual cross-device acceptance, see the [Sync E2E test cases](sync-e2e-test-cases.md).

## Enrollment and setup

Settings exposes **Sync**; the internal `devices` route remains stable. The pane
shows account/status, active devices and approval requests,
and recovery/removal. Device metadata comes from `GET /keys/v1/devices` through
`KeyEnvelopeAPIClient`; `created_at` is never displayed as last activity.

`ProfilePairingGate` owns `sync.pairingEnrollment` in account defaults. Version 1
records the device key ID and explicit complete/unpaired result. Missing,
malformed, future-version and mismatched-device records are unpaired. Completion
persists the verified post-registration device identity before permitting data
sync. The optional `recoveryConfirmationRequired` field defaults to false for
older version-1 records. First-device setup durably sets it before bootstrap;
`setPaired(true)` rejects completion while it remains true. Beginning enrollment
preserves it. Explicit reconfiguration/removal clears the old enrollment. Revoked-device registration can rotate that identity; the native HTTP
client resolves it for each request instead of retaining the pre-join ID.
Invalidation fails closed in memory even if its persistence fails.

First-device setup states that the recovery code is shown only once. **I've saved
it** opens an empty confirmation page. While that window stays open, the page's
**Back** button returns to the display of the same code, which the setup model
holds in memory until verification; nothing is regenerated and the pending flag
stays set. The existing
recovery-code decoder and account-envelope decryption verify the supplied code;
only successful verification and durable clearing of the pending flag permit
Profile/Space matching. A valid checksum alone is insufficient. No recovery code
or derived secret is persisted. Wrong input and transport/storage failures retain
the confirmation page and keep sync off. Re-entry can be deferred by closing the
window; reopening or restarting requires confirmation even when device-key unlock
succeeds, and offers no Back: the code left memory with the window. The one-time
display itself still cannot be dismissed. Below the one-time notice, the display
page warns that losing the code while no Mac is still set up for sync makes the
account's sync data unrecoverable and leaves only **Reset sync**. When joining
from another device (entry page, not the confirmation page), a **Forgot your
recovery code?** link opens the Help Center article
`https://phibrowser.com/help/[<locale>/]sync/#forgot-your-recovery-code` with
the locale segment for each non-English UI language
(`SyncHelpLinks`). The article never opens in a Phi tab: the setup window is
app-modal (`AppModalPairingHost.present` runs `NSApp.runModal(for:)`), so a tab
behind it could not be used until setup closes. `SyncHelpLinks.target` hands the
URL to the default browser only when that browser is another application; when
Phi itself is the default browser, or the default cannot be determined, the
article opens in Safari (located by bundle identifier, falling back to the
default browser if Safari is missing), the rule
`AuthManagerExternalBrowserWebAuthUserAgent` already applies to sign-in. Full pairing
remains a separate prerequisite for native writes and Chromium ready-key exposure.
If bootstrap throws before returning a code, the pending flag is cleared: a lost
account-creation response must not claim that the user saved an unseen code.
An existing account then uses the ordinary join/recovery choices. This does not
add a reset of its own for an account whose only recovery code was lost during
creation; such an account can use the join-method page's start-over choice
("Starting over from a Mac that is not set up for sync" below).
Local enrollment/confirmation writes report a local save error, distinct from
connectivity failures, and a failed confirmation write keeps the gate closed.

Legacy completion migrates only after fresh device authorization, unlocked keys,
fresh remote Profile/Space evidence, complete injective mappings, and the legacy
enabled/drained Space state have all been verified. An explicit pending flag
prevents migration. Mapping resolution or ARK unlock alone never proves enrollment.
A check that fails transiently (offline, token refresh) retries with backoff, and
an explicit setup request runs one attempt before starting a new enrollment.

Setup has one modal host through introduction, verification, Profile/Space
matching, overwrite review and completion. Finish later appears only after
verification, on the pairing pages; the join-method and approval-waiting pages
have no Finish later button. Escape and window close, and Finish later in pairing,
retain unpaired status and discard unsubmitted choices. They remain available
while loading/reviewing/revalidating; confirmed writes and recovery-code
acknowledgement cannot be dismissed. Background work never reopens setup.
Mapping notifications affect only the setup session's current controller. A late
`.cleared` from a retired previous controller cannot dismiss another account's
verification or recovery-code window; retiring the current controller still does.
Closing an actual setup session refreshes the Sync pane's device authorization
state without changing enrollment. A verified device that defers matching remains
unpaired, with its device list and removal controls available.

Cancelling an approval request, switching to recovery, or closing verification
withdraws that request using the existing account-authenticated join-request deny
endpoint. Late POST responses are withdrawn by exact request ID. New requests
wait for earlier creates on the same account manager and withdraw outstanding
tickets for the exact device public key before posting; a failed withdrawal
blocks replacement. Other devices' requests are untouched. Cancelled polling
cannot consume a late approval response. Verification codes identify public keys,
so retrying with the same device identity intentionally keeps the same code.

Space matching preserves valid stored identities first, then suggests unique
exact-name matches within the Profile selected in step 1 (or already mapped).
Ambiguous names stay undecided. Changing Profile choices recomputes automatic
suggestions; explicit Space choices, including clearing a picker, survive Back.
Suggestions never persist mappings or bypass overwrite review and Finish.
A missing stored Space identity may receive a suggestion, but absence from readable
choices alone does not authorize replacement. Preview carries the count of entities
it could not decrypt, identify, validate by tag, or accept as supported Spaces.
Only a fresh fully paginated preview with zero such skips can authorize replacing
the exact prior mapping after confirmation. Known non-Space kinds, default Space,
and tombstones are intentionally excluded and do not count as uncertainty.
Preflight also revalidates this completeness evidence. Mapping validation and the
replacement use one durable write: a claimed target, changed old identity or failed
save preserves the old mapping. An incomplete preview does not auto-complete an
apparently empty account. These guards reuse existing pairing error text.

Every entry and submission preflight fetches new Profile and Space candidates;
GET requests bypass response caches. A failed refresh has no cached-choice
fallback. Profile candidate filtering treats a persisted mapping as claimed only
when its UUID still appears in that fresh account list. Missing old identities
remain selectable locally after a server reset; merely loading candidates does
not change mappings. Explicit adoption replaces the old mapping. Registering as
new requires a definitive missing old key record, preserves the mapping on
transport/auth failures, and writes its replacement only after a successful PUT.
Account/session generations fence late responses. Preflight freezes
choice/navigation edits while permitting Finish later. Confirmed partial mapping
writes are real and reused on retry; only full completion opens eligibility.
Within the same session, completed Profile writes advance the expected review
snapshot so a Space-write retry retains its remaining choices. Fresh preflight
still rejects independent changes to the server candidates or reviewed Space data.

After enrollment the background mapping pass (`SyncKeyController.resolveMappings()`)
never adopts an account Profile by count: one unmapped local beside one unclaimed
account Profile stays unmapped. Auto-create's same-name twin
search still adopts, after a Profile auto-create already made for that uuid. A
local with no twin is registered as a new account Profile without asking, once no
account Profile is left that auto-create could still claim. Envelopes that do not
open under the ARK, and uuids the persisted mapping gives to deleted locals, never
hold registration. Register and lookup failures are classified: transient
(transport, 5xx, 408/429, 401/403, locked, a mapping that moved) holds the pass
(`.held`); definitive (bad envelope, another 4xx, an undecodable body) measures
and reports `.definitiveFailure`. The controller publishes the Profiles whose
mapping it knows to be absent on the server (`knownUnmappedProfileIds`), the last
pass result and the Profiles it is creating, read on
`.phiProfileMappingsDidResolve`; the pure `SyncProfileMappingPause` turns them into
a pause decision. The known-unmapped set is evidence, not a per-pass answer: a
Profile enters when a lookup finds its persisted mapping's envelope gone (404) or
a measured pass leaves it unmapped, and leaves only when a pass or an adopt
resolves it or it no longer exists locally. A held pass erases nothing, and
`clearResolved()` keeps the set while the account key is still available; it
empties once the key is gone or the controller is retired. So a mapping whose
envelope is gone keeps pausing even when its replacement registration fails.
Beside the pass result the controller publishes `lastMappingsFailureCategory`
(`SyncProfileMappingFailureCategory`: offline, sign-in expired, server error,
other), for the Sync status only. It names the latest failure the pass met (for
a measured pass that reports an auto-create failure, that failure's), carries no
text or identifiers, changes neither the pass result nor the pause's reason, and
is nil after a pass that succeeds and after `clearResolved()`. `runMappingRepairPass()` runs auto-create and then a mapping pass,
both single-flight, outside the engine, under the existing gates (enrollment
complete, unlocked). The coordinator turns these inputs into the pause described
below. Until `ProfileManager` has enumerated the Profile list once
(`isProfileListEnumerated`), a pass does not prune the known-unmapped set against
the empty list it sees.

Auto-create follows the account's Profile entities, not the key registry, which
keeps every Profile ever registered (see "Profile entity"). The facade publishes
`PhiSpaceSyncState.accountProfileEntityView`: nil until the data type's first full
replay has drained, then the live Profile entities (uuid and account name) and the
deleted ones. Auto-create skips its round (`.skipped`) while the view is nil and
otherwise creates only uuids with a live entity, named from the entity (the
registry name is the fallback); a registry row without a live entity is never
grown back. The mapping pass uses the same view: an account Profile counts as
claimable, and as unclaimed for `needsPairing`, only with a live entity, so a
deleted account Profile neither holds registration nor keeps the pairing state
open. Before the first replay nothing is claimable, so registration never waits
on an auto-create that cannot run yet; the accepted cost is that a same-named
local created in that window may be registered as a second account Profile. A
pull that finishes the first replay after a skipped auto-create, or lands a new
account Profile this device has no local Profile for, queues one follow-up pull
so the Profile is created and its Spaces land without waiting for the timer.
Mixed versions: an account Profile that only older clients know (no Profile
entity published yet) is not auto-created on a new device until an upgraded
device that has it publishes its entity.

All native data rounds and Chromium ready-key exposure require enrollment.
Completing setup replays the shared Phi data type once under the confirmed Space
mappings, because no round (not even the gate close) runs while unpaired. Completion
atomically stores an optional replay token in the version-1 enrollment record;
legacy migration leaves it absent. Startup and activation pass the token to the
engine. The serialized gate and every live pull compare it with the Space table's
optional `lastEnrollmentReplayToken`, saving that acknowledgement together with
`markerMovedWhileGateShut` before clearing the marker. Failed saves block incremental
pulls and retry; a crash before activation restores the same demand from enrollment.
Once acknowledged, the same token never requests another replay. Both added fields
decode as absent in older records, preserving their prior behavior. The existing
single writer and shared marker own replay; no per-kind cursor is added.
Read-only pairing previews use the serialized engine queue without advancing
cursors or landing/publishing data. Each preview starts with an empty marker and
store birthday, then pins subsequent pages to the first response's server
generation. A changed persisted birthday or `not_my_birthday` response discards
preview choices and requires explicit reconfiguration. Legacy enrollment stops
retrying when this persisted condition is observed; only explicit setup can recover.
Ordinary previews never
repair persisted sync metadata or depend on background sync to repair it while
enrollment is incomplete.

The same scan (`previewAccountSpaces()`) also counts the account's live
bookmarks, pinned tabs and URL rules for the sync method step
(`PhiAccountSpacePreview.bookmarkCount`, `pinnedTabCount`, `urlRuleCount`), with
no extra request. Each client tag hash counts once, at its highest version, since
a full scan may deliver an entity more than once. A tombstone at that version
removes it, and a bookmark folder never counts. The counts are what will land on
this Mac, so items whose owner Space or Profile is tombstoned or refused are left
out (older clients left a deleted Space's items live, R-M3-4a-78):
- A bookmark's Space is its root ancestor's `space_uuid`. A deleted parent folder
  lifts the child to its own Space's root; a parent the account does not hold
  parks it, so it does not count.
- A pin's owner is its Space or Profile; an App-scope pin always counts.
- A URL rule counts only when its target Space is not deleted or refused (a rule
  with an empty or dead target stays parked); reserved targets count.
The filter runs after the scan, because an owner's tombstone may arrive on a
later page than its items. Other landing validation is not applied. When the
latest version of any entity cannot be decrypted, all three counts are nil: its
kind is unknown, so any of them could be short, and the wizard names those kinds
instead of showing a wrong number. An entity of a kind newer than this build is
none of the three and does not clear them.

Native `not_my_birthday` handling preserves cursors, baselines, mappings, and
local browsing data. It records `requiresReconfiguration` in the account's
`sync/marker.json` and stops native data rounds, including after restart. Retry,
reopening settings, and Finish later cannot reset this state. Settings → Sync
shows **Set up sync again**, with confirmation before cleanup. Chromium's
existing protocol-error recovery is unchanged.

Explicit reconfiguration and successful **Remove this Mac from sync** share
one native cleanup path in `SyncKeyController`. Remote self-revocation succeeds
before removal touches local state; rejection leaves local state intact. Cleanup
retires the engine, journals its intent, durably withdraws enrollment, discards
resolved keys/ARK and parked device registration envelopes, clears Profile/Space mappings, owned-item cursor files,
bookmark sync IDs, engine defaults and settings timestamp/value sidecars, the
default-Space UUID mirror, and the Space sync table. Removal also rotates the
device key. Browsing rows, local profiles/Spaces, preference values, login, URL
Rule IDs and pin lineage remain. The marker journal is deleted last; failures
retain the reset requirement and may be retried explicitly without revoking
again. A `removalPending` flag retains the required key rotation after partial
removal. If writing the journal itself fails, the coordinator retains the pending
intent for the current process and keeps the native engine paused. Account switches fence post-await global writes and preserve pending
account journals. Setup re-fetches server state and all matching must complete
before sync becomes eligible again.
**Reset sync** is the removal's branch for the account's last active device
(design: sync-service `docs/design/2026-10-26-reset-sync.md`). Settings → Sync
shows one row in its **Removal** section. When the pane's device list shows this
Mac as the account's only active device, the row is **Reset sync** with a
destructive **Reset…** button; otherwise it is **Remove this Mac from sync**.
The list is only a hint: the server's check at reset time is the authority. If
the list was stale and the removal answers 409 `last_device`, the same row flips
to **Reset sync**. While the pane has no device list (`devicesKnown` false: the
first list has not landed, or the last load failed) the row offers neither
action: it reads "Checking which devices are set up for sync…", or after a
failure "Couldn’t check which devices are set up for sync" with **Retry**. An
empty list never reads as "not the only device". A removal already running and
the server's `last_device` answer still decide the row. The pane's reloads never
drop a device list: a reload or poll that arrives while a pass is running makes
that pass go round once more with the newer generation, and the banner's read of
the approval center runs beside the pass instead of holding it in flight
(PHI-2002 staging, package 1101: after an answered "Was that you?" alert the pane
showed no device list and offered the removal on the only Mac until it was
reopened; a pass that waits for the center used to drop every later poll, and a
list from a superseded load is discarded). A discarded list logs
`settings device list discarded (superseded load)`. The setup window has no device list and keeps the
remove-first flow: after a 409 `last_device` it disables the removal and offers
**Remove this device and delete all sync data**. Both ask again in a
destructive `NSAlert` before anything is sent.
`SyncKeyController.resetSyncAndRemoveThisDevice()` then follows the same
server-first rule as the removal:

1. It writes a client-generated operation UUID to the marker journal as
   `resetOperationId`, reusing one already there, before the request.
2. It calls `PUT /keys/v1/reset-operations/{operation}` with this device's key
   id. The server deletes every sync row of the account; it keeps no receipt
   and answers a retry from the account's state, so a retry after a lost
   success answers `reset` again.
3. On `reset` it runs the shared cleanup above with device removal (rotation
   included); the marker deletion at its end drops the UUID. The device then
   unlocks to the first-device setup, because `GET /keys/v1/account` answers
   404. The cleanup is the self-revoke one, unchanged. Chromium's per-Profile
   sync metadata is kept inert, as after a self-revoke: the key withdrawal
   stops each Profile's engine, and Chromium clears that metadata itself at the
   next setup, because the Profiles are registered under new UUIDs and the
   namespace change restarts the engine from scratch.
4. 409 `not_last_device` and 404 `device_not_found` deleted nothing. The
   journal forgets the UUID, local state stays and the ordinary removal is
   enabled again. The UI shows fixed copy: for `not_last_device`, that another
   device joined and nothing was deleted; for `device_not_found`, the "removal
   unavailable" copy. Settings → Sync then reloads its device list without
   stopping the poll, so the row flips back to **Remove this Mac from sync**.
5. Any other failure keeps the UUID for the next attempt; the UI copy is fixed
   and details go only to the log.

A journaled operation is an unfinished reconfiguration: from the moment
`resetOperationId` is written, `SyncKeyController.requiresReconfiguration` is
true, also while the request is in flight. A reset whose answer this Mac never
recorded (lost response, crash before the cleanup journal) therefore needs no
engine round to surface. After a relaunch the envelope answers 404, so there is
no account key and no round, but Settings → Sync shows **Set up sync again**
instead of the first-device setup, the setup window refuses to start
(`returnToSettings`), and an account switch away and back keeps the journal.
Its confirmation names the deletion (`sync.reconfigure.resumeResetBody`)
instead of saying the synced data is kept. Without this rule, a same-account
first-device setup followed by the stale marker's `not_my_birthday` would
replay the journaled UUID against the freshly created account. In-process, the
same reset can also surface as `not_my_birthday` on the next round, because it
deleted the account's store birthday. Either way, **Set up sync again**
resumes it: `reconfigureSync()` needs only the token and the device key id. It
retries the journaled operation with the same UUID and, on `reset`, runs the
cleanup with device removal; a refusal turns it back into an ordinary
reconfiguration, and any other failure leaves sync paused for another attempt. The client maps a refusal only from its body `code`: the
legacy revoke's 409 is `lastActiveDevice` only for `last_device`, and any other
409 is an ordinary failure.

Login initialization requested during cleanup is deferred until cleanup exits,
then resolves the current account again. Multiple requests coalesce; sign-out
does not resurrect a previous account, and removal alone does not request startup.

Account deletion (Settings → Account, `AccountDeletionLocalDataRemoval`) is not
a sync cleanup path. Its finalize deletes the account-scoped device key item
(`device-x25519-v1:<sub>`) of the account that booked the deletion, and its
mirror (see "Shared device item"), and makes no revoke or reset call. The booking's subject is captured before the request is
sent and re-checked when the response arrives, before a renewed token is
reused, before the code is submitted and before the finalize. Under a different
sign-in each of these refuses before acting and drops the booking; a finalize
refusal runs no cleanup. Reopening the flow under another account drops the
stale booking and starts a fresh request. The account's server rows are removed by the account-deletion
orchestrator through sync-service's account purge, not by the Mac. The legacy
shared item `device-x25519-v1` stays untouched. A later registration with the
same Auth0 `sub` is therefore a fresh first-device enrollment. Unlike self-revoke,
which must rotate the key, deletion may leave the item absent because the server
no longer holds a device row for it.

Withdrawing eligibility synchronously blocks
in-flight native writes, stops the invalidation schedule, and notifies Chromium.
A generation fence also rejects old rounds after rapid re-enrollment.

The pause while a local Profile is unmapped is a separate, softer stop.
Comments in the sync sources cite identifiers such as AM-1, R2, D20 or 10.2; they
refer to the implementation plan kept in the company knowledge base under
`30-projects/phinomenon/sync-service/design/2026-09-29-sync-profile-pause-and-loading-plan.md`.
The engine keeps an in-memory, lock-protected gate beside the stop signal
(`PhiSyncEngine.setProfileMappingPause(_:)`, read back through
`isProfileMappingPaused`), which the coordinator sets and clears synchronously
on the main actor. It takes effect at round boundaries: `run(_:)` reads it once,
after the wait for the previous round, and a pull, push, local-change round
(settings, Spaces, owned kinds) or retention sweep that meets it returns before
it writes anything or shows Syncing. A round admitted before the gate came on
finishes with all its landings, cursor saves, acknowledgements and marker
advance; nothing inside a round reads the gate, it never bumps the generation,
and it is not the pairing stop (`suspendForPairing()`), which does abort a
round. Exempt: the read-only preview, the Space gate edge and the local
deletion intent. A round admitted only through that exemption while the gate
is on skips the favicon backfill tail, so the pause starts no favicon request.
While the gate is on, neither `markLocalChangePending()` nor the queue's own
Syncing update changes the status. Rounds turned away are not replayed:
clearing the gate admits the next round, and the caller requests a catch-up and
queues the retention sweep again. An engine whose gate is never set behaves
exactly as before.

`PhiChromiumCoordinator` owns the pause. Its state
is an episode (an identifier and the time the predicate first reported an
unmapped Profile) and the outputs last applied, in memory only, held by a
`SyncProfileMappingPauseReconciler` (`Sources/Sync/`). Every output is derived by
one idempotent function, `reconcileProfileMappingPause(profiles:)`, which commits
the episode and the outputs before it applies any difference:

| Step | Rule |
| --- | --- |
| Prerequisites | Engine present, key controller present and not retired, account key unlocked, enrollment complete and activated, and this Mac not requiring reconfiguration (`nativeSyncRequiresReconfiguration`, the same source as the Profile loader's eligibility: an account reset by another device keeps enrollment and the key until setup runs again). Without them there is no episode and every output of the pause is off |
| Predicate | `SyncProfileMappingPause` over the user-assignable Profiles of the list the trigger passed (the Profile-list sink passes the value it was given; every other caller the current list), the persisted mappings, `knownUnmappedProfileIds`, `profileIdsBeingCreated` and the last pass result. Evaluated only with the prerequisites met and the list enumerated |
| Episode | Starts when the predicate pauses, runs a repair pass at once and arms one timer for its 15-second mark; ends when the predicate is clear or a prerequisite goes. A second unmapped Profile does not restart it |
| Engine gate | On while an episode exists, and from engine construction until the Profile list has been enumerated |
| Chromium keys | `chromiumKeysWithdrawn` set, then `notifyPhiSyncKeysChanged`, once an episode is 15 seconds old; cleared and notified when it ends |
| Status | The helper gets `SyncProfileMappingPauseStatus`: `.grace` for the first 15 seconds, then `.paused` with the reason, the failure category and the unmapped Profile ids, `.none` otherwise |
| Resume | When the gate goes from on to off on the current engine: a catch-up from the invalidation coordinator and the retention sweep again (both only once the schedule has started; before that `startPhiSyncIfReady()` requests its own), then the Profile loader re-evaluates |

Triggers: the Profile-list sink, the `.phiProfileMappingsDidResolve` and
`.phiProfileAutoCreateDidRun` observers, the episode's 15-second mark, the end of
engine build (before any round is requested), `activatePairedSync()`,
`startPhiSyncIfReady()` and the unlock observer before they enable work, the
Profile-list retry after each read, a repair pass skipped because reconfiguration
is required, and teardown. A pause never aborts a round, never bumps the generation and never
stops or starts the invalidation coordinator; the invalidation stream stays
connected and the pulls it requests return at admission. Nothing about it is
persisted.

Repair: one loop per episode calls `runMappingRepairPass()` (unless reconfiguration is required when the pass falls due: the engine enters that state without telling the coordinator, so the pass is skipped without network work, the delay does not grow, and a reconciliation ends the episode), then waits 5 seconds,
doubling to 5 minutes, and repeats while its episode is current. While the
latest mapping failure the pass left is offline (`lastMappingsFailureCategory`),
a wait is at most 30 seconds, because nothing observes the connection coming
back; the next delay doubles from the wait used. Foreground,
wake, an unlock and the pane's Retry (`retryProfileMappingRepair()`) replace the
pending wait with an immediate pass and restart the delay at 5 seconds; a request
during a pass runs one more pass after it. During an episode, and with the
account key unlocked, the Profile-list sink runs this repair instead of
`silentUnlockAndResolve()`, so no device-envelope lookup runs during the episode;
on a device with no episode the sink is unchanged. `silentUnlockAndResolve()` is
single-flight (callers during a pass coalesce into one follow-up pass) and clears
the key cache on a failed lookup only while the account key is not held; a thrown
failure in that state (the key service unreachable at launch) also arms its own
retry, 5 seconds doubling to 60, until a pass gets any answer, so recovery does
not depend on another login refresh or Profile-list change. A coordinator Sync
Now request while the key is missing runs that retry at once,
before the helper checks eligibility (even when no helper exists yet). The locked
pane exposes Retry on its failed-load card, not Sync Now; a successful pane unlock
resolves mappings on its bound shared controller before requesting sync, without
waiting for the pending launch retry. Once the key is held, a thrown error or a
401 keeps the cache and runs a mapping pass, and only a 404 for this device's
envelope clears it. The sink's
choice is made by the reconciliation right after the episode transition for its
list is committed: a sink that runs inside another reconciliation (the resume
lets the Profile loader refresh the list) has its inputs queued, and its choice
waits for them, so an episode they start selects nothing rather than the silent
unlock. A silent unlock chosen this way runs later, in a task, and only if the
key controller it was chosen for is still current and no episode exists by then.
A Profile
the key layer is creating can start an episode for the moment before its id is
known (the list publishes before `createProfile` returns); nothing is aborted or
shown and the episode ends when its adopt does.

Launch: `ProfileManager.isProfileListEnumerated` becomes true on the first
complete, non-empty bridge read and never goes back. Until then the gate is on,
no episode starts and no key is withdrawn; while an engine exists and the list is
still not enumerated, the list is read again after 5 seconds, doubling to 30
seconds and then every 30 seconds, because no round starts until a read
succeeds. Reaching the 30-second cap is logged once, and so is the enumeration
that follows it (elapsed seconds only). The helper's report carries
`profileListNotEnumeratedSince` (the time the engine was built) while the gate
is on for this reason, and nil otherwise; membership changes keep it. A first
enumeration with nothing unmapped only opens the gate.

Timers exist only while they have work: the 15-second mark and the repair wait
during an episode, the list retry before enumeration. Sign-out, account switch,
self-removal and engine retirement (`stopPhiSync()`) reconcile without an engine,
which ends the episode, cancels its timers and forgets the gate and helper
pause of the engine being dropped. Keys withdrawn from the key controller are
forgotten too, not restored: `invalidateSyncKeyController()` retires that
controller right after `stopPhiSync()`, and `retire()` clears the keys and
notifies the bridge once, so Chromium never gets the old account's keys back
during sign-out, an account switch or self-removal. A reconciliation for any
other missing prerequisite (lock, retirement found later, unpairing) still
restores the flag and notifies. A device on which the predicate stays clear sees no change beyond the
launch gate: no timer, no repair pass, no withdrawal, no catch-up, no report
change.

Known limitations: an edit made during a pause is stamped when the next round
runs; a round admitted before the episode finishes under the partial behaviour
(the Spaces of the unmapped Profile are left out, the apply loop's checks keep an
existing row from being created again, and a deletion of such a Space arriving
from the account is applied); Chromium keeps syncing the mapped Profiles for the
first 15 seconds; the reason is per pass, not per Profile.

### Starting over from a Mac that is not set up for sync

PHI-2002 (server contract: sync-service `docs/architecture.md`, "Reset sync from
a Mac that is not set up for sync"). A returning user whose enrolled Macs are all
gone and whose recovery code is lost can ask the server to delete the account's
sync data and start over from a Mac that holds no envelope. The old data stays
unrecoverable; the server only deletes after its own gates (every enrolled Mac
unused for 30 days, a fresh sign-in, a 48-hour cooling-off re-checked at
execution). This Mac never registers a device for the request: it is identified
by the operation UUID, its `device_key_id` and its public key, as a join request
is.

**Entry.** The join-method page (`KeyLayerPhase.chooseJoinMethod`) shows a third
choice, **Start over without the old data**, only when the account probe has
answered that the account exists (`GET /keys/v1/account` 200) while this Mac has
no envelope (`.needsJoin`), or when bootstrap answered `already_initialized`
(`KeyLayerViewModel.canStartOver`). The model also needs the account's journal
store, which only the setup window's model receives from the gate.

The choice is offered only where the sync server has the reset-request routes
(`KeyEnvelopeAPIClient.resetRequestsAvailable`). Both servers have them, staging
since 2026-12-01 and production since 2026-12-09 (sync-service with the routes,
the core-service reset notice and the Auth0 `auth_time` Action), so the switch is
true on every build: Canary, Debug and stable. It stays as the one switch for the
feature, because a server without the routes would answer 404 without a code and
leave an error page and a journal that cannot be cancelled. A request already
journaled is followed whatever the switch says.

The same flag gates the other half, a Mac set up for sync answering such a request
(next section): where it is false, `SyncResetApprovalCenter` makes no request to
`/keys/v1/reset-requests/*` from any of its triggers and answers nothing, so
no "Was that you?" alert and no Settings banner appear (its `requestsAvailable`
argument, defaulting to the flag).

**Flow** (`KeyLayerViewModel`, pages in `ResetRequestViews.swift`, copy in
`ResetRequestStrings`):

1. `.resetExplanation` states, in order: the account's data on the sync server is
   deleted and cannot be recovered; every Mac set up for sync must have been
   unused for 30 days; the user signs in again; nothing is deleted for 48 hours
   after the request, and the user then finishes on this Mac; a Mac set up for
   sync that comes online before then is asked first. **Learn more** opens
   `https://phibrowser.com/help/[<locale>/]sync/#start-over-without-the-old-data`
   (`SyncHelpLinks.startOverURL`, anchor `startOverAnchor`, provisional), with the
   same locale and browser-target rules as the recovery-code article.
2. Continue runs `AuthManager.reauthenticateInteractively()` (`.resetSigningIn`):
   Auth0 web auth with `prompt=login` and `max_age=0` through the external-browser
   provider, returning only after the new credentials for the same account are
   stored. It never touches the expired-session state machine
   (`reauthenticationState`) and never signs out: another account's sign-in
   answers `.wrongAccount`, a failure `.failed`, both back to the explanation
   with an inline error. Cancel on the page (or closing the window) calls
   `cancelOngoingWebAuthentication()`; `.cancelled` returns to the explanation.
   When the callback URL for the request reaches Phi, Phi activates itself and
   raises the window the sign-in started from (here the setup window): the
   browser that hands the callback over stays frontmost otherwise. The
   external-browser user agent (`AuthManagerExternalBrowserWebAuthUserAgent`)
   does this for every Auth0 sign-in, the ordinary one included, with the legacy
   `activate(ignoringOtherApps:)`, the only form macOS 14+ honours from an
   inactive app. After the user answered Safari's "allow this website to open
   Phi?" sheet, macOS 26.6.2 declined that call (staging, package 1102), so
   `CallbackForegroundReturn` falls back while Phi is not the frontmost
   application: at 0.3 s Launch Services activates the running app
   (`NSWorkspace.openApplication`, no new instance; the reopen event it sends is
   ignored once, so no login or browser window opens and no URL is delivered
   again) and the window is raised; at 1 s the Dock icon asks for attention.
   Nothing runs after 2 s. Each step logs its route and whether Phi was active
   and frontmost, and a last line logs the outcome.
3. The request: withdraw every pending join ticket for this device's exact public
   key (`AccountKeyManager.withdrawOutstandingJoinRequests`, the join rule; a
   withdrawal is not account activity), write the journal, then
   `PUT /keys/v1/reset-requests/{operation}` with `device_key_id`,
   `requesting_public_key` (base64), `name` and `platform`, the values a join
   request sends. Journal first, request second. A journaled operation whose
   answer was lost (Try again, or Continue on the explanation again) is first
   asked about with `GET`: the earlier `PUT` may have created it. If the server
   knows it, its status is handled as in the table and nothing is sent again;
   the journal keeps the operation. Only on 404 is the same operation sent
   again. A replayed `PUT` cannot stand in for the question: the server checks
   the age of the sign-in before it looks the operation up and compares the
   Mac's name with the first attempt's, so it refuses a request that exists
   with `stale_authentication` or `reset_request_conflict`. Sending a journaled
   operation again withdraws nothing: the earlier attempt already did, and the
   pending ticket for this key may by then be the request's own join row, which
   the join route's deny would end as `denied`.
4. `.waitingForReset(executeAfter)`: "You can finish starting over on this Mac
   from <date>. Nothing is deleted until you do…", with **Cancel request** and
   **Close**. Below the text, the verification code of this Mac's own key, under
   "A Mac set up for sync will ask whether this was you and show this code. Let this
   Mac join there only if the codes are the same." (`KeyLayerViewModel.startOverCode`,
   `StartOverCodeView`, drawn like the ordinary join's code by `VerificationCodeText`).
   The ready page (`.resetReady`) and the Settings row, pending and ready, show it
   too; the ended-request cards do not. It is computed from this Mac's device public
   key, the key the `PUT` sent (`AccountKeyManager.startOverVerificationCode`), only
   while the current device key id equals the journal's `deviceKeyID`; otherwise no
   code is shown. The Settings view model gets it through
   `SyncKeyController.startOverVerificationCode()`. The Mac set up for sync shows the
   same code before it lets this Mac join (next section). Close keeps the request. The page polls
   `GET /keys/v1/reset-requests/{operation}` every 60 seconds while open, and the
   window, when reopened, lands on this page and polls at once while the journal
   holds an operation.
5. Nothing is deleted at the date by itself. `POST …/execute` has one caller: the
   status read that **Continue** started, when it finds the request still pending
   at or after `execute_after` (`KeyLayerViewModel.pollResetOnce(continuePressed:)`).
   Continue is pressed on the `.resetReady` page or on the Settings row **Ready
   to start over**, which opens the window with that one read confirmed
   (`beginSetup(startOverConfirmed:)`). The press is an argument of that read and
   is kept nowhere: not in the model, not in the journal. So no earlier page, no
   earlier window and no failed write can stand in for it, and a read that could
   not reach the server, or an execute the server refused as `too_early`, leaves
   nothing that executes later.

   Every other status read that finds the request pending at or after its date
   shows `.resetReady`: the Settings row's title and text ("The waiting period is
   over. Continue to delete the old sync data and set up sync on this Mac.") with
   **Cancel request** and **Continue**; Continue is never the default button.
   That covers a waiting page left open across the date (in the window that made
   the request too), the ordinary **Set up sync on this device** entry, a
   reopened window, Try again on an error page, and a request whose cancel
   failed. The user may have found the recovery code or another Mac since
   asking; Cancel request returns to the join choices. Closing the window keeps
   the request.

**Journal.** `sync.resetRequest` in account defaults, beside
`sync.pairingEnrollment` (`SyncResetRequestJournalStore`, wired by
`PhiChromiumCoordinator` into `SyncKeyController.resetRequestJournal`). Version 1
holds `operationId`, `deviceKeyID`, `createdAtMs`, and, once the server has
answered, `executeAfterMs` and `joinRequestId`, so the waiting page and the
Settings row show the date without a network call and an approval opens the right
join row. Cancel and execute send the journaled `deviceKeyID`. Sign-out keeps the
journal (the request lives on the server regardless), and another account never
reads it. A Mac that unlocks with its own envelope drops a leftover journal and
withdraws the request best effort.

A request on the server that the journal no longer names cannot be seen or
cancelled from this Mac, while a journal that names a request the server does
not have is corrected by the next status read (404). So the journal is removed
only when the request is known to be over or absent, and these rules decide it:

- **One exchange at a time.** A status read, the request, a cancel and an
  execute, each with the journal change its answer causes, take turns per
  account (`SyncResetRequestExchangeGate.shared(forAccountID:)`,
  `store.exchanges`). An exchange keeps running after its window closes, and
  after a sign-out; the next window, Settings → Sync and the next sign-in to
  the same account start theirs only after it has ended, and get an answer the
  server gave later. Answers are therefore handled in the order the questions
  were asked. A turn lasts one exchange (bounded by the 45-second request
  timeout) and is never held across the fresh sign-in or the account probe.
- **After its window closed, an exchange records only what its own request
  did.** A `PUT` answered `pending` is journaled with its date (`restore(_:)`),
  a cancel or execute that succeeded clears the journal, a refused `PUT` of a
  new operation drops it. An answer to a question (`GET`) changes nothing: the
  next window asks again.
- **After a sign-out, a session writes nothing.** Each sign-in opens the
  account defaults anew (`Account.userDefaults`), and every write of
  `AccountUserDefaults` saves that instance's whole in-memory copy of the
  plist. A late write from the signed-out session would put its old copy back
  over everything the current session saved since, in every key. The store
  therefore refuses to write once its account object is no longer
  `AccountController.shared.account` (`mayWrite`). Nothing is lost: the journal
  was written before the `PUT`, so the next session finds the operation on
  disk, and its status read, which waits its turn, finds what the `PUT` did.
- **A removal names its operation** (`clear(operation:)`): an answer about one
  request never clears another.
- **A refused `PUT` drops only an operation it alone sent.** An operation an
  earlier attempt sent stays journaled through `stale_authentication`,
  `devices_active`, `reset_request_exists`, `device_known` and
  `reset_request_conflict`: that attempt may still create it. A later status
  read drops it on 404. `account_not_found` drops it at once: an empty account
  holds no request.
- Transport and server errors keep the journal.

What is left: a `PUT` that the server commits only after the client has stopped
waiting for it (the request timed out, or Phi quit), when a status read answered
404 before that commit and the user did not press Try again in between (Try again
sends the same operation, which finds or creates the request). The request is
then on the server without a journal. Nothing can execute it; an enrolled Mac
can answer it, and it expires 7 days after its date. Closing this needs the
server: `reset_request_exists` would have to name the operation when the
pending request is this device key's own.

| Where | Answer | Client |
| --- | --- | --- |
| `PUT` | 200 `pending` | Journal gets the date and join row; waiting page |
| `PUT` | 409 `devices_active` | "A Mac set up for sync was used on <last_active_at>…"; Back to join method; journal cleared for an operation sent only now, kept for one sent before |
| `PUT` | 409 `reset_request_exists` | "Another Mac already asked… from <execute_after>; … ask again from <execute_after + 7 days>"; journal as for `devices_active` |
| `PUT` | 403 `stale_authentication` | The fresh sign-in runs once more; a second refusal shows fixed copy. An operation journaled by this attempt is cleared (nothing was created) and the second attempt is a new operation. An operation journaled by an earlier attempt is kept: that attempt may still create it after the question answered 404, so the second sign-in asks about it again (`GET`), and if that sign-in is abandoned the journal stays for the next window, Try again or the Settings row |
| `PUT` | 404 `account_not_found` | Journal cleared; `.introduction` (first-device setup) |
| `PUT` | 400 `device_known`, 400 | Fixed copy; journal as for `devices_active`; with nothing journaled Try again starts from the explanation |
| `PUT` | 409 `reset_request_conflict` | Fixed copy; journal kept: the operation exists on the server with other input (it appeared after the question, and this Mac was renamed since); Try again reads its status |
| `PUT` | transport, 5xx | Fixed copy; journal kept; Try again asks about the operation (`GET`) and sends it again only on 404 |
| `GET` before a repeated `PUT` | any status | Handled as the `GET` rows below; nothing is sent |
| `GET` before a repeated `PUT` | 404 | The same operation is sent again |
| `GET` before a repeated `PUT` | 403 `not_requester` | Journal cleared; join method |
| `GET` before a repeated `PUT` | transport | Fixed copy; journal kept; Try again asks again |
| `GET` | `pending`, before `execute_after` | Keep waiting |
| `GET` | `pending`, at or after `execute_after` | The ready page; execute only in the read that **Continue** started (step 5) |
| `GET` | `approved` | Open the approved join row (`AccountKeyManager.pollJoin`), register, `verified()`, then pairing; journal cleared; nothing deleted |
| `GET` | `denied` | "Another Mac declined this request."; Back to join method; journal cleared |
| `GET` | `blocked` | The `devices_active` copy without a date; journal cleared |
| `GET` | `expired` | "This request ran out…"; **Start over again** returns to the explanation; journal cleared |
| `GET` | `cancelled` | Join method; journal cleared |
| `GET` | 404 | Journal cleared; the account probe runs again. In a window that has closed: nothing |
| `GET` | transport | The journal's date stays on the waiting page with an inline error; after **Continue**, the ready page with the error |
| execute | 200, 404 `reset_request_not_found` | Journal cleared; the account probe runs again, finds no account, and routes to `.introduction`. The requester never had sync state, so nothing local is cleaned |
| execute | 409 `too_early` | Keep waiting; the server's `execute_after` is shown and journaled; at that date the ready page again |
| execute | 409 `devices_active` | As for the `PUT`; journal cleared |
| execute | 409 `not_pending` | The status is read again and handled as above |
| execute | other | Fixed copy; journal kept; Try again reads the status and shows the ready page if the request is still pending |
| cancel | 200, 404, 403 `not_requester`, 409 `not_pending` with `cancelled` or `executed` | Journal cleared; join method |
| cancel | 409 `not_pending` with `approved`, `denied`, `blocked` or `expired` (another Mac answered after the last status read; review finding 2) | The answer stands, on every cancel entry (`AccountKeyManager.cancelSyncReset` answers `.ended(status)`). Setup (waiting and ready page): as a status read that found it would, without a second read: `approved` continues through the approved join (the journal's join row; one status read when the journal has none yet), the others show their page and clear the journal. Settings → Sync: the row shows that answer as the status read does (`approved`: "Request approved" with **Continue setup**, journal kept; the others with **Dismiss**) |
| cancel | 409 `not_pending` without a status | One status read (`GET`) decides as above; 404 there counts as withdrawn; a failed read keeps the journal and shows the cancel error |
| cancel | transport | Inline error; journal and page kept; the request is still not executed without **Continue** (step 5) |

**Settings → Sync.** While the journal holds an operation, the pane shows a
**Start over pending** row with the date (from the journal) and **Cancel
request** (`SyncKeyController.cancelResetRequest()`, the same cancel rules and
the same turn-taking). The row says "You can finish starting over from <date>."
Once
the journaled `executeAfterMs` has passed (`now >= execute_after`,
`DevicesSettingViewModel.StartOverPending`), the row reads **Ready to start
over**, says the waiting period is over and that continuing deletes the old sync
data and sets up sync on this Mac, and offers **Continue** beside **Cancel
request**. Continue opens the setup window with its first status read confirmed
(`ProfilePairingGate.requestPresentation(controller:startOverConfirmed:)`), so
it reads the status at once and executes as in step 5; nothing executes and no
window opens without that click. The pane never shows a second setup entry beside a row
that is itself the way forward (ruled 2026-12-06): the ordinary **Set up sync on this
device** card (`DevicesSettingViewModel.showsOrdinarySetupEntry`) is hidden while the row
shows a request with a date, pending or ready (it shows the date, the verification code and
**Cancel request**; Cancel request brings the card back), and while it shows an approved
request (**Continue setup** is the entry, below). It is shown for a request the server
ended otherwise (declined, refused, expired: setup is the next step) and for a journal
that holds no date yet (the `PUT`'s answer never arrived): only the setup window can
finish or repair that request, and if it is past its date there, setup shows its ready
page and deletes nothing until Continue (step 5). A pending reconfiguration still wins
over all of this. Before the date, the waiting page is therefore not reachable from
Settings → Sync; the row carries what it shows (date, code, Cancel request). The row reads the journal on every load (each time the pane
appears; closing the setup window reloads the pane), and while the pane is shown
one wall-clock timer flips it at the date, so a Mac that slept through it flips
on wake. The timer is a dispatch timer source with a one-second leeway;
`asyncAfter` lets the system defer a long delay by up to a minute, which left
the row showing a date that had passed. The timer stops when the pane
disappears.

The journal alone cannot tell that the request already ended on the server (an
enrolled Mac declined it, for example), and the row would then offer Continue for a
request that is over. So each pane load that finds a journal asks the server once
(ruled 2026-12-02; no timer): `DevicesSettingViewModel` calls
`SyncKeyController.readResetRequestStatus(isCurrent:)`, which takes the account's
exchange turn and sends one `GET /keys/v1/reset-requests/{operation}`, never a `PUT`,
an execute or a cancel. The answer counts only for the load that asked: a pane that
disappeared or reloaded meanwhile gets nothing, and nothing is written for it.

| Answer | Row |
| --- | --- |
| `pending` | Unchanged: pending, or ready by the journal's date |
| `approved` | "Request approved" / "A Mac set up for sync let this Mac join. Nothing was deleted. Continue setup to finish." with **Continue setup**, which opens setup the ordinary way; setup reads the status and finishes the approved join (table above). No Continue, no Cancel request (a cancel answered `not_pending` would drop the journal the join needs) |
| `denied` | The setup window's "Request declined" / "Another Mac declined this request." with **Dismiss** |
| `blocked` | The setup window's `devices_active` title and copy without a date, with **Dismiss** |
| `expired` | The setup window's "Request ran out" / "This request ran out. You can start over again." with **Dismiss** |
| `cancelled`, 404, 403 `not_requester` | The journal is cleared for that operation in the same turn, as the setup window does; the row goes and the ordinary setup card comes back |
| transport, 5xx, signed out, unknown status | Unchanged; the journal is kept |

**Dismiss** (`SyncKeyController.dismissResetRequest(operation:)`) clears the journal
for that operation only, in its own turn; a terminal request never becomes pending
again, so this cannot strand a live one. While an answer is shown the row offers no
Continue and no Cancel request, and the ordinary **Set up sync on this device** card
is shown. Every write goes through the store, so `mayWrite` applies.

Dates shown to the user use the user's locale (`ResetRequestStrings.formatted`),
never the wire's RFC 3339. Logs carry the operation id, statuses and error codes
only. A Mac set up for sync answers the request as the next section describes.

### Answering a request to start over on a Mac that is set up for sync

> The app answers through the data core now. The "Was that you?" alert, the code step and the
> banner keep the texts, buttons and rules described here; when the request is read, what closes
> the alert and which code does it are in [Phi data core integration](phi-data-core.md),
> "Starting sync over".

PHI-2002, the enrolled side (design §3.5 and §3.7). When another Mac has asked to
start over, a Mac that holds the account key is asked "Was that you?" and can let
that Mac join instead, decline, or leave the question open. Nothing here deletes or
changes local sync state, and nothing here can make the server delete sooner: a Mac
that comes online is account activity, so the server refuses the deletion at expiry
whether or not anyone answers (`blocked`).

**Owner.** `SyncResetApprovalCenter`, owned by `SyncKeyController`
(`resetApprovals`), so it shares the account and key lifetime and `retire()` stops
it. It asks only while this Mac holds the account key (`manager.currentARK != nil`);
a Mac without it sends no request, and a pending request whose `device_key_id` is
this Mac's own is ignored. Approval and decline go through `DeviceApprovalService`.
On a build whose sync server has no reset-request routes
(`KeyEnvelopeAPIClient.resetRequestsAvailable` false; no build today) it asks
and answers nothing at all (`requestsAvailable`; see the gate in the previous section).

**The pending check.** `GET /keys/v1/reset-requests/pending` (200 the request, 204
none), single-flight: a trigger that arrives while a check is in flight shares its
answer, except a trigger that carries news from the server (second review, finding B):
the SSE `account` event, the stream's `ready` and the re-read after an answer
(`Trigger.needsALaterRead`). The read in flight may have been answered before that news,
so such a trigger waits for it and is then answered by one more read that started after
it; every such trigger arriving during one read shares that single follow-up. Unlock
(launch, wake), Settings (opened, or its 3-second poll) and the fallback tick carry no
news and share the read in flight. A failed read keeps the last known request and prompts nothing. Triggers:

| Trigger | Where |
| --- | --- |
| SSE `account` event (`reset_requested` or `reset_resolved`) | `PhiSyncInvalidationParser` returns `.account(kind)`; the coordinator hands `PhiSyncAccountNotice.event` to `PhiChromiumCoordinator`, which calls `check(.accountEvent)`. No data pull is scheduled |
| A silent unlock that lands in `.unlocked` | `SyncKeyController.silentUnlockAndResolveOnce`, off the mapping pass's path |
| Settings → Sync loads or polls its device list (every 3 s while open) | `DevicesSettingViewModel.refreshResetApproval()`, through `checkResetRequest` |
| A native fallback tick while SSE is unhealthy (the 60-second cadence) | `PhiSyncInvalidationCoordinator.tick()` hands `.fallbackPoll`; a healthy stream's 300-second tick does not ask |
| The SSE stream reaches `ready` (every connection, review finding 3) | The coordinator hands `PhiSyncAccountNotice.streamReady` right after requesting the data catch-up; `check(.streamReady)`. The service keeps no event log, so an `account` event sent while this Mac slept or was offline is lost, and a reconnect that reaches `ready` before the 60-second fallback tick would otherwise not ask until the next trigger. The check goes through the center's single-flight, never delays or fails the data pull, and a failed one only logs |

**The alert.** When a check finds a request this process has not prompted for
(`SyncResetPromptLedger`, process-wide, so a rebuilt controller does not prompt
again), `SyncResetApprovalAlertPresenter` schedules an app-modal `NSAlert`: "Was
that you?", the requesting Mac's name and platform, the request date and the date from
which that Mac can delete the data (`execute_after`; nothing is deleted at that date by
itself, the requesting Mac must press Continue, see step 5 above). Like the setup window, the modal session is entered from a run-loop
callout, never from a main-actor task; unlike it, only in `.default` mode, so the
alert waits for any other modal session to end instead of stacking on it. When it
comes up it first checks that the request is still the pending one. Buttons:

| Button | Effect |
| --- | --- |
| **Yes, let that Mac join** | The code step below first; only after the user confirms the codes are the same, `DeviceApprovalService.approveResetRequest`: the existing `POST /join-requests/{join_request_id}/approve`, sealing the in-memory ARK to the request's `requesting_public_key` exactly as an ordinary approval does, with this Mac as resolver, after the cross-check below. Success: "That Mac can now set up sync. Nothing was deleted." |
| **No, it wasn't me** | `POST /reset-requests/{operation}/deny` with this Mac's `device_key_id`, then "Someone may have access to your account." with **Open Account Page** (`SyncHelpLinks.accountPageURL`, the account host of this build) |
| **Not Now**, Escape | Decides nothing. The alert is not shown again this launch; the banner below carries the request |

**The code step after Yes** (ruled 2026-12-02; this supersedes the design's §8 e, "no code
on Yes", for this step). Without a code this Mac would seal the account key to whatever
public key the server names. The code is the short fingerprint of the requesting Mac's
public key (`PhiKeyCrypto.verificationCode(forPublicKey:)`, the ordinary join's code),
computed locally on both Macs: this Mac from `request.requestingPublicKey`
(`DeviceApprovalService.verificationCode(for:)`, the same bytes `approveResetRequest`
compares and seals to), the requesting Mac from its own device key. Equal codes show that
the key this Mac got is the key the requesting Mac made. They also stop a mistaken **Yes** on
a request the user did not make: no Mac in front of them shows that code.

After **Yes** (in the alert or the banner's **Approve**; one path,
`SyncResetApprovalCenter.answer(.approve, to:)`) and before anything is sent, the presenter
shows a second app-modal alert, "Check the code": the code alone (large, monospaced), with
"“<name>” shows this code on its start-over page or in Settings → Sync. Let it join only if it
shows the same code. If the codes are different, cancel, then decline the request in Settings
→ Sync." Buttons: **Same code, let it join** (no key equivalent; Return presses nothing) and
**Cancel** (Escape). It is scheduled like the first alert (run-loop callout, `.default` mode
only, never stacked) and first checks that the request is still the pending one; if not, it
shows nothing and confirms nothing. **Cancel** decides nothing, exactly like **Not Now**:
nothing is sent, the request stays pending and the banner keeps offering it. Without a
presenter nothing is approved.

**Approval safeguards** (security review, kept with the code step):

1. *Cross-check before the ARK leaves.* `approveResetRequest` reads
   `GET /reset-requests/pending` again and refuses unless it is the same operation with the
   same `device_key_id`, `requesting_public_key` and `join_request_id` as the request the
   alert or banner showed (`ResetApprovalCheckError.noLongerPending` when there is none or
   another one, `.mismatch` otherwise). It then reads `GET /join-requests/{join_request_id}`
   and refuses (`.mismatch`) unless that row is `pending` and its `requesting_public_key` is
   byte-equal to the request's. A refusal sends nothing, shows the error copy below, logs only
   the operation id and the error type, and leaves the pending state as the server reports it.
2. *Yes is never the default.* The alert has no default button: **Yes** has no key equivalent,
   Return presses nothing, and Escape is **Not Now**. The banner's buttons carry no keyboard
   shortcut.
3. *Say what Yes does.* The alert's text says "Choose Yes only if you asked for this on that
   Mac: that Mac then gets access to your synced data, and nothing is deleted."; the banner
   says "Approve only if you asked for this on that Mac: that Mac then gets access to your
   synced data."

The code step closes the gap the security review named: without it this Mac trusted the
requesting public key the server presents, and the cross-check, which compares server answers
with each other and with what was shown, could not detect a server that substitutes that key
consistently. A substituted key now shows a code the requesting Mac does not show. What is
left is the code's length (the ordinary join's code, same strength) and a user who confirms
without comparing.

A failed answer shows the pane's approval error copy (no account key: "This device
isn’t unlocked yet."; `not_pending`, a missing join row or a request no longer pending: "That request
already expired."; otherwise, including a mismatch, the request-failed copy) and leaves the request pending. After
any answer the center reads the pending request again with a fresh GET.

**Settings → Sync.** While the pane is unlocked and a check answers a request, a
banner above the device list shows the same facts with **Approve** and **Decline**,
which run the same answers and show the same outcome alerts. The request's own join
row stays in the waiting-for-approval list with its real expiry (`expires_at`) and
"Asked to start sync over. Answer above." in place of a verification code (the banner's
**Approve** shows it in the code step) and without buttons. Once the request resolves (answered here or in
the alert, withdrawn, expired) its join row leaves the list together with the
banner and stays out while a pending-list load still returns it, so it never
shows as an ordinary join with a code and **Approve** (staging, package 1102).

**After the request's date only Decline is offered** (review finding 4). The request's
join row expires on the server at `execute_after` (the join approve route refuses an
expired row with 409 `join_not_pending`; sync-service `internal/data/keys_join.go`,
`ApproveJoinRequest`, `joinUnexpired`), while the request stays pending for 7 more days
and its deny route has no date guard (`DenyResetRequest` in
`internal/data/keys_reset_requests.go` checks only the enrolled device and `pending`).
So an enrolled Mac that comes online in that window cannot let the other Mac join:
`SyncResetApprovalCenter.canApprove` is false from `execute_after` by the local clock
(the client has no server time) and, whatever the clock says, once an approval was
refused with `join_not_pending`, or the join row read before sealing answered `expired`
(the server computes it on read; `ResetApprovalCheckError.joinRowExpired`, second review,
finding C), while the request is still pending. Both show "That request already
expired."; a join row read as `approved` or `denied` (answered or withdrawn meanwhile)
shows the same "no longer pending" copy without closing anything; a different public key
or an unknown status stays a mismatch with the request-failed copy. Then the alert has
no **Yes**: it says "“<name>” asked to start sync over, and the time to let it join from
this Mac has passed. If that was not you, decline now to keep your synced data. If it was
you and you want to keep your data, cancel the request on that Mac, then set up sync there
again and approve it in Settings → Sync on this Mac." with the decline (no key
equivalent) and **Not Now** (Escape). The banner says "“<name>” asked to start sync over.
It can no longer join from here. Decline if this was not you." with **Decline** only. An
approval that still arrives (an alert left open across the date, the waiting list) is
refused before the code step. The waiting list has no row for it: the server's pending
join list leaves out expired rows. Before the date nothing changes.

**An ordinary Approve never skips the code step** (review finding 1). The join list
carries nothing that marks a start-over request's row (sync-service's
`GET /keys/v1/join-requests?status=pending` items are `request_id`, the public key,
name, platform, status, `created_at`, `expires_at`; a reset row differs only in a long
`expires_at`, which a staging cooling-off can shorten below 15 minutes, so it is not
used; a server marker would be a follow-up). So the pane's own banner read can lose
the race with the list or fail, and the row then shows the ordinary **Approve**. The
rule therefore lives at the approval itself: `DeviceApprovalService.approve`, the only
ordinary approval, reads `GET /keys/v1/reset-requests/pending` afresh before sealing
(never a cached answer) where the routes exist. The request's join row throws
`ResetApprovalCheckError.startOverRequest`, which `SyncResetApprovalCenter.approveJoin`
(the pane's `approveJoinAction`) turns into the same path as the alert's **Yes** (code
step, re-checks, seal); a failed read approves nothing and the pane shows the
request-failed error with the row left as it was. Its only caller is the waiting
list's **Approve** (`DevicesSettingViewModel.approve`). Builds without the routes
approve as before, without the read. **Deny** is its twin (second review, finding A):
the join deny route would also end the linked start-over request, but with no resolver
(not account activity) and without this Mac's compromise warning. So
`DeviceApprovalService.deny` classifies the row with the same fresh read; the request's
join row throws `startOverRequest` and `SyncResetApprovalCenter.denyJoin` (the pane's
`denyJoinAction`, called by the waiting list's **Deny**, `DevicesSettingViewModel.deny`,
its only caller) takes the request's own decline: `POST /reset-requests/{op}/deny` with
this device's key id, then the compromise warning, as the alert's **No**; a failed read
denies nothing and shows the request-failed error. In addition, each load publishes the waiting
list only after the running banner read has settled, so a request's row does not first
appear as an ordinary one; the load itself does not wait for it (a slow read must not
hold back the device list).

**Join expiry.** `JoinRequestSummaryDTO` and `JoinRequestDTO` decode the optional
`expires_at`; `DeviceApprovalService.listPendingApprovals` and
`AccountKeyManager.pollJoin` use it as the deadline and fall back to `created_at`
plus 15 minutes for a server that predates it (`JoinRequestLifetime`).

No `UNUserNotificationCenter` notification is posted. Logs carry the operation id,
the trigger and error codes; never the requesting Mac's name.

### Pairing page plan

After both loads succeed, the wizard decides once which pages to show
(`PairingFlowPlan`, a pure function of the loaded candidates and the preview).
A page shows only when it asks the user something:

| Page | Shown when |
| --- | --- |
| Sync method | The account is not brand new and this Mac has replaceable data (see "Sync method and replacing this Mac's data") |
| Profiles | A non-default local Profile is unmapped; or the local Default is unmapped, has no readable account default to be fixed to, and any unclaimed account Profile exists (readable or not: an unreadable one may be the account default, so the Default is never registered without the page); or a readable unclaimed account Profile cannot be created on this Mac. With an incomplete preview, also whenever the page would list anything |
| Spaces | A non-default pairable local Space exists. With an incomplete preview, also when the Profiles page would list nothing |

- A brand-new account (created by this flow, a complete preview, no account
  Profiles and no account Spaces) shows no page: every local Profile registers
  and every local Space is added as new.
- When no page shows, the wizard completes on its own. It shows the submitting
  status page from the start, titled "Setting up sync…" because the user made no
  choices (the view model derives this from the plan: `autoCompletes`, so any
  fallback that reveals a page switches back to "Applying your choices…"), and
  the submission preflight still re-reads the account; there is no exception to "every submission preflight fetches new
  candidates". An incomplete preview never completes on its own and never
  decides Profiles automatically.
- When the Profiles page is hidden, its decisions are automatic: the local
  Default takes its fixed account default or registers, and every readable
  unclaimed account Profile is created on this Mac (never the authoritative
  account default). A Mac with only default data that joins an account with
  data therefore sees no page, and the account's Profiles and Spaces appear.
- When the Spaces page is hidden, the Profiles page's primary button is Finish,
  and Retry after a failed Space step submits again behind the status page.
- Back from the Spaces page appears only when the Profiles page is shown. A
  preflight that finds changed candidates, or a failed Profile step, always
  returns to the Profiles page and adds it to the plan. So does a submission
  behind the status page that is refused without starting (a superseded or busy
  session): the status page never stays up with nothing running behind it.
- The step bar lists only the pages the plan shows for the selected method,
  numbered in order. It keeps its height while loading and when no page shows.
- The Profiles and Spaces rules above are the merge path. When the sync method
  step shows, it comes first, and the wizard does not complete on its own even if
  merging would ask nothing more.

### Sync method and replacing this Mac's data

The sync method step asks how this Mac joins an account that already holds data:
**Merge this Mac with your account** (the default, marked Recommended), or **Use
your account's data**, which replaces this Mac's Spaces, bookmarks, pinned tabs,
URL rules and synced settings with the account's. There is no option that
overwrites the account with this Mac's data.

**When it shows.** The local data reset is available (without it the option is
never offered, so a Retry can never loop on a reset that cannot run), the account
is not brand new, and this Mac has replaceable data: a non-default user-assignable Profile, a non-default pairable Space, or any
bookmark (other than the empty per-Space roots), bookmark folder, pinned tab or
URL rule. The counts come from the reset's own inventory
(`PhiLocalDataReset.inventory()`, reached through the setup window's host), so
they match exactly what "use your account's data" removes. When the inventory
cannot be read, emptiness cannot be proven and the step shows. The agent fallback
Profile, agent Spaces and Incognito Spaces never count. A Mac with only default
data never sees the step; the merge path then decides everything automatically.

**The page.** A comparison card shows one line per side, for example "This Mac ·
2 profiles · 4 Spaces · 130 bookmarks · 8 pinned tabs · 3 URL rules" and "Your
account · 1 profile · 6 Spaces · 120 bookmarks · 8 pinned tabs · 3 URL rules". This Mac's
Spaces include the default Space; the account's Profiles are its unclaimed
Profiles plus this Mac's Profiles already mapped to it, and its Spaces include
the default Space the preview leaves out. The account's bookmarks, pinned tabs and
URL rules are the pairing preview's counts (see "Enrollment and setup"); a kind the
preview could not count is listed by name ("Bookmarks"), never as zero. The
confirmation's "Downloaded from your account" card uses the same counts. Below are the two
radio cards; the arrow keys move the selection, and Return is the footer's
primary button.

- With **Merge**, the primary button is Continue to the Profiles or Spaces page
  the plan shows, or Finish when neither shows (the automatic merge decisions
  are then applied behind the status page). Back from the first merge page
  returns to the method step.
- With **Use your account's data**, the step bar reads "1 Sync method · 2
  Confirm" and Continue opens the confirmation page. Nothing is written by the
  method step or by Continue.

**The confirmation page** lists what is removed from this Mac and what is
downloaded from the account. The "Removed from this Mac" card names the
Profiles the account has none for (non-default and not matched by name) in one
row, "1 profile: Scratch" or "2 profiles: Scratch, Work2", captioned "Its (Their)
history, extensions and site data on this Mac are deleted too.", then non-default
Spaces (whose open tabs close), bookmarks, pinned tabs, URL rules and synced
settings; rows with nothing to remove are hidden. There is no per-Profile
choice: "use your account's data" always deletes every such extra Profile with
its Chromium data, and whoever wants to keep a local Profile chooses Merge
(decided 2026-10-20, superseding the earlier keep-or-delete picker). A
name-matched Profile adopts its account Profile and is never deleted; the
Default is never deleted. The
footer has "Replace this Mac's data" (bordered, no keyboard shortcut) left of
Back, which takes Return and is disabled while the preflight runs. If the local
Default is unmapped and the account has Profiles but no readable default one,
Replace is disabled with a note pointing to Merge or Finish later: the Default
could otherwise register a second account default.

**Replace sequence** (`PairingWizardViewModel.replaceLocal`), inside the same
single submission as a merge:

| # | Step | On failure |
| --- | --- | --- |
| 1 | Preflight: reload the account's Profiles and Spaces and compare only the account side (account Profiles, account Spaces, the preview's skipped count) and the set of extra local Profiles, minus those being deleted. Local Spaces are not compared: they are what the replace removes, and a Retry after a partial reset would otherwise never match. The footer shows a progress indicator | A change returns to the confirmation page with fresh data, including a fresh list of the Profiles to delete; nothing is written. A failed load shows an error whose Retry runs the sequence again |
| 2 | The status page "Replacing this Mac's data…" shows; closing, Escape, Finish later and Remove are refused while it runs | — |
| 3 | The resume marker `sync.pairingLocalReset` is written with the Profiles to delete. Nothing local has been removed or created yet | Error "Couldn't finish setting up sync. Nothing was lost…", Retry |
| 4 | The local reset (`PhiLocalDataReset.clear`, see the next section) | Error "Couldn't finish replacing this Mac's data. Retry picks up where it stopped…", Retry |
| 5 | The default Space must be the only pairable Space left; no Space mapping is written (the default Space keeps its constant identity) | Treated as an unfinished reset: the same error, Retry |
| 6 | Profile decisions: the Default and name-matched Profiles adopt, every readable unclaimed account Profile is created on this Mac; the extra Profiles being deleted get no decision (on a resumed replace, an extra Profile created after the marker was written registers instead, see below). A rerun skips what an earlier attempt applied: an adopted or created Profile is mapped, so the candidate load no longer offers it, and a decision already applied is treated as done. After the decisions succeed, the reviewed snapshot is advanced by reloading the candidates (a failed reload falls back to predicting them), so a Retry preflight does not read this progress as an account change | "Couldn't finish replacing this Mac's data…"; the marker stays; Retry |
| 7 | Enrollment completes once every remaining local Profile is mapped (a Profile whose deletion failed blocks it), which clears the marker; then the mappings resolve and the window closes | "Couldn't finish replacing this Mac's data…"; the marker stays; Retry |

"Nothing was lost" applies only to the preflight and a failed marker save. From
step 4 on, local data may already be gone, so every failure reports the replace as
unfinished. The Profile decisions run after the reset, never before it (decided
2026-10-20 after acceptance SYNC-P22): a Profile created just before a force-quit
can be left half-persisted by Chromium (its directory without `Preferences`, absent
from `Local State`) while its Phi row and mapping are durable, and the reset is the
long, interruptible part of the replace. The extra Profiles are deleted before the
account's Profiles are created, so a created Profile never collides with one being
deleted.

Every step is idempotent, so Retry reruns the whole sequence and picks up where
it stopped. The account's data lands with the first replay after the gate opens
(see "Pairing and initial catch-up"); the Sync pane shows the initial sync in
progress, which can take a few minutes for a large account.

**Leaving and resuming.** Finish later (or Escape, or closing the window) on the
method step or the confirmation discards the selected method; the
next setup starts at the method step with Merge selected. Leaving from an error
page after step 3 is allowed (an offline Mac must not be trapped) and keeps the
marker. While a marker exists for this device key, every later setup opens
directly on the confirmation page, locked to "use your account's data" with no
Back; Replace resumes the sequence. A resume after a crash between the reset and
enrollment finds no extra Space left and the account's Profiles possibly partly
adopted or created; its preflight compares against a fresh load taken by that
setup, and its Profile decisions cover only what is still unmapped. The marker's Profile list is authoritative:
the locked page names exactly the marker's Profiles still on this Mac, and only
they are deleted. A Profile created on this Mac after the marker was written is
not listed and not deleted; it is registered with the account. Without
the marker, a restart after a partial reset would offer a merge that unions the
leftovers into the account. **Remove this device from sync** stays available on
the error page; after a partial reset it leaves a partly emptied, unpaired Mac,
which is the user's explicit choice, and the confirmed cleanup clears the marker.

The re-drive that rescues a stuck load never restarts the method step, the
confirmation, the replace status page or its error page.

### Replacing this Mac's data at pairing

"Use your account's data" empties this Mac's Phi data before enrollment completes,
so the first replay lands the account without merging. The reset is
`PhiLocalDataReset`, reached through `SyncKeyController.localDataReset()`; the
setup wizard calls it in step 4 of the replace sequence above and reads its
inventory to decide whether the sync method step shows.

The reset runs only while the device is unpaired, which is what makes it safe:
no data round runs before enrollment completes, so none of its deletions is
published. It fails closed, with a typed error and before changing anything, unless
all of these hold:

| Precondition | Meaning |
| --- | --- |
| Unpaired, usable session | The enrollment is not paired; the controller is unlocked, not retired, on the current account, not running a removal or account reset, and no reconfiguration is pending. Leaving the account and replacing this Mac's data are mutually exclusive: the setup window also disables its footer while its removal or reset request is in flight |
| No sync history | No Space or Profile cursor with an account entity, no progress marker or store birthday, no bookmark, pin or rule cursor with an entity or baseline, a readable and empty Profile deletion journal |
| Nothing running | No import into any Space; no agent task in a Space the reset deletes or in any Space of a Profile it deletes |
| Profiles | The Profile list is readable; the Default Profile and non-assignable Profiles (the agent fallback) are never deletable; every Profile being deleted is unmapped |

The unpaired/session and import checks are repeated before every destructive step.

The steps, in order:

1. The default role is written to `default-space` directly, so no hand-off runs
   when the other Spaces go.
2. If the `default-space` row is missing, it is recreated on the Default Profile
   with its bookmark root. The store must keep one user Space, and the ordinary
   first-launch bootstrap refuses to resurrect the row while other Spaces exist.
3. If `default-space` is bound to a Profile being deleted, it is re-bound to
   the Default Profile and its windows are settled before anything else happens:
   a parked ghost of it is dropped, a slot showing it replaces its window in place
   on the Default Profile without animation, a background window of it is closed,
   and the reset waits (bounded) until no window of it remains on the old Profile.
   The row is committed before the windows, so a rebind whose windows did not
   settle leaves the row on the Default Profile; this step also runs when any live
   window of `default-space` is still on a Profile being deleted, so a rerun
   settles those windows again.
4. In one transaction: every pinned-tab row in every scope (dormant copies
   included), every bookmark and folder except the canonical per-Space roots, and
   every URL rule row are deleted. Rules are hard-deleted, soft-deleted ones
   included: a Space deletion only soft-deletes its rules, and a soft row could be
   revived by landing.
5. Every other user Space is deleted with its windows and tabs, through
   `SpaceManager.deleteSpaceForPairingReset`. It reports a result instead of
   refusing silently, never shows an alert (an import is a refusal), retreats
   without animation and always to `default-space`, and gives up after 30
   seconds with a typed failure. A timeout before the window close reached the
   cascade abandons the deletion: the late close callback deletes nothing (so
   no sync deletion intent can come from it), and the Space is no longer pending,
   so a rerun retries it. A Profile being deleted loses its agent
   Spaces with it (they are device-local and its Chromium data goes anyway); the
   agent Spaces of kept Profiles and Incognito Spaces are untouched. The default
   Space is emptied, never removed; its open tabs stay.
6. Only after that, each Profile the user chose is deleted with
   `ProfileDeletionSync.pairingReset`: no journal, no tombstone, its local rows
   removed (a failed cleanup fails the deletion), its Chromium profile directory
   deleted. The reset first waits (bounded) for the deleted Spaces' windows to
   close and fails closed if a window is still bound to the Profile; a mapped
   Profile, or one a Space row still binds, is refused. A Profile Chromium no
   longer lists was deleted by an earlier attempt: only its leftover store rows
   are swept, so a crash between the two converges on the next run. Before the
   first deletion, every Profile still listed is excluded from registration (see
   "Chromium account and key lifecycle"), so no mapping pass registers it once
   enrollment completes.
   Kept Profiles end with zero Spaces, which is a valid state; no placeholder
   Space is created, because one would be published as a new account Space.
7. Space mappings for rows that no longer exist are removed, and the settings
   adoption state is cleared: the cursor keys (`hasAdopted` included) and the
   per-key sidecars, never the values. The first pull then adopts the account's
   settings wholesale; keys the account lacks keep their local value.

The reset then verifies its postconditions: nothing left to count, `default-space`
is the only user Space and is not bound to a deleted Profile, no agent Space of a
deleted Profile remains, the chosen Profiles are gone from Chromium and from the
store, no Space mapping other than `default-space` remains, and the device is
still unpaired without sync history. Every step re-reads state and skips work
already done, so a rerun after a crash or a failed step converges. The counts
(`LocalStore.phiDataCounts`, surfaced as `LocalPhiInventory`) cover exactly the
rows the reset deletes, so a fresh install (default Space, Default Profile, empty
bookmark roots) counts as empty. A failed count read is an error, never zero.

The account-scoped defaults key `sync.pairingLocalReset` records a started reset:
`{v: 1, deviceKeyID, deleteProfileIds, startedAtMs}`. It is separate from
`sync.pairingEnrollment`, which is rebuilt on every write. A marker from another
device key is ignored. It is cleared whenever a paired enrollment record is
persisted or loaded (completion, legacy verification, the launch after a crash
between the two writes) and by the confirmed local cleanup (device removal and reconfiguration), which fails and
keeps its journal if the marker cannot be removed. Deferring setup never clears
it. An account switch needs no clearing: the key lives in that account's own
defaults.

### Profile pairing and the default profile

Each account Profile's key travels in an envelope sealed with the ARK:
`{"v":1,"key":<base64>,"name":<string>,"default":<bool>}`
(`ProfileKeyManager.sealProfilePayload` / `openProfilePayload`). The server stores
it opaquely. `"default"` is additive: every registration writes it, `true` only
for the registering device's Default Profile (`LocalStore.defaultProfileId`),
`false` for any other. An envelope without the key was written before the flag
existed and reads as unknown (`RemoteProfile.isDefault == nil`), never as false.
Older clients ignore the key.

Legacy envelopes of this Mac's own mappings are backfilled best effort. After
every mapping pass that reaches its announcement, and after every auto-create
refresh that read the account listing (the periodic sync round reaches the key
layer only through that refresh, including when nothing is missing),
`SyncKeyController` starts one single-flight backfill over the local Profiles
that have a persisted mapping (`ProfileKeyManager.backfillDefaultFlag`, main-actor
isolated because its fence reads controller state). A local Default provides evidence for
`true`; ordinary locals fill a missing flag with `false`. True wins across devices:
`false` may be promoted to `true`, never the reverse. Unmapped account Profiles
stay unknown; this Mac cannot infer their role from a name. Only other devices'
pairing reads the flag: this Mac's rounds, Chromium key delivery and Space landing
never read its own mappings' flag, so the backfill never blocks startup or sync,
never withholds Chromium keys, never holds or delays the pass announcement and
never changes the pass result or failure category. A failure is logged once per
uuid per session (8-character prefix) and the next pass retries. A uuid confirmed
to carry the flag is not fetched again in the same session; a changed mapping for
that Profile re-checks it.

`PATCH /keys/v1/profiles/{uuid}` conditionally replaces an envelope using the
exact old ciphertext in `expected_profile_key_envelope`; PUT stays create-only.
The client preserves the Profile UUID, key, name and unknown payload fields; 409
means re-read and merge again, at most three attempts per backfill
(`metadataConflict`, transient). A 404 on GET leaves the missing identity to the
existing mapping repair; no key or UUID is minted. Account retirement,
cancellation and a changed mapping fence each write. Deploy the service endpoint
first; a client talking to a service without it only leaves its legacy envelopes
unknown (failures are logged and retried), and sync is otherwise unaffected. The
backfill upgrades known mappings; envelopes owned only by devices that have not
upgraded stay unknown.

Rule: a device's Default Profile pairs only with the account's default Profile.
Exactly one account default is authoritative on a Mac: the one its Default is
mapped to with the uuid still in the account listing, or, in the pairing sheet,
the first readable account default in the listing, which the Default's row is
fixed to (shown in place of a picker; only with no readable account default does
the Default keep a picker over the legacy Profiles it may take). Two devices
that complete first pairing concurrently each register a default; every account
default other than the authoritative one is demoted to an ordinary Profile on this
Mac (offered to other locals, creatable, auto-created) and the conflict is logged
(`AppLogWarn`, metadata only). Nothing is hidden or left unclaimable, so Spaces
bound to the other default still land.

| Remote | Local Default | Other local |
| --- | --- | --- |
| Authoritative account default | Fixed: the Default's row shows it, whatever its name | Never; never created as a new local |
| Other account default (demoted) | Never while a readable account default is fixed | Allowed, like any Profile |
| `isDefault == false` | Never | Allowed |
| `nil` (legacy / unknown) | Allowed (picker, only with no readable account default) | Allowed |

`ProfilePairingModel` applies it to every picker, preselection (the local Default
is decided first and takes the first unclaimed account default, otherwise a name
match among the remotes it may take), "Assign to" option, "Create on this Mac"
option and decision; `fixedDefaultRemote` pins the local Default's selection so a
stored "Register as new" or legacy choice for it reads back as the account default
and no sheet can mint a second one. Rows for the local Default and the
authoritative account default carry the Default badge. `adoptRemoteProfile`
refuses a known non-default for the local Default with
`ProfileKeyManagerError.defaultMismatch` before writing anything; the pairing sheet
shows a fixed error and reloads. Which default is authoritative is the callers'
knowledge, so the write boundary does not police the other half.

Background mapping follows the same rule. A local counts as mapped only while its
persisted uuid is in the round's account listing, so a mapping whose envelope is
gone never keeps the local Default from claiming the live account default (and a
third uuid is never registered for it). How auto-create reads the missing
envelopes depends on whether the local Default is free (user-assignable and
without a live mapping). When it is not, the round streams in uuid order with
the per-round cap checked before each read, so it reads at most
`maxAutoCreatesPerRound` envelopes it then acts on; claim order is irrelevant
because any flagged default is demoted. When it is free, the round first scans
the missing envelopes with at most `candidateScanWidth` (3) reads in flight and an
overall `candidateScanDeadline` (10 seconds), then claims flagged account
defaults first and everything else after, uuid order within each group, under
the same cap. A read error or the deadline makes the scan incomplete (an
envelope that does not open is a known non-candidate, not incomplete). While the
scan is incomplete or a flagged account default is among the candidates, no
unflagged Profile may take the local Default that round, even if the flagged
default's own adopt fails; the Default stays free and the next round retries.
Otherwise a free local Default adopts an account default regardless of name (the
first by uuid among several), and a known non-default never takes it. Once the
Default is live-mapped, any other account default is twinned by name or created
like an ordinary Profile, and its conflict is logged once per uuid.

## Shared device item

This section is current: since 2026-12-27 the item is fed by the Rust core's state and no longer
by the legacy key layer. The stored format, the names, the epoch and its rules are unchanged, so
an item and an epoch that an earlier version left go on.

Since 2026-12-01 Phi Browser mirrors this Mac's sync device identity and state
into one Keychain item that Athena reads, so that Phi Browser and Athena on one
Mac are one device of the account and share its key (design: athena
`docs/design/athena-sync-design.md`, sections 4.1 to 4.4). Phi Browser keeps its
own device key item unchanged and is the only writer of the mirror; the
Keychain cannot make Athena read-only, so that is a rule of Athena's code. The
names below are a stored format another app reads and must not change.

| Thing | Release | Canary (`NIGHTLY_BUILD`) |
| --- | --- | --- |
| Keychain access group | `87DQ3HMK5G.com.phibrowser.sync` | `87DQ3HMK5G.com.phibrowser.canary.sync` |
| Item | generic password, service `com.phibrowser.sync.shared-device`, account `device-v1:<sub>` | same |
| Change signal | Darwin notification `com.phibrowser.sync.shared-device.changed` | `com.phibrowser.canary.sync.shared-device.changed` |

The group is listed in `keychain-access-groups` after the existing entry
(`Resources/PhiBrowser.entitlements`, `Resources/PhiBrowser-Canary.entitlements`),
so the app's default group, the first entry, does not change. The open-source
entitlements do not claim it. The item is in the data-protection Keychain, not
synchronizable, with the class of the device key item
(`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), and every query names the
group, because an add without one lands in the default group. Its service is
not `com.phibrowser.sync.device-key`, so `DeviceKeyStore`'s queries, which name no
group and so search every group the app claims, never match it.

The value is one UTF-8 JSON object:

```json
{"v":1,"account":"<sub>","device_key_id":"<id>","x25519_private_key":"<base64 of the 32 raw bytes>","enrolled":true,"setup_complete":true,"epoch":1764576000000}
```

| Field | Written from |
| --- | --- |
| `device_key_id`, `x25519_private_key` | The active device key of the storage that answers the core's `readDeviceKey` (`DataCoreKeychainDeviceKeys`), from one read that never creates a key; standard base64. The ID is derived from the public key (`DataCoreDeviceKey.id(of:)`) |
| `enrolled` | The store holds an enrollment that the core unlocks: `UnlockSync` answered `started`, or a status of the running unlock came. False after `notEnrolled`, `needsJoin`, `stopped` and `deviceKeyMissing` |
| `setup_complete` | The same enrollment, the unlock is `ready`, the sync report does not say `setupRequired`, and no removal, reset or reconfiguration runs. While nothing confirms the key and nothing speaks against it (`unlocking`, `resolving`, `waiting`, `notSignedIn`, `deviceKeyUnavailable`), it stays true only if the saved epoch went out ready under this same key and no raise is owed; it never becomes true that way |
| `epoch` | `sync.sharedDeviceEpoch` in the account defaults of the signed-in account (below) |

| Piece | Part |
| --- | --- |
| `DataCoreSharedDeviceState` (`Sources/DataCore/DataCoreSharedDevice.swift`) | The mapping: what the core said in the current mount, and what the item says for it |
| `DataCoreSharedDevice` (same file) | Takes the core's answers, statuses, reports and cleanup steps and publishes after each. `AccountDataCore.sharedDevice` owns it; a store that never syncs (the guest's, a build without sign-in) and a process that hosts XCTest have none |
| `SharedDeviceItemPublisher` | The rules of the epoch, the signed-in guard, the key read |
| `SharedDeviceItemStore` (Foundation and Security only) | Reads, writes and deletes the item |

A write reads the item first and does nothing when it already holds the value; otherwise it is
one `SecItemUpdate`, falling back to `SecItemAdd` only when there is no item (never
delete-then-add), and then posts the change signal. The item is written from Phi Browser's own
state and never read back as state; an item that was deleted is written again with the same
epoch. One case uses the item's own value, only to take it back: when the device key is gone, or
cannot be read while sync is not set up, an item that still says "enrolled" or "set up" is
rewritten with both false and a raised epoch, keeping the key and ID that it holds.

**The signal without a write is not sent.** Before, `SharedDeviceItemPublisher.signalChange()`
also ran when this device's envelope was named on the key service (see "Account key state"), so
that Athena fetches its key again at once. The core names the envelope by itself and has no event
that tells the app, so nothing calls the function now. Athena then notices at its own periodic
retry. It needs a new replaceable event of the core.

**When it is written.** Only while its account is the signed-in one, on the main actor:

- after each answer to `UnlockSync`: at every mount, after a setup paired this Mac, at **Try
  Again** (`AccountDataCore.startSync`);
- at every status of the unlock;
- when the sync report changes what the item says, which is how it follows a reset that another
  device made (the account's store changed) and the end of a new setup. Other reports, one or
  more in each round, read no Keychain;
- at the steps of a removal, a reset or a reconfiguration (`DataCoreCleanupStep`), whichever
  started it, a join or a first setup included. At the first step that the core hands over the
  item stops saying "set up", before the request goes out. `DataCoreEffects` waits for the write
  before it does the step;
- when a removal, reset or reconfiguration that the user confirmed answered, whatever its outcome;
- when the account's store cannot be used (refused, not mounted, ended, not imported) and that
  still stands after a second: both flags are false, because nothing can be told. Not while an
  import runs.

A launch before the core's first word, a closed mount, a sign-out and a quit write nothing.
"Unknown" is not written as "not set up" there: it would spend the epoch at each launch, and a
reader drops its sync state on a new epoch. A refused removal or reset ends with a ready item
again, under a new epoch. Without a device key no item is made; the legacy layer created the key
at the start of sync, the core creates it during the setup.

**The epoch** changes after every operation that leaves local sync state no
longer valid. Its truth is `sync.sharedDeviceEpoch` in the account defaults, a
JSON record `{v, epoch, deviceKeyID, shownReady}` under its own key, the same
one that the versions before the core wrote. `shownReady` says the epoch went out in
an item with `setup_complete` true, so another app may hold sync state under it.
Rules:

- Raising is `max(old + 1, now in milliseconds since 1970)`. A cleanup raises it
  twice, synchronously: when the core asks to quiesce sync, which every
  removal, reset and reconfiguration does before the enrollment is retired, and
  after the new device key became the active one, before the core hears of it.
  So it is on disk before the cleanup goes on and bound to the new key.
- A missing record (first run) starts from now. Builds before this one never
  write the key.
- A record whose `deviceKeyID` is not the current key is raised at the next
  publish: the key changed without this build raising the epoch, as when an
  older build removed this Mac.
- An epoch that was shown ready is spent once setup is no longer complete: a
  publish that finds `setup_complete` false under a `shownReady` record raises
  it. The raise therefore does not depend on the one write in the cleanup. It
  is made again at every publish until it is saved, also after a relaunch.
- An item with `setup_complete` true is written only when its record, with
  `shownReady` true, is on disk. A raise that could not be saved is owed
  (in memory): the next publish makes it, and until it is saved no ready item
  goes out. An item that is not set up is written all the same, under the
  saved epoch, because Athena has to see that state. Added 2026-12-01 after
  review: a failed save in the cleanup was only logged, and the next publish
  showed the old epoch as ready.
- The epoch must never return to an earlier value. A user-data import that
  restores an older account defaults file can roll the record back; when the
  restore predates a removal the key differs and the epoch is raised, but a
  restore across a set up again that kept the key is not detected. Nor is a
  set up again during which the account defaults refused every write and Phi
  Browser was relaunched before one succeeded.

**Failure isolation.** Sync behaves exactly as before whatever happens to the
item. No sync path waits on, branches on or fails because of it: the
publisher's calls neither throw nor return anything, and a failed epoch save
only skips a ready item or holds it back. Every failure (a build not signed into the group gets
`-34018`, as local ad-hoc, unsigned Debug and open-source builds do; a locked
Keychain; an unreadable device key) is logged once per launch with its
`OSStatus`, never with key material, and otherwise ignored. The private key is
only in the two Keychain items and in memory for the length of one write. A
cleanup step waits for the item's write and goes on whatever became of it.

**Deletion.** Only where Phi Browser deletes its own device key item for the
account: account deletion (`AccountDeletionLocalDataRemoval`, through
`AccountDataCore.removeSharedDeviceItem`, after which the process does not write
it again). A removal and a reset rotate the key, and the next publish writes the
new one.

**Downgrade.** An older build does not write the item, so it goes stale until a
current build starts again. If the older build rotated the key, Athena holds a
key the service has revoked, is refused the envelope and pauses; the current
build then raises the epoch on its first publish because the key changed.

## Sync status contract

`SyncHelper` is the account-scoped macOS owner of the common completion time.
It runs while the sync stack lives, independently of the settings pane, which
reads its report. It observes the native context and every eligible user Profile
through the existing optional Chromium status callbacks, with a three-second
delay between observations (slow or timed-out replies extend the interval).
Observation reads the cached user Profile list once and never calls
`ProfileManager.refresh()`. The existing Profile-list subscription synchronously
invalidates outstanding observations when membership changes.

Only startup, membership changes, failed status, or known stale success evidence
(five minutes) may request a coordinated round; opening or reloading the Sync pane
only observes (owner ruling 2026-10-12: a round per pane open flipped the status to
Checking → Syncing every time the pane was shown). All requests share a minimum
interval of 60 seconds; a request made while a round is active coalesces with it. A Sync now request skips the interval while the native
participant (`Participant.isNative`) reports Offline and dispatches as soon as the
participants are settled, so the tap fails within seconds
instead of waiting behind the interval that automatic retries keep pushing
forward. Upgrading an already admitted ordinary round to Sync now also skips the
interval, as described below. Automatic demand never skips it. A queued explicit reload preserves the observed phase and
last common time until dispatch; it does not invalidate a completed barrier.
Ordinary pending work, commit-only cycles, native remote
applies, and late successful replies never request another round. The engines'
existing local-change and invalidation schedulers continue to own normal work.
A requested round pulls native data and refreshes all Profile namespaces through
the existing account-wide `notifyPhiSyncInvalidation` catch-up (both Profile UUID
and type list empty; a nonempty UUID with empty types is a no-op). The native
participant does not start either itself: it asks the running
`PhiSyncInvalidationCoordinator` for a catch-up, whose pull performs both, so helper,
SSE and fallback-timer pulls share one coalesced, single-flight pull. A request made
while a pull is running is served by one follow-up pull. The participant refuses
(the helper reports Rejected) when the coordinator is absent or stopped, in addition
to the pairing, key, account and bridge-support gates.

`requestSyncNow()` is the explicit "Sync now" request. It joins an observation in
progress and then observes once more, so a request recorded during a poll is never
left behind, and returns the report's
`SyncRequestState`. `Report.request` describes that request only; the pane-open
request and automatic demand never appear in it. It is In flight (with the round's
start) while a round dispatched with a Sync now request is active; Queued while a
Sync now request waits, with the reason Unobservable (a
participant is missing or Checking), Busy (Initial sync or Syncing) or Rate limited
(with the earliest dispatch time); Rejected after an adapter refused a dispatch that
carried a Sync now request, until the next tap or accepted dispatch; otherwise Idle. Membership changes, ineligibility and stop reset it
to Idle. A queued request dispatches on the helper's own poll. A dispatch that carries a Sync now request
passes `bySyncNow` to every participant: the native adapter queues a requested catch-up
(`PhiSyncInvalidationDemand.requestedCatchUp`, which survives coalescing with automatic
catch-ups) and sends Chromium its account-wide catch-up with `userInitiated: YES`, so each
Profile's sync scheduler retries at once instead of waiting out exponential backoff from an
earlier failure (server throttling still holds). A framework without that selector gets the
plain catch-up; pane reloads and automatic demand never set it.

The first tap on an ordinary active round upgrades it with one user-initiated dispatch,
even if the minimum interval holds or participants are now busy or unobservable: that
round was already admitted. Eligibility, membership, mapping-pause and adapter-acceptance
checks still apply. Acceptance replaces the completion baseline and timeout with those
of the upgrade, so old failure or success evidence cannot finish the retry; refusal
retires the old barrier and reports Rejected. Further taps on the user-initiated round
coalesce without another dispatch. Transport still uses the coordinator's single-flight
catch-up path.

For new rounds, the helper's `ExplicitRequestPolicy` decides only explicit requests
while a participant is
unobservable: `.waitForAllObservable` (the default) keeps them queued;
`.dispatchToObservable` dispatches once every observable participant is settled,
still sends the request to every participant and keeps the unobservable one in the
completion barrier, so such a round expires without a common time and without an
error. Automatic demand always waits for every participant.

All required participants remain in the barrier, including lazy Profiles that
have not been loaded. Missing reads and Checking snapshots are unobservable, not
stale evidence. While any participant is unobservable or reports Initial sync or
Syncing, the helper only observes and defers new rounds, including queued pane
reloads. Even another context's aging success cannot force a round in that state.
It never loads Profiles for status. Once every context is observable and settled,
retained startup/membership/expired-round demand can establish a fresh barrier.

The helper starts a round only after all adapters accept their requests locally;
pairing, keys, account identity and bridge support gate dispatch. An accepted
request may still be dropped inside Chromium. A round expires after 60 seconds
at the next bounded observation and retains the previous common time. Expiry
reports Needs attention only when all engines claim Up to date without fresh
completion evidence. Checking, Initial sync and Syncing remain their observed
states, and real engine failures retain their existing error state. A previous
timeout never overrides later missing status or healthy work. Retry waits at least
another 60 seconds and until every context is observable and settled. A round also ends
early, for the request state, when the summary stays Offline or Needs attention with every
participant settled and sampled after dispatch (a revision newer than at dispatch; a
Chromium Profile's revision moves on every read) for at least one poll interval (3 seconds)
of time, measured by timestamps, not by the number of observations. A round a Sync now
request started or joined also ends early when the native participant alone has reported
Offline since dispatch for that same interval, without waiting for Chromium Profiles, which
can keep reporting Syncing or Checking without a connection. Offline is never reported as
Rejected, so it does not turn the summary into Needs attention. Its request baseline is
kept until the round's timeout: if every context then reports a newer success, the common
time is recorded exactly as the running round would have, and no demand remains; after the
timeout the baseline is dropped without recording anything. Automatic demand after an early
end waits until the round's timeout plus the minimum interval, the time it would have waited
after expiry, so failing sync is not retried more often; an explicit request needs only the
minimum interval, and a membership change, ineligibility or a new dispatch clears the kept
baseline and the extra delay. Rejected requests have the same rate limit and cannot be
completed by unrelated success samples. Rebuilding the stack stops the old helper.

Only when every required context is Up to date with a success newer than its
round baseline and no earlier than the round request can the helper persist one
`sync.lastCoordinatedSuccess` in account defaults. The common time records when
the Mac verified the barrier; individual engine times remain diagnostic evidence.
The native status is re-read synchronously after all bridge awaits, so a local
edit or failure while querying Profiles cannot be hidden by an old native sample.
Profile observations use Chromium's existing pending-work fence; they are separate
observations, not an atomic multi-Profile transaction or request-ID acknowledgements.
Late evidence cannot complete an expired round or itself create more demand. A partial
failure or pending work retains the previous common time; failed persistence
reports Needs attention and cannot advance it. A real persistence failure remains
through timeout, membership changes and request retries until a successful write
or a sync lifecycle reset; ordinary missing/busy observations cannot erase it.
Missing contexts, an empty Profile
enumeration, unsupported selectors and malformed payloads never prove completion.
Their observed state remains Checking, including after round expiry; they never
cause automatic catch-up retries. An actual dispatch or persistence failure
remains distinct from an observation timeout.
The Profile mapping pause reaches the helper through
`setProfileMappingPause(_:)`, which the coordinator's reconciliation calls and
nothing else. It is neither eligibility nor a membership change: it keeps the
barrier's membership, the common time and the rate limit, and while it holds no
participant is read or asked for a round. When an episode starts, the
observations of a round in flight are invalidated (that round could never reach
its coordinated success; the engine round itself is not cancelled) and a Sync now
request it carried stays queued. During the first 15 seconds (`.grace`) the report
is kept as it stood when the episode started and a Sync now request stays queued
as Busy. What it stood at depends on the trigger. An episode started by a
mapping announcement, the unlock observer or another trigger that is not a
Profile-list change keeps the report of before the episode. An episode started
by a Profile-list change (the usual case: a new Profile appears) follows the
sink's `membershipDidChange()`, which runs first: the report is already reset
to Checking and a queued Sync now request is already dropped, so the grace
keeps Checking and has no Sync now to hold. From 15 seconds
(`.paused`) `Report.profileMappingPause` carries the pause and a queued Sync now
request is cancelled, `request` returns to Idle and `syncNowCancelledByPause` is
set so the pane announces nothing; a new request is cancelled the same way. The
presentation overlays the pause on the summary when it reads the report, because
the completion of a round admitted before the pause still writes the phase. The
pause is checked again after every asynchronous participant read. When it ends,
the helper asks for a fresh round on its own poll, with a still-queued Sync now
request; this does not call `membershipDidChange()`.
Unpaired means Not started. Account retirement fences late callbacks; explicit
removal/reconfiguration clears the account's common timestamp.

`registerUpstream` / `unregisterUpstream` reserve the same completion barrier for
an eventual authenticated Sentinel adapter. Registration contributes a namespaced
participant id, a status reader and a sync request callback; it immediately
invalidates prior completion evidence. Until registered Sentinel is not required.
This hook introduces no Sentinel data type, IPC transport, key ownership or remote
API access in UI code. The future adapter must use this Mac coordination path and
supply bounded status reads plus genuine completed-round evidence. Adapters own
their initialization and ordinary progress independently of helper requests.

Native success requires a drained pull, accepted publication, successful cursor
persistence, and no pending/quarantined input, output, or follow-up work. A conflict
resolved by the same round's scoped retry does not count as a failure. Exhausted
conflicts and other failures remain failures even when another item recovers.
Domain-key lookup failures count toward the round's status: network unavailability
(including transport errors wrapped by the key client) reports Offline; HTTP,
authorization and key-envelope failures report Needs attention. Failed rounds
retain the previous success time, and a later successful round clears the failure.
Rows that are deliberately never published (hidden, purged or unmapped owner Spaces)
and refused arrivals are exclusions, not pending work. Bookmarks and pins of a
Space deleted on this device are not exclusions: their tombstones are ordinary
publication work (see "Local Space deletion").

The native snapshot also carries in-memory `SyncNativeDetail` (never persisted, so a
relaunch starts empty); Chromium snapshots carry none. Per Phi kind (Settings, Spaces,
Bookmarks, Pinned tabs, URL rules; no Profiles yet) it holds received and sent counts of the
most recent round in which that kind had activity, with that round's time, and the pending
(waiting to send) and held (parked) counts from the kind's table after the last round that
visited it. Settings count changed keys; Space and owned kinds count landings and published
entities plus tombstones. Owned pending is the live edits the round did not publish (outside
the slice budget, or sent and not applied, a conflict counted once after its scoped retry) plus
the pending-delete cursors, each counted once; a round whose publication pass did not run keeps
the last known count. Held uses the same conditions that make the round's inbound work pending:
Spaces parked, held for a Profile or tombstone-parked; owned items parked, tombstone-parked or
waiting for a split partner; settings unreadable. Owned items parked only because their owner
shape belongs to another pinned-tab scope (cursor `parkedForScope`) are dormant copies, excluded
from held and from Needs attention until the scope changes. Kinds a round does not read keep their values:
owned kinds while the Space gate is shut or whose table the round did not load. The Space table
is read every round, so Space pending and held follow it even with the gate shut (with no
activity counts). Every detail change is a status update, so it bumps the revision. The last
problem is one `SyncProblemCategory` with an optional kind and a time, chosen by precedence
(reset required, save failed on this Mac, couldn't read data on this Mac, sign-in expired,
offline, rejected by server, server error, unreadable remote data). HTTP 401/403 map to sign-in
expired, other HTTP, key-envelope and unattributed outbound failures to server error, exhausted
conflicts and rejected commits to rejected by server, an owned kind's local read failure to
couldn't read data (with the kind), unreadable tags to unreadable remote data without a kind
(the Space table quarantines owned kinds' tags too). It is replaced by the next failing round,
kept through rounds that neither fail nor succeed, and cleared only by a final Up to date. Held
items alone produce no category. Invariant, covered by the status harness: a round that ends
Needs attention always has a non-zero held count or a problem category. The detail has no string field, so it cannot
carry names, identifiers, URLs, hosts, error text or status numbers.

Each kind's `heldByReason` splits `held` by `SyncHeldReason` (enum keys, non-zero counts only; `held`
stays the total, so the pane is unchanged). An owned item's reason is the cursor's persisted
`parkReason`, set wherever `pendingApply` is set for a park and cleared wherever it is cleared. A
cursor written before the field existed, a remote tombstone and a split partner wait count as
`unknown`. Dormant copies keep their reason but stay out of held. The park sites map as follows.

| Park site | Reason |
| --- | --- |
| Plan: owner neither a live parent, a dead owner, a mapped Space nor a mapped Profile | `unmappedProfileOwner` for a Profile-shaped pin owner, otherwise `unmappedSpaceOwner`; a bookmark whose parent folder has not landed is `unknown` |
| Plan: owner Space mapped but hidden or purged, or a dead owner with a live row | `ineligibleSpaceOwner` |
| Plan: child of a parent parked in the same round | the parent's reason |
| Plan: pinned-tab scope mismatch, merge partner at work | `unknown` |
| Pin landing: owner shape unmapped | `unmappedProfileOwner` or `unmappedSpaceOwner` by the entity's owner |
| Pin landing: owner already holds the lineage | `lineageExists` |
| Pin and bookmark landing: write threw (not a refusal), or the post-check missed the row | `landingFailed` |
| Bookmark landing: root's Space unmapped | `unmappedSpaceOwner` |
| Pin landing: scope blocked or changed since the sample | `unknown` |
| Local rows unreadable (`parkUndeliveredOwnedEntities`), claim write-back failed | `storeError` |

Spaces held for a Profile count as `unmappedProfileOwner`; other held Spaces and unreadable settings
have no recorded reason. After the `[phi-sync] <kind> pulled=…` round line, a kind with held items
logs `[phi-sync] <kind> held_by_reason unmapped_profile_owner=N …` (snake case, non-zero only,
counts only).

`SyncAttentionReporter` (`Sources/Sync/SyncAttentionReporter.swift`) reports Needs attention problems.
`SyncHelper.refresh` feeds it every report after an observation, with the helper's persistence
failure. A problem's identity is `(context, kind, reason)`: context `phi`, `chromium` (every Chromium
Profile together) or `helper`; reason a `SyncAttentionReason`. A Phi context in Needs attention
yields one problem per kind and held reason (`held` prefix; held not covered by `heldByReason` is
`heldUnknown`) and one for a last problem other than Offline; with neither, `(phi, none, unknown)`. A
Chromium Profile in Needs attention yields `(chromium, none, unknown)`. The helper adds
`persistenceFailure`, `profileListNotEnumerated` (unread for 5 minutes), `pinScopeMigrationFailed`
(kind pinned tabs) and `profileMappingPaused` (a shown pause whose reason is needs attention).
Absence by context: a Phi problem is absent only in a report whose Phi context is Up to date or in
Needs attention without it; Checking, Syncing and Offline neither confirm nor deny it and neither
start nor stop the grace clock already running. The Chromium problem is present exactly when a
Chromium Profile is in Needs attention and absent otherwise, with no settledness condition,
because a Profile can stay Syncing or Checking without a connection. Helper problems are absent
whenever their condition is false. A kind whose held items have no recorded reason while the last
problem names that kind (unreadable settings) yields only the category problem. State persists in `UserDefaults.standard` (`sync.attention.active`, and
`sync.attention.sentryHistory`, which survives clears).

1. **Entry debounce.** A problem enters only after 60 seconds of continuous presence; one that
   disappears first, or whose evidence lapses for more than 60 seconds, starts over.
2. **Entered once.** Entry emits `sync_attention_entered` once. Later observations, count changes
   and relaunches never emit it again.
3. **Snapshot.** While entered and present, `sync_attention_snapshot` at most once per 24 hours
   per problem, the first 24 hours after entry.
4. **Clear with grace.** Absent for 60 seconds continuously, an entered problem emits
   `sync_attention_cleared` with `cleared_by` `upgrade` when the app version differs from the one
   at entry, else `resolved`, and is forgotten. Reappearing within the grace emits nothing.
5. **Sentry.** Only `heldLineageExists`, `heldLandingFailed`, `heldStoreError`, `heldUnknown`,
   `saveFailedOnThisMac`, `readFailedOnThisMac`, `rejectedByServer`, `unreadableRemoteData`,
   `persistenceFailure` and `pinScopeMigrationFailed` reach Sentry
   (`SentryService.captureSyncAttention`, fingerprint `sync-attention`, context, kind, reason), once
   per entry and at most once per 7 days per problem, also across clear and re-entry. By design
   these events carry no user and no log attachment: the event scope removes the global user
   and attachments, and `beforeSend` (`SentryService.stripSyncAttentionIdentity`) removes the
   installation id the client fills in for an event without a user, recognized by the
   `sync_attention` tag.
6. **Sync off.** A Not started summary (ineligible: signed out, unpaired, locked or disabled, and
   briefly at every launch before unlock) neither confirms nor denies any problem; on leaving it,
   debounce and grace restart. Only 10 minutes of continuous Not started
   (`sync.attention.notStartedSince`) drops all state, without cleared events. Sign-out and this
   device leaving sync (`invalidateSyncKeyController` with no account, or a native cleanup) call
   `SyncAttentionReporter.reset()`, which removes the tracked problems and the Not started run but
   keeps `sync.attention.sentryHistory`; engine rebuilds and the account assignment at launch do
   not. Feedback reports problem keys only while a helper is running.

Every property, tag, context, log field and feedback key is an enum raw value or an integer; no
identifier, name, URL or email. Feedback V2 adds `sync_phase` (the summary, `notStarted` without
a helper) and, with tracked problems, `sync_attention_problems`
(`context:kind:reason=held_count`, `;`-joined), `sync_attention_oldest_age_seconds` and
`sync_attention_entered_count` to `extra`, computed when the form is sent.

The Sync settings pane reads all of this only from `SyncHelper.report`. Its Sync now
button calls `requestSyncNow()` directly, not through the pane's 3-second poll, whose
in-flight guard would otherwise drop the tap. `SyncNowButtonState.reduce` maps the summary
phase and `Report.request` to the control (Queued Busy: waiting for the current sync;
Queued Rate limited: starting shortly; Queued Unobservable: waiting for profiles;
Rejected: could not start). While the request is Idle, a Syncing or Initial sync summary
also disables the button with progress and no hint, so any running sync, not only one the
request started, blocks a tap; Checking does not. The pane adds its own unlock and pairing
check. The view alone
turns kinds, counts and `SyncProblemCategory` into localized text; the Sync layer produces
no user-facing strings.

The pane lays the Profile mapping pause and the unread Profile list over the summary with
`SyncStatusPresentation.present` (`SyncStatusSnapshot.swift`, Foundation only), computed from
the last report on every 3-second read and never stored, because the completion of a round
admitted before the pause still writes the phase. Precedence, highest first:

| State in the report and the pane | Pane shows |
| --- | --- |
| Reconfiguration required, or the native last problem is Reset required | The summary and Sync now as they are; nothing of the pause or the list wait. Retry cannot fix a reset |
| Summary Not started | As it is (no control) |
| `profileMappingPause == .paused` | Headline "Sync paused" over any summary (Syncing, including a Syncing left from a round queued before the gate, Up to date, Offline, Needs attention, Checking), a reason line (setting up / trying again / needs attention), a line for the failure category when there is one (offline wording only for Offline; sign-in expired, server error, other), the Profiles by display name (one to three names; above three a count; ids that no longer resolve are left out; none resolved: "A profile"), the last success time, and Retry in the Sync now slot with the same fixed space. Retry calls `PhiChromiumCoordinator.retryProfileMappingRepair()` |
| `profileListNotEnumeratedSince` 30 s or more ago | The summary with the line "Waiting for profiles to load"; from 5 minutes the headline is Needs attention. Sync now stays; no Retry, because the list read is retried automatically |
| `pinScopeMigrationFailure` set (B-3 stage 1) | An extra line under the normal status: "Pinned tab scope change not applied yet (n attempts; reason)". The headline is unchanged; the follower retries on its own timer |
| Grace (`.none` during the first 15 s of an episode) and no episode | The summary and Sync now as they are; a Sync now during the grace is queued Busy and shows "Waiting for current sync". A Syncing left from a round queued before the gate stays visible for up to those 15 s |

A Sync now request that the pause cancelled (`syncNowCancelledByPause`) returns the control to
idle and is not announced. The pause row (title and lines) is one accessibility element;
Retry has its own label; VoiceOver announces "Sync resumed" only when a shown pause gives way
to a normal summary, not when it gives way to a reset or Not started
(`SyncStatusPresentation.announcesResume`). The pane shows Profile display names, resolved from
`ProfileManager` by id, and localized categories, never identifiers or error text. Local
changes to sync-visible fields invalidate the current result before debounce.
Local-only activity timestamps and favicon updates do not create pending sync
work. Every invalidation must have a corresponding debounced round, including
a content edit reverted before that round begins. Chromium exposes the
optional versioned `getProfileSyncStatus:completion:` observation for already
loaded user Profiles; it never creates Profiles or sync services. It combines
transport/auth/crypto/controller state, initial downloads, cycle evidence,
active-delegate pending counts, and a final backend pending-work fence. The old
transport-only local-data count API cannot be used for full-sync status.

What the pane shows, as a contract:

- **States.** The status row shows Not started (unpaired), Checking, Initial sync,
  Syncing, Up to date (with the common completion time), Offline or Needs
  attention. The summary has no Paused state, and the account email is not
  shown. The one pause the pane shows is the Profile mapping pause, laid over
  the summary as "Sync paused" by the precedence table above.
- **Reloads.** The pane reloads each time it appears. A pane already unlocked for
  the same account, with its key still held, stays loaded while it reloads and
  when that reload fails (for example offline); the status row keeps reporting
  the helper's state, including the pause row. Only a first load that fails shows
  the "Couldn't load sync information" card with Retry. While that card shows,
  the pane watches the network path and reloads once, after 1 second, when the
  connection comes back; a failure while already online waits for Retry. A load that
  started locked and unlocks awaits the shared controller's mapping pass before
  refreshing sync status (a reload of an already unlocked pane, or a new Settings
  window over a controller that already holds resolved keys, runs no pass); a pane
  superseded or rebound during that pass does not publish the old result. Opening or
  reloading the pane never requests a round; only Sync now does.
- **Last problem.** When this Mac's native sync has recorded a problem, the status
  row adds one line: a localized category (for example No connection, Sign-in
  expired, Server error) and a relative time. The next fully successful round
  clears it. Held items alone produce no line. The pause row omits it; the
  pause's own failure-category line takes its place. When the headline is Needs
  attention only because of the Profile list wait, the row keeps the last problem
  line but not the "Some content needs attention" line, which follows the summary.
- **Details layout.** Details groups the browser Profiles under a Profiles row,
  with one indented row per Profile showing its status, followed by the Phi data
  row and its indented per-kind rows.
- **Per-kind rows.** Inside Details the Phi data context lists one row per
  supported Phi kind (Settings, Spaces, Bookmarks, Pinned tabs, URL rules): the
  received and sent counts of the kind's most recent sync with changes, with how
  long ago that sync was, and the waiting-to-send and held counts only when they
  are non-zero. Profile rows have no counts and there is no per-category Chromium
  row until those have their own numbers; no unsupported category is shown as available.
- **Never shown.** Only categorized problems and counts reach the pane. It never
  shows internal error text, HTTP status numbers, identifiers, names, URLs or
  hosts, or any other user content. The one exception is the display names of
  the Profiles a shown mapping pause waits for.
- **Sync now.** The button appears in the status row's trailing control slot only
  when pairing is complete and the key is unlocked; an unpaired (not set up) or
  locked Mac shows no button. Offline and Needs attention keep it available.
  While the pane shows the Profile mapping pause, Retry takes its slot. It never bypasses the pairing, key or account
  gates. A tap is coalesced with a round already running and is subject
  to the shared 60-second minimum interval, except that a tap while this Mac's
  native sync is offline starts at once. While any sync runs (Syncing or Initial
  sync), and while the user's request waits or runs, the button is disabled and
  shows progress. Opening the pane and background sync never report a failure.
  Why a request waits (the current sync, starting shortly, or every profile
  reporting status) is the button's tooltip and VoiceOver hint; no hint text sits
  beside the button. The progress indicator keeps its space and the button keeps
  its full title, so the status row does not move.
- **Ending a requested sync.** When it ends, VoiceOver announces "Sync finished"
  only if this Mac recorded a newer coordinated success than at the tap;
  otherwise it announces the category of a problem recorded since the tap, or
  "Sync did not finish" when there is none, and a refusal as could not start. The
  same text, except for a finished sync, is shown as one line under the status row
  until the next tap, unless it is the category the Last problem line already
  shows. A failing sync ends once every context has stayed settled on
  the failure for a few seconds, or once this Mac's native sync has stayed offline
  for a few seconds, instead of after a minute; if it recovers within that minute,
  the success is still recorded. A request dropped because sync stopped or became
  unavailable ends silently.
- **Load errors.** A failed load of the devices waiting for approval is shown inside
  the Devices section and cleared by the next successful load. When the device list
  also failed, only the device-list card shows the error, so it appears once.

Old frameworks safely remain Checking. A matched framework build and manual
cross-device acceptance are required before release; object compilation alone
does not establish runtime correctness. See the reusable UX acceptance cases in
[sync-e2e-test-cases.md](sync-e2e-test-cases.md).

### Launch snapshot caches

The launch-time `user_defaults_snapshot` fires before the account, the key controller or the
account key exist, so `SyncLaunchAnalytics` (`Sources/Sync/SyncLaunchAnalytics.swift`) reads
mirrors in `UserDefaults.standard` that the sync layer writes when it already has the data. They
are telemetry only: no sync decision reads them.

| Key | Written by |
| --- | --- |
| `metrics.sync.enabled` | `ProfilePairingGate.pairingObserver`, on every enrollment configuration and change (not on `stop()`) |
| `metrics.sync.activeDeviceCount` | The Devices pane's listing, and one listing per `SyncKeyController` (in practice once per launch) from the first paired mapping pass after unlock. This is the only request the caches add |
| `metrics.sync.accountProfileUuids` | `ProfileKeyManager.onAccountListing`, on every account Profile listing; flags of uuids no longer listed are dropped |
| `metrics.sync.profileDefaultFlags` | `ProfileKeyManager.onDefaultFlag`, on every envelope it opens or writes (remote read, scan, adopt, resolve, registration, default-flag backfill); a flagless envelope counts as not default |

A paired pass that lists the Profiles also reads at most three envelopes whose flag was never
read (`defaultFlagFillPerPass`), in uuid order, skipping envelopes that do not open, so an old
install converges over a few passes. The default-flag count is reported only once every listed
Profile's flag is known. `ProfileKeyManager` queues every observer call to the main thread, in the
order the calls were made (a call made on the main thread is queued too, so it cannot overtake an
older one), and holds no lock across them. A
`UserDefaults` write blocks its thread until the main queue has run every
`UserDefaults.didChangeNotification` observer registered with `queue: .main`, so a mirror written
off the main thread under a lock the main thread also takes deadlocks the app (PHI-2211). Observer
calls are dropped once the owning `SyncKeyController` retires
(`ProfileKeyManager.retireTelemetry()`, checked on the main thread immediately before each call),
so a response still in flight for the previous account cannot overwrite the next one's caches.
Sign-out and this device leaving sync (`invalidateSyncKeyController`
with no account, or a native cleanup) reset every key and set `enabled` to false; an account
assignment at launch keeps them. The uuid keys never leave the device; the snapshot carries one
bool and three counts.

The Space counts in analytics (`profile_space_snapshot` and the `total_spaces` of Space action
events) need the hidden-Space set at launch too, and it has no mirror: it is read from the
account's own stores. `PhiSpaceSyncState.hiddenSpaceIdsForCounting` answers from
`SpaceSyncMappingManager.hiddenSpaceIds(storedIn:)`, which resolves the stored table's hidden
cursors through the stored Space mapping, whenever the `hiddenSpaceIds` cache does not describe
the account whose local data is in use, and from the cache when it does. The cache names its
account (`hiddenSpaceIdsAccountID`): `loadCaches(from:for:)` sets it when the wiring is built, and
`resetCaches(leavingSync:)` clears it when the wiring is dropped by a sign-out or an account
switch, so the next account reads its own stores until its wiring is built. It is kept when this
Mac leaves sync: the account stays, its hidden Spaces are shown again, and the count follows the
list, not the stores still being cleaned up. The stored read happens only while no engine runs for
that account and writes nothing. The Space list itself is filtered by the cache alone, so until
the load it shows the Spaces the count leaves out.

## Framework sync endpoint

`ChromiumLauncher` supplies a channel-specific default `--sync-url` to the
embedded framework. The default is selected by `NIGHTLY_BUILD`, independently of
`DEBUG`; explicit launch arguments are appended afterwards and can override it.
Use the configured test environment when validating service integration. Endpoint
configuration does not bypass the open-source build's authentication/sync boundary.

## Phi Chat profile exclusion

The dedicated `PhiChat` Chromium profile is local-only. It must not participate
in Profile pairing, Profile key registration, or browser data sync. Identify it
by its reserved directory basename, never by the user-visible display name.

Chromium's `phi::ListProfiles()` excludes this profile before returning the
bridge list. `ProfileManager.userAssignableProfiles` supplies that list to
`SyncKeyController`, so the Chat profile receives no account-global UUID or
resolved sync key. Chromium may construct a `SyncService` for the loaded Chat
profile, but `SyncServiceImpl::GetDisableReasons()` blocks the engine while its
`PhiSyncKeyProvider` has no ready UUID/key pair. Preserve both boundaries when
changing Profile enumeration or sync startup.

This describes the browser sync domains; conversation storage has its own
ownership and lifecycle.

## Chromium account and key lifecycle

The optional `getPhiSyncAccountInfo` delegate query exposes stable native session
identity independently of `getAuth0AccessTokenSyncly`. A signed-in session returns
`subject` and optional `email`; confirmed sign-out returns an empty dictionary;
restoration still in progress returns `nil`. Reauthentication grace preserves the
account identity while withholding its bearer token. Publish these state changes
before sending `notifyPhiAuthStateChanged`.

Chromium suspends an unresolved account without clearing sync metadata. Older
clients without the query can establish identity from a valid JWT, but a missing
JWT is treated as unresolved, never as evidence of sign-out. Confirmed sign-out
still clears metadata, and the next native sign-in restores full-sync setup even
when the Profile UUID and key have not changed.

Withdrawing a Profile key stops the Chromium engine, including initialization,
without clearing its metadata. Returning the same UUID/key resumes the existing
sync state; changing the UUID retains the existing namespace-reset behavior.
`SyncKeyController.chromiumKeysWithdrawn` withdraws every Profile's key at once:
`profileSyncInfo` answers nil while it is set and the same UUID/key after it is
cleared, because the resolved cache is untouched. Only the coordinator's
Profile mapping pause sets it: once an episode is 15 seconds old, and back when
the episode ends or its prerequisites go, each time committing its state before
it sends `notifyPhiSyncKeysChanged` (see "Enrollment and setup").

A Profile being deleted has its own key withdrawn
(`SyncKeyController.withdrawProfileKey`): its resolved entry is dropped,
Chromium is pinged, and mapping passes skip it entirely (neither resolved,
registered nor counted as unmapped, and its account Profile does not count as
unclaimed for `needsPairing`), so a deleted Profile's basename can neither
keep nor regain a key. A failed deletion restores it and re-resolves; a completed
one ends the withdrawal once the Profile is gone from the list. A withdrawal records
the current mapping pass sequence (`withdrawnAtPass`), and a pass drops from the
cache every Profile withdrawn at or after its own start, so a pass that was
suspended across the whole deletion cannot merge the key back. The record outlives
the deletion until a later pass finds it older than the previous pass and no local
Profile with that basename; a new Profile reusing the basename then resolves
normally.

A Profile the pairing reset deletes (see "Replacing this Mac's data at pairing")
is unmapped, so it has no key to withdraw, but it must never be registered or
twinned: a mapping pass reads the Profile list once, before its network calls,
and checks the pairing gate only after them, so a pass that read the list before
the deletion can resume after enrollment opened the gate and register the deleted
Profile as a new account Profile (acceptance SYNC-P22, 2026-10-20). The reset
therefore names every Profile it is about to delete to
`SyncKeyController.excludeFromRegistration` before deleting any. An excluded
Profile is left out of the pass like a withdrawn one (not registered, not
twinned, not counted as unmapped for `needsPairing` or the pause evidence), and
the registration loop re-checks the exclusion after its awaits. The exclusion
records the mapping pass sequence and ends only when a pass that started after
it reads an enumerated Profile list without the Profile; passes run one at a
time, so no pass that read the older list is still running then. It is held in
memory only: after a relaunch the deleted Profile is gone from every list.

## Profile loading

Chromium runs a Profile's sync only while the Profile is loaded, and
`getProfileSyncStatus` reports nothing (Checking) for a Profile that is not, so
the helper never completes a coordinated round while one is missing. Every
mapped Profile is therefore loaded in the background.
`SyncProfileLoader` (`Sources/Sync/`) decides; `PhiChromiumCoordinator` builds
and retires it with the engine and the helper, and supplies the Profile list,
the checks, the load call and a timer.

| Point | Rule |
| --- | --- |
| Which | User-assignable Profiles that the cached list reports as not loaded and for which `SyncKeyController.profileSyncInfo` would return a key now (enrolled, keys not withdrawn, mapping resolved under the unlocked account key) |
| Call | `ensureProfileLoaded:`, the existing bridge call: loads without a window, returns at once if already loaded, takes no keep-alive of its own. Completions are handled on the main thread |
| When | The first load no earlier than 30 seconds after `startPhiSyncIfReady()` starts the schedule (unlocked, enrolled, native sync running; at launch this follows the silent unlock and so the session restore of the first window). One load at a time, 5 seconds after the previous one ended |
| Unloaded again | A Profile that had a window unloads after its last window closes, and nothing tells the Mac side. The loader re-reads `ProfileManager`'s list every 60 seconds while it runs, through `refreshIfChanged()`: the same bridge read as `refresh()`, assigned and published only when the decoded list differs (`isLoaded` included), with none of `refresh()`'s side effects (chat-archive drain, display-name upserts). It re-evaluates on every published change by anyone else; a Profile shown as not loaded again is loaded again. A Profile it loaded itself waits 60 seconds before a still-stale list can ask for it again |
| Sync now | `PhiChromiumCoordinator.requestSyncNow()` (the pane's button) first tells the loader to re-read the list (so a Profile unloaded since the last recheck counts) and to load every Profile that needs it at once, without the initial delay, the gap or a pending retry delay, once each, then asks the helper; its request stays queued as Unobservable until the Profiles report |
| Not while | Disabled by the developer switch, not eligible (signed out or another account, controller retired, not enrolled, account key locked, or the account reset by another device so that this Mac requires reconfiguration), sync paused for an unmapped Profile, or the Profile list not enumerated yet. The coordinator supplies the last two: the engine's `isProfileMappingPaused` (on during an episode and before enumeration) and `ProfileManager.isProfileListEnumerated`; the loader re-evaluates when the gate goes off. A Sync now request made meanwhile is dropped. While it cannot load, a started loader still wakes once per recheck interval (60 seconds) to re-read these conditions, without refreshing the list or loading; before `startPhiSyncIfReady()` has started it, it does nothing at all |
| Failures | A failed load, or one that has not completed after 60 seconds, is retried after 30 seconds, doubling up to 10 minutes; the other Profiles go on. A Profile seen loaded forgets its failures |
| Teardown | Sign-out, account switch, self-removal and engine retirement stop the loader with the engine. A load already requested cannot be cancelled; its completion is ignored. There is no unload call: the Profiles it loaded stay in memory until the app quits, and so does a Profile whose load was in flight at teardown (a known limitation until the framework has an explicit hold and release call) |
| Logs | Counts and durations only, no Profile identifiers |

The helper's `ExplicitRequestPolicy` stays `.waitForAllObservable`.

Developer switch: `phi.sync.debug.profileLoadingDisabled` in
`UserDefaults.standard`. Absent or false, the loader runs; true turns it off,
for measuring memory without it. It is read at every decision, so it takes
effect within one recheck interval. It is not a synced setting and has no UI.

Dependency on upstream Chromium: a Profile loaded this way and never given a
window stays loaded until the process exits, because Chromium gives every newly
loaded Profile a "waiting for first browser window" keep-alive that only a
window clears. That is upstream behaviour, not a Phi contract; a Chromium
rebase can change it, and the loader would then keep reloading Profiles that
unload. An explicit hold and release call in the framework is follow-up work.
A Profile loaded without a window also publishes an empty open-tabs header for
this device (a known limitation).

## Pairing and initial catch-up

The Space pairing page lists unmatched account Spaces even when this Mac has
only its default Space. Those account Spaces are added automatically after
pairing; they do not require placeholder local Spaces or manual mappings.

A first replay into a store emptied by the pairing reset (see "Replacing this
Mac's data at pairing") emits no tombstones: with empty cursor tables there is no
baseline for any deletion to be derived from. The account's default identity is
adopted wholesale onto the emptied `default-space`.

When the Space gate opens, the coordinator waits for the engine's queued gate
transition before requesting catch-up through the invalidation scheduler. A
healthy SSE stream uses a 300-second fallback interval, so relying on its next
tick can leave a newly joined device empty for almost five minutes. Repeated
mapping notifications do not schedule more work when the gate is unchanged.
Capture the same invalidation coordinator as the engine, so an old account's
completion cannot wake its replacement after teardown.

## Invalidation transport and recovery

Invalidation is a lossy scheduling hint, not a data channel or durable event log.
Correctness must survive missing notifications: the engines recover through their
existing GetUpdates markers, merge rules and periodic catch-up. SSE `id` and
`retry` fields are not sync cursors and do not replace those markers.

The existing sync backend client opens one account-scoped
`GET /sync/invalidations?client_id=<device-key-id>` stream. It obtains the current
bearer token from the shared authentication boundary for each connection attempt
and sends it only in the Authorization header, never in the URL or logs. Native
transport rejects redirects, disables cookies and requires an HTTP 200
`text/event-stream` response. A successful connection alone is not healthy until
it receives `ready`.

The client consumes these event shapes:

```text
event: ready
data: {}

event: invalidate
data: {"namespace":"chromium:phi","data_types":[2000],"source_client_id":"producer-id"}

event: account
data: {"kind":"reset_requested"}

```

`account` (PHI-2002) carries `kind` `reset_requested` or `reset_resolved` and nothing
else; an unknown kind is ignored and a payload without a string `kind` is malformed.
It is not a data hint: it schedules no pull and hands the owner an account notice
(the pending reset-request check, "Answering a request to start over on a Mac that
is set up for sync"). The fallback tick hands the same notice while the stream is
unhealthy.

`ready` schedules catch-up for native sync and, through the optional bridge, all
eligible Chromium Profiles. `chromium:phi` with type 2000 requests a native pull;
`chromium:<profile-uuid>` forwards the type list to that Profile's engine. A hint
for any other namespace is well formed and ignored: the service sends every hint to
every device of the account, and the account's other products sync under segments of
their own (Athena's Folio under `chromium:folio`), so only a segment that is a UUID
is read as a Profile (since 2026-12-01; before that such a hint was forwarded to
Chromium and could start a mapping repair pass). The service
sends no hint for a Profile registration, but the new account Profile's first Chromium
commit does: a Profile hint whose UUID has no persisted mapping here and is not known to be
undecryptable runs one `runMappingRepairPass()` through the pause's reconciler
(`unmappedAccountProfileHint()`), so another device maps or auto-creates the Profile within
seconds instead of at its next periodic round. Only on an idle device and at most once per
30 seconds; a hint during a pause episode, or while the gate waits for the Profile list, is
dropped, and the episode's own repair loop and closing catch-up cover it. Hints
carry routing metadata only, not entity content, ciphertext or keys. Unknown
event types are ignored; supported types and eligibility remain engine concerns.
Malformed or oversized events close the stream and leave fallback polling in
place. Fragmented input and CRLF are supported; an incomplete event is discarded
when reconnecting.

Source exclusion is only an optimization. The service contract excludes matching
producers using the connection's non-empty `client_id`; native dispatch also
ignores its own device-key ID for Phi hints. Chromium uses a per-Profile cache
GUID instead, so the bridge forwards `source_client_id` for the receiving engine
to apply its own exclusion. When coalesced hints have different producers, clear
the exclusion ID rather than suppressing another client's changes. An empty
Profile UUID and empty type list on the bridge mean account-wide catch-up; this
is not a content notification or permission to bypass engine eligibility gates.

The invalidation coordinator shares the account/key-engine lifetime. Stop it
before tearing down the engine; account, engine identity, generation and
connection-attempt checks reject stale callbacks. Authentication changes reopen
the stream with a fresh token. Wake/foreground requests catch-up and reconnects.
A heartbeat watchdog handles silent stalls; retries use bounded backoff with
jitter. Current fallback intervals are 60 seconds while unhealthy and 300 seconds
while healthy. A 250-ms coalescing window combines demands; catch-up supersedes
individual hints, and only one pull runs at a time with pending follow-up work.
An older service without this endpoint leaves polling active. An older framework
without the optional selector retains its existing sync scheduling.

Source and focused checks: [parser, scheduler and HTTP transport](../Sources/Sync/Phi/PhiSyncInvalidation.swift),
[account/engine routing](../Sources/ChromiumBridge/PhiChromiumCoordinator.swift),
and [hostless invalidation tests](../Tests/SyncInvalidation/main.swift). These
native checks do not certify a deployed service or framework implementation.

## Pull before commit

Invalidation schedules refreshes but does not bypass preflight. Every round that may
publish local settings, Spaces, bookmarks, pinned tabs or URL rules must first
complete GetUpdates and process the received updates. Local change notifications use
the same prerequisite as explicit pushes. A completed pull can authorize multiple
commit batches in that round; each batch does not need a separate GetUpdates.

The gate is on **publication**, not on stamping. The settings stamping pass
and the Spaces one deliberately run from the debounced local-change path
*ahead* of this gate, so an offline edit carries its own edit time; they write local
sidecar and cursor state and commit nothing. See "Stamps and the hybrid logical
clock".

- A network/key failure or an unfinished paginated pull prevents publishing for
  the whole round, including the entity kinds after the failing section.
- Exhausting the page budget is not success. The existing bounded follow-up
  rounds continue downloading, and publishing resumes only after a pull drains.
- A commit conflict requires another successful, drained pull before its one
  scoped retry. If that pull fails, later sections must also stop publishing.
- Successful downloading does not override existing per-entity protections:
  unreadable payloads, incomplete initial replay, unavailable local data, and
  unresolved ownership still retain their existing guards and recovery paths.
- Local edits survive a failed pull and remain eligible for a later round.
  Incoming updates are merged with current local data before building commits.
- Space reconciliation projects the current local fields and order against the
  saved baseline before applying incoming rows. The winning Profile binding is
  resolved after merging. Pending local deletions learn the incoming version
  without recreating the deleted row; a remote tombstone can finalize them.
- Commit versions and conflict detection remain necessary: another device can
  write after GetUpdates and before Commit. For the Phi data type (2000) the
  account also answers a create whose client tag already names a **live** row
  holding **different** content with CONFLICT carrying that row's entity id and
  version, instead of overwriting it (sync-service `d49cf41`). Three cases are
  not conflicts: a create whose content is byte-identical to the live row is
  idempotent, a create against a tombstoned row undeletes that row, and the
  Chromium data types still upsert by client tag as before. The engine harvests
  the id and version through `harvestTriple` before its one scoped retry, so the
  retry is an update at that version rather than a second create. `harvestTriple`
  writes the id only when it is nonempty and never moves the version backwards,
  and the conflict branch never leaves a cursor versioned but unidentified — that
  combination would be sent as a create with a nonzero `base_version`, which the
  server answers INVALID_MESSAGE.

Any future optimization that skips this prerequisite requires both a
healthy notification channel and successful catch-up, with no pending refresh,
invalidation, or conflict. Receiving SSE `ready` alone does not establish that
state. Disabled or lost notification delivery must restore pull-before-commit.

The engine owns the prerequisite inside its serialized round queue. Callers and
the transport must not independently decide whether a commit is safe to send.

## Marker persistence boundary

A pull is no longer a single all-or-nothing round: it is a sequence of pages,
and each page runs routing, landing, derived-state writes, cursor persistence
and finally the marker write, in that order. The shared marker only moves past
a page whose writes all reached disk, and it covers all five entity kinds —
settings, Spaces, bookmarks, pinned tabs and URL rules.

- The four store types return `Bool` from `save`. `AccountUserDefaults` rolls
  the in-memory snapshot back when the write to disk fails, so memory never
  leads disk.
- Any failed persistence in a page leaves that page with
  `marker_advanced=false`, makes the round publish nothing, reports
  `outcome=cursor_save_failed`, and replays the same page on the next round.
- The publish gate is a conjunction, `canPublishThisRound && !cursorSaveFailed`
  — the first half is the gate described under "Pull before commit", this
  section only adds the second. It is one boolean assigned in one place, so
  every publishing entry point and every scoped conflict retry reads the same
  value. A round that did not drain (`page_budget_exhausted`) or failed
  (`pull_failed`) therefore also publishes nothing, but `page_budget_exhausted`
  still advances the marker.
- The marker and the store birthday now live in `users/<sub>/sync/marker.json`
  instead of `UserDefaults.standard`, with a one-shot migration. Restoring a
  user-data backup therefore restores the marker that belongs to that backup,
  and the replay it triggers re-lands the missing rows instead of emitting
  tombstones for them.
- `marker.json` also carries the confirmed cleanup's journal fields
  (`requiresReconfiguration`, `removalPending`, `resetOperationId`). The first
  two are written by `SyncKeyController` only after the engine is retired.
  `resetOperationId` is written before the reset request, while the engine may
  still run, so the engine never takes it from its in-memory mirror: every
  engine save carries the value on disk forward (`saveMarkerFile`). Without that
  a round landing during the request would erase the UUID.
- `PhiSyncMarkerStore.update` is the only read-modify-write path for
  `marker.json`. It holds a per-file lock across load, mutation and save, so
  the engine's carry-forward and the controller's journal writes
  (`journalResetOperation`, the refusal path of `requestAccountReset`, and the
  cleanup journal in `clearLocalSyncState`) cannot interleave and lose a field.
  A plain `save` is only for a whole-file write by a single owner, such as the
  legacy migration.
- Known limitation: the first whole-scale adoption of settings is not
  atomic, so a crash between "values written" and "adoption flag written"
  replays the page and performs that adoption a second time. This remains a limitation of the native adoption sequence.

### `pendingApply` and `pendingProjection`

A Space cursor carries one payload in each direction, and they are symmetric:

| field | direction | written by | cleared by |
| --- | --- | --- | --- |
| `pendingApply` | inbound — a decrypted entity this device could not land yet (a deferred landing, a mapping write failure, a rebind that did not take effect, or a mapped Space the sync view leaves out) | the apply pass | a successful landing |
| `pendingProjection` | outbound — this device's own projection of the Space, with each changed field already stamped at the time the user changed it | the stamping pass, from the debounced local-Spaces-change round, ahead of the pull gate | a landing, an accepted commit, a tombstone, or a revert that leaves nothing to publish |

Both are serialized `PhiSpaceEntity` bytes in `sync.phiSpaces`, both are
optional, and neither is on the wire. Adding `pendingProjection` needed no
`formatVersion` bump and no SwiftData migration: synthesized `Codable` decoding
reads an optional with `decodeIfPresent`, so a table written by a build without
the field decodes with it nil (the rule
`PhiOwnedItemCursor.rekeyRejectRounds` states for its own addition). A build
without Space edit-time stamping ignores the key and stamps Space edits at publish time
again, which is the earlier publish-time behavior — correct, just coarser.

Every park of a server entity also records its `entityId` and version on the
cursor. The shared marker moves past a parked entity, so the retry replays it
with the cursor's version and no later pull brings that version back. Without
it the landed Space keeps the older version and every commit from this device
conflicts. A parked Space is never projected, so the newer version cannot
publish a stale snapshot while it waits.

The last case guards a create over an existing row. The apply pass finds the
landing target in `currentSpaces()`, which leaves out a Space whose Profile has
no sync mapping, but validates the mapped local id against unfiltered storage.
For such a Space the target is missing although its row exists, and landing it
would create a row under a `spaceId` that is already taken; because `spaceId` is
unique, SwiftData would overwrite the existing row (Profile binding and order
reset, bookmark root orphaned). The pass parks the entity instead, and
`LocalStore.createSpaceBody` refuses a duplicate `spaceId` with
`LocalStoreWriteError.spaceAlreadyExists`, which the landing-failure path also
turns into a park.

`pendingProjection` is written only for a cursor that already has a
`reconciled` baseline. A Space this device has never published has no per-field
history to preserve, so its first publication stays wholesale and is
stamped at publish time as before. `SyncableSpaces.snapshot` reads the field
back as the effective baseline for *stamps only*; `reconciled` remains what
decides whether a field changed at all.

## Default Space role

Default Space identity and the default Space role are distinct:

- The **identity** `"default-space"` — the well-known first-launch Space row
  (`LocalStore.defaultSpaceId`) and the reserved account uuid it is hard-wired
  to (`SyncableSpaces.defaultSpaceUuid`). It needs no mapping row and it carries
  the default identity's two field suppressions: `profile_uuid` and `theme_id` are neither emitted
  nor applied for it. Those suppressions are attached to the IDENTITY, tested as
  `uuid == defaultSpaceUuid` in both directions, and they do **not** follow the
  role.
- The **role** — the Space windows opened without context land on, the app-chrome
  theme anchor, and the pre-selected import target. It starts on the identity and
  moves when its holder is deleted.

The role is **synced state**: one account-level LWW register, the string key
`PhiDefaultSpaceUuid` in the existing `phi-settings` map, whose value is the
holder's account Space uuid. `PhiDefaultSpaceMirror` owns the key, both closures
and the mount-time reseed, exactly as `PinnedTabScopeMirror` does for the
pinned-tab scope; there is no proto change and no new channel. One register
cannot hold zero or two holders, which is why this is not a per-Space flag.

- **Local → register.** The one hand-off inside `SpaceManager.deleteSpace` also
  publishes the successor's account uuid. An unmapped successor publishes
  nothing: a local id must never reach the wire, and every device falls back
  until a later hand-off names a mapped Space. Agent and Incognito Spaces can
  never hold the role — the hand-off picks from `userSpaces`.
- **Register → local.** `SpaceManager.applyAccountDefaultSpace(syncUuid:)` writes
  `AccountUserDefaults.defaultSpaceId`, which is now the *applied cache* of the
  register, and republishes the default-Space theme. `currentDefaultSpaceId` and
  its 40+ readers are unchanged; only its last-resort fallback moved from "first
  in the local list" to the first live user Space in account order, ties broken
  on the synced `createdDate` rather than the device-local `profileId`.
- **Fall back, and never write back.** A register naming a Space that has not
  arrived, is not paired, is hidden inside the 30-day window, or was purged is
  left standing and the local pointer is left alone. Clearing it would be a
  device-local decision that wins account-wide, and the fallback is a pure
  function of the synced Space set, so every device agrees without a write.
- **Re-evaluation.** The register is re-applied when the settings entity lands
  (the `phiSyncedSettingsDidApply` observer), when the Space list changes
  (`handleSpacesUpdate`, which covers a Space that arrived on a later page, an
  unhide and a purge), and after every mapping pass
  (`.phiProfileMappingsDidResolve`, which covers a Space paired by the wizard
  without any local row changing). All three call the same idempotent apply.
- **Seeding.** The mount-time reseed writes the key at stamp **0**, from the
  local pointer's account identity or else from the well-known default identity.
  Seeding is not a user action, so it loses to any real hand-off, and two
  devices seeding different values converge on `lwwWinner`'s byte tie-break.
- **Account switches drop the key.** The mirror lives in the device-wide
  `UserDefaults.standard`, and unlike the other mirrored settings its value is
  an account identity. `resetPhiSyncCursorIfAccountChanged` removes the key and
  both sidecars, so the next account never publishes the previous account's
  Space uuid; the mount-time reseed then writes that account's own answer.
- **Mixed versions.** An old client neither reads nor writes the key; `merge`
  carries it through and `apply` refuses to write unregistered keys, so a round
  trip through an old client preserves the account's role. The old client keeps
  its own device-local role until it updates — as with clients where
  every client had one.
- **Not in the per-Space overwrite confirmation.** The role is not a per-Space field
  and the register is self-correcting, so the join-time diff does not mention it.

Consequence: once the role sits on an ordinary Space,
that Space carries its own `theme_id`, so the global theme picker (which writes
`setTheme(forSpaceId: currentDefaultSpaceId)`) pins and syncs a theme on it.
`resolvedThemeId` still falls back to the global theme when the holder has no
pin.

### Deleting the identity

The `default-space` row is an ordinary deletable Space. `deleteSpace` refuses
only Incognito Spaces and the last remaining user Space, so a local delete of it
was always allowed and always queued a tombstone — but the engine used to ignore
an inbound `default-space` tombstone, and `SyncableSpaces.land` assumed the row
always existed locally. Both are fixed:

- A `default-space` tombstone lands like any other: hide → `deletedAtMs` →
  30-day retention → purge.
- A live `default-space` entity whose local row is gone is created under this
  device's own `Default` profile (the default identity publishes no `profile_uuid` to resolve for
  it), still with no `theme_id` and no rebind. Before, it parked forever on
  `unresolvedProfile`.
- **Safety case.** Hiding the last live user Space would leave a device with
  none, which is the invariant `deleteSpace`'s own guard holds. When the
  `default-space` tombstone would do that — the deleting device had a successor
  this one has not received or paired yet — it is deferred on the existing
  `pendingTombstone` parking and retried every round, so it lands as soon as any
  other user Space is live here. The residual is a divergence window: the Space
  stays visible on that device until then, and a parked tombstone has no give-up
  condition (backlog B-5). The guard is scoped to this identity; an ordinary
  Space's tombstone still hides unconditionally, as it always has.
- In a mixed account, old clients still ignore the tombstone, so the Space
  lingers there until they update; the tombstone is the current value of that
  row and is redelivered on their next full replay.

## Local Space deletion

`SpaceManager.deleteSpace` is the one delete origin: the strip, Settings >
Spaces, the app menu, the CDP `agentSpace.spaces.delete` face and the startup
orphan sweep all reach its single sync hook in `finishDeletingSpace`, after the
early-return guards. The engine marks `pendingDelete` only on a cursor with an
`entityId`; a Space without a mapping (an agent Space) records nothing.

- **Cascade first, intent second.** The deletion intent reaches the engine only
  after `deleteSpaceCascadeThrowing` has committed. A failed cascade puts the
  Space back in the strip and records nothing, so no tombstone is sent for a
  Space that still exists. A tombstone for a surviving row would delete it on
  every other device, drop its mapping on `.applied`, and let the next round
  publish the surviving row as a new Space under a fresh uuid, detached from its
  account-side bookmarks and pins.
- **Identity captured up front, in-flight rounds held off.** Before the cascade,
  `PhiSpaceSyncState.beginLocalDeletion` resolves the Space's sync uuid and puts
  it in an in-memory being-deleted set; the intent carries that uuid, and the
  engine round records `pendingDelete` under it without resolving the mapping
  again. That round writes the table even while the engine is paused for
  pairing, reconfiguration or an unmapped Profile (a local write in the
  engine's round queue, so it never interleaves with a round holding a table copy); the deletion is
  published when sync next runs. Only a retired engine (sign-out, key
  invalidation) skips it. The mark ends when that round has run, or when the
  cascade fails.
- **While the mark stands, delete beats a concurrent edit.** The apply loop
  treats an arriving entity for a marked uuid like a `pendingDelete` one: it
  learns the entity id and version for the tombstone, keeps the mapping and
  lands nothing. The entity is parked in `pendingApply` so that it still lands
  if the cascade fails; a recorded deletion clears it. The mark is read before
  the entity is considered, and again after each observation that the row is
  gone, before any decision based on that absence: in the dead-mapping repair
  before the mapping is dropped, and when the landing target is missing from
  `currentSpaces()` before landing could create the row again. The later reads
  keep a round already in flight from re-landing the Space: because the mark is
  set before the cascade and held until after the deletion round, a read made
  after the row is observed absent cannot miss it. The last read covers the
  default identity too, whose row is deletable.
- **Every ending drops the mapping of a row that is gone.** An accepted
  tombstone, a `pendingDelete` finalized locally because it was never
  published, and a tombstone given up after three rejections all leave a cursor
  with `deletedAtMs` and `hidden`, and remove the Space's mapping when its local
  row no longer exists. The row can still exist when an older build recorded the
  `pendingDelete` before a cascade that then failed. For such a row the mapping
  is kept, because dropping it would publish the row as a new Space under a
  fresh uuid. With the mapping in place the cursor's `hidden` applies: the row's
  windows close, it leaves the strip like a remote deletion, and the retention
  sweep purges it after 30 days, so the device agrees with the account.
- **The last live user Space stays visible.** Hiding such a row must not leave
  the device with no live user Space, the invariant `deleteSpace` holds. When
  no other live user Space is left, the row's mapping is dropped instead and the
  row is not hidden: it stays visible and a later round publishes it under a new
  uuid. This is logged as a count.
- **The retention purge retries.** The 30-day sweep drops a Space's mapping only
  after its purge cascade succeeded, so a purged cursor whose mapping is still
  present marks a cascade that failed or was cut short, and every later sweep
  retries it. A retried uuid is skipped (and counted in the log) when its local
  row was created after the cursor's `deletedAtMs`: such a row cannot be the
  deleted Space. The check compares against the row's `createdDate`, which for
  a Space landed from the account is the account's `created_at_ms`, so it is a
  guard, not a proof.
- **The Space's bookmarks and pins are tombstoned too (R-M3-4a-78).** The
  cascade hard-deletes them in the same transaction, and their owner Space then
  fails both §4.7 owner gates (unmapped once the mapping is dropped, ineligible
  while it remains), which used to suppress every item tombstone: the account
  kept them live forever and a fresh device parked them behind the dead Space.
  Bookmark and pin publication now passes `deadOwnerDeletions` as the diff's
  explicit deletions: every item cursor with an `entityId`, a `reconciled`
  baseline and no `deletedAtMs` whose `ownerUuid` names a Space in
  `PhiSpaceSyncTable.deletedSyncUuids` (`pendingDelete`, `deletedAtMs` or
  `purgedAtMs`). These bypass only the owner gates; the row must still be
  absent, so a row that survives (a hidden Space on a receiving device, a failed
  cascade) is never tombstoned, and "cascade first, intent second" still holds.
  The set comes from durable cursor state, not from the delete event, so the
  next publication round sends them (child before folder, at most 250 per kind
  per round), a crash before that round loses nothing, and a device that deleted
  a Space before this rule shipped tombstones the items it left behind, as long
  as it still holds their cursors (the retention cascade drops them 30 days
  after the Space's own deletion). A move to a live Space made concurrently on
  another device survives: once it lands the row is live again and its owner
  refreshes to the new Space; if this device decided first, A9 cancels the
  pending deletion for the newer move, and a tombstone built on the stale
  version conflicts on the server instead of deleting the moved entity.
- **A deleted owner discards inbound items instead of parking them.** Owned
  landing passes the same set to `plan`. An inbound bookmark or pin whose owner
  Space is in it, directly or through a folder discarded with it, is resolved by
  what this device holds: never landed here, it gets a `.delete` step, so its
  cursor is finalized like a landed tombstone (payload and pending owner
  cleared, `deletedAtMs` set, `entityId`/version kept) and records the dead
  Space as `ownerUuid`, so a child arriving in a later round follows its folder
  rather than lifting to a Space root that is gone; landed here and row gone,
  the payload is dropped (`supersededByDelete`) and the item's own tombstone
  above carries the deletion; a live row still parks as before. Parked items
  are replayed every round, so trees parked by an earlier build resolve on the
  next round once the Space is known dead. A device that never had the Space
  learns its uuid from the parked items and this page's arrivals: the pull seeds
  the Space tag index with their owner uuids and retries the page's unknown
  tombstones after indexing them, so the Space tombstone records a deleted
  cursor instead of being dropped as an unknown tag. URL rules are unchanged.
  Residual: an item another device created in the Space while it was being
  deleted stays live on the account; every device that lands it discards it.
- **Known limitation: a crash between the cascade and the engine round.**
  `pendingDelete` is written by a queued engine round, not in the cascade's
  transaction, and nothing about the deletion is persisted before that round.
  If the app dies after the cascade committed and before the round wrote the
  cursor table, no tombstone is sent: the Space stays on every other device, and
  when the account next delivers its entity (a peer edit or a replay) the
  interrupted-deletion repair drops the dead mapping and lands the entity again
  under a new local id. The Space reappears here; deleting it again removes it
  everywhere. The same happens when the account is switched while the cascade
  runs, and when the engine is retired between the cascade and its round (the
  retirement also clears the facade's direct store). Closing this gap would
  need a persisted deletion intent, which is a format change.

## Profile entity

Each account Profile is one Phi entity, `PhiProfileEntity` (kind 6 of data type
2000), tagged `phi-profile:<profile_uuid>` where `profile_uuid` is the account
uuid from `sync.profileGlobalUuids`, never the Chromium basename. The payload
carries `name` (LWW `PhiSettingValue`) and `created_at_ms` (`min()` of non-zero
values; a Profile row records its creation date when it is created, and rows
created before that publish 0, "unknown"); fields 4-7 are reserved. `SyncableProfiles.merge` starts from `remote`
like every other kind, so a newer client's reserved fields survive. Deleting an
account Profile is the ordinary entity tombstone on its tag; the server is
unchanged. The key registry (`/keys/v1/profiles`) still holds every envelope and
is never deleted; it no longer decides whether a Profile exists.

Only Profiles mapped to an account Profile are published:
`PhiProfileLocalAccess.currentProfiles()` is `userAssignableProfiles` (which
already leaves out Phi Chat and the agent fallback) with a mapping, so unmapped
and local-only Profiles never reach the wire. The entity rides the Space section:
it is routed, landed and published only while the Space gate is open, lands in the
same page write as the Spaces, and `pushProfiles` runs after the same pull and
full-replay guards as `pushSpaces`, immediately before it, so a new Profile's
entity precedes the Spaces bound to it. Conflicts retry only the conflicting uuids;
unreadable tags are never committed over. The coordinator triggers a Profile round
on a debounced change of the (id, mapping, name) set of mapped Profiles.

Local names must be unique and auto-create or an inbound rename may suffix one
("Work (2)"), so a device's local name can legitimately differ from the account
name. The cursor records `localNameAtBaseline`, the local name that corresponds to
its baseline here. The snapshot publishes a local name only when it differs from
that record (a user rename), stamped like a Space field edit (edit-time
`pendingProjection`, AM-1); otherwise it echoes the baseline, so a suffixed twin
never renames the account. A baseline stored before this device had the Profile
records the current local name at the next stamping or publication. The first
publication after the drain sends the local name at stamp 0, so a derived name
never beats a real rename. An inbound entity is merged against the local
projection; when the winning name differs from what this device presents it is
applied through `applyRemoteName` (exact name, else the auto-create suffix rule)
and the resulting local name is recorded with the baseline. A rename that does not
take parks the entity in `pendingApply`, retried every round; a parked Profile is
not published over. An entity for a uuid with no local Profile here is stored as
the baseline only; auto-create reads it.

Two account Profiles can end up with the same name (two Macs renaming different
Profiles to one name at about the same time). Every device resolves this the same
way from the live entities' baselines (`SyncableProfiles.convergedNames`): among
Profiles sharing an exact name, the one whose name was set earliest
(`name.updated_at_ms`, ties to the smaller uuid) keeps it, and the others become
"Name (2)", "Name (3)"… in that order, skipping names already live on the account.
After each landed page, and before a Profile round's push, a device renames each
such loser it has a local Profile for through the inbound-rename path and publishes
the new account name as an ordinary rename (`convergedLocalName` lets it publish
"Name (2)" even when its own local rename had to fall back to a further local
suffix); losers without a local Profile here are left to the device that has them.
Then the local reclaim runs: a mapped Profile whose local name is the counterpart
of its baseline but differs from the account name takes the account name once no
other local Profile uses it, which releases a suffix the Profile had to take while
another Profile held the name. A name held by a local-only Profile (unmapped, Phi
Chat) is never free, so that suffix stays local and is never published.

A Profile tombstone is applied as described in "Profile deletion and rename"; once
recorded (`deletedAtMs`) the uuid is no longer published or auto-created. A deleted uuid comes back
only with a newer version than the tombstone it recorded; the cursor is reset and
the entity lands wholesale, and a mapping whose local Profile is gone is dropped
so auto-create recreates the Profile. A replayed older create lands nothing. The
A Profile tombstone carries no payload, so it is resolved only through an index
of known uuids: the Profile cursors, the persisted mappings, the deletion journal,
every uuid the key registry listed at its last read this process
(`SyncKeyController.lastAccountProfileUuids`, through
`PhiProfileLocalAccess.knownAccountProfileUuids()`; the registry never forgets a
uuid, so a Profile listed in that snapshot resolves on its own page), and
the owner uuids named by owned-item arrivals and by items parked earlier (the
same extension that resolves a deleted Space's tombstone, R-M3-4a-78). A pin of a
Profile this device never mapped (deleted on the account before this device joined
or replayed) therefore lands as "Profile deleted" and is discarded, instead of
parking forever on its unknown owner. A tombstone that no index names yet is kept
in `PhiSpaceSyncTable.unmatchedTombstones` (hash, entity id, version; decoded as
empty from older tables), written with each page's marker. Every unresolved entry
is retained, including when the registry has not been read or its snapshot does
not yet include the Profile. Each entry is
re-routed on every later page and pull until an owner names it, so neither a quit
nor the 64-page budget between the tombstone and the pin loses it. A live entity
for the same tag on a later page evicts the entry (the entity was recreated), and a
Profile or Space tombstone whose version is lower than the live cursor's
(entity id set, not deleted or purged) is ignored without a cursor write, so a
stale tombstone never deletes a newer entity. A pull that
starts without a marker does not seed the list (the replay re-delivers every
tombstone) and its first page replaces it. 2048 is a diagnostic threshold, not a
storage limit: above it the engine logs
`unmatched tombstones above warning threshold; retained=N threshold=2048` once
when the retained count changes. No entry is evicted to meet the threshold, since
its page marker has already advanced and an incremental pull cannot recover it.
The
pairing wizard leaves out an account Profile whose `phi-profile:` tag hash the
preview saw tombstoned (`PhiAccountSpacePreview.deletedProfileTagHashes`) and
offers the others under their live entity's name (`profileNames`): the registry
envelope keeps the name a Profile was registered with, and a rename never
rewrites it.

Cursors are `PhiSpaceSyncTable.profileCursors` (`PhiProfileCursor`), keyed by
account profile uuid, in the same `sync.phiSpaces` table as the Space cursors:
they share the drain state and the atomic table write, and a table written
before this field decodes with an empty map (no format bump). The table derives
`liveProfileEntityUuids` (an entity id and not deleted) and `deletedProfileUuids`
(`pendingDelete`, `deletedAtMs` or `purgedAtMs`).

Profile cursor loss. An older build without Profile entities that runs on the
same data directory decodes `sync.phiSpaces` with its own keys and re-encodes
it, so `profileCursors` is dropped while the shared marker keeps advancing past
every Profile entity. Back on this build, each mapped Profile has no cursor and
is committed as a create; the server answers CONFLICT for a create over a live
row whose content differs, and no incremental pull delivers that row again. The
signal is a create (no entity id, base version 0) that still CONFLICTs in a push
pass that ran right after a drained pull: the scoped conflict retry, or a timer
round's push. `pushProfiles` then arms a one-shot replay like an owned kind's
cursor-table loss (`armProfileReplayForLostCursors`): it persists a nil marker,
then sets `profilesReplayedForEmptyTable` with `hasDrainedFullReplay = false`
and `drainInProgress = true` (either write failing reports cursorSaveFailed and
leaves the latch open), logs `profile cursors lost for N mapped Profiles;
replaying data type 2000 once`, and the next pull replays the data type. The
replay lands each entity as a baseline, and the next publication is an update.
`applyProfiles` clears the latch when a pulled entity restores a cursor that had
no entity id, so a later loss can replay again; a uuid the replay never delivers
keeps the latch shut, so it cannot cause a replay every round. A CONFLICT on an
entry that had a baseline is retried as before and never arms the replay. Each
round logs `[phi-sync] profiles pushed= tombstones= conflicts= rejected=
invalid= replay_armed=` next to the Space line, counted per committed entry.

Mixed versions: an older client that receives a live Profile entity decrypts it,
finds a kind it does not own and ignores it (`routeSpaceEntity`'s unknown-kind
step); a Profile tombstone is logged as a tombstone for an unknown tag and
dropped. The marker advances and no round fails. The one visible effect is in an
older client's pairing preview, which counts a Profile entity as an unreadable
entity: `skippedEntityCount > 0` only disables the wizard's empty-account
auto-finish shortcut. There is no migration.

## Profile deletion and rename

Renames are described in "Profile entity". Deleting a mapped Profile deletes it on
every synced device where that is possible; an unmapped Profile (and Phi Chat or
the agent fallback) stays a local deletion. The server is unchanged: the deletion
is the Profile entity's tombstone, and the key registry row and the Chromium data
in the uuid's server namespace stay (which is what makes an undelete lossless).

Deleting device. `ProfileManager.deleteProfile(_:sync:)` takes
`ProfileDeletionSync`: `.none` (the user-data backup rollback, and the default),
`.userAction` and `.remoteTombstone`. A `.userAction` deletion of a mapped Profile:

1. Persists the intent before anything is deleted:
   `PhiSpaceSyncState.beginLocalProfileDeletion` writes `uuid -> local profile id`
   to the account journal `sync.profileDeletionIntents`
   (`AccountProfileDeletionIntentStore`). A failed write fails the deletion with
   nothing deleted. The journal is the durable record: losing the mapping, the
   process or the Space table does not lose the deletion.
2. Withdraws the Profile's key (see "Chromium account and key lifecycle").
3. Deletes the Profile in Chromium (chat archive journal, memories, as before).
   Chromium reports success only once the profile directory is marked for
   deletion (or was already gone), after closing its browsers without
   beforeunload prompts, so success means the deletion is committed.
4. On success removes the Profile-scoped pinned rows and the `ProfileModel` row
   (`LocalStore.deleteProfileRowCascadeThrowing`, best effort and idempotent; the
   engine runs it again when it reconciles the journal). Remotely soft-deleted
   Spaces still bound to the Profile are hard-deleted with it, with their content:
   they are deleted on the account already, and only the sync table hides them, so
   a table reset would otherwise show them again bound to a missing Profile. Then
   it delivers `.recordLocalProfileDeletion`. All of this is bound to the account
   captured before the Chromium deletion started: if `localDataAccount` changed
   meanwhile, nothing is removed or recorded (a warning is logged; only the
   process-wide in-flight mark is ended, `abandonLocalProfileDeletion`), and the
   original account's engine reconciles its journal entry (for `.remoteTombstone`,
   it repeats the row removal when it next finds the Profile gone).
   On failure removes the journal entry and gives the key back.

The engine reconciles the journal at the start of every pull, push, Profile round
and deletion round (`reconcileProfileDeletionIntents`, admitted while the
unmapped-Profile pause is on): an entry whose Chromium deletion is still in
flight is left alone, and so is every entry when a fresh bridge read of the
Profile list fails (`ProfileManager.readProfiles`, which publishes nothing); a
Profile the fresh read still lists means the deletion never happened, so the entry
is dropped. Otherwise the leftover local rows are removed again (idempotent) and: a
uuid whose peer tombstone was parked while the local deletion was in flight is
finalized without committing; a published entity gets `pendingDelete` and
`pushProfiles` commits its tombstone; a deleted or (after the full replay)
never-published uuid is finalized locally, the latter marked
`deletedBeforePublish` so a peer's later first publication is tombstoned rather
than taken as an undelete. The entry is removed only when the tombstone commits,
is given up on after three INVALID_MESSAGE rejections, or a peer's tombstone for
the same uuid lands. While an entry or
`pendingDelete` exists, an inbound entity for the uuid lands nothing (delete beats
rename) but its id and version are learned for the tombstone. The mapping is kept
until retention; Spaces whose binding names a deleted account Profile park and
never trigger the dead-mapping repair, and pins owned by it are tombstoned on
publication and discarded on landing (`deadProfileUuids`, like a deleted Space's).

Other devices (`applyProfileTombstones`, inside the pull page before its table
write). With no mapped local Profile, or one already gone, or this device's own
deletion of the uuid journaled, the cursor is finalized. Otherwise
`SyncableProfiles.tombstoneDecision` weighs `PhiProfileLocalAccess.profileDeletionBlockers`:

| Local state | Result |
| --- | --- |
| The Default Profile | undelete |
| A live user Space bound to it (not remotely soft-deleted; its own cursor neither deleted nor pending deletion) | undelete |
| Only remotely soft-deleted (hidden) Space rows | delete; the rows are purged by Space retention |
| A persistent agent Space bound to it | undelete |
| A running agent Space, an import into one of its Spaces, or a bound Space whose deletion is still pending | defer to the next round (`pendingTombstone`); undelete once it has stayed deferred for 2 hours (`firstDeferredAtMs`, wall clock) |
| Nothing | delete |

Delete runs `deleteProfile(sync: .remoteTombstone)`: the same Chromium deletion,
key withdrawal and local row removal, with no journal and nothing published; the
engine repeats the idempotent row removal, also when it finds the Profile already
gone. The engine's removal also passes the page's working table's hidden Spaces
(`removeLocalRows(ofDeletedProfile:alsoHiddenSyncUuids:)`): the table is written
only after the page, so a Space hidden by a tombstone on the same page would
otherwise stay as a hidden row bound to the deleted Profile. A failed Chromium deletion defers; after three failed rounds (counted apart
from blocker deferrals) the Profile is undeleted. A crash replays the page, finds the Profile gone and finalizes.
Undelete keeps the baseline, takes the tombstone's id and version and drops
`server`, so the next publication republishes the entity over the tombstone; the
deleting device then sees a newer live version, resurrects the cursor, drops its
dead mapping and auto-create recreates the Profile from the entity. Spaces are
never rebound to another Profile.

Local deletion uses the same hidden-row rule: the UI guard
`SpaceManager.isProfileInUse` (Profiles settings, the menu and the post-modal
re-check in `ProfileDeletionFlow`) and `PhiSpaceSyncState.blocksProfileDeletion`
ignore Space rows a remote deletion soft-deleted
(`PhiSpaceSyncState.hasLiveSpaceRow`), so a Profile whose Spaces were all deleted
on another device can be deleted here at once. Live user Spaces and agent Spaces
still block it. The hidden Spaces are removed together with the Profile (see the
deleting-device steps above).

Retention follows the Space model: 30 days after `deletedAtMs` the cursor is
trimmed to a permanent tombstone (`purgedAtMs`, keeping `deletedBeforePublish`) and
a mapping whose local Profile is gone is dropped; the cursor is the durable guard
from then on. A cursor whose tombstone is still owed (`pendingDelete`) is not
trimmed. A recorded deletion whose mapped local Profile still exists is decided
again, unless that Profile was created after the deletion: Chromium numbers
Profile basenames from a Local State counter that never goes back, so a basename
is reused only after Local State itself was reset.
`clearLocalSyncState` empties the journal with the other cursors.

## Stamps and the hybrid logical clock

Every LWW stamp on the wire is a `PhiSettingValue.updated_at_ms`, an `int64` of
epoch milliseconds. The client uses a hybrid logical clock and records supported edits at **edit**
time rather than assuming synchronized device wall clocks at publication. The wire format did not change: stamps are simply integers
that can now run ahead of wall clock.

`Sources/Sync/Phi/PhiHybridClock.swift` holds the formula below and the source-side
correction helpers (`wallClockCorrectionThresholdMs`, `wallClockCorrection`,
`corrected`), and nothing else. It is a value type of its own so the engine and
the hostless convergence harness run the *same* code rather than two copies that
could drift.

```
stamp()  = max(wallMs, maxSeen + 1)          // also advances maxSeen
observe(s) = maxSeen = max(maxSeen, s)
editStamp(editWallMs, overwritten) = max(editWallMs, overwritten + 1)
```

`maxSeen` is the largest stamp this device has ever issued or landed.
`+ 1` saturates: `Int64.max` is a legal stamp on the wire and must not trap.

### Two clocks, and which quantity uses which

`PhiSyncEngine` keeps both. Mixing them up is the most dangerous mistake in
this area, so the split is explicit:

| clock | quantities |
| --- | --- |
| `hlcNow()` — hybrid logical | the `now:` argument of every `snapshot` / `stamp` call (settings, Spaces, bookmarks, pins, URL rules), `clearedPinSplitPartner`, all rank stamps, and **`deleteDecidedAtMs`** |
| `now()` — wall clock | retention sweeps, `deletedAtMs`, `purgedAtMs`, `refusedAtMs`, the unreadable-tag record, round deadlines, `lastProfileRefreshAtMs` |

The rule of thumb: a value that is *compared against another wire stamp* is
logical; a value that is *compared against wall clock* (a 30-day window, a
timeout) stays wall clock. That split is also what the source-side clock correction
follows exactly — see "Correcting a broken clock at the source" below: the
`hlcNow()` row is corrected, the `now()` row is not.

### Edit-time stamping

A changed merge unit takes the row's own edit-date column, raised one above the
stamp of the value it overwrites:

- settings — `SyncableSettings.snapshot` stamps a changed key
  `max(now, previousSidecarStamp + 1)`, and the pass now runs from the debounced
  local-change path **before** the pull gate, so an offline edit carries its own
  time. It only runs early once `hasAdopted` is true: with no sidecar history
  `snapshot` treats every registered key as changed.
- bookmarks and pins — content fields take `contentUpdatedDate ?? createdDate`.
  The bookmark **location** merge unit (`space_uuid` + `parent_uuid`, one shared
  stamp) takes `locationUpdatedDate`, the optional column schema V13 adds to
  `TabDataModel`. A local user move writes it; a reorder inside one parent is
  rank, a landed remote move is not an edit, and the Space retag a moved folder
  performs on its descendants is diagnostic and never republished.
  The one engine-authored writer is the lift of a yielded child out of a
  remotely deleted folder, a location this device must defend against peers that
  still hold the old parent ("Edit beats delete"). A row with no recorded move —
  pre-V13, or one whose location only
  ever arrived from a peer — keeps the pre-V13 behaviour exactly: `hlcNow()`
  against a baseline, stamp 0 without one.
- URL rules — content takes `contentUpdatedDate`, the target takes
  `targetUpdatedDate`; both use edit time raised above the overwritten stamp,
  which closes the same slow-clock hole. `rank` uses `hlcNow()`.
- pin `split_partner_uuid`, `split_pane_uuids` and `split_layout`, and a bookmark's `split_layout`, stay on `hlcNow()`. They are separate from the content stamp because `updateTabSplitPartnerBody` is shared with sync
  landing, so setting `contentUpdatedDate` there would restamp landed remote
  links as local edits, and the orientation writers (`updatePinnedSplitLayout`,
  `updateBookmarkSplitLayout`) record no edit date at all. A bookmark's
  `split_extra_panes` is ordinary content and takes `contentUpdatedDate` like
  `secondary_url`.
- Spaces — there is no edit-date column to take, so the edit time is *recorded*
  instead, in the cursor's `pendingProjection` (see "Marker persistence
  boundary"). `SpaceModel` has no such column and `theme_id`, the overlay
  opacities and the Profile binding are not on the row at all — they are joined
  in from `AccountUserDefaults` at the sync boundary — so a row-level column
  could not have covered them, and would have been coarser than the per-field
  LWW the wire uses. A debounced local-Spaces change runs a stamping pass ahead
  of the pull gate: it projects the current Spaces through
  `SyncableSpaces.snapshot`, stamps each changed field at that moment, and
  persists the result. The publish pass re-projects, finds the same bytes, and
  keeps the stamps rather than issuing new ones.

  Three consequences worth naming. A field whose bytes match the **baseline**
  again — edited and put back before publishing — takes the account's own stamp
  back, so a revert publishes nothing. A field whose bytes match the **pending
  projection** keeps the stamp it was given, so a second offline edit of another
  field leaves the first field's edit time alone. And `rank` is unchanged: only
  a Space outside the retained ordering set is rewritten, and the pass records that stamp
  once instead of re-issuing it on every later local change.

  The stamping pass honours `isStopped`, the Space gate and `spaceStore` /
  `spaceAccess`, and it inherits `snapshot`'s exclusions (parked, refused,
  hidden, soft-deleted and unmapped Spaces are never projected, so a parked
  Space keeps stamping at publish time). It deliberately does **not** honour the
  pull gate — that is the point — or the `hasDrainedFullReplay` publication prerequisite, because
  that prerequisite protects the account from a device that has not seen its Spaces yet
  and this pass commits nothing; the "no baseline, no pending projection" rule
  above covers that case structurally. Identities are resolved read-only, never
  minted. A failed table write costs nothing irrecoverable: the edit is still on
  the row and the next pass re-projects it at that pass's stamp, while the
  failure itself closes `canPublishThisRound` for the round.

The bare edit column is never enough on its own: a device whose clock runs
behind would replace a value it merged from a peer with a *smaller* stamp and
lose its own, causally later, edit — which the logical floor prevents.

Everything else is still stamped at publish time, on `hlcNow()`:

| quantity | why it has no edit time |
| --- | --- |
| every **rank**, on every kind | a drag has no edit-date column on any kind. A Space rank is the one that comes closest: the stamping pass runs from the drag's own debounced round, so its `hlcNow()` is taken within the debounce of the drag rather than at the next successful pull. That is a consequence of where the pass sits, not a promise — the stamp is still an `hlcNow()`, not a recorded drag time, and it is the pass's clock that a peer compares against |
| pin `split_partner_uuid`, `split_pane_uuids`, `split_layout`; bookmark `split_layout` | the only column they could borrow is shared with sync landing, and the orientation writers record no edit date (above) |
| a Space with no `reconciled` baseline | first publication is wholesale, so there is no per-field history to preserve; the same applies to a parked Space, which `snapshot` excludes |

### Where `maxSeen` lives, and why it is not beside the marker

`phi.sync.hlcMax` is in `UserDefaults.standard`, in `PhiSyncEngine.stateKeys`.
This is deliberately the **opposite** decision from the marker above, for the
opposite reason. A user-data import replaces the account directory, so
`marker.json` and the cursor tables roll back together with the database — that
is exactly right for a progress marker. Logical time must not roll back with
it: a rewound `maxSeen` lets this device re-issue stamps the account already
holds, so an edit made after the restore can lose to the value it is trying to
overwrite. It is still account-scoped, because logical time is per account, and
`stateKeys` is what makes it so.

Losing it is cheap. On an account switch or a clean install `stateKeys` is
wiped and `maxSeen` restarts at wall clock; because pull-before-commit is
mandatory, the first pull of the first round re-learns it from every landed
stamp before any commit can be sent.

### What is observed, and the no-clamp rule

Only `PhiSettingValue.updated_at_ms` values are folded into `maxSeen`, at
landing time, before anything in the same round stamps. Explicitly **not**
`created_at_ms` — a creation instant merged with `min()`, so a peer claiming
the year 2099 must not drag the account's logical time — and not `deletedAtMs`,
`purgedAtMs` or `refusedAtMs`.

**Inbound stamps are never rewritten, and `maxSeen` is never clamped.** A clamp
on receive would change the merge input, and two devices with different wall
clocks would clamp differently, so `SyncableSettings.lwwWinner` — whose whole
contract is that it depends only on the two values — would pick different
winners on different devices. That is divergence, not a repair. Clamping only
`maxSeen` adoption is convergence-safe but worse in practice: the device with
the broken clock would then win every field permanently. A device a year ahead
therefore drags the account's logical time with it, and the clock degrades
gracefully into a Lamport counter, which still orders causally related edits
correctly.

### Correcting a broken clock at the source

The no-clamp rule above is about *receiving*. It says nothing about what this
device puts on the wire next, and that is where a wildly wrong clock can be
repaired without touching anybody's merge input. `PhiSyncHTTPClient` exposes the
`Date` response header of every successful GetUpdates and Commit as epoch
milliseconds (`lastServerDateMs`; nil when the header is absent or is not one of
RFC 7231's three HTTP-date forms). The engine turns it into an offset estimate,
`serverMs − now()` at receipt, and keeps it in
`phi.sync.wallClockOffsetMs`. There is no RTT compensation: the quantity that
matters here is measured in minutes.

| | |
| --- | --- |
| threshold | `PhiHybridClock.wallClockCorrectionThresholdMs`, **5 minutes** |
| below it | **no correction at all.** Ordinary skew is harmless — LWW never promised true-time ordering of concurrent writes at that resolution — and a re-measured correction would only jitter this device's stamps round to round |
| beyond it | the whole measured offset is applied, in either direction |

The stored value is the *correction*, not the raw measurement, so no second
reader has to re-apply the threshold. It changes only what this device stamps
next; received entity bytes remain unchanged, so every device still merges the
same inputs. A change is logged once, at metadata level (the two offsets and the
threshold, never a header or anything a user typed).

**What is corrected** is every wall-clock instant that becomes an LWW stamp, and
only those:

* `hlcNow()`'s argument — so every `now:` above, every rank, `deleteDecidedAtMs`
  and the whole settings/Spaces stamping path inherit it for free;
* the row **edit columns** `OwnedItemKind.stamp` reads, as `editWallMs + offset`.
  This half is not optional: `contentUpdatedDate`, `locationUpdatedDate` and
  `targetUpdatedDate` are written by `LocalStore` from the same broken `Date()`,
  so correcting only `hlcNow()` would leave every edit-time stamp uncorrected.
  The engine hands the offset to `SyncableOwnedItems.snapshot` beside `hlcMax`,
  and the kinds apply it *before* edit-time stamping raises the result above the stamp it
  overwrites. The columns themselves are never rewritten — they are local
  wall-clock quantities that other readers compare against wall clock.

The correction reaches **every stamp, inbound as well as outbound**. Publication
is not the only place an edit column becomes a stamp: the local projections
planning builds — `OwnedPlanInput.wallOffsetMs` → the bookmark/pin/URL-rule
`*LocalProjections` helpers, and the adoption and claiming projections in
`SyncableOwnedItems.adopt` and `urlRuleClaims` — read the same columns to form
the *local side of an incoming merge*. Leaving those raw is not a cosmetic gap:
on a device an hour fast, an **earlier** local edit beats a **later** remote one
at merge time and the uncorrected stamp lands in `reconciled`, where the
corrected outbound path can no longer undo it. What the claiming projections
keep at 0 is `hlcMax` and `now`, which is a separate constraint: edit-time stamping's logical floor
would let an untouched local row beat the arrival it is claiming. An edit time is
corrected wherever one is read.

**What is not corrected** is everything in the `now()` row of the table above:
retention sweeps, `deletedAtMs`, `purgedAtMs`, `refusedAtMs`, the round
deadlines, `lastProfileRefreshAtMs`. Each is compared against this device's own
wall clock, and correcting one side of that comparison is how a correction turns
into a bug.

Why the offset is **persisted**, and persisted in `stateKeys`: an offline edit is
stamped at edit time, so an edit on a Mac whose clock is a year out
would otherwise be stamped a year ahead the moment it publishes. The last
estimate is the best answer available until the next pull, and a broken clock is
broken by a roughly constant amount. The offset is a property of the *device*,
not the account, so `stateKeys` is coarser than strictly necessary — an account
switch wipes it. That is deliberate: one auditable list of "everything the
engine persists for an account" is worth more than the saving, and
pull-before-commit re-learns the value from the first response of the first
round, before any commit can be sent. The only window a wipe opens is an offline
edit between an account switch and the next successful pull, which is the window
a wiped `maxSeen` already has.

Stamp 0 is untouched by all of this. It still means "derived, must never beat a
real action" — no-baseline ranks, a no-baseline bookmark location with no
recorded move, the reseeded scope mirror — it is never produced by the clock,
and observing it is a no-op because `max` is. A no-baseline location that *does*
record a move takes edit-time stamping's `hlcMax` floor instead: that is what will let a
deliberately lifted bookmark survive a republish over a tombstone,
instead of leaving a location any peer can overwrite at will.

### `deleteDecidedAtMs` and pending-delete cancellation

`cursor.deleteDecidedAtMs` is written from `hlcNow()`, not `now()`, and this is
mandatory rather than tidy. The pending-delete cancellation step in `SyncableOwnedItems.plan` compares it against
`max(K.locationStamp(of: merged), K.contentStamp(of: merged))`, both wire LWW
stamps: if the decision stayed on wall clock while stamps moved to logical time,
then on any account whose logical time has run ahead of wall clock *every*
inbound entity would look newer than the deletion and the cancellation step would cancel *every*
local delete. `deletedAtMs` is the opposite case — it drives the 30-day
retention expiry against `now()` — and stays wall clock.

The cancellation predicate considers content as well as location, so a remote
rename can cancel a pending deletion. Two additional conjuncts must hold:
the cancelled deletion must land under a live parent and outside a subtree a
remote tombstone is removing this round — and they are what keeps a cancelled
deletion from landing an orphan. `contentStamp` is a kind query beside
`locationStamp`: the newest of the four bookmark content stamps, of the three pin
content stamps, or the URL rule's content-group carrier; its protocol default is
`locationStamp`, so a kind that declares no content unit uses the location comparison.

### Mixed versions

There is no format flag and no negotiation. An old client compares stamps with
`>` exactly as before and converges with a new client on every field; it simply
stamps plain wall clock, which is `<=` what a new client would stamp. On a
healthy account (`maxSeen` ≈ wall) the two are indistinguishable. The one real
cost, stated plainly: on an account whose logical time has run ahead of wall
clock, an **old** client's edits can lose to the values it is trying to
overwrite, with no user-visible explanation, bounded by the skew.

Downgrading one device is the same story locally. A build older than Space edit-time stamping
ignores the `pendingProjection` key in `sync.phiSpaces` — it does not know the
field, so `Codable` drops it — and stamps its Space edits at publish time
again. It publishes correct, merely coarser, stamps, and re-upgrading picks the
field up from wherever the stamping pass next writes it. Nothing is lost in
either direction and no table is invalidated.

## Edit beats delete

When a delete and an edit of the same item are concurrent, **the edit
wins**, whichever side reached the server first, for bookmarks, folders, pinned
tabs and URL rules alike. The reason is asymmetry of cost, not symmetry of
mechanism: a delete is easy to redo, an edit is not, and a wrongly kept deletion
costs more than a wrongly kept item. The predicate below bounds resurrection; `resurrected` counters make repeated
yielding observable and should settle near zero.

Profiles follow the same rule with one documented exception: a device holding an
unpublished rename of a Profile still deletes it when a peer's tombstone arrives
and the Profile is deletable there. A Profile can only be deleted when it has no
live Space, and a rename carries no data worth keeping. What the rule protects --
live Spaces -- undeletes instead (see "Profile deletion and rename").

**Say it plainly, because users see it:** an item you deleted can reappear on
your device when another device had an unpublished edit of it. Deleting it again
after that edit has published removes it everywhere. The folder you deleted stays
gone, but the bookmark being edited inside it reappears at the top level of that
Space.

### Direction (i) — an inbound tombstone meets an unpublished local edit

The item **yields**: the local row is kept, both cursor baselines are cleared,
the tombstone's entity id and version are harvested, `deletedAtMs` is written and
kept, and the end of the publish segment republishes the item at
`baseVersion` = that tombstone's version. Convergence here is by **version, not
by stamp**: a deletion carries no LWW stamp, so the resurrection does not have to
out-stamp anything — the server hands every device a strictly newer version of
the same client tag, including the device that deleted it. Rules may instead
transfer the edit to a quiescent merge partner; bookmarks and pins have no merge
partner, so yielding is their only outcome.

What counts as an unpublished edit is **derived**, not a column
(`SyncableOwnedItems.unpublishedEdits`): a live local row currently claims the
identity, its cursor has a baseline, and the round's projection differs from that
baseline in its content signature or its owner reference. It is OR'd with the
value-based `server != reconciled` ("we won a merge and owe the account a
republish"), matching rules.

- **Rank is not an edit.** Dragging an item does not resurrect it, dense
  re-indexing must never look like intent, and the projection carries the
  baseline's rank anyway. `is_folder` is an invariant, refused rather than merged.
- **"A live local row currently claims it" is a hard conjunct**, not an
  implementation accident. It is what makes pin scope migration safe: a
  migration is a tombstone under the old `(lineage, owner)` identity plus a create
  under the new one, and after it no live row claims the old identity, so its
  tombstone hard-deletes. Two further protections stand in front of it — a scope
  mismatch parks every arrival *and* every tombstone before either yield branch
  runs, and `normalizeVariants` re-lineaging has the same shape.
- A bookmark whose parent folder is still unpublished has no projection, so it
  does not yield. That is the conservative direction and is left as is.

### Direction (ii) — a local pending delete meets an inbound edit

The pending-delete cancellation step considers a newer stamp on any merge
unit; see "`deleteDecidedAtMs` and pending-delete cancellation" for the condition and the clock it
depends on. When the cancelled item's local row is already gone, landing
**recreates** it from the payload rather than dropping the steps — otherwise the
next round's diff would find the row missing and the delete would win after all.

For URL rules the boundary is drawn by branch order rather than by a second
predicate: an inbound entity for a soft-deleted rule reaches pending-delete cancellation only after the
transfer and park branches have found no merge partner at all. A collapse loser
points at its winner for as long as that winner exists, so an **engine-authored**
collapse deletion is never the one an edit cancels; when the winner is gone too,
the group is empty and keeping the edited rule is the coherent outcome.

### Trees: lift, never resurrect the folder chain

- A child **edited** inside a folder another device deleted yields, and the
  folder's deletion lifts it to the Space root. The folder stays deleted.
  Resurrecting it on the strength of a child's edit would be a much larger claim,
  and it would have to resurrect the whole ancestor chain to be coherent.
- A child **added** inside such a folder is not an edit of the folder either. It
  has no cursor, so it cannot yield; the same lift keeps it, and it publishes as
  a new root-level bookmark.
- A **rename of the folder itself** is an edit of the folder, so the folder
  yields and reappears — empty, plus any children that yielded in their own
  right. Its other children were deleted with an intent nobody contradicted.
- The same rule covers direction (ii): a child whose deletion an inbound edit
  cancels while its folder's deletion stands is lifted to the root. `classify`
  therefore treats a cursor with a local `pendingDelete` as a dead parent — the
  folder's row is already gone here — unless that folder's own arrival is in the
  same working set, in which case the child stays inside it.
- The landing transaction is where this is enforced. A folder `.delete` that
  still has children is **refused** by the store (`folderNotEmpty`), so lifting
  the survivors is not an optimisation: without it the whole batch would roll back
  and retry forever. `landBookmarks` lifts every surviving descendant to the Space
  root in the same batch, phase-ordered before the delete.
- A lifted child's new location is an engine-authored decision this device must
  defend against peers that still believe it lives inside the folder, so the lift
  **records** `locationUpdatedDate` when the child is in the yielded state — the
  one exception to "only a local user move writes that column". Its republish has
  no baseline, and without a recorded move the no-baseline path would stamp the
  location 0, which any peer could overwrite at will.
- **A folder-move cycle resolves by last operation wins**. Two
  devices moving F1 into F2 and F2 into F1 produce a page whose parent graph has
  a cycle. `SyncableOwnedItems.plan` step 4 is a Kahn topological sort; what it
  cannot order is a cycle, and instead of dropping it into `refused` — which
  applied **neither** move and left every device on the tree it already had —
  the planner breaks it:
  - The member whose **location stamp is oldest** loses. An exact tie is settled
    on the UUID, where the lexicographically **greater** one wins, so no device
    can disagree about which folder moves.
  - The loser goes back to **the location its own `reconciled` baseline names** —
    the account's last agreed position for it, the same bytes on every device —
    and takes that baseline's rank back with it, because a rank only orders
    siblings under one parent. It is **not** lifted to the Space root.
  - That revert is republished with an **engine-authored** location stamp of
    `max(every stamp in the cycle) + 1`, computed from the cycle's own values and
    never from the device's clock (`PhiHybridClock.editStamp`, folded into
    `hlcMax` like any stamp this device issues). Two devices landing the same
    page therefore author the same bytes, landing it twice changes nothing, and
    no peer's copy of either move can win afterwards.
  - The winner's location is left exactly as received. In a longer cycle only the
    **oldest** move is put back, which is all it takes to break the cycle; every
    other move stands.
  - If the loser has **no baseline here** — both folders are new to this device
    and arrived in one page already forming a cycle — there is nothing to go back
    to, and the Space root is the only location every device can name. That is
    the one case where a cycle does lift.
  - If the loser's baseline parent is itself **dead**, the shipped B8 rule takes
    over: `classify` already reports a tombstoned or deleted parent as `.lift`,
    and the folder lands at the Space root through that one path. No second
    lifting mechanism exists.
  - The losing move may be **this device's own**, and then its local row moves
    back too: *you moved A into B while another device moved B into A afterwards,
    so A goes back to where it was.* The planner forces the `move` step for a
    reverted folder even though the merged location now equals the baseline, and
    marks it for republication, because the account still holds the move this
    device just undid.
  - Broken cycles are counted in `cycles_broken` on the round's counter line and
    are **no longer** part of `refused`; `refused` keeps its old meaning, "the
    page was dropped", for a cycle no kind can break (pins and URL rules have no
    parent reference, so they never form one).
  - The graph is built over the page's arrivals **plus the live local rows they
    point at**, so a cycle closed by a **local row** is found too: this device's
    own move of F1 into F2 — published or not — meeting F2's arrival under F1,
    with F1 nowhere in the page. Neither device ever sees both moves in one page
    in that race, so a page-only graph would land the cycle on both of them and
    nothing would repair it. A local row's side of the comparison is its
    projection's location stamp, which under edit-time stamping is its move's own time; its
    revert is the same one an arrival gets, and it is republished, so the peer
    learns where the folder went back to. Each arrival is compared through the
    location that will actually land — the arrival merged with this device's
    projection — so a stale arrival the local row already beats is not a cycle.
  - **The projection domain is what makes that half real.**
    `OwnedItemPlanContext.localProjections` used to cover the page and nothing
    else — arrivals, parked payloads, this round's tombstones — and a folder the
    page never mentions had no projection, so the walk reached it, found nothing,
    and stopped: `b` landed under `a`, the local row kept `a` under `b`, and
    `cycles_broken` was 0 on a device that now holds a cycle. The domain is
    therefore the page's own identities **plus the live local parent chain above
    each arrival's landing parent**, computed by
    `SyncableOwnedItems.projectionDomain`. That is the smallest domain the walk
    can reach — it follows one parent edge at a time — so it adds one entry per
    ancestor per page rather than projecting the whole table. The extra entries
    are inert everywhere else: α and the step-5 merge are keyed on identities the
    page carries. **Parked payloads seed that walk exactly as arrivals do** —
    `projectionDomain` takes the whole parking map and decodes it, because a
    parked move retried on its own is a page with no arrivals at all and the
    folder this device moved under it is reachable only from the parked payload's
    own parent reference. The **hostless convergence harness calls the same function**
    rather than handing the planner every local row, which is why the gap it used
    to hide is now a gate failure.
  - One case authors nothing: the losing move was **published from this device**,
    so the commit wrote that location into its own `reconciled` and it no longer
    knows where the folder came from. Reverting the other member instead would
    undo the newer move, so it lands the arrival and waits. Every peer still
    holds the pre-move baseline, computes the same loser, and publishes the
    revert that repairs this device. Its tree holds the cycle until then.

### Pinned tabs

- A resurrected pin whose split partner was deleted (and did not itself yield)
  comes back **unlinked, silently**. No code enforces this: deleting the partner
  already clears the back-reference in the same transaction, and the republished
  pin carries the empty link at `hlcNow()`, which beats a peer's stale non-empty
  one. Yielding both halves because one was edited is explicitly not done — the
  user deleted the other half and did not touch it.
- Scope migration is never a delete an edit can beat.
- Only a **Space-owned** identity can have its yield revoked by a hidden or
  purged Space. A Profile- or App-scoped pin has no Space cursor to consult, so
  it is admitted rather than withheld; testing `spaceCursors[owner]` alone would
  have withheld those yields every round, forever.

### Mixed versions

The resurrection is protocol-invisible: an ordinary update at the tombstone's
version. An old client receives a live entity whose version exceeds its cursor's
and already resurrects it. Only new clients *yield*, so an old client that
receives a tombstone for a bookmark it has just edited still hard-deletes it and
loses the edit — nothing regresses, the guarantee is simply not yet universal.
There is no cursor-file format change. After a yield, a downgrade leaves the row
live and unpublished until the build is upgraded or the tombstone cursor expires.

## Splits of three or four panes, and split orientation

A pair keeps its original encoding: a bookmark's `secondary_url` and
`secondary_title`, and a pin's `split_partner_uuid`. A wider split adds one
field to the encrypted payload (`Sources/Sync/Phi/Proto/phi_entity.proto`), and
every split, pairs included, carries its orientation in `split_layout`; the
server stores the ciphertext and needs no change.

| Kind | Field | Value |
| --- | --- | --- |
| bookmark | `split_extra_panes` (16) | JSON array of `{"url", "title"}` for the panes after `secondary_url`, in pane order; `""` once cleared |
| pin | `split_pane_uuids` (14) | JSON array of every member's `pin_uuid`, in pane order, own included; `""` once cleared. Members share one owner. `split_partner_uuid` is `""` |
| bookmark | `split_layout` (17) | `TabDataModel.layout` verbatim: `"horizontal"` (stacked); `""` = side by side (local nil or `"vertical"`) |
| pin | `split_layout` (15) | The same value, for the split the pin belongs to |

The orientation is the only persisted arrangement: panes always sit on one
axis in pane order, which the fields above already carry. Divider positions
(`SplitGroup.fractions`) are live window state, never stored, and never synced.

- **Presence.** Unlike every other mutable field, these are absent until the
  item first has a third pane (or, for `split_layout`, is first stacked), and
  stay present (as `""` once cleared) afterwards. A side-by-side 2-pane split
  and a plain item therefore serialize exactly as before, and upgrading
  republishes only the splits that are already stacked. The merge assigns the field only
  when one side carries it, and the content signature compares its text only,
  so absent and `""` mean the same "no further panes".
- **Pin landing** follows the pair rules (section 7.4). Each member lands its
  own list, written as physical `splitPaneGuids` only once every member exists
  under the owner. Until then the row is left alone, the cursor waits on the
  first missing member in `pendingPartnerLineage`, and the snapshot re-emits the
  baseline's list rather than `""`. The member that completes the list also
  writes it to members still waiting for that same list, in the same
  transaction. A genuine local unsplit is published by the same baseline
  doctoring as an unlinked pair (`clearedPinSplitPartner`).
- **Pin orientation.** Every member carries the orientation its device holds
  for the whole split, and each member's field merges on its own, so two
  members can end up naming different values. On receipt only the split's
  anchor decides: the first of `split_pane_uuids`, or a pair's smaller lineage.
  Landing writes the anchor's value (this batch's payload, else its landed
  baseline) to every member under the owner, and the next snapshot republishes
  any member whose own field still differs. A pin in no split locally, unsplit
  or still waiting for its partner, re-emits its baseline's value unchanged.
  A link write in the same landing (unlinking a pair, emptying a member list)
  resets `layout` in the store, so a member it touches is written whatever
  orientation it held before the batch.
- **A split open in a window.** Once the store has shown this window's own
  pinned-split writes, the store is the source of truth for an open pinned
  split (`reconcilePinnedSplitPartners`): the open split adopts a landed
  orientation (Chromium re-lays it out) instead of writing its own back, and a
  landed membership change is not undone: outside its own writes the window
  never writes membership. A split linked on some members only is a landing
  still in progress (a wider unsplit clears each member's list in its own
  batch), and the window's own writes link every member in one transaction.
  The orientation is adopted only once every open member holds the same
  value and the stored links still make the open panes one split (a one-way
  pair from an older build counts; a split whose links were all cleared does
  not, so a landed unsplit leaves the open panes' orientation alone). While a write of this
  window is in flight (`pinnedSplitWritesInFlight`, at most a few seconds) the
  open split still wins, so a pinned-tabs emission computed before that write
  cannot undo it. A divider drag reports an unchanged orientation and writes
  nothing, so it cannot overwrite a landed orientation of the pinned record or
  bookmark the split stands for. A split open from a bookmark keeps its live
  orientation and panes until it is reopened.
- **Stamps.** `split_extra_panes` is content and takes `contentUpdatedDate`.
  `split_pane_uuids` and both `split_layout` fields take `hlcNow()`: the local
  writers (`updatePinnedSplit`, `updatePinnedSplitLayout`,
  `updateBookmarkSplitLayout`) record no edit date, and landing does not
  mark an orientation change as a content edit.
- **Mixed versions.** An older client keeps the field in `unknownFields` when it
  merges, so it never erases it by landing. It shows the first two bookmark
  panes, and a wider pin split as separate pins, which is what it showed before.
  When it republishes its own edit of such an item the payload loses the field;
  that payload carries no timestamp for it, so a newer device's stamped value
  wins the merge and the newer device republishes it. A device with no newer
  peer online shows the older client's view until one appears.

## Refusals, retries and account switches

The engine must preserve these persistence, retry and account-isolation rules.

- **Opening the Space gate is marker-first.** The nil marker is persisted
  before `markerMovedWhileGateShut` is consumed and the drain armed; a failed
  marker write leaves the latch standing and every live pull retries the
  arming from it (`PhiSyncEngine.armSpaceReplayIfNeeded`). The two files
  cannot commit atomically, and the opposite order let an incremental pull
  finalize a drain over the entities the shut episode walked past.
- **Inbound acceptance version.** A refused arrival records nothing and the
  shared marker walks past it, so relaxing a refusal predicate alone never
  delivers what an older build refused. `PhiSpaceSyncTable` therefore carries
  `inboundAcceptanceVersion`, compared with the build's
  `PhiSpaceSyncTable.currentInboundAcceptanceVersion`.

  | Rule | Behaviour |
  |---|---|
  | When to bump | Whenever an inbound refusal predicate of any kind is relaxed, and whenever an older build took an entity in but kept less of it than this build needs (version 2: the remote bytes of a parked owned item). The constant's doc comment keeps the version history. |
  | Older table | A table without the key decodes as 0. A downgrade re-encodes it without the key, so the next upgrade replays again. |
  | Fresh table | Starts at the current version; its first live pull is already a full replay. |
  | Trigger | A version below the current one is a third trigger of `armSpaceReplayIfNeeded`, the gate-opening replay. It persists the nil marker, then latches the version with the drain flags in one table write. |
  | Failure | A failed marker write leaves everything unchanged. A failed table write leaves the version unlatched with a nil marker. Either reports `cursorSaveFailed` and the next live pull arms again. |
  | Cost | One full re-download of data type 2000 per account per device per bump. Landing is idempotent, and publication waits for the drain like any guard-1 replay. |
  | Scope | The table is per account, so each account latches separately. A gated-off account latches when its gate opens. |

- **A loss observed at round entry stands.** Publication treats an owned
  cursor table as lost when the store reported loss at round entry, even if
  the landing in between wrote a non-empty file back; otherwise cursor-less
  local rows were committed as `entityId = nil` creates over the account tree.
- **Unreadable settings never rewind the shared marker.** A tombstoned,
  undecryptable or foreign settings entity is recorded durably
  (`phi.sync.unreadableSettings`: reason, domain-key fingerprint, build); the
  marker advances page by page and the drain finalizes as usual, so Space and
  owned-item publication continue. `pushSettings` keeps refusing through
  `storedEntityId != nil && storedLastEntity == nil`, and rewinds the marker
  there only when no record exists (a baseline lost without a refusal), so
  that one re-read restores it. The entry of a later
  pull replays the data type once, marker-first, when the domain key or the
  build has changed; a tombstone heals by the round counter, which now counts
  rounds from the record rather than requiring the tombstone to be re-sent.
  The round that arms the heal publishes no settings, whichever driver
  started it (`settingsMayPublishThisRound`, checked by `pushSettings`).
- **A parked item that lands gets a server baseline.** An owned item (bookmark,
  pinned tab, URL rule) whose inbound entity was parked lands in a later round
  with no arrival beside it, so landing has no remote bytes to write `server`
  from. The cursor therefore keeps the remote entity it was parked with
  (`pendingServer`, set and dropped together with `pendingApply`), and landing
  writes `server` from it. The parked payload cannot stand in: one parked by a
  failed or locked landing is the merge result, which may carry a local edit or
  a normalization the account does not have, and using it would mark that
  difference as published. `pendingServer` is not a baseline and nothing
  compares against it; a failed landing still writes no baseline. A payload
  parked before this field existed carries no remote bytes, and one that
  landed on an older build left a cursor with no `server` behind a marker
  that is past the entity. Inbound acceptance version 2 replays the data type
  once for both: the arrival supplies the account's bytes, and a difference
  from the landed baseline is then published. An arrival equal to the landed
  baseline lands nothing, so it writes `server` into a cursor that has none,
  and only when its raw bytes equal that baseline; a cursor's existing
  `server` is never replaced this way. Any other arrival that landed nothing
  was refused or set aside (an illegal rank is refused in the plan), and
  taking its bytes would republish the local row over the account's entity.
- **A failed account-wide reorder fails its page.** The Space table rolls
  back to what the page found, the failure counts as a cursor-save failure
  (marker held, no publication), and the replay retries the reorder; kept rank
  baselines would otherwise republish the stale local order over the peer's.
- **Rows landed into a Space belong to that Space's Profile.** Bookmark and
  Space-scoped pin landing resolve the Profile from the Space binding
  (`OwnerResolver.localProfileIdForSpace`) before any sibling or default
  fallback, and landing a parentless bookmark materializes a missing root for
  an existing Space instead of parking the batch on `rowNotFound`.
- **A pin round blocked on its scope publishes nothing** (B-3 stage 1; KB
  design `2026-09-29-b3-pin-scope-migration-stage1-design.md` 3.3-3.4). The
  key `PhiPinnedTabScope` is the desired scope and the store row the actual
  one; `LocalStore.changePinnedTabScope` moves the row and **never writes the
  key** (the settings UI or settings sync does). The migration bumps an
  in-memory `LocalStore.pinScopeGeneration` inside its transaction; it re-checks
  the browser-migration flag inside the store job as well as before queueing.
  - `PinSyncRoundState` samples the generation (before the rows) with both
    scopes. Every probe (`rescanScopes`) compares all three, so a round trip
    X to Y to X still blocks. Blocked = row != key, or anything moved since the
    sample, or `PhiPinnedTabLocalAccess.scopeFollowerBusy()`.
  - Blocked: no snapshot, no diff, and no tombstone queued by an earlier round
    (`pendingDelete`, including dead-owner deletions); these are recomputed
    from cursor state, so they are delayed, not lost. Arrivals park as before.
  - Dormant copies for another scope: the account keeps app-, Profile- and
    Space-shaped copies of a pin. `landPins` parks a copy whose owner
    resolves locally but in another scope (`localOwner` nil while the owner
    is `app`, a mapped Space or a mapped Profile) and marks its cursor
    `parkedForScope`. It is replanned every round and lands once the scope
    changes, but it is a dormant copy, excluded from held and from Needs
    attention until the scope changes. It still counts in the pins log
    line's `parked`; a separate `parked for another scope=` line reports it.
    Parking on an unmapped owner, an import lock or any other reason clears
    the flag and stays held.
  - Commit fence: right before each pin commit, after the last suspension,
    the block is re-probed; a blocked commit is dropped unsent and retried by
    a later round. Other kinds have no fence.
  - `applyPinSyncBatchThrowing(_:expectedGeneration:expectedScope:)` throws
    `scopeChangedSinceSample` and writes nothing when the generation or the
    row scope differs from the round's sample (the scope catches a sample that
    read the new generation with rows the main context had not merged yet), or
    when a create's owner shape does not match the transaction's scope
    (creates are no longer re-shaped). The engine parks the batch on it;
    no-row deletes it had already finalized stay finalized.
  - Commit fence residual: the fence's own return hop from main to the engine
    sits between the probe and `client.commit`; a migration in that hop is not
    seen by this commit (inherent, accepted).
  - Hostless checks: `build-scripts/test-sync-pin-scope-publication.sh` runs
    the sliced `publishOwnedKind` with the production pin block predicate
    and the production `beginRound` (blocked rounds, commit fence, sample
    order); `build-scripts/test-sync-pin-scope-store.sh` runs the sliced
    migration, its in-flight count and the batch fence on an in-memory
    SwiftData store (stale generation, X to Y to X, same generation with
    another row scope). No hostless check reaches the `landPins` park branch:
    it needs the SwiftProtobuf entity types.
- **The pin scope row follows the key; the key is written first** (B-3 stage
  1, design 3.1, 3.2, 3.5, 3.6).
  - Settings, after its confirmation alert and a fresh browser-migration
    check, hands its selected Space to the mounted follower
    (`preparePinnedTabScopeFollow`, before the key moves, so an attempt a
    trigger starts first takes it too; one-shot), writes `PhiPinnedTabScope`
    and then awaits the follower's first attempt
    (`PhiChromiumCoordinator.followPinnedTabScopeNow(store:preferredSpaceId:)`;
    the Space is the preferred owner when no Space is active).
    Applied shows the new scope. With a mounted follower, failed keeps it
    selected with a "finishes in the background" note and re-enables the
    picker; deferred (follower retired or key cleared) reloads the picker from
    the key and row. Without one, a failed attempt is `.failedNoRetry`: unless a
    follower has mounted for the store meanwhile (then the picker reloads and
    nothing is restored, review round 2 R2), Settings puts the
    key's previous value back if the key still holds the new scope, restores
    the picker and shows the "Pinned Tab Scope Wasn't Changed" alert through
    `RunLoop.main.perform` (amended 2026-10-10, review round 1 F1). The restore
    runs only while `store` is still the data account's; after an account
    switch during the attempt the key is the next account's and nothing is
    restored (PR #191 review finding 2). When the engine mounts for the
    store during an unmounted attempt that applies, its reset and reseed
    have put the row's old scope into the key at stamp 0; Settings writes
    the chosen scope again as the user's edit, or the mounted follower would
    migrate the row back (review round 4 F1). The key write
    is an ordinary settings edit: the debounced defaults trigger and
    `SyncableSettings.snapshot` stamp and publish it; nothing scope-specific
    is stamped or compared. While the Profile mapping pause is closed the
    stamp is taken at the first admitted round after resume (amendment a).
  - `PinScopeFollower` (`Sources/Sync/Phi/PinScopeFollower.swift`), one per
    mounted account, built in `buildPhiSyncEngine` and retired synchronously
    in `stopPhiSync()` (sign-out and account switch). Triggers: the
    `.phiSyncedSettingsDidApply` observer, mount (after the reseed, which
    still seeds a missing key from the row at stamp 0), the start of every pin
    round (`PhiPinnedTabLocalAccess.requestScopeFollow()`, before the round
    samples `scopeFollowerBusy()`), and its retry timer. The job reads the key
    now; row == key ends it, otherwise it runs
    `LocalStore.changePinnedTabScope(key)` and reads the key again, running
    again if it moved. Single-flight with a run-again flag; no target crosses
    a suspension; it never writes the key or its sidecars. A failure retries
    after 5 s doubling to 300 s (the Profile mapping reconciler's schedule);
    a trigger for the same key waits for the timer, a different key runs at
    once, including one that moved during the failing attempt. A trigger that
    finds row == key with no job to run also ends a failure in progress
    (status cleared, timer cancelled, backoff reset): the account moved the key
    back to the row (PR #191 review finding 3). A retired
    follower starts nothing and stops at its next check; a queued store job
    finishes on its own account's store. Without a mounted follower (Guest
    Mode, no sync mount, engine not built) Settings runs one attempt with no
    retry and takes the key back on failure (above); that follower is
    `singleAttempt` and reads no key once `store` is no longer the data
    account's, so a key moved by an account switch during the wait starts no
    second migration into the previous account's store (review finding 1).
    `build-scripts/test-sync-pin-scope-follower.sh` drives the real follower
    over injected effects and a manual timer.
  - Status (amendment b): the consecutive failure count and the last kind
    (`SyncPinScopeMigrationFailure`) reach the pane through
    `SyncHelper.setPinScopeMigrationFailure(_:)`, beside the Profile mapping
    pause, as the problem line "Pinned tab scope change not applied yet". It
    is not an engine `SyncProblemCategory`, and nothing is persisted.
  - Account switch: `resetPhiSyncCursorIfAccountChanged` also clears the key
    and its `.phiSyncTs` / `.phiSyncVal` sidecars, and records the new owner
    only after every cleanup step, so an interrupted cleanup runs again at
    the next launch.
  - `BrowserMigrationRunner.start` refuses (returns false, as for a run
    already in flight) while a scope migration job is in flight:
    `BrowserDataActivity.pinScopeMigrationIsPending` reads a process-wide
    count that `LocalStore.changePinnedTabScope` holds from its queueing check
    until its store job returns, for every caller (design 3.6 as amended
    2026-10-10, not "row != key": a follower in retry backoff does not hold
    the runner, because the store refuses a scope job once a run has started
    and the run plans from the row scope). The wizard says why Start did
    nothing for either refusal.
- **An account switch drops the account's `marker.json`.** The entity cursor
  in `UserDefaults.standard` is wiped on a switch; resuming a previously used
  account from its advanced marker with no entity id would make the next push
  a create that overwrites that account's settings. One full replay per
  switch is the price.
- **Bootstrap never loses the ARK after the account exists.** Once
  `PUT /keys/v1/account` succeeded the ARK is cached and the recovery code is
  returned no matter what; a failed device registration is parked as the ARK
  sealed to this device's own key (`phi.sync.pendingDeviceRegistration.<id>`,
  ciphertext only, with its key state beside it) and finished by
  `unlockAtStartup()`. The exception is evidence that the account was reset
  after this setup created it (see "Account key state"): an account read that
  shows another setup's recovery envelope or no account, or a named
  registration refused with `key_state_changed`. Nothing is then registered,
  parked or cached, and no code is shown. The recovery-code
  window refuses to close until the user confirms they saved the code.
- **A revoked device identity is rotated, not resubmitted.** `POST
  /keys/v1/devices` answering 409 rotates the device key and retries once,
  except 409 `key_state_changed`, which rotates nothing and is not retried. The
  key is stored `ThisDeviceOnly`, so a migrated or restored Mac does not share
  an identity with its source.
- **Key API requests are bound to the stack's account.** `SyncKeyStack.make`
  builds its token provider around the account id it was given: a request
  from a stack whose account is no longer the signed-in one gets no token, and
  `KeyEnvelopeAPIClient` never sends a request without one (it throws a
  transport error instead of an empty bearer, which callers must treat as
  transient, not as a sign-out). A bootstrap suspended across a sign-out of A
  and a sign-in as B therefore fails its `POST /keys/v1/devices` under B and
  is finished under A from the parked registration. Token renewal within the
  same account passes: the id is compared, not the token.
- **A retired `SyncKeyController` writes nothing.** Teardown calls
  `retire()`; a pass parked in a network call when the account went away
  resumes on the next account's token and used to register every unmapped
  local Profile into it under the old ARK. `retire()` also cancels the shared
  auto-create round, and the round, `createLocalProfileAndAdopt` and the repair
  pass check retirement after every await and before every create, adopt or
  mapping write. A stopped round returns `.failed` without posting
  `.phiProfileAutoCreateDidRun`. When the bridge's create completes after
  retirement, the Profile stays local and unmapped (it is not deleted), never
  enters `profileIdsBeingCreated`, and only metadata is logged. An adopt whose
  own lookup is in flight at retirement can still write its mapping, into the
  retired account's mapping store.
- **Guest migration ignores soft-deleted rules** on both stores: a Space
  deletion soft-deletes its rules for the sync tombstone, and a Guest store has
  no engine to purge them.

## Account key state

Every ARK belongs to one account key state, named on `/keys/v1` by
`key_state_id` (a UUID, never reused). An account reset ends the key state and
the next setup starts a new one. A writer may name the key state of the ARK it
hands to the service; the service checks the name in the same transaction and
refuses a stale one with 409 `{"code":"key_state_changed"}`, writing nothing, so
a device that still holds an ARK from before a reset cannot seal it into the new
account. A `key_state_id` in any answer is a binding the service checked and
stored with the bytes it comes with; anything else answers `""`. The client
names only an id it obtained together with its ARK. Athena reads this device's
envelope and creates its own domain key only when the envelope is named.

Why / when: 2026-12-02. The fourth review of Athena sync stage 1 found that
released builds named nothing, so Athena could not create the account's first
Folio key on devices enrolled after the service change. The fifth review found
that the evidence used to name an unnamed device (the account's current key
state reported next to the `phi` key) let a device holding an ARK from before a
reset name itself if it was the first to write `phi` in the new account, that
bootstrap went on after a read showing another setup's account, and that a
downgrade could pair a parked key state id with another envelope. The sixth
review (also 2026-12-02) found that a device knowing its key state could still
create `phi` unconditionally with an old ARK: through the fallback on a 404
from the conditional route, or when the ARK was dropped while the first read
was in flight.

2026-12-07, decided by the product owner: with only a bound `phi` key as
evidence, no device of an account set up before key states (or set up later by
a build that names nothing) named its envelope unless the user joined again with
the recovery code or reset sync, so Athena's sync never turned on for existing
users. For an account with no recorded reset, the account's current key state
reported with an unbound `phi` key is evidence again (rule below), replacing
"an unbound `phi` key is never evidence" and the consequence that followed from
it. The service keeps a record of every reset, which survives the reset, and
sends the account's key state only for an account without one; that rule also
came from the product owner on 2026-12-07. What remains is stated below. The
rules below are the result.

- **The ARK and its key state travel together.** `AccountKeyManager` keeps the
  id next to the ARK under `arkLock`; both are set and cleared together
  (`currentKeyStateId`; `currentARKAndKeyState` reads the pair in one lock
  acquisition). Nil means not known. On reads a missing field, JSON null and
  `""` all mean "not named"; ids are otherwise opaque and sent back as received.
- **Where each flow gets the id.**

  | Flow | Source of the id |
  |---|---|
  | Bootstrap | `PUT /account` answers 200 with the `key_state_id` that write created: used directly. Only when it answers 204 with no body (an instance that predates key states), `GET /account`: the same `recovery_ark_envelope` this bootstrap sealed (random nonce, so that row is this setup's) gives its id, possibly none; another envelope, or no account (404), means the account was reset and set up again in between, so the setup is void (`AccountKeyError.keyStateChanged`: nothing registered, parked or cached, no code shown); a read that fails (network, 5xx) leaves the ARK unnamed and setup continues. |
  | Parked registration | The envelope stays under `phi.sync.pendingDeviceRegistration.<id>`, where older builds read it. The id sits under `phi.sync.pendingDeviceRegistrationKeyState.<id>` together with the SHA-256 of the envelope it belongs to, and is used only while that digest matches the envelope found. An older build (after a downgrade) can replace or remove only the envelope; a leftover id would otherwise be sent with another envelope, refused as stale, and that parked ARK, possibly the only copy, dropped. A mismatched or orphaned id is ignored and removed; an entry without one registers unnamed. |
  | Recovery code | The same `GET /account` answer the recovery envelope came from (named only while that envelope was written with a check). |
  | Join by approval | The approver sends its own id with the grant (none when it has none); the joiner takes `granted_key_state_id` from the same `GET /join-requests/{id}` answer as the envelope. |
  | Startup unlock | `key_state_id` of this device's `GET /devices/{id}/envelope`. |
  | `phi` domain key | See the last three rules below. |

- **Writes name it when it is known.** `POST /devices` (only together with
  `ark_envelope`), `POST /join-requests/{id}/approve`,
  `PUT /devices/{id}/envelope` and the conditional `phi` write carry it; it is
  omitted when not known. An instance that predates key states ignores it and
  reports none, and every flow then behaves as before. The app has no
  recovery-code rotation (`POST /keys/v1/recovery` is never called), so the
  service's named rotation has no client here.
- **`key_state_changed` is matched on the body code only**
  (`KeyAPIError.keyStateChanged`); every other 409 keeps its meaning. It never
  rotates the device key. What each flow does with it:

  | Flow | Outcome | What the user sees |
  |---|---|---|
  | Bootstrap | Nothing parked, ARK not cached, `AccountKeyError.keyStateChanged` | Setup error page ("Couldn't connect to sync…") with **Try again**, which re-runs routing from the account as it is now |
  | Parked retry at startup | Entry cleared, nothing unlocked, `.needsJoin` | The ordinary join/recovery choices |
  | Recovery code | ARK not cached, `AccountKeyError.keyStateChanged` | Code entry stays open with the connection error; a retry reads the account again |
  | Join (joiner) | ARK not cached, `pollJoin` answers `.expired` | "Request expired" page with **Try another way** |
  | Approved join row of a start-over request (`completeApprovedReset`, the same `pollJoin`) | ARK not cached, `.expired`; the journal is cleared as for an expired request | The start-over page "Request ran out" with **Start over again** (`.resetRefused(.expired)`) |
  | Approve (approver) | The request stays pending | Devices pane error "Couldn't load sync information…" |
  | `phi` create | `PhiDomainKeyManager.domainKey()` throws; nothing is written and nothing is cached | The sync round fails on the existing "domain key unavailable" path (status shows a sync error) and is refused again each round, until the next unlock finds no envelope for this device and goes to the join choice |
  | `phi` create, conditional route answers 404 (not a refusal) | `domainKey()` throws `KeyAPIError.http(404)`; nothing is written | Same "domain key unavailable" path, status "Server error"; each later round retries and succeeds once an instance with the route answers |

- **Phi Browser creates the `phi` key named when it knows the key state, and
  never with an ARK it no longer holds.** `PhiDomainKeyManager.domainKey()`
  reads the ARK and its key state together (`currentARKAndKeyState`) once,
  before the first request, and again immediately before the create. If the
  manager no longer holds that ARK (discarded, self-revoke, reconfiguration),
  nothing is written and it throws `ProfileKeyManagerError.notUnlocked`. If it
  does, the id it holds now is used (it may have been named meanwhile); an id
  known at the start is kept for that ARK. With a key state id the key is
  created only with `PUT /keys/v1/key-states/{id}/domains/phi`: 204 created
  (bound to that key state); 409 `key_state_changed` throws (above); any other
  409 means another key already exists, which is re-read and adopted as before;
  404 means an instance without the route, and nothing is written (there is no
  fallback). Only an ARK with no known key state creates on the unconditional
  `PUT /keys/v1/domains/phi`, as released builds do. So during a service rollout
  or rollback, a named device's first `phi` create waits for an instance that
  has the route; an account's real devices are never locked out by a key a
  device with a previous ARK wrote.
- **Evidence for naming an unnamed device.** `GET /keys/v1/domains/phi`
  reports the key's own binding (`key_state_id`: the key state its writer named
  on the conditional route, or vouched for later; `""` for a key written on the
  unconditional route or before key states) and the account's current key state
  (`account_key_state_id`, read in the same snapshot; absent from an older
  instance). Only an existing key counts (the first read, or the winner re-read
  after a lost create race; never a key the same call just created), and only
  once it has opened with this device's ARK, while `AccountKeyManager` holds
  that ARK with no key state:
  - bound to K: a named device wrote it, or vouched for it, under K with this
    ARK, so this ARK is K's. The device is named K. The account field is not
    used.
  - unbound, read with `account_key_state_id` K: the device is named K, and
    when that succeeded it vouches for the key under K (rule below), so the
    account's other devices then name themselves from the binding. This is how
    the first device of an account set up before key states that comes up
    names itself, with no action from the user. The service sends the field
    only for an account with no recorded reset, which covers every account as it
    stands today and every account that is never reset.
  - unbound, and the field absent (an older instance) or `""` (an account with
    a recorded reset): nothing is named. An account reset from now on is named
    only through the strict paths (the id carried from setup, recovery or
    approval, or a bound `phi` key), so a device from before that reset cannot
    be named through the `phi` key.

  Naming is `nameKeyState(_:provenFor:)`: it re-seals the ARK to this device's
  key, sends `PUT /devices/{id}/envelope` with K (the service checks in that
  write that K is current; `key_state_changed` records nothing and vouches
  nothing), and records K next to the ARK only if the manager still holds the
  same ARK.
- **A named device vouches for an unbound `phi` key.** When an existing key
  reads unbound, opens with this device's ARK, and the manager holds that same
  ARK with key state K (read with `currentARKAndKeyState`, again right before
  sending; a dropped ARK sends nothing), the same envelope bytes are submitted
  to the conditional route under K. The service binds a
  byte-identical unbound key to K, after which the account's unnamed devices
  name themselves by the rule above.
- **Naming and vouching are best effort, and retried while they can still
  succeed.** Both run off the domain-key load path and never delay or fail a
  load; a failure is logged and changes nothing. `PhiDomainKeyManager` keeps
  what an evidence step still owes (the naming and/or the vouch) with the
  evidence it rests on (the envelope bytes, the key state to name with, the ARK
  that opened the key), and a later load, including one served from its cache,
  tries again: one attempt at a time, no sooner than 30 s after the first
  failure, doubling to at most 15 minutes, reset when the owed work changes
  (for example the naming succeeded and only the vouch is left).
  - May pass, so retried: network and 5xx failures, a 404 from an instance
    without the conditional route (the vouch), a naming already in flight.
  - Given up: on success; on an answer final for that evidence
    (`key_state_changed`, the account was reset since; for the vouch, a
    conflict, another key is there); when the manager no longer holds that ARK;
    on sign-out or a stopped sync (`clear()`), and when a newer server read
    replaces the evidence.

  Reusing stored evidence is safe: the service checks a naming against the
  account's current key state, so evidence from before a reset is refused,
  never applied. A retry that succeeds behaves like a first success (the id is
  recorded only while the same ARK is held unnamed, `onKeyStateNamed` fires
  once, the vouch follows a naming from the account field). A manager that
  already has an id never names again; a bound key is never vouched for.
  Decided 2026-12-07 after review: a short service failure at the first naming
  otherwise left the device unnamed, and Athena's sync paused, until the next
  launch.
- **Athena hears of a naming at once.** After a naming succeeds (from a binding
  or from the account field), `AccountKeyManager.onKeyStateNamed` fires; the
  coordinator wires it to `SharedDeviceItemPublisher.signalChange()`, which
  posts the shared device item's change notification without writing the item
  (see "Shared device item"). Athena retries its key fetch at that signal
  instead of at its next periodic retry. `AccountKeyManager` knows nothing of
  the shared item, and nothing in sync waits on, branches on or fails because
  of it.
- **What remains.**
  - A device from before a reset running a build that names nothing can still
    register late (for example a parked registration) and be the first to write
    `phi`, unconditionally and unbound, with its old ARK. That write still
    succeeds and breaks the account's Phi sync until it is reset again, as
    before. A build that names its key state cannot do this: its registration
    and its `phi` create are refused.
  - For a reset from before the service kept its record, such a device is also
    named from the account field at its next key load and binds that key, so
    keys made from its envelope (Athena's Folio key) cannot be opened by the
    account's real devices. Accepted: for a key state that exists today, the
    time in which a stale device could have been first to write `phi` is long
    past, and Phi sync of that account is already broken. The service can
    withdraw the path entirely by no longer answering `account_key_state_id`.
  - An account that is reset from now on and set up again by a build that names
    nothing gets no automatic naming: its devices are named by a recovery-code
    join once they run this build. One set up again by this build needs none
    (setup names the key state).
- **Known gap.** Profile key writes are still unconditional: they do not name a
  key state.

## URL Rules

URL rules are the fifth entity kind (`phi-urlrule`) and the third owned-item
kind registered with the engine, under the label `urlrules`. The engine has no
rule-specific branch: the kind is data in the `ownedKinds` list, and the round
order is settings, Spaces, bookmarks, pinned tabs, URL rules — rules are always
the last kind on a page, so the "last kind landed but the marker not yet
written" restart window falls on them.

- A rule's owner is its target **Space**, never a Profile: the wire carries
  `target_space_uuid`, and the Profile is derived from the Space the device
  resolves it to. A rule whose `target_space_uuid` does not resolve on this
  device is parked — its target is never rewritten to some other Space and the
  entity is never discarded.
- Deleting a rule locally is always a soft delete: the row keeps its identity,
  gains a `deletedDate`, and the round's diff turns it into a tombstone. The row
  itself is hard-deleted only after that tombstone is `.applied`, and a soft
  row that never got its tombstone out is purged 30 days later.
- Three automatic merge passes run over rules that look identical (same
  normalized host, path prefix and target): a claim pass re-keys a matching
  local row onto an inbound identity instead of creating a second row
  (`adopted`), a collapse pass soft-deletes all but one member of a settled
  group (`collapsed`), and a yield pass keeps an unpublished local edit alive
  when a remote delete arrives for the same rule (`transferred` /
  `yield_no_partner`). The last pass is this kind's edit-over-delete policy; its
  user-visible consequence is stated once, under "Edit beats delete".
- The cursor table lives in `users/<sub>/sync/urlrules-cursors.json`. Its field
  set is exactly the one the bookmark and pinned-tab tables use; the merge
  partner of a rule is a column on the local row, not a cursor field.
- Two flags on the shared Space table, `urlRulesHadRecords` and
  `urlRulesReplayedForEmptyTable`, decide whether an empty table is a loss and
  gate the one-shot full replay that repairs it. They are independent of the
  bookmark and pinned-tab flags. A birthday mismatch clears neither flag; only
  explicit reconfiguration, which clears the native sync state, does. The
  replay flag is also re-armed by any later load of the cursor table that
  returns a published cursor, never by a save, so that a second loss can be
  repaired too. The loss criterion is never "local rows still
  carry a `syncId`": every live rule row carries one, so that test would replay
  the whole type on every round.
- The local projection is not frozen at the start of a round. The first read
  seeds the round; after every landed page the engine re-reads the rows. A
  failed re-read keeps the previous projection and is never treated as zero
  rows. A failed first read fails the kind closed for the round
  (`local_read_failed`), the same as the other two kinds.
- A page whose arrivals, tombstones and parked items are all empty still runs
  the rule kind's plan and landing (`landsEmptyBatch`), because local
  convergence for rules does not depend on an inbound entity.
- Landing translates each plan step to one batch operation keyed by `syncId`,
  computes the dense per-bucket order for the source and target buckets, and
  applies the whole page as one transaction. When the transaction commits, the
  engine re-reads the rows and asks the local access to refresh the Chromium
  routing table once per page — the change publisher alone cannot be relied on,
  because it deduplicates on instances SwiftData refreshes in place.
- The counter line for `urlrules` ends with six rule-specific fields:
  `normalized`, `owner_moved`, `adopted`, `collapsed`, `transferred`,
  `yield_no_partner`. Their steady state is zero. `normalized` counts inbound
  entities the engine had to normalize before landing (those are republished,
  unless refusal rejects the entity: a refused entity lands nothing, and
  neither its normalization nor a claim on it republishes the local row);
  `owner_moved` counts the target changes that survived batch merging.
  `adopted`, `collapsed`, `transferred` and `yield_no_partner` are filled by the
  claim, collapse and yield passes. `transferred` counts the transfers that
  wrote at least one merge unit; a transfer that loses every unit writes nothing
  and is not counted. `yield_no_partner` counts the yields whose rule had no
  merge partner at all — it is how a legitimate leftover is told apart from a
  defect, so it is never inferred from `resurrected`.
- An inbound tombstone for a rule that still holds an unpublished user edit does
  not hard-delete the row. If the local merge partner of that rule is at rest,
  the edit is transferred onto the partner per merge unit (content group and
  target, each with its own stamp, the target side comparing against
  `max(row stamp, effective account stamp)`) and only then is the row hard
  deleted; both operations run in the same landing transaction, and the
  transaction re-reads the source row first — if the user saved it between the
  pre-pass and the transaction, neither operation runs and the tombstone is
  parked for the next round. If the partner exists but is not at rest, the
  tombstone is parked. If there is no partner row at all, the rule yields: the
  row stays, both baselines are cleared, `deletedAtMs` is written and kept, and
  the end of the publish segment republishes the rule from that tombstone's
  version. Every publish segment re-checks that admission, because the
  republication can fail or be interrupted; a rule whose target Space has since
  gone hidden or purged has the yield revoked and the row hard-deleted instead.
  Bookmarks and pinned tabs also yield, without the transfer
  and park branches, which need a merge partner; see "Edit beats delete".
- While a rule's inbound entity is parked because its merge partner is not at
  rest, the round's diff emits no tombstone for it and writes nothing at all
  into its cursor. Both conjuncts matter: an owner-shaped park is not covered by
  the guard, and a plain collapse loser never carries a parked entity.
- Local rule edits reach the engine through the store-level
  `urlRuleChangesPublisher()` (debounced in the store, deduplicated on value
  snapshots), never through the UI publisher. The coordinator subscribes with a
  bare sink and tears the subscription down with the engine.
- An App rule ([URL rules](url-rules.md)) is an ordinary rule whose `host` is
  `app:<bundle id>`; the wire format and schema are unchanged. Only the Mac
  client evaluates it, for external opens, and it is never pushed to Chromium.
  The inbound host refusal accepts that one colon (`URLRuleKind.isSourceAppHost`).
  Clients that predate App rules refuse the host as `malformedHost`, so they
  neither show nor route it, and their marker walks past the entity. After
  upgrading, the acceptance-version replay lands them (see "Inbound
  acceptance version").

## Source and verification

The implementation entry points are under [Sources/Sync/Phi](../Sources/Sync/Phi)
and [Sources/Sync/Keys](../Sources/Sync/Keys). The native bridge is declared in
[PhiChromiumBridgeHeader.h](../Sources/ChromiumBridge/PhiChromiumBridgeHeader.h).
`PhiSyncEngine`, `SyncableSettings`, `SyncableSpaces`, `SyncableProfiles`,
`SyncableOwnedItems`, `BookmarkKind`, `PinKind`, `URLRuleKind` and `PhiHybridClock` own
the rules above.

Focused suites in [Tests/PhiBrowserTests/Sync](../Tests/PhiBrowserTests/Sync)
cover pairing, marker persistence, failed/paginated pulls, merges, logical
clocks, status and account retirement. Store-level suites cover throwing writes,
rollback and migration. The pairing reset is covered by `PhiLocalDataResetTests`
(preconditions, order, reruns, postconditions), `LocalStorePairingResetTests` (the
store wipe, forced `default-space`, counts), `SyncPairingLocalResetMarkerTests`
(the marker and its clearing hooks), `SelfRevokeTests` (cleanup clears the marker;
the controller's no-history check; the account reset's journal, cleanup and
refusals) and the first-replay cases in
`PhiSyncEngineSpaceTests` and `PhiSyncEngineOwnedItemsTests`. The account reset is also covered by `DevicesSettingRemoveDeviceTests` (the
offer and its outcomes), `KeyEnvelopeAPIClientTests` (body-code mapping) and the
hostless `build-scripts/test-sync-pairing.sh` (journal, resume) and
`test-sync-devices.sh` (wire mapping). Account key states are covered by the
hostless `test-sync-key-state.sh` (every flow, parked entries, naming),
`test-sync-devices.sh` (wire fields, `key_state_changed`, account create id and the conditional domain write) and
`test-sync-join.sh` (what setup shows). Use the [testing guide](testing.md) for hosted execution;
compiling an XCTest bundle does not execute it.

The [convergence harness](../Tests/SyncConvergence/README.md) exercises production
merge/stamp functions with simulated replicas. Run it as a regression gate after
changing merge, stamp, tombstone or landing-decision logic:

```sh
bash build-scripts/test-sync-convergence.sh
```

It requires Python 3 and the pinned `swift-protobuf` checkout described in its
README. It uses a service model, not a live sync backend. Inspect
[ExpectedFailures.swift](../Tests/SyncConvergence/Sources/SyncConvergence/ExpectedFailures.swift)
alongside a result: exit 0 means no unexpected property failure, not that every
property is satisfied. Exit 1 reports an unexpected violation; exit 2 means an
expected failure stopped reproducing and needs review.

The current `bookmarks.associativity` and `urlrules.associativity` expected
failures arise from a deliberate position/rank rule: rank merges by LWW within
one position, but when positions differ the position winner supplies its rank,
because rank has meaning only within that position. Different fold orders can
therefore choose different legal ranks. This does not split the account: pulls
and version-checked commits sequence replicas through one server value. The
harness separately checks convergence and quiescence for the counterexamples.
Changing the rule changes user-visible order after a cross-Space move, so it
requires a product decision, not merely a merge-layer cleanup. Do not erase
expected failures without changing the rule and its witnesses, and do not
substitute the model for real storage/network acceptance.

Use the [Sync E2E cases](sync-e2e-test-cases.md) for two-Mac acceptance, including
mixed versions, recovery and current limitations. Record native, framework and
service versions rather than carrying forward historical pass/fail claims.
