import Foundation
import XCTest
@testable import Heft
#if !HEFT_FIXTURE
import HeftKit
#endif

final class BackgroundTests: XCTestCase {
    func testLowSpaceNotificationRateLimitSurvivesPersistence() throws {
        let start = Date(timeIntervalSince1970: 0)
        let total: Int64 = 500_000_000_000
        let low = VolumeReading(date: start, total: total, free: 5_000_000_000, important: nil, device: 1)
        let high = VolumeReading(date: start, total: total, free: 280_000_000_000, important: nil, device: 1)
        var gate = LowSpaceGate()
        XCTAssertTrue(gate.permits(low, gigabytes: 10, percent: 8, now: start))
        gate.recordDelivery(at: start)

        var restored = try JSONDecoder().decode(LowSpaceGate.self, from: JSONEncoder().encode(gate))
        XCTAssertFalse(restored.permits(low, gigabytes: 10, percent: 8, now: start.addingTimeInterval(60)))
        XCTAssertFalse(restored.permits(high, gigabytes: 10, percent: 8, now: start.addingTimeInterval(120)))
        XCTAssertFalse(restored.permits(low, gigabytes: 10, percent: 8, now: start.addingTimeInterval(180)))
        let tomorrow = start.addingTimeInterval(86400)
        XCTAssertTrue(restored.permits(low, gigabytes: 10, percent: 8, now: tomorrow))
        restored.recordDelivery(at: tomorrow)
        XCTAssertFalse(restored.permits(low, gigabytes: 10, percent: 8, now: tomorrow.addingTimeInterval(86400)))
    }

    @MainActor
    func testLowSpaceNotificationCarriesExactCleanupPath() {
        let volume = VolumeReading(date: .now, total: 128_000_000_000, free: 1_000_000_000,
                                   important: nil, device: 1)
        let path = "/private/tmp/Heft-fixture/Browser/build"
        let content = LowSpaceNotifications.content(volume: volume, path: path)
        XCTAssertEqual(content.categoryIdentifier, LowSpaceNotifications.category)
        XCTAssertEqual(content.userInfo[LowSpaceNotifications.pathKey] as? String, path)
        XCTAssertTrue(content.body.contains("build"))
    }

    func testTimeMachineDatesExcludeUnrelatedAPFSSnapshots() {
        let output = """
            Snapshots for volume group containing disk /:
            com.apple.TimeMachine.2026-12-01-120000.local
            com.apple.os.update-fixture
            com.apple.TimeMachine.2026-12-02-120000.local
            """
        XCTAssertEqual(TimeMachine.snapshotDates(in: output), ["2026-12-02-120000", "2026-12-01-120000"])
    }

    func testNewFileIsReportedByFSEvents() async throws {
        let temp = try SafePath.resolvingExisting(FileManager.default.temporaryDirectory.path)
        let location = URL(fileURLWithPath: temp).appendingPathComponent("Heft-watch-" + UUID().uuidString)
        let folder = location.appendingPathComponent("workspace")
        let worker = HeftWorker(dataDirectory: location, volumePath: folder.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: location) }
        let file = folder.appendingPathComponent("new-file")
        let original = try await worker.scan(roots: [folder.path], disabledRules: [], ignoredPaths: [],
                                             control: HeftScanControl()) { _ in }
        XCTAssertTrue(try original.searchNames("new-file", limit: 1).isEmpty)
        let arrived = expectation(description: "FSEvents reports the synthetic file")
        arrived.assertForOverFulfill = false
        let expectedPath = file.path
        let watcher = try DirectoryWatcher(roots: [folder.path]) { paths in
            if paths.contains(expectedPath) { arrived.fulfill() }
        }
        try Data("fixture".utf8).write(to: file)
        await fulfillment(of: [arrived], timeout: 8)
        withExtendedLifetime(watcher) {}
        let refreshed = try await worker.rescan(original, paths: [expectedPath], control: HeftScanControl())
        XCTAssertEqual(try refreshed.searchNames("new-file", limit: 1).first?.path, expectedPath)
        XCTAssertTrue(try original.searchNames("new-file", limit: 1).isEmpty)
    }
}
