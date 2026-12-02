# Install Heft

The disk image targets Apple Silicon Macs running macOS 14 or later.

1. Download the `.dmg` and its matching `.sha256` file from the same [GitHub release](https://github.com/etphli/heft/releases).
2. Open Terminal in the download folder and run `shasum -a 256 -c Heft-0.1.0-arm64.dmg.sha256` for version 0.1.0. The result should end in `OK`.
3. Open the disk image, drag Heft into Applications, and eject the image.
4. Launch Heft. The app uses an ad-hoc signature and lacks Apple notarization. If macOS asks for approval, review the publisher and checksum before using the per-app approval in System Settings → Privacy & Security. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

Heft can scan folders that macOS allows it to read. To include protected locations, add Heft in System Settings → Privacy & Security → Full Disk Access, reopen the app, and scan again.
