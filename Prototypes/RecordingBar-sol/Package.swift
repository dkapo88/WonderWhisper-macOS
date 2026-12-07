// swift-tools-version: 5.10

import PackageDescription

let package = Package(
  name: "RecordingBarSol",
  platforms: [.macOS("15.5")],
  products: [
    .library(name: "SolRecordingBar", targets: ["SolRecordingBar"]),
    .executable(name: "RecordingBarDemo", targets: ["RecordingBarDemo"])
  ],
  targets: [
    .target(name: "SolRecordingBar"),
    .executableTarget(name: "RecordingBarDemo", dependencies: ["SolRecordingBar"]),
    .testTarget(name: "SolRecordingBarTests", dependencies: ["SolRecordingBar"])
  ]
)
