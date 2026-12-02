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

    func entries(before: Date? = nil) throws -> [LedgerItem] { try ledger().entries(before: before) }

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

    func actOnTrash(
        _ entries: [LedgerItem], action: TrashAction, pollCount: Int = 10
    ) async throws -> CleanupReport {
        let service = try trash()
        let devices = Set(entries.map(\.originalIdentity.device))
        // A single volume delta is meaningful only when the batch is on one mounted volume.
        let measureAt = devices.count == 1 ? entries.first?.trashPath : nil
        let before = measureAt.flatMap { try? VolumeReading.read(at: SafePath.parent(of: $0)) }
        let results = switch action {
        case .restore: service.restore(entries.map(\.id), alongside: false)
        case .restoreAlongside: service.restore(entries.map(\.id), alongside: true)
        case .empty: service.empty(entries.map(\.id))
        }
        var report = CleanupReport(title: action.title, results: results)
        if action == .empty {
            report.reclaimEstimate = totalBytes(results.compactMap { result in
                result.item.map { $0.reclaimEstimate ?? $0.allocatedBytes }
            })
        }
        if results.contains(where: \.succeeded), let measureAt, let before {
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

enum TrashAction {
    case restore, restoreAlongside, empty

    var title: String {
        switch self {
        case .restore: "Restore"
        case .restoreAlongside: "Restore Alongside"
        case .empty: "Empty selected Heft items"
        }
    }
}
