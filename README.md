<img src="assets/icon.svg" width="64" height="64" alt="">

# Heft

Heft is a local disk explorer for macOS 14 and later. The project pairs a Rust core with a native SwiftUI and Metal app through UniFFI. Apple Silicon is the primary target.

Heft reports allocated bytes. APFS clones and snapshots can make reclaim estimates larger than the space actually recovered. The app design limits cleanup to specific items you preview and explicitly confirm. Only known rules can identify cleanup candidates. Heft runs locally, with no telemetry or network access.

The native app is designed to run with Hardened Runtime outside App Sandbox. macOS may withhold protected directories until you grant Full Disk Access. Heft reports those directories as unreadable.

## Build from source

For the CLI, install stable Rust and the macOS Command Line Tools. Building the native app also requires full Xcode and its Swift toolchain.

```sh
cargo test --workspace
cargo run --release -p heft-cli -- top ~/Downloads -n 10
cargo run --release -p heft-cli -- scan ~/Downloads --json
```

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

The second command creates a disposable million-file tree and reports two successive scans, wall time, throughput, peak resident memory, and unreadable locations. Run it on a volume with space for the temporary files and filesystem metadata.

Measured on an Apple M1 running macOS 26.7.3, using release builds.

| Read-only workload | Wall time | Peak CLI memory |
| --- | ---: | ---: |
| Generated million-file tree, first scan | 4.76 s | 86.5 MiB |
| Same tree, repeat scan | 3.33 s | 81.1 MiB |
| Home folder, 1,521,165 entries including 1,283,334 files | 9.93 s | 159.2 MiB |

The home scan recorded 162 unreadable directories. A separate test laid out 20,000 files in 2.21 ms after indexing. That measurement covers tile geometry. Run it with `cargo test --release -p heft-core --test map_benchmark -- --ignored --nocapture`.

Licensed under MIT OR Apache-2.0.
