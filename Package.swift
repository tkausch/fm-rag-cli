// swift-tools-version: 6.2
import PackageDescription

/// Gives both executables a bundle identifier by embedding Support/Info.plist into the
/// binary's __TEXT segment; an executable built by SwiftPM has no bundle otherwise. It was
/// added for Core Spotlight, which fm-rag no longer uses. It stays because the signed binary
/// with the Private Cloud Compute entitlement has only been tested with it.
let embedInfoPlist: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "-sectcreate",
        "-Xlinker", "__TEXT",
        "-Xlinker", "__info_plist",
        "-Xlinker", "Support/Info.plist",
    ])
]

let package = Package(
    name: "fm-rag",
    // iOS is only for FMRagCore, which the iPhone app (AppStore/project.yml) links.
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "FMRagCore", targets: ["FMRagCore"]),
        .executable(name: "fm-rag", targets: ["FMRagCLI"]),
        .executable(name: "FMRagApp", targets: ["FMRagApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
    ],
    targets: [
        // Indexing, store, retrieval and answering. No UI, no command line.
        .target(
            name: "FMRagCore",
            path: "Sources/FMRagCore"
        ),
        // The `fm-rag` command-line tool.
        .executableTarget(
            name: "FMRagCLI",
            dependencies: [
                "FMRagCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/FMRagCLI",
            linkerSettings: embedInfoPlist
        ),
        // A SwiftUI window over the same core.
        .executableTarget(
            name: "FMRagApp",
            dependencies: ["FMRagCore"],
            path: "Sources/FMRagApp",
            linkerSettings: embedInfoPlist
        ),
        .testTarget(
            name: "FMRagCoreTests",
            dependencies: ["FMRagCore"],
            path: "Tests/FMRagCoreTests"
        ),
    ]
)
