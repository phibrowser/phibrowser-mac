# Site Preview

Hovering a pinned tab or bookmark for Gmail, Notion, Linear or Google
Calendar shows the site's latest items in the hover card: unread mail of the
Google account in the URL (`/mail/u/{n}`), recently visited Notion pages per
workspace, open Linear issues assigned to or created by the user, and
today's events around the current time of the Calendar account in the URL
(`/calendar/u/{n}`). Rows are clickable
and open in the hovered pinned tab or bookmark.

Each list shows up to 10 items, the limit the store asks Mirage for. The
card grows with its content up to the height of five Gmail messages, then
scrolls. There is no account header: Gmail and Calendar only cover the URL's
account, and Notion and Linear name each workspace only when there are
several.

The data comes from Mirage, which fetches it with the profile's own web
session — no connectors or OAuth. The message protocol is documented in
phi-ai `ai-extension/mirage/docs/site-preview.md`.

## Pieces

| File | Role |
|---|---|
| `SitePreviewModels.swift` | Wire types; mirror of Mirage `src/site-preview/protocol.ts` |
| `SitePreviewStore.swift` | Sends `describe`/`query`, keeps capabilities and cached results |
| `SitePreviewView.swift` | The card's service section (SwiftUI) |
| `SitePreviewCalendarView.swift` | Google Calendar's day timeline |
| `SitePreviewUnreadDot.swift` | Red unread dot on Gmail pinned tab favicons |
| `TabPreviewController.swift` | Decides when a hover shows a site preview instead of a snapshot |
| `CustomTooltipController.swift` | `isInteractive` tooltips that take clicks |
| `ExtensionMessageRouter.swift` | Routes `sitePreview.describeResult` / `queryResult` to the store |

All but the last two live in `Sources/UserInterface/Common/TabPreview/`.

## Flow

1. On the first hover of a pinned tab or bookmark, the store broadcasts
   `sitePreview.describe` and caches Mirage's capabilities (services, URL
   rules, sections). When they arrive while the pointer is still on the
   item, the hover is re-evaluated, so even that first hover gets the site
   preview.
2. A hovered pinned tab or bookmark whose saved URL matches a service gets
   a site preview, even when the tab is not open. Other tabs keep the
   snapshot card.
3. When the pointer enters, the store queries Mirage unless it has a
   result younger than 30 s for the same profile and saved URL. Results
   are keyed by profile and the item's saved URL, not the page its tab is
   on, so copies of a pinned tab in several Spaces or windows share one
   result. The query goes
   to the hovered window's profile (`windowId`), so its cookies are used.
4. The card shows the cached result at once and re-lays out when the new
   one lands. Replies time out after 8 s.
5. A `queryResult` whose `capabilitiesVersion` differs from the cached one
   drops the capabilities, so the next hover describes again. This picks
   up Mirage updates (new URL rules) without an app release.

Mirage never sends anything unasked; every request starts in Phi.

## Interactive card

Tooltip panels normally ignore the mouse. A site preview card is
configured with `isInteractive`, which:

- lets the panel take clicks (the hosting view accepts the first mouse,
  since the panel never becomes key);
- keeps the card up while the pointer is over it, so the pointer can
  travel from the sidebar item onto the card within the hand-off delay.

Clicking a row opens its URL in the hovered pinned tab or bookmark and
dismisses the card: an open tab navigates in place, otherwise the pinned tab
or bookmark opens at that URL (`openOrFocusPinnedTab(_:url:)`,
`openBookmark(_:pageURL:)`).

Gmail, Notion and Calendar cards have a + button floating in the
bottom-right corner that opens `composeUrl` / `newPageUrl` / `newEventUrl`
the same way. Notion uses the hovered workspace's URL, but `/new` creates
the page in the user's last active workspace anyway.

## Google Calendar timeline

The Calendar card shows six hours of today from the current hour (the last
six hours of the day late in the evening), with a current-time line. Only
today's events are shown; those in the window are drawn as blocks,
overlapping ones side by side, and open the event when clicked.

## Polling

Every pinned tab and bookmark in the sidebar registers its saved URL with
`SitePreviewStore.watch` (through `SitePreviewSidebarWatch`). A watched URL is
queried at once (after describing if needed), then again once its service's
interval has passed since the last query, hover or poll:

| Service | Interval | Why |
|---|---|---|
| Gmail | 3 min | Drives the pinned tab unread dot |
| Google Calendar, Linear | 10 min | Bookmark subtitles may lag by up to one interval |
| Notion | 15 min | Recent pages change mostly by the user's own visits |

To keep the cost low:

- One 60 s timer (20 s tolerance, so the system can coalesce it) serves every
  watched URL; due queries go out together and wake Mirage's service worker
  once.
- Identical URLs in the same profile are one entry and one query, however
  many Spaces or windows show the item.
- Nothing is polled while every Phi window is hidden or covered. The first
  window back on screen polls whatever is overdue.
- Intervals triple in Low Power Mode.
- URLs that match no service are watched but never queried, and the timer
  stops while no watched URL has a service.

## Sidebar indicators

A Gmail pinned tab shows a small red dot in its bottom-trailing corner, clear
of the favicon and its own badges, while unread inbox mail has arrived in the
last hour (Gmail's inbox feed, so spam is not counted).

A bookmark that is not selected shows its site's recent activity under the
title instead: unread mail received in the last hour ("Unread Emails" when
all of it is older), Linear issues updated in the last hour, or Calendar
events starting in the next hour. Nothing shows
when the count is zero, for Notion, or while the favicon's "Back to Saved URL"
hint takes that line.

Both read the watched entry above, so they update with every poll or hover.

## Adding a service

Add the case to `SitePreviewService` and its preview types, then a section
in `SitePreviewView`. Mirage may describe services this build does not
know; they are ignored.
