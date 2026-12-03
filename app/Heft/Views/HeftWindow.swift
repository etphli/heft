import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

enum HeftColor {
    /// Main content surface: graphite, not tinted black.
    static let background = Color(red: 0.078, green: 0.082, blue: 0.094)
    /// Sidebar and bars that frame the content.
    static let panel = Color(red: 0.102, green: 0.110, blue: 0.122)
    /// Selected navigation rows and other raised controls.
    static let raised = Color(red: 0.145, green: 0.157, blue: 0.176)
    static let rule = Color(red: 0.169, green: 0.180, blue: 0.200)
    /// The map viewport. Pure black so the blocks carry all the light.
    static let well = Color.black
    static let accent = Color(red: 0.561, green: 0.702, blue: 0.851)
    static let caution = Color(red: 0.851, green: 0.678, blue: 0.439)
}

struct HeftWindow: View {
    @Bindable var model: HeftModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            HeftSidebar(model: model)
                .frame(width: 176)
            Rectangle().fill(HeftColor.rule).frame(width: 1)
            VStack(spacing: 0) {
                scanStatus
                scanCoverage
                if let error = model.error {
                    banner(symbol: "exclamationmark.circle", tint: HeftColor.caution) {
                        Text(error).textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button("Dismiss") { model.error = nil }
                    }
                }
                switch model.tab {
                case .map: MapBrowser(model: model)
                case .cleanup: CleanupView(model: model)
                case .rules: RuleView(model: model)
                case .history: HistoryView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(HeftColor.background)
        }
        .background(HeftColor.background)
        .tint(HeftColor.accent)
        .toolbar {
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
    private var scanStatus: some View {
        if model.scanning {
            banner(symbol: nil, tint: .secondary) {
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
                Spacer(minLength: 0)
            }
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
            banner(symbol: canOpenPermissions ? "lock.shield" : "exclamationmark.circle", tint: HeftColor.caution) {
                if omissions.isEmpty {
                    Text("Full Disk Access lets Heft include locations protected by macOS.")
                } else {
                    Text("Scan coverage").fontWeight(.semibold)
                    Text(omissions.joined(separator: ", ")).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if canOpenPermissions {
                    Button("Open Full Disk Access", action: model.openPermissions)
                }
            }
        }
    }

    private func banner(symbol: String?, tint: Color, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 9) {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                }
                content()
            }
            .font(.callout)
            .lineLimit(2)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle().fill(HeftColor.rule).frame(height: 1)
        }
        .background(HeftColor.panel)
    }
}

/// Persistent section navigation above the scanned volume, so the disk always anchors the window.
private struct HeftSidebar: View {
    @Bindable var model: HeftModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 2) {
                ForEach(Array(HeftModel.Tab.allCases.enumerated()), id: \.element) { index, tab in
                    SectionRow(tab: tab, selected: model.tab == tab,
                               count: tab == .cleanup ? model.recommendations.count : 0,
                               shortcut: KeyEquivalent(Character("\(index + 1)"))) {
                        model.tab = tab
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sections")
            .padding(.horizontal, 8).padding(.top, 10)
            Spacer(minLength: 12)
            VolumeGauge(volume: model.volume, fixture: model.fixture, scannedAt: model.scannedAt)
        }
        .frame(maxHeight: .infinity)
        .background(HeftColor.panel)
    }
}

private struct SectionRow: View {
    let tab: HeftModel.Tab
    let selected: Bool
    let count: Int
    let shortcut: KeyEquivalent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? HeftColor.accent : .secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(tab.rawValue)
                    .foregroundStyle(selected ? .primary : .secondary)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(count.formatted())
                        .font(.caption.weight(.medium)).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(count) recommendations")
                }
            }
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(selected ? HeftColor.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut, modifiers: [.command])
        .help("\(tab.rawValue) (⌘\(String(shortcut.character)))")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct VolumeGauge: View {
    let volume: VolumeReading?
    let fixture: Bool
    let scannedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "internaldrive").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(fixture ? "Fixture workspace" : "Data volume")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            if let volume, volume.total > 0 {
                let used = min(max(0, volume.total - volume.free), volume.total)
                let fraction = Double(used) / Double(volume.total)
                VStack(alignment: .leading, spacing: 5) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(HeftColor.raised)
                            Capsule().fill(fraction > 0.9 ? HeftColor.caution : HeftColor.accent)
                                .frame(width: max(3, proxy.size.width * fraction))
                        }
                    }
                    .frame(height: 5)
                    .accessibilityElement()
                    .accessibilityLabel("Volume used")
                    .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(fraction.formatted(.percent.precision(.fractionLength(0)))) used")
                        Spacer(minLength: 4)
                        if let scannedAt {
                            Text(scannedAt.formatted(date: .omitted, time: .shortened))
                                .help("Last scan")
                                .accessibilityLabel("Scanned at \(scannedAt.formatted(date: .omitted, time: .shortened))")
                        }
                    }
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 4) {
                value("Free now", volume?.free, emphasized: true)
                value("Incl. purgeable", volume?.important, emphasized: false)
                    .help("Free space including purgeable space macOS can reclaim")
                value("Total", volume?.total, emphasized: false)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .overlay(alignment: .top) { Rectangle().fill(HeftColor.rule).frame(height: 1) }
    }

    private func value(_ label: String, _ bytes: Int64?, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            Text(bytes.map { sizeLabel(UInt64(clamping: $0)) } ?? "Unavailable")
                .font(.system(size: emphasized ? 13 : 11, weight: emphasized ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(emphasized ? .primary : .secondary)
                .lineLimit(1)
        }
        .font(.system(size: 11))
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
