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
    private var hasStarted = false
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

    init() {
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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        worker = HeftWorker(dataDirectory: appSupport.appendingPathComponent("Heft"),
                            volumePath: "/System/Volumes/Data")
        notificationEnabled = preferences.bool(forKey: "notifications")
        refreshEnabled = preferences.object(forKey: "backgroundRefresh") as? Bool ?? true
        lowSpaceGB = min(100, max(0, preferences.object(forKey: "lowSpaceGB") as? Int ?? 10))
        lowSpacePercent = min(30, max(0, preferences.object(forKey: "lowSpacePercent") as? Int ?? 8))
        if let saved = preferences.data(forKey: "lowSpaceGate"),
           let gate = try? JSONDecoder().decode(LowSpaceGate.self, from: saved) { lowSpaceGate = gate }
        notificationService = LowSpaceNotifications { [weak self] path in self?.showCleanup(path) }
        #endif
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
            loginStatus = SMAppService.mainApp.status
        }
        await sampleVolume()
        await refreshEntries()
        if fixture, !roots.isEmpty { scan() }
        else if !fixture { checkPermissions() }
        poll = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(4)) }
                catch { return }
                await self?.sampleVolume()
                self?.refreshDirtyPaths()
            }
        }
    }

    func refreshVolume(record: Bool) async {
        do { volume = try await worker.readVolume(record: record) }
        catch { self.error = error.localizedDescription }
    }

    func scan() {
        guard !scanning, !changingFiles, !roots.isEmpty else { return }
        let roots = roots
        let disabled = disabledRules
        let ignored = ignoredPaths
        let worker = worker
        startScan(background: false) { control, progress in
            try await worker.scan(roots: roots, disabledRules: disabled, ignoredPaths: ignored,
                                  control: control, progress: progress)
        }
    }

    private func startScan(
        background: Bool,
        index: @escaping @Sendable (HeftScanControl, @escaping @Sendable (ScanProgress) -> Void) async throws -> HeftSnapshot
    ) {
        let active = HeftScanControl()
        control = active
        refreshingChanges = background
        invalidateRecommendations()
        progress = nil
        error = nil
        let relay = ProgressRelay { [weak self] update in
            Task { @MainActor in
                guard let self, self.control === active, !self.checkingRecommendations else { return }
                self.progress = update
            }
        }
        Task(priority: background ? .utility : .userInitiated) {
            defer {
                control = nil
                progress = nil
                checkingRecommendations = false
                refreshingChanges = false
                cancelRequested = false
            }
            do {
                let indexed = try await index(active) { relay.deliver($0) }
                guard !cancelRequested else { return }
                snapshot = indexed
                mayRefreshSnapshot = true
                updateWatcher(for: indexed.roots.map(\.path))
                scannedAt = .now
                progress = nil
                checkingRecommendations = true
                async let historySaved: Void = worker.recordScan(indexed)
                let indexedItems = try await Task.detached {
                    try (indexed.recommendations(), indexed.rules())
                }.value
                guard !cancelRequested else { return }
                recommendations = indexedItems.0
                matchedRules = Dictionary(recommendations.map { ($0.path, $0.ruleID) }, uniquingKeysWith: { first, _ in first })
                recommendationRevision &+= 1
                rules = indexedItems.1
                if let path = requestedCleanupPath {
                    highlightedPath = recommendations.contains(where: { $0.path == path }) ? path : nil
                    requestedCleanupPath = nil
                }
                try await historySaved
                await refreshHistory()
            } catch is CancellationError {
                // The previous map can stay visible. Its recommendations were invalidated at scan start.
            } catch {
                self.error = error.localizedDescription
                if background { updateWatcher(for: []) }
            }
        }
    }

    func cancelScan() {
        guard let control else { return }
        cancelRequested = true
        control.cancel()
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

    func act(_ action: TrashAction, on items: [LedgerItem]) {
        guard !scanning, !changingFiles, !items.isEmpty else { return }
        changingFiles = true
        invalidateRecommendations()
        Task {
            defer { changingFiles = false }
            do {
                report = try await worker.actOnTrash(items, action: action)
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
        guard !scanning, !changingFiles else { return }
        disabledRules.removeAll { $0 == id }
        if !enabled { disabledRules.append(id) }
        defaults?.set(disabledRules, forKey: "disabledRules")
        invalidateRecommendations()
        mayRefreshSnapshot = false
        updateWatcher(for: [])
    }

    func setIgnore(_ path: String, ignored: Bool) {
        guard !scanning, !changingFiles else { return }
        ignoredPaths.removeAll { $0 == path }
        if ignored { ignoredPaths.append(path) }
        defaults?.set(ignoredPaths, forKey: "ignoredPaths")
        invalidateRecommendations()
        mayRefreshSnapshot = false
        updateWatcher(for: [])
    }

    func setRoots(_ paths: [String]) {
        guard !fixture, !scanning, !changingFiles else { return }
        roots = paths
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
        selected = []
        highlightedPath = nil
        recommendations = []
        matchedRules = [:]
        preview = nil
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
        guard !fixture else { return }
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
        guard notificationEnabled, !postingNotification, let notificationService else { return }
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
        let dataPath = worker.dataDirectory.path
        let dataPrefix = "/System/Volumes/Data"
        for path in changed {
            let path = path == dataPrefix ? "/" : path.hasPrefix(dataPrefix + "/")
                ? String(path.dropFirst(dataPrefix.count))
                : path
            guard watchedRoots.contains(where: { SafePath.within(path, $0) }),
                  !SafePath.within(path, dataPath) else { continue }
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
            self?.refreshDirtyPaths()
        }
    }

    private func refreshDirtyPaths() {
        guard refreshEnabled, mayRefreshSnapshot, !scanning, !changingFiles, preview == nil, selected.isEmpty,
              !dirtyPaths.isEmpty, let snapshot, BackgroundPower.canRefresh else { return }
        let paths = dirtyPaths.sorted()
        dirtyPaths = []
        let worker = worker
        startScan(background: true) { control, _ in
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
