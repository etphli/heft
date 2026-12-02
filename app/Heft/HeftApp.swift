import SwiftUI

@main
struct HeftApp: App {
    @State private var model = HeftModel()

    var body: some Scene {
        Window("Heft", id: "heft") {
            HeftWindow(model: model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 790, minHeight: 530)
                #if HEFT_FIXTURE
                .background {
                    if ProcessInfo.processInfo.arguments.contains("--measure-menu-idle") {
                        FixtureWindowCloser()
                    }
                }
                #endif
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

#if HEFT_FIXTURE
private struct FixtureWindowCloser: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowProbe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowProbe: NSView {
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !scheduled else { return }
            scheduled = true
            Task { @MainActor [weak window] in
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard let window else { return }
                window.close()
                print("Heft fixture window visible: \(window.isVisible)")
                fflush(stdout)
            }
        }
    }
}
#endif
