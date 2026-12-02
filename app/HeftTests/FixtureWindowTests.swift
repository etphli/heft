#if HEFT_FIXTURE
import AppKit
import SwiftUI
import XCTest
@testable import Heft

final class FixtureWindowTests: XCTestCase {
    @MainActor
    func testRenderCleanupAndExerciseApprovalFlow() async throws {
        guard let output = ProcessInfo.processInfo.environment["HEFT_TEST_SCREENSHOT_DIR"] else {
            throw XCTSkip("Set HEFT_TEST_SCREENSHOT_DIR to run the window fixture and record PNG evidence.")
        }
        let outputFolder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        let model = HeftModel()
        let location = model.worker.dataDirectory
        defer { try? FileManager.default.removeItem(at: location) }
        model.setBackgroundRefresh(false)
        await model.start()
        try await settle(model)
        XCTAssertEqual(model.recommendations.count, 3)
        model.tab = .cleanup

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1080, height: 660),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let content = NSHostingView(rootView: HeftWindow(model: model).preferredColorScheme(.dark))
        window.title = "Heft Fixture"
        window.contentView = content
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let locked = try XCTUnwrap(model.recommendations.first { $0.state == .locked })
        model.selected = [locked.id]
        model.presentPreview()
        XCTAssertNil(model.preview)

        let ready = try XCTUnwrap(model.recommendations.first { $0.state == .ready })
        let original = URL(fileURLWithPath: ready.path).appendingPathComponent("fixture.o")
        let before = try Data(contentsOf: original)
        model.selected = [ready.id]
        try await Task.sleep(for: .milliseconds(200))
        try capture(content, to: outputFolder.appendingPathComponent("fixture-cleanup.png"))

        model.presentPreview()
        let preview = try XCTUnwrap(model.preview)
        XCTAssertEqual(preview.candidates.map(\.path), [ready.path])
        XCTAssertEqual(try Data(contentsOf: original), before)
        try await Task.sleep(for: .milliseconds(350))
        if let sheet = window.attachedSheet?.contentView {
            try capture(sheet, to: outputFolder.appendingPathComponent("fixture-preview.png"))
        }
        model.move(preview, extraConfirmed: false)
        try await settle(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let moved = try XCTUnwrap(model.entries.first { $0.state == .trashed })
        model.tab = .history
        model.act(.restore([moved], alongside: false))
        try await settle(model)
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertNotNil(model.report?.freeSpaceDelta)
        XCTAssertGreaterThan(model.report?.restoredBytes ?? 0, 0)
        try capture(content, to: outputFolder.appendingPathComponent("fixture-undo.png"))

        model.scan()
        try await settle(model)
        let candidate = try XCTUnwrap(model.recommendations.first { $0.path == ready.path })
        model.tab = .cleanup
        model.selected = [candidate.id]
        model.presentPreview()
        let second = try XCTUnwrap(model.preview)
        model.move(second, extraConfirmed: false)
        try await settle(model)
        let again = try XCTUnwrap(model.entries.first { $0.state == .trashed })
        model.tab = .history
        let reviewed = await model.previewEmpty([again])
        model.act(.empty(try XCTUnwrap(reviewed)))
        try await settle(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(again.trashPath)))
        XCTAssertNotNil(model.report?.freeSpaceDelta)
        XCTAssertTrue(model.entries.contains { $0.id == again.id && $0.state == .emptied })
        try capture(content, to: outputFolder.appendingPathComponent("fixture-empty.png"))
    }

    @MainActor
    private func settle(_ model: HeftModel) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while model.scanning || model.changingFiles {
            guard ContinuousClock.now < end else { throw OperationError("Fixture operation did not finish.") }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(model.error)
    }

    @MainActor
    private func capture(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}
#endif
