import Foundation
#if !HEFT_FIXTURE
import HeftKit
#endif

actor HeftWorker {
    nonisolated let dataDirectory: URL
    let volumePath: String
    let fixtureTrash: URL?
    private var database: Ledger?

    init(dataDirectory: URL, volumePath: String, fixtureTrash: URL? = nil) {
        self.dataDirectory = dataDirectory
        self.volumePath = volumePath
        self.fixtureTrash = fixtureTrash
    }

    func scan(
        roots: [String], disabledRules: [String], ignoredPaths: [String],
        control: HeftScanControl, progress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> HeftSnapshot {
        try HeftClient.scan(roots: roots, disabledRules: disabledRules, ignoredPaths: ignoredPaths,
                            control: control, progress: progress)
    }

    func entries(before: Date? = nil) throws -> [LedgerItem] { try trash().entries(before: before) }

    func previewEmpty(_ ids: [UUID]) throws -> EmptyTrashPreview { try trash().previewEmpty(ids) }

    func rescan(_ snapshot: HeftSnapshot, paths: [String], control: HeftScanControl) throws -> HeftSnapshot {
        try snapshot.rescan(paths: paths, control: control)
    }

    func readVolume(record: Bool) throws -> VolumeReading {
        let live = try VolumeReading.read(at: volumePath)
        #if HEFT_FIXTURE
        let volume = fixtureTrash == nil ? live : VolumeReading(
            date: live.date, total: 256_000_000_000, free: 20_000_000_000,
            important: 31_000_000_000, device: live.device
        )
        #else
        let volume = live
        #endif
        if record { try ledger().save(volume) }
        return volume
    }

    func recordScan(_ snapshot: HeftSnapshot) throws {
        let directories = try snapshot.topDirectories(limit: 100).map {
            DirectorySample(path: $0.path, allocatedBytes: $0.allocatedBytes, fileCount: $0.fileCount)
        }
        try ledger().save(directories: directories, roots: snapshot.roots.map(\.path))
    }

    func history(roots: [String]) throws -> HistoryData { try ledger().history(roots: roots) }

    func move(
        _ items: [TrashCandidate], snapshot: HeftSnapshot, extraConfirmed: Bool
    ) throws -> CleanupReport {
        try trash().move(items, roots: snapshot.roots.map(\.path), extraConfirmed: extraConfirmed) {
            try snapshot.revalidate(id: $0, extraConfirmed: $1)
        }
    }

    func actOnTrash(_ action: TrashAction, pollCount: Int = 10) async throws -> CleanupReport {
        let service = try trash()
        // A single volume delta is meaningful only when the batch is on one mounted volume.
        let measureAt = action.measurementPath
        let before = measureAt.flatMap { try? VolumeReading.read(at: SafePath.parent(of: $0)) }
        var report: CleanupReport
        switch action {
        case let .restore(entries, alongside):
            let results = service.restore(entries.map(\.id), alongside: alongside)
            report = .init(title: alongside ? "Restore Alongside" : "Restore", results: results,
                           restoredBytes: totalBytes(results.compactMap(\.reviewedBytes)))
        case let .empty(preview):
            let results = service.empty(preview)
            report = .init(title: "Empty selected Heft items", results: results,
                           reclaimEstimate: totalBytes(results.compactMap(\.reviewedBytes)))
        }
        if report.results.contains(where: { $0.succeeded || $0.partiallyEmptied }), let measureAt, let before {
            for attempt in 0...pollCount {
                if attempt > 0 {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { break }
                }
                guard let after = try? VolumeReading.read(at: SafePath.parent(of: measureAt)),
                      after.device == before.device else { break }
                report.freeSpaceDelta = after.free - before.free
            }
        }
        return report
    }

    private func ledger() throws -> Ledger {
        if let database { return database }
        let opened = try Ledger(url: dataDirectory.appendingPathComponent("heft.sqlite"))
        database = opened
        return opened
    }

    private func trash() throws -> TrashService {
        .init(ledger: try ledger(), primaryVolume: volumePath, fixtureTrash: fixtureTrash)
    }
}

enum TrashAction: Sendable {
    case restore([LedgerItem], alongside: Bool)
    case empty(EmptyTrashPreview)

    var measurementPath: String? {
        switch self {
        case let .restore(items, _):
            Set(items.map(\.originalIdentity.device)).count == 1 ? items.first?.trashPath : nil
        case let .empty(preview):
            Set(preview.items.map(\.device)).count == 1 ? preview.items.first?.trashPath : nil
        }
    }
}
