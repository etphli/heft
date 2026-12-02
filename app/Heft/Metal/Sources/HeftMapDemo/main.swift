// heft-map-demo — opens the fixture map in a window for manual and keyboard testing.
//
//   swift run heft-map-demo                      # interactive window
//   swift run heft-map-demo --png out.png [--flat] [--light] [--size 1440x900]
import AppKit
import HeftMap
import HeftMapFixtures
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DemoModel: ObservableObject {
    let map = MapController()
    let fixture = MapFixture.developerWorkspace()
    @Published var flat = false { didSet { map.displayMode = flat ? .flat : .perspective } }
    @Published var status = "Click a block or press Tab, then use the arrow keys."

    init() {
        map.labelProvider = { [fixture] in fixture.label(for: $0) }
        map.onActivate = { [weak self] hit in
            guard let self else { return }
            map.selectedNodeID = hit.nodeID
            map.frame(nodeID: hit.nodeID)
            status = "Opened \(fixture.label(for: hit.nodeID)?.title ?? "item") — Esc returns."
        }
        map.onNavigateUp = { [weak self] in
            self?.map.resetCamera()
            self?.status = "Whole workspace"
        }
        map.onContextAction = { [weak self] action, hit in
            self?.status = "\(action.title): \(self?.fixture.nodes[hit.nodeID]?.path ?? "smaller items")"
        }
        map.setLayout(fixture.layout)
    }
}

struct DemoView: View {
    @ObservedObject var model: DemoModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("~/.t3").font(.system(size: 13, weight: .semibold))
                Text(model.status).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Picker("View", selection: $model.flat) {
                    Text("3D").tag(false)
                    Text("Flat").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 110)
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            ZStack(alignment: .bottomLeading) {
                HeftMapCanvas(controller: model.map)
                HeftMapLegend()
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(12)
            }
        }
        .frame(minWidth: 720, minHeight: 480)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            let model = DemoModel()
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 780),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Heft Map"
            window.contentView = NSHostingView(rootView: DemoView(model: model))
            window.center()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(model.map.view)
            self.window = window
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

func writePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--png"), i + 1 < args.count {
    MainActor.assumeIsolated {
        var size = CGSize(width: 1440, height: 900)
        if let s = args.firstIndex(of: "--size"), s + 1 < args.count {
            let parts = args[s + 1].split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 { size = CGSize(width: parts[0], height: parts[1]) }
        }
        let map = MapController()
        let fixture = MapFixture.developerWorkspace(aspectRatio: Float(size.width / size.height))
        map.labelProvider = { fixture.label(for: $0) }
        map.appearance = args.contains("--light") ? .light : .dark
        map.displayMode = args.contains("--flat") ? .flat : .perspective
        map.setLayout(fixture.layout)
        guard let image = map.renderImage(size: size, scale: 2) else {
            FileHandle.standardError.write(Data("Metal is unavailable; no image rendered.\n".utf8))
            exit(1)
        }
        do { try writePNG(image, to: args[i + 1]) } catch {
            FileHandle.standardError.write(Data("Could not write \(args[i + 1]): \(error)\n".utf8))
            exit(1)
        }
        print("Wrote \(args[i + 1]) (\(image.width)×\(image.height), \(fixture.layout.count) boxes, GPU \(String(format: "%.2f", map.lastFrameGPUTimeMilliseconds ?? 0)) ms)")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
