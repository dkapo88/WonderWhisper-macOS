// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RecordingBarNeon",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "RecordingBarNeon",
            targets: ["RecordingBarNeon"]
        ),
        .executable(
            name: "RecordingBarDemo",
            targets: ["RecordingBarDemo"]
        )
    ],
    targets: [
        .target(
            name: "RecordingBarNeon",
            path: "Sources/RecordingBarNeon",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText")
            ]
        ),
        .executableTarget(
            name: "RecordingBarDemo",
            dependencies: ["RecordingBarNeon"],
            path: "Sources/RecordingBarDemo",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("QuartzCore")
            ]
        ),
        .testTarget(
            name: "RecordingBarNeonTests",
            dependencies: ["RecordingBarNeon"],
            path: "Tests/RecordingBarNeonTests"
        )
    ]
)
