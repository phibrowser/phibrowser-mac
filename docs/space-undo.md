# Space Undo

Edit > Undo (⌘Z) and Redo (⇧⌘Z) reverse tab, bookmark and Space gestures.
Each browser window has one history across all the Spaces it shows. Every
entry remembers its Space: when the entry belongs to another Space, one
⌘Z switches the window there and undoes it, and the menu names that Space,
for example "Undo Close Tab (Work)".

## What is recorded

| Gesture | Undo | Redo |
| --- | --- | --- |
| Close one tab, several tabs, a tab group, or Clear All | Reopens the closed tabs in place, with their groups, fully-closed splits and back/forward history, and reselects the tab that was active | Closes the tabs the undo reopened |
| Pin / unpin a tab, including a closed pin | Unpins / pins it again; a re-pin keeps the pin's saved address and title. A closed pin comes back as the tab its unpin opened | Repeats the gesture |
| Reorder a pinned tab or pinned split | Moves it back | Moves it again |
| Reorder tabs in the tab list by drag (sidebar, tab strip, one or several tabs), including drags into, out of or within a tab group. A split moves as one unit | Puts each tab back after the tab it followed and into the group it was in; tabs closed since are skipped. A group that closed since comes back with its title and color | Moves them again |
| Tab group menus: Add to New Group, Add to Group, Move to New Group, Remove from Group, Ungroup (tab, group and multi-select menus) | Puts the tabs back in the groups they were in, recreating a group that closed | Repeats the change |
| Rename a tab group or change its color (group menu, Group Overview) | Restores the old title or color, unless it was changed again since | Applies the new value |
| Drag a whole tab group (sidebar, tab strip) | Moves the group back after the tab it followed | Moves it again |
| Add a bookmark or folder (sidebar, ⌘D, menus, split ⌘D, multi-select Add to Bookmarks as one entry) | Deletes it; a page it had open stays as an ordinary tab. Naming a folder right after creating it is part of the same entry | Creates it again with a new guid and its latest name |
| Delete bookmarks or folders (sidebar, multi-select, Bookmark Manager) | Recreates them in place with their subtrees, custom icons, folder colors and favicons | Deletes them again |
| Rename a bookmark or folder, change the icon of a folder, bookmark, split bookmark or one of its pages, change a folder color, edit a bookmark's title, address or folder in the Edit Bookmark dialog (one save is one entry) | Restores the old values | Applies the new values |
| Replace the saved URL of a sidebar bookmark or pin, optionally including the page title | Restores the saved URL and any title changed by the gesture in one step | Reapplies the same saved values in one step |
| Reorder bookmarks or move them to another folder (sidebar, bookmark bar, Bookmark Manager, Add to Folder) | Moves them back to their old places | Moves them again |
| Move between sections: tabs (one, several, or a tab group) into pins or bookmarks, a pin into bookmarks, a bookmark into pins, an open bookmark into the tab list | Puts the records and the live tabs back where they were; one gesture is one entry | Moves them again |
| Pin or unpin a live split (drag, menu); drag a split into bookmarks, or its open split bookmark back into the tab list | Puts the split back as one unit, with the bookmark it was bound to | Moves it again |
| Move tabs, a split or a tab group to another Space (tab menu, split menu, multi-select menu, group menu) | Moves them back to their Space; the window follows. Across profiles the pages reopen by URL each way | Moves them again |
| Move bookmarks to another Space (sidebar, multi-select, Bookmark Manager) | Puts each one back in its folder and place; the window follows when the move switched it | Moves them again |
| Delete a Space | Recreates the Space and switches the window to it. Restores its name, icon, color, place, theme, URL rules, pinned tabs (Space pinned-tab scope) and bookmarks. Open tabs stay closed | Asks for confirmation before deleting the recreated Space. Cancel keeps the current Space and the Redo entry. After deletion commits, the next Undo belongs to the Space the window now shows |

Not recorded:

- Closes of pinned tabs and bookmark tabs, because their entry stays in place.
- Split moves that reopen closed panes (a closed pinned split or split
  bookmark moved into the tab list), moves of a pinned split straight into
  bookmarks or back, and a closed bookmark moved into the tab list.
- Group menu changes that carry a split, and a whole tab group dragged to
  another window.
- Collapsing or expanding a tab group.
- Bookmark moves to a Space of another profile, and tabs opened in another
  Space by URL rules.
- Standalone Incognito and Kiosk windows, and agent Spaces. In an Incognito
  Space only tab closes are recorded.
- Library edits. Library is not a browser window.

Clear All keeps its own rule on redo: the page on screen (and its Peek and
split) stays open. A plain close redo closes exactly what the undo reopened.

## Architecture

Each browser window (`SpaceWindowSlot`) keeps one `WindowUndoHistory`, with
linear undo and redo stacks of at most 50 entries. A new gesture in any of
the window's Spaces clears its redo stack. Closing the window drops its
history; deleting a Space drops that Space's entries from every window.
`SpaceUndoCenter` (`Sources/States/SpaceUndo`) records into the window of
the `BrowserState` that made the gesture and runs Undo and Redo.

An entry is a `SpaceUndoCommand` plus the id of its Space. Before running it,
the center shows that Space in the window (`SpaceUndoWindow.show`). A
command that ends in another Space, such as moving tabs back, names it with
`landingSpaceId`, and the entry belongs to that Space from then on. A
command returns one of three outcomes:

- `applied`: the entry moves to the opposite stack.
- `invalid`: the target changed since then (deleted, renamed elsewhere, a
  folder gained bookmarks). The entry is dropped and a toast explains why.
- `failed`: a transient failure. The entry stays for another try.

A gesture that changes several things wraps them in `undoGesture`. Every
step recorded inside becomes one `CompositeUndoCommand`: undo runs the steps
last to first, redo first to last. Moves between sections are built from
steps that each take back one part: a bookmark or pinned record appearing or
going away (`BookmarkPresenceUndoCommand`, `PinnedPresenceUndoCommand`), and
a live tab changing what it is bound to (`TabBindingUndoCommand`). A gesture
inside another joins the outer one, and a gesture with one step records that
step alone. `BrowserState.recordsSpaceUndo` decides which windows record.

Undo and redo recreate tabs and bookmarks under new ids. `SpaceUndoCenter.ids`
maps old ids to new ones (`alias` / `resolve`), so older entries still find
their targets. Every new entry drops the mappings that are older than the
oldest entry left in any window: no entry can name those ids any more.

### Windows

One Space can be open in several windows. Each window undoes only what was
done in it, bookmark edits included, even when another window shows the same
Space.

### Recording tab closes

A user close entry point calls `expectUndoableClose(of:)` before asking
Chromium to close. The entry is recorded when Chromium confirms the first
removal (`applyTabsRemoved` → `recordClosedTabs`), so a page that refuses to
close (beforeunload) is never restored as a duplicate. Internal closes pass
`recordingUndo: false`.

A tab with an empty URL cannot be restored. It closes normally but contributes
no page to the undo entry. A real `about:blank` page remains undoable.

Chromium reports each removal's recently-closed entry (`restoreEntryId`).
Undo passes it back to `restoreTabs` as `entryId`. Chromium then restores that
entry's navigation history and removes it from Recently Closed. When the entry
is gone, the page reopens from its URL.

### Pages reopened outside Undo

Reopen Closed Tab (⇧⌘T) and History bring a closed page back under a new tab
id. Chromium keeps the ids the page had before on the reopened tab, for the
current run only, and `reopenedTabs(closedTabIds:)` reads them across the
profile's windows. A tab still counts after it navigates or moves to another
window or Space of the profile.

- Closes at the top of the stack whose pages are all open again are dropped, and
  Undo runs the entry before them. They do not go to the redo stack, and the
  window does not switch to their Space. Older entries follow `ids` to the
  reopened tabs.
- When no other entry is left, the Edit menu shows its plain Undo, as with an
  empty history. The focused view decides whether it is enabled and gets the
  click or the key; on a web page it stays enabled. The closes stay in the
  stack: if a reopened tab later closes without being recorded, its close can be
  undone again.
- When only some pages are open again, Undo restores the others, next to them
  and in their tab group. The entry counts as undone even if none of the others
  can be restored. Redo then has nothing to close: it reports that and drops the
  entry, and the reopened pages stay open.
- The Edit menu's title looks past the same entries, without dropping them.
- Before a recorded close, one query ties the pages of earlier closes, in every
  window, to the tabs about to close. A split or group closed whole reopens
  from its URLs, and Chromium cannot tell whose pages those are.

A framework without the query restores every page, as before.

### Key routing

⌘Z and ⇧⌘Z reach the page first, so a web app that handles them keeps them.
A key the page leaves alone comes back to the Edit menu items, which route it
to `SpaceUndoCenter.performInKeyWindow`. A focused text editor keeps its own
undo, even when it has nothing to undo. The omnibox, also used by the native
new tab page, is the exception: once its typing is undone, the key goes to the
window's history. When the Space has nothing to undo, the key falls through to the
responder chain's `undo:` / `redo:`. Library edits run inside
`SpaceUndoCenter.withoutRecording`.

The new tab page's search box is an editor that consumes ⌘Z even with nothing
to undo, so the key never comes back. Sidecar then sends `sidecar.performUndo`
with `{ "redo": Bool }`, and Phi runs the window's history if the new tab page
still has the keyboard. Other inputs on that page keep their own undo.

## With the data core

The commands write bookmarks and Pins through the
bookmark and Pin facades and Spaces and their themes through the core
([Phi data core integration](phi-data-core.md), "The merge of the Mac dev line at
`d19373f7`"). A recreated bookmark, folder or Pin gets its ID from the core; the
history maps the old ID to it. Undo of a deleted Space waits until the core holds
the new Space before it restores the theme, the Pins and the bookmarks. A palette of
three analogous colours comes back as a palette of two, as the core has no such
palette. The undo of a custom icon or a folder color goes through the same facades; the core
keeps both on this device only (`docs/phi-data-core.md`, "Icons and folder colors").

## Known gaps

- ⌘Z in any other web text input does nothing when the input has nothing to
  undo: Phi cannot tell whether the page has text to undo. This includes
  Chromium's own new tab page, shown while Phi AI is off.
- Clicking Edit > Undo while the new tab page's search box has the keyboard only
  undoes its text; only the shortcut reaches the window's history.
- A Peek is not reopened with its opener.
- ⌘Z after ⇧⌘T still brings a page back twice when the page moved to another
  profile, or when its tab group was reopened with other pages or another order.
- Undoing the close of a whole split or tab group leaves it in Recently Closed,
  so ⇧⌘T can open it a second time.
- When one page of a closed split was reopened, Undo restores the others as
  separate tabs.
- Closing only tabs Chromium can't open again, such as a popup whose page never
  loaded and whose opener touched it, leaves an entry ⌘Z tries every time
  without effect. Older entries can't be reached past it.
- When a closed page is open again and the rest can't be restored because the
  window is gone or its tab strip is changing, the entry still counts as undone
  and Undo gives up on the rest. ⇧⌘T can bring back only those that still have
  a Recently Closed entry.
- A gesture that closes tabs in two steps can take one ⌘Z that changes nothing:
  reopen the pages of one step, undo, redo, then reopen the pages of the other.
  No page opens twice, and the next ⌘Z runs the entry before it. No gesture in
  the app closes tabs this way today.
- Undo removes the Recently Closed entry from memory only. If Chromium already
  saved it to disk, it can show up in Recently Closed again after a relaunch.
- A tab moved back into the tab list does not rejoin the tab group it left.
- ⌘Z in a web password field runs the window's Undo: Chromium reports no
  text input there.
- Editing a split bookmark's second address or extra panes is not undone.
- A tab moved back from another Space lands at the end of the tab list, not
  in its old place.
- Dropping tabs together with bookmarks into one bookmark folder: redo can
  put the moved bookmarks one slot off, because steps keep plain indexes.
- Moving a folder together with some of its own children: undo does not put
  back the unselected children the move lifted out.
- A restored Space is a new Space for sync: other devices delete the old one
  and receive the new one. It does not take back the default Space role, and
  a pinned split comes back as separate pins.
- Saving selected tabs into a new bookmark folder, and creating a folder from
  the bookmark editor, are not recorded.
- A tab restored into a group that was closed with it rejoins a new group with the same title and color.
