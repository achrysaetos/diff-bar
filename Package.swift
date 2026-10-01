// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiffBar",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "DiffBar"),
        .testTarget(name: "DiffBarTests", dependencies: ["DiffBar"]),
    ]
)
