import AppKit
import Foundation
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers
@testable import HeftMap
@testable import HeftMapFixtures

/// GPU tests. Skipped (not failed) on machines without Metal.
@MainActor
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Metal is unavailable"))
struct MapRenderingTests {
    static let viewSize = CGSize(width: 800, height: 500)

    func makeController(flat: Bool = false, fixture: MapFixture = .developerWorkspace()) -> MapController {
        let c = MapController()
        c.view.frame = CGRect(origin: .zero, size: Self.viewSize)
        c.labelProvider = { fixture.label(for: $0) }
        c.displayMode = flat ? .flat : .perspective
        c.setLayout(fixture.layout)
        c.finishAnimations()
        return c
    }

    @Test(arguments: [1, 4])
    func frameTargetsUseTransientStorageAndFollowDrawableSize(requestedSamples: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MapRenderer(device: device, sampleCount: requestedSamples)
        let storage: MTLStorageMode = device.supportsFamily(.apple1) ? .memoryless : .private
        var firstDepth: MTLTexture?

        for height in [32, 32, 64] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: renderer.colorFormat, width: 32, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            let output = try #require(device.makeTexture(descriptor: descriptor))
            let pass = try #require(renderer.framePass(output: output))
            let depth = try #require(pass.depthAttachment.texture)
            #expect(depth.height == height)
            #expect(depth.storageMode == storage)
            #expect(depth.sampleCount == renderer.sampleCount)
            if let firstDepth {
                #expect((depth === firstDepth) == (height == firstDepth.height))
            } else {
                firstDepth = depth
            }

            let color = try #require(pass.colorAttachments[0])
            if renderer.sampleCount > 1 {
                #expect(color.texture?.storageMode == storage)
                #expect(color.resolveTexture === output)
                #expect(color.storeAction == .multisampleResolve)
            } else {
                #expect(color.texture === output)
                #expect(color.storeAction == .store)
            }
        }
    }

    // MARK: Picking

    @Test func flatPickingIsExactAtBoxEdges() throws {
        let c = makeController(flat: true)
        let renderer = try #require(c.renderer)
        let w = Int(Self.viewSize.width), h = Int(Self.viewSize.height)
        let ids = renderer.pickRegion(c.frameState(for: Self.viewSize), drawableSize: Self.viewSize,
                                      viewSize: Self.viewSize, region: MTLRegionMake2D(0, 0, w, h))
        #expect(ids.count == w * h)
        func at(_ x: Int, _ y: Int) -> Int? { x >= 0 && y >= 0 && x < w && y < h ? ids[y * w + x] : nil }

        let proj = c.projector(viewSize: Self.viewSize)
        let geo = c.state.geometry(aspect: c.layout.aspectRatio)
        var checked = 0
        for i in 0..<c.layout.count {
            let b = geo.bounds(of: c.layout.box(at: i))
            let r = try #require(proj.rect(min: b.min, max: b.max))
            guard r.width >= 4, r.height >= 4 else { continue }
            // Pixel (px, py) is covered when its center (px + 0.5) lies inside the rect. The GPU
            // snaps vertices to 1/256 px, so the CPU reference keeps centers 1/64 px clear of edges.
            let tol: CGFloat = 1.0 / 64
            let left = Int(ceil(r.minX - 0.5 + tol)), right = Int(ceil(r.maxX - 0.5 - tol)) - 1
            let top = Int(ceil(r.minY - 0.5 + tol)), bottom = Int(ceil(r.maxY - 0.5 - tol)) - 1
            let midX = (left + right) / 2, midY = (top + bottom) / 2
            for (x, y) in [(midX, midY), (left, midY), (right, midY), (midX, top), (midX, bottom)] {
                #expect(at(x, y) == i, "box \(i) pixel (\(x), \(y)) picked \(String(describing: at(x, y))) rect \(r) box \(c.layout.box(at: i))")
            }
            let outLeft = Int(floor(r.minX - 0.5 - tol)), outRight = Int(floor(r.maxX - 0.5 + tol)) + 1
            let outTop = Int(floor(r.minY - 0.5 - tol)), outBottom = Int(floor(r.maxY - 0.5 + tol)) + 1
            for (x, y) in [(outLeft, midY), (outRight, midY), (midX, outTop), (midX, outBottom)] {
                #expect(at(x, y) != i, "pixel (\(x), \(y)) outside box \(i) picked it")
            }
            checked += 1
        }
        #expect(checked > 300)
    }

    @Test func perspectiveHitTestMatchesTopFace() throws {
        let c = makeController()
        // The box under the screen center must have its projected footprint around that point.
        let center = CGPoint(x: Self.viewSize.width / 2, y: Self.viewSize.height / 2)
        let hitIndex = try #require(c.hitIndex(at: center, viewSize: Self.viewSize, scale: 1))
        let b = c.state.geometry(aspect: c.layout.aspectRatio).bounds(of: c.layout.box(at: hitIndex))
        let r = try #require(c.projector(viewSize: Self.viewSize).rect(min: b.min, max: b.max))
        #expect(r.insetBy(dx: -1, dy: -1).contains(center))
        // Background corners hit nothing.
        #expect(c.hitIndex(at: CGPoint(x: 2, y: 2), viewSize: Self.viewSize, scale: 1) == nil)
    }

    // MARK: Keyboard & accessibility

    func key(_ chars: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: false, keyCode: code)!
    }

    @Test func keyboardSelectsActivatesAndGoesUp() throws {
        let c = makeController()
        let view = try #require(c.mapView)
        var activated: [UInt32] = []
        var wentUp = 0
        c.onActivate = { activated.append($0.nodeID) }
        c.onNavigateUp = { wentUp += 1 }

        view.keyDown(with: key(String(UnicodeScalar(UInt32(NSHomeFunctionKey))!), code: 115))
        let largest = MapNavigator.sizeOrder(c.layout)[0]
        #expect(c.state.selectedIndex == largest)
        #expect(c.selectedNodeID == c.layout.box(at: largest).nodeID)

        view.keyDown(with: key("\t", code: 48))
        #expect(c.state.selectedIndex == largest) // Tab belongs to the window focus loop.

        // Arrow keys move to a neighbour; from any box at least one direction has one.
        let before = c.state.selectedIndex
        let arrows: [(Int, UInt16)] = [(NSRightArrowFunctionKey, 124), (NSLeftArrowFunctionKey, 123),
                                       (NSDownArrowFunctionKey, 125), (NSUpArrowFunctionKey, 126)]
        for (scalar, code) in arrows where c.state.selectedIndex == before {
            view.keyDown(with: key(String(UnicodeScalar(UInt32(scalar))!), code: code))
        }
        #expect(c.state.selectedIndex != nil && c.state.selectedIndex != before)

        view.keyDown(with: key("\r", code: 36))
        #expect(activated == [c.selectedNodeID!])

        view.keyDown(with: key("\u{1b}", code: 53))
        #expect(wentUp == 1)

        // Accessibility exposes the selection with the app's label text.
        let focused = try #require(view.accessibilityFocusedUIElement as? MapAccessibilityElement)
        #expect(focused.index == c.state.selectedIndex)
        let title = try #require(c.labelProvider?(c.selectedNodeID!)?.title)
        #expect(focused.accessibilityLabel()?.contains(title) == true)
        #expect((view.accessibilityChildren()?.count ?? 0) <= 65)
        #expect(view.accessibilityRole() == .layoutArea)
    }

    @Test func transitionsSettleToIdentity() {
        let c = makeController()
        let fixture = MapFixture.developerWorkspace()
        c.setLayout(fixture.layout, transition: .diveIn(from: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.25)))
        c.finishAnimations()
        #expect(c.state.sceneTransform == SIMD4(1, 1, 0, 0))
        #expect(c.state.heightAnimation == 1)
        c.setLayout(fixture.layout, transition: .riseOut(to: CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25)))
        c.finishAnimations()
        #expect(c.state.sceneTransform == SIMD4(1, 1, 0, 0))
        #expect(c.mapView?.isPaused == true, "the view idles after animations")
    }

    // MARK: Screenshots

    static let snapshotDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Snapshots")
    static let outputDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/heft-map-snapshots")

    static func pixels(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }

    static func write(_ image: CGImage, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test(arguments: ["dark", "light", "flat", "emphasis"])
    func snapshotMatchesReference(_ name: String) throws {
        let fixture = MapFixture.developerWorkspace()
        let c = makeController(flat: name == "flat", fixture: fixture)
        c.appearance = name == "light" ? .light : .dark
        if name == "emphasis" {
            let safe = fixture.nodes.values.filter { $0.category == .safe }.map(\.id)
            c.emphasizedNodeIDs = Set(safe)
            c.selectedNodeID = fixture.layout.box(at: MapNavigator.sizeOrder(fixture.layout)[0]).nodeID
        }
        let image = try #require(c.renderImage(size: Self.viewSize, scale: 1))
        #expect(image.width == 800 && image.height == 500)
        try Self.write(image, Self.outputDirectory.appendingPathComponent("\(name).png"))

        let actual = Self.pixels(image)
        // Not blank: many distinct colours.
        var distinct = Set<UInt32>()
        for offset in stride(from: 0, to: actual.count, by: 4 * 97) {
            let red = UInt32(actual[offset]) << 16
            let green = UInt32(actual[offset + 1]) << 8
            let blue = UInt32(actual[offset + 2])
            distinct.insert(red | green | blue)
        }
        #expect(distinct.count > 20)

        let refURL = Self.snapshotDirectory.appendingPathComponent("\(name).png")
        if ProcessInfo.processInfo.environment["HEFT_RECORD_SNAPSHOTS"] == "1" || !FileManager.default.fileExists(atPath: refURL.path) {
            try Self.write(image, refURL)
            Issue.record("Recorded new reference \(refURL.lastPathComponent); re-run to compare.")
            return
        }
        let src = try #require(CGImageSourceCreateWithURL(refURL as CFURL, nil))
        let ref = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let expected = Self.pixels(ref)
        #expect(expected.count == actual.count)
        // GPUs differ slightly in rasterization and MSAA resolve; compare loosely.
        var total = 0, bad = 0
        for i in stride(from: 0, to: min(expected.count, actual.count), by: 4) {
            let d = (0..<3).map { abs(Int(expected[i + $0]) - Int(actual[i + $0])) }.max()!
            total += d
            if d > 48 { bad += 1 }
        }
        let pixels = actual.count / 4
        let mean = Double(total) / Double(pixels)
        #expect(mean < 2.0, "mean channel difference \(mean)")
        #expect(Double(bad) / Double(pixels) < 0.01, "\(bad) pixels differ strongly")
    }

    // MARK: Performance

    @Test func twentyThousandBoxesFitTheFrameBudget() throws {
        let fixture = MapFixture.stress(boxes: 20_000)
        let c = makeController(fixture: fixture)
        #expect(c.layout.count >= 19_000)
        let renderer = try #require(c.renderer)
        // Retina MacBook-class drawable, 4× MSAA, camera orbiting.
        let times = renderer.benchmark(c.state, pixelSize: CGSize(width: 2560, height: 1600), frames: 90).dropFirst(10).sorted()
        let median = times[times.count / 2], p95 = times[Int(Double(times.count) * 0.95)]
        print("HeftMap GPU frame time, \(c.layout.count) boxes @ 2560×1600 ×\(renderer.sampleCount) MSAA on \(renderer.device.name): median \(String(format: "%.2f", median)) ms, p95 \(String(format: "%.2f", p95)) ms")
        #expect(median < 1000.0 / 60, "median GPU frame time \(median) ms exceeds 60 fps budget")

        let pickStart = Date()
        for i in 0..<50 { _ = c.hitIndex(at: CGPoint(x: 100 + i * 10, y: 250), viewSize: Self.viewSize, scale: 2) }
        let pickMs = Date().timeIntervalSince(pickStart) * 1000 / 50
        print("HeftMap pick latency (CPU wall, incl. GPU round trip): \(String(format: "%.2f", pickMs)) ms")
        #expect(pickMs < 8)
    }
}
