// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "HubCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "HubCore", targets: ["HubCore"])],
    targets: [
        .target(name: "HubCore"),
        .testTarget(name: "HubCoreTests", dependencies: ["HubCore"])
    ]
)
