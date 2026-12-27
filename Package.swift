// swift-tools-version: 6.0
import PackageDescription
import Foundation

let stitchLibrary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/stitch/release/libluma_stitch.a").path

let package = Package(
    name: "Luma",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LumaCore", targets: ["LumaCore"]),
        .executable(name: "Luma", targets: ["LumaApp"])
    ],
    targets: [
        .target(name: "LumaCore", resources: [.copy("Localization")]),
        .target(
            name: "CShotStitch",
            linkerSettings: [.unsafeFlags([stitchLibrary])]
        ),
        .executableTarget(
            name: "LumaApp",
            dependencies: ["LumaCore", "CShotStitch"]
        ),
        .testTarget(
            name: "LumaCoreTests",
            dependencies: ["LumaCore"]
        ),
        .testTarget(
            name: "LumaAppTests",
            dependencies: ["LumaCore", "LumaApp"]
        )
    ]
)
