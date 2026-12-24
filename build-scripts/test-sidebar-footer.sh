#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
build="${PHI_FOOTER_BUILD_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/phi-sidebar-footer.XXXXXX")}"
mkdir -p "$build"
python3 - "$repo" "$build" <<'PY'
from pathlib import Path
import sys
import json
import plistlib
root, build = map(Path, sys.argv[1:])
source = (root / 'Sources/UserInterface/Sidebar/Bottom/SidebarBottomBar.swift').read_text()
source = source[source.index('/// State model'):source.index('// MARK: - Downloads Popover')]
buttons = (root / 'Sources/UserInterface/Sidebar/Bottom/SidebarBottomBar.swift').read_text()
buttons = buttons[buttons.index('// MARK: - Feedback Button'):buttons.index('// MARK: - NSView Bridge')]
source = source.replace('.frame(width: 24, height: 24)', '.frame(width: 24, height: 24).probe("profile")', 1)
source = source.replace('SidebarLibraryButton(action: onLibraryTap, state: state)', 'SidebarLibraryButton(action: onLibraryTap, state: state).probe("library")')
source = source.replace('SidebarArchiveButton(action: onArchiveTap)', 'SidebarArchiveButton(action: onArchiveTap).probe("archive")')
source = source.replace('case .downloads: downloadButton', 'case .downloads: downloadButton.probe("download")')
source = source.replace('MemoryButton(action: onMemoryTap)', 'MemoryButton(action: onMemoryTap).probe("memory")')
source = source.replace('CardEntryButton(action: onCardEntryTap)', 'CardEntryButton(action: onCardEntryTap).probe("card")')
source = source.replace('FeedbackButtonSwiftUI(action: onFeedbackTap)', 'FeedbackButtonSwiftUI(action: onFeedbackTap).probe("feedback")')
source = source.replace('.layoutPriority(2)', '.probe("chat").layoutPriority(2)')
items = (root / 'Sources/UserInterface/Sidebar/Bottom/SidebarBottomBarItemDrag.swift').read_text()
items = items[items.index('/// The bottom bar\'s items'):items.index('/// Drags bottom bar items')]
(build / 'Footer.swift').write_text('import SwiftUI\nimport Combine\n' + source + buttons + items)
chat = (root / 'Sources/UserInterface/Sidebar/Bottom/ChatButton.swift').read_text()
(build / 'Chat.swift').write_text(chat[:chat.index('// MARK: - AppKit Wrapper')])
attention = (root / 'Sources/States/ChatAttentionStore.swift').read_text()
(build / 'Attention.swift').write_text(attention[:attention.index('// MARK: - Sidecar message')])
contents = build / 'SidebarFooterFixture.app/Contents'
(contents / 'MacOS').mkdir(parents=True, exist_ok=True)
(contents / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.phibrowser.tests.sidebar-footer', 'CFBundleName': 'SidebarFooterFixture', 'CFBundleExecutable': 'SidebarFooterFixture', 'CFBundlePackageType': 'APPL', 'CFBundleDevelopmentRegion': 'en'}))
strings = json.loads((root / 'Resources/Localizable.xcstrings').read_text())['strings']['sidebar.chatButton.title']['localizations']
for language, value in strings.items():
    folder = contents / 'Resources' / (language + '.lproj')
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'Localizable.strings').write_bytes(plistlib.dumps({'sidebar.chatButton.title': value['stringUnit']['value']}))
PY
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$build/modules" \
 "$build/Footer.swift" "$build/Chat.swift" "$build/Attention.swift" "$repo/Tests/SidebarFooter/Fixtures.swift" \
 "$repo/Tests/SidebarFooter/main.swift" -o "$build/SidebarFooterFixture.app/Contents/MacOS/SidebarFooterFixture"
"$build/SidebarFooterFixture.app/Contents/MacOS/SidebarFooterFixture" "$@"
