#if HEFT_FIXTURE
import Foundation

struct ScanProgress: Sendable {
    var filesSeen: UInt64
    var allocatedBytes: UInt64
    var currentPath: String
}

struct NodeSummary: Sendable {
    var id: UInt32
    var name: String
    var path: String
    var allocatedBytes: UInt64
    var fileCount: UInt64
    var isDirectory: Bool
    var status = ScanNodeStatus.complete
    var isUnreadable = false
    var isDataless = false
}

struct NameSearchPage: Sendable {
    let nodes: [NodeSummary]
    let totalMatches: UInt32
}

enum ScanNodeStatus: Sendable { case complete, unreadablePrivacy, ioError, mountSkipped, duplicateDirectory }

struct ScanCoverage: Sendable {
    var unreadablePrivacy: UInt64 = 0
    var ioErrors: UInt64 = 0
    var mountsSkipped: UInt64 = 0
    var dataless: UInt64 = 0
}

struct PathExplanation: Sendable {
    let reasons: [String]
}

enum RecommendationState: Sendable { case ready, needsExtraConfirm, locked }

struct Recommendation: Sendable {
    var id: UInt64
    var path: String
    var ruleID: String
    var category = "Development builds"
    var allocatedBytes: UInt64
    var reclaimEstimateBytes: UInt64 { allocatedBytes }
    var confidence = "High"
    var rebuildCost = "Minutes"
    var rebuildHint = "cargo build"
    var lastActivity: Int64 = 1_785_540_000
    var git = "Not a repo"
    var inUse = "No open files"
    var state = RecommendationState.ready
    var reasons = ["A nearby Cargo.toml identifies this build output."]
    var identity: PathIdentity
}

struct RuleSummary: Sendable {
    var id: String
    var name: String
    var category: String
    var confidence: String
    var matchCount: UInt64
    var allocatedBytes: UInt64
}

final class HeftScanControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

struct HeftSnapshot: Sendable {
    let identity = UUID()
    let roots: [NodeSummary]
    let ruleErrors: [String] = []
    let unreadableCount: UInt64 = 0
    let coverage = ScanCoverage()
    let nodes: [NodeSummary]
    let candidates: [Recommendation]
    let disabledRules: [String]
    let ignoredPaths: [String]
    let allowGenericBuilds: Bool

    func children(nodeID: UInt32, limit: UInt32, offset: UInt32) throws -> [NodeSummary] {
        let parent = try node(id: nodeID)
        return Array(nodes.filter { SafePath.parent(of: $0.path) == parent.path }
            .sorted { $0.allocatedBytes > $1.allocatedBytes }.dropFirst(Int(offset)).prefix(Int(limit)))
    }

    func node(id: UInt32) throws -> NodeSummary {
        guard let node = nodes.first(where: { $0.id == id }) else {
            throw OperationError("The directory is absent from the fixture.")
        }
        return node
    }

    func lineage(id: UInt32) throws -> [NodeSummary] {
        var current = try node(id: id)
        var levels = [current]
        while !roots.contains(where: { $0.id == current.id }),
              let parent = nodes.first(where: { $0.path == SafePath.parent(of: current.path) }) {
            levels.append(parent)
            current = parent
        }
        return levels.reversed()
    }

    func directoryLineage(path: String) -> [NodeSummary] {
        let directory = nodes.filter { $0.canBrowse && SafePath.within(path, $0.path) }
            .max { $0.path.count < $1.path.count }
        return directory.flatMap { try? lineage(id: $0.id) } ?? []
    }

    func explainNode(id: UInt32, disabledRules: [String], ignoredPaths: [String]) throws -> PathExplanation {
        let node = try node(id: id)
        if ignoredPaths.contains(where: { SafePath.within(node.path, $0) || SafePath.within($0, node.path) }) {
            return .init(reasons: ["This path is on the ignore list."])
        }
        let checked = try withRecommendationOptions(disabledRules: disabledRules, ignoredPaths: ignoredPaths,
                                                    allowGenericBuilds: allowGenericBuilds)
            .checkRecommendations(control: HeftScanControl())
        let match = checked.candidates.first { $0.path == node.path }
        return .init(reasons: match?.reasons ?? ["No enabled cleanup rule matches this path and its sentinels."])
    }

    func searchNames(_ query: String, limit: UInt32) throws -> [NodeSummary] {
        Array(matchingNames(query).prefix(Int(limit)))
    }

    func searchNamesPage(_ query: String, limit: UInt32, offset: UInt32) -> NameSearchPage {
        var rows: [NodeSummary] = []
        var totalMatches: UInt32 = 0
        for node in matchingNames(query) {
            if totalMatches >= offset, rows.count < Int(limit) {
                rows.append(node)
            }
            totalMatches += 1
        }
        return NameSearchPage(nodes: rows, totalMatches: totalMatches)
    }

    private func matchingNames(_ query: String) -> LazyFilterSequence<[NodeSummary]> {
        nodes.lazy.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    func topDirectories(limit: UInt32) throws -> [NodeSummary] {
        Array(nodes.filter(\.isDirectory).sorted { $0.allocatedBytes > $1.allocatedBytes }.prefix(Int(limit)))
    }

    func rules() throws -> [RuleSummary] {
        [
            ("rust-target", "Rust build output", "High"),
            ("chromium-style-build", "Chromium build output", "High"),
            ("js-framework-cache", "JavaScript framework cache", "High"),
            ("generic-build", "Unidentified build directory", "Low")
        ].map { id, name, confidence in
            let matches = candidates.filter { $0.ruleID == id }
            return .init(id: id, name: name, category: "Development builds", confidence: confidence,
                         matchCount: UInt64(matches.count), allocatedBytes: totalBytes(matches.map(\.allocatedBytes)))
        }
    }

    func recommendations() throws -> [Recommendation] { candidates }

    func withRecommendationOptions(
        disabledRules: [String], ignoredPaths: [String], allowGenericBuilds: Bool = false
    ) -> HeftSnapshot {
        .init(roots: roots, nodes: nodes, candidates: [], disabledRules: disabledRules,
              ignoredPaths: ignoredPaths, allowGenericBuilds: allowGenericBuilds)
    }

    func checkRecommendations(control: HeftScanControl) throws -> HeftSnapshot {
        try control.check()
        let manager = FileManager.default
        let candidates = try nodes.compactMap { node -> Recommendation? in
            try control.check()
            guard node.isDirectory, !ignoredPaths.contains(where: {
                SafePath.within(node.path, $0) || SafePath.within($0, node.path)
            }) else { return nil }
            let parent = SafePath.parent(of: node.path)
            switch node.name {
            case "target" where manager.fileExists(atPath: parent + "/Cargo.toml") &&
                !disabledRules.contains("rust-target"):
                return .init(id: UInt64(node.id), path: node.path, ruleID: "rust-target",
                             allocatedBytes: node.allocatedBytes, identity: try PathIdentity.read(node.path))
            case "build" where manager.fileExists(atPath: node.path + "/args.gn") &&
                !disabledRules.contains("chromium-style-build"):
                let locked = parent.hasSuffix("/browser-release")
                return .init(id: UInt64(node.id), path: node.path, ruleID: "chromium-style-build",
                             allocatedBytes: node.allocatedBytes, rebuildCost: "Hours",
                             rebuildHint: "ninja -C build", git: locked ? "Tracked files" : "Clean",
                             state: locked ? .locked : .needsExtraConfirm,
                             reasons: [locked ? "This build folder contains tracked files."
                                       : "args.gn identifies Chromium build output. Rebuilding can take hours."],
                             identity: try PathIdentity.read(node.path))
            case "build", "out":
                guard !disabledRules.contains("generic-build") else { return nil }
                return .init(id: UInt64(node.id), path: node.path, ruleID: "generic-build",
                             allocatedBytes: node.allocatedBytes, confidence: "Low", rebuildCost: "Manual",
                             rebuildHint: "Verify that every file can be regenerated.",
                             state: allowGenericBuilds ? .needsExtraConfirm : .locked,
                             reasons: [allowGenericBuilds ? "These files may be irreplaceable."
                                       : "Unidentified build folders are view-only by default."],
                             identity: try PathIdentity.read(node.path))
            default: return nil
            }
        }.sorted { $0.allocatedBytes > $1.allocatedBytes }
        return .init(roots: roots, nodes: nodes, candidates: candidates,
                     disabledRules: disabledRules, ignoredPaths: ignoredPaths, allowGenericBuilds: allowGenericBuilds)
    }

    func revalidate(id: UInt64, extraConfirmed: Bool) throws {
        guard let item = candidates.first(where: { $0.id == id }), item.state != .locked,
              item.state != .needsExtraConfirm || extraConfirmed,
              try PathIdentity.read(item.path) == item.identity else {
            throw OperationError("The fixture item changed since preview.")
        }
        if item.ruleID == "generic-build" { return }
        let parent = URL(fileURLWithPath: SafePath.parent(of: item.path))
        let marker = item.ruleID == "rust-target" ? parent.appendingPathComponent("Cargo.toml")
            : URL(fileURLWithPath: item.path).appendingPathComponent("args.gn")
        guard FileManager.default.fileExists(atPath: marker.path) else {
            throw OperationError("The fixture's rule evidence changed.")
        }
    }

    func rescan(paths: [String], control: HeftScanControl) throws -> HeftSnapshot {
        try HeftClient.scan(roots: roots.map(\.path), disabledRules: disabledRules,
                            ignoredPaths: ignoredPaths, control: control) { _ in }
            .withRecommendationOptions(disabledRules: disabledRules, ignoredPaths: ignoredPaths,
                                       allowGenericBuilds: allowGenericBuilds)
    }
}

enum HeftClient {
    static func scan(
        roots: [String], disabledRules: [String], ignoredPaths: [String],
        control: HeftScanControl, progress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> HeftSnapshot {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileAllocatedSizeKey]
        var nodes: [NodeSummary] = []
        func read(_ url: URL, path: String) throws -> NodeSummary {
            try control.check()
            let values = try url.resourceValues(forKeys: keys)
            let directory = values.isDirectory == true && values.isSymbolicLink != true
            let descendants = directory ? try manager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Array(keys)).map { child in
                    try read(child, path: (path as NSString).appendingPathComponent(child.lastPathComponent))
                } : []
            let bytes = directory ? totalBytes(descendants.map(\.allocatedBytes))
                : UInt64(clamping: values.isSymbolicLink == true ? 0 : values.fileAllocatedSize ?? 0)
            let count = directory ? totalBytes(descendants.map(\.fileCount)) : 1
            let row = NodeSummary(id: UInt32(nodes.count), name: url.lastPathComponent, path: path,
                                  allocatedBytes: bytes, fileCount: count, isDirectory: directory)
            nodes.append(row)
            progress(.init(filesSeen: UInt64(nodes.count), allocatedBytes: bytes, currentPath: url.path))
            return row
        }
        let rootNodes = try roots.map { root in
            let path = try SafePath.resolvingExisting(root)
            return try read(URL(fileURLWithPath: path), path: path)
        }
        return .init(roots: rootNodes, nodes: nodes, candidates: [],
                     disabledRules: disabledRules, ignoredPaths: ignoredPaths, allowGenericBuilds: false)
    }
}

struct FixtureWorkspace {
    let location: URL
    let root: URL
    let trash: URL

    static func create() throws -> Self {
        let temporary = try SafePath.resolvingExisting(FileManager.default.temporaryDirectory.path)
        let location = URL(fileURLWithPath: temporary, isDirectory: true)
            .appendingPathComponent("Heft-Fixture-" + UUID().uuidString, isDirectory: true)
        let root = location.appendingPathComponent("Workspace", isDirectory: true)
        let trash = location.appendingPathComponent("Test Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        for (project, marker, artifact, bytes) in [
            ("indexer", "Cargo.toml", "target", 524_288),
            ("browser-debug", "build/args.gn", "build", 1_048_576),
            ("browser-release", "build/args.gn", "build", 262_144)
        ] {
            let projectURL = root.appendingPathComponent(project)
            let artifactURL = projectURL.appendingPathComponent(artifact)
            try FileManager.default.createDirectory(at: artifactURL, withIntermediateDirectories: true)
            try "Fixture evidence\n".write(to: projectURL.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try Data(repeating: 0x5d, count: bytes).write(to: artifactURL.appendingPathComponent("fixture.o"))
        }
        return .init(location: location, root: root, trash: trash)
    }
}
#endif
