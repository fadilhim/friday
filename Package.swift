// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "F.R.I.D.A.Y",
  platforms: [.macOS(.v13)],
  targets: [
    .target(name: "FridayCore", path: "Sources/FridayCore"),
    .executableTarget(
      name: "F.R.I.D.A.Y",
      dependencies: ["FridayCore"],
      path: "Sources/F.R.I.D.A.Y"
    ),
    .testTarget(
      name: "FridayCoreTests",
      dependencies: ["FridayCore"],
      path: "Tests/FridayCoreTests"
    ),
  ]
)
