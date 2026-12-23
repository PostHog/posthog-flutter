// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "posthog_flutter",
    platforms: [
        .iOS("15.0"),
        .macOS("12.0"),
    ],
    products: [
        .library(name: "posthog-flutter", targets: ["posthog_flutter"]),
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // TODO(replay-network-headers-bodies): verify published version before merge
        .package(url: "https://github.com/PostHog/posthog-ios", "4.8.0" ..< "5.0.0"),
    ],
    targets: [
        .target(
            name: "posthog_flutter",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "PostHog", package: "posthog-ios"),
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy"),
            ]
        ),
    ]
)
