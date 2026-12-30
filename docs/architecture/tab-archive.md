# Tab archive

## Ownership and scope

Archived Tabs is the second tab of the native History page (`chrome://history`).
It lists the archives of the window's Profile only. Archiving is separate from
browsing history: history describes visits; an archive entry describes one idle
tab or split that Auto Archive closed. Deleting an archive does not delete
history, and restoring creates fresh URL tabs without navigation history.

Only automatic archiving produces entries. User-initiated closes (⌘W, the close
button, closing a split pane or a tab group) keep their normal behavior and are
recovered through Chromium's Recently Closed, not through the archive.

Phi owns the policy, scheduling, persistence and restore routing. AppController
owns one TabArchiveCoordinator for application-lifetime scheduling; BrowserState
continues to own each window's live tabs. LocalStore owns the three local V15
models (archive entries, Profile preferences, and activity timestamps). None of
these models is included in sync. Archive payloads contain the time,
source Profile and Space, source Space name, fromKiosk, ordered page URLs/titles,
and optional split layout/ratio. History reads them through `LocalArchiveProvider`
as value snapshots. The archive table stores the reason in its own string column
(`ZTABARCHIVEMODEL.ZREASON` in SQLite). Automatic archives use the default
`autoArchived`; explicit archive requests can record `manuallyArchived`.

On `integration/phi-data-core` the Spaces come from the core's read model, and the
three models live in the account's legacy-format shell, the host's device-local store
for them. The shell refuses every other write once the core holds the account but
keeps these rows' writes, and after an import of a legacy store the host carries that
store's archives, settings and last-use times into it, once, without overwriting what
the user did since ([Phi data core integration](../phi-data-core.md), "The tab archives
after an import").

Automatic archiving defaults to Off for each Profile. Supported production idle
thresholds are 12 hours, 1 day, 3 days, 7 days and 30 days. Debug and Nightly builds
also expose a developer-only 1-minute option in the same Profile setting.
An unsupported development setting is treated as disabled by production builds.

## Scheduling and exclusions

A main-run-loop timer checks every 5 minutes in production and every 60 seconds
in Debug/Nightly. Startup, wake and preference changes schedule a check after a
30-second debounce. Checks only inspect live windows, never wake dormant Spaces.
Quitting suspends checks; cancelling quit resumes them.

An entry is due only when its latest activity and the Profile's enable time are
both older than the selected threshold. The first observation of a tab without
saved activity starts a grace period. Native last-active timing and Phi focus
changes update activity. Unknown native timing postpones archiving. Activity is
stored by Profile, Space and URL, so reopening or actively using a duplicate URL
conservatively protects other tabs in that bucket. Collection completes before
candidate selection, regardless of tab order. Only changed activity is written,
and rows older than the longest threshold plus a day are pruned.

Only ordinary, unsaved tabs participate. Most URLs are archived, including local
`chrome://`/`phi://` pages, extension pages and files. A denylist closes idle tabs
without an entry: pages with nothing to restore (New Tab, AI conversations,
`about:`, `blob:`, `data:`, `javascript:`) and pages that act on reopen (Chromium
debug URLs, quit/restart, and Settings' clear-data and reset dialogs). These closes
are not counted in the confirmation. In a split, the denylisted panes close first,
and the remaining panes are archived on the next scan. AI Chat panels, pinned
and bookmark tabs, Incognito and agent Spaces are excluded. Kiosk windows follow
their own setting (see Kiosk windows). Automatic archiving also skips
active, audible, capturing, sharing, mirrored, fullscreen, agent-controlled and
AI-generating tabs. Either pane protects the entire split; splits wider than two
panes are never archived. The policy, current account, URLs, live membership and
split identity are rechecked after the pending record is saved and before any
close is dispatched.

After a scan, each Profile with completed archives gets one confirmation in a
browser window for that Profile. The count includes each closed split pane.
View Archive opens `chrome://history/archived` in that window.

## Kiosk windows

Kiosk auto archive is one app-wide setting in Navigations › Kiosk: Off (default),
1 hour, 6 hours or 12 hours, plus 15-second and 1-minute options in
Debug/Nightly. Turning it on starts every Kiosk's idle time at that moment. A
Kiosk holds one page, so the window is the archive unit. A non-Incognito Kiosk
with one archivable page is due when it has not been the key window of the
active app for the selected time. Its activity is kept in memory per window,
starting at the first scan that sees it; resigning key and Chromium's native
timing move it forward. The other tab protections still apply. Kiosks in a
Profile switch and Kiosks on denylisted URLs stay open.

The entry is stored with fromKiosk and the Kiosk's Profile, and lists under the
Space that the Kiosk's Open in Space would use: the URL Rule's preferred Space, or
the Kiosk's Space, or the Profile's first ordinary Space. Restoring opens the page
in that Space, not in a Kiosk. The close is silent: it does not return focus to the
app that opened the Kiosk. A page with a leave-page prompt still makes Chromium
bring the Kiosk forward (TODO).

## Closing and recovery

A split is one archive unit: its ordered members are saved, then both panes
close. A pending record is durably saved before the first native close. Chromium
still owns beforeunload confirmation, so a page with a leave-page handler can
show its prompt when archived; a refused close keeps the original tab and drops
the draft. If only one split pane closes, Phi recreates the missing URL and
re-forms the split. Close timeout accounting pauses while a native sheet is open.
A failed write never authorizes a close. The record is committed after both
members disappear. A crash or failed final commit leaves a pending record, which
History lists once no close is in flight; its original tabs may still be open.

Restoring adds the pages to the source Space through Chromium's batch tab
restore, which re-forms the split, including orientation and ratio, in the same
batch. If that Space was deleted or changed Profile, the user
chooses another Space within the source Profile. A successful restore removes the
entry. A failed restore keeps it and closes only the newly created tabs, so there
is no partially restored state. Entries restored together go to one Space in one
batch, and each entry succeeds or fails on its own. Restore requests validate account ownership and
persisted entry existence, and serialize concurrent requests for the same entry.

Entries have no automatic retention deadline in this version. They leave the
archive after successful restore, explicit deletion, or source Profile deletion.
History deletion and archive deletion are independent.

## Archived Tabs in History

`LocalArchiveProvider` reads the current account's LocalStore, newest first, in
pages of up to 150; entries whose close is in flight are hidden. The filters are
keyword (title and URL), archive date (the same day ranges as History), exact
website host and source Space. An entry matches when any of its pages matches and
is always shown whole. A deleted source Space is listed by its archived name with
"(Deleted)". Selection, deletion and restore act on whole entries by archive ID,
at most 500 at a time.

Debug builds launched with `--native-history-mock` use in-memory fixtures
(`MockArchiveProvider`) instead. `build-scripts/test-native-history.sh` runs the
hostless History tests against them; `TabArchiveTests` covers the store.
