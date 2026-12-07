// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// The Swift binding of the Phi data core, taken from the sibling checkout at
// the core revision of PhiDataCore.pin.json. Only builds with the data core
// import check use it (docs/data-core-import-check.md), and the package names
// it only when the environment of the build asks for it
// (`PHI_DATA_CORE_IMPORT_CHECK=YES xcodebuild ...`): every other build, the
// open-source one included, resolves and links exactly as before and needs no
// checkout. SwiftPM keys its manifest cache by the environment, not by the
// file system, so the switch is the environment and not the checkout's
// presence. This is the one place that says where the core comes from.
let phiDataCorePath = "../../phi-data-core/bindings/swift"
let hasPhiDataCore = Context.environment["PHI_DATA_CORE_IMPORT_CHECK"] == "YES"

let package = Package(
    name: "PhiDependencies",
    platforms: [
        .macOS(.v14) 
    ],
    products: [
        .library(
            name: "Dependencies",
            targets: ["Dependencies"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Alamofire/Alamofire.git", exact: "5.10.2"),
        .package(url: "https://github.com/SnapKit/SnapKit.git", exact: "5.0.1"),
        .package(url: "https://github.com/CocoaLumberjack/CocoaLumberjack.git", exact: "3.9.0"),
        .package(url: "https://github.com/onevcat/Kingfisher.git", exact: "8.5.0"),
        .package(url: "https://github.com/auth0/Auth0.swift.git", exact: "2.18.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.9.3"),
        .package(url: "https://github.com/phibrowser/Settings.git", exact: "3.1.4"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", exact: "9.25.0"),
        .package(url: "https://github.com/airbnb/lottie-spm.git", exact: "4.5.2"),
        .package(url: "https://github.com/PostHog/posthog-ios.git", exact: "3.53.1"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.38.1"),

    ] + (hasPhiDataCore ? [.package(name: "PhiDataCore", path: phiDataCorePath)] : []),
    targets: [
         .target(
            name: "Dependencies",
            dependencies: [
                .product(name: "Alamofire", package: "Alamofire"),
                .product(name: "SnapKit", package: "SnapKit"),
                .product(name: "CocoaLumberjack", package: "CocoaLumberjack"),
                .product(name: "CocoaLumberjackSwift", package: "CocoaLumberjack"),
                .product(name: "Kingfisher", package: "Kingfisher"),
                .product(name: "Auth0", package: "Auth0.swift"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Settings", package: "Settings"),
                .product(name: "Sentry", package: "sentry-cocoa"),
                .product(name: "Lottie", package: "lottie-spm"),
                .product(name: "PostHog", package: "posthog-ios"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ] + (hasPhiDataCore ? [.product(name: "PhiDataCore", package: "PhiDataCore")] : []))
    ]
)
