import Foundation
import XCTest
@testable import Heft
#if !HEFT_FIXTURE
import HeftKit
#endif

final class MapBrowserTests: XCTestCase {
    func testNameSearchPagesAcrossAllMatches() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let folder = try makeDirectory("nested", in: fixture)
        for index in 0..<101 {
            try Data().write(to: folder.appendingPathComponent("match-\(index).txt"))
        }
        try Data().write(to: folder.appendingPathComponent("other.txt"))

        let snapshot = try scan([fixture])
        let first = try page(snapshot, at: .initial, search: "MATCH-")
        let second = try page(snapshot, at: first.query.location, search: "MATCH-", offset: 100)
        XCTAssertEqual(first.rows.count, 100)
        XCTAssertTrue(first.canAdvance)
        XCTAssertEqual(first.totalMatches, 101)
        XCTAssertEqual(first.rows.map(\.id), try snapshot.searchNames("MATCH-", limit: 100).map(\.id))
        XCTAssertEqual(second.query.offset, 100)
        XCTAssertEqual(second.rows.count, 1)
        XCTAssertFalse(second.canAdvance)
        XCTAssertEqual(second.totalMatches, 101)
        XCTAssertEqual(Set((first.rows + second.rows).map(\.id)).count, 101)

        let previous = try page(snapshot, at: second.query.location, search: "MATCH-")
        XCTAssertEqual(previous.rows.map(\.id), first.rows.map(\.id))
        let last = try XCTUnwrap(second.rows.first)
        XCTAssertEqual(try snapshot.lineage(id: last.id).map(\.name), [fixture.lastPathComponent, "nested", last.name])

        let noMatches = try page(snapshot, at: first.query.location, search: "missing")
        XCTAssertTrue(noMatches.rows.isEmpty)
        XCTAssertEqual(noMatches.totalMatches, 0)
        XCTAssertFalse(noMatches.canAdvance)
    }

    func testDeepSearchOpensRealAncestorsAndListChildren() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let first = try makeDirectory("first", in: fixture)
        let second = try makeDirectory("second", in: fixture)
        let deep = try makeDirectory("outer/middle/leaf", in: second)
        try Data("fixture".utf8).write(to: deep.appendingPathComponent("note.txt"))

        let snapshot = try scan([first, second])
        let initial = try page(snapshot, at: .initial)
        XCTAssertEqual(initial.levels.map(\.name), ["first"])
        let search = try page(snapshot, at: initial.query.location, search: "leaf")
        let result = try XCTUnwrap(search.rows.first)
        XCTAssertEqual(result.path, try SafePath.resolvingExisting(deep.path))
        let opened = try page(snapshot, at: MapLocation(result, snapshot: snapshot))
        XCTAssertEqual(opened.levels.map(\.name), ["second", "outer", "middle", "leaf"])
        XCTAssertEqual(opened.rows.map(\.name), ["note.txt"])

        let up = try page(snapshot, at: MapLocation(opened.levels.dropLast().last, snapshot: snapshot))
        XCTAssertEqual(up.levels.map(\.name), ["second", "outer", "middle"])
        XCTAssertEqual(up.rows.map(\.name), ["leaf"])
        let roots = try page(snapshot, at: .folders)
        XCTAssertTrue(roots.levels.isEmpty)
        XCTAssertEqual(roots.rows.map(\.name), ["first", "second"])
    }

    func testReplacementSnapshotRetainsPathAndFallsBackToParent() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = try makeDirectory("root", in: fixture)
        let deep = try makeDirectory("outer/middle/leaf", in: root)
        let deepPath = try SafePath.resolvingExisting(deep.path)
        let original = try scan([root])
        let leaf = try XCTUnwrap(original.searchNames("leaf", limit: 1).first)
        let location = MapLocation(leaf, snapshot: original)

        let added = deep.appendingPathComponent("added.txt")
        try Data("fixture".utf8).write(to: added)
        let refreshed = try original.rescan(paths: [added.path], control: HeftScanControl())
        let restored = try page(refreshed, at: location, offset: 100)
        XCTAssertEqual(restored.levels.last?.path, deepPath)
        XCTAssertEqual(restored.query.offset, 0)
        XCTAssertEqual(restored.rows.map(\.name), ["added.txt"])

        try FileManager.default.removeItem(at: deep)
        let replacement = try refreshed.rescan(paths: [deep.path], control: HeftScanControl())
        let fallback = try page(replacement, at: restored.query.location)
        XCTAssertEqual(fallback.levels.map(\.name), ["root", "outer", "middle"])
        XCTAssertTrue(fallback.rows.isEmpty)

        _ = try makeDirectory("outer/middle/leaf", in: root)
        let recreated = try replacement.rescan(paths: [deep.path], control: HeftScanControl())
        XCTAssertEqual(try page(recreated, at: fallback.query.location).levels.last?.name, "middle")

        let other = try makeDirectory("other", in: fixture)
        let otherScan = try scan([other])
        let roots = try page(otherScan, at: restored.query.location)
        XCTAssertEqual(roots.query.location, .folders)
        XCTAssertEqual(roots.rows.map(\.name), ["other"])
    }

    func testCoverageLabelsDistinguishUnavailableNodes() {
        let labels: [(ScanNodeStatus, Bool, String?)] = [
            (.complete, false, nil),
            (.complete, true, "In cloud (not downloaded)"),
            (.unreadablePrivacy, false, "Access denied"),
            (.ioError, false, "I/O error"),
            (.mountSkipped, false, "Mount skipped"),
            (.duplicateDirectory, false, "Already scanned elsewhere")
        ]
        for (status, dataless, label) in labels {
            let node = NodeSummary(id: 1, name: "fixture", path: "/fixture", allocatedBytes: 0,
                                   fileCount: 0, isDirectory: true, status: status,
                                   isUnreadable: status == .unreadablePrivacy || status == .ioError,
                                   isDataless: dataless)
            XCTAssertEqual(node.scanStatusText, label)
            XCTAssertEqual(node.canBrowse, label == nil)
        }
    }

    private func page(
        _ snapshot: HeftSnapshot, at location: MapLocation, search: String = "", offset: UInt32 = 0
    ) throws -> MapPage {
        try MapPage(snapshot: snapshot,
                    query: MapQuery(snapshot: snapshot.identity, location: location, search: search, offset: offset),
                    pageSize: 100)
    }

    private func scan(_ roots: [URL]) throws -> HeftSnapshot {
        try HeftClient.scan(roots: roots.map(\.path), disabledRules: [], ignoredPaths: [],
                            control: HeftScanControl()) { _ in }
    }

    private func makeFixture() throws -> URL {
        try makeDirectory("heft-map-\(UUID().uuidString)", in: FileManager.default.temporaryDirectory.resolvingSymlinksInPath())
    }

    private func makeDirectory(_ path: String, in parent: URL) throws -> URL {
        let directory = parent.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
