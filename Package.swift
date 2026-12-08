// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AudioCTRL",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "AudioCTRLCore",
            targets: ["AudioCTRLCore"]
        )
    ],
    targets: [
        .target(
            name: "AudioCTRLCore"
        ),
        .testTarget(
            name: "AudioCTRLCoreTests",
            dependencies: ["AudioCTRLCore"]
        )
    ]
)
