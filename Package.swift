// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MicRelay",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MicRelay", targets: ["Relay"])],
    targets: [
        .executableTarget(name: "Relay"),
        .testTarget(name: "RelayTests", dependencies: ["Relay"])
    ]
)
