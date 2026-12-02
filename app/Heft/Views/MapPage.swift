import Foundation
#if !HEFT_FIXTURE
import HeftKit
#endif

enum MapLocation: Equatable, Sendable {
    case initial
    case folders
    case directory(id: UInt32, path: String, snapshot: UUID)

    init(_ node: NodeSummary?, snapshot: HeftSnapshot) {
        self = node.map { .directory(id: $0.id, path: $0.path, snapshot: snapshot.identity) } ?? .folders
    }

    func levels(in snapshot: HeftSnapshot) throws -> [NodeSummary] {
        switch self {
        case .initial: Array(snapshot.roots.prefix(1).filter(\.canBrowse))
        case .folders: []
        case let .directory(id, path, original):
            if original == snapshot.identity {
                try snapshot.lineage(id: id)
            } else {
                snapshot.directoryLineage(path: path)
            }
        }
    }
}

struct MapQuery: Equatable, Sendable {
    let snapshot: UUID
    let location: MapLocation
    let search: String
    let offset: UInt32
}

struct MapPage: Sendable {
    let query: MapQuery
    let levels: [NodeSummary]
    let rows: [NodeSummary]
    let canAdvance: Bool
    let totalMatches: UInt32?

    init(snapshot: HeftSnapshot, query requested: MapQuery, pageSize: UInt32) throws {
        levels = try requested.location.levels(in: snapshot)
        let location = MapLocation(levels.last, snapshot: snapshot)
        let offset = requested.location == location ? requested.offset : 0
        query = MapQuery(snapshot: requested.snapshot, location: location, search: requested.search, offset: offset)

        if !query.search.isEmpty {
            let results = snapshot.searchNamesPage(query.search, limit: pageSize, offset: offset)
            rows = results.nodes
            totalMatches = results.totalMatches
            canAdvance = Int(offset) + rows.count < Int(results.totalMatches)
            return
        }

        totalMatches = nil
        if let folder = levels.last {
            let children = try snapshot.children(nodeID: folder.id, limit: pageSize + 1, offset: offset)
            rows = Array(children.prefix(Int(pageSize)))
            canAdvance = children.count > pageSize
        } else {
            rows = snapshot.roots
            canAdvance = false
        }
    }
}

extension NodeSummary {
    var canBrowse: Bool { isDirectory && status == .complete && !isDataless }

    var scanStatusText: String? {
        switch status {
        case .complete: isDataless ? "In cloud (not downloaded)" : nil
        case .unreadablePrivacy: "Access denied"
        case .ioError: "I/O error"
        case .mountSkipped: "Mount skipped"
        case .duplicateDirectory: "Already scanned elsewhere"
        }
    }
}
