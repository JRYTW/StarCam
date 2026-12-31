// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "StarCore",
  platforms: [.iOS(.v17), .macOS(.v13)],
  products: [.library(name: "StarCore", targets: ["StarCore"])],
  targets: [
    // The detector runs once a second during a capture; without -O a debug build could not keep up.
    .target(name: "StarCore", swiftSettings: [.unsafeFlags(["-O"], .when(platforms: [.windows, .linux]))]),
    .executableTarget(name: "StarSim", dependencies: ["StarCore"]),
    .testTarget(name: "StarCoreTests", dependencies: ["StarCore"]),
  ],
  swiftLanguageVersions: [.v5]
)
