// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VHSSplitter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VHSCore", targets: ["VHSCore"]),
        .executable(name: "vhssplit", targets: ["vhssplit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        // Pure logic + media backends. No UI, no third-party media code.
        .target(name: "VHSCore"),

        .executableTarget(
            name: "vhssplit",
            dependencies: [
                "VHSCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        // Only exercises the deterministic layers: detection, parsing, naming.
        // Nothing here touches AVFoundation, so it runs without media files.
        .testTarget(name: "VHSCoreTests", dependencies: ["VHSCore"]),
    ]
)
