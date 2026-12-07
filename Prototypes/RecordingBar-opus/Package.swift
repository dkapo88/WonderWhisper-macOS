// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "RecordingBar",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "RecordingBar", targets: ["RecordingBar"]),
    .executable(name: "RecordingBarDemo", targets: ["RecordingBarDemo"])
  ],
  targets: [
    .target(name: "RecordingBar", swiftSettings: [.swiftLanguageMode(.v5)]),
    .executableTarget(name: "RecordingBarDemo", dependencies: ["RecordingBar"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "RecordingBarTests", dependencies: ["RecordingBar"])
  ]
)
