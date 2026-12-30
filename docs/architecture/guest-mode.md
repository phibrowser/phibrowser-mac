# Guest mode and account migration

Guest mode is persistent local browser access without a Phi account. It is not
Chromium's temporary Guest Profile and should not be described as a fresh,
isolated browsing identity. Existing local browser Profiles, cookies and site
sessions remain relevant to the entry decision.

## Ownership and credential boundary

`LoginController` coordinates entry, sign-in and migration recovery.
`ApplicationState` exposes the application access mode; browser/tab state remains
window/session-scoped. Account-dependent capabilities must use the existing
capability and authentication gates rather than manufacture a guest bearer token.

Guest entry crosses the existing credential-cleanup and user-confirmation
boundary. Authentication failures do not silently switch to Guest storage.
Open-source builds use the explicit build capability policy to remain in Guest
mode; see [open-source build](../open-source-build.md).

Local data ownership and authenticated identity are separate contracts:

| State | `localDataAccount` | Authenticated capabilities |
| --- | --- | --- |
| Login required | None | Unavailable |
| Stable Guest | Stable `defaultAccount`; the real `account` remains nil | Unavailable |
| Guest promotion after local access resumes | Target account behind the promotion fence | Unavailable until commit |
| Signed in | Real account | Available, subject to recovery gates |

`canUseBrowser` allows Guest or signed-in browsing, except while migration
recovery blocks access. `isAuthenticated` additionally excludes promotion and
recovery. Never publish `defaultAccount` as a real identity just to enable local
browsing: doing so would mix local storage with account API, telemetry and other
identity-bound side effects. Local-data callers use `localDataAccount`; remote
identity callers require authenticated capabilities.

During promotion, target ownership and the rebinding of windows to the account's rows precede
authenticated activation. Shared token publication, renewal and Sentinel startup
wait for the signed-in commit. The only staged-token exception is the onboarding
account-profile/Set Name channel, bounded by expected identity, onboarding phase
and credential expiry. It does not grant Chromium, AI or ordinary account APIs
access to an uncommitted session.

## Guest AI and Sentinel lifecycle

Guest entry disables the AI preference before Guest browsing begins. Startup
does the same when the resolved access mode is Guest or the build does not
support AI. Credential cleanup is a boundary before service launch and before
ordinary Guest entry. An explicit Guest-entry attempt fails if credential
cleanup fails; at startup, cleanup failure suppresses Sentinel launch.
Migration recovery retains only the credentials needed for its fenced
target-recovery path.

Sentinel is an authenticated capability, not a service started merely because
local Guest browsing is allowed. Its launch policy must check the signed-in
identity and AI setting, and Guest transition must not leave an authenticated
Sentinel session running under the local Guest owner. Authentication, shared
token publication and service startup resume only after promotion commits.

Choosing sign-in from Guest AI settings records a one-shot intent to enable AI
after successful login. Closing or abandoning that flow cancels the intent;
ordinary sign-in from account settings does not request it. Consume the intent
only after the signed-in transition succeeds, so an unsuccessful or unrelated
login cannot enable AI for Guest.

## Moving the guest's data

At a sign-in from Guest Mode the guest's data moves into the account. The data core moves the
rows in one transaction; the app decides when, rebinds the windows and deletes the guest's
directory. [The guest's data at a sign-in](../phi-data-core.md#the-guests-data-at-a-sign-in)
holds the order, every answer and the recovery. The contracts that the rest of the app relies on:

- The data is in the account's store before the account is published, so no window shows the
  account without it.
- A sign-in never waits for data that cannot move now, and never fails for it. What is owed moves
  when the account's store is ready, at this launch or a later one. The one exception comes before
  anything moves: when the guest's own last edits cannot be stored, the sign-in is given up and Guest
  Mode goes on, because closing the guest would lose them.
- Data is never moved into an account that the guest did not sign in to. One small record outside
  both directories, `guestTransfer/pending.json`, names the account of the sign-in.
- After a quit the account's store, not the app, says whether the data moved. Guest Mode settles
  that before it opens the guest's store again, so data that is in the account is not shown twice.
  When it cannot be settled, the guest's data is the guest's own from then on, and nothing moves or is
  deleted before a new sign-in from Guest Mode. If that sign-in is to another account, the data is in
  both; that double is accepted, because it loses nothing.
- The guest's edits are in its store before the store is closed for the move, and the account's store
  knows the device's Profiles before anything moves.
- While the move is owed, open pages keep what they were opened from without showing it, and follow
  the account's row when it arrives. Following a row never closes another window.
- Data that cannot move stays in the guest's store, is shown by Guest Mode, and the user is told.
- The guest's directory is deleted only after the core retired the guest's store and the windows
  were rebound. The page of a Pin that did not move becomes an ordinary tab.

Publishing the account includes rebinding Space presentations and remapping selection, open tabs
and their bookmarks and Pins through the transfer's mappings. Retained UI objects must not keep
rows of the closed guest store. Delayed edits retain their originating store identity; see
[store lifetime](space-store-lifetime.md).

## What moves

Chromium Profiles are shared by the guest and the account: cookies, history, sessions, extensions
and passwords stay where they are and are not copied.

| Data | Rule |
| --- | --- |
| Profile references, Spaces with their themes, bookmarks and folders, Pins and splits, URL rules | Moved by the core with mappings |
| Screenshots of the Library | Moved by the app |
| The guest's settings and Pin scope | Not moved: the account's win |
| Archived tabs, credentials, AI and connector caches, feedback drafts, window restore snapshots, shortcuts and other account defaults | Not moved; deleted with the guest's directory |

The guest's default Space goes into the account's: its bookmarks land in one **Imported from Guest**
folder, and custom Spaces are appended. Bookmarks are not deduplicated by URL or title. A pinned tab
whose content equals one of the account's becomes one with it. An account's URL rule wins over the
guest's for the same address. The core's `docs/guest-transfer.md` owns these rules.

Quiesce excluded asynchronous writers during the transition. When there is no
local-data owner, falling back to `defaultAccount` could recreate the removed
Guest directory.

## Source and checks

- [Local-data owner and identity activation](../../Sources/AccountController/Account.swift)
- [Access and promotion gates](../../Sources/States/ApplicationState.swift)
- [Staged onboarding credentials](../../Sources/UserInterface/Onboarding/AuthManager.swift)
- [Login and recovery coordination](../../Sources/UserInterface/Onboarding/LoginController.swift)
- [Launch and service boundary](../../Sources/Application/AppController.swift)
- [Sentinel launch policy](../../Sources/Application/SentinelHelper.swift)
- [Guest confirmation](../../Sources/UserInterface/Onboarding/Login/GuestPrivacyConfirmationViewController.swift)
- [The transfer's order, record and answers](../../Sources/DataCore/DataCoreGuestTransfer.swift)
- [The app's side of it](../../Sources/DataCore/DataCoreGuestSignIn.swift)
- [An unfinished import of an earlier version](../../Sources/DataCore/DataCoreLegacyGuestJournal.swift)
- [Transfer tests](../../Tests/DataCoreAdapter/Tests/DataCoreAdapterTests/GuestTransferTests.swift)

The hostless tests cover interruption, retries, another target account, answers of the core and the
removal. They do not establish the credential cleanup, the windows after the rebind, or a sign-in on
a real device.
