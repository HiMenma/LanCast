// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LanCastCore",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "LanCastCore", targets: ["LanCastCore"])
    ],
    targets: [
        .target(name: "LanCastCore", path: "Sources/LanCastCore"),
        .testTarget(
            name: "LanCastCoreTests",
            dependencies: ["LanCastCore"],
            path: "Tests/LanCastCoreTests",
            resources: [.copy("Fixtures")]
        )
    ]
)
