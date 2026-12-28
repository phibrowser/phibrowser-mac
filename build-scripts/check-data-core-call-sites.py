#!/usr/bin/env python3
# Copyright 2026 Phinomenon Inc.
#
# Use of this source code is governed by an Apache license that can be
# found in the LICENSE file.
"""The call-site gate of the data core (docs/phi-data-core-call-sites.md, "The call-site gate").

On this branch the app reads and writes the moved families (Profiles, Spaces and their themes,
bookmarks, Pins and the Pin scope, URL rules, the synced settings, device-local images and last
seen) only through the core's facades and read model. This gate fails when built app code
(`Sources/**/*.swift`, comments and string literals left out) names a reader or writer of the
legacy store outside the allowlist below, and names each hit. It reads source files only and runs
nothing of the app.

usage: check-data-core-call-sites.py [--root <repository>] [--list]
  --list  also print every allowlisted hit with its reason
"""
import argparse
import fnmatch
import os
import re
import sys

# --- What the gate looks for ------------------------------------------------------------------

# Legacy store functions removed on this branch (docs/phi-data-core.md, "The legacy store's
# writers"). A call of one of these names must not come back. Names that another declaration of
# the app also uses are matched with the legacy first argument label only.
REMOVED_UNIQUE = """
activePinnedTab allBookmarkModels applyCurrentPinnedTabOwner applyPinnedTabOwner applyURLRuleEditsBody
applyURLRuleEditsThrowing backupDatabase bookmarkNodeProfileId bookmarksPublisher canonicalRootGuids
changePinnedTabScope changePinnedTabScopeJob changeSpaceProfileBody
changeSpaceProfileThrowing clearPinnedSplitBody clearSplitPartnerBackReferenceBody cloneBookmarkSubtree
cloneBookmarksBody cloneSelectedBookmarkSubtree convertBookmarksToPinnedTabs convertBookmarksToPinnedTabsBody
convertPinnedTabToBookmark convertPinnedTabToBookmarkBody copyPinnedTab createBookmarkBody
createBookmarkThrowing createDefaultRootDir createDirectoryBody createDirectoryThrowing
createDirectoryWithBookmark createDirectoryWithBookmarks createPinnedTab createPinnedTabBody
createPinnedTabsForCrossWindowDrop createSpaceBody createSpaceForTesting createSpaceThrowing deleteBookmarkBody
deleteBookmarkThrowing deleteProfileRowCascadeBody deleteProfileRowCascadeThrowing deleteSpaceCascade
deleteSpaceCascadeBody deleteSpaceCascadeThrowing deleteSpaceOwnedRowsBody deleteSpaceOwnedRowsThrowing
deleteTaggedRows detachBookmarkRootRelationshipForTesting ensureDefaultSpace existingBookmarkRoot
fetchBookmark fetchBookmarkTabs fetchBookmarks getAllPinnedTabs getAllSpaces getAllTabs getAllURLRules
getOpenTabs getURLRules healDuplicatePinnedTabRowsBody importBookmarkChunkBody importTargetSpaceIsWritable
insertBookmarkNode insertBookmarkWithIndexForTesting insertDirectoryNode insertPinnedTabs isBookmarkRoot
isPinnedTabInActiveScope liftUnselectedChildren linkPinnedSplit mergeCandidates migratePinnedTabs
moveBookmarkBody moveBookmarkNode moveBookmarkThrowing moveBookmarksBody moveBookmarksThrowing
moveOrCreatePinnedTab moveOrCreatePinnedTabBody moveSelectedBookmarksBody notificationContainsChanges
pinnedTabOwner pinnedTabRow pinnedTabTargetOwners pinnedTabVariantSignature pinnedTabsPublisher
pinnedTransferOwner pinnedTransferUnit readableURLRules reindexPinnedTabs removeActivePinnedTab
removeActivePinnedTabBody removeActivePinnedTabThrowing removePinnedTabUnit reorderImportedBrowserFolders
reorderImportedBrowserFoldersBody reorderSpacesBody reorderSpacesThrowing resolveParent retagBookmarkSubtree
retagSpaceRowsBody saveArcBookmarksToLocalStore saveChromiumBookmarksToLocalStore saveMainContext
selectedDescendantRoots sourceCollections spacesPublisher taggedSpaceRoot taggedTopLevelFolders
targetBookmarkRoot transferPinnedTab transferPinnedTabBody updateActivePinnedTab updateActivePinnedTabBody
updateActivePinnedTabThrowing updateBookmarkBody updateBookmarkThrowing updatePinnedSplitBody
updatePinnedSplitLayoutBody updatePinnedTabFavicon updatePinnedTabIcon updateSpaceBody updateSpaceThrowing
updateTabFaviconsThrowing updateTabSplitPartner updateTabSplitPartnerBody urlRulesPublisher
upsertProfileDisplayNames userInputBookmarkURL pinnedTabScopeIfReadable
""".split()
# Removed names that another declaration of the app also uses: (name, the legacy call shape).
REMOVED_SHARED = [
    ("createBookmark", r"\bcreateBookmark\(\s*url:"),
    ("changeSpaceProfile", r"\bchangeSpaceProfile\([^)]*toProfileId:"),
    ("createDirectory", r"\bcreateDirectory\(\s*title:"),
    ("createSpace", r"\bcreateSpace\(\s*profileId:"),
    ("updateSpace", r"\bupdateSpace\(\s*spaceId:"),
    ("deleteSpace", r"(?:localStore|localStorage|store)\??\.deleteSpace\("),
    ("reorderSpaces", r"(?:localStore|localStorage|store)\??\.reorderSpaces\("),
    ("spaceCount", r"(?:localStore|localStorage|store)\??\.spaceCount\b"),
    ("deleteBookmark", r"(?:localStore|localStorage|store)\??\.deleteBookmark\("),
    ("moveBookmark", r"\bmoveBookmark\(\s*_?[^,)]*,\s*profileId:"),
    ("moveBookmarks", r"(?:localStore|localStorage|store)\??\.moveBookmarks\("),
    ("moveSelectedBookmarks", r"(?:localStore|localStorage|store)\??\.moveSelectedBookmarks\("),
    ("cloneBookmarks", r"(?:localStore|localStorage|store)\??\.cloneBookmarks\("),
    ("updateBookmark", r"(?:localStore|localStorage|store)\??\.updateBookmark\("),
    ("updateBookmarkSplitLayout", r"(?:localStore|localStorage|store)\??\.updateBookmarkSplitLayout\("),
    ("deleteTab", r"(?:localStore|localStorage|store)\??\.deleteTab\("),
    ("getTab", r"(?:localStore|localStorage|store)\??\.getTabs?\("),
    ("updateTabURL", r"(?:localStore|localStorage|store)\??\.updateTabURL\("),
    ("updateTabTitle", r"(?:localStore|localStorage|store)\??\.updateTabTitle\("),
    ("updateTabIcon", r"(?:localStore|localStorage|store)\??\.updateTabIcon\("),
    ("updateTabFavicon", r"(?:localStore|localStorage|store)\??\.updateTabFavicon\("),
    ("updateLastSeen", r"(?:localStore|localStorage|store)\??\.updateLastSeen\("),
    ("updatePinnedSplit", r"(?:localStore|localStorage|store)\??\.updatePinnedSplit(?:Layout)?\("),
    ("clearPinnedSplit", r"(?:localStore|localStorage|store)\??\.clearPinnedSplit\("),
    ("removePinnedTab", r"(?:localStore|localStorage|store)\??\.removePinnedTab\("),
    ("updatePinnedTab", r"(?:localStore|localStorage|store)\??\.updatePinnedTab\("),
    ("pinnedTabs", r"(?:localStore|localStorage|store)\??\.pinnedTabs\("),
    ("pinnedTabScope()", r"(?:localStore|localStorage|store)\??\.pinnedTabScope\(\s*\)"),
    ("bookmarkNode", r"\bbookmarkNode\(\s*with:"),
    ("hasAncestor", r"\bhasAncestor\(\s*of:\s*\w+\s*,\s*in:\s*guids"),
    ("hasSelectedDescendant", r"\bhasSelectedDescendant\(\s*of:"),
    ("tabType", r"\btabType\(\s*from:"),
    ("contentSignature", r"\bcontentSignature\(\s*for:"),
    ("isPreferred", r"\bisPreferred\("),
]

# Readers and writers of the legacy store that stay (part 2 of the cleanup): what still calls one
# is listed in ALLOW with its reason.
KEPT = [
    ("bookmarkRoot", r"\bbookmarkRoot\(\s*profileId:"),
    ("profile(with:in:)", r"\bprofile\(\s*with:[^)]*\bin:"),
    ("pinnedTabScope(in:)", r"\bpinnedTabScope\(\s*in:"),
    ("getMainContext", r"\bgetMainContext\("),
    ("mainContext", r"\bmainContext\b"),
    ("the writer queue", r"\b(?:performBackgroundWrite|performBackgroundWriteAndWait|performBackgroundWriteAndWaitThrowing|enqueueBackgroundWrite|performFinalBackgroundOperationAndClose)\s*[({]"),
    ("the omnibox's legacy reads", r"\b(?:readForOmnibox|performOmniboxSelection)\("),
    ("the legacy omnibox row reader", r"\bOmniboxNativeSnapshotReader\.(?:read|validate)\([^)]*context:"),
]

# Direct access to the legacy models (SwiftData), outside the store's own API.
DIRECT = [
    ("FetchDescriptor of a legacy model", r"\bFetchDescriptor<\s*(?:TabDataModel|SpaceModel|ProfileModel|SpaceURLRule|BrowserDataSettingsModel)\b"),
    ("a legacy model row made", r"\b(?:TabDataModel|SpaceModel|ProfileModel|SpaceURLRule|BrowserDataSettingsModel)\("),
    ("a SwiftData context or container", r"\b(?:ModelContext|ModelContainer)\("),
    ("a legacy store's container", r"(?:localStore|localStorage|store)\??\.container\b"),
]

# --- Where they are allowed, and why -----------------------------------------------------------

ALLOW = [
    # The legacy store itself: its type, schema versions, migrations, the writer queue and the
    # readers and writers that stay (docs/phi-data-core.md, "The legacy store's writers").
    ("Sources/LocalStorage/LocalStore.swift", {"KEPT", "DIRECT"},
     "the legacy store's type: its container, migrations, writer queue and the kept Profile writer"),
    ("Sources/LocalStorage/LocalStore+*.swift", {"KEPT", "DIRECT"},
     "the legacy store's kept extensions: the guest migration's bookmark root, the omnibox's legacy "
     "fallback and the Pin scope row it reads, the import row builders, URL normalization"),
    ("Sources/LocalStorage/TabDataModel/*.swift", {"DIRECT"},
     "the legacy schema versions and their migration plan (M6 import source, as data)"),
    ("Sources/LocalStorage/Compatibility/*.swift", {"DIRECT"},
     "the legacy store's compatibility check and backup policy at open"),
    ("Sources/LocalStorage/LegacyModel/*.swift", {"DIRECT"},
     "the legacy model types kept as data"),
    # The M6 source paths that still read or write legacy rows, each held by its own guard.
    ("Sources/LocalStorage/GuestDataMigration.swift", {"KEPT", "DIRECT"},
     "the legacy guest data migration (kept by the ruling as the M6 reference); sign-in no longer "
     "runs it (\"The guest's store\"), so no path reaches it"),
    ("Sources/Application/AppController+UserDataBackup.swift", {"DIRECT"},
     "the import of an archive from before the core reads and maps the Profile IDs of its legacy "
     "stores while they are unpacked, before anything opens them (\"Backup and restore of the data "
     "folder\")"),
    ("Sources/LocalStorage/OmniboxNativeSearchSnapshot.swift", {"KEPT", "DIRECT"},
     "the omnibox's legacy row reader, reached only when the store has no core sources; "
     "Account.localStorage gives every store the core's bookmark and Pin sources"),
    ("Sources/States/BrowserState+Omnibox.swift", {"DIRECT:a legacy store's container"},
     "whether the store is open, which gates the omnibox's admitted jobs on the store's writer "
     "queue; it reads no row"),
    ("Sources/States/TabArchive/TabArchiveCoordinator.swift", {"KEPT:getMainContext"},
     "whether the account's legacy-format shell is open, which holds the device-local tab "
     "archives that the core does not carry (\"The merge of the Mac dev line at `d19373f7`\"); "
     "it reads no row of a moved family"),
    ("Sources/DataCore/LegacyExport/DataCoreLegacyExport.swift", {"DIRECT"},
     "the import's exporter (M6-6): it opens the sealed copy of a legacy store, never the original, "
     "with the kept models and their migration plan, and only reads its rows into the export"),
    ("Sources/DataCore/LegacyExport/DataCoreArchiveCarryOver.swift", {"DIRECT"},
     "the host's carry-over of an imported store's tab archives: it opens a copy of the legacy "
     "store (the import's sealed copy or a byte copy of the retained store), never the original, "
     "and reads only the three device-local archive entities, which it writes into the shell"),
]

RULES = ([("REMOVED", n, re.compile(r"\b" + re.escape(n) + r"\(")) for n in REMOVED_UNIQUE]
         + [("REMOVED", n, re.compile(p)) for n, p in REMOVED_SHARED]
         + [("KEPT", n, re.compile(p)) for n, p in KEPT]
         + [("DIRECT", n, re.compile(p)) for n, p in DIRECT])


def strip(source):
    """Comments and string literals out, line structure kept."""
    out, i, n = [], 0, len(source)
    while i < n:
        c = source[i]
        if source.startswith("//", i):
            j = source.find("\n", i)
            i = n if j < 0 else j
        elif source.startswith("/*", i):
            j = source.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("\n" * source.count("\n", i, j))
            i = j
        elif source.startswith('"""', i):
            j = source.find('"""', i + 3)
            j = n if j < 0 else j + 3
            out.append('""' + "\n" * source.count("\n", i, j))
            i = j
        elif c == '"':
            j = i + 1
            while j < n and source[j] not in '"\n':
                j += 2 if source[j] == "\\" else 1
            out.append('""')
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def allowed(path, kind, label):
    """An allowlist entry names a kind (every rule of it) or `kind:label` (that rule only)."""
    for pattern, kinds, reason in ALLOW:
        if fnmatch.fnmatch(path, pattern) and (kind in kinds or f"{kind}:{label}" in kinds):
            return reason
    return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    violations, allowed_hits, files = [], [], 0
    for directory, _, names in sorted(os.walk(os.path.join(args.root, "Sources"))):
        for name in sorted(names):
            if not name.endswith(".swift"):
                continue
            path = os.path.relpath(os.path.join(directory, name), args.root)
            files += 1
            lines = strip(open(os.path.join(args.root, path), encoding="utf-8").read()).split("\n")
            for number, line in enumerate(lines, 1):
                for kind, label, pattern in RULES:
                    if not pattern.search(line):
                        continue
                    # A declaration of a kept function is not a call.
                    if re.search(r"\bfunc\s+" + re.escape(label.split("(")[0]) + r"\b", line):
                        continue
                    reason = allowed(path, kind, label)
                    hit = (path, number, kind, label, line.strip())
                    (allowed_hits if reason else violations).append(hit + ((reason,) if reason else ()))
    if args.list:
        for path, number, kind, label, text, reason in allowed_hits:
            print(f"allowed {path}:{number}: {kind} {label}: {text[:100]}  -- {reason}")
    for path, number, kind, label, text in violations:
        print(f"{path}:{number}: error: {kind} legacy store call site '{label}' outside the allowlist: {text[:120]}")
    print(f"check-data-core-call-sites: {files} files, {len(RULES)} rules, "
          f"{len(allowed_hits)} allowlisted hits, {len(violations)} violations")
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
