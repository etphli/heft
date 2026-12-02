import Foundation
import XCTest
@testable import Heft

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

    func testNewFileIsReportedByFSEvents() async throws {
        let temp = try SafePath.resolvingExisting(FileManager.default.temporaryDirectory.path)
        let folder = URL(fileURLWithPath: temp).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("new-file")
        let arrived = expectation(description: "FSEvents reports the synthetic file")
        arrived.assertForOverFulfill = false
        let expectedPath = file.path
        let watcher = try DirectoryWatcher(roots: [folder.path]) { paths in
            if paths.contains(expectedPath) { arrived.fulfill() }
        }
        try Data("fixture".utf8).write(to: file)
        await fulfillment(of: [arrived], timeout: 8)
        withExtendedLifetime(watcher) {}
    }
}
