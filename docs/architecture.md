# How a folder reaches the disk map

Selecting **Scan** starts a cancellable Rust scan. Each worker enumerates a directory through macOS bulk attribute calls. The scanner records sizes, file identities and timestamps in an indexed tree. Repeated names share storage. Directory totals are computed after enumeration. Hard-linked files contribute their allocated bytes once within the scan. Symlinks are leaves. An unreadable directory stays visible with an incomplete total.

Swift holds a handle to the resulting snapshot. It requests children, search results, recommendations or layout buffers as the window needs them. Folder IDs belong to a particular snapshot. A refresh builds a replacement snapshot and reconciles inode accounting across refreshed and untouched branches.

The map assigns area by allocated bytes. The Rust layout groups small entries when their projected area or the box budget makes individual tiles impractical. Metal receives flat buffers containing geometry, category and node ID. Picking maps a visible box back to its node. The file list also exposes entries with zero allocated bytes, which have no area in the map.

Recommendations are evaluated once per snapshot on demand. Rules identify possible artifacts, then the engine gathers evidence from file metadata, local Git state and open-file checks. The map can display an index while these checks run. The CLI uses the same scanner and rules. Swift owns volume sampling, user interaction and native Trash operations.

## Source guide

| Concern | Starting point |
| --- | --- |
| Enumeration, aggregation and subtree refresh | [Scanner](../crates/heft-core/src/scan/mod.rs) |
| Tile geometry and height metrics | [Layout](../crates/heft-core/src/layout.rs) |
| Recommendation snapshot and revalidation | [Engine](../crates/heft-core/src/recommend.rs) |
| Built-in rules and user overrides | [Rule format](../rules/schema.md) |
| Swift-facing snapshot | [HeftClient](../app/HeftKit/Sources/HeftKit/HeftClient.swift) |
| GPU rendering and accessible input | [HeftMap](../app/Heft/Metal/API.md) |
| Trash, restore and empty operations | [TrashService](../app/Heft/Services/TrashService.swift) |
| Local history and cleanup ledger | [Ledger](../app/Heft/Services/Ledger.swift) |
