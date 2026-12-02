import SwiftUI

@main
struct HeftApp: App {
    @State private var model = HeftModel()

    var body: some Scene {
        Window("Heft", id: "heft") {
            HeftWindow(model: model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 790, minHeight: 530)
        }
        .defaultSize(width: 1080, height: 700)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Scan disk", action: model.scan)
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(model.scanning || model.changingFiles || model.roots.isEmpty)
            }
        }

        Settings {
            HeftSettings(model: model)
                .frame(width: 540, height: 475)
        }

        MenuBarExtra {
            HeftMenu(model: model)
        } label: {
            HeftMenuLabel(model: model)
        }
    }
}
