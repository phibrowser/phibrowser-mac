# Page screenshots

File > Capture Full Page captures the current webpage through
`PageScreenshotService`, copies a binary PNG to the macOS clipboard, and opens
the screenshot editor. The
service opens `AppDevToolsPageSession` on the selected tab's `devToolsTargetId`,
queries `Page.getFrameTree`, `Page.getLayoutMetrics`, and the page's
`window.devicePixelRatio`, then sends `Page.captureScreenshot` with
`format: "png"`, `fromSurface: true`, `captureBeyondViewport: true`, and an
explicit clip from `cssContentSize`. Width and height are rounded up. The clip
scale first fits the physical dimensions within 16,384 pixels per axis. If the
rounded output would still exceed 64 million pixels, it is reduced further in
both axes, with a one-pixel rounding margin. Pages already within both limits
keep scale 1. The pixel budget is checked after scaling, so wide or long pages
are not rejected merely because their unscaled dimensions exceed the budget.
Chromium encodes lossless PNG; Swift copies and saves those bytes without
re-encoding. The returned PNG still passes the validation limits below.
A final frame-tree query rejects a changed top-level
frame, loader, or URL. The session closes with `defer` on success and failure.

The page target, tab title, and originating `BrowserState.windowId` are snapped before the
first suspension. Switching tabs or windows while waiting does not change the
requested target or completion-toast destination. A missing target or native
new-tab page disables the menu action.

This is an app-owned socket-pair connection to Chromium, independent of Mirage
and external-agent consent. It neither enables Developer mode nor changes the
Allow agents to control Phi setting. No screenshot extension messages or chunk
reassembly are used. Switching agent access off closes all injected DevTools
connections, including an in-flight app screenshot; that capture reports failure.

One native operation may run at a time. Its monotonic deadline is 60 seconds,
including opening the session. The handshake is limited to 10 seconds and each command to 15 seconds,
both bounded by the remaining operation budget; late responses are rejected before committing to the clipboard. Only
screenshot sessions raise the CDP message limit from 8 MiB to 30 MiB plus 4 KiB
of JSON overhead. Other callers retain their existing 8 MiB limit. Fragmented
messages are subject to the same aggregate limit. The 30 MiB base64 limit is
retained to bound memory: poorly compressible PNG captures can exceed it even
within the pixel budget and fail without a lossy fallback.

Before committing a copy, native code verifies PNG type, signature and IEND trailer, readable
image data, a maximum of 30 MiB of base64, at most 32,768 pixels per dimension,
and at most 64 million pixels in total. Dimension limits are checked before
allocating a decoded bitmap. A changed pasteboard count preserves the user's
newer copy. Validation and capture failures leave clipboard contents intact;
AppKit's clear/write sequence is not transactional, so a write failure after
clearing can leave an empty clipboard and must report failure.

The success toast offers Save for six seconds. `PageScreenshotPresenter` retains
that operation's PNG in the toast action, opens an asynchronous PNG save panel,
and writes to the user-selected destination. Later clipboard changes and later
captures cannot change the image or title being saved. The default file name is
the captured tab title followed by `.png`, using the existing export filename
sanitizer for invalid characters and length limits. Empty or unusable titles
fall back to `Screenshot.png`; the system save panel confirms any overwrite.

Native tests cover target snapshots, single-flight capture, success and failure,
timeout, CDP ordering and parameters, dimensions and scale limits, document
identity changes, PNG validation, clipboard preservation, menu placement and
the save action. Build and unit tests do not establish real page capture in the packaged
browser; that requires manual full-page PNG inspection.

Sources: [native service](../Sources/States/PageScreenshotService.swift),
[CDP session](../Sources/ChromiumBridge/AgentCDP/AppDevToolsPageSession.swift),
[menu](../Sources/Application/AppController+Menu.swift).

## Area capture

File > Capture Area lets the user drag over the focused page. While dragging,
wheel or trackpad scrolling moves the main document; holding the pointer within
32 view points of an edge continuously scrolls in that direction. The initial
anchor stays in document coordinates, so the selection can extend beyond the
visible viewport in either direction. Moving away from the edge stops automatic
scrolling; wheel input temporarily takes precedence over edge scrolling.
Release waits for any in-flight scroll and queued wheel movement, then finishes
a selection of at least two view points on each axis. The page stays at its final
scroll position. This captures main-document rectangles, not independently
scrolling containers or a history of virtualized content.

Escape, a secondary click, loss of window focus, a changed focused tab,
navigation/loading, a closed or hidden origin, or a changed page-view frame
cancels selection. The common-mode timer, pending scrolling and local event
monitor are removed on completion and cancellation. A canceled operation leaves
the clipboard untouched and releases the single-flight capture gate.

`PageScreenshotRegionSelector` owns the AppKit overlay and returns a rectangle
in document CSS coordinates. `PageScreenshotViewport` maps native view points
through `cssVisualViewport.pageX/pageY/clientWidth/clientHeight`, including
classic scrollbar thickness divided by visual-viewport pinch scale. Pointer
positions clamp to visible page pixels; the final clip intersects document
content, not the viewport. Retina backing pixels never enter the native
selection rectangle. `window.devicePixelRatio` controls the physical image
budget and includes browser page zoom.

The service owns a serialized scroll callback using an isolated execution
context pinned to the original document. It rejects unsolicited viewport moves
before scrolling and reads the actual viewport afterwards rather than accumulating
requested offsets. Navigation, page zoom,
pinch scale, scrollbar changes and viewport resize invalidate selection.
After release, further viewport changes also invalidate the result. The final
document-identity query is the last suspension before returning image bytes, so
navigation during viewport validation cannot commit an old result. The native
origin is checked again before copying. The 60-second operation budget includes
selection. Full-page command ordering, PNG settings, 16K-axis/64-million-pixel
scaling and clipboard guards remain in use.

Area capture sends one CSS clip directly to `Page.captureScreenshot`; it does
not stitch frames or first capture the full page and crop it. Phi does not send
viewport-emulation commands or request system screen-capture access. Chromium
internally adjusts capture parameters and restores them as part of screenshot
handling. The native overlay is outside Chromium's captured surface.

## Library Media sources

The Media Sources menu controls visibility across Library windows. Only Phi
Captures is enabled by default. Hiding that source preserves existing documents
and does not change how page captures are saved.

Until sources have been chosen once, Media shows checkboxes for Downloads,
Desktop and Documents below the search field, all off. Done closes them for
good; a choice made without Done also keeps them away after a relaunch.

Downloads, Desktop and Documents each include images and videos directly in
that folder. System Screenshots includes images marked by macOS with
`com.apple.metadata:kMDItemIsScreenCapture` in all three folders, even when
the individual folders are unchecked. Sources form a union. A screenshot in
an enabled folder remains visible when System Screenshots is unchecked.
External files stay in place and have no Phi editing or deletion actions.

All Media panes in the process share one directory listener per required root
and a single subscription to app activation and wake events. Changing a root's
filter reuses its listener and preserves the identities of matching files.
Closing the last pane or disabling all folder-backed sources releases the
listeners and subscription. Directory changes trigger a coalesced
background scan of that root only. Newly arriving files receive bounded retries
for late metadata. In-place edits may only become visible on activation, wake
or reopening Media because the parent directory may receive no event.

## Screenshot editor

The editor opens after a successful clipboard copy as a child panel covering the
originating browser's content area, using the Library overlay's window pattern.
It follows browser moves, resizing and fullscreen transitions; minimizing the
browser preserves the attached editor. The scrim, Escape (after
canceling active editing) and Command-W use the existing unsaved-edits review.
Dismissal restores browser focus. If the browser closes directly, a clean editor
closes with it; unsaved edits, open sheets and confirmed exports remain available
in a standalone window. Asynchronous decoding cannot open an editor on a closed
browser or a Space that has left the shared shell.
The shared AppKit module also runs in a standalone synthetic app.
Its bottom-centered floating toolbar exposes
Select, Arrow, Freehand, Text, Rectangle, Ellipse, Blur, Crop and PNG/JPG/PDF export.
A separate zoom menu stays in the viewport.
Both surfaces use capsule-shaped native Liquid Glass on macOS 26 and a material
fallback on older systems. Export uses a compact icon menu. The controls overlay
the canvas without reserving a separate editing bar.

Selection opens an object-anchored property popover with a dedicated SwiftUI
widget for each annotation kind. `ScreenshotAnnotationProperties` dispatches to
these widgets; color, size and fill controls are shared. The viewport owns
placement, edge avoidance and visibility, while all edits use the existing
model and undo history. A palette icon opens the system color picker; clicks on
the popover background preserve the selection. Moving/resizing, text entry, panning and a context menu
hide the popover. Offscreen selections hide it until visible again. Mixed
selections expose only shared properties.

Right-click an annotation to bring it to front, send it to back, duplicate or
delete it. Clicking a selected group member preserves the group. Undo/Redo
remain available through the native Edit menu and keyboard shortcuts.
Command-Plus (including Command-Equals) and Command-Minus adjust selected
shape, arrow and freehand stroke widths and text font sizes by one source-image unit,
with a minimum of one (existing smaller values are preserved on decrement).
Mixed selections adjust each object's size independently and each keypress is
one undo step. Active text entry keeps its normal keyboard handling.

Freehand paths use midpoint-joined quadratic Bezier curves while retaining their
original samples and exact endpoints. Preview, hit testing and export share this
geometry; completing a stroke does not apply a separate smoothing pass.

Completed annotations remain separate editable objects. Select and drag an
object to move it; drag bounding-box handles to resize shapes/freehand, or
an arrow's two endpoint handles to change its geometry. Double-click retained
text to edit its content using a native NSTextView. Text exposes only left/right
width handles. Width changes reflow text at the configured font size; height follows
the content, including during typing and font-size changes.
Preview and export never shrink text to fit a fixed height.
Marquee and Command-A select multiple objects; move, resize, style, duplicate,
delete and clipboard operations apply to the selected set.

V/C/A/P/T/R/O select the tools while the canvas has focus. Drawing completes in
Select mode by default; Shift repeats the tool. Shift marquee adds and Command
marquee subtracts. Option mirrors resize across the opposite edge. Command-D
duplicates, Delete removes selection, arrow keys move it (Shift for 10 pixels),
and native Edit menu Cut/Copy/Paste handles retained annotations. Space-drag
pans; pinch and Command-scroll zoom around the pointer. Command-Z and
Shift-Command-Z use this document's native undo manager, or the independent
typing undo manager while editing text.

Each completed pointer gesture, text session, or command records one undo
transaction, with at most 100 transactions retained. Escape, focus loss during
drawing, tool change, or export cancels an incomplete drag. Escape cancels text;
Command-Return, focus loss, another command, or export commits text. Each source
CGImage revision is immutable; cropping replaces the document image reference. The preview uses a background layer, per-object shape or
text layers, and a screen-size selection overlay. Zoom changes no source pixels.
Shape layer bounds cover only each object. Text previews render only that object
at preview scale; export lays out text at source size. No alpha scan or full
source bitmap redraw occurs on pointer input.

## Export and editor lifecycle

Export uses an asynchronous NSSavePanel sheet. Cancel performs no write and does
not mark edits saved. After confirmation, the editor snapshots the ordered
objects and source image; ImageIO PNG/JPEG encoding or CoreGraphics single-page PDF
writing happens off the main actor. Atomic writes use the current image dimensions, including confirmed crops.
PNG encoding is lossless; JPG quality is 0.9; PDF uses one point per source pixel, with the background
image and vector/text annotations. Documents containing Blur regions or annotations
extending beyond the image bounds are flattened into a single raster image in PDF.
This prevents recovery of obscured pixels or cropped annotation content through
overlay removal or page-boundary expansion, while keeping the editor's objects
editable. Transparent pixels use a white backdrop.
Text containment includes the actual CoreText glyph bounds, since large glyphs can
extend beyond a narrow text frame. Measurement and drawing share the same layout;
unknown glyph bounds also require flattening.
Preview magnification and screen backing scale do not affect any export.
The unedited Save toast writes the captured PNG bytes unchanged.

A generation captured before writing prevents successful exports from marking
later edits saved. Failure preserves the document and undo history and offers
retry advice. Close rejects an active write or existing sheet and prompts for
unsaved edits. The existing PhiApplication quit entry reviews screenshot windows
before Chromium teardown. It awaits confirmed writes, rechecks generations,
then closes approved screenshot windows in one actor turn before browser prompts.
Approval does not latch across a canceled review. A final application gate waits
for screenshot and bookmark writes started during later browser quit prompts.
Screenshot window lifecycle is owned by the editor window controllers.

Decode checks image properties before allocation: at most 32,768 pixels per axis
and 64 million total pixels. These align with the capture budget. Unsupported
or invalid images retain the original Save action and are never silently reduced.

## Testing

[The screenshot testing guide](page-screenshot-testing.md) describes the
isolated test suites, standalone synthetic app and browser acceptance checks.

## Blur

Blur (M), immediately left of Crop, covers a dragged rectangle with coarse
image blocks. Each block represents roughly 20 source pixels, independent of
preview zoom. The opaque blocks sample the screenshot background and cover any
earlier annotations; later annotations remain above them. Select can move,
resize, duplicate or delete the region, and document undo/redo preserves edits.
Click-only and zero-height/width gestures create nothing. Shift repeats the tool.
Blur regions have no color, stroke or fill controls. Pixelation is a visual
obscuring effect, not a guarantee that sensitive information cannot be inferred.

## Crop

The Crop toolbar entry (C) arms rectangular image selection without selecting
annotations, even with Shift or Command held. Drag inside an existing crop to
move it, or drag its eight handles to resize it. These adjustments leave the
image and undo history unchanged until confirmation. The toolbar switches to
crop dimensions, Cancel and Apply; Apply is enabled after a valid drag ends.
Return applies the crop and Escape cancels. The crop overlay shows a thirds
grid, white handles and a dimmed exterior.
Confirming crops the source pixels, rebases retained annotations and returns to
Select. Objects wholly outside the crop are removed; partially intersecting
objects remain editable and are clipped to the new canvas. Undo/redo restores
the image and annotations together. Unconfirmed selections do not add history.

Pointer drags use the canvas's shared autoscroll path. A 50 ms timer continues
scrolling when the pointer remains outside the viewport; each tick converts the
window position into image coordinates after scrolling. Mouse-up, Escape,
focus loss and tool changes stop the timer. The confirmation button stays within
the visible part of the canvas when a selection extends beyond the viewport.
