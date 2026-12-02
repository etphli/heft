import CryptoKit
import Darwin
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

struct TrashSnapshot: Codable, Equatable, Sendable {
    let digest: Data
    let allocatedBytes: UInt64
    let rootChangeTime: [UInt64]
    let rootLinks: UInt64

    func sameContents(as other: Self) -> Bool {
        // A same-volume rename can update the root's change time.
        digest == other.digest && allocatedBytes == other.allocatedBytes
    }
}

struct CleanupResult: Identifiable, Sendable {
    let id = UUID()
    let path: String
    let message: String
    let item: LedgerItem?
    var reviewedBytes: UInt64?
    var partiallyEmptied = false

    var succeeded: Bool { item != nil }
}

struct CleanupReport: Sendable {
    let title: String
    let results: [CleanupResult]
    var freeSpaceDelta: Int64?
    var reclaimEstimate: UInt64?
    var restoredBytes: UInt64?
}

struct EmptyTrashPreview: Identifiable, Sendable {
    let id = UUID()
    let items: [Item]
    let skipped: [CleanupResult]

    struct Item: Identifiable, Sendable {
        let id: UUID
        let originalPath: String
        let trashPath: String
        let device: UInt64
        let snapshot: TrashSnapshot
    }
}

struct TrashService {
    let ledger: Ledger
    let primaryVolume: String
    let fixtureTrash: URL?
    #if HEFT_FIXTURE
    var beforeRemovingFixturePath: ((String) throws -> Void)?
    var afterMovingFixturePath: ((String) throws -> Void)?
    #endif

    func entries(before: Date? = nil) throws -> [LedgerItem] {
        try ledger.entries(before: before).map { try reconcile($0) }
    }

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
                let reviewed: TrashSnapshot
                do {
                    entry.moveSourceParentIdentity = try PathIdentity.read(SafePath.parent(of: source.path))
                    reviewed = try TrashTree.inspect(source.path, expected: identity,
                                                    expectedParent: entry.moveSourceParentIdentity)
                    entry.actionSnapshot = reviewed
                    entry.moveTrashDirectory = trash.path
                    entry.moveTrashIdentity = try PathIdentity.read(trash.path)
                    entry.reclaimEstimate = candidate.estimate
                    // The snapshot holds no descriptors when the core checks for open files.
                    try revalidate(candidate.id, extraConfirmed)
                    try ledger.save(entry)
                    guard try TrashTree.inspect(source.path, expected: identity,
                                                expectedParent: entry.moveSourceParentIdentity) == reviewed else {
                        throw OperationError("The item changed during the safety check.")
                    }
                    try SafePath.checkParents(trash.path + "/item")
                    guard try PathIdentity.read(trash.path) == entry.moveTrashIdentity else {
                        throw OperationError("The verified Trash folder changed during the safety check.")
                    }
                } catch {
                    entry.state = .failed
                    entry.actionSnapshot = nil
                    try? ledger.save(entry)
                    throw error
                }
                do {
                    let result = try moveToTrash(source, in: trash, recordID: entry.id)
                    guard let result, SafePath.parent(of: result.path) == trash.path else {
                        throw OperationError("Heft could not verify the moved item in Trash.")
                    }
                    entry.trashPath = result.path
                    try ledger.save(entry)
                    #if HEFT_FIXTURE
                    try afterMovingFixturePath?(result.path)
                    #endif
                    let moved = try? TrashTree.inspect(result.path, expected: identity,
                                                       expectedParent: entry.moveTrashIdentity)
                    guard moved?.sameContents(as: reviewed) == true else {
                        guard try verifiedTrashDirectory(for: result.path) == entry.moveTrashIdentity,
                              try checkedIdentity(result.path) == identity else {
                            throw OperationError("Heft could not verify the moved item in Trash.")
                        }
                        let reason = moved == nil ? Self.unverifiedMove : "The item changed during the move."
                        return returnUnverifiedMove(&entry, from: result.path, reason: reason)
                    }
                    recordMove(&entry, at: result.path)
                    return complete(entry, message: "Moved to Trash")
                } catch {
                    if let recovered = try? reconcile(entry), recovered.state == .trashed {
                        if recovered.requiresMoveRecovery == true {
                            return moveRecoveryResult(recovered, reason: Self.unverifiedMove)
                        }
                        return .init(path: candidate.path, message: "Moved to Trash", item: recovered)
                    }
                    if (try? checkedIdentity(candidate.path)) != identity {
                        throw OperationError("Heft could not verify the move. Check the entry in History, the original location, and Finder’s Trash.")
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
                let snapshot = try TrashTree.inspect(source, expected: entry.originalIdentity)
                entry.state = .restoring
                entry.restoredPath = destination
                entry.actionSnapshot = snapshot
                try ledger.save(entry)
                do {
                    try verifyTrashIdentity(entry, at: source)
                    try SafePath.renameExclusively(source, to: destination)
                } catch {
                    _ = try? reconcile(entry)
                    if let code = posixCode(of: error), code == .EEXIST || code == .ENOTEMPTY {
                        throw OperationError("The original path is occupied. Choose Restore Alongside to keep both.")
                    }
                    throw error
                }
                entry.state = .restored
                entry.actionSnapshot = nil
                let message = alongside ? "Restored alongside the existing item" : "Restored"
                return complete(entry, message: message, reviewedBytes: snapshot.allocatedBytes)
            }
        }
    }

    func previewEmpty(_ ids: [UUID]) throws -> EmptyTrashPreview {
        var items: [EmptyTrashPreview.Item] = []
        var skipped: [CleanupResult] = []
        for id in ids {
            let recorded = try ledger.item(id: id)
            do {
                guard let recorded else { throw OperationError("The ledger entry is unavailable.") }
                let (entry, path) = try availableItem(recorded)
                guard entry.canEmpty else { throw Self.moveNeedsRecovery }
                items.append(.init(id: id, originalPath: entry.originalPath, trashPath: path,
                                   device: entry.originalIdentity.device,
                                   snapshot: try TrashTree.inspect(path, expected: entry.originalIdentity)))
            } catch {
                skipped.append(.init(path: recorded?.originalPath ?? "Trash entry \(id)",
                                     message: error.localizedDescription, item: nil))
            }
        }
        return .init(items: items, skipped: skipped)
    }

    func empty(_ preview: EmptyTrashPreview) -> [CleanupResult] {
        let results = preview.items.map { reviewed in
            runRecordedAction(reviewed.id, reportedPath: reviewed.originalPath) { entry, source in
                guard entry.canEmpty else { throw Self.moveNeedsRecovery }
                guard reviewed.trashPath == source else { throw Self.stalePreview }
                let tree: TrashTree
                do {
                    tree = try TrashTree.planRemoval(source, expected: entry.originalIdentity)
                } catch {
                    throw Self.stalePreview
                }
                guard tree.snapshot == reviewed.snapshot else { throw Self.stalePreview }
                entry.state = .emptying
                entry.actionSnapshot = reviewed.snapshot
                try ledger.save(entry)
                var progress = TrashTree.RemovalProgress()
                do {
                    #if HEFT_FIXTURE
                    try tree.remove(at: source, progress: &progress, beforeRemoving: beforeRemovingFixturePath)
                    #else
                    try tree.remove(at: source, progress: &progress)
                    #endif
                } catch {
                    if progress.removedAny {
                        return .init(path: entry.originalPath,
                                     message: "Empty removed some files before stopping. Check what remains in Finder’s Trash.",
                                     item: nil, partiallyEmptied: true)
                    }
                    if let recovered = try? reconcile(entry), recovered.state == .trashed {
                        throw OperationError("The item is still in Trash. \(error.localizedDescription)")
                    }
                    throw OperationError("Heft stopped before deleting any files. Check the item’s location and contents in Finder.")
                }
                entry.state = .emptied
                entry.actionSnapshot = nil
                return complete(entry, message: "Emptied from Trash",
                                reviewedBytes: min(reviewed.snapshot.allocatedBytes,
                                                   entry.reclaimEstimate ?? reviewed.snapshot.allocatedBytes))
            }
        }
        return results + preview.skipped
    }

    private static let stalePreview = OperationError("The Trash item changed. Review a new Empty Trash preview before trying again.")
    private static let unverifiedMove = "Heft could not verify the item’s contents after the move."
    private static let moveNeedsRecovery = OperationError("\(unverifiedMove) Restore it from History.")

    private func runRecordedAction(
        _ id: UUID, reportedPath: String? = nil, perform: (inout LedgerItem, String) throws -> CleanupResult
    ) -> CleanupResult {
        var path = reportedPath ?? "Trash entry \(id)"
        do {
            guard let recorded = try ledger.item(id: id) else { throw OperationError("The ledger entry is unavailable.") }
            path = recorded.originalPath
            var (entry, source) = try availableItem(recorded)
            return try perform(&entry, source)
        } catch {
            return .init(path: path, message: error.localizedDescription, item: nil)
        }
    }

    private func availableItem(_ recorded: LedgerItem) throws -> (LedgerItem, String) {
        let entry = try reconcile(recorded)
        guard entry.state == .trashed, let path = entry.trashPath else {
            throw OperationError("This item is unavailable for this action. Check its status in the cleanup ledger.")
        }
        try verifyTrashIdentity(entry, at: path)
        return (entry, path)
    }

    private func complete(_ entry: LedgerItem, message: String, reviewedBytes: UInt64? = nil) -> CleanupResult {
        var message = message
        do { try ledger.save(entry) }
        catch { message += ". Heft could not save the result to the cleanup ledger." }
        return .init(path: entry.originalPath, message: message, item: entry, reviewedBytes: reviewedBytes)
    }

    private func returnUnverifiedMove(_ entry: inout LedgerItem, from path: String, reason: String) -> CleanupResult {
        entry.state = .returning
        entry.requiresMoveRecovery = true
        do {
            try ledger.save(entry)
            try TrashTree.renameBack(from: path, for: entry)
        } catch {
            // Reconcile the actual paths even if the return could not complete.
        }
        return moveRecoveryResult((try? reconcile(entry)) ?? entry, reason: reason)
    }

    private func moveRecoveryResult(_ entry: LedgerItem, reason: String) -> CleanupResult {
        let message: String
        switch entry.state {
        case .returned:
            message = "\(reason) Heft returned it to its original location."
        case .trashed:
            message = "\(reason) The item is still in Trash. Restore it from History."
        default:
            message = "\(reason) Check the entry in History, the original location, and Finder’s Trash."
        }
        return .init(path: entry.originalPath, message: message, item: nil)
    }

    private func reconcile(_ recorded: LedgerItem) throws -> LedgerItem {
        var entry = recorded
        switch entry.state {
        case .moving:
            do {
                let source = try checkedIdentity(entry.originalPath)
                if source == entry.originalIdentity, entry.trashPath == nil {
                    entry.state = .failed
                } else {
                    guard let directory = entry.moveTrashDirectory, let identity = entry.moveTrashIdentity,
                          let expected = entry.actionSnapshot,
                          source != entry.originalIdentity,
                          try verifiedTrashDirectory(for: directory + "/item") == identity else { return entry }
                    let path: String
                    if let named = entry.trashPath {
                        guard SafePath.parent(of: named) == directory else { return entry }
                        path = named
                    } else {
                        guard entry.originalIdentity.isDirectory || expected.rootLinks == 1 else { return entry }
                        let paths = try FileManager.default.contentsOfDirectory(atPath: directory).map { directory + "/" + $0 }
                        let matches = paths.filter { (try? checkedIdentity($0)) == entry.originalIdentity }
                        guard matches.count == 1, let match = matches.first else { return entry }
                        path = match
                    }
                    let found = try TrashTree.inspect(path, expected: entry.originalIdentity, expectedParent: identity)
                    if !found.sameContents(as: expected) { entry.requiresMoveRecovery = true }
                    recordMove(&entry, at: path)
                }
            } catch { return recorded }
        case .returning:
            guard let path = entry.trashPath, let folder = entry.moveTrashIdentity,
                  let originalParent = entry.moveSourceParentIdentity else { return entry }
            do {
                guard try verifiedTrashDirectory(for: path) == folder else { return entry }
                let inTrash = try checkedIdentity(path)
                let original = try checkedIdentity(entry.originalPath)
                if inTrash == nil, original == entry.originalIdentity,
                   try PathIdentity.read(SafePath.parent(of: entry.originalPath)) == originalParent {
                    entry.state = .returned
                } else if inTrash == entry.originalIdentity, original != entry.originalIdentity {
                    recordMove(&entry, at: path)
                } else {
                    return entry
                }
            } catch { return recorded }
        case .emptying, .restoring:
            guard let path = entry.trashPath, let identity = entry.trashedIdentity else { return entry }
            do {
                let folder = try verifiedTrashDirectory(for: path)
                guard folder.device == identity.device,
                      entry.moveTrashIdentity == nil || entry.moveTrashIdentity == folder else { return entry }
                let source = try checkedIdentity(path)
                if source == identity {
                    if let expected = entry.actionSnapshot {
                        guard try TrashTree.inspect(path, expected: identity) == expected else { return entry }
                    } else if entry.state == .emptying {
                        return entry
                    }
                    entry.restoredPath = nil
                    entry.state = .trashed
                } else if source == nil, entry.state == .restoring, let destination = entry.restoredPath,
                          try checkedIdentity(destination) == identity {
                    if let expected = entry.actionSnapshot {
                        guard try TrashTree.inspect(destination, expected: identity).sameContents(as: expected) else { return entry }
                    }
                    entry.state = .restored
                } else {
                    return entry
                }
            } catch { return recorded }
        default:
            return entry
        }
        entry.actionSnapshot = nil
        try ledger.save(entry)
        return entry
    }

    private func recordMove(_ entry: inout LedgerItem, at path: String) {
        entry.trashPath = path
        entry.trashedIdentity = entry.originalIdentity
        entry.actionSnapshot = nil
        entry.state = .trashed
    }

    private func checkedIdentity(_ path: String) throws -> PathIdentity? {
        do {
            try SafePath.checkParents(path)
            return try PathIdentity.read(path)
        } catch where posixCode(of: error) == .ENOENT {
            return nil
        }
    }

    private func verifiedTrashDirectory(for path: String) throws -> PathIdentity {
        let folder = try trashDirectory(for: URL(fileURLWithPath: path))
        guard SafePath.parent(of: path) == folder.path else {
            throw OperationError("This location is no longer a verified Trash folder.")
        }
        try SafePath.checkParents(path)
        return try PathIdentity.read(folder.path)
    }

    private func verifyTrashIdentity(_ item: LedgerItem, at path: String) throws {
        let folder = try verifiedTrashDirectory(for: path)
        guard let expected = item.trashedIdentity, folder.device == expected.device,
              item.moveTrashIdentity == nil || item.moveTrashIdentity == folder else {
            throw OperationError("The recorded Trash folder is unavailable.")
        }
        guard let current = try checkedIdentity(path) else {
            throw OperationError("The item is missing from its recorded Trash location.")
        }
        guard current == expected else {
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
            } catch where posixCode(of: error) == .ENOENT {
                return candidate
            }
        }
        throw OperationError("Heft could not find an unused name for the restored item.")
    }
}

private struct TrashTree {
    let snapshot: TrashSnapshot
    private let root: Node
    private let parentIdentity: PathIdentity

    static func inspect(_ path: String, expected: PathIdentity, expectedParent: PathIdentity? = nil) throws -> TrashSnapshot {
        try capture(path, expected: expected, expectedParent: expectedParent, keepChildren: false).snapshot
    }

    static func planRemoval(_ path: String, expected: PathIdentity) throws -> Self {
        try capture(path, expected: expected, keepChildren: true)
    }

    static func renameBack(from path: String, for entry: LedgerItem) throws {
        try withParent(of: path) { trash, name in
            try withParent(of: entry.originalPath) { original, originalName in
                guard try Version.read(trash).identity == entry.moveTrashIdentity,
                      try Version.read(original).identity == entry.moveSourceParentIdentity,
                      try Version.read(trash, name: name).identity == entry.originalIdentity else {
                    throw changed
                }
                guard renameatx_np(trash, name, original, originalName, UInt32(RENAME_EXCL)) == 0 else {
                    throw posixError()
                }
            }
        }
    }

    func remove(at path: String, progress: inout RemovalProgress,
                beforeRemoving: ((String) throws -> Void)? = nil) throws {
        try Self.withParent(of: path) { parent, _ in
            guard try Version.read(parent).identity == parentIdentity else { throw Self.changed }
            let removal = VerifiedRemoval(beforeRemoving: beforeRemoving)
            try root.remove(at: path, from: parent, using: removal, progress: &progress)
        }
    }

    struct RemovalProgress {
        fileprivate var unlinked = [UInt64: UInt64]()
        fileprivate(set) var removedAny = false
    }

    private static func capture(
        _ path: String, expected: PathIdentity, expectedParent: PathIdentity? = nil, keepChildren: Bool
    ) throws -> Self {
        try withParent(of: path) { parent, name in
            let parentIdentity = try Version.read(parent).identity
            let version = try Version.read(parent, name: name)
            guard version.identity == expected, parentIdentity.device == expected.device,
                  expectedParent == nil || parentIdentity == expectedParent else { throw changed }
            var scan = Scan(device: expected.device, keepChildren: keepChildren)
            let root = try scan.visit(parent: parent, name: name, version: version, isRoot: true)
            guard try Version.read(parent, name: name) == version,
                  try PathIdentity.read(SafePath.parent(of: path)) == parentIdentity else { throw changed }
            let snapshot = TrashSnapshot(digest: Data(scan.hash.finalize()), allocatedBytes: scan.bytes,
                                         rootChangeTime: version.changeTime, rootLinks: version.links)
            return .init(snapshot: snapshot, root: root, parentIdentity: parentIdentity)
        }
    }

    private static func withParent<T>(of path: String, _ run: (Int32, String) throws -> T) throws -> T {
        try SafePath.checkParents(path)
        // Named access can be permitted even when macOS denies listing the user's Trash.
        let fd = open(SafePath.parent(of: path), O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        return try run(fd, (path as NSString).lastPathComponent)
    }

    private static func withDirectory<T>(parent: Int32, name: String, _ run: (Int32) throws -> T) throws -> T {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        return try run(fd)
    }

    private static let changed = OperationError("The item changed while Heft was checking it.")

    private struct Scan {
        let device: UInt64
        let keepChildren: Bool
        var hash = SHA256()
        var bytes: UInt64 = 0
        var seenHardLinks = Set<UInt64>()

        mutating func visit(parent: Int32, name: String, version: Version, isRoot: Bool = false) throws -> Node {
            guard version.identity.device == device else {
                throw OperationError("The item contains a directory from another volume.")
            }
            if version.identity.isDirectory || version.links == 1 || seenHardLinks.insert(version.identity.inode).inserted {
                bytes = totalBytes([bytes, version.allocatedBytes])
            }
            // Names are NUL-delimited and sorted by their UTF-8 bytes. Directory entries include a child count.
            if !isRoot { hash.update(data: Data(name.utf8)) }
            hash.update(data: Data([0]))
            add(version.fields)
            add([version.links])
            if !isRoot { add(version.changeTime) }
            var children: [Node] = []
            if version.identity.isDirectory {
                try TrashTree.withDirectory(parent: parent, name: name) { fd in
                    guard try Version.read(fd) == version else { throw changed }
                    let names = try Self.names(in: fd)
                    add([UInt64(names.count)])
                    if keepChildren { children.reserveCapacity(names.count) }
                    for child in names {
                        let childVersion = try Version.read(fd, name: child)
                        let node = try visit(parent: fd, name: child, version: childVersion)
                        if keepChildren { children.append(node) }
                    }
                    guard try Version.read(fd) == version else { throw changed }
                }
            }
            return .init(name: name, version: version, children: children)
        }

        private mutating func add(_ values: [UInt64]) {
            let encoded = values.map(\.littleEndian)
            encoded.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }

        private static func names(in fd: Int32) throws -> [String] {
            let copy = dup(fd)
            guard copy >= 0 else { throw posixError() }
            guard let directory = fdopendir(copy) else {
                let error = posixError()
                close(copy)
                throw error
            }
            defer { closedir(directory) }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw posixError() }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingUTF8: $0) }
                }
                guard let name else { throw OperationError("The folder contains a filename Heft could not verify.") }
                if name != "." && name != ".." { names.append(name) }
            }
            return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }
    }

    private struct Node {
        let name: String
        let version: Version
        let children: [Node]

        func remove(at path: String, from parent: Int32, using removal: VerifiedRemoval,
                    progress: inout RemovalProgress) throws {
            let current = try Version.read(parent, name: name)
            let priorUnlinks = progress.unlinked[version.identity.inode, default: 0]
            guard version.matches(current, afterUnlinking: priorUnlinks) else { throw changed }
            if version.identity.isDirectory {
                try TrashTree.withDirectory(parent: parent, name: name) { fd in
                    guard try Version.read(fd) == current else { throw changed }
                    for child in children {
                        try child.remove(at: path + "/" + child.name, from: fd, using: removal, progress: &progress)
                    }
                    try removal.remove(at: path, from: parent, name: name) {
                        $0.identity == version.identity
                    }
                }
            } else {
                try removal.remove(at: path, from: parent, name: name) { $0 == current }
                if version.links > 1 { progress.unlinked[version.identity.inode] = priorUnlinks + 1 }
            }
            progress.removedAny = true
        }
    }

    private final class VerifiedRemoval: NSObject, FileManagerDelegate {
        private let manager = FileManager()
        private let beforeRemoving: ((String) throws -> Void)?
        private var allow: ((URL) throws -> Bool)?
        private var approved = false
        private var refused = false

        init(beforeRemoving: ((String) throws -> Void)?) {
            self.beforeRemoving = beforeRemoving
            super.init()
            manager.delegate = self
        }

        func remove(at path: String, from parent: Int32, name: String,
                    matching matches: @escaping (Version) -> Bool) throws {
            let parentIdentity = try Version.read(parent).identity
            approved = false
            refused = false
            allow = { url in
                // Directory children have their own calls. Veto every unexpected descendant.
                guard url.path.utf8.elementsEqual(path.utf8) else { return false }
                try SafePath.checkParents(path)
                guard try PathIdentity.read(SafePath.parent(of: path)) == parentIdentity else { return false }
                return try matches(Version.read(parent, name: name))
            }
            defer { allow = nil }
            try beforeRemoving?(path)
            try manager.removeItem(at: URL(fileURLWithPath: path, isDirectory: false))
            guard approved, !refused else { throw changed }
        }

        func fileManager(_ fileManager: FileManager, shouldRemoveItemAt url: URL) -> Bool {
            guard let allow, (try? allow(url)) == true else {
                refused = true
                return false
            }
            approved = true
            return true
        }
    }

    private struct Version: Equatable {
        let identity: PathIdentity
        let fields: [UInt64]
        let changeTime: [UInt64]
        let links: UInt64
        let allocatedBytes: UInt64

        static func read(_ fd: Int32, name: String? = nil) throws -> Self {
            var info = stat()
            let result = if let name { fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) } else { fstat(fd, &info) }
            guard result == 0 else { throw posixError() }
            let identity = PathIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino,
                                        kind: info.st_mode & UInt16(S_IFMT))
            let bytes = UInt64(clamping: info.st_blocks) * 512
            let links = UInt64(info.st_nlink)
            return .init(identity: identity,
                         fields: [identity.device, identity.inode, UInt64(info.st_mode), UInt64(info.st_flags),
                                  UInt64(info.st_uid), UInt64(info.st_gid), UInt64(bitPattern: info.st_size), bytes,
                                  UInt64(bitPattern: Int64(info.st_birthtimespec.tv_sec)),
                                  UInt64(bitPattern: Int64(info.st_birthtimespec.tv_nsec)),
                                  UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)),
                                  UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec))],
                         changeTime: [UInt64(bitPattern: Int64(info.st_ctimespec.tv_sec)),
                                      UInt64(bitPattern: Int64(info.st_ctimespec.tv_nsec))],
                         links: links, allocatedBytes: bytes)
        }

        func matches(_ current: Self, afterUnlinking count: UInt64) -> Bool {
            if count == 0 { return self == current }
            // Unlinking another name updates the shared inode's link count and change time.
            return fields == current.fields && links > count && current.links == links - count
        }
    }
}
