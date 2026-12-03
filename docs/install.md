# Install Heft

The disk image targets Apple Silicon Macs running macOS 14 or later.

1. Download the `.dmg` and its matching `.sha256` file from the same [GitHub release](https://github.com/etphli/heft/releases).
2. Open Terminal in the download folder and run `shasum -a 256 -c Heft-0.2.0-arm64.dmg.sha256` for version 0.2.0. The result should end in `OK`.
3. Open the disk image, drag Heft into Applications, and eject the image.
4. Launch Heft. The app uses an ad-hoc signature and lacks Apple notarization. If macOS asks for approval, review the publisher and checksum before using the per-app approval in System Settings → Privacy & Security. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

Heft can scan folders that macOS allows it to read. To include protected locations, add Heft in System Settings → Privacy & Security → Full Disk Access, reopen the app, and scan again.

## First scan

Open **Heft → Settings** to choose the folders to include, then select **Scan Folders**. The map appears as soon as indexing finishes. Cleanup suggestions appear after Heft checks the matching rules, Git state and open files. Select a folder in the map or use the list to inspect its allocated size.

## Homebrew

Version 0.2.0 ships as a disk image. A future Homebrew cask can point to a versioned GitHub release and pin its SHA-256 checksum once Developer ID signing and notarization are in place.
