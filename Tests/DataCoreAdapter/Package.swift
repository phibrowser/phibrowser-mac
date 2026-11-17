// swift-tools-version:5.9
//
// Hostless tests of the data core's effect executors (docs/phi-data-core.md).
//
// The executor sources are relative symlinks into Sources/DataCore, so the
// tests see the production code with its `internal` visibility. Nothing here
// launches the app, reads the Keychain or the app's defaults, or touches the
// network: a URLProtocol answers every request, the token is synthetic and the
// device key is generated in the test.
//
// Both dependencies are local paths that build-scripts/test-data-core-adapter.sh
// links under .deps: the Swift binding of the sibling phi-data-core checkout
// (with its built PhiCore.xcframework) and an existing checkout of the
// swift-protobuf version that the binding pins.
import PackageDescription

let package = Package(
    name: "DataCoreAdapter",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: ".deps/swift-protobuf"),
        .package(path: ".deps/PhiDataCore"),
    ],
    targets: [
        .target(
            name: "DataCoreAdapter",
            dependencies: [.product(name: "PhiDataCore", package: "PhiDataCore")],
            path: "Sources/DataCoreAdapter"
        ),
        .testTarget(
            name: "DataCoreAdapterTests",
            dependencies: ["DataCoreAdapter", .product(name: "PhiDataCore", package: "PhiDataCore")],
            path: "Tests/DataCoreAdapterTests"
        ),
    ]
)
