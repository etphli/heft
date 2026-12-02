import Darwin
import Foundation
import HeftKit
import os
import XCTest

final class BridgeTests: XCTestCase {
    func testSnapshotQueriesUseTheRustScanner() throws {
        let fixture = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let folder = fixture.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("café.txt")
        try Data(repeating: 0xA5, count: 65_536).write(to: file)
        let link = fixture.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)

        let lastProgress = OSAllocatedUnfairLock<ScanProgress?>(initialState: nil)
        let snapshot = try scan(fixture) { progress in
            lastProgress.withLock { $0 = progress }
        }
        let root = try XCTUnwrap(snapshot.roots.first)
        XCTAssertEqual(snapshot.roots.count, 1)
        let canonicalFixture = try XCTUnwrap(realpath(fixture.path, nil))
        defer { free(canonicalFixture) }
        XCTAssertEqual(root.path, String(cString: canonicalFixture))
        XCTAssertEqual(root.fileCount, 1)
        XCTAssertEqual(snapshot.unreadableCount, 0)
        XCTAssertEqual(lastProgress.withLock { $0?.filesSeen }, 1)
        XCTAssertEqual(lastProgress.withLock { $0?.allocatedBytes }, root.allocatedBytes)

        let firstPage = try snapshot.children(nodeID: root.id, limit: 1, offset: 0)
        XCTAssertEqual(firstPage.map(\.path), [root.path + "/project"])
        let secondPage = try snapshot.children(nodeID: root.id, limit: 1, offset: 1)
        XCTAssertEqual(secondPage.map(\.path), [root.path + "/loop"])
        XCTAssertEqual(secondPage.first?.allocatedBytes, 0)
        XCTAssertEqual(try snapshot.topDirectories(limit: 2).map(\.path), [root.path, root.path + "/project"])

        let found = try XCTUnwrap(snapshot.searchNames("CAFÉ.TXT", limit: 1).first)
        XCTAssertEqual(found.path, root.path + "/project/café.txt")
        XCTAssertEqual(try snapshot.node(id: found.id), found)
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(found.allocatedBytes, UInt64(info.st_blocks) * 512)
        XCTAssertGreaterThan(found.allocatedBytes, 0)

        let layout = try snapshot.layout(nodeID: root.id, width: 640, height: 480, maxBoxes: 8, minimumPixelArea: 4)
        XCTAssertEqual(layout.geometry.count, 20)
        XCTAssertEqual(layout.colors.count, 4)
        XCTAssertEqual(layout.nodeIDs, withUnsafeBytes(of: try XCTUnwrap(firstPage.first).id.littleEndian) { Data($0) })
        let width = layout.geometry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
        XCTAssertEqual(Float(bitPattern: UInt32(littleEndian: width)), 1)

        for metric in ["count", "growth"] {
            let layout = try snapshot.layout(
                nodeID: root.id, width: 640, height: 480, maxBoxes: 8, minimumPixelArea: 4,
                heightMetric: metric, growth: [root.path + "/project": 4321]
            )
            let height = layout.geometry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self) }
            XCTAssertEqual(Float(bitPattern: UInt32(littleEndian: height)), 1)
        }
        XCTAssertThrowsError(try snapshot.layout(
            nodeID: root.id, width: 640, height: 480, maxBoxes: 8, minimumPixelArea: 4, heightMetric: "invalid"
        ))

        XCTAssertThrowsError(try snapshot.node(id: .max))
        XCTAssertThrowsError(try snapshot.children(nodeID: .max, limit: 1, offset: 0))
        XCTAssertThrowsError(try snapshot.revalidate(id: .max, extraConfirmed: true))
    }

    func testCancellationDuringProgressDoesNotReturnASnapshot() throws {
        let fixture = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let control = HeftScanControl()
        XCTAssertThrowsError(try scan(fixture, control: control) { _ in
            control.cancel()
        }) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRecommendationRequiresConfirmationAndRejectsAReplacement() throws {
        let fixture = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let output = fixture.appendingPathComponent("out", isDirectory: true)
        let sentinel = output.appendingPathComponent("args.gn")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try Data("is_debug = false\n".utf8).write(to: sentinel)
        let old = Date(timeIntervalSinceNow: -30 * 86_400)
        for url in [sentinel, output, fixture] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let snapshot = try scan(fixture) { _ in }
        let root = try XCTUnwrap(snapshot.roots.first)
        let unassessed = try snapshot.layout(
            nodeID: root.id, width: 640, height: 480, maxBoxes: 8, minimumPixelArea: 4
        )
        XCTAssertEqual(unassessed.colors, Data([2, 0, 0, 0]))
        let item = try XCTUnwrap(snapshot.recommendations().first { $0.ruleID == "chromium-style-build" })
        XCTAssertEqual(item.path, root.path + "/out")
        XCTAssertEqual(item.state, .needsExtraConfirm, item.reasons.joined(separator: " "))
        XCTAssertEqual(item.rebuildCost, "hours")
        XCTAssertEqual(try snapshot.rules().first { $0.id == item.ruleID }?.matchCount, 1)
        XCTAssertEqual(try snapshot.recommendations().first?.id, item.id)
        let assessed = try snapshot.layout(
            nodeID: root.id, width: 640, height: 480, maxBoxes: 8, minimumPixelArea: 4
        )
        XCTAssertEqual(assessed.colors, Data([1, 0, 0, 0]))
        XCTAssertThrowsError(try snapshot.revalidate(id: item.id, extraConfirmed: false))
        try snapshot.revalidate(id: item.id, extraConfirmed: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        let revised = snapshot.withRecommendationOptions(disabledRules: [], ignoredPaths: [])
        let cancelled = HeftScanControl()
        cancelled.cancel()
        XCTAssertThrowsError(try revised.checkRecommendations(control: cancelled)) {
            XCTAssertTrue($0 is CancellationError)
        }
        let checked = try revised.checkRecommendations(control: HeftScanControl())
        let checkedItem = try XCTUnwrap(checked.recommendations().first { $0.path == item.path })
        XCTAssertNotEqual(checkedItem.id, item.id)
        XCTAssertThrowsError(try checked.revalidate(id: item.id, extraConfirmed: true))
        try checked.revalidate(id: checkedItem.id, extraConfirmed: true)
        func colors(_ snapshot: HeftSnapshot) throws -> Data {
            try snapshot.layout(nodeID: root.id, width: 640, height: 480,
                                maxBoxes: 8, minimumPixelArea: 4).colors
        }
        XCTAssertEqual(try colors(revised), unassessed.colors)
        XCTAssertEqual(try colors(checked), assessed.colors)

        let ignored = checked.withRecommendationOptions(disabledRules: [], ignoredPaths: [sentinel.path])
        XCTAssertEqual(try colors(ignored), unassessed.colors)
        let checkedIgnored = try ignored.checkRecommendations(control: HeftScanControl())
        XCTAssertFalse(try checkedIgnored.recommendations().contains { $0.path == item.path })
        XCTAssertEqual(try colors(checkedIgnored), unassessed.colors)
        XCTAssertThrowsError(try checkedIgnored.revalidate(id: checkedItem.id, extraConfirmed: true))

        let disabled = checked.withRecommendationOptions(disabledRules: [item.ruleID, "generic-build"], ignoredPaths: [])
        let checkedDisabled = try disabled.checkRecommendations(control: HeftScanControl())
        XCTAssertEqual(try checkedDisabled.rules().first { $0.id == item.ruleID }?.matchCount, 0)
        XCTAssertEqual(try colors(checkedDisabled), unassessed.colors)

        for unassessed in [ignored, disabled] {
            let refreshed = try unassessed.rescan(paths: [sentinel.path], control: HeftScanControl())
            let assessedRefresh = try refreshed.checkRecommendations(control: HeftScanControl())
            XCTAssertFalse(try assessedRefresh.recommendations().contains { $0.ruleID == item.ruleID })
        }

        try FileManager.default.moveItem(at: output, to: fixture.appendingPathComponent("old-output"))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try Data("is_debug = false\n".utf8).write(to: sentinel)
        XCTAssertThrowsError(try snapshot.revalidate(id: item.id, extraConfirmed: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("inode changed"), error.localizedDescription)
        }
    }

    func testGenericBuildOptInAppliesToAssessmentAndExplanation() throws {
        let fixture = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let build = fixture.appendingPathComponent("build", isDirectory: true)
        let artifact = build.appendingPathComponent("fixture.bin")
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: artifact)
        let old = Date(timeIntervalSinceNow: -30 * 86_400)
        for url in [artifact, build, fixture] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let scanned = try scan(fixture) { _ in }
        let node = try XCTUnwrap(scanned.searchNames("build", limit: 1).first)
        let original = try scanned.checkRecommendations(control: HeftScanControl())
        let locked = try XCTUnwrap(original.recommendations().first { $0.ruleID == "generic-build" })
        XCTAssertEqual(locked.state, .locked)
        XCTAssertTrue(try original.explainNode(id: node.id, disabledRules: [], ignoredPaths: [])
            .reasons.contains { $0.contains("view-only by default") })

        let optedIn = scanned.withRecommendationOptions(disabledRules: [], ignoredPaths: [], allowGenericBuilds: true)
        let assessed = try optedIn.checkRecommendations(control: HeftScanControl())
        let candidate = try XCTUnwrap(assessed.recommendations().first { $0.ruleID == "generic-build" })
        XCTAssertEqual(candidate.state, .needsExtraConfirm, candidate.reasons.joined(separator: " "))
        XCTAssertFalse(try assessed.explainNode(id: node.id, disabledRules: [], ignoredPaths: [])
            .reasons.contains { $0.contains("view-only by default") })
        XCTAssertThrowsError(try assessed.revalidate(id: candidate.id, extraConfirmed: false))

        let protected = build.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: false)
        let reassessed = try optedIn.checkRecommendations(control: HeftScanControl())
        let protectedCandidate = try XCTUnwrap(reassessed.recommendations().first { $0.ruleID == "generic-build" })
        XCTAssertEqual(protectedCandidate.state, .locked)
        XCTAssertTrue(protectedCandidate.reasons.contains { $0.contains("protected data") })
    }

    func testRescanReturnsANewSnapshotAndRejectsOutsidePaths() throws {
        let fixture = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let snapshot = try scan(fixture) { _ in }
        let path = fixture.appendingPathComponent("new-file").path
        try Data("new contents".utf8).write(to: URL(fileURLWithPath: path))
        let updated = try snapshot.rescan(paths: [path], control: HeftScanControl())
        XCTAssertTrue(try snapshot.searchNames("new-file", limit: 1).isEmpty)
        XCTAssertEqual(try updated.searchNames("new-file", limit: 1).count, 1)
        XCTAssertEqual(updated.roots.first?.fileCount, 1)
        XCTAssertThrowsError(try snapshot.rescan(paths: ["/"], control: HeftScanControl()))
    }

    private func scan(
        _ root: URL,
        control: HeftScanControl = HeftScanControl(),
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> HeftSnapshot {
        try HeftClient.scan(
            roots: [root.path], disabledRules: [], ignoredPaths: [],
            control: control, progress: progress
        )
    }

    private func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("heft-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
