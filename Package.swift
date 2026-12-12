// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiscToPlex",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiscToPlexCore", targets: ["DiscToPlexCore"]),
        .library(name: "DiscToPlexMedia", targets: ["DiscToPlexMedia"]),
    ],
    targets: [
        // Pure decision logic: parsing, identification, title selection,
        // stream planning, naming, settings. No processes, no file writes.
        .target(name: "DiscToPlexCore"),
        // Runs the tools and touches the file system. Every write goes through
        // an ActionPerformer, which has a dry-run implementation.
        .target(name: "DiscToPlexMedia", dependencies: ["DiscToPlexCore"]),
        .testTarget(
            name: "DiscToPlexCoreTests",
            dependencies: ["DiscToPlexCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "DiscToPlexMediaTests",
            dependencies: ["DiscToPlexMedia"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
