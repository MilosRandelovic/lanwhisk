// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "LanWhisk", platforms: [.macOS(.v14)],
  products: [
    .executable(name: "LanWhisk", targets: ["LanWhisk"]),
    // The maintenance commands: vendor registry refresh, and provisioned-build and release-build verification.
    .executable(name: "lanwhisk-tool", targets: ["LanWhiskTool"]),
    // Library products exist for the XcodeGen project behind `make app-signed`, which links them.
    .library(name: "LanWhiskCore", targets: ["LanWhiskCore"]), .library(name: "LanWhiskSystem", targets: ["LanWhiskSystem"]),
    .library(name: "LanWhiskApplication", targets: ["LanWhiskApplication"]),
  ],
  targets: [
    .target(name: "LanWhiskCore", resources: [.process("Resources")]), .target(name: "LanWhiskSystem", dependencies: ["LanWhiskCore"]),
    .target(name: "LanWhiskApplication", dependencies: ["LanWhiskCore", "LanWhiskSystem"]), .target(name: "LanWhiskTooling"),
    .executableTarget(name: "LanWhisk", dependencies: ["LanWhiskCore", "LanWhiskSystem", "LanWhiskApplication"]),
    .executableTarget(name: "LanWhiskTool", dependencies: ["LanWhiskTooling", "LanWhiskSystem"]),
    .testTarget(name: "LanWhiskTests", dependencies: ["LanWhiskCore", "LanWhiskSystem", "LanWhiskApplication", "LanWhiskTooling"]),
  ])
