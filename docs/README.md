# Developer documentation

These documents explain the macOS client's current ownership, integration
contracts, failure modes and verification entry points. Start with the repository
[README](../README.md) and [engineering rules](../AGENTS.md).

## Build and contribution

- [Open-source build](open-source-build.md): capabilities, compile flags and
  artifact checks.
- [Testing](testing.md): hostless checks, hosted XCTest and manual acceptance.
- [Localization](i18n/localization-guidelines.md): string IDs, English source and
  translation ownership.
- [Analytics](analytics.md): native event semantics, identity and consent.

## Native architecture

- [Space and store lifetime](architecture/space-store-lifetime.md)
- [Hosted shell and window verification](hosted-shell-window-fixes-and-testing.md)
- [Custom shell split](architecture/custom-shell-split.md): the shell window's sidebar | page split
- [Sidebar selection and refresh](architecture/sidebar-selection-and-refresh.md)
- [Group overview](architecture/group-overview.md)
- [Split chat ownership](architecture/split-chat-ownership.md)
- [AI Chat panel across undo close](architecture/ai-chat-panel-undo-close.md)
- [Chat sidebar canvas transparency](architecture/chat-sidebar-transparency.md)
- [Guest mode and migration](architecture/guest-mode.md)
- [Download profile scope](architecture/download-profile-scope.md)
- [Tab search](tab-search.md)
- [Tab archive](architecture/tab-archive.md): Auto Archive and Archived Tabs in History
- [Tab order and selection design](../Sources/States/TabOrder/README.md)
- [Tab order and selection specification](../Sources/States/TabOrder/tab-order-spec.md)

## Features and integration boundaries

- [Phi Link settings](phi-link.md): custom Telegram bots and official bot retirement.
- [Unified Omnibox](unified-omnibox.md): Phi pins, bookmarks and commands ranked with Chromium autocomplete in the Mac Omnibox and the NTP
- [Reader integration and extraction](reader-view.md)
- [Folio capture](folio-capture.md) and [native Folio library](folio-native-library.md)
- [Content blocking](content-blocking.md)
- [URL rules](url-rules.md): routing ownership and App rules for external links
- [Site memory management](site-memory-management.md)
- [Profile-scoped connectors](profile-scoped-connectors.md)
- [Service broker extension boundary](service-broker-extension-boundary.md)
- [Agent app info](agent-app-info.md): which Phi build an agent is talking to
- [Companion apps](companion-apps.md): first-party companion admission, page actions and the Folio fallback
- [Notification cards](notification-cards.md): action and working cards, and revoking them
- [Sidecar scene restoration](sidecar-travel-back.md)
- [Space Undo](space-undo.md): per-Space undo and redo for tab closes, pins and bookmarks
- [Sentinel lifecycle](sentinel-lifecycle.md) and [Phi Chat hotkey](sentinel-phi-chat-hotkey.md)
- [Bitwarden integration](bitwarden-password-manager.md)
- [Native sync contracts](sync.md) and [Sync E2E cases](sync-e2e-test-cases.md)
- [Data core import check](data-core-import-check.md): whether the legacy store would import into the Phi data core, checked in the background and reported, never imported
- [Crash feedback](crash-feedback.md) and [feedback attachments](feedback-attachments.md)
- [Time Machine](time-machine.md) and [uninstall](phi-uninstall.md)
- [App updates](app-updates.md): replacing a held update when the feed has a newer build

## Applicability and maintenance

The custom Chromium framework, extensions, helper binaries, Sentinel and hosted
services are companion components. This repository documents the boundaries its
native code consumes, not the private implementation of those components.
Source references into this repository are relative links. Companion behavior
requires validation against an identified compatible artifact.

The open-source configuration disables account authentication, Phi AI and official
service integrations as described in the build guide. A feature document can
still help someone contribute to the published client even when that feature
cannot be exercised in a self-built open-source app.

Document durable decisions, contracts and known limitations. Keep execution
plans, agent-specific prompts, workstation paths, incident transcripts and
individual run results in task or review records. A test's presence or successful
compilation is not proof that it ran or that a paired integration works.

When changing behavior, update the owning reference and its verification
scenarios. Avoid adding a competing description of the same responsibility.
