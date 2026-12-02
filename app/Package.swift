// swift-tools-version: 5.10

import Foundation
import PackageDescription

let fixtureBuild = ProcessInfo.processInfo.environment["HEFT_FIXTURE_BUILD"] == "1"
let package = Package(
    name: "Heft",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Heft", targets: ["Heft"])],
    dependencies: fixtureBuild ? [] : [
        .package(path: "HeftKit"),
        .package(name: "HeftMap", path: "Heft/Metal")
    ],
    targets: [
        .executableTarget(
            name: "Heft",
            dependencies: fixtureBuild ? [] : [
                .product(name: "HeftKit", package: "HeftKit"),
                .product(name: "HeftMap", package: "HeftMap")
            ],
            path: "Heft",
            exclude: ["Metal"],
            swiftSettings: fixtureBuild ? [.define("HEFT_FIXTURE")] : [.define("HEFT_MAP")]
        ),
        .testTarget(name: "HeftTests", dependencies: ["Heft"], path: "HeftTests",
                    swiftSettings: fixtureBuild ? [.define("HEFT_FIXTURE")] : [])
    ]
)
