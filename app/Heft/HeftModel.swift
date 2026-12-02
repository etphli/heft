import AppKit
import Foundation
import Observation
import ServiceManagement
#if !HEFT_FIXTURE
import HeftKit
#endif

struct SelectedRecommendations: Identifiable {
    let id = UUID()
    let candidates: [TrashCandidate]
    let snapshot: HeftSnapshot
}

@MainActor @Observable
final class HeftModel {
    typealias RecommendationCheck = (snapshot: HeftSnapshot, items: [Recommendation], rules: [RuleSummary],
                                     matchedRules: [String: String])
    typealias CheckRecommendations = @Sendable (HeftSnapshot, HeftScanControl) async throws -> RecommendationCheck
    private typealias Index = @Sendable (HeftScanControl, @escaping @Sendable (ScanProgress) -> Void) async throws -> HeftSnapshot

    enum Tab: String, CaseIterable {
        case map = "Map", cleanup = "Cleanup", rules = "Rules", history = "History"

        var symbol: String {
            switch self {
            case .map: "square.grid.2x2"
            case .cleanup: "tray"
            case .rules: "list.bullet.rectangle"
            case .history: "clock.arrow.circlepath"
            }
        }
    }

    let worker: HeftWorker
    let fixture: Bool
    let defaultRoots: [String]
    private let defaults: UserDefaults?
    private let checkRecommendations: CheckRecommendations
    private var hasStarted = false
    private var pendingResumeScan = false
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var watchedRoots: [String] = []
    @ObservationIgnored private var dirtyPaths = Set<String>()
    @ObservationIgnored private var mayRefreshSnapshot = false
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var notificationService: LowSpaceNotifications?
    @ObservationIgnored private var lowSpaceGate = LowSpaceGate()
    @ObservationIgnored private var postingNotification = false
    @ObservationIgnored private var openWindow: (() -> Void)?
    @ObservationIgnored private var requestedCleanupPath: String?

    var tab = Tab.map
    var roots: [String]
    private(set) var disabledRules: [String]
    private(set) var ignoredPaths: [String]
    private(set) var allowGenericBuilds = false
    private(set) var volume: VolumeReading?
    private(set) var snapshot: HeftSnapshot?
    private(set) var recommendations: [Recommendation] = []
    private(set) var recommendationRevision: UInt64 = 0
    private(set) var matchedRules: [String: String] = [:]
    private(set) var rules: [RuleSummary] = []
    private(set) var progress: ScanProgress?
    private(set) var scannedAt: Date?
    private(set) var control: HeftScanControl?
    private(set) var checkingRecommendations = false
    private(set) var refreshingChanges = false
    private(set) var cancelRequested = false
    private(set) var changingFiles = false
    private(set) var entries: [LedgerItem] = []
    private(set) var hasEarlierEntries = false
    private(set) var history = HistoryData()
    private(set) var permissionRestricted = false
    private(set) var notificationEnabled = false
    private(set) var refreshEnabled = true
    private(set) var loginStatus = SMAppService.Status.notRegistered
    private(set) var lowSpaceGB = 10
    private(set) var lowSpacePercent = 8

    var error: String?
    var selected = Set<UInt64>()
    var highlightedPath: String?
    var report: CleanupReport?
    var preview: SelectedRecommendations?

    nonisolated static func assessRecommendations(
        _ indexed: HeftSnapshot, _ control: HeftScanControl
    ) async throws -> RecommendationCheck {
        try await Task.detached {
            let snapshot = try indexed.checkRecommendations(control: control)
            let items = try snapshot.recommendations()
            let matches = Dictionary(items.map { ($0.path, $0.ruleID) }, uniquingKeysWith: { first, _ in first })
            return (snapshot, items, try snapshot.rules(), matches)
        }.value
    }

    init(checkRecommendations: @escaping CheckRecommendations = { indexed, control in
        try await HeftModel.assessRecommendations(indexed, control)
    }) {
        self.checkRecommendations = checkRecommendations
        #if HEFT_FIXTURE
        fixture = true
        defaults = nil
        disabledRules = []
        ignoredPaths = []
        do {
            let workspace = try FixtureWorkspace.create()
            let paths = [workspace.root.path]
            roots = paths
            defaultRoots = paths
            worker = HeftWorker(dataDirectory: workspace.location, volumePath: workspace.root.path,
                                fixtureTrash: workspace.trash)
        } catch {
            roots = []
            defaultRoots = []
            worker = HeftWorker(dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                volumePath: "/nonexistent")
            self.error = error.localizedDescription
        }
        #else
        fixture = false
        let preferences = UserDefaults.standard
        defaults = preferences
        let home = NSHomeDirectory()
        let paths = [home, "/Applications", "/Library", "/usr/local", "/opt"]
            .filter { FileManager.default.fileExists(atPath: $0) }
        defaultRoots = paths
        roots = preferences.stringArray(forKey: "scanRoots") ?? paths
        disabledRules = preferences.stringArray(forKey: "disabledRules") ?? []
        ignoredPaths = preferences.stringArray(forKey: "ignoredPaths") ?? []
        allowGenericBuilds = preferences.bool(forKey: "allowGenericBuilds")
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        worker = HeftWorker(dataDirectory: appSupport.appendingPathComponent("Heft"),
                            volumePath: "/System/Volumes/Data")
        notificationEnabled = preferences.bool(forKey: "notifications")
        refreshEnabled = preferences.object(forKey: "backgroundRefresh") as? Bool ?? true
        lowSpaceGB = min(100, max(0, preferences.object(forKey: "lowSpaceGB") as? Int ?? 10))
        lowSpacePercent = min(30, max(0, preferences.object(forKey: "lowSpacePercent") as? Int ?? 8))
        if let saved = preferences.data(forKey: "lowSpaceGate"),
           let gate = try? JSONDecoder().decode(LowSpaceGate.self, from: saved) { lowSpaceGate = gate }
        if supportsSystemIntegration {
            notificationService = LowSpaceNotifications { [weak self] path in self?.showCleanup(path) }
        }
        #endif
    }

    #if DEBUG && !HEFT_FIXTURE
    init(syntheticWorker: HeftWorker, roots: [String]) {
        self.worker = syntheticWorker
        self.roots = roots
        defaultRoots = roots
        fixture = true
        defaults = nil
        disabledRules = []
        ignoredPaths = []
        refreshEnabled = false
        checkRecommendations = { indexed, control in
            try await Self.assessRecommendations(indexed, control)
        }
    }
    #endif

    var supportsSystemIntegration: Bool {
        !fixture && Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    var scanning: Bool { control != nil }
    var pendingCandidates: [TrashCandidate] {
        recommendations.filter { selected.contains($0.id) && $0.state != .locked }.map { item in
            var conditions: [String] = []
            if item.state == .needsExtraConfirm {
                conditions.append("Rebuild: \(item.rebuildCost.lowercased()). \(item.confidence.capitalized) confidence. Git: \(item.git).")
            }
            if item.identity.device != volume?.device {
                conditions.append("A move involving another volume may copy the item")
            }
            return .init(id: item.id, path: item.path, ruleID: item.ruleID, bytes: item.allocatedBytes,
                         estimate: item.reclaimEstimateBytes, device: item.identity.device, inode: item.identity.inode,
                         extraReason: conditions.isEmpty ? nil : conditions.joined(separator: ". "))
        }
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        if !fixture {
            if supportsSystemIntegration { loginStatus = SMAppService.mainApp.status }
            pendingResumeScan = refreshEnabled && defaults?.stringArray(forKey: "lastIndexedRoots") == roots.sorted()
        }
        resumeIndexIfNeeded()
        await sampleVolume()
        await refreshEntries()
        if fixture, !roots.isEmpty { scan() }
        else if !fixture { checkPermissions() }
        poll = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(4)) }
                catch { return }
                self?.resumeIndexIfNeeded()
                await self?.sampleVolume()
                self?.refreshDirtyPaths()
            }
        }
    }

    private func resumeIndexIfNeeded() {
        guard pendingResumeScan, refreshEnabled, BackgroundPower.canRefresh, !scanning, !changingFiles else { return }
        pendingResumeScan = false
        scan()
    }

    func refreshVolume(record: Bool) async {
        do { volume = try await worker.readVolume(record: record) }
        catch { self.error = error.localizedDescription }
    }

    func scan() {
        guard !scanning, !changingFiles, !roots.isEmpty else { return }
        pendingResumeScan = false
        let roots = roots
        let disabled = disabledRules
        let ignored = ignoredPaths
        let worker = worker
        startScan { control, progress in
            try await worker.scan(roots: roots, disabledRules: disabled, ignoredPaths: ignored,
                                  control: control, progress: progress)
        }
    }

    private func startScan(refreshPaths: [String] = [], index: Index? = nil) {
        let active = HeftScanControl()
        control = active
        refreshingChanges = !refreshPaths.isEmpty
        invalidateRecommendations()
        progress = nil
        error = nil
        let relay = ProgressRelay { [weak self] update in
            Task { @MainActor in
                guard let self, self.control === active, !self.checkingRecommendations, !self.cancelRequested else { return }
                self.progress = update
            }
        }
        Task(priority: refreshPaths.isEmpty ? .userInitiated : .utility) {
            var indexedChanges = false
            defer {
                if control === active {
                    if !indexedChanges, refreshEnabled { dirtyPaths.formUnion(refreshPaths) }
                    finishScan()
                }
            }
            do {
                let indexed: HeftSnapshot
                if let index {
                    let scanned = try await index(active) { relay.deliver($0) }
                    guard control === active, !cancelRequested else { return }
                    indexed = configured(scanned)
                    indexedChanges = true
                    snapshot = indexed
                    mayRefreshSnapshot = true
                    defaults?.set(roots.sorted(), forKey: "lastIndexedRoots")
                    updateWatcher(for: indexed.roots.map(\.path))
                    let now = Date.now
                    scannedAt = now
                    recordHistory(for: indexed, indexedAt: now)
                } else {
                    guard let snapshot else { return }
                    indexed = snapshot
                }
                progress = nil
                checkingRecommendations = true
                let checked = try await checkRecommendations(indexed, active)
                guard control === active else { return }
                snapshot = checked.snapshot
                recommendations = checked.items
                matchedRules = checked.matchedRules
                recommendationRevision &+= 1
                rules = checked.rules
                if let path = requestedCleanupPath {
                    highlightedPath = recommendations.contains(where: { $0.path == path }) ? path : nil
                    requestedCleanupPath = nil
                }
                finishScan()
                if pendingRefresh == nil { refreshDirtyPaths() }
            } catch is CancellationError {
            } catch {
                guard control === active else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func recordHistory(for indexed: HeftSnapshot, indexedAt: Date) {
        Task(priority: .utility) {
            do {
                try await worker.recordScan(indexed)
                let updated = try await worker.history(roots: indexed.roots.map(\.path))
                if scannedAt == indexedAt { history = updated }
            } catch {
                if scannedAt == indexedAt { self.error = error.localizedDescription }
            }
        }
    }

    private func finishScan() {
        control = nil
        progress = nil
        checkingRecommendations = false
        refreshingChanges = false
        cancelRequested = false
    }

    func cancelScan() {
        guard let control else { return }
        cancelRequested = true
        control.cancel()
        if checkingRecommendations { finishScan() }
    }

    func setRecommendationSelected(_ id: UInt64, selected: Bool) {
        guard !scanning, !changingFiles,
              recommendations.contains(where: { $0.id == id && $0.state != .locked }) else { return }
        if selected { self.selected.insert(id) }
        else { self.selected.remove(id) }
    }

    func presentPreview() {
        guard let snapshot, !scanning, !changingFiles, !pendingCandidates.isEmpty else { return }
        preview = .init(candidates: pendingCandidates, snapshot: snapshot)
    }

    func move(_ request: SelectedRecommendations, extraConfirmed: Bool) {
        guard preview?.id == request.id, !scanning, !changingFiles,
              extraConfirmed || request.candidates.allSatisfy({ $0.extraReason == nil }) else { return }
        preview = nil
        changingFiles = true
        invalidateRecommendations()
        Task {
            defer { changingFiles = false }
            do {
                report = try await worker.move(request.candidates, snapshot: request.snapshot,
                                               extraConfirmed: extraConfirmed)
                await refreshEntries()
                await refreshVolume(record: true)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func previewEmpty(_ items: [LedgerItem]) async -> EmptyTrashPreview? {
        guard !scanning, !changingFiles, !items.isEmpty else { return nil }
        changingFiles = true
        defer { changingFiles = false }
        do {
            return try await worker.previewEmpty(items.map(\.id))
        } catch {
            self.error = error.localizedDescription
            await refreshEntries()
            return nil
        }
    }

    func act(_ action: TrashAction) {
        guard !scanning, !changingFiles else { return }
        changingFiles = true
        invalidateRecommendations()
        Task {
            defer { changingFiles = false }
            do {
                report = try await worker.actOnTrash(action)
                await refreshEntries()
                await refreshVolume(record: true)
                await refreshHistory()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func refreshEntries(older: Bool = false) async {
        do {
            let additional = try await worker.entries(before: older ? entries.last?.date : nil)
            entries = older ? entries + additional : additional
            hasEarlierEntries = additional.count == 300
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refreshHistory() async {
        do { history = try await worker.history(roots: snapshot?.roots.map(\.path) ?? roots) }
        catch { self.error = error.localizedDescription }
    }

    func setRule(_ id: String, enabled: Bool) {
        guard !scanning, !changingFiles, enabled == disabledRules.contains(id) else { return }
        disabledRules.removeAll { $0 == id }
        if !enabled { disabledRules.append(id) }
        defaults?.set(disabledRules, forKey: "disabledRules")
        if snapshot != nil { startScan() }
    }

    func setIgnore(_ path: String, ignored: Bool) {
        guard !scanning, !changingFiles, ignored != ignoredPaths.contains(path) else { return }
        ignoredPaths.removeAll { $0 == path }
        if ignored { ignoredPaths.append(path) }
        defaults?.set(ignoredPaths, forKey: "ignoredPaths")
        if snapshot != nil { startScan() }
    }

    func setAllowGenericBuilds(_ allowed: Bool) {
        guard !scanning, !changingFiles, allowed != allowGenericBuilds else { return }
        allowGenericBuilds = allowed
        defaults?.set(allowed, forKey: "allowGenericBuilds")
        if snapshot != nil { startScan() }
    }

    func setRoots(_ paths: [String]) {
        guard !fixture, !scanning, !changingFiles else { return }
        roots = paths
        pendingResumeScan = false
        defaults?.removeObject(forKey: "lastIndexedRoots")
        defaults?.set(paths, forKey: "scanRoots")
        snapshot = nil
        rules = []
        scannedAt = nil
        invalidateRecommendations()
        mayRefreshSnapshot = false
        updateWatcher(for: [])
    }

    func listPath(_ path: String) -> String {
        let root = roots.filter { SafePath.within(path, $0) }.max { $0.count < $1.count }
        let home = NSHomeDirectory()
        func abbreviate(_ value: String) -> String {
            SafePath.within(value, home) ? "~" + String(value.dropFirst(home.count)) : value
        }
        guard let root else { return reviewPath(abbreviate(path)) }
        let suffix = path.dropFirst(root.count).drop(while: { $0 == "/" })
        let base = fixture ? "Workspace" : root == home ? "~" : (root as NSString).lastPathComponent
        return reviewPath(suffix.isEmpty ? base : base + (base == "/" ? "" : "/") + suffix)
    }

    func checkPermissions() {
        #if !HEFT_FIXTURE
        guard !fixture else { return }
        let rawPath = "/Library/Application Support/com.apple.TCC"
        do { _ = try FileManager.default.contentsOfDirectory(atPath: rawPath); permissionRestricted = false }
        catch {
            let cocoa = error as NSError
            permissionRestricted = cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSFileReadNoPermissionError
        }
        #endif
    }

    func openPermissions() {
        guard !fixture, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        else { return }
        NSWorkspace.shared.open(url)
    }

    private func invalidateRecommendations() {
        if let snapshot { self.snapshot = configured(snapshot) }
        selected = []
        highlightedPath = nil
        recommendations = []
        matchedRules = [:]
        recommendationRevision &+= 1
        rules = rules.map {
            RuleSummary(id: $0.id, name: $0.name, category: $0.category, confidence: $0.confidence,
                        matchCount: 0, allocatedBytes: 0)
        }
        preview = nil
    }

    private func configured(_ snapshot: HeftSnapshot) -> HeftSnapshot {
        snapshot.withRecommendationOptions(disabledRules: disabledRules, ignoredPaths: ignoredPaths,
                                           allowGenericBuilds: allowGenericBuilds)
    }

    func attachWindow(_ open: @escaping () -> Void) { openWindow = open }

    func showCleanup(_ path: String?) {
        tab = .cleanup
        if let path, recommendations.contains(where: { $0.path == path }) {
            highlightedPath = path
        } else if let path {
            requestedCleanupPath = path
            if !scanning { scan() }
        }
        openWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func setNotifications(_ enabled: Bool) {
        guard let notificationService else { return }
        if enabled {
            Task {
                do {
                    notificationEnabled = try await notificationService.requestPermission()
                    defaults?.set(notificationEnabled, forKey: "notifications")
                    if !notificationEnabled { error = "Allow Heft notifications in System Settings to get low-space alerts." }
                    if let volume { await evaluateLowSpace(volume) }
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } else {
            notificationEnabled = false
            defaults?.set(false, forKey: "notifications")
        }
    }

    func setThreshold(gigabytes: Int, percent: Int) {
        lowSpaceGB = gigabytes
        lowSpacePercent = percent
        defaults?.set(gigabytes, forKey: "lowSpaceGB")
        defaults?.set(percent, forKey: "lowSpacePercent")
        Task { if let volume { await evaluateLowSpace(volume) } }
    }

    func setBackgroundRefresh(_ enabled: Bool) {
        refreshEnabled = enabled
        defaults?.set(enabled, forKey: "backgroundRefresh")
        updateWatcher(for: enabled && mayRefreshSnapshot ? snapshot?.roots.map(\.path) ?? [] : [])
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard supportsSystemIntegration else { return }
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch {
                self.error = error.localizedDescription
            }
            loginStatus = SMAppService.mainApp.status
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private func sampleVolume() async {
        do {
            let reading = try await worker.readVolume(record: true)
            volume = reading
            await evaluateLowSpace(reading)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func evaluateLowSpace(_ volume: VolumeReading) async {
        guard notificationEnabled, !postingNotification, !scanning, let notificationService else { return }
        let now = Date.now
        if lowSpaceGate.permits(volume, gigabytes: lowSpaceGB, percent: lowSpacePercent, now: now) {
            let path = recommendations.first { $0.state != .locked }?.path
            postingNotification = true
            defer { postingNotification = false }
            do {
                try await notificationService.post(volume: volume, path: path)
                lowSpaceGate.recordDelivery(at: now)
            } catch {
                self.error = error.localizedDescription
            }
        }
        defaults?.set(try? JSONEncoder().encode(lowSpaceGate), forKey: "lowSpaceGate")
    }

    private func updateWatcher(for roots: [String]) {
        let roots = refreshEnabled ? roots : []
        guard roots != watchedRoots else { return }
        watcher = nil
        watchedRoots = []
        dirtyPaths = []
        pendingRefresh?.cancel()
        pendingRefresh = nil
        guard !roots.isEmpty else { return }
        do {
            watcher = try DirectoryWatcher(roots: roots) { [weak self] paths in
                Task { @MainActor in self?.queueChangedPaths(paths) }
            }
            watchedRoots = roots
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func queueChangedPaths(_ changed: [String]) {
        // Fixture data and the indexed workspace share a disposable parent directory.
        let dataPath = fixture ? nil : worker.dataDirectory.path
        let dataPrefix = "/System/Volumes/Data"
        for path in changed {
            let path = path == dataPrefix ? "/" : path.hasPrefix(dataPrefix + "/")
                ? String(path.dropFirst(dataPrefix.count))
                : path
            guard watchedRoots.contains(where: { SafePath.within(path, $0) }) else { continue }
            if let dataPath, SafePath.within(path, dataPath) { continue }
            dirtyPaths.insert(path)
            if dirtyPaths.count > 256 {
                dirtyPaths = Set(watchedRoots)
                break
            }
        }
        guard !dirtyPaths.isEmpty else { return }
        pendingRefresh?.cancel()
        pendingRefresh = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.pendingRefresh = nil
            self?.refreshDirtyPaths()
        }
    }

    private func refreshDirtyPaths() {
        guard refreshEnabled, mayRefreshSnapshot, !scanning, !changingFiles, preview == nil, selected.isEmpty,
              !dirtyPaths.isEmpty, let snapshot, BackgroundPower.canRefresh else { return }
        let paths = dirtyPaths.sorted()
        dirtyPaths = []
        let worker = worker
        startScan(refreshPaths: paths) { control, _ in
            try await worker.rescan(snapshot, paths: paths, control: control)
        }
    }
}

private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now - .seconds(1)
    private let update: @Sendable (ScanProgress) -> Void

    init(_ update: @escaping @Sendable (ScanProgress) -> Void) { self.update = update }

    func deliver(_ progress: ScanProgress) {
        let now = ContinuousClock.now
        let allowed = lock.withLock {
            guard now - last >= .milliseconds(100) else { return false }
            last = now
            return true
        }
        if allowed { update(progress) }
    }
}
