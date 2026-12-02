import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

enum HeftColor {
    static let background = Color(red: 0.078, green: 0.090, blue: 0.110)
    static let panel = Color(red: 0.114, green: 0.133, blue: 0.169)
    static let rule = Color(red: 0.183, green: 0.218, blue: 0.271)
    static let accent = Color(red: 0.569, green: 0.686, blue: 0.816)
    static let caution = Color(red: 0.851, green: 0.678, blue: 0.439)
}

struct HeftWindow: View {
    @Bindable var model: HeftModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            VolumeHeader(volume: model.volume, fixture: model.fixture, scannedAt: model.scannedAt)
            Divider().overlay(HeftColor.rule)
            if model.scanning {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    if model.cancelRequested {
                        Text("Cancelling…")
                    } else if model.checkingRecommendations {
                        Text("Checking recommendations…")
                    } else if let progress = model.progress {
                        Text("Scanning \(progress.filesSeen.formatted()) items").fixedSize()
                        Text(progress.currentPath).truncationMode(.middle).lineLimit(1).foregroundStyle(.secondary)
                    } else if model.refreshingChanges {
                        Text("Scanning changed folders…")
                    } else {
                        Text("Starting scan…")
                    }
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 22).padding(.vertical, 9)
            }
            scanCoverage
            if let error = model.error {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(HeftColor.caution)
                    Text(error).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { model.error = nil }
                }
                .font(.callout)
                .padding(.horizontal, 22).padding(.vertical, 9)
            }

            switch model.tab {
            case .map: MapBrowser(model: model)
            case .cleanup: CleanupView(model: model)
            case .rules: RuleView(model: model)
            case .history: HistoryView(model: model)
            }
        }
        .background(HeftColor.background)
        .tint(HeftColor.accent)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Section", selection: $model.tab) {
                    ForEach(HeftModel.Tab.allCases, id: \.self) { tab in
                        Label(tab.rawValue, systemImage: tab.symbol).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 330)
            }
            ToolbarItem {
                if model.scanning {
                    Button("Cancel scan", systemImage: "stop.circle", action: model.cancelScan)
                        .disabled(model.cancelRequested)
                } else {
                    Button("Scan", systemImage: "arrow.clockwise", action: model.scan)
                        .disabled(model.changingFiles || model.roots.isEmpty)
                        .help("Scan the folders in Heft settings")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkPermissions()
        }
        .task {
            let action = openWindow
            model.attachWindow { action(id: "heft") }
            await model.start()
        }
    }

    @ViewBuilder
    private var scanCoverage: some View {
        let coverage = model.snapshot?.coverage
        let accessDenied = coverage?.unreadablePrivacy ?? 0
        let canOpenPermissions = model.permissionRestricted || accessDenied > 0
        let omissions = [
            (accessDenied, "access denied"),
            (coverage?.ioErrors ?? 0, "I/O errors"),
            (coverage?.mountsSkipped ?? 0, "mounts skipped"),
            (coverage?.dataless ?? 0, "cloud placeholders")
        ].compactMap { count, label in count > 0 ? "\(count.formatted()) \(label)" : nil }
        if canOpenPermissions || !omissions.isEmpty {
            HStack {
                Image(systemName: canOpenPermissions ? "lock.shield" : "exclamationmark.circle")
                if omissions.isEmpty {
                    Text("Full Disk Access lets Heft include locations protected by macOS.")
                } else {
                    Text("Scan coverage").fontWeight(.semibold)
                    Text(omissions.joined(separator: " · "))
                }
                Spacer()
                if canOpenPermissions {
                    Button("Open Full Disk Access", action: model.openPermissions)
                }
            }
            .font(.callout)
            .padding(.horizontal, 22).padding(.vertical, 9)
            .background(HeftColor.panel)
        }
    }
}

private struct VolumeHeader: View {
    let volume: VolumeReading?
    let fixture: Bool
    let scannedAt: Date?

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(fixture ? "Fixture workspace" : "Data volume")
                        .font(.headline)
                    if let volume {
                        Text("\(min(1, max(0, 1 - Double(volume.free) / Double(volume.total))).formatted(.percent.precision(.fractionLength(0)))) used")
                            .font(.caption.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(HeftColor.accent)
                    }
                    if let scannedAt {
                        Text("Scanned at \(scannedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let volume {
                    let used = min(max(0, volume.total - volume.free), volume.total)
                    ProgressView(value: Double(used), total: Double(volume.total))
                        .progressViewStyle(.linear)
                        .tint(HeftColor.accent)
                        .frame(maxWidth: 300)
                        .accessibilityLabel("Volume used")
                }
            }
            Spacer(minLength: 0)
            value("Free now", volume?.free)
            value("Free incl. purgeable", volume?.important)
            value("Total", volume?.total)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 15)
        .background(HeftColor.panel)
    }

    private func value(_ label: String, _ bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(bytes.map { sizeLabel(UInt64(clamping: $0)) } ?? "Unavailable")
                .font(.title3.weight(.medium)).monospacedDigit()
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}

struct HeftSettings: View {
    @Bindable var model: HeftModel
    @State private var selection: String?

    var body: some View {
        Form {
            Section("Scan folders") {
                List(model.roots, id: \.self, selection: $selection) { path in
                    Text(path).lineLimit(1).truncationMode(.middle).tag(path)
                }
                .frame(minHeight: 100)
                HStack {
                    Button("Add Folder…", action: addRoots)
                    Button("Remove Folder") {
                        model.setRoots(model.roots.filter { $0 != selection })
                    }.disabled(selection == nil)
                    Spacer()
                    Button("Use Defaults") { model.setRoots(model.defaultRoots) }
                }
                .disabled(model.fixture || model.scanning || model.changingFiles)
            }
            if !model.fixture {
                Section("Privacy") {
                    LabeledContent("Full Disk Access", value: model.permissionRestricted ? "Restricted" : "No restriction detected")
                    Button("Open Full Disk Access", action: model.openPermissions)
                }
            }
            Section("Background") {
                Toggle("Refresh changed folders", isOn: Binding(get: { model.refreshEnabled },
                                                                set: model.setBackgroundRefresh))
                Toggle("Launch at login", isOn: Binding(get: {
                    model.loginStatus == .enabled || model.loginStatus == .requiresApproval
                }, set: model.setLaunchAtLogin))
                .disabled(!model.supportsSystemIntegration)
                if model.loginStatus == .requiresApproval {
                    Button("Approve in Login Items…", action: model.openLoginItems)
                }
                Toggle("Low-space notifications", isOn: Binding(get: { model.notificationEnabled },
                                                                 set: model.setNotifications))
                    .disabled(!model.supportsSystemIntegration)
                if model.notificationEnabled {
                    Stepper("Warn below \(model.lowSpaceGB) GB", value: Binding(get: { model.lowSpaceGB }, set: {
                        model.setThreshold(gigabytes: $0, percent: model.lowSpacePercent)
                    }), in: 0...100)
                    Stepper("Or below \(model.lowSpacePercent)% free", value: Binding(get: { model.lowSpacePercent }, set: {
                        model.setThreshold(gigabytes: model.lowSpaceGB, percent: $0)
                    }), in: 0...30)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addRoots() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.begin { response in
            guard response == .OK else { return }
            do {
                let paths = try panel.urls.map { try SafePath.resolvingExisting($0.path) }
                model.setRoots(model.roots + paths.filter { !model.roots.contains($0) })
            } catch {
                model.error = error.localizedDescription
            }
        }
    }
}
