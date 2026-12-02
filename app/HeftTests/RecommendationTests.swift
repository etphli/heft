#if HEFT_FIXTURE
import Foundation
import XCTest
@testable import Heft

final class RecommendationTests: XCTestCase {
    @MainActor
    func testCancelDuringCheckingDiscardsLateResultsAndAllowsANewCheck() async throws {
        let check = PausedRecommendationCheck()
        let model = HeftModel { try await check.run($0, $1) }
        defer { try? FileManager.default.removeItem(at: model.worker.dataDirectory) }
        model.setBackgroundRefresh(false)
        model.scan()
        let end = ContinuousClock.now + .seconds(5)
        while await !check.isPaused {
            guard model.scanning, ContinuousClock.now < end else {
                await check.release()
                throw OperationError("Fixture did not reach recommendation checking.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.checkingRecommendations)
        let scannedAt = try XCTUnwrap(model.scannedAt)

        model.cancelScan()
        XCTAssertFalse(model.scanning)
        XCTAssertFalse(model.checkingRecommendations)
        XCTAssertTrue(model.recommendations.isEmpty)
        let cancelledControl = await check.firstControl
        XCTAssertThrowsError(try cancelledControl?.check()) { XCTAssertTrue($0 is CancellationError) }

        model.setRule("rust-target", enabled: false)
        try await settle(model)
        let currentRevision = model.recommendationRevision
        XCTAssertEqual(model.scannedAt, scannedAt)
        XCTAssertEqual(model.recommendations.count, 2)

        await check.release()
        // Allow the stale result to return while the current results are visible.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.recommendationRevision, currentRevision)
        XCTAssertEqual(model.recommendations.count, 2)
        XCTAssertFalse(model.matchedRules.values.contains("rust-target"))
    }

    @MainActor
    func testRuleAndIgnoreChangesRefreshTheIndexedRecommendations() async throws {
        let model = HeftModel()
        defer { try? FileManager.default.removeItem(at: model.worker.dataDirectory) }
        model.setBackgroundRefresh(false)
        model.scan()
        try await settle(model)

        let scannedAt = try XCTUnwrap(model.scannedAt)
        let ready = try XCTUnwrap(model.recommendations.first { $0.state == .ready })
        let revision = model.recommendationRevision
        model.setRecommendationSelected(ready.id, selected: true)
        model.presentPreview()
        let preview = try XCTUnwrap(model.preview)

        model.setIgnore(ready.path, ignored: true)
        XCTAssertGreaterThan(model.recommendationRevision, revision)
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertNil(model.preview)
        XCTAssertNil(model.matchedRules[ready.path])
        model.setRecommendationSelected(ready.id, selected: true)
        XCTAssertTrue(model.selected.isEmpty)
        model.move(preview, extraConfirmed: false)
        XCTAssertFalse(model.changingFiles)
        try await settle(model)
        XCTAssertEqual(model.scannedAt, scannedAt)
        XCTAssertEqual(model.recommendations.count, 2)
        XCTAssertEqual(model.rules.first { $0.id == ready.ruleID }?.matchCount, 0)

        model.setIgnore(ready.path, ignored: false)
        try await settle(model)
        XCTAssertEqual(model.matchedRules[ready.path], ready.ruleID)

        model.setRule(ready.ruleID, enabled: false)
        try await settle(model)
        XCTAssertNil(model.matchedRules[ready.path])
        XCTAssertEqual(model.recommendations.count, 2)
        XCTAssertEqual(model.rules.first { $0.id == ready.ruleID }?.matchCount, 0)

        model.setRule(ready.ruleID, enabled: true)
        try await settle(model)
        let restored = try XCTUnwrap(model.recommendations.first { $0.path == ready.path })
        model.setRecommendationSelected(restored.id, selected: true)
        model.presentPreview()
        XCTAssertEqual(model.preview?.candidates.map(\.path), [ready.path])
        XCTAssertEqual(model.scannedAt, scannedAt)
    }

    @MainActor
    func testGenericBuildReviewRequiresOptInAndExtraConfirmation() async throws {
        let model = HeftModel()
        defer { try? FileManager.default.removeItem(at: model.worker.dataDirectory) }
        model.setBackgroundRefresh(false)
        let root = try XCTUnwrap(model.roots.first)
        let build = URL(fileURLWithPath: root).appendingPathComponent("unidentified/build", isDirectory: true)
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: build.appendingPathComponent("artifact"))

        model.scan()
        try await settle(model)
        let scannedAt = model.scannedAt
        let locked = try XCTUnwrap(model.recommendations.first { $0.path == build.path })
        XCTAssertFalse(model.allowGenericBuilds)
        XCTAssertEqual(locked.state, .locked)
        model.setRecommendationSelected(locked.id, selected: true)
        XCTAssertTrue(model.selected.isEmpty)

        model.setAllowGenericBuilds(true)
        try await settle(model)
        let candidate = try XCTUnwrap(model.recommendations.first { $0.path == build.path })
        XCTAssertEqual(candidate.state, .needsExtraConfirm)
        model.setRecommendationSelected(candidate.id, selected: true)
        model.presentPreview()
        XCTAssertNotNil(model.preview?.candidates.first?.extraReason)

        model.setAllowGenericBuilds(false)
        try await settle(model)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.recommendations.first { $0.path == build.path }?.state, .locked)
        XCTAssertEqual(model.scannedAt, scannedAt)
    }

    @MainActor
    func testBackgroundRefreshUsesTheCurrentIgnoreList() async throws {
        try XCTSkipUnless(BackgroundPower.canRefresh, "Background refresh is paused by system power settings.")
        let model = HeftModel()
        defer {
            model.setBackgroundRefresh(false)
            try? FileManager.default.removeItem(at: model.worker.dataDirectory)
        }
        model.scan()
        try await settle(model)
        let ready = try XCTUnwrap(model.recommendations.first { $0.state == .ready })
        model.setIgnore(ready.path, ignored: true)
        try await settle(model)
        let scannedAt = model.scannedAt

        let newFile = URL(fileURLWithPath: ready.path).appendingPathComponent("new-artifact")
        try Data("new fixture file".utf8).write(to: newFile)
        let end = ContinuousClock.now + .seconds(10)
        while model.scannedAt == scannedAt {
            guard ContinuousClock.now < end else { throw OperationError("Fixture did not refresh after the change.") }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle(model)
        XCTAssertEqual(try model.snapshot?.searchNames("new-artifact", limit: 1).first?.path, newFile.path)
        XCTAssertFalse(model.recommendations.contains { $0.path == ready.path })
    }

    @MainActor
    private func settle(_ model: HeftModel) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while model.scanning {
            guard ContinuousClock.now < end else { throw OperationError("Fixture scan did not finish.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(model.error)
    }
}

private actor PausedRecommendationCheck {
    private var suspended: CheckedContinuation<Void, Never>?
    private(set) var firstControl: HeftScanControl?
    var isPaused: Bool { suspended != nil }

    func run(_ indexed: HeftSnapshot, _ control: HeftScanControl) async throws -> HeftModel.RecommendationCheck {
        let result = try await HeftModel.assessRecommendations(indexed, control)
        if firstControl == nil {
            firstControl = control
            await withCheckedContinuation { suspended = $0 }
        }
        return result
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}
#endif
