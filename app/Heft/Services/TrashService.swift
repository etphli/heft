import Foundation

struct TrashCandidate: Identifiable, Sendable {
    let id: UInt64
    let path: String
    let ruleID: String
    let bytes: UInt64
    let estimate: UInt64
    let device: UInt64
    let inode: UInt64
    let extraReason: String?
}

struct CleanupResult: Identifiable, Sendable {
    let id = UUID()
    let path: String
    let message: String
    let item: LedgerItem?

    var succeeded: Bool { item != nil }
}

struct CleanupReport: Sendable {
    let title: String
    let results: [CleanupResult]
    var freeSpaceDelta: Int64?
    var reclaimEstimate: UInt64?
}

struct TrashService {
    let ledger: Ledger
    let primaryVolume: String
    let fixtureTrash: URL?

    func move(
        _ items: [TrashCandidate],
        roots: [String],
        extraConfirmed: Bool,
        revalidate: (UInt64, Bool) throws -> Void
    ) -> CleanupReport {
        let batch = UUID()
        let primaryDevice = (try? PathIdentity.read(primaryVolume))?.device
        var seen = Set<String>()
        let sortedPaths = items.map(\.path).sorted()
        let selectedPaths = Set(sortedPaths)
        var selectedParents = Set<String>()
        for path in sortedPaths {
            var parent = SafePath.parent(of: path)
            while parent != "/" && !parent.isEmpty {
                if selectedPaths.contains(parent) { selectedParents.insert(parent) }
                parent = SafePath.parent(of: parent)
            }
        }

        let results = items.map { candidate -> CleanupResult in
            do {
                guard candidate.path != "/", roots.contains(where: { SafePath.within(candidate.path, $0) }),
                      !selectedParents.contains(candidate.path), seen.insert(candidate.path).inserted else {
                    throw OperationError("The path is outside the scan or overlaps another selected item.")
                }
                try SafePath.checkParents(candidate.path)
                let identity = try PathIdentity.read(candidate.path)
                let isRegularFile = identity.kind == UInt16(S_IFREG)
                guard identity.device == candidate.device, identity.inode == candidate.inode,
                      identity.isDirectory || isRegularFile else {
                    throw OperationError("This path no longer refers to the reviewed item.")
                }
                guard extraConfirmed || (candidate.extraReason == nil && identity.device == primaryDevice) else {
                    throw OperationError("This item requires extra confirmation.")
                }

                let source = URL(fileURLWithPath: candidate.path)
                let trash = try trashDirectory(for: source)
                try SafePath.checkParents(trash.appendingPathComponent("item").path)
                guard try PathIdentity.read(trash.path).device == identity.device else {
                    throw OperationError("Heft could not verify a Trash folder on this volume.")
                }
                guard !SafePath.within(source.path, trash.path), !SafePath.within(trash.path, source.path) else {
                    throw OperationError("This path overlaps the Trash. Use the separate Empty Trash action.")
                }
                var entry = LedgerItem(batch: batch, date: .now, originalPath: candidate.path,
                                       allocatedBytes: candidate.bytes, ruleID: candidate.ruleID,
                                       originalIdentity: identity)
                try ledger.save(entry)
                var moved = false
                do {
                    try revalidate(candidate.id, extraConfirmed)
                    try SafePath.checkParents(candidate.path)
                    guard try PathIdentity.read(candidate.path) == identity else {
                        throw OperationError("The item changed during the safety check.")
                    }
                    let result = try moveToTrash(source, in: trash, recordID: entry.id)
                    moved = true
                    guard let result, SafePath.parent(of: result.path) == trash.path else {
                        throw OperationError("The move returned an unverified Trash location. Check the item in Finder.")
                    }
                    try SafePath.checkParents(result.path)
                    let trashedIdentity = try PathIdentity.read(result.path)
                    guard trashedIdentity == identity else {
                        throw OperationError("The Trash item has a different identity. Check the item in Finder.")
                    }
                    entry.trashPath = result.path
                    entry.trashedIdentity = trashedIdentity
                    entry.reclaimEstimate = candidate.estimate
                    entry.state = .trashed
                    try ledger.save(entry)
                    return .init(path: candidate.path, message: "Moved to Trash", item: entry)
                } catch {
                    if !moved, (try? PathIdentity.read(candidate.path)) == identity {
                        entry.state = .failed
                        try? ledger.save(entry)
                    }
                    throw error
                }
            } catch {
                return .init(path: candidate.path, message: error.localizedDescription, item: nil)
            }
        }
        return .init(title: "Move to Trash", results: results)
    }

    func restore(_ ids: [UUID], alongside: Bool) -> [CleanupResult] {
        ids.map { id in
            runRecordedAction(id) { entry, source in
                let destination = alongside
                    ? try alongsidePath(entry.originalPath)
                    : entry.originalPath
                try SafePath.checkParents(destination, create: true)
                let parentDevice = try PathIdentity.read(SafePath.parent(of: destination)).device
                guard parentDevice == entry.originalIdentity.device else {
                    throw OperationError("The original volume is unavailable.")
                }
                entry.state = .restoring
                entry.restoredPath = destination
                try ledger.save(entry)
                do {
                    try verifyTrashIdentity(entry, at: source.path)
                    try SafePath.renameExclusively(source.path, to: destination)
                } catch {
                    if (try? PathIdentity.read(source.path)) == entry.trashedIdentity {
                        entry.state = .trashed
                        entry.restoredPath = nil
                        try ledger.save(entry)
                    }
                    if let error = error as? POSIXError, error.code == .EEXIST || error.code == .ENOTEMPTY {
                        throw OperationError("The original path is occupied. Choose Restore Alongside to keep both.")
                    }
                    throw error
                }
                entry.state = .restored
                return alongside ? "Restored alongside the existing item" : "Restored"
            }
        }
    }

    func empty(_ ids: [UUID]) -> [CleanupResult] {
        ids.map { id in
            runRecordedAction(id) { entry, source in
                entry.state = .emptying
                try ledger.save(entry)
                try verifyTrashIdentity(entry, at: source.path)
                try FileManager.default.removeItem(at: source)
                entry.state = .emptied
                return "Emptied from Trash"
            }
        }
    }

    private func runRecordedAction(
        _ id: UUID, perform: (inout LedgerItem, URL) throws -> String
    ) -> CleanupResult {
        var path = "Trash entry \(id)"
        do {
            guard var entry = try ledger.item(id: id) else {
                throw OperationError("The ledger entry is unavailable.")
            }
            path = entry.originalPath
            guard entry.state == .trashed, let trashPath = entry.trashPath else {
                throw OperationError("This item is no longer available to restore or empty.")
            }
            let source = URL(fileURLWithPath: trashPath)
            let trash = try trashDirectory(for: source)
            guard SafePath.parent(of: trashPath) == trash.path else {
                throw OperationError("This location is no longer a verified Trash folder.")
            }
            try verifyTrashIdentity(entry, at: trashPath)
            let message = try perform(&entry, source)
            try ledger.save(entry)
            return .init(path: path, message: message, item: entry)
        } catch {
            return .init(path: path, message: error.localizedDescription, item: nil)
        }
    }

    private func verifyTrashIdentity(_ item: LedgerItem, at path: String) throws {
        try SafePath.checkParents(path)
        guard let expected = item.trashedIdentity, try PathIdentity.read(path) == expected else {
            throw OperationError("The Trash path no longer refers to the recorded item.")
        }
    }

    private func moveToTrash(_ source: URL, in trash: URL, recordID: UUID) throws -> URL? {
        #if HEFT_FIXTURE
        if fixtureTrash != nil {
            let destination = trash.appendingPathComponent(recordID.uuidString)
            try SafePath.renameExclusively(source.path, to: destination.path)
            return destination
        }
        #endif
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &resultingURL)
        return resultingURL as URL?
    }

    private func trashDirectory(for source: URL) throws -> URL {
        #if HEFT_FIXTURE
        if let fixtureTrash { return fixtureTrash }
        #endif
        return try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                           appropriateFor: source, create: false)
    }

    private func alongsidePath(_ path: String) throws -> String {
        let source = URL(fileURLWithPath: path)
        let name = source.deletingPathExtension().lastPathComponent
        let extensionText = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
        let base = SafePath.parent(of: path) + "/" + name
        for index in 1...100 {
            let suffix = index == 1 ? " (restored)" : " (restored \(index))"
            let candidate = base + suffix + extensionText
            do {
                _ = try PathIdentity.read(candidate)
            } catch let error as POSIXError where error.code == .ENOENT {
                return candidate
            }
        }
        throw OperationError("Heft could not find an unused name for the restored item.")
    }
}
