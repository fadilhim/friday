// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "friday",
  platforms: [.macOS(.v13)],
  targets: [
    .target(name: "FridayCore"),
    .executableTarget(name: "friday", dependencies: ["FridayCore"]),
    .testTarget(name: "FridayCoreTests", dependencies: ["FridayCore"]),
  ]
)
