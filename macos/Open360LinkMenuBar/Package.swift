// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Open360LinkMenuBar",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "Open360LinkKit", targets: ["Open360LinkKit"]),
        .executable(name: "Open360LinkMenuBar", targets: ["Open360LinkMenuBar"]),
    ],
    targets: [
        .target(
            name: "Open360LinkKit",
            path: "Sources/Open360LinkKit"
        ),
        .executableTarget(
            name: "Open360LinkMenuBar",
            dependencies: ["Open360LinkKit"],
            path: "Sources/Open360LinkMenuBar"
        ),
        .testTarget(
            name: "Open360LinkKitTests",
            dependencies: ["Open360LinkKit"],
            path: "Tests/Open360LinkKitTests"
        ),
    ]
)
