#if DEBUG && !HEFT_FIXTURE
import AppKit
import HeftKit
import HeftMap
import MetalKit
import ScreenCaptureKit
import SwiftUI
import Vision
import XCTest
@testable import Heft

final class ProductWindowTests: XCTestCase {
    @MainActor
    func testSyntheticWorkspaceInProductionWindow() async throws {
        guard ProcessInfo.processInfo.environment["HEFT_TEST_PRODUCT_WINDOW"] == "1" else {
            throw XCTSkip("Set HEFT_TEST_PRODUCT_WINDOW=1 to run the native window and save synthetic PNGs.")
        }

        let output = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("target/ui-check", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let base = URL(fileURLWithPath: "/private/tmp/heft-product-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }

        // The Rust bridge discovers custom rules from HOME when it scans. Scope that lookup
        // to the empty fixture home so it cannot read an installed user's rules.
        let originalHome = ProcessInfo.processInfo.environment["HOME"]
        guard setenv("HOME", base.path, 1) == 0 else { throw posixError() }
        defer {
            if let originalHome { setenv("HOME", originalHome, 1) }
            else { unsetenv("HOME") }
        }

        let root = base.appendingPathComponent("Workspace", isDirectory: true)
        let data = base.appendingPathComponent("Ledger", isDirectory: true)
        let cache = root.appendingPathComponent("Studio/target", isDirectory: true)
        try createFixture(in: root)
        try seedLedger(in: data, root: root, cache: cache)

        let worker = HeftWorker(dataDirectory: data, volumePath: root.path,
                                fixtureTrash: base.appendingPathComponent("Trash", isDirectory: true))
        let model = HeftModel(syntheticWorker: worker, roots: [root.path])
        let app = NSApplication.shared
        let originalPolicy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(originalPolicy) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Heft"
        window.appearance = NSAppearance(named: .darkAqua)
        window.toolbarStyle = .unified
        let hosting = NSHostingController(rootView: HeftWindow(model: model).preferredColorScheme(.dark)
            .frame(minWidth: 790, minHeight: 530))
        hosting.sizingOptions = [.minSize]
        hosting.sceneBridgingOptions = [.toolbars]
        window.contentViewController = hosting
        window.setContentSize(CGSize(width: 1080, height: 700))
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        XCTAssertGreaterThanOrEqual(window.contentView?.bounds.width ?? 0, 1080)

        try await eventually("initial scan and history sample") {
            model.snapshot != nil && !model.scanning && model.history.volumes.count >= 2
        }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.snapshot?.roots.map(\.path), [root.path])
        XCTAssertEqual(model.rules.first { $0.id == "rust-target" }?.matchCount, 1)
        let snapshot = try XCTUnwrap(model.snapshot)
        XCTAssertTrue(snapshot.ruleErrors.isEmpty)

        let newOutput = cache.appendingPathComponent("Incremental/build-new.o")
        try writeFile(newOutput, size: 2_000_000)
        model.scan()
        try await eventually("second scan and measured growth") {
            !model.scanning && model.history.growth.contains { $0.path == cache.path && $0.added > 0 }
        }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.entries.map(\.state), [.restored])

        let canvas = try await waitForCanvas(in: window, item: "Studio")
        XCTAssertEqual(canvas.accessibilityLabel(), "Disk map")
        XCTAssertEqual(canvas.accessibilityRole(), .layoutArea)
        try await capture(window, named: "map", in: output)

        window.setContentSize(NSSize(width: 790, height: 530))
        try await capture(window, named: "compact-map", in: output)
        XCTAssertGreaterThan(canvas.bounds.width, 200)
        window.setContentSize(NSSize(width: 1080, height: 700))
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(window.makeFirstResponder(canvas))
        canvas.keyDown(with: try key(window, String(UnicodeScalar(NSHomeFunctionKey)!), 115))
        let selection = try XCTUnwrap(canvas.accessibilityFocusedUIElement as? NSAccessibilityElement)
        XCTAssertTrue(selection.accessibilityLabel()?.contains("/Workspace/Studio,") == true)
        XCTAssertTrue(selection.accessibilityLabel()?.contains("allocated") == true)
        canvas.keyDown(with: try key(window, "\t", 48))
        XCTAssertFalse(window.firstResponder === canvas, "Tab must leave the Metal canvas")
        XCTAssertTrue(window.makeFirstResponder(canvas))
        canvas.keyDown(with: try key(window, "\r", 36))
        let studio = try await waitForCanvas(in: window, item: "target")
        try await capture(window, named: "drill-in", in: output)
        XCTAssertTrue(visibleText(in: window).contains { $0.contains("Studio") })

        let target = try XCTUnwrap(studio.accessibilityChildren()?.first { label($0).contains("/Studio/target,") }
                                     as? NSAccessibilityElement)
        studio.keyDown(with: try key(window, String(UnicodeScalar(NSHomeFunctionKey)!), 115))
        let focused = try XCTUnwrap(studio.accessibilityFocusedUIElement as? NSAccessibilityElement)
        XCTAssertTrue(label(focused).contains("/Studio/target,"))
        let targetFrame = window.convertFromScreen(target.accessibilityFrame())
        let targetCenter = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let context = try XCTUnwrap(studio.menu(for: try mouse(.rightMouseDown, targetCenter, in: window)))
        let explain = try XCTUnwrap(context.item(withTitle: "Explain"))
        XCTAssertTrue(explain.isEnabled)
        let action = try XCTUnwrap(explain.action)
        let menuTarget = try XCTUnwrap(explain.target as? NSObject)
        XCTAssertTrue(menuTarget.responds(to: action))
        _ = menuTarget.perform(action, with: explain)
        try await eventually("Explain sheet opens") { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await capture(sheet, named: "explain", in: output)
        XCTAssertTrue(visibleText(in: sheet).contains { $0.contains("Rust build output") })
        window.endSheet(sheet)

        window.makeKeyAndOrderFront(nil)
        _ = window.performKeyEquivalent(with: try key(window, "3", 20, modifiers: .command))
        try await eventually("Rules tab presents built-in matches") {
            model.tab == .rules && visibleText(in: window).contains("Cleanup rules")
        }
        try await capture(window, named: "rules", in: output)
        XCTAssertTrue(visibleText(in: window).joined(separator: " ").contains("Rust build output"))

        _ = window.performKeyEquivalent(with: try key(window, "4", 21, modifiers: .command))
        try await eventually("History tab presents chart, growth and ledger") {
            let labels = visibleText(in: window)
            return model.tab == .history && labels.contains("Cleanup ledger") && labels.contains {
                $0.contains("Folder growth since the previous scan")
            }
        }
        try await capture(window, named: "history", in: output)

        _ = window.performKeyEquivalent(with: try key(window, "1", 18, modifiers: .command))
        _ = try await waitForCanvas(in: window, item: "Studio")
        try enterSearch("incremental", in: window)
        try await eventually("search finds the nested Incremental folder") {
            visibleText(in: window).contains("Incremental") &&
                window.contentView.flatMap { descendant($0, ofType: MTKView.self) } == nil
        }
        try await capture(window, named: "search", in: output)

        try enterSearch("batch-", in: window)
        try await eventually("search shows the first page of 101 results") {
            visibleText(in: window).contains { $0.replacingOccurrences(of: "–", with: "-").contains("1-100 of 101") }
        }
        try await capture(window, named: "search-page-1", in: output)

    }

    private func createFixture(in root: URL) throws {
        let project = root.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("[package]\nname = \"heft-synthetic-studio\"\nversion = \"0.1.0\"\n".utf8)
            .write(to: project.appendingPathComponent("Cargo.toml"))
        let files: [(String, Int)] = [
            ("Studio/target/Incremental/build-cache.o", 3_000_000),
            ("Studio/target/Debug/studio", 1_600_000),
            ("Studio/Sources/editor.rs", 320_000),
            ("Studio/Sources/project.rs", 230_000),
            ("Studio/Assets/Reference.mov", 720_000),
            ("Media/Dailies/Harbor.mov", 2_700_000),
            ("Media/Dailies/Bridge.mov", 1_300_000),
            ("Media/Mixes/Session.wav", 630_000),
            ("Documents/Production Notes.pdf", 940_000),
            ("Documents/Storyboard.pdf", 650_000),
            ("Archive/Studio Backup.zip", 1_200_000),
            ("Design/Color Studies.psd", 820_000),
            ("Design/Titles.png", 400_000),
        ]
        for (index, file) in files.enumerated() {
            let url = root.appendingPathComponent(file.0)
            try writeFile(url, size: file.1)
            let date = Date.now.addingTimeInterval(-Double(index + 4) * 3 * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        for index in 0..<101 {
            let folder = root.appendingPathComponent("Batches/batch-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private func writeFile(_ url: URL, size: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x2a, count: size).write(to: url)
    }

    private func seedLedger(in data: URL, root: URL, cache: URL) throws {
        let ledger = try Ledger(url: data.appendingPathComponent("heft.sqlite"))
        let volume = try VolumeReading.read(at: root.path)
        let day = 86_400.0
        for (daysAgo, delta) in [(6, 400), (5, 260), (4, 310), (3, 90), (2, 180), (1, 100)] {
            try ledger.save(VolumeReading(date: .now.addingTimeInterval(-Double(daysAgo) * day),
                                          total: volume.total, free: volume.free + Int64(delta) * 1_000_000,
                                          important: nil, device: volume.device))
        }
        try ledger.save(LedgerItem(batch: UUID(), date: .now.addingTimeInterval(-2 * day),
                                   originalPath: root.appendingPathComponent("Studio/target").path,
                                   allocatedBytes: 4_600_000, ruleID: "rust-target",
                                   originalIdentity: try PathIdentity.read(cache.path),
                                   restoredPath: cache.path, state: .restored))
    }

    @MainActor
    private func eventually(_ description: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw OperationError("Timed out waiting for \(description).") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @MainActor
    private func waitForCanvas(in window: NSWindow, item: String) async throws -> MTKView {
        let match = "/\(item),"
        var found: MTKView?
        try await eventually("Metal canvas with \(item) accessibility items") {
            found = window.contentView.flatMap { descendant($0, ofType: MTKView.self) }
            return found?.accessibilityChildren()?.contains { label($0).contains(match) } == true
        }
        return try XCTUnwrap(found)
    }

    @MainActor
    private func descendant<T: NSView>(
        _ view: NSView, ofType: T.Type, where matches: (T) -> Bool = { _ in true }
    ) -> T? {
        if let match = view as? T, matches(match) { return match }
        for child in view.subviews {
            if let match = descendant(child, ofType: ofType, where: matches) { return match }
        }
        return nil
    }

    @MainActor
    private func label(_ node: Any) -> String {
        guard let node = node as? NSAccessibilityProtocol else { return "" }
        return [node.accessibilityLabel(), node.accessibilityTitle(), node.accessibilityValue() as? String]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    @MainActor
    private func key(_ window: NSWindow, _ characters: String, _ code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                        clickCount: 1, pressure: 1))
    }

    @MainActor
    private func enterSearch(_ query: String, in window: NSWindow) throws {
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendant(content, ofType: NSTextField.self) {
            $0.isEditable && $0.placeholderString == "Search names"
        })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }

    @MainActor
    private func visibleText(in window: NSWindow) -> [String] {
        guard let view = window.contentView, let image = try? viewImage(view) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { return [] }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    @MainActor
    private func capture(_ window: NSWindow, named name: String, in output: URL) async throws {
        try await Task.sleep(for: .milliseconds(600))
        let image: CGImage
        if CGPreflightScreenCaptureAccess() {
            image = try await captureOnly(window)
        } else {
            image = try await captureInProcess(window)
        }
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("product-\(name).png"), options: [.atomic])
        print("Captured product-\(name).png (\(image.width) × \(image.height))")
    }

    @MainActor
    private func captureOnly(_ window: NSWindow) async throws -> CGImage {
        let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let exact = try XCTUnwrap(shareable.windows.first {
            Int($0.windowID) == window.windowNumber && $0.owningApplication?.processID == getpid()
        }, "The capture must select the test process's exact window")
        let configuration = SCStreamConfiguration()
        configuration.width = Int(exact.frame.width * window.backingScaleFactor)
        configuration.height = Int(exact.frame.height * window.backingScaleFactor)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: exact),
                                                          configuration: configuration)
    }

    @MainActor
    private func captureInProcess(_ window: NSWindow) async throws -> CGImage {
        let content = try XCTUnwrap(window.contentView)
        let frame = content
        let windowImage = try viewImage(frame)
        guard let canvas = descendant(content, ofType: MTKView.self) else { return windowImage }

        // AppKit view capture leaves CAMetalLayer empty. First copy the drawable rendered
        // and presented by the production MTKView. Fall back to the same live controller's
        // offscreen renderer only if the drawable cannot be read.
        let controller = try XCTUnwrap(canvas.delegate as? MapController)
        let tap = PresentedFrame(forwardingTo: controller)
        let framebufferOnly = canvas.framebufferOnly
        canvas.framebufferOnly = false
        canvas.delegate = tap
        defer {
            canvas.delegate = controller
            canvas.framebufferOnly = framebufferOnly
        }
        canvas.draw()
        let deadline = ContinuousClock.now + .seconds(1)
        while tap.image == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let scale = CGFloat(windowImage.width) / frame.bounds.width
        let renderedMap = try XCTUnwrap(tap.image ?? controller.renderImage(size: canvas.bounds.size, scale: scale))
        print(tap.image == nil ? "Map composite uses the live controller's offscreen render."
                              : "Map composite uses the live MTKView's presented drawable.")

        let composition = try XCTUnwrap(CGContext(data: nil, width: windowImage.width, height: windowImage.height,
                                                   bitsPerComponent: 8, bytesPerRow: 0,
                                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        composition.draw(windowImage, in: CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height))
        var mapRect = frame.convert(canvas.bounds, from: canvas)
        if frame.isFlipped { mapRect.origin.y = frame.bounds.height - mapRect.maxY }
        composition.draw(renderedMap, in: mapRect.applying(CGAffineTransform(scaleX: scale, y: scale)))
        // The presented texture contains only Metal geometry. Composite AppKit's
        // in-window map captions above it in the same order as the live canvas.
        for overlay in canvas.subviews where !overlay.isHidden {
            var rect = frame.convert(overlay.bounds, from: overlay)
            if frame.isFlipped { rect.origin.y = frame.bounds.height - rect.maxY }
            composition.draw(try viewImage(overlay), in: rect.applying(CGAffineTransform(scaleX: scale, y: scale)))
        }
        return try XCTUnwrap(composition.makeImage())
    }
    @MainActor
    private func viewImage(_ view: NSView) throws -> CGImage {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.cgImage)
    }

}

@MainActor
private final class PresentedFrame: NSObject, MTKViewDelegate {
    let original: MapController
    var image: CGImage?
    private var observingFrame = false

    init(forwardingTo original: MapController) { self.original = original }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated { original.mtkView(view, drawableSizeWillChange: size) }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated {
            if !observingFrame, let drawable = view.currentDrawable {
                observingFrame = true
                drawable.addPresentedHandler { [weak self] presented in
                    guard let presented = presented as? CAMetalDrawable else { return }
                    let texture = presented.texture
                    // Copy the presented BGRA bytes verbatim: Metal rows start at
                    // the top and the sRGB drawable already contains encoded colors.
                    let rowBytes = (texture.width * 4 + 255) / 256 * 256
                    let length = rowBytes * texture.height
                    guard let buffer = texture.device.makeBuffer(length: length, options: .storageModeShared),
                          let queue = texture.device.makeCommandQueue(), let command = queue.makeCommandBuffer(),
                          let blit = command.makeBlitCommandEncoder() else { return }
                    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                              sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                              to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                              destinationBytesPerImage: length)
                    blit.endEncoding()
                    command.commit()
                    command.waitUntilCompleted()
                    guard command.status == .completed,
                          let space = CGColorSpace(name: CGColorSpace.sRGB),
                          let provider = CGDataProvider(data: Data(bytes: buffer.contents(), count: length) as CFData)
                    else { return }
                    let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
                        .union(.byteOrder32Little)
                    guard let image = CGImage(width: texture.width, height: texture.height,
                                              bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                                              space: space, bitmapInfo: format, provider: provider, decode: nil,
                                              shouldInterpolate: false, intent: .defaultIntent) else { return }
                    Task { @MainActor in self?.image = image }
                }
            }
            original.draw(in: view)
        }
    }
}
#endif
