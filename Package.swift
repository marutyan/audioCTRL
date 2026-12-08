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
        ),
        .executable(
            name: "AudioCTRLApp",
            targets: ["AudioCTRLApp"]
        )
    ],
    targets: [
        .target(
            name: "AudioCTRLCore"
        ),
        .executableTarget(
            name: "AudioCTRLApp",
            dependencies: ["AudioCTRLCore"]
        ),
        .testTarget(
            name: "AudioCTRLCoreTests",
            dependencies: ["AudioCTRLCore"]
        )
    ]
)
