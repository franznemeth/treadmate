// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Treadmate",
  platforms: [.macOS(.v15)],
  targets: [
    .target(name: "PadCore"),
    .executableTarget(
      name: "Treadmate", dependencies: ["PadCore"],
      swiftSettings: [.defaultIsolation(MainActor.self)]),
    .executableTarget(name: "padcheck", dependencies: ["PadCore"]),
  ]
)
