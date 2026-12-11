// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZuliKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v13),
    ],
    products: [
        .library(name: "ZuliKit", targets: ["ZuliKit"]),
    ],
    targets: [
        .target(name: "ZuliKit"),
        .testTarget(name: "ZuliKitTests", dependencies: ["ZuliKit"]),
    ]
)
