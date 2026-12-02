<img src="assets/icon.svg" width="64" height="64" alt="">

# Heft

Heft is a local disk explorer for Apple Silicon Macs running macOS 14 or later. Open a folder in the 3D map, switch to a flat treemap or list, and inspect the files behind its size.

[Download Heft](https://github.com/etphli/heft/releases/latest) · [Watch the two product films](https://etphli.github.io/heft/) · [Installation guide](docs/install.md)

[![Heft’s 3D map of a synthetic workspace](site/media/map-exploration.jpg)](https://etphli.github.io/heft/#map)

Heft reports allocated bytes. APFS clones and snapshots can make reclaim estimates larger than the space actually recovered. Cleanup shows why each item matched, its rebuild cost and whether the safety checks passed. Preview the paths before moving them to Trash. History lets you restore them or empty individual items after a fresh check. Heft measures the volume’s free-space change after each restore or empty. It runs locally, with no telemetry or network access.

The native app is designed to run with Hardened Runtime outside App Sandbox. macOS may withhold protected directories until you grant Full Disk Access. Heft reports those directories as unreadable.

Read about [cleanup and undo](docs/cleanup.md), [how the scanner and map work](docs/architecture.md), and [how to write a rule](rules/schema.md).

## Build from source

For the CLI, install stable Rust and the macOS Command Line Tools. Building the native app also requires full Xcode and its Swift toolchain.

```sh
cargo test --workspace
cargo run --release -p heft-cli -- top ~/Downloads -n 10
cargo run --release -p heft-cli -- scan ~/Downloads --json
cargo run --release -p heft-cli -- recommend ~/Projects --json
cargo run --release -p heft-cli -- explain ~/Projects/example/target --json
```

For an interactive Xcode build, run `scripts/build-core.sh`, open [Heft.xcodeproj](app/Heft.xcodeproj), and select the shared Heft scheme on My Mac. The project is generated from [project.yml](app/project.yml) with XcodeGen.

To build the app and a checksummed disk image on Apple Silicon, run the packaging script from the repository root.

```sh
scripts/package-macos.sh
scripts/check-image.sh dist/Heft-0.1.0-arm64.dmg
```

The packaging script generates Swift bindings from the Rust library, links the native executable, assembles its resources, verifies the signature, and checks the disk image. For installation and Gatekeeper details, see the [installation guide](docs/install.md).

## Measuring a scan

```sh
scripts/benchmark-scan.sh ~/Downloads
scripts/benchmark-scan.sh --million
```

The second command creates a disposable million-file tree and reports wall time, throughput, peak resident memory, and unreadable directory counts for two scans. The generator stops if the volume has less than 384 MiB free.

The scanner fixture compares allocated bytes with `du -ks`, allowing less than 1 KiB for output rounding. If `du` reports a path-length error, the test adds the known 4 KiB allocated by the file beyond its path limit.

Measured on an Apple M1 running macOS 26.7.3, using release builds.

| Read-only workload | Wall time | Peak CLI memory | Files per scan second |
| --- | ---: | ---: | ---: |
| Generated million-file tree, first scan | 4.76 s | 86.5 MiB | 325,860 |
| Same tree, repeat scan | 3.33 s | 81.1 MiB | 304,100 |
| Home folder, initial scanner, 1.28 million files | 9.93 s | 159.2 MiB | 134,701 |
| Home folder, with inode tracking for subtree refresh, 1.29 million files | 20.95 s | 101.3 MiB | 63,172 |

Both home runs recorded 162 unreadable directories. The local million-file measurements predate inode tracking. On a hosted Apple Silicon macOS runner, the current scanner indexed 1,000,117 files in 5.24 s on the first pass (107.5 MiB peak RSS) and 4.76 s on the second (107.6 MiB). Both passes reported the fixture’s one unreadable directory. [Hosted benchmark](https://github.com/etphli/heft/actions/runs/46984203099). A separate test laid out 20,000 files in 2.21 ms after indexing. That measurement covers tile geometry. Run it with `cargo test --release -p heft-core --test map_benchmark -- --ignored --nocapture`.

The release app with a 1,276,298-file home index showed **152.8 MiB median RSS** across ten one-second samples on the M1, ranging from 99.0 to 193.0 MiB. The disk image contained a 5.3 MiB app. The Metal renderer drew 20,000 boxes at 2560 × 1600 with 4× antialiasing in 2.72 ms median GPU time, with a 2.79 ms 95th percentile. These timings measure offscreen rendering.

The menu-only measurement used a smaller synthetic workspace in a debug build. After the window closed, RSS settled to 27.2 MiB at 147 seconds. CPU usage averaged 1.47% of one core over a 15-second interval.

Licensed under MIT OR Apache-2.0.
