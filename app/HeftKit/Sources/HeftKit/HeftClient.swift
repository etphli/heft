import Foundation

extension BridgeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .Cancelled(message), let .Failure(message): message
        }
    }
}

extension Recommendation {
    public var ruleID: String { ruleId }
}

extension LayoutBuffer {
    public var nodeIDs: Data { nodeIds }
}

public final class HeftScanControl: Sendable {
    fileprivate let native = RustScanControl()

    public init() {}

    public func cancel() {
        native.cancel()
    }
}

public final class HeftSnapshot: Sendable {
    private let native: RustSnapshot

    fileprivate init(_ native: RustSnapshot) {
        self.native = native
    }

    public var roots: [NodeSummary] { native.roots() }
    public var unreadableCount: UInt64 { native.unreadableCount() }
    public var ruleErrors: [String] { native.ruleErrors() }

    public func children(nodeID: UInt32, limit: UInt32, offset: UInt32) throws -> [NodeSummary] {
        try native.children(nodeId: nodeID, limit: limit, offset: offset)
    }

    public func node(id: UInt32) throws -> NodeSummary {
        try native.node(id: id)
    }

    public func searchNames(_ query: String, limit: UInt32) throws -> [NodeSummary] {
        try native.searchNames(query: query, limit: limit)
    }

    public func topDirectories(limit: UInt32) throws -> [NodeSummary] {
        try native.topDirectories(limit: limit)
    }

    public func rules() throws -> [RuleSummary] {
        try native.rules()
    }

    public func recommendations() throws -> [Recommendation] {
        try native.recommendations()
    }

    public func revalidate(id: UInt64, extraConfirmed: Bool) throws {
        try native.revalidate(id: id, extraConfirmed: extraConfirmed)
    }

    public func layout(
        nodeID: UInt32, width: Float, height: Float, maxBoxes: UInt32, minimumPixelArea: Float,
        heightMetric: String = "age", growth: [String: UInt64] = [:]
    ) throws -> LayoutBuffer {
        try native.layout(
            nodeId: nodeID, width: width, height: height,
            maxBoxes: maxBoxes, minimumPixelArea: minimumPixelArea, heightMetric: heightMetric, growth: growth
        )
    }

    public func rescan(paths: [String], control: HeftScanControl) throws -> HeftSnapshot {
        do {
            return try HeftSnapshot(native.rescan(paths: paths, control: control.native))
        } catch BridgeError.Cancelled {
            throw CancellationError()
        }
    }
}

public enum HeftClient {
    public static func scan(
        roots: [String],
        disabledRules: [String],
        ignoredPaths: [String],
        control: HeftScanControl,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> HeftSnapshot {
        do {
            return try HeftSnapshot(
                rustScan(
                    roots: roots, disabledRules: disabledRules, ignoredPaths: ignoredPaths,
                    control: control.native, progress: ProgressObserver(reportProgress: progress)
                )
            )
        } catch BridgeError.Cancelled {
            throw CancellationError()
        }
    }
}

private final class ProgressObserver: RustProgress {
    let reportProgress: @Sendable (ScanProgress) -> Void

    init(reportProgress: @escaping @Sendable (ScanProgress) -> Void) {
        self.reportProgress = reportProgress
    }

    func report(progress: ScanProgress) {
        reportProgress(progress)
    }
}
