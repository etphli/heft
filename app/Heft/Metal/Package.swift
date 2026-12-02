// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HeftMap",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "HeftMap", targets: ["HeftMap"]),
        .library(name: "HeftMapFixtures", targets: ["HeftMapFixtures"]),
        .executable(name: "heft-map-demo", targets: ["HeftMapDemo"]),
    ],
    targets: [
        .target(
            name: "HeftMap",
            resources: [.copy("Shaders/HeftMap.metal")]
        ),
        .target(name: "HeftMapFixtures", dependencies: ["HeftMap"]),
        .executableTarget(name: "HeftMapDemo", dependencies: ["HeftMap", "HeftMapFixtures"]),
        .testTarget(
            name: "HeftMapTests",
            dependencies: ["HeftMap", "HeftMapFixtures"],
            exclude: ["Snapshots"]  // reference PNGs, read via #filePath
        ),
    ]
)
