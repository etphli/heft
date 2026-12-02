import Foundation
import XCTest
@testable import Heft

#if HEFT_FIXTURE
final class TrashTests: XCTestCase {
    private func withFixture(_ run: (FixtureWorkspace, TrashService) throws -> Void) throws {
        let workspace = try FixtureWorkspace.create()
        defer { try? FileManager.default.removeItem(at: workspace.location) }
        let database = try Ledger(url: workspace.location.appendingPathComponent("heft.sqlite"))
        let service = TrashService(ledger: database, primaryVolume: workspace.root.path, fixtureTrash: workspace.trash)
        try run(workspace, service)
    }

    private func candidate(_ path: String, extra: Bool = false) throws -> TrashCandidate {
        let identity = try PathIdentity.read(path)
        return .init(id: identity.inode, path: path, ruleID: "rust-target", bytes: 524_288, estimate: 524_288,
                     device: identity.device, inode: identity.inode,
                     extraReason: extra ? "Confirm this fixture item" : nil)
    }

    private func moveFixture(_ workspace: FixtureWorkspace, with service: TrashService) throws -> LedgerItem {
        let path = workspace.root.appendingPathComponent("indexer/target").path
        let report = service.move([try candidate(path)], roots: [workspace.root.path], extraConfirmed: false) { _, _ in }
        return try XCTUnwrap(report.results.first?.item, report.results.map(\.message).joined(separator: ", "))
    }

    func testUndoAndEmptyWhenTrashAllowsNamedAccessOnly() throws {
        try withFixture { workspace, service in
            let first = try moveFixture(workspace, with: service)
            // The user can act on a known child without permission to list the Trash.
            XCTAssertEqual(chmod(workspace.trash.path, 0o300), 0)
            defer { _ = chmod(workspace.trash.path, 0o700) }
            let restored = try XCTUnwrap(service.restore([first.id], alongside: false).first)
            XCTAssertTrue(restored.succeeded, restored.message)
            let second = try moveFixture(workspace, with: service)
            let preview = try service.previewEmpty([second.id])
            let emptied = try XCTUnwrap(service.empty(preview).first)
            XCTAssertTrue(emptied.succeeded, emptied.message)
        }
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
            let persisted = try Ledger(url: workspace.location.appendingPathComponent("heft.sqlite"))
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
            let preview = try service.previewEmpty([movedAgain.id])
            XCTAssertEqual(service.empty(preview).first?.item?.state, .emptied)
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

    func testFailedMoveLeavesTheOriginalAndRecordsFailure() throws {
        try withFixture { workspace, service in
            let file = workspace.root.appendingPathComponent("indexer/target/fixture.o")
            let contents = try Data(contentsOf: file)
            XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(file.path, 0) }

            let report = service.move([try candidate(file.path)], roots: [workspace.root.path],
                                      extraConfirmed: false) { _, _ in }
            XCTAssertFalse(try XCTUnwrap(report.results.first).succeeded)
            XCTAssertEqual(try service.ledger.entries().first?.state, .failed)
            XCTAssertEqual(try Data(contentsOf: file), contents)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: workspace.trash.path).isEmpty)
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
            let preview = try service.previewEmpty([moved.id])
            let target = URL(fileURLWithPath: try XCTUnwrap(moved.trashPath))
            try FileManager.default.moveItem(at: target, to: workspace.trash.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            XCTAssertFalse(try XCTUnwrap(service.empty(preview).first).succeeded)
            XCTAssertFalse(try XCTUnwrap(service.restore([moved.id], alongside: false).first).succeeded)
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try service.ledger.item(id: moved.id)?.state, .trashed)
        }
    }

    func testFailedEmptyCanRetryAnUnchangedFile() throws {
        try withFixture { workspace, service in
            let artifact = workspace.root.appendingPathComponent("indexer/target/fixture.o")
            let report = service.move([try candidate(artifact.path)], roots: [workspace.root.path],
                                      extraConfirmed: false) { _, _ in }
            let moved = try XCTUnwrap(report.results.first?.item)
            let path = try XCTUnwrap(moved.trashPath)
            XCTAssertEqual(chflags(path, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(path, 0) }

            let failed = try XCTUnwrap(service.empty(service.previewEmpty([moved.id])).first)
            XCTAssertFalse(failed.succeeded)
            XCTAssertEqual(try PathIdentity.read(path), moved.trashedIdentity)
            XCTAssertEqual(try service.ledger.item(id: moved.id)?.state, .trashed)
            XCTAssertEqual(chflags(path, 0), 0)
            XCTAssertTrue(try XCTUnwrap(service.empty(service.previewEmpty([moved.id])).first).succeeded)
        }
    }

    func testEmptyRejectsAChangedDescendantAndRefreshesPreviewAllocation() throws {
        try withFixture { workspace, service in
            let moved = try moveFixture(workspace, with: service)
            let trash = URL(fileURLWithPath: try XCTUnwrap(moved.trashPath))
            let nested = trash.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let file = nested.appendingPathComponent("work.o")
            let personal = nested.appendingPathComponent("personal.txt")
            let originalContents = Data(repeating: 1, count: 128 * 1024)
            try originalContents.write(to: file)

            let beforeAddition = try service.previewEmpty([moved.id])
            try originalContents.write(to: personal)
            let failed = try XCTUnwrap(service.empty(beforeAddition).first)
            XCTAssertFalse(failed.succeeded)
            XCTAssertTrue(failed.message.contains("new Empty Trash preview"))
            XCTAssertEqual(try Data(contentsOf: personal), originalContents)
            XCTAssertEqual(try PathIdentity.read(trash.path), moved.trashedIdentity)
            let afterAddition = try service.previewEmpty([moved.id])
            XCTAssertGreaterThan(afterAddition.items[0].snapshot.allocatedBytes, beforeAddition.items[0].snapshot.allocatedBytes)

            // Replace a same-size descendant while leaving the Trash root inode in place.
            let displaced = workspace.location.appendingPathComponent("displaced.o")
            try FileManager.default.moveItem(at: file, to: displaced)
            try originalContents.write(to: file)
            XCTAssertFalse(try XCTUnwrap(service.empty(afterAddition).first).succeeded)
            XCTAssertEqual(try Data(contentsOf: file), originalContents)

            let beforeWrite = try service.previewEmpty([moved.id])
            let fileIdentity = try PathIdentity.read(file.path)
            let modified = Data(repeating: 2, count: originalContents.count)
            let originalTime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate])
            try modified.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: originalTime], ofItemAtPath: file.path)
            XCTAssertEqual(try PathIdentity.read(file.path), fileIdentity)
            XCTAssertFalse(try XCTUnwrap(service.empty(beforeWrite).first).succeeded)
            XCTAssertEqual(try Data(contentsOf: file), modified)
            XCTAssertEqual(try Data(contentsOf: personal), originalContents)
            XCTAssertEqual(try service.ledger.item(id: moved.id)?.state, .trashed)
        }
    }

    func testPartialEmptyPreservesTheRemainderAndDoesNotCountAsRestored() throws {
        try withFixture { workspace, service in
            let moved = try moveFixture(workspace, with: service)
            let trash = URL(fileURLWithPath: try XCTUnwrap(moved.trashPath))
            let first = trash.appendingPathComponent("fixture.o")
            let locked = trash.appendingPathComponent("z-locked.o")
            let contents = Data("Keep me".utf8)
            try contents.write(to: locked)
            XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(locked.path, 0) }

            let preview = try service.previewEmpty([moved.id])
            let result = try XCTUnwrap(service.empty(preview).first)
            XCTAssertFalse(result.succeeded)
            XCTAssertNil(result.reviewedBytes)
            XCTAssertTrue(result.partiallyEmptied)
            XCTAssertTrue(result.message.contains("removed some files"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
            XCTAssertEqual(try Data(contentsOf: locked), contents)
            XCTAssertEqual(try service.entries().first?.state, .emptying)
            XCTAssertThrowsError(try service.previewEmpty([moved.id]))
            XCTAssertFalse(try XCTUnwrap(service.restore([moved.id], alongside: false).first).succeeded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: moved.originalPath))
            XCTAssertEqual(try Data(contentsOf: locked), contents)
        }
    }

    func testLookupRecoversUnchangedAndCompletedActions() throws {
        try withFixture { workspace, service in
            var item = try moveFixture(workspace, with: service)
            let path = try XCTUnwrap(item.trashPath)
            let preview = try service.previewEmpty([item.id])
            item.actionSnapshot = preview.items[0].snapshot
            item.state = .emptying
            try service.ledger.save(item)
            let reopened = TrashService(ledger: try Ledger(url: workspace.location.appendingPathComponent("heft.sqlite")),
                                        primaryVolume: workspace.root.path, fixtureTrash: workspace.trash)
            XCTAssertEqual(try reopened.entries().first?.state, .trashed)
            XCTAssertNil(try reopened.ledger.item(id: item.id)?.actionSnapshot)

            item.state = .restoring
            item.restoredPath = item.originalPath
            try reopened.ledger.save(item)
            XCTAssertEqual(try reopened.entries().first?.state, .trashed)
            XCTAssertNil(try reopened.ledger.item(id: item.id)?.restoredPath)

            try reopened.ledger.save(item)
            try SafePath.renameExclusively(path, to: item.originalPath)
            XCTAssertEqual(try reopened.entries().first?.state, .restored)

            item.state = .moving
            item.trashPath = nil
            item.trashedIdentity = nil
            item.restoredPath = nil
            try reopened.ledger.save(item)
            XCTAssertEqual(try reopened.entries().first?.state, .failed)
            try reopened.ledger.save(item)
            try SafePath.renameExclusively(item.originalPath, to: path)
            let recovered = try XCTUnwrap(reopened.entries().first)
            XCTAssertEqual(recovered.state, .trashed)
            XCTAssertEqual(recovered.trashPath, path)
            XCTAssertEqual(recovered.trashedIdentity, item.originalIdentity)
        }
    }

    func testEmptyPreservesAFileAddedDuringRemoval() throws {
        try withFixture { workspace, service in
            let moved = try moveFixture(workspace, with: service)
            let path = try XCTUnwrap(moved.trashPath)
            let preview = try service.previewEmpty([moved.id])
            let newFile = URL(fileURLWithPath: path).appendingPathComponent("personal.txt")
            let contents = Data("Keep me".utf8)
            var racing = service
            racing.beforeRemovingFixturePath = { removing in
                if removing == path { try contents.write(to: newFile) }
            }
            let result = try XCTUnwrap(racing.empty(preview).first)
            XCTAssertTrue(result.partiallyEmptied)
            XCTAssertEqual(try Data(contentsOf: newFile), contents)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path + "/fixture.o"))
            XCTAssertEqual(try service.entries().first?.state, .emptying)
        }
    }

    func testEmptyRemovesASymlinkWithoutFollowingIt() throws {
        try withFixture { workspace, service in
            let moved = try moveFixture(workspace, with: service)
            let path = try XCTUnwrap(moved.trashPath)
            let kept = workspace.location.appendingPathComponent("keep")
            try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
            let personal = kept.appendingPathComponent("personal.txt")
            let contents = Data("Keep me".utf8)
            try contents.write(to: personal)
            let link = URL(fileURLWithPath: path).appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: kept)

            let result = try XCTUnwrap(service.empty(service.previewEmpty([moved.id])).first)
            XCTAssertTrue(result.succeeded, result.message)
            XCTAssertEqual(try Data(contentsOf: personal), contents)
        }
    }

    func testMissingOrReplacedItemRemainsUnverifiedAfterInterrupt() throws {
        try withFixture { workspace, service in
            var item = try moveFixture(workspace, with: service)
            let path = try XCTUnwrap(item.trashPath)
            item.actionSnapshot = try service.previewEmpty([item.id]).items[0].snapshot
            item.state = .emptying
            try service.ledger.save(item)
            let elsewhere = workspace.location.appendingPathComponent("elsewhere")
            try SafePath.renameExclusively(path, to: elsewhere.path)
            XCTAssertEqual(try service.entries().first?.state, .emptying)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            let personal = URL(fileURLWithPath: path).appendingPathComponent("personal.txt")
            let contents = Data("Keep me".utf8)
            try contents.write(to: personal)
            XCTAssertEqual(try service.entries().first?.state, .emptying)
            XCTAssertThrowsError(try service.previewEmpty([item.id]))
            XCTAssertEqual(try Data(contentsOf: personal), contents)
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
            XCTAssertEqual(try service.ledger.entries().first?.state, .failed)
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
            XCTAssertFalse(try service.ledger.history(roots: [path]).hasComparableScans)
            let newPath = path + "/new"
            try service.ledger.save(directories: [
                .init(path: path, allocatedBytes: 35, fileCount: 2),
                .init(path: newPath, allocatedBytes: 12, fileCount: 1)
            ], roots: [path])
            let history = try service.ledger.history(roots: [path])
            XCTAssertEqual(history.growth.first?.added, 15)
            XCTAssertTrue(history.hasComparableScans)
            XCTAssertEqual(history.newlySampled.map(\.path), [newPath])
            XCTAssertEqual(history.newlySampled.first?.allocatedBytes, 12)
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
