# Native authentication Kiosk

Status is proposed for PHI-1974. Security-team consultation for the change to
Chromium’s authentication location UI is pending. The canonical Chromium ADR
belongs in the maintainer’s vault under `chromium/adr/`.

## Window ownership

An ordinary Phi Kiosk redirects requests for new windows into its single
WebContents. For an OS web authentication request, the browser must preserve
the authorization page while an identity provider opens a separate sign-in
window or the user reads a policy link. The root authentication Kiosk keeps
one WebContents for the request. Each renderer-created auxiliary browsing
context gets its own popup with the same Profile. Chromium uses the browser’s
original opener chain to recognize its creator even for `noopener` links.
The DOM opener remains subject to the web platform’s rules. Opening a link
with Command-click, middle-click or the context menu also creates a popup in
the same Profile, including when the browser receives only a navigation URL.

Only the root handles the OS callback. Closing a parent closes its auxiliary
windows. These windows are excluded from session restore and ordinary Space
URL routing.

## Identity and visible origin

The Mac client resolves the initial URL rule before loading any authorization
page. Ask requires an explicit choice even when all Space windows are closed.
The browser owns the selected Profile, ephemeral-session policy and OS request.
The two sides track pending selections by OS request UUID.

Chromium supplies the committed primary frame origin to the native read-only
location field. The root starts with a fresh WebContents. The field stays empty
until the first main-frame commit. A blob inherits its document origin, and a
committed opaque origin, including an opaque `about:blank` at history index
zero, displays as `null`. The native controller keeps
the field read-only across account migration. The root toolbar shows its actual
Profile and marks private sessions. Choosing another Profile starts at the
original request URL in a new root using that Profile's cookie store. Chromium
transfers ownership of the same OS request before closing the old root and its
children. A failed Profile load leaves the old page usable, and a pending
selection cannot revive a canceled request. A requested ephemeral session
continues to use private storage. Space transfers stay disabled.

The optional Objective-C resolver selector identifies clients supporting this
location contract and the distinction between cancellation and unavailability.
If framework and client do not agree on that selector, the framework uses
Chromium’s authentication popup.

## Open security review question

Check the visible location in Chromium’s auxiliary popup when a sign-in page
calls `window.open('')` and writes content into the initial document. The
popup uses Chromium’s own location UI. The native committed-origin snapshot
can be empty while the navigation entry is initial. Verify the location shown
before the first navigation and after a cross-origin commit. Record whether
the initial indication adequately identifies the document to the user.
