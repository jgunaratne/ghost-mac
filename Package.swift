// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "GhostMac",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "GhostMacShared", targets: ["GhostMacShared"]),
        .executable(name: "GhostMacAgent", targets: ["GhostMacAgent"]),
        .executable(name: "GhostMac", targets: ["GhostMac"])
    ],
    targets: [
        .target(
            name: "GhostMacShared",
            path: "Sources/GhostMacShared"
        ),
        .executableTarget(
            name: "GhostMacAgent",
            dependencies: ["GhostMacShared"],
            path: "Sources/GhostMacAgent"
        ),
        .executableTarget(
            name: "GhostMac",
            dependencies: ["GhostMacShared"],
            path: "Sources/GhostMac"
        ),
        .testTarget(
            name: "GhostMacTests",
            dependencies: ["GhostMacShared", "GhostMacAgent"],
            path: "Tests/GhostMacTests"
        )
    ]
)
