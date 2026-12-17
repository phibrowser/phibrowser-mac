#!/usr/bin/env python3
"""Check that the import check's local trigger exists only in DEBUG builds.

The trigger (`DataCoreImportCheckLocalTrigger`, docs/data-core-import-check.md,
"Local testing") runs the check without the remote switch and writes its event
to a file. A build without DEBUG must hold no trace of it.

    python3 scripts/check_data_core_import_check_debug_only.py
        Sources: the trigger's file is wrapped in `#if DEBUG` as a whole, and
        every line of another Swift file under Sources/ that names the trigger
        lies inside an `#if DEBUG` branch.
    python3 scripts/check_data_core_import_check_debug_only.py --binary <executable>
        A built executable (Release, Release-Canary) holds none of the
        trigger's names.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TRIGGER = ROOT / "Sources/DataCore/ImportCheck/DataCoreImportCheckLocalTrigger.swift"
NAMES = ["DataCoreImportCheckLocalTrigger", "PhiDataCoreImportCheckNow", "PhiDataCoreImportCheckOutput",
         "local-event.json"]


def fail(message):
    sys.exit(f"check_data_core_import_check_debug_only: {message}")


def code_lines(text):
    """Lines without `//` comments and blank lines, with their numbers."""
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.split("//", 1)[0].strip()
        if stripped:
            out.append((number, stripped))
    return out


def check_trigger_file():
    lines = code_lines(TRIGGER.read_text())
    if not lines or lines[0][1] != "#if DEBUG" or lines[-1][1] != "#endif":
        fail(f"{TRIGGER.relative_to(ROOT)} must be wrapped in #if DEBUG ... #endif as a whole")
    depth = 0
    for number, line in lines[:-1]:
        if line.startswith("#if"):
            depth += 1
        elif line.startswith("#endif"):
            depth -= 1
            if depth == 0:
                fail(f"{TRIGGER.relative_to(ROOT)}:{number}: the #if DEBUG closes before the end of the file")


def check_uses():
    pattern = re.compile("|".join(NAMES[:3]))
    for path in sorted((ROOT / "Sources").rglob("*.swift")):
        if path == TRIGGER:
            continue
        stack = []  # one entry per open #if: whether the current branch is DEBUG-only
        for number, line in code_lines(path.read_text()):
            if line.startswith("#if"):
                stack.append(line == "#if DEBUG")
            elif line.startswith("#elseif") or line == "#else":
                if stack:
                    stack[-1] = False
            elif line.startswith("#endif"):
                if stack:
                    stack.pop()
            elif pattern.search(line) and not any(stack):
                fail(f"{path.relative_to(ROOT)}:{number}: the local trigger is named outside #if DEBUG")


def check_binary(executable):
    data = pathlib.Path(executable).read_bytes()
    found = [name for name in NAMES if name.encode() in data]
    if found:
        fail(f"{executable} holds {', '.join(found)}")
    print(f"No trace of the local trigger in {executable}")


def main():
    arguments = sys.argv[1:]
    if arguments[:1] == ["--binary"] and len(arguments) == 2:
        check_binary(arguments[1])
        return
    if arguments:
        fail("usage: check_data_core_import_check_debug_only.py [--binary <executable>]")
    check_trigger_file()
    check_uses()
    print("The local trigger is DEBUG-only in the sources")


if __name__ == "__main__":
    main()
