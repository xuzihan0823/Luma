// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClipForge",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ClipForgeCore", targets: ["ClipForgeCore"]),
        .executable(name: "ClipForge", targets: ["ClipForgeApp"])
    ],
    targets: [
        .target(name: "ClipForgeCore"),
        .executableTarget(
            name: "ClipForgeApp",
            dependencies: ["ClipForgeCore"]
        ),
        .testTarget(
            name: "ClipForgeCoreTests",
            dependencies: ["ClipForgeCore"]
        ),
        .testTarget(
            name: "ClipForgeAppTests",
            dependencies: ["ClipForgeCore", "ClipForgeApp"]
        )
    ]
)
