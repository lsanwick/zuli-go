// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZuliKitBLE",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ZuliKitBLE", targets: ["ZuliKitBLE"]),
    ],
    dependencies: [
        .package(path: "../ZuliKit"),
    ],
    targets: [
        .target(name: "ZuliKitBLE", dependencies: ["ZuliKit"]),
        .testTarget(name: "ZuliKitBLETests", dependencies: ["ZuliKitBLE"]),
    ]
)