# HeftKit interface for the macOS app

HeftKit is the local Swift package used by the macOS app. The bridge exposes the following Swift-facing API. Types received from the core are value types and `Sendable`. The app calls synchronous bridge functions on its serial background actor. Core failures throw. An unimplemented safety check must throw or return a denial.

```swift
public struct ScanProgress: Sendable {
    public let filesSeen: UInt64
    public let allocatedBytes: UInt64
    public let currentPath: String
}
public struct NodeSummary: Sendable {
    public let id: UInt32
    public let name: String
    public let path: String
    public let allocatedBytes: UInt64
    public let fileCount: UInt64
    public let isDirectory: Bool
    public let status: ScanNodeStatus
    public let isUnreadable: Bool
    public let isDataless: Bool
}
public enum ScanNodeStatus: Sendable { case complete, unreadablePrivacy, ioError, mountSkipped, duplicateDirectory }
public struct ScanCoverage: Sendable {
    public let unreadablePrivacy: UInt64
    public let ioErrors: UInt64
    public let mountsSkipped: UInt64
    public let dataless: UInt64
}
public struct PathExplanation: Sendable {
    public let matchedRuleID: String?
    public let reasons: [String]
}
public struct FileIdentity: Sendable, Equatable {
    public let device: UInt64
    public let inode: UInt64
}
public enum RecommendationState: Sendable { case ready, needsExtraConfirm, locked }
public struct Recommendation: Sendable {
    public let id: UInt64
    public let path: String
    public let ruleID: String
    public let category: String
    public let allocatedBytes: UInt64
    public let reclaimEstimateBytes: UInt64
    public let confidence: String
    public let rebuildCost: String
    public let rebuildHint: String
    public let lastActivity: Int64   // Unix seconds
    public let git: String
    public let inUse: String
    public let score: Double
    public let state: RecommendationState
    public let reasons: [String]
    public let identity: FileIdentity
}
public struct RuleSummary: Sendable {
    public let id: String
    public let name: String
    public let category: String
    public let confidence: String
    public let matchCount: UInt64
    public let allocatedBytes: UInt64
}
public struct LayoutBuffer: Sendable {
    public let geometry: Data // 5 little-endian Float32 values per box: x, y, width, depth, height
    public let colors: Data   // 1 little-endian UInt32 category index per box
    public let nodeIDs: Data  // 1 little-endian UInt32 node ID per box, UInt32.max means “other”
}
public final class HeftScanControl: Sendable {
    public init()
    public func cancel()
}
public final class HeftSnapshot: Sendable {
    public let identity: UUID
    public var roots: [NodeSummary] { get }
    public var unreadableCount: UInt64 { get }
    public var coverage: ScanCoverage { get }
    public var ruleErrors: [String] { get }
    public func children(nodeID: UInt32, limit: UInt32, offset: UInt32) throws -> [NodeSummary]
    public func node(id: UInt32) throws -> NodeSummary
    public func lineage(id: UInt32) throws -> [NodeSummary]
    public func directoryLineage(path: String) -> [NodeSummary]
    public func explainNode(id: UInt32, disabledRules: [String], ignoredPaths: [String]) throws -> PathExplanation
    public func searchNames(_ query: String, limit: UInt32) throws -> [NodeSummary]
    public func topDirectories(limit: UInt32) throws -> [NodeSummary]
    public func rules() throws -> [RuleSummary]
    public func recommendations() throws -> [Recommendation]
    public func revalidate(id: UInt64, extraConfirmed: Bool) throws
    public func layout(nodeID: UInt32, width: Float, height: Float, maxBoxes: UInt32,
                       minimumPixelArea: Float) throws -> LayoutBuffer
    public func rescan(paths: [String], control: HeftScanControl) throws -> HeftSnapshot
}
public enum HeftClient {
    public static func scan(roots: [String], disabledRules: [String], ignoredPaths: [String],
                            control: HeftScanControl,
                            progress: @escaping @Sendable (ScanProgress) -> Void) throws -> HeftSnapshot
}
```

A snapshot owns the scan and recommendation generation. IDs are valid only for that snapshot. The UI discards a pending preview when the snapshot or rule settings change. `revalidate` compares the candidate against the original recommendation, including rule, device/inode, git state, in-use evidence, and eligibility. Extra confirmation can unlock only a candidate that originally required it. A successful call authorizes no filesystem write by itself.

`lineage` returns the root through the given node, inclusive. `directoryLineage` resolves a display path inside a replacement snapshot and returns the nearest browsable ancestor if the folder is unavailable. It returns an empty chain if there is no browsable ancestor. `explainNode` reads current rule evidence for one scanned entry. It accepts view-only files and applies the supplied rule toggles and ignore list without moving files.

The app owns native volume statistics, application settings, Trash and restore, and SQLite persistence for ledger, volume samples, and directory snapshots. It obtains top directories with a bounded core query. The app calls `rescan` only for watched paths under scanned roots. An unsupported incremental API throws, so the existing snapshot stays visible with a rescan message.

The renderer can consume the layout buffer independently of the app. The app owns focus, breadcrumbs, list fallback, search, and opening a highlighted recommendation. Confirm the renderer initializer and its target location with the renderer worker before wiring the canvas.
