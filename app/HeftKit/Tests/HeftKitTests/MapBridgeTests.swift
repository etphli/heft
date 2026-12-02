import Darwin
import Foundation
import HeftKit
import XCTest

final class MapBridgeTests: XCTestCase {
    func testExplanationUsesEnabledRulesAndIgnoreListWithoutChangingFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let output = fixture.appendingPathComponent("out", isDirectory: true)
        let marker = output.appendingPathComponent("args.gn")
        let note = fixture.appendingPathComponent("note.txt")
        let bytes = Data("fixture contents".utf8)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try bytes.write(to: marker)
        try bytes.write(to: note)

        let snapshot = try scan([fixture])
        let file = try XCTUnwrap(snapshot.searchNames("note.txt", limit: 1).first)
        let directory = try XCTUnwrap(snapshot.searchNames("out", limit: 1).first)
        let defaultExplanation = try snapshot.explainNode(id: file.id, disabledRules: [], ignoredPaths: [])
        XCTAssertNil(defaultExplanation.matchedRuleID)
        XCTAssertTrue(defaultExplanation.reasons.contains { $0.contains("No enabled cleanup rule") })
        let ignored = try snapshot.explainNode(id: file.id, disabledRules: [], ignoredPaths: [file.path])
        XCTAssertNil(ignored.matchedRuleID)
        XCTAssertNotEqual(ignored.reasons, defaultExplanation.reasons)
        let matched = try snapshot.explainNode(id: directory.id, disabledRules: [], ignoredPaths: [])
        XCTAssertEqual(matched.matchedRuleID, "chromium-style-build")
        let disabled = try snapshot.explainNode(id: directory.id, disabledRules: ["chromium-style-build"], ignoredPaths: [])
        XCTAssertNotEqual(disabled.matchedRuleID, "chromium-style-build")
        XCTAssertThrowsError(try snapshot.explainNode(id: .max, disabledRules: [], ignoredPaths: []))
        XCTAssertEqual(try Data(contentsOf: note), bytes)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }

    func testSnapshotReportsAccessDeniedAndIOErrorsSeparately() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let denied = fixture.appendingPathComponent("denied", isDirectory: true)
        let missing = fixture.appendingPathComponent("missing", isDirectory: true)
        try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }

        let snapshot = try scan([denied, missing])
        let missingNode = try XCTUnwrap(snapshot.roots.first { $0.name == "missing" })
        XCTAssertEqual(missingNode.status, .ioError)
        XCTAssertEqual(snapshot.coverage.ioErrors, 1)
        XCTAssertEqual(snapshot.coverage.mountsSkipped, 0)
        XCTAssertEqual(snapshot.coverage.dataless, 0)
        XCTAssertTrue(snapshot.directoryLineage(path: missingNode.path).isEmpty)
        if geteuid() != 0 {
            let deniedNode = try XCTUnwrap(snapshot.roots.first { $0.name == "denied" })
            XCTAssertEqual(deniedNode.status, .unreadablePrivacy)
            XCTAssertEqual(snapshot.coverage.unreadablePrivacy, 1)
            XCTAssertEqual(snapshot.unreadableCount, 2)
            XCTAssertThrowsError(try snapshot.explainNode(id: deniedNode.id, disabledRules: [], ignoredPaths: []))
        }
    }

    private func scan(_ roots: [URL]) throws -> HeftSnapshot {
        try HeftClient.scan(roots: roots.map(\.path), disabledRules: [], ignoredPaths: [],
                            control: HeftScanControl()) { _ in }
    }

    private func makeFixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("heft-map-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
