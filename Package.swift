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
    dependencies: [
        // In-app updates. Pinned: 2.11 is the first version that checks the feed's bundle identifier.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1"),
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
        .executableTarget(name: "DiscToPlexApp",
                          dependencies: ["DiscToPlexMedia", .product(name: "Sparkle", package: "Sparkle")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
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
