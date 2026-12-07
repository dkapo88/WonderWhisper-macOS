// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "RecordingBar",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "RecordingBar", targets: ["RecordingBar"]),
    .executable(name: "RecordingBarDemo", targets: ["RecordingBarDemo"])
  ],
  targets: [
    .target(name: "RecordingBar"),
    .executableTarget(name: "RecordingBarDemo", dependencies: ["RecordingBar"]),
    .testTarget(name: "RecordingBarTests", dependencies: ["RecordingBar"])
  ]
)
