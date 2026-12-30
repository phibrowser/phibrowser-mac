#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$(mktemp -d "${TMPDIR:-/tmp}/phi-shortcuts.XXXXXX")"
trap 'rm -rf "$task_build"' EXIT
python3 - "$task_root" "$task_build" <<'PY'
from pathlib import Path
import re
import sys
root, output = map(Path, sys.argv[1:])
custom = (root / 'Sources/UserInterface/Preferences/Shortcuts/Shortcuts+Custom.swift').read_text()
start = custom.index('extension ShortcutsKey {')
display = custom[start:custom.index('\n}', start) + 2]
allow = custom.index('    func allowsShortcut(')
policy = custom[allow:custom.index('\n    }', allow) + 6]
(output / 'ShortcutDependencies.swift').write_text('import AppKit\n' + display +
    '\nextension CommandWrapper {\n' + policy + '\n}\n' + """
enum PhiPreferences { enum GeneralSettings { case openKioskWithGlobalShortcut; func loadValue() -> Bool { false } } }
extension Shortcuts { static func key(for command: CommandWrapper) -> ShortcutsKey? { nil } }
extension Notification.Name { static let shortcutsDidChange = Self("shortcutsDidChange") }
func AppLogError(_ message: String) { print(message) }
""")
classes = ['ShortcutConfigurationTests', 'ShortcutInventoryTests']
count = sum(len(re.findall(r'^    func test\w+\(', (root / 'Tests/PhiBrowserTests' / (name + '.swift')).read_text(), re.M)) for name in classes)
assert count > 0
# The keycap presentation of a key (`ShortcutsKey.keycapTokens`) lives with the
# app's custom shortcuts, which need the whole app; its extension is
# self-contained, so it is extracted as it stands.
custom = (root / 'Sources/UserInterface/Preferences/Shortcuts/Shortcuts+Custom.swift').read_text()
start = custom.index('extension ShortcutsKey {\n    private var displayModifiers')
end = custom.index('\n}\n', start) + 3
(output / 'ShortcutKeycaps.swift').write_text('import AppKit\n\n' + custom[start:end])
(output / 'main.swift').write_text('''import XCTest
import Foundation
let suite = XCTestSuite(name: "Shortcut model tests")
''' + '\n'.join('suite.addTest(' + name + '.defaultTestSuite)' for name in classes) + '''
suite.run()
guard let result = suite.testRun else { fatalError("XCTest did not run") }
print("Executed \\(result.executionCount) tests; \\(result.totalFailureCount) failures")
exit(result.executionCount == ''' + str(count) + ''' && result.totalFailureCount == 0 ? 0 : 1)
''')
PY
task_xcode_frameworks="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Frameworks"
task_xcode_libraries="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/usr/lib"
xcrun swiftc -swift-version 5 -D SHORTCUTS_HOSTLESS_TESTS \
  -F "$task_xcode_frameworks" -Xlinker -rpath -Xlinker "$task_xcode_frameworks" \
  -I "$task_xcode_libraries" -L "$task_xcode_libraries" -lXCTestSwiftSupport \
  -Xlinker -rpath -Xlinker "$task_xcode_libraries" \
  -module-cache-path "$task_build/modules" \
  "$task_root/Sources/UserInterface/Preferences/Shortcuts/Shortcuts.swift" \
  "$task_root/Sources/UserInterface/Preferences/Shortcuts/ShortcutConfiguration.swift" \
  "$task_root/Sources/UserInterface/Preferences/Shortcuts/ShortcutInventory.swift" \
  "$task_root/Sources/Application/KioskGlobalShortcutRegistrar.swift" \
  "$task_build/ShortcutDependencies.swift" \
  "$task_root/Tests/PhiBrowserTests/ShortcutConfigurationTests.swift" \
  "$task_root/Tests/PhiBrowserTests/ShortcutInventoryTests.swift" \
  "$task_build/ShortcutKeycaps.swift" \
  "$task_build/main.swift" -o "$task_build/tests"
"$task_build/tests" "$@"
