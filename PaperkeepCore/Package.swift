// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PaperkeepCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "PaperkeepCore",
            targets: ["PaperkeepCore"]
        ),
    ],
    targets: [
        .target(
            name: "PaperkeepCore",
            path: "Sources/PaperkeepCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "PaperkeepCoreTests",
            dependencies: ["PaperkeepCore"],
            path: "Tests/PaperkeepCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
