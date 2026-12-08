// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "fm-rag",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
    ],
    targets: [
        .executableTarget(
            name: "fm-rag",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/fm-rag",
            linkerSettings: [
                // Core Spotlight needs a bundle identifier. A CLI has no bundle,
                // so embed an Info.plist into the binary's __TEXT segment.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Support/Info.plist",
                ])
            ]
        ),
        .testTarget(
            name: "fm-ragTests",
            dependencies: ["fm-rag"],
            path: "Tests/fm-ragTests"
        ),
    ]
)
