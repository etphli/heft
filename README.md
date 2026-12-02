<img src="assets/icon.svg" width="64" height="64" alt="">

# Heft

Heft is a local disk explorer for macOS 14 and later. The project pairs a Rust core with a native SwiftUI and Metal app through UniFFI. Apple Silicon is the primary target.

Heft reports allocated bytes. APFS clones and snapshots can make reclaim estimates larger than the space actually recovered. The app design limits cleanup to specific items you preview and explicitly confirm. Only known rules can identify cleanup candidates. Heft runs locally, with no telemetry or network access.

The native app is designed to run with Hardened Runtime outside App Sandbox. macOS may withhold protected directories until you grant Full Disk Access. Heft reports those directories as unreadable.

## Build from source

Use a stable Rust toolchain and the macOS Command Line Tools or Xcode.

```sh
cargo test --workspace
cargo run -p heft-cli -- --version
```

Licensed under MIT OR Apache-2.0.
