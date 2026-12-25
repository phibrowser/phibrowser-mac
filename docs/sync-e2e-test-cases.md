# Sync E2E test cases

> **On the data core's integration branch** (`integration/phi-data-core`) the legacy sync
> code and the `build-scripts/test-sync-*.sh` harnesses named here are removed, except
> `test-sync-profile-pause.sh`. See [Phi data core integration](phi-data-core.md), "The removal
> of the legacy layers".

This is a reusable manual acceptance reference, not an execution report. All
cases start as **Not run** in a fresh run. Record the actual native app, embedded
framework and service versions; source references alone do not establish which
features a distributed build contains. The service must implement the contract
required by each case, especially duplicate-create conflict handling.

## Scope and acceptance rules

| Area | What to verify |
| --- | --- |
| Account and keys | First-device setup, recovery code, device approval, restart, sign-out and device removal; starting over from a Mac that is not set up for sync, and answering that request on a Mac that is |
| Pairing | Account Profile identity, local Profile mapping, Space mapping, overwrite review, which wizard pages show (automatic completion when nothing needs a decision), the sync method step and replacing a Mac's data with the account's |
| Phi data | Registered settings, Spaces, bookmarks/folders, pinned tabs and URL rules |
| Chromium data | Eligible Profile-scoped preferences, history, extensions/settings and sessions; confirm each datatype is enabled in the tested framework |
| Reliability | Offline edits, concurrent changes, clock skew and correction, edit-vs-delete, notifications, reconnect, replay, persistence failures and account isolation |
| Exclusions | Chromium passwords, cookies and autofill are rejected by this service. Phi owns bookmark sync; Chromium BOOKMARKS is disabled. The reserved `PhiChat` Profile is local-only. Conversation storage is a separate feature. |

Profile pairing is in scope; do not infer that all Profile names, avatars or
settings synchronize. The Sync UX cases below cover settings and setup. Ordinary
open tabs are not Phi pinned tabs: Chromium session data must not be interpreted
as a requirement to recreate every tab automatically on the other Mac.

- **P0:** smoke/release-critical data safety and principal user journeys.
- **P1:** full regression, conflict and recovery coverage.
- **P2:** compatibility or extended robustness coverage.
- **Manual:** QA can use the app and device/network controls.
- **Assisted:** requires an engineering-provided fixture, instrumented build,
  network proxy or staging fault injection. An unavailable fixture is **Blocked**,
  never Pass or Not applicable by default.
- Run normal data operations in both directions, A → B and B → A. Verify the
  rendered behavior and persisted result after restarting B, not just a log line.
- For ordinary small datasets with healthy networking, use **60 seconds as the
  initial QA observation window**, not a contractual latency guarantee. Record
  actual convergence time and investigate an overrun. A UI that catches up only
  after restart does not pass a live-update case.
- With SSE unavailable, observe at least two fallback intervals plus in-flight
  work (start with 150 seconds). Current native defaults are 60 seconds for
  fallback, 300 seconds when healthy, a 45-second watchdog and a 5-second tick.
  Large initial replays use completed rounds/pages as well as elapsed time.
- Stop edits before comparing convergence. Check identities/counts, values,
  ownership, tree structure and order on every device. In a quiet steady state,
  changes must not repeatedly publish themselves. Identical titles alone do not
  prove that two rows are the same entity.

## Test environment and reusable fixtures

1. Use two separate Macs, **A** and **B**, with matching sync-enabled native and
   Chromium builds. Use **C** for the third-device and long-offline cases. A
   second app instance with a different `--user-data-dir` is not full isolation:
   native preferences, account storage and Keychain may still be shared.
2. Use disposable test accounts **U1** and **U2**. Record the actual endpoints
   and deployed service artifact; a product version string alone does not
   identify service behavior. Do not mix environments within a run. A case
   marked *create-guard* requires a conflicting create to return CONFLICT with
   the live entity identity/version. Confirm this capability in the designated
   test service; otherwise record the case as **Blocked**, never as Pass.
3. Prepare a fresh-install fixture and a populated-account fixture separately.
   Have engineering prepare any full reset using the current reset runbook;
   deleting only the app or only Chromium data does not reset native cursors,
   pairing mappings, account keys or server state. Preserve a backup before
   fault injection. Do not reuse recovery codes across independently reset
   accounts.
4. On U1 create Profiles **Work** and **Personal**, and ordinary Spaces **S1**,
   **S2** and **S3**. Bind S1/S2 to Work and S3 to Personal. Keep at least two
   live user Spaces for deletion cases. Map corresponding Profiles and Spaces
   across devices; local directory names and local IDs need not match.
5. In S1 create folder **QA-Folder**, nested folder **QA-Nested**, four bookmarks
   with distinct `https://example.com/sync-qa/...` URLs, and two pins. Add three
   URL rules: a path-specific S1 rule, an S2 rule and an Incognito-target rule.
   Use reachable QA-controlled pages for history, cookies and extension tests.
6. Give all new data a run-specific prefix such as `SYNC-<run>-<case>`. Record
   a before/after manifest: settings, Space fields/order, bookmark paths/URLs,
   pin scope/order and rule host/path/target/ask/order. Use synthetic secrets.
7. Except in the clock-skew case, enable normal clock synchronization. Disable
   automatic app replacement in the test package so the build cannot change
   during a run. Record network and app foreground/background state.

The default precondition below is U1 paired on A/B, the populated fixture fully
converged, and both apps online. A case-specific precondition overrides it.
Reset the relevant fixture between destructive/conflict variants; do not let a
previous case's hidden Space or pending edit determine the next result.

## Account, keys and device lifecycle

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-A01 | P0 / Manual | Fresh U1 and A. Sign in and complete sync setup. Copy/save the recovery code, select “I've saved it”, select Back and “I've saved it” again, try an incorrect code and then re-enter the saved code. Complete matching and restart A. Also close/reopen or restart between saving and verification. | The code warns it is shown only once. The next screen has blank input; Back re-displays the same code only while the window stays open, and a reopened or restarted setup has no Back and never re-displays the code. Incorrect input cannot start sync. Pending confirmation survives reopening/restart despite device unlock. Correct input allows matching; only full setup enables sync. |
| SYNC-A02 | P0 / Manual | U1 initialized on A; B is fresh. Sign in as U1 on B, choose “Enter a recovery code”, enter A's code and complete pairing. Create one bookmark on each Mac. | B joins the same account; existing data arrives and both new bookmarks propagate once. A's existing data remains intact. |
| SYNC-A03 | P0 / Manual | Fresh B joining U1. Try an invalid code, then a valid code belonging to U2, then U1's correct code. | Incorrect codes cannot unlock U1 or expose its data. Failure remains recoverable; the correct code can complete joining without resetting A. |
| SYNC-A04 | P0 / Manual | Fresh B requests approval. On A open Settings → Sync, compare the displayed verification code and approve the matching request. Finish pairing on B. | Request/device and code correspond on both Macs. B progresses without hanging; it receives U1 data only after approval and mapping. |
| SYNC-A05 | P1 / Manual | Repeat new requests independently: deny on A; cancel on B; let the displayed expiry pass before trying approval. Then create a fresh request and approve it. | Denied/cancelled/expired requests do not enroll B. B can retry or select recovery. A fresh valid request succeeds; the UI never remains indefinitely on a completed request. |
| SYNC-A06 | P0 / Manual | A/B both joined. On B choose Settings → Sync → Removal → “Remove this Mac from sync” → “Remove…”. First cancel the confirmation; then repeat and confirm. Change data on A. Restart B and later rejoin it. | Cancel changes nothing. Confirm stops B's sync while retaining its local Spaces, bookmarks, history and pins. New changes from A do not land while removed. Rejoining requires approval or recovery; no automatic reuse of removed membership. |
| SYNC-A07 | P0 / Manual | Disposable account with A as its only active device. (1) Open Settings → Sync on A, press “Reset…” in the Removal section, then cancel the confirmation. (2) If a pairing gate is present, choose “Remove this device from sync…” there, then cancel the reset confirmation it offers. (3) Join B, then return to A's Settings → Sync. | (1) The Removal row reads “Reset sync” with a destructive “Reset…” button and no “Remove…”; cancel changes nothing. (2) The gate keeps the remove-first flow: the removal is refused with the last-device explanation and “Remove this device and delete all sync data…” is offered; cancel changes nothing. (3) Once A's device list shows B, the row reads “Remove this Mac from sync” with “Remove…”. Existing data/keys remain usable throughout. If B joins after A's list loaded and Reset is confirmed, the server refuses with `not_last_device`: A shows “Another device has joined this account since, so nothing was deleted…”, reloads its list, and the row returns to the removal. |
| SYNC-A08 | P0 / Manual | Sign B out of U1; change A's data while B is signed out. Sign B back into U1 and complete any required unlock/pairing. | Signed-out B stops account sync. Reauthentication resumes sync and catches up, including when Profile UUID/key are unchanged. There is no permanent disabled engine or destructive overwrite of A. |
| SYNC-A09 | P0 / Assisted | A Canary build on staging with the inactivity threshold and cooling-off lowered through server configuration (stable builds offer the choice too, but production keeps the 30-day and 48-hour defaults, so the case cannot be run there in one sitting). U1's only enrolled Mac A is powered off and its activity is older than the threshold; B is fresh. On B sign in, open sync setup and choose “Start over without the old data”. Read the explanation, press Continue and sign in again in the browser. On the waiting page press Close, then look at Settings → Sync with setup closed. | The third choice appears only on the join-method page of an existing account. The explanation lists, in order: deletion that cannot be undone, 30 days unused, sign in again, nothing deleted for 48 hours and then finished on this Mac, other Macs asked first. A full sign-in is demanded even with a live browser session. Once the browser hands the callback to Phi, Phi comes to the front with the setup window on top, without a Dock click. The waiting page shows the date in B's locale. Settings → Sync shows “Start over pending” with the same date, B's verification code and “Cancel request”, and no “Set up sync on this device” card (ruled 2026-12-06: no second setup entry beside the row); Cancel request brings the card back. |
| SYNC-A10 | P0 / Assisted | As SYNC-A09 up to the waiting page, then keep the waiting page open across the date with A still off. Repeat with a new request: press Close, keep Settings → Sync open across the date, then press Continue on its row; also open the pane only after the date. | The waiting page reads “You can finish starting over on this Mac from <date>. Nothing is deleted until you do.” Nothing is deleted at the date: the open waiting page changes to “Ready to start over” with Cancel request and Continue. Continue deletes the old sync data and enters first-device setup (the introduction page); setting up creates a new recovery code. A, powered on later, shows Set up sync again. With setup closed, the Settings row reads “You can finish starting over from <date>.” and turns into “Ready to start over” with Continue and Cancel request at the date (or at once when the pane opens later); nothing executes and no window opens until Continue, which opens setup and executes. While the row is pending with a date or ready the pane shows no “Set up sync on this device” card. A setup window that finds the request past its date any other way (“Set up sync on this device” while the row still reads “Open sync setup to see when you can finish starting over.” after a lost answer, or Try again) shows “Ready to start over” with Cancel request and Continue and deletes nothing until Continue; Cancel request there returns to the join choices. |
| SYNC-A11 | P1 / Assisted | As SYNC-A09 up to the waiting page. Note the code on B's waiting page. Power on A during the window and let it unlock; answer its alert with “Yes, let that Mac join”, compare the code in “Check the code” with B's, and press “Same code, let it join”. Repeat once pressing “Cancel” in “Check the code”, then Approve in A's banner. Repeat with a new request and answer “No, it wasn’t me”, then press “Open Account Page”. | A shows “Was that you?” after unlock with B's name, platform, request date and the date from which B can delete the data; Return does not approve. B's waiting page, ready page and Settings row (pending and ready) show the same code under “A Mac set up for sync will ask whether this was you…”. After Yes, A shows “Check the code” with only B's code, which equals B's; Return does not confirm. Cancel there sends nothing: B stays waiting and A's banner stays; Approve in the banner shows “Check the code” again. Same code: A shows “That Mac can now set up sync. Nothing was deleted.”; B's waiting page turns into the approved join and pairing completes; nothing is deleted on the server. No: A shows “Someone may have access to your account.” and the button opens the account page; A's sync keeps working; B shows “Another Mac declined this request.” and returns to the join choices; its pending row disappears. |
| SYNC-A14 | P1 / Assisted | As SYNC-A09 up to the waiting page, with A online and Settings → Sync closed. On B make a new request; on A press “Not Now” (or Escape). Open A's Settings → Sync. Relaunch A. Press Approve (or Decline) in the banner; for Approve, compare the code and press “Same code, let it join”. | The alert appears within seconds of the request (SSE `account` event; within a minute with SSE down). Not Now decides nothing and the alert does not come back in that launch, even after A's Settings or another unlock. Settings → Sync shows the banner “A Mac asked to start sync over” above the device list with Approve and Decline, and B's row in the waiting list shows its 48-hour expiry and “Asked to start sync over. Answer above.” without a code. After a relaunch the alert shows once more. Approve goes through the same “Check the code” step as the alert's Yes. The banner's buttons give the same outcome alerts and the banner disappears when the request resolves (also when B cancels it). |
| SYNC-A12 | P1 / Assisted | As SYNC-A09 up to the waiting page; let A sync during the window with a build that predates the alert, then let the date pass. Separately, request while A was used within the threshold. | At the date B shows “A Mac set up for sync was used…” and returns to the join choices; nothing is deleted. A request while A is recent is refused at once with the date A was last used. |
| SYNC-A13 | P1 / Manual | On B's start-over explanation press Continue, then Cancel while the browser sign-in is open; then sign in with a different account. Later, on the waiting page and in Settings → Sync, press Cancel request, once offline and once online. Assisted: repeat the offline cancel with a request whose date is about to pass. | Cancel returns to the explanation and sends nothing; another account's sign-in shows an inline error and keeps the current session. Offline cancel shows an error and keeps the request; online cancel withdraws it and B can ask again at once. After an offline cancel on the waiting page, keep the window open across the date and go back online: the window shows “Ready to start over” with Cancel request and Continue and deletes nothing until Continue. The same when the window is closed after the offline cancel (or the offline cancel was pressed in Settings → Sync) and setup is opened again before the date and left open. Assisted, with a proxy that delays answers: close the window while its request or status read is still out, open setup again at once, then let the answer through; the new window waits on its spinner or waiting page until then, and Settings → Sync still shows the request afterwards. |
| SYNC-A15 | P1 / Assisted | As SYNC-A09 up to the waiting page, then press Close on B and keep B's Settings → Sync closed. (1) On A answer Yes with the matching code; open B's Settings → Sync and press “Continue setup”. (2) New request: answer No on A; open B's pane and press Dismiss. (3) New request: let it be refused at its date as in SYNC-A12; open B's pane and press Dismiss. (4) New request: open B's Settings → Sync first and keep the pane open, approve on A, and only then press “Cancel request” on B. Repeat (4) answering No on A. | B's row is read from the server each time the pane loads. (1) It reads “Request approved” with “A Mac set up for sync let this Mac join. Nothing was deleted. Continue setup to finish.”; “Continue setup” opens setup on the approved join and pairing completes; nothing is deleted. No “Set up sync on this device” card is shown beside it. (2) “Request declined” with “Another Mac declined this request.” and Dismiss. (3) “A Mac set up for sync is still in use” with Dismiss; a request that ran out reads “Request ran out”. Dismiss removes the row; the “Set up sync on this device” card is shown beside these three rows and after Dismiss. A pane that is already open does not change by itself when A answers. (4) Cancel request neither withdraws nor forgets a request that A already approved: the row turns into “Request approved” with “Continue setup”, and setup completes from there. After a No on A the same press shows “Request declined” with Dismiss. |
| SYNC-A16 | P1 / Assisted | As SYNC-A09 up to the waiting page with A powered off. Let B's date pass and do not press Continue on B. Power on A and let it unlock. (1) Press “Not Now”, open A's Settings → Sync, then press Decline. (2) New request, same start, but keep the data: on B press “Cancel request”, choose “Request approval from another device”, then approve B's ordinary request on A as in SYNC-A04. (3) Clock behind: before B's date set A's clock back by more than the time left; after the date has passed on the server press Yes on A, compare the code and press “Same code, let it join”. | (1) After the date A's alert has no “Yes, let that Mac join”. Its text says the time to let that Mac join from this Mac has passed, that declining keeps the synced data, and how to keep the data if the request was the user's own. Its buttons are “No, it wasn’t me” and “Not Now”; Return presses neither. The banner reads “… It can no longer join from here. Decline if this was not you.” and offers only Decline. The waiting list has no row for B. Decline shows “Someone may have access to your account.”; on B, Continue then deletes nothing and B shows “Another Mac declined this request.” (2) B's ordinary request appears in A's waiting list with its code; it is approved without any start-over step, B joins and nothing is deleted. (3) A still offers Yes and the code step. After “Same code, let it join” A shows “That request already expired.”, nothing is approved, and the banner then offers only Decline. After A is relaunched with the clock still behind, Yes is offered and refused once more. |
| SYNC-A17 | P1 / Manual | A is enrolled, unlocked and has Phi running with Settings → Sync closed. Put A to sleep (or turn its network off) for longer than the inactivity threshold. Make the request on B while A is asleep. Wake A (or turn its network on). Do not open Settings and do not relaunch. | A shows “Was that you?” within seconds of its sync connection coming back, without opening Settings → Sync, relaunching or waiting for the fallback poll. If “Not Now” was already pressed for this request in this launch, no second alert appears and the banner is in Settings → Sync. |
| SYNC-A18 | P1 / Assisted | A proxy on A that can fail single routes. B has a pending request and A answered “Not Now”. (1) Fail `GET /keys/v1/reset-requests/pending`, let the join list through, and open A's Settings → Sync. (2) Stop failing the route and at once, before the banner appears, press Approve on B's row; press Cancel in “Check the code”. (3) Repeat (1), stop failing the route and at once press Deny on B's row. (4) Repeat (1), keep failing the route, press Approve and then Deny. | (1) No banner; B's row looks like an ordinary waiting row with Approve and Deny. (2) Approve opens “Check the code” with B's code: the account key is never sent to a start-over request without that step. Cancel sends nothing. (3) Deny declines the request itself, not only its join row: A shows “Someone may have access to your account.” with “Open Account Page”, B shows the declined request, and the server records A as the Mac that declined. (4) Each press shows “Couldn’t load sync information. Check your connection and retry.”; nothing is approved or denied, B's row stays and B keeps waiting. |

## Profile and Space pairing

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-P01 | P0 / Manual | A has Work/Personal. Before joining, B has two distinguishable local Profiles with different names and test history. Explicitly map B's Profiles to their intended account Profiles. | Matching follows the selected account identities. Work data reaches Work and Personal data reaches Personal; matching is not inferred solely from display names or local directory names. |
| SYNC-P02 | P0 / Manual | B has an extra local Profile/Space. In pairing choose the available “add as new” choices rather than mapping it to A's existing data. | A new account identity is created; existing account objects are not overwritten. After convergence the new eligible data is visible on A under its own identity. |
| SYNC-P03 | P0 / Manual | A has multiple account Spaces. B has only its initial default Space. Join B and complete the wizard (with only default data on B it completes on its own; see SYNC-P21). | No Space matching is asked of B; the account Spaces are added to B automatically; QA need not create placeholder Spaces on B. Catch-up starts at gate opening, without waiting for the 300-second healthy polling interval. |
| SYNC-P04 | P0 / Manual | Give a local non-default Space on B different name, icon, color, theme and light/dark opacity from the account Space. Map it to that Space. Review the diff, go Back, then finish and Apply. | The overwrite review shows changed supported fields and local/account values accurately. Back applies no Space overwrite. Apply adopts the reviewed account fields; default-Space role is not misleadingly presented as a per-Space field. |
| SYNC-P05 | P1 / Manual | Leave an actionable mapping unresolved; try Finish. Navigate Back/Continue, then restart while pairing is incomplete. Complete it after restart. | Required unresolved decisions cannot be silently skipped. Restart safely resumes/reconstructs outstanding pairing. No duplicate account Profile/Space is created by retrying a completed step. Do not expect Back to undo already completed Profile registration. |
| SYNC-P06 | P0 / Assisted | Fail the wizard's remote-summary fetch, then a mapping write, independently. Retry after restoring service/storage. Also attempt app interaction while it loads. | Failure is visible and retryable; the app does not deadlock. No unreviewed overwrite or partially mapped Space publication occurs. Successful retry completes and triggers catch-up. |
| SYNC-P07 | P1 / Manual | After normal convergence create another local Profile and Space on A, and exercise runtime pairing on B when required. | New account identities are discovered without reinstalling. B's Space uses the resolved intended Profile; no fallback to an unrelated/default Profile leaks its browsing context. |
| SYNC-P08 | P0 / Assisted | While U1's pairing/request is in flight on B, sign out and sign in as U2. Release the delayed U1 response. Repeat with delayed key/device registration. | U1's old controller cannot register keys/Profiles into U2, apply U1 mappings to U2 or wake U2's engine with stale work. U2 remains isolated. |
| SYNC-P09 | P0 / Manual | Rename a synced Profile on A, then a different one on B. Rename a Profile on A to a name another local Profile already uses on B. | Each rename reaches the other Mac. A name already taken on B is applied with a suffix ("Work (2)") and the suffixed name is not published back: A keeps the plain name. |
| SYNC-P10 | P0 / Manual | Delete a synced Profile with no Spaces on A while B is online. | The Profile disappears from B shortly after, with its chats archived and its sync stopped. It does not come back after restarting either Mac. |
| SYNC-P11 | P0 / Manual | Quit B. Delete a synced Profile on A. Start B. | B deletes the Profile once it catches up. |
| SYNC-P12 | P0 / Manual | After P10, sign a fresh Mac C into the account and complete setup. | C does not create the deleted Profile, does not offer it in Profile matching, and its Devices pane shows no pending pairing for it. |
| SYNC-P13 | P1 / Manual | Map B's Default Profile to an account Profile, then delete that account Profile on A. | B keeps its Default Profile and republishes it; A recreates the Profile, empty except for what Chromium sync restores. |
| SYNC-P14 | P1 / Manual | Quit B. On B the Profile still has a user Space that A never received. Delete the Profile on A, then start B. | B keeps the Profile and its Space (edit beats delete); A recreates the Profile and receives the Space under it. |
| SYNC-P15 | P1 / Assisted | Delete a synced Profile on A while A's sync is paused for an unmapped Profile, and separately while A's first full replay has not finished. Quit A in between and restart it. | The deletion is published once sync resumes; it is never lost and the Profile is not recreated on A. |
| SYNC-P16 | P1 / Assisted | Older build rewrote the table (cursor loss): with synced Profiles on B, run an older build without Profile entities on B's data directory for a few minutes while A makes a change, then run this build on B again. | B logs one `profile cursors lost` warning, runs one full replay, then normal rounds: the Sync pane shows no "Server error", the `[phi-sync] profiles` line shows no conflicts, and no Profile is re-created or duplicated on either Mac. |
| SYNC-P17 | P0 / Manual | A (this build) is enrolled; its Default Profile is named “Personal” and it has a local “Work” Profile. Before joining, B (this build) renames its Default Profile to “Work” and has a second local Profile named “Personal”. Join B and open Profile matching. Try to choose A's “Work” for B's Default and A's “Personal” (A's Default) for B's “Personal”. Repeat on an account whose Profiles were all registered by an older build. | B's Default row and A's default Profile carry the Default badge. B's Default is preselected to A's default Profile despite the names; its picker never offers A's “Work”, and no other local's picker or “Assign to” offers A's default Profile, which has no “Create on this Mac” option; B's “Personal” is not preselected to it and defaults to registering as new. After Finish, B's Default data reaches A's Default. On the older-build account, every account Profile stays selectable for B's Default and the name match still preselects. |
| SYNC-P18 | P1 / Manual | A and B (this build) are verified on one new account with no Profiles yet. Finish Profile matching on both at nearly the same time, so each registers its own Default. On each Mac add a Space to the Default Profile and let sync run. Then join C. | Each Mac keeps its own Default on the account default it registered; the other device's default appears as an ordinary local Profile (auto-created), and the other device's Space lands under it instead of staying unassigned. C's Default is preselected to one account default and the other is offered as an ordinary Profile (assignable, creatable). Logs show one default-identity conflict per extra default and no identifiers beyond the 8-character prefix. |
| SYNC-P21 | P0 / Manual | A is enrolled with its Default Profile, a second Profile “Work” and Spaces under both. B is a fresh install with only its Default Profile and default Space. Join B to the account. Repeat with B holding one extra Space, and again with B holding one extra local Profile. | With only default data, the wizard shows no Profile or Space page: it moves from verification to the submitting status page, titled “Setting up sync…” because no choice was made (a submission that followed a page says “Applying your choices…”), and completes. “Work” is created on B, and A's Profiles and Spaces appear on B after catch-up; no Profile or Space is duplicated on A. With an extra Space or an extra Profile, the sync method step shows first (B has data that could be replaced); choosing Merge then shows only the Spaces page (step bar "1 Sync method · 2 Spaces", Back returns to the method step) or the Profiles page respectively. |
| SYNC-P19 | P0 / Manual | A is enrolled with several Spaces, bookmarks, pinned tabs and URL rules. B (only its Default Profile) holds unwanted data: two extra Spaces with open tabs, bookmarks in the default Space and in an extra Space, pinned tabs and URL rules. Note the server's entity counts. Join B, choose **Use your account's data**, review the confirmation page and press **Replace this Mac's data**. | The method step's comparison card counts B's data and the account's: the account line's bookmarks, pinned tabs and URL rules match what A shows (folders and items of Spaces deleted by older clients not counted), or show the kind's name if the account holds an entity B cannot decrypt. The confirmation lists the extra Spaces (open tabs close), bookmarks, pinned tabs, URL rules and synced settings to remove. After completion B has exactly A's Spaces, bookmarks, pinned tabs, URL rules and synced settings; B's extra Spaces and their windows are gone and its default Space holds only A's items. A is unchanged and the server's entity counts are unchanged (nothing from B was published). Restart B: the result persists. |
| SYNC-P20 | P0 / Manual | As SYNC-P19, plus B has an extra local Profile “Scratch” with history and a window open on “Scratch”. Join B, choose “Use your account’s data” and replace. | The confirmation’s “Removed from this Mac” card names “1 profile: Scratch” with the caption “Its history, extensions and site data on this Mac are deleted too.”; there is no per-Profile choice. After Replace, “Scratch” and its Chromium profile directory are gone from B and its window is closed; A never receives a “Scratch” Profile. B’s Spaces, bookmarks, pinned tabs and URL rules match A’s. |
| SYNC-P22 | P0 / Manual | As SYNC-P19 on B, with enough extra Spaces that the reset visibly takes a moment. (1) Press Replace and, while “Replacing this Mac's data…” is showing and B's extra Spaces have started closing, force-quit Phi. Restart B and open Settings › Sync › Continue setup. (2) Assisted variant from a fresh B: make enrollment fail after the reset finished (an engineering fixture that fails the enrollment write; turning the network off right after the extra Spaces are gone is not reliable, because completing enrollment is a local write). On the error page choose Finish later, turn the network on, then Continue setup. | (1) B is unpaired after the restart and nothing from B was published. Setup opens directly on the confirmation page, locked to “Use your account's data”, with no Back and the earlier Profile choices fixed; Replace completes. (2) The error reads “Couldn't finish replacing this Mac's data…” (never “Nothing was lost”) with Retry; Finish later closes the window with B unpaired; re-entry lands on the same locked confirmation and Replace (or Retry before leaving) completes. Both converge to the SYNC-P19 result with no duplicate Profiles or Spaces on A or the server. |

## Settings and Spaces

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-S01 | P0 / Manual | Change each supported setting on A, one at a time, then reverse direction: Cmd-T new-tab behavior, full URL path, bookmark bar visibility, bookmark bar on new-tab page, Incognito-close warning, layout, automatic picture-in-picture mode, appearance, theme and selection tint. | B receives each registered value and its actual behavior/UI updates. Restart preserves it. No claim is made that every setting in Preferences is synchronized. |
| SYNC-S02 | P0 / Manual | A already has non-default settings. Prepare B with conflicting local values but no sync adoption history, then join. | B initially adopts account settings. Its pre-join defaults do not overwrite A. Subsequent explicit B edits synchronize normally. |
| SYNC-S03 | P1 / Manual | Disconnect A/B after a common baseline. Change different settings on each; reconnect. Then let B observe an A change to one setting, change that same setting on B, and sync again. | Independent keys survive together. A causally later edit to the same key wins. Both Macs converge without settings flipping back and forth. |
| SYNC-S04 | P0 / Manual | Create an ordinary Space on A. Edit its name, icon, color, theme and opacity, one field at a time. Reorder it; repeat from B. | Exactly one corresponding Space appears. Fields and account order converge; its Profile binding remains correct. Local navigation and opening a bookmark use that Profile. |
| SYNC-S05 | P1 / Manual | With a shared baseline, disconnect A/B. Rename S1 on A and change its icon on B; reconnect. Then perform two successive offline edits to different S1 fields on A before reconnecting. | Independent field edits are preserved. Reconnect/publish time does not retimestamp an older pending edit into a new user decision. Fields/order stabilize after merging. |
| SYNC-S06 | P0 / Manual | Delete ordinary S2 on A with bookmarks, pins and rules attached; leave other user Spaces alive. Wait, restart B and reconnect C if available. | S2 disappears on peers. Its content is not reassigned to an unrelated Space/Profile. Hidden retained rows do not count as live UI data; no peer recreates S2 just because it retained rows. |
| SYNC-S07 | P0 / Manual | With S1 available on both Macs, delete the original default Space. Open a context-free window; restart and compare both devices. Try deleting the last remaining user Space separately. | The original default identity can be deleted; the default role transfers and converges. Context-free windows use the resolved live default. The last live user Space cannot be locally deleted. |
| SYNC-S08 | P1 / Assisted | On B delay delivery/mapping of the successor Space while A deletes the original default Space. Deliver the successor later. | B retains a usable Space while the default tombstone is deferred. Once a successor is live/mapped, deletion and role resolution complete. B does not overwrite the account's role with its temporary local fallback. |
| SYNC-S09 | P1 / Manual | Inspect the original default Space on both Macs while changing themes and other ordinary Space properties. Create/use Incognito and agent Spaces. | The `default-space` identity does not synchronize a Profile binding or per-Space theme pin. Global theme settings still synchronize. Runtime Incognito/agent Spaces do not become ordinary paired user Spaces. Once the default-Space role sits on an ordinary Space, that Space carries its own `theme_id` and the global theme picker pins and syncs a theme on it: expected behavior, not a leaked suppression. |
| SYNC-S10 | P1 / Manual | Hand the default-Space role to a successor on A by deleting its current holder, while B has not yet paired that successor Space. Compare the resolved default Space and context-free window target on both Macs. Then pair the successor on B. | B falls back to the first live user Space in account order and writes nothing back: the account register keeps naming the successor A chose, and B's temporary local choice is never published. Once the successor is paired on B, B adopts the originally registered Space without a second hand-off, and both Macs resolve the same holder. |
| SYNC-S11 | P1 / Manual | From a shared S1 baseline, disconnect A and rename S1 offline. On online B, which has already observed that baseline, rename S1 later to a third value and let it publish. Reconnect A. Separately, on one Mac change an S1 field and put the original value back before the change publishes. | B's causally later rename wins on both Macs; A's older offline rename does not overwrite it when it finally publishes, and no rename flips back afterwards. The edited-and-reverted field publishes nothing: no entity update, no peer-visible change and no reordering. |

## Bookmarks and folders

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-B01 | P0 / Manual | Create a root bookmark, folder and nested bookmark on A. Rename them, edit a bookmark URL, reorder siblings and delete a leaf, waiting between actions. Reverse roles. | Values, hierarchy and sibling order converge with one entity per action. Opening the bookmark on B uses the correct URL and the owning Space's Profile. Deleted leaves remain absent after restart. |
| SYNC-B02 | P0 / Manual | Move a bookmark between folders, then move a folder with children from S1 to S2. Include a nested folder. | The whole visible subtree reaches its intended owner/location once. Descendants are not left behind, duplicated or spuriously moved back by later rounds. |
| SYNC-B03 | P1 / Manual | Disconnect A/B. Rename one shared bookmark on A and move it to another live folder on B. Reconnect. Repeat with both devices moving it to different live folders. | Independent content/location changes survive together. Competing moves choose one consistent location, without duplicates, orphan nodes or oscillation. Concurrent edits are not judged by which network request finished last. |
| SYNC-B04 | P0 / Manual | Disconnect A and rename a previously synced bookmark. On online B delete that bookmark and wait for the deletion to publish. Reconnect A. After convergence delete it again from B. | The unpublished edit survives and the bookmark reappears on B with that edit. The later deliberate deletion, after the edit is observed, removes it everywhere. Reappearance in the concurrent phase is expected. |
| SYNC-B05 | P0 / Manual | Repeat B04 with A editing a child while B deletes its parent folder. Repeat independently with A adding a new child, and with A renaming the folder itself. | Edited/new children survive at the Space root while the unedited deleted folder stays gone. A renamed folder **does reappear, empty**, together with any child that survived in its own right; unedited deleted children are not resurrected with it. No dangling parent or infinite retry remains. Known limitation: a folder whose deletion is cancelled on a later page does not get back the children already lifted to the Space root — record it, do not fail the case. |
| SYNC-B06 | P1 / Manual | Offline A only reorders a bookmark. B deletes it and publishes; reconnect A. | Reordering alone does not count as a content/location edit that defeats deletion. The bookmark stays deleted on all devices. |
| SYNC-B07 | P0 / Manual | Reverse B04's direction: disconnect A and delete a previously synced bookmark there. On online B rename it or change its URL and let that edit publish. Reconnect A. Repeat on an account whose logical time has run ahead of wall clock. | A's pending local deletion is cancelled and the bookmark survives on every device carrying B's content, including when logical time is ahead of wall clock. If its parent folder was deleted in the same operation, it survives at the Space root. Deleting it again after B's edit is observed removes it everywhere. |
| SYNC-B08 | P1 / Assisted | Produce a yielded bookmark with B04 or B05, then have engineering redeliver that same tombstone to the device that has just yielded (a replayed page or a repeated delivery of the current tombstone value). | The redelivered tombstone does not hard-delete the yielded row. The item stays live, its republication at the tombstone's version still happens, and after convergence it is present on every device with the surviving edit. |

| SYNC-B09 | P1 / Manual | Take A and B offline. On A move folder F1 into F2; on B move F2 into F1 (a 3-folder ring is a useful second run). Reconnect B first, then A. Also run it with A reconnecting first. | The move with the newer location stamp stands and the older move is undone — that folder returns to where it was before its move, not to the Space root. Every device shows the same tree with no cycle, and the user who made the older move sees their folder back at its previous parent. A device that had already published the losing move may show the two folders nested inside each other for one round until a peer publishes the revert. |
| SYNC-B10 | P0 / Manual | Bookmark a split of four tabs on A, and a split of three tabs. Confirm both on B, then on A remove one pane from the 4-pane bookmark. Repeat with B on an older build that predates wider-split sync. | B shows each bookmark with all its panes in A's order, and the removal reaches B. With the older B, B shows the first two panes; a rename on the older B reaches A without A losing its further panes. |
| SYNC-B11 | P0 / Manual | On A stack (Change Layout) a 2-pane split bookmark and a 4-pane split bookmark; keep a third split side by side. Confirm on B, then switch one back to side by side on A, then change one on B. Repeat with B on an older build that predates orientation sync. | Each bookmark opens on B in A's orientation and the later change on either Mac wins on both; the side-by-side one never changes. The older B opens them side by side as before, and a rename on the older B does not reset A's orientation. Divider positions are not synced. |

For B03 (and for
R03 in the rules section), the rank a moved item lands on inside its new owner
follows the non-associative rank-coherence rule, which is a registered expected
failure of the convergence gate for bookmarks and URL rules. Devices still
converge and nothing is lost, but the settled order may differ in corner cases:
report it with the manifest, do not fail the case.

## Pinned tabs

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-T01 | P0 / Manual | For each offered pin scope (App, Profile, Space), pin two distinct pages on A, edit supported title/URL fields, reorder, then unpin one on B. | Pins converge in their proper scope and order; the unpinned item does not return. Profile/Space-owned pins do not leak into unrelated owners. App scope is intentional account-wide visibility. |
| SYNC-T02 | P0 / Manual | With existing synced pins, change the global pin-scope setting through supported scopes. Verify both devices after each settled transition; restart B. | The scope setting and migrated pin identities converge. Old-scope identities disappear without losing the intended pins or retaining duplicates in old and new owners. |
| SYNC-T03 | P1 / Assisted | Delay the scope-setting update to B while delivering pin entities/tombstones created by A's scope change. Then deliver the setting. | Mismatched-scope arrivals/deletions wait safely and are processed after scope agreement. A scope-migration tombstone is not incorrectly treated as a user deletion defeated by an edit. |
| SYNC-T04 | P1 / Manual | Create a pinned split pair. Confirm it on B. Offline A edits one pin while B deletes the pair/partner; reconnect. Run independently for Profile and Space scope. | An edited surviving pin is retained. If its partner did not also survive, it returns unlinked; no broken split or phantom partner remains. A Profile-scoped pin is not blocked by a nonexistent Space owner. |
| SYNC-T05 | P1 / Manual | Reverse T04's direction: disconnect A and delete a synced pin there, including a run where the deleted pin is one half of a split pair. On online B edit that pin's supported title/URL fields and publish. Reconnect A. Run independently for Profile and Space scope, and repeat on an account whose logical time runs ahead of wall clock. | A's pending deletion is cancelled and the pin survives in its own scope with B's content on every device, also when logical time is ahead of wall clock. A split partner that was deleted and not itself edited stays gone, and the survivor returns unlinked; no broken split or phantom partner remains. |
| SYNC-T06 | P0 / Manual | Pin a split of four tabs on A, and a split of three tabs. Confirm on B; restart B. Then unsplit the 4-pane pin split on A. Run for Profile and Space scope, and once with B on an older build that predates wider-split sync. | B shows each as one pinned split with all its panes in A's order, not as separate pins, and keeps it after restart; the unsplit reaches B. A pinned pair still syncs as a pair. The older B shows the members as separate pins, and A keeps its split. |
| SYNC-T07 | P0 / Manual | On A stack a pinned pair and a 4-pane pinned split. Confirm on B, open both splits there, restart B. Switch the pair back to side by side on A, then stack it on B. Run for Profile and Space scope. | Every member opens in the orientation set last, on both Macs, after restart too; members of one split never show different orientations. A side-by-side split syncs nothing extra. |

## URL rules and actual navigation

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-R01 | P0 / Manual | Create a rule for a QA host/path → S1 on A. On B inspect it and open a matching URL through the product's routing entry point. Change ask/automatic behavior on B, then retest on A. | Rule fields arrive and the real navigation uses the corresponding local S1/Profile. Ask behavior follows the synced value without restart; merely displaying the rule is insufficient. |
| SYNC-R02 | P0 / Manual | Retarget that rule from S1 to S2. Open matching URLs on both devices. | The same rule changes target, with no extra rule created. Navigation uses S2 and its Profile; the old route is no longer active. |
| SYNC-R03 | P1 / Manual | Reorder overlapping rules on A; inspect order and actual routing on B. Include exact-host/wildcard and shorter/longer path fixtures approved against the current router. Repeat with equal-priority rules created on different devices. | Both native and Chromium routing entry points select the same target for the same URL. Equal-priority ties resolve consistently across devices; remote landing does not cause repeated reorder publication. |
| SYNC-R04 | P0 / Manual | Create an Incognito-target rule, sync it and open a matching URL on B. Delete the rule on B and repeat navigation on A after convergence. | It targets a local Incognito Space, including creating one when needed, rather than waiting for an ordinary Space mapping. Deletion propagates and removes that routing behavior. Incognito browsing content itself is not synchronized. |
| SYNC-R05 | P0 / Manual | Delete a rule and verify its route disappears. Separately delete S2 while it owns two rules. | Rules are removed on both devices. Deleting the Space removes its rules without routing into another Space or leaving active orphan routes. The receiving device does not generate new independent deletions merely because it saw the Space tombstone first. |
| SYNC-R06 | P1 / Manual | Fresh pairing fixture: before joining, create the same two normalized host/path/target rules on A/B, targeting their initial default Spaces. Join A first, then B. Edit the adopted rules on each device. | B adopts the account identities and keeps two rules, not four. Both adopted rules remain bidirectionally editable and route correctly; adoption itself does not create extra server entities/tombstones. Engineering may confirm counts. |
| SYNC-R07 | P1 / Manual | From a synced baseline, disconnect A/B and independently create rules with the same normalized host/path/target. Reconnect and let at least three completed convergence rounds settle without further edits. | Equivalent rules collapse to one effective rule and both devices route identically. Persistent duplicates require investigation; record any documented `yield_no_partner` exception with evidence rather than accepting duplicates generically. |
| SYNC-R08 | P0 / Manual | Use a rule with no equivalent partner and a live target. Offline A changes ask behavior; B deletes and publishes. Reconnect A, then delete again after convergence. | The edit survives and the rule reappears with A's value; actual routing honors it. The later non-concurrent deletion removes it everywhere. Confirmed at `d49cf41`: a tombstoned row still undeletes, and the yield republishes at the tombstone's own version — an update, not a create — so this is not a create-path case and needs no *create-guard* image. |
| SYNC-R09 | P1 / Assisted | Delay a rule's target Space/mapping on B while delivering the rule; later release it. Separately test a concurrent edit while an equivalent-rule collapse is still pending. | Unknown ownership waits without retargeting or dropping the rule. Once resolved it lands and routes correctly. Collapse preserves an unpublished edit by transfer or documented yield; it must not silently replace it with an older copy. |
| SYNC-R10 | P1 / Manual | Reverse R08's direction: disconnect A and delete a rule with no equivalent partner there. On online B change that rule's path or ask/automatic behavior and let it publish. Reconnect A. Separately, let a duplicate-rule group collapse and then deliver an edit for the collapse loser. Repeat on an account whose logical time runs ahead of wall clock. | A's pending deletion is cancelled: the rule survives on every device with B's value and real navigation honors it, also when logical time is ahead of wall clock. An engine-authored collapse-loser deletion is **not** cancelled by an edit — the group still settles on one effective rule and no duplicate returns. |

For R03, configure each row below as an independent fixture. Exercise both
address-bar navigation and a clicked link/redirect so native and Chromium
routing are covered. Use the same URL, rules and account mappings on A/B.

| Rules | Test URL | Expected target |
| --- | --- | --- |
| `example.com`, `/` → S1; `example.com`, `/docs` → S2 | `https://example.com/docs/page` | S2: longer matching path wins |
| `*.example.com`, `/` → S1; `docs.example.com`, `/` → S2 | `https://docs.example.com/page` | S2: exact host wins when path specificity ties |
| `example.com`, `/docs` → S1; `example.com`, `/` → S2 | `https://example.com/docs-other` | S2: `/docs` does not match a different path segment |
| Any broad website-routing rule | `chrome://version` | No Space-routing match or routing prompt |

For equal path/host specificity, lower rule order wins; complete ties use the
account-level tie-break key, then rule ID. Compare final targets across devices
instead of predicting a winner from device-local Space IDs.

## Chromium data and isolation

Datatype support at the server is not proof that a particular framework exposes
or enables it. Record enabled types and the observation surface with the build
owner before C01–C04. A missing required type is a scope/blocker decision, not an
automatic pass. Use developer sync diagnostics when the app has no suitable UI.

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-C01 | P0 / Assisted | In Work on A change a confirmed syncable Chromium preference (for example the default search engine using a QA-approved engine). Inspect Work and Personal on B; reverse roles. | The supported preference converges within the matching Profile namespace. Personal remains unchanged. Phi settings tests do not substitute for this Chromium-engine check. |
| SYNC-C02 | P1 / Assisted | In Work on A visit a unique eligible HTTP(S) page, then verify history on B. Delete that history entry through supported UI and verify the remote deletion path. | Eligible history and deletion directives synchronize in the matching Profile. Personal and Incognito history do not acquire the test visit. Record framework history eligibility/retention restrictions. |
| SYNC-C03 | P1 / Assisted | Install a QA extension eligible for sync. Change a fixture value using its `storage.sync` API, then uninstall through the supported workflow. | Extension presence and sync-backed setting reach the matching Profile; uninstall propagates where supported. Extension `storage.local`, cookies and arbitrary extension files are not expected to synchronize. |
| SYNC-C04 | P1 / Assisted | Open ordinary tabs on A and inspect remote session data on B using the supported surface. Close/update tabs and reconnect after a network interruption. | Remote session data updates without being misclassified as pins. Do not require automatic restoration of live tab contents, login cookies, scroll position or unsaved form state. |
| SYNC-C05 | P0 / Assisted | Put distinct synthetic cookies, a Chromium-stored password and autofill data in A. Use the reserved PhiChat Profile. Inspect B and sync diagnostics/server datatype metadata. | This service does not transport those excluded datatypes. PhiChat is absent from pairing/key registration and its browser sync engine remains gated. A separate password manager or chat backend must not be mistaken for this sync path. |
| SYNC-C06 | P0 / Manual | U1 has distinct data on A/B; U2 has its own fixture. Switch B U1 → U2 → U1. Edit each account only while it is active, including its default-Space role. | Each account gets its own remote data/mappings. No U1 entity or default-Space UUID is uploaded under U2. Returning to U1 replays safely instead of overwriting U1 from an advanced marker without matching cursors. Each switch drops `phi.sync.hlcMax`, `phi.sync.wallClockOffsetMs` and `PhiDefaultSpaceUuid`, and the first pull of the first round re-learns them before any commit is sent, so the previous account's logical time, clock correction or default-Space identity is never published under the new one. Account-transition UI alone is not proof: verify A and U2's peer/diagnostics. |

## Offline operation, invalidation and recovery

| ID | Priority / mode | Preconditions and steps | Expected result |
| --- | --- | --- | --- |
| SYNC-F01 | P0 / Manual | Disconnect B. Make distinct edits to all five Phi kinds on A and other independent edits on B. Restart B offline, then reconnect it. | Persisted local edits survive restart. Reconnect merges both devices' non-conflicting work; no data loss, blanket deletion or upload of a stale snapshot occurs. |
| SYNC-F02 | P0 / Assisted | Keep B's SSE connection healthy. Edit a Phi setting and a Chromium preference on A; capture notification/catch-up and visible arrival on B. | Both sync paths wake and converge without manual refresh or restart. Receiving SSE `ready` alone is not accepted as evidence that data caught up. |
| SYNC-F03 | P0 / Assisted | Block only `/sync/invalidations` while key/data requests remain available. Edit A. Then restore SSE. Independently drop the stream, restart the test listener/service and repeat. | Fallback pulls still converge. Reconnect catches missed changes, does not duplicate data, and restores live notifications. No persistent request storm or frozen engine remains. |
| SYNC-F04 | P1 / Manual | Sleep B while A edits each data kind, then wake B. Repeat after B is offline for an extended period, and with a third device C joining after earlier edits/deletions. | B/C catch up to the final account state, including deletions, without manually touching a local setting to trigger sync. No unedited deleted data reappears. |
| SYNC-F05 | P0 / Assisted | Expire/invalidate B's token or withhold it during session restoration, without confirming sign-out. Restore authentication for the same account. Independently withhold/return the same Profile key. | Sync pauses without treating temporary uncertainty as logout or discarding metadata. With restored identity/token/key it resumes; no duplicate namespace or permanent startup stall. |
| SYNC-F06 | P0 / Assisted | Fail GetUpdates while B has local edits, then restore it. Separately force a multi-page replay beyond one round's page budget, and a commit conflict after a successful pull. | Failed/incomplete pulls authorize no publication in that round. Local edits survive. Publication follows a fully drained pull; a conflict retry first pulls/merges again and is bounded. Confirm through scoped request/round diagnostics, not timing alone. |
| SYNC-F07 | P0 / Assisted | Force native cursor/marker-directory writes to fail on B, then separately fail account-defaults persistence. While failing, change rules/pins/bookmarks and Space/settings on A. Restore writes. | Failed pages report `cursor_save_failed`, do not advance their marker and publish no local changes/tombstones. Recovery replays and converges without loss. Successful earlier pages may already have advanced the marker. Verify actual injected write failure; changing permissions alone is not evidence. |
| SYNC-F08 | P0 / Assisted | In an acceptance build, interrupt B once after landing but before marker persistence; repeat independently between owned-item kinds. A supplies a controlled page with changes to all five Phi kinds. Restart B. | B replays the uncommitted page safely. All changes land exactly once in the final state, with no missing or duplicate rows and no crash loop. Use the deterministic hooks below, not a manually timed force quit. |
| SYNC-F09 | P0 / Assisted | Export an A backup, make further changes on A/B and converge, then restore the older backup to A. Separately lose one owned-item cursor table while retaining local data. | Restored marker/cursor recovery replays remote changes. A does not interpret missing local history as an instruction to delete B's data or recreate account rows with new identities. B remains intact. |
| SYNC-F10 | P1 / Assisted | Inject unreadable ciphertext for one entity/settings payload or an unresolved Profile/Space key, while keeping other valid entities available. Repair the fixture/key and replay. | Unreadable data is not overwritten with local defaults or leaked as plaintext. Eligible unaffected data can progress according to its gates. Recovery is retryable; unresolvable ownership is not silently assigned elsewhere. |
| SYNC-F11 | P1 / Assisted | Run A/B/C on the current convergence build with a controlled clock-skew fixture. Bound the injected skew to **under 5 minutes** (below `PhiHybridClock.wallClockCorrectionThresholdMs`) so no source-side correction applies and the hybrid logical clock alone orders the edits; the fixture must also offset the `Date()` that `LocalStore` writes into `contentUpdatedDate`/`locationUpdatedDate`, not only `hlcNow()`, or the edit-time stamps stay honest and the case proves nothing. B first observes A's edit, then makes a causally later edit while its wall clock is slower. Separately vary reconnect order for independent offline edits. | Causally later observed edits win despite the slow clock. All devices converge. Do not require every concurrent offline edit to survive same-field LWW, or assume that last upload wins. Prefer an injected clock over changing an active Mac's system clock/authentication environment. |
| SYNC-F12 | P2 / Assisted | Upgrade a supported previous persisted-store fixture to this build. Separately run a supported mixed-client pair with one older client lacking the new convergence behavior. | Supported upgrades preserve data and complete replay. Record expected feature differences: old clients may lack default-role sync, edit-over-delete protection, `pendingProjection` edit-time Space stamping or source-side clock correction. A client without create-conflict identity adoption against a service that rejects duplicate live creates can strand an entity: it retries a create CONFLICT as another create and gives the entity up after three rounds. That combination is **unsupported**: verify the client supports identity adoption and record unsupported combinations as Blocked. Do not promise unsupported downgrade compatibility or classify documented old-client behavior as a new-build regression. |
| SYNC-F13 | P0 / Assisted | Put B's clock one hour off through the injected-clock fixture, with A correct and both converged. Let B complete one pull, then edit the same fields on A and afterwards on B, and inspect B's published stamps, the metadata log and the retention timestamps of a deletion made on B. Repeat the whole case with a 2-minute offset. | At one hour the offset exceeds the 5-minute threshold: the whole measured offset corrects the stamps B publishes, the change is logged once at metadata level (offsets and threshold only), and B's later edits win on every device. `deletedAtMs` and the 30-day retention window stay on B's uncorrected wall clock. At 2 minutes no correction is applied at all and the edits still converge. |
| SYNC-F14 | P0 / Assisted (*create-guard*) | On a service that rejects duplicate live creates, after a fresh join take A and B offline and on each first-publish the same client tag with different content — for example the same normalized host/path/target URL rule. Reconnect both and let at least three completed rounds settle without further edits. | The losing create is answered with CONFLICT carrying the live row's entity id and version; the loser harvests both and its one scoped retry is an update at that version, not a second create. One entity with one identity survives, no cursor is left with an empty entity id and a version above 0, and the item keeps synchronizing after three or more rounds instead of being given up. |
| SYNC-F15 | P0 / Manual | Populate a store with a V12 build (URL-rule sync columns present, no bookmark location edit column), then upgrade that same user data directory to this build. Inspect pre-existing bookmarks, move one locally, and inspect it again. | Migration completes, the app starts and no data is lost. `locationUpdatedDate` is nil for pre-existing rows and is set after a new local move; nothing is republished merely because the column was added. |
| SYNC-F16 | P0 / Assisted | Upgrade enrolled A/B with mapped Profile envelopes missing `default`, using a service with conditional envelope PATCH deployed. Share one identity that is Default on A and ordinary on B. Race their backfill writes in both orders. Then inject PATCH failure (or point a client at a service without the endpoint) for several mapping passes, edit data on both Macs, and restore the service. Separately sign out while the backfill's GET is pending. | Sync, Chromium key delivery and startup proceed normally throughout; the failure is logged once per Profile, never shown as a sync error, and does not pause sync. Mapped flags appear within a pass or two after the service is restored, without restarting; true wins both orders. UUID, key, name and unknown fields survive. Sign-out prevents late writes. Unmapped remote identities stay unknown. |

## Deterministic fault checks and evidence

F07–F10 require a disposable dataset and an engineer who can restore the fixture.
This document does not authorize production resets. A hook being compiled out is
a blocked test setup, not a successful crash-recovery test.

Current crash hooks are compiled only with `DEBUG` or
`PHI_SYNC_DEBUG_SWITCHES`:

```sh
# Replace the placeholder with the actual test application's bundle identifier.
# Enable one hook at a time, then let the prepared remote page reach this app.
defaults write <test-bundle-id> phi.sync.debug.abortAfterApply -bool YES
defaults write <test-bundle-id> phi.sync.debug.abortBetweenKinds -bool YES
```

Each hook clears itself before aborting. Confirm the deliberate-abort log and
which page/stage was interrupted; inspect/remove a still-armed hook before
reusing the fixture. An ordinary ad hoc signature alone does not enable them.

Capture the following for each failure, with account identifiers redacted and
recovery codes, tokens and decrypted secrets excluded:

| Evidence | What it establishes |
| --- | --- |
| Case/variant ID, native commit/build, framework version/UUID, service version, environment | Exactly which combination was tested |
| A/B/C identities, Profile/Space mapping and before/after manifest | Correct owner, tree, values and counts; not just matching labels |
| Timestamped screen recording/screenshots and operation/reconnect order | Which edits were concurrent and when the UI converged |
| `[phi-sync] round` outcome, pages, `marker_advanced`, `cursor_save_failed` | Whether the pull completed and persistence permitted publication |
| Per-kind `pulled`, `applied`, `pushed`, `tombstones`, `parked`, `refused`, `resurrected` when emitted | Loss, repeated publication, legitimate resurrection and pending ownership |
| URL-rule `adopted`, `collapsed`, `transferred`, `yield_no_partner` | Identity adoption/collapse and preservation of an unpublished edit |
| Redacted SSE/HTTP diagnostics and cursor snapshots captured by engineering | Notification delivery versus actual sync and durable progress |

Counts alone are insufficient: one missing row plus one duplicate leaves the
same total. Do not require `parked == 0` when the case intentionally leaves an
owner unresolved. A published tombstone remains in server history, so total
server rows are not equal to visible live UI rows.

## Execution order and result sheet

Before any acceptance run, engineering runs the hostless convergence gate on the
commit under test: `bash build-scripts/test-sync-convergence.sh` must exit 0.
Exit 1 is an unexpected property violation and blocks acceptance. Exit 2 means a
registered expected failure stopped reproducing and must be removed from the
harness's expected-failure list before the run counts. Record the exit status
with the build combination.

Start with A01–A04, P01/P03/P04, S01/S04, B01, T01, R01/R02,
C01/C06 and F01/F02 as the smoke sequence. Then run the remaining P0 cases;
the smoke subset does not replace release acceptance. Run P1 before signing off
the complete feature, and P2 on the supported upgrade/version matrix.

| Run | Case / variant | Build combination | A/B/C fixture | Actual result / convergence time | Status | Evidence / issue / owner |
| --- | --- | --- | --- | --- | --- | --- |
| `<run>` | `SYNC-...` | `<native / framework / service>` | `<fixture>` | `<observations>` | Not run | `<link>` |
| 2026-10-20 r1-3 | `SYNC-P21 (a/b/c)` | native `feat/phi-1716-sync-method` e9f8521f (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging; convergence gate exit 0 (265 properties, 2 registered failures still reproducing) | A = PR168 data dir (10 Spaces, 64 bookmarks, 40 pinned-tab rows, 1 rule, 12 Profiles); B fresh | a: no intermediate page, plan `method=false … auto=true`, A's Spaces and Profiles created on B. b: method step, Spaces page only, step bar "1 Sync method · 2 Spaces", arrows/Space/Return/Back as specified. c: Profiles page only. Nothing published in any of the three (0 commits). | Pass | acceptance records: artifacts/design/phi-1716-sync-overwrite/acceptance.md; logs round1-3-B.log on sansa (build 20261021, 7075c43d) |
| 2026-10-21 r10 | `SYNC-P21 (a)` status title | native `feat/phi-1716-sync-method` 3922894c (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging | A = PR168 data dir plus the 500 SYNC-r9 bookmarks of round 9; B fresh | The auto-completing join shows the status page titled “Setting up sync…”, never “Applying your choices…”, then completes. | Pass | Elmer on sansa, build 20261025; acceptance.md (large-account row) |
| 2026-10-20 r4 | `SYNC-P19` | native `feat/phi-1716-sync-method` e9f8521f (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging; convergence gate exit 0 (265 properties, 2 registered failures still reproducing) | as above; B seeded with Junk1/Junk2 Spaces, 3 bookmarks, 2 pinned tabs, 1 rule | Account line 64 / 40 / 1 matched A. After Replace: B = 10 Spaces, 64 bookmarks, 14 app-scope pins, 1 rule, Junk rows 0; A unchanged; server total 769 unchanged (B republished 3 existing pin versions, no new entities); result kept after restarting B. Retreat of the front Junk Space settled at 26.7 ms with no forced settle (S0-1). | Pass | round4-B.log (sansa); build 20261021 |
| 2026-10-20 r6 | `SYNC-P20` | native `feat/phi-1716-sync-method` e9f8521f (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging; convergence gate exit 0 (265 properties, 2 registered failures still reproducing) | as P19 plus extra local Profile "Scratch3" with an open window | Confirmation lists "1 profile: Scratch3" with the history/extensions/site-data caption. After Replace: `profiles_deleted=1`, Scratch3 row and Chromium directory gone, its only window retreated to the default Space (not closed; accepted), B = A, no `resolve source=register` line (the first run on build 20261022 registered the deleted Profile to the account: fixed by 72c7b7fa; the ghost was tombstoned from B afterwards). | Pass | round6c-B.log (sansa); build 20261024 |
| 2026-10-20 r7 | `SYNC-P22 (1)` | native `feat/phi-1716-sync-method` e9f8521f (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging; convergence gate exit 0 (265 properties, 2 registered failures still reproducing) | as P19 with J1–J5 Spaces, J3 in front | kill -9 47 ms after the front Space retreated: marker saved, 0 Profiles created, J4/J5 deleted, J1–J3 left, owned items wiped, nothing published. Continue setup landed on the locked confirmation (no Back), Replace completed, B = A (13 Profiles without duplicates, 0 parked Spaces, 0 dead-mapping repairs), A and the server unchanged. The first run on build 20261023 failed (13 Profiles created before the reset, 3 of them unflushed by Chromium at the kill; duplicates and parked Spaces after resume): fixed by e9f8521f (reset before the Profile decisions). | Pass | round7b-B-before-kill.log, round7b-B.log (sansa); build 20261024 |
| 2026-10-20 | `SYNC-P22 (2)` | native `feat/phi-1716-sync-method` e9f8521f (rebased on dev c89c05cb) / Phi Framework 154.0.8037.54 / sync-service staging; convergence gate exit 0 (265 properties, 2 registered failures still reproducing) | n/a | Not reproducible on a release build (`PHI_SYNC_DEBUG_SWITCHES` only). Covered by PairingWizardViewModelTests: testAnEnrollmentFailureAfterTheResetKeepsTheMarkerAndResumesLocked, testAFailedProfileDecisionAfterTheResetKeepsTheMarkerAndRetryResumesLocked, testAClearFailureKeepsTheGateUnpairedWithTheMarkerAndRetryConverges, testAReplaceInterruptedDuringTheProfileDecisionsResumesWithoutDuplicates (hosted run 2026-10-20). | Not applicable | unit tests; hosted run 185/185 at e9f8521f |

Allowed statuses: **Not run, Pass, Fail, Blocked, Not applicable**. Record a reason
and owner for Blocked/Not applicable. Release sign-off must list unresolved
failures and explicitly accepted known limitations; do not turn them into Pass.
In particular, rank-conflict convergence has registered expected failures in the
hostless harness, and first settings adoption is not atomic across all writes.
Their exact applicability must be reviewed against the tested build.

## Source references

- [Sync behavior and invariants](sync.md): pairing catch-up, default Space,
  hybrid logical clocks, edit/delete rules, marker persistence and known limits.
- [Key setup UI](../Sources/Sync/Keys/UI/KeyLayerView.swift),
  [pairing wizard](../Sources/Sync/Keys/UI/PairingWizardView.swift),
  [pairing page plan](../Sources/Sync/Keys/UI/PairingFlowPlan.swift),
  [sync method step](../Sources/Sync/Keys/UI/SyncMethodStepView.swift),
  [replace confirmation](../Sources/Sync/Keys/UI/ReplaceLocalConfirmView.swift),
  [local data reset](../Sources/Sync/Phi/PhiLocalDataReset.swift),
  [self-removal contract](../Sources/Sync/Keys/UI/SelfRevokeStrings.swift).
- [Start-over request pages](../Sources/Sync/Keys/UI/ResetRequestViews.swift),
  [request journal](../Sources/Sync/Keys/SyncResetRequestJournal.swift),
  [answering a request](../Sources/Sync/Keys/SyncResetApprovalCenter.swift),
  [“Was that you?” alert](../Sources/Sync/Keys/UI/SyncResetApprovalAlert.swift),
  [approval and denial rules](../Sources/Sync/Keys/DeviceApprovalService.swift).
- [Registered settings](../Sources/Sync/Phi/SyncableSettings.swift),
  [Space merge](../Sources/Sync/Phi/SyncableSpaces.swift),
  [owned items](../Sources/Sync/Phi/SyncableOwnedItems.swift),
  [URL rules](../Sources/Sync/Phi/URLRuleKind.swift).
- [Sync engine and debug hooks](../Sources/Sync/Phi/PhiSyncEngine.swift),
  [native notification scheduler](../Sources/Sync/Phi/PhiSyncInvalidation.swift),
  [convergence harness limitations](../Tests/SyncConvergence/README.md).
The service and framework must support the tested client contracts. Record their
versions in the execution report; private source paths are not prerequisites for
reading this matrix. The current native source and [sync contract](sync.md) define
the client behavior.

## Sync UX acceptance

These cases supplement the data-convergence scenarios above. The Result column
is an unexecuted template, not release evidence. Copy it into a separate run
report and record the native, framework and service versions used on two Macs.

| Case | Steps | Required result | Result |
| --- | --- | --- | --- |
| UX-01 | First device opens Sync, starts setup, saves and re-enters recovery code | No account creation before Continue; one-time warning; Back re-displays the code only in the open window; incorrect input/restart cannot bypass confirmation; one window through completion | Not run |
| UX-02 | B uses a bad recovery code, then corrects it | Editable retained input and actionable inline error; proceeds to matching | Not run |
| UX-03 | B requests approval; A approves in Sync | Matching codes/device, live expiry, recovery alternative; one continuous window | Not run |
| UX-04 | Later/close/Escape during load, choice, overwrite review, refresh and error; restart B | Local browsing works; Sync says unpaired/not started; no automatic reopening or data sync | Not run |
| UX-05 | Defer, change account Profiles/Spaces on A, enter B again; repeat offline | Fresh choices online; retry error offline without cached fallback | Not run |
| UX-06 | Delay fresh review; try Back/change mappings, then Later | Edits/navigation frozen; Later cancels; no unreviewed overwrite or late mapping writes | Not run |
| UX-07 | Interrupt/fail a confirmed partial mapping write; reopen and retry | Confirmed writes retained; unresolved choices reload; completion persists only after all mappings | Not run |
| UX-08 | Switch accounts while loading, reviewing, approving or removing | No old response changes current account UI, mappings, credentials or engine | Not run |
| UX-09 | Rejoin a revoked fingerprint that rotates during registration; restart | Enrollment persists the new device identity; no redundant pairing after restart | Not run |
| UX-10 | Observe missing/old framework, offline, pending data, rejected commit and unreadable settings | Checking/offline/attention as appropriate; no global success from partial evidence | Not run |
| UX-11 | Add local data while status counts or native debounce are pending | Prior success invalidated; returns to success only after actual work completes | Not run |
| UX-12 | Fail device list load, return empty list, use duplicate names, approve expired request | Errors differ from empty results; current Mac identified by key ID; no invented last-seen time | Not run |
| UX-13 | Remove device, cancel removal, try last-device removal; then Later | Explicit local-data preservation; rejection actionable; Later still available | Not run |
| UX-14 | Keyboard navigation, VoiceOver, narrow window, long translations | Actions discoverable; focus/order and recovery-code acknowledgement usable | Not run |
| UX-15 | Approve B, then Finish later during matching without reopening settings | B remains unpaired; the existing Sync pane shows authorized devices and removal controls | Not run |
| UX-16 | Complete Profile writes, fail the second Space write, then Retry and Finish in the same session | Completed mappings are reused; still-valid unwritten choices survive; independent server changes still require review | Not run |
| UX-17 | Complete B's login while A's confirmed cleanup is waiting for its database write; keep Sync settings closed | B initializes automatically after cleanup exits; no A state crosses accounts | Not run |
| UX-18 | Open synced bookmarks/pins or update only their favicons; then edit and revert content within debounce | Local-only changes retain success; real edits invalidate immediately and their round restores status even after a revert | Not run |
| UX-19 | On B open join-method selection, request approval, cancel and request again three times; repeat with window close and recovery entry | No Finish later before verification; A's refreshed list contains only B's current request; approving it advances B; other devices' requests survive | Not run |
| UX-20 | Match Profiles with same-name local/account Spaces, revisit Profile choices, edit or clear a Space picker and go Back; repeat with ambiguous names and stale Space identities | Unique names within the selected Profile are preselected; stored valid identities win; explicit choices survive Back; ambiguity stays undecided; no writes before Finish | Not run |
| UX-21 | With Sync settings closed, browse continuously and delay a previously requested catch-up until after another cycle completes | Ordinary pending/commit cycles and late successes cause no new helper pull/catch-up. Forced rounds are at least 60 seconds apart | Not run |
| UX-22 | Reject dispatch before pairing/key readiness; then accept but drop a request while engines still claim Up to date, and deliver success after its deadline | Rejected dispatch never enters Syncing. The missing new evidence times out after 60 seconds at the next observation, keeps the prior common time, and waits another 60 seconds before retry | Not run |
| UX-23 | Lose the first account-creation response before the recovery code is displayed; reopen setup. Separately fail local enrollment/confirmation writes | Reopen offers ordinary join/recovery, without claiming an unseen code was saved. Local save failures have a distinct error and cannot release confirmation | Not run |
| UX-24 | Keep one user Profile unloaded for the session, including past other contexts' stale interval. Then activate its Space and let sync settle | Checking and the prior common time are retained without helper catch-up traffic. Loading is never forced by status. Once all contexts settle, one fresh barrier can complete | Not run |
| UX-25 | Let Initial sync or Syncing continue beyond the helper deadline and retry interval; then finish normally | The genuine progress phase is retained, without synthetic Needs attention or extra forced rounds. Deferred coordination resumes once the engines settle | Not run |
| UX-26 | Complete a common round, then repeatedly close/reopen the Sync pane within 60 seconds | Up to date and the common time remain visible while the explicit request waits. Only actual dispatch changes the helper phase to Syncing | Not run |
| UX-27 | On the sync method step use the arrow keys, then Return, with Merge and with Use your account's data selected; repeat on a Mac whose merge has no further page; check VoiceOver | Arrows move the radio selection; Return is Continue (or Finish when merging leads to no page) and never needs the mouse; VoiceOver reads each card's title, detail and selected state, and each comparison line as one sentence | Pass 2026-10-20 (build 20261021): arrows move the selection, Space selects, Return continues; on a default-only Mac the wizard auto-completes with no page. VoiceOver not exercised. |
| UX-28 | On the replace confirmation press Return, then Escape; then reach Replace with full keyboard access | Return is Back (never Replace); Escape is Finish later and writes nothing; Replace has no shortcut and runs only when activated explicitly | Pass 2026-10-20 (builds 20261021/20261023): Return went to the method step, Escape closed the session with no marker and no commit, Tab reached Replace and Space activated it (macOS Keyboard navigation must be on); no shortcut on Replace. |

## Automated checks

Hostless scripts under `build-scripts/` exercise production native logic with
controlled storage/transport boundaries. Relevant scripts include
`test-sync-cleanup-resume.sh`, `test-sync-pairing-retry.sh`, `test-sync-join.sh`,
`test-sync-key-state.sh`, `test-sync-setup-dismissal.sh`, `test-sync-local-changes.sh`,
`test-sync-helper.sh`, `test-sync-space-replay.sh`,
`test-sync-pin-scope-follower.sh`, `test-sync-pin-scope-publication.sh` and
`test-sync-pin-scope-store.sh`.

Starting over and answering that request (SYNC-A09 to SYNC-A18) are covered by
`test-sync-join.sh` and `test-sync-invalidation.sh` and by the application-hosted
suites `SyncResetApprovalCenterTests`, `SyncResetApprovalAlertPresenterTests`,
`DeviceApprovalServiceTests`, `DevicesSettingViewModelTests`,
`SettingsStartOverStatusTests` and `KeyLayerResetRequestTests`. One rule has no
device case because its timing cannot be arranged by hand: an `account` event or
a stream `ready` that arrives while a pending-request read is in flight is
followed by one later read
(`SyncResetApprovalCenterTests.testAnEventDuringARunningReadIsFollowedByALaterRead`).
SYNC-A19, a build that hides the start-over choice, was retired as a device case
on 2026-12-16: `KeyEnvelopeAPIClient.resetRequestsAvailable` is now true for
staging and production, so no build exists to run it on; do not reuse the
number. The switched-off state (no request to `/keys/v1/reset-requests/*`, no
alert or banner, ordinary Approve and Deny unchanged) stays covered by
`SyncResetApprovalCenterTests.testABuildWithoutTheRoutesNeverAsksOrAnswers`, the
`resetRequestsAvailable: false` cases of `DeviceApprovalServiceTests` and the
`startOverOffered: false` case of `KeyLayerResetRequestTests`.

Follow each script's environment requirements. These checks do not mark the
manual UI or two-Mac cases as passed. Application-hosted tests follow the
[testing guide](testing.md); a build-for-testing result alone is compile evidence.

### Coordinated last-success acceptance

- With at least two user Profiles, close Settings and change Chromium data. Open
  Settings after catch-up: the common time advances only after native data and
  both Profiles complete a fresh round. Merely opening/reopening Settings must
  not synthesize or reset that time.
- Hold one Profile offline or with pending/error state. Let native and the other
  Profile finish: the previous common time remains. Restore the held Profile and
  verify one completed barrier advances the time without repeated refresh loops.
- Add/remove a Profile during an outstanding status callback; completion must
  wait for the current participant set. Switch accounts during the callback and
  verify neither the new account nor the retired account receives a late write.
- An unloaded Profile or framework lacking status support cannot report success;
  it remains Checking without automatic helper retries, even after another
  context's evidence becomes stale or an active round expires. Explicit reconfiguration
  or removal clears the common time. Restart preserves the last recorded time
  as history and requires fresh completion before claiming Up to date.
- The native helper exposes an upstream registration hook; this does not itself
  enable a Sentinel transport. Live two-Mac acceptance remains required before release.

`build-scripts/test-sync-helper.sh` exercises the production helper with a fake
clock and controlled engine boundaries: continuous commit/pending cycles and late
prior completions cause no new requests; explicit/membership/failure/stale demand
shares a minimum interval; rejected and expired requests preserve the prior time;
retired accounts and membership/native changes fence outstanding observations.
Lazy/missing Profiles and long-running Initial sync/Syncing defer forced work
without synthetic errors, and throttled pane reloads retain Up to date and history.
`build-scripts/test-sync-join.sh` also covers a lost bootstrap response, local save
failure before account creation, confirmation write failure/retry, and failed
cleanup of an already-initialized account. These are hostless regression scenarios; their existence does not establish a
result for the manual cases above.
