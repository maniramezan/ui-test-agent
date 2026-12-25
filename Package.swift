// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ui-test-agent",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "amoo-ext-moq", targets: ["AmooExtMoq"]),
        .executable(name: "amoo-ext-auth", targets: ["AmooExtAuth"]),
        .executable(name: "uita", targets: ["Uita"]),
        .library(name: "MoqBridge", targets: ["MoqBridge"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
        .package(url: "https://github.com/maniramezan/SwiftCommons", exact: "0.23.0", traits: []),
        // Not used directly. SwiftCommons, 0.23.0 included, asks for the TestCommons product with an open-ended
        // version, and SwiftTestCommons 0.10.0 renamed it; 0.9.0 is the last release that has it.
        .package(url: "https://github.com/maniramezan/SwiftTestCommons.git", exact: "0.9.0"),
    ],
    targets: [
        .target(name: "ExtensionKit"),
        .target(
            name: "TelemetryKit",
            dependencies: [
                "ExtensionKit",
                .product(name: "SwiftCommons", package: "SwiftCommons"),
            ]
        ),
        .target(
            name: "MoqBridge",
            dependencies: [
                "ExtensionKit",
                "TelemetryKit",
                .product(name: "SwiftCommons", package: "SwiftCommons"),
            ]
        ),
        .executableTarget(
            name: "AmooExtMoq",
            dependencies: [
                "ExtensionKit",
                "MoqBridge",
                "TelemetryKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "AuthBridge",
            dependencies: [
                "ExtensionKit",
                "TelemetryKit",
                .product(name: "SwiftCommons", package: "SwiftCommons"),
            ]
        ),
        .executableTarget(
            name: "AmooExtAuth",
            dependencies: [
                "AuthBridge",
                "TelemetryKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "UitaKit",
            dependencies: [
                "ExtensionKit",
                "MoqBridge",
                "AuthBridge",
                "TelemetryKit",
                .product(name: "SwiftCommons", package: "SwiftCommons"),
            ]
        ),
        .executableTarget(
            name: "Uita",
            dependencies: [
                "ExtensionKit",
                "UitaKit",
                "TelemetryKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "TelemetryKitTests",
            dependencies: ["TelemetryKit"]
        ),
        .testTarget(
            name: "UitaKitTests",
            // Uita for its built executable, which the interruption tests start.
            dependencies: ["Uita", "UitaKit", "TelemetryKit"]
        ),
        .testTarget(
            name: "AuthBridgeTests",
            dependencies: ["AuthBridge", "TelemetryKit"]
        ),
        .testTarget(
            name: "MoqBridgeTests",
            dependencies: ["MoqBridge", "TelemetryKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
