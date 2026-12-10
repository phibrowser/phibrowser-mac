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

`PhiDataCore` is the one dependency that is not always present: the manifest adds it, from a `phi-data-core` checkout beside this repository, only when the build's environment holds `PHI_DATA_CORE_IMPORT_CHECK=YES`, and only builds with the data core import check use it. `PhiDataCore.pin.json` pins its revision. See [Data core import check](../docs/data-core-import-check.md).

On the data core's integration branch (`integration/phi-data-core`) the core is the app's store: the manifest names `PhiDataCore` for every build, whatever the environment, and the import check is not compiled. See [Phi data core integration](../docs/phi-data-core.md), "Dependency".
