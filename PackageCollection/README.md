# Dependency Management

## Goal

`PackageCollection` is the single source of truth for all Swift Package Manager dependencies in this project. It keeps dependency changes centralized and makes CI/CD integration simpler.

## How To Update Dependencies

Make all dependency additions, removals, and version updates in this package.

1. Open `Package.swift` in this directory.
2. Edit the `dependencies` array (add, remove, or update packages and versions).
3. Return to the main project. Xcode / Swift Package Manager will resolve and sync changes automatically.

This avoids managing complex dependency graphs directly in the main app target and keeps the process maintainable.

## The Phi data core

`PhiDataCore` is a local package: the Swift binding of a `phi-data-core` checkout beside this repository (`../phi-data-core/bindings/swift`). Every build needs it. `PhiDataCore.pin.json` pins its revision; `sh scripts/download_phi_data_core.sh` installs a pinned release, and a build phase compares the installed library with the pin. See [Phi data core integration](../docs/phi-data-core.md), "Dependency".
