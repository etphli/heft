// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HeftKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "HeftKit", targets: ["HeftKit"])],
    targets: [
        .binaryTarget(name: "HeftCoreFFI", path: "HeftCoreFFI.xcframework"),
        .target(name: "HeftKit", dependencies: ["HeftCoreFFI"]),
        .testTarget(name: "HeftKitTests", dependencies: ["HeftKit"]),
    ]
)
