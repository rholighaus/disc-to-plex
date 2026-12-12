// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiscToPlex",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiscToPlexCore", targets: ["DiscToPlexCore"]),
    ],
    targets: [
        // Pure decision logic: parsing, identification, title selection,
        // stream planning, naming, settings. No processes, no file writes.
        .target(name: "DiscToPlexCore"),
        .testTarget(
            name: "DiscToPlexCoreTests",
            dependencies: ["DiscToPlexCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
