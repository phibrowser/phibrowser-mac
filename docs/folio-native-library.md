# Folio library

Mirage's `library.html` extension page is the only Folio UI. The native client
has no reader, library model, or database of its own: it opens that page and
otherwise leaves the saved Markdown/MHTML pairs to the extension, which reads
them through the file broker in `SaveForLaterService`.

File > Open Folio calls `SaveForLaterService.openLibrary()`, which opens the
page as a tab of the active browser Profile.

The Library has no Folio section. `BrowserState` still has the off-strip pane
tab one was built on (`libraryPaneTab`), which nothing requests.

The broker's listing reads only a bounded head of each Markdown file. Every
item's frontmatter block is served first, because the extension matches an item
by its `source` and an item listed without one would be saved again; whatever
budget remains extends the newest heads into the body. Basename validation and
the path jail apply to every broker file operation.

Validation lives in `SaveForLaterPathJailTests` and `SaveForLaterListingTests`.
