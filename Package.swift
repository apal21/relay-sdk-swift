// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RelaySDK",
    platforms: [.iOS(.v15)],
    products: [.library(name: "RelaySDK", targets: ["RelaySDK"]), .library(name: "RelayReplay", targets: ["RelayReplay"])],
    targets: [
        .target(name: "RelaySDK", resources: [.process("Resources")]),
        .target(name: "RelayReplay", dependencies: ["RelaySDK"], resources: [.process("Resources")]),
        .testTarget(name: "RelaySDKTests", dependencies: ["RelaySDK", "RelayReplay"])
    ]
)
