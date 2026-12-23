# App updates

Phi updates itself with [Sparkle](https://sparkle-project.org). This page records
the one behavior the client adds on top of Sparkle and why. It applies to the
official builds only; the open-source configuration compiles updates out
([open-source build](open-source-build.md)).

## Ownership

| Concern | Owner |
| --- | --- |
| Updater setup, delegate, menu state | [`AppController+Sparkle.swift`](../Sources/Application/AppController+Sparkle.swift) |
| Whether a held update is still the one to offer | [`StagedUpdateRefresh.swift`](../Sources/Application/StagedUpdateRefresh.swift) |
| Reading the newest build from the feed | [`UpdateFeedProbe.swift`](../Sources/Networking/UpdateFeedProbe.swift) |
| Update window and its presentation | [`Sources/UserInterface/Update/`](../Sources/UserInterface/Update/) |

The feed (`SUFeedURL`) and its items are published by the release builder, not by
this repository.

## A held update is replaced when the feed has moved on

Sparkle downloads an update in the background and holds it until the user installs
it or quits; the sidebar and tab strip then show the update button. While Sparkle
holds an update, every check resumes that update and never reads the feed again.
A browser left running for days therefore offered the build it downloaded days
ago, and the user needed a second update right after the first.

Before a held update is offered (the user's click on the update button or menu
item, or Sparkle's own reminder), the client reads the feed itself:

1. `UpdateFeedProbe` fetches the feed and returns its newest build number.
2. If that build is not newer than the held one, or the feed cannot be read within
   four seconds, the held update is offered exactly as before.
3. If it is newer, the client answers Sparkle with "skip", which is Sparkle's
   documented way to cancel an update it has already fetched.
4. The cancelled installer removes its copy of the app before it exits, and until
   then Sparkle keeps resuming it. The client asks Sparkle once a second, through
   `checkForUpdateInformation()` (no UI), what it would offer, until the answer is
   no longer the cancelled build.
5. The client then starts an ordinary check, and Sparkle finds, downloads and
   validates the newest build itself. After the user's click that check is
   user-initiated and shows the update window for the newest build; after
   Sparkle's reminder it is a background check, so the newest build is fetched
   silently and the update button reappears for it.

Nothing is on screen while steps 1 to 4 run, so the sidebar and tab strip update
buttons show a spinner and ignore clicks from the click until the update window
appears. They follow `AppController.updateState`: the state is `.checking` for
that span and `.sparkleUpdateCheckingDidChange` carries each change. When the
user's click leads to a replacement, the button stays, spinning, until step 5
starts and Sparkle's own progress window takes over.

The probe only decides whether to cancel. It never chooses what is installed and
it validates nothing: Sparkle's feed handling and signature checks are unchanged.

### Limits

- If the cancelled installer is still resumed after `StagedUpdateRefresh.maximumProbes`
  probes, the replacement is abandoned and that build is offered as it is for
  the rest of the run, so it stays installable: at once after the user's click,
  on the next reminder otherwise.
- Between the cancel and the new download the client holds no update. If the
  network fails in that window, the user sees Sparkle's usual error and the next
  scheduled check fetches the newest build.
- An update installed on quit is not refreshed. Quitting installs the build that
  is held at that moment.
- The probe counts a feed item as newer only if it is a downloadable update whose
  one gate is the system version range. An item behind a channel, a phased rollout,
  a minimum update version, hardware requirements or marked information-only is
  ignored, so the held update is kept. If the builder starts using one of these,
  extend `UpdateFeedProbe.newestVersion(inAppcast:systemVersion:)` to judge it;
  counting a build Sparkle would refuse as newer would cancel a good update for
  nothing.
- Cancelling records the held build as skipped in Sparkle's defaults. Sparkle
  ignores that record for any newer build and clears it on a user-initiated check.

## Verification

Focused tests: [`StagedUpdateRefreshTests.swift`](../Tests/PhiBrowserTests/StagedUpdateRefreshTests.swift)
covers the feed reader and the decision. The exchange with Sparkle's installer is
not covered by a unit test; verify it on a packaged build with a test feed: let
build A download build B, publish build C to the feed, click the update button and
confirm that C is offered and installed, and that with no C published B installs
as before.
