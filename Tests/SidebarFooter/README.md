# Sidebar footer layout regression

Run `bash build-scripts/test-sidebar-footer.sh` on macOS with Xcode installed.
The test compiles the production footer, Library, Archive, Feedback, notification entry, and Chat
views. Background-only geometry probes measure their rendered frames. Services,
profile/download/memory controls, theme colors, and image assets are local
stand-ins; their fixed 24-point layout contract is preserved. No browser profile,
network request, download, or notification decision is used.

Coverage includes 193, 217, 218, 260, and 500-point widths, the localized
Feedback and Chat icon thresholds, all 64 optional-entry combinations,
Library and Archive placement after Profile, strict eight-point margins, pairwise frame
separation, unchanged 24-point icon frames, full Chat title retention, and live
resizing/notification changes. When hiding Feedback is insufficient, the
inter-button spacing shrinks. If the controls still cannot fit with zero gaps,
Chat shows its full title without the icon, and then Archive hides.
The test does not establish native pointer hit targets or full-browser appearance.
Those require a separate unlocked-desktop integration check.

To reuse the compiled fixture and check localization:

```sh
PHI_FOOTER_BUILD_DIR=/tmp/phi-sidebar-footer-fixture bash build-scripts/test-sidebar-footer.sh
/tmp/phi-sidebar-footer-fixture/SidebarFooterFixture.app/Contents/MacOS/SidebarFooterFixture -AppleLanguages '(zh-Hans)'
/tmp/phi-sidebar-footer-fixture/SidebarFooterFixture.app/Contents/MacOS/SidebarFooterFixture -AppleLanguages '(ja)'
```

`--preview` keeps an isolated comparison window open after the assertions. Its
symbols and colors are fixture substitutes, not a full browser screenshot. Add
`--marked` to keep the Chat button's attention mark on in that window; the
assertions already check that the mark moves no entry.
