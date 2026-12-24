// swift-tools-version: 6.0
import PackageDescription
import Foundation

let stitchLibrary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/stitch/release/libluma_stitch.a").path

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
        .target(
            name: "CShotStitch",
            linkerSettings: [.unsafeFlags([stitchLibrary])]
        ),
        .executableTarget(
            name: "ClipForgeApp",
            dependencies: ["ClipForgeCore", "CShotStitch"]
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
