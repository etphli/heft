import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

struct HeftMenuLabel: View {
    let model: HeftModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Label("Heft", systemImage: icon)
            .labelStyle(.iconOnly)
            .task {
                let action = openWindow
                model.attachWindow { action(id: "heft") }
                await model.start()
            }
    }

    private var icon: String {
        guard let volume = model.volume, volume.total > 0 else { return "internaldrive" }
        let free = Double(volume.free) / Double(volume.total)
        if free < 0.08 { return "gauge.with.dots.needle.100percent" }
        if free < 0.5 { return "gauge.with.dots.needle.67percent" }
        return "gauge.with.dots.needle.33percent"
    }
}

struct HeftMenu: View {
    let model: HeftModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let volume = model.volume {
            Text("\(sizeLabel(UInt64(clamping: volume.free))) free now")
        } else {
            Text("Volume capacity unavailable")
        }
        Divider()
        Button("Open Heft") {
            openWindow(id: "heft")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quick Scan", action: model.scan)
            .disabled(model.scanning || model.changingFiles || model.roots.isEmpty)
        let suggestions = model.recommendations.filter { $0.state != .locked }.prefix(3)
        if !suggestions.isEmpty {
            Divider()
            Section("Top recommendations") {
                ForEach(suggestions, id: \.id) { item in
                    let name = URL(fileURLWithPath: item.path).lastPathComponent
                    Button("\(name), up to \(sizeLabel(item.reclaimEstimateBytes))") { model.showCleanup(item.path) }
                }
            }
        }
        Divider()
        SettingsLink()
        Button("Quit Heft") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
