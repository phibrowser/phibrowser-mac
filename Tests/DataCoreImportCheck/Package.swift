// swift-tools-version:5.9
//
// Hostless tests of the data core import check (docs/data-core-import-check.md).
//
// The sources are relative symlinks into Sources/, so the tests see the
// production code with its `internal` visibility: the legacy exporter, the
// check's driver and its decisions, and the legacy store's kept schema models
// that the synthetic stores are written with. The app's scheduler (PostHog,
// the account, AppKit) is not part of this package. Nothing here launches the
// app, reads the Keychain or the app's defaults, or touches the network: every
// store, data root and defaults suite is synthetic and temporary.
//
// Both dependencies are local paths that build-scripts/test-data-core-import-check.sh
// links under .deps: the Swift binding of the sibling phi-data-core checkout
// (with its built PhiCore.xcframework) and a checkout of the swift-protobuf
// version that the binding pins.
import PackageDescription

let package = Package(
    name: "DataCoreImportCheck",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: ".deps/swift-protobuf"),
        .package(path: ".deps/PhiDataCore"),
    ],
    targets: [
        .target(
            name: "DataCoreImportCheck",
            dependencies: [.product(name: "PhiDataCore", package: "PhiDataCore")],
            path: "Sources/DataCoreImportCheck"
        ),
        .testTarget(
            name: "DataCoreImportCheckTests",
            dependencies: ["DataCoreImportCheck", .product(name: "PhiDataCore", package: "PhiDataCore")],
            path: "Tests/DataCoreImportCheckTests"
        ),
    ]
)
