import Foundation
import XCTest
@testable import Heft

#if HEFT_FIXTURE
final class TrashTests: XCTestCase {
    private func withFixture(_ run: (FixtureWorkspace, TrashService) throws -> Void) throws {
        let workspace = try FixtureWorkspace.create()
        defer { try? FileManager.default.removeItem(at: workspace.location) }
        let database = try Ledger(url: workspace.location.appendingPathComponent("ledger.sqlite"))
        let service = TrashService(ledger: database, primaryVolume: workspace.root.path, fixtureTrash: workspace.trash)
        try run(workspace, service)
    }

    private func candidate(_ path: String, extra: Bool = false) throws -> TrashCandidate {
        let identity = try PathIdentity.read(path)
        return .init(id: identity.inode, path: path, ruleID: "rust-target", bytes: 524_288, estimate: 524_288,
                     device: identity.device, inode: identity.inode,
                     extraReason: extra ? "Confirm this fixture item" : nil)
    }

    func testMoveUndoAndEmptyWithPersistentLedger() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let file = artifact.appendingPathComponent("fixture.o")
            let before = try Data(contentsOf: file)
            let item = try candidate(artifact.path)
            let report = service.move([item], roots: [workspace.root.path], extraConfirmed: false) { id, confirmed in
                XCTAssertEqual(id, item.id)
                XCTAssertFalse(confirmed)
            }
            let moved = try XCTUnwrap(report.results.first?.item, report.results.map(\.message).joined(separator: ", "))
            let persisted = try Ledger(url: workspace.location.appendingPathComponent("ledger.sqlite"))
            XCTAssertEqual(try persisted.item(id: moved.id)?.state, .trashed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
            XCTAssertEqual(moved.originalIdentity, moved.trashedIdentity)
            XCTAssertNil(report.freeSpaceDelta)
            XCTAssertEqual(service.restore([moved.id], alongside: false).first?.item?.state, .restored)
            XCTAssertEqual(try Data(contentsOf: file), before)
            XCTAssertEqual(try persisted.item(id: moved.id)?.state, .restored)

            let movedAgain = try XCTUnwrap(service.move([item], roots: [workspace.root.path],
                                                       extraConfirmed: false) { _, _ in }.results.first?.item)
            let unrelated = workspace.trash.appendingPathComponent("unrelated.txt")
            try Data("Keep me".utf8).write(to: unrelated)
            XCTAssertEqual(service.empty([movedAgain.id]).first?.item?.state, .emptied)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(movedAgain.trashPath)))
            XCTAssertEqual(try Data(contentsOf: unrelated), Data("Keep me".utf8))
            XCTAssertFalse(try XCTUnwrap(service.restore([movedAgain.id], alongside: false).first).succeeded)
        }
    }

    func testPreflightRejectsChangedIdentityWrongRootAndMissingPermission() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let item = try candidate(artifact.path, extra: true)
            let noPermission = service.move([item], roots: [workspace.root.path], extraConfirmed: false) { _, _ in
                XCTFail("A request lacking confirmation reached the core safety check")
            }
            XCTAssertFalse(try XCTUnwrap(noPermission.results.first).succeeded)
            let wrongRoot = service.move([item], roots: [workspace.trash.path], extraConfirmed: true) { _, _ in
                XCTFail("A request outside scanned roots reached the core safety check")
            }
            XCTAssertFalse(try XCTUnwrap(wrongRoot.results.first).succeeded)
            let old = artifact.deletingLastPathComponent().appendingPathComponent("original")
            try FileManager.default.moveItem(at: artifact, to: old)
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: false)
            let replaced = service.move([item], roots: [workspace.root.path], extraConfirmed: true) { _, _ in
                XCTFail("A request with a mismatched inode reached the core safety check")
            }
            XCTAssertFalse(try XCTUnwrap(replaced.results.first).succeeded)
            XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.path))
            XCTAssertTrue(try service.ledger.entries().isEmpty)
        }
    }

    func testRevalidationFailureDoesNotStopOtherItems() throws {
        try withFixture { workspace, service in
            let first = try candidate(workspace.root.appendingPathComponent("indexer/target").path)
            let second = try candidate(workspace.root.appendingPathComponent("browser-debug/build").path)
            let report = service.move([first, second], roots: [workspace.root.path], extraConfirmed: false) { id, _ in
                if id == first.id { throw OperationError("An open file appeared after preview.") }
            }
            XCTAssertEqual(report.results.map(\.succeeded), [false, true])
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
            XCTAssertEqual(Set(try service.ledger.entries().map(\.state)), [.failed, .trashed])
        }
    }

    func testRestoreProtectsReplacementAndCanRestoreAlongside() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let item = try candidate(artifact.path)
            let result = service.move([item], roots: [workspace.root.path], extraConfirmed: false) { _, _ in }
            let moved = try XCTUnwrap(result.results.first?.item)
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: false)
            let replacement = artifact.appendingPathComponent("preserve-me.txt")
            try Data("Keep me".utf8).write(to: replacement)
            XCTAssertFalse(try XCTUnwrap(service.restore([moved.id], alongside: false).first).succeeded)
            XCTAssertEqual(try Data(contentsOf: replacement), Data("Keep me".utf8))
            XCTAssertEqual(try service.ledger.item(id: moved.id)?.state, .trashed)
            let restored = try XCTUnwrap(service.restore([moved.id], alongside: true).first?.item)
            XCTAssertEqual(restored.restoredPath, artifact.path + " (restored)")
            XCTAssertEqual(try PathIdentity.read(try XCTUnwrap(restored.restoredPath)), moved.originalIdentity)
        }
    }

    func testEmptyAndUndoRejectTrashPathReplacedAfterReview() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let result = service.move([try candidate(artifact.path)], roots: [workspace.root.path],
                                      extraConfirmed: false) { _, _ in }
            let moved = try XCTUnwrap(result.results.first?.item)
            let target = URL(fileURLWithPath: try XCTUnwrap(moved.trashPath))
            try FileManager.default.moveItem(at: target, to: workspace.trash.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            XCTAssertFalse(try XCTUnwrap(service.empty([moved.id]).first).succeeded)
            XCTAssertFalse(try XCTUnwrap(service.restore([moved.id], alongside: false).first).succeeded)
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try service.ledger.item(id: moved.id)?.state, .trashed)
        }
    }

    func testRecheckRejectsIdentitySwapInsideValidator() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let item = try candidate(artifact.path)
            let results = service.move([item], roots: [workspace.root.path], extraConfirmed: false) { _, _ in
                try FileManager.default.moveItem(at: artifact,
                                                 to: workspace.root.appendingPathComponent("original"))
                try FileManager.default.createSymbolicLink(at: artifact, withDestinationURL: workspace.trash)
            }
            XCTAssertFalse(try XCTUnwrap(results.results.first).succeeded)
            XCTAssertTrue(try PathIdentity.read(artifact.path).isSymlink)
            XCTAssertEqual(try service.ledger.entries().first?.state, .moving)
        }
    }

    func testRestoreRecreatesMissingParents() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target")
            let originalID = try PathIdentity.read(artifact.path)
            let report = service.move([try candidate(artifact.path)], roots: [workspace.root.path],
                                      extraConfirmed: false) { _, _ in }
            let moved = try XCTUnwrap(report.results.first?.item)
            try FileManager.default.removeItem(at: artifact.deletingLastPathComponent())
            XCTAssertTrue(try XCTUnwrap(service.restore([moved.id], alongside: false).first).succeeded)
            XCTAssertEqual(try PathIdentity.read(artifact.path), originalID)
        }
    }

    func testHistoryReportsComparableDirectoryGrowth() throws {
        try withFixture { workspace, service in
            let path = workspace.root.path
            try service.ledger.save(directories: [.init(path: path, allocatedBytes: 20, fileCount: 1)], roots: [path])
            try service.ledger.save(directories: [.init(path: path, allocatedBytes: 35, fileCount: 2)], roots: [path])
            let history = try service.ledger.history(roots: [path])
            XCTAssertEqual(history.growth.first?.added, 15)
            XCTAssertTrue(try service.ledger.history(roots: [workspace.trash.path]).growth.isEmpty)
        }
    }

    func testNativeFoundationTrashAndUndoOfOwnedFixture() throws {
        guard ProcessInfo.processInfo.environment["HEFT_TEST_NATIVE_TRASH"] == "1" else {
            throw XCTSkip("Set HEFT_TEST_NATIVE_TRASH=1 to exercise the current volume’s native Trash.")
        }
        try withFixture { workspace, isolated in
            let service = TrashService(ledger: isolated.ledger, primaryVolume: workspace.root.path, fixtureTrash: nil)
            let original = workspace.root.appendingPathComponent("indexer/target")
            let file = original.appendingPathComponent("fixture.o")
            let before = try Data(contentsOf: file)
            let identity = try PathIdentity.read(original.path)
            let report = service.move([try candidate(original.path)], roots: [workspace.root.path],
                                      extraConfirmed: false) { _, _ in }
            let moved = try XCTUnwrap(report.results.first?.item, report.results.map(\.message).joined(separator: ", "))
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            XCTAssertEqual(try PathIdentity.read(try XCTUnwrap(moved.trashPath)), identity)
            let undo = try XCTUnwrap(service.restore([moved.id], alongside: false).first)
            XCTAssertTrue(undo.succeeded, undo.message)
            XCTAssertEqual(try PathIdentity.read(original.path), identity)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }
}
#endif
