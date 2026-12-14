// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiscToPlex",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiscToPlexCore", targets: ["DiscToPlexCore"]),
        .library(name: "DiscToPlexMedia", targets: ["DiscToPlexMedia"]),
        .executable(name: "DiscToPlex", targets: ["DiscToPlexApp"]),
        .executable(name: "disc-to-plex-library", targets: ["LibraryTool"]),
    ],
    targets: [
        // Pure decision logic: parsing, identification, title selection,
        // stream planning, naming, settings. No processes, no file writes.
        .target(name: "DiscToPlexCore"),
        // Runs the tools and touches the file system. Every write goes through
        // an ActionPerformer, which has a dry-run implementation.
        .target(name: "DiscToPlexMedia", dependencies: ["DiscToPlexCore"],
                linkerSettings: [.linkedFramework("DiskArbitration"), .linkedFramework("NetFS")]),
        // The menu-bar app: SwiftUI views over Media. Packaged by scripts/make-app.sh.
        .executableTarget(name: "DiscToPlexApp", dependencies: ["DiscToPlexMedia"]),
        // One-off library tidying from the command line (moving a flat film folder
        // into Plex's folder per film). Dry run unless given --live.
        .executableTarget(name: "LibraryTool", dependencies: ["DiscToPlexMedia"]),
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
