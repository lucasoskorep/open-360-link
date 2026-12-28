// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Open360LinkMenuBar",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "Open360LinkKit", targets: ["Open360LinkKit"]),
        .library(name: "Open360LinkVideoEngine", targets: ["Open360LinkVideoEngine"]),
        .executable(name: "Open360LinkMenuBar", targets: ["Open360LinkMenuBar"]),
        .executable(name: "open-360-link-ab", targets: ["Open360LinkABCLI"]),
    ],
    targets: [
        .target(
            name: "Open360LinkKit",
            path: "Sources/Open360LinkKit"
        ),
        .target(
            name: "Open360LinkVideoEngine",
            path: "Sources/Open360LinkVideoEngine",
            resources: [
                .copy("Shaders/MetalVideoShaders.metal"),
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreML"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalFX"),
                .linkedFramework("MetalPerformanceShaders"),
                .linkedFramework("Vision"),
                .linkedFramework("Accelerate"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("WebKit"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "Open360LinkMenuBar",
            dependencies: ["Open360LinkKit", "Open360LinkVideoEngine"],
            path: "Sources/Open360LinkMenuBar"
        ),
        .executableTarget(
            name: "Open360LinkABCLI",
            dependencies: ["Open360LinkVideoEngine"],
            path: "Sources/Open360LinkABCLI"
        ),
        .testTarget(
            name: "Open360LinkKitTests",
            dependencies: ["Open360LinkKit", "Open360LinkVideoEngine", "Open360LinkMenuBar"],
            path: "Tests/Open360LinkKitTests"
        ),
        .testTarget(
            name: "Open360LinkVideoEngineTests",
            dependencies: ["Open360LinkVideoEngine"],
            path: "Tests/Open360LinkVideoEngineTests"
        ),
    ]
)
