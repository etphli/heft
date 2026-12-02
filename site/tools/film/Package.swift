// swift-tools-version: 5.10
// Renders the two website films from the real HeftMap renderer and native app captures.
// Build in debug: the tool uses `@testable import HeftMap` to step camera animations
// on a fixed 30 fps clock instead of wall time.
import PackageDescription

let package = Package(
    name: "HeftFilm",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../../app/Heft/Metal")],
    targets: [
        .executableTarget(
            name: "heft-film",
            dependencies: [
                .product(name: "HeftMap", package: "Metal"),
                .product(name: "HeftMapFixtures", package: "Metal"),
            ],
            path: "Sources/HeftFilm"
        ),
    ]
)
