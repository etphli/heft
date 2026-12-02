// heft-film — renders the website films.
//
//   swift run --package-path site/tools/film heft-film <captures-dir> <out-dir>
//
// <captures-dir> must hold the native app captures fixture-cleanup.png,
// fixture-preview.png and fixture-undo.png (fixture workspace, synthetic data).
// Writes map-exploration.mp4, preview-undo.mp4, a JPEG poster and a WebVTT caption
// track for each film. Every map frame comes from HeftMap's own Metal renderer drawing
// the deterministic `MapFixture.developerWorkspace` layout.
import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import Vision
import simd
@testable import HeftMap
import HeftMapFixtures

let W = 1280, H = 720, FPS: Int32 = 30
let size = CGSize(width: W, height: H)

// MARK: Easing and small helpers

func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
func smooth(_ x: Double) -> Double { let t = clamp01(x); return t * t * (3 - 2 * t) }
func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
/// 0→1 over [a, a+fade], 1 until b-fade, then →0 at b.
func window(_ t: Double, _ a: Double, _ b: Double, fade: Double = 0.35) -> Double {
    smooth((t - a) / fade) * smooth((b - t) / fade)
}

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The preview sheet prints each item's absolute path. The fixture lives in a per-run
/// temporary folder, so the film replaces that prefix with a visible "fixture folder" tag.
func maskFixturePrefix(_ img: CGImage, lines: CGRect, tail: String, fontSize: CGFloat) -> CGImage {
    let w = img.width, h = img.height
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    let flip = { (r: CGRect) in CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height) }
    ctx.setFillColor(CGColor(srgbRed: 30 / 255, green: 30 / 255, blue: 30 / 255, alpha: 1))
    ctx.fill(flip(lines))
    let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
    let tag = NSAttributedString(string: "fixture folder", attributes: [
        .font: NSFont.systemFont(ofSize: fontSize * 0.8, weight: .medium), .foregroundColor: NSColor(white: 0.08, alpha: 1)])
    let tagSize = tag.size()
    let pill = CGRect(x: lines.minX + 4, y: lines.minY + 6, width: tagSize.width + 22, height: fontSize * 1.35)
    ctx.setFillColor(color(0xF2A23A))
    ctx.addPath(CGPath(roundedRect: flip(pill), cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil))
    ctx.fillPath()
    tag.draw(at: CGPoint(x: pill.minX + 11, y: CGFloat(h) - pill.maxY + (pill.height - tagSize.height) / 2))
    let rest = NSAttributedString(string: tail, attributes: [
        .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor(white: 0.9, alpha: 1)])
    rest.draw(at: CGPoint(x: pill.maxX + 2, y: CGFloat(h) - pill.maxY + (pill.height - rest.size().height) / 2))
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func loadImage(_ path: String, mask: ((CGImage) -> CGImage)? = nil) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        FileHandle.standardError.write(Data("Missing capture: \(path)\n".utf8)); exit(1)
    }
    let img = mask?(raw) ?? raw
    let leaks = leakedPaths(in: img)
    guard leaks.isEmpty else {
        FileHandle.standardError.write(Data("Refusing \(URL(fileURLWithPath: path).lastPathComponent): shows \(leaks)\n".utf8)); exit(3)
    }
    return img
}

/// Text in an image that looks like a machine-specific path; empty when clean.
func leakedPaths(in image: CGImage) -> [String] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: image).perform([request])
    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    let markers = ["/Users/", "/private/", "/var/folders", "/tmp/", "~/", "likht", "Heft-Fixture-"]
    return lines.filter { line in markers.contains { line.localizedCaseInsensitiveContains($0) } }
}

func iconImage() -> CGImage? {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../../../../assets/icon.svg").standardized
    guard let ns = NSImage(contentsOf: url) else { return nil }
    var r = CGRect(x: 0, y: 0, width: 256, height: 256)
    return ns.cgImage(forProposedRect: &r, context: nil, hints: nil)
}

// MARK: Drawing in top-left coordinates

struct Canvas {
    let ctx: CGContext
    func rect(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: CGFloat(H) - r.maxY, width: r.width, height: r.height) }

    func fill(_ r: CGRect, _ c: CGColor, radius: CGFloat = 0) {
        ctx.setFillColor(c)
        ctx.addPath(CGPath(roundedRect: rect(r), cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
    }

    func image(_ img: CGImage, in r: CGRect, alpha: CGFloat = 1, radius: CGFloat = 0) {
        ctx.saveGState()
        ctx.setAlpha(alpha)
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: rect(r), cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: rect(r))
        ctx.restoreGState()
    }

    /// Draws text with its top-left corner at `p`; returns the size used.
    @discardableResult
    func text(_ s: String, at p: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
              color c: CGColor = color(0xFFFFFF), alpha: CGFloat = 1, width: CGFloat = 1000,
              tracking: CGFloat = 0, align: NSTextAlignment = .left) -> CGSize {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineHeightMultiple = 1.08
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor(cgColor: c)!.withAlphaComponent(alpha * (NSColor(cgColor: c)!.alphaComponent)),
            .kern: tracking, .paragraphStyle: style,
        ]
        let str = NSAttributedString(string: s, attributes: attrs)
        let bounds = str.boundingRect(with: CGSize(width: width, height: 400), options: [.usesLineFragmentOrigin])
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        str.draw(with: rect(CGRect(x: p.x, y: p.y, width: width, height: ceil(bounds.height))),
                 options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
        return CGSize(width: ceil(bounds.width), height: ceil(bounds.height))
    }

    func measure(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).size().width
    }

    func verticalShade(from y0: CGFloat, to y1: CGFloat, alpha: CGFloat) {
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                           colors: [color(0x000000, 0), color(0x000000, alpha)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: CGFloat(H) - y0), end: CGPoint(x: 0, y: CGFloat(H) - y1), options: [])
    }
}

// MARK: Shared overlays

struct Caption { var start: Double; var end: Double; var title: String; var body: String }

func drawCaption(_ cv: Canvas, _ caps: [Caption], t: Double) {
    for c in caps {
        let a = CGFloat(window(t, c.start, c.end, fade: 0.4))
        guard a > 0.001 else { continue }
        let rise = CGFloat(1 - smooth((t - c.start) / 0.5)) * 10
        cv.ctx.saveGState(); cv.ctx.setAlpha(a)
        cv.verticalShade(from: 470, to: 720, alpha: 0.78)
        cv.text(c.title, at: CGPoint(x: 64, y: 588 + rise), size: 30, weight: .semibold, tracking: -0.3)
        cv.text(c.body, at: CGPoint(x: 64, y: 630 + rise), size: 19, alpha: 0.72, width: 900)
        cv.ctx.restoreGState()
    }
}

func drawBadge(_ cv: Canvas, alpha: Double) {
    guard alpha > 0.001 else { return }
    cv.ctx.saveGState(); cv.ctx.setAlpha(CGFloat(alpha))
    let label = "Synthetic fixture data"
    let w = cv.measure(label, size: 14, weight: .medium) + 30
    let r = CGRect(x: CGFloat(W) - 40 - w, y: 32, width: w, height: 30)
    cv.fill(r, color(0x000000, 0.55), radius: 15)
    cv.fill(CGRect(x: r.minX + 13, y: r.midY - 3, width: 6, height: 6), color(0xF2A23A), radius: 3)
    cv.text(label, at: CGPoint(x: r.minX + 24, y: r.minY + 6), size: 14, weight: .medium, alpha: 0.9)
    cv.ctx.restoreGState()
}

func drawSteps(_ cv: Canvas, _ steps: [String], active: Int, alpha: Double) {
    guard alpha > 0.001 else { return }
    cv.ctx.saveGState(); cv.ctx.setAlpha(CGFloat(alpha))
    var x: CGFloat = 40
    for (i, s) in steps.enumerated() {
        let on = i == active, done = i < active
        let label = "\(i + 1)  \(s)"
        let w = cv.measure(label, size: 14, weight: .medium) + 26
        let r = CGRect(x: x, y: 32, width: w, height: 30)
        cv.fill(r, on ? color(0xFFFFFF, 0.92) : color(0x000000, 0.55), radius: 15)
        cv.text(label, at: CGPoint(x: x + 13, y: 38), size: 14, weight: .medium,
                color: on ? color(0x0A0A0A) : color(0xFFFFFF), alpha: on ? 1 : (done ? 0.75 : 0.45))
        x += w + 8
    }
    cv.ctx.restoreGState()
}

func drawTitleCard(_ cv: Canvas, icon: CGImage?, title: String, line: String, alpha: Double) {
    guard alpha > 0.001 else { return }
    cv.ctx.saveGState(); cv.ctx.setAlpha(CGFloat(alpha))
    cv.fill(CGRect(x: 0, y: 0, width: W, height: H), color(0x000000))
    if let icon { cv.image(icon, in: CGRect(x: 64, y: 268, width: 64, height: 64)) }
    cv.text(title, at: CGPoint(x: 64, y: 350), size: 54, weight: .semibold, tracking: -1.2)
    cv.text(line, at: CGPoint(x: 64, y: 420), size: 22, alpha: 0.6, width: 900)
    cv.ctx.restoreGState()
}

// MARK: Video writer

final class Film {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    var frame: Int64 = 0
    var keep: [Int: CGImage] = [:]
    let posterFrame: Int

    init(url: URL, posterFrame: Int, bitrate: Int) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: W, AVVideoHeightKey: H,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: true,
                AVVideoExpectedSourceFrameRateKey: FPS,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        self.posterFrame = posterFrame
    }

    func add(_ draw: (Canvas) -> Void) {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
        guard let pb else { fatalError("pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: W, height: H, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        draw(Canvas(ctx: ctx))
        if Int(frame) == posterFrame { keep[posterFrame] = ctx.makeImage() }
        CVPixelBufferUnlockBaseAddress(pb, [])
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        adaptor.append(pb, withPresentationTime: CMTime(value: frame, timescale: FPS))
        frame += 1
    }

    func finish(poster: URL) {
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        if let error = writer.error { FileHandle.standardError.write(Data("Encoding failed: \(error)\n".utf8)); exit(1) }
        if let img = keep[posterFrame],
           let dest = CGImageDestinationCreateWithURL(poster as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
    }
}

func writeVTT(_ caps: [Caption], to url: URL) throws {
    func ts(_ s: Double) -> String {
        let ms = Int((s * 1000).rounded())
        return String(format: "00:%02d:%02d.%03d", ms / 60000, (ms / 1000) % 60, ms % 1000)
    }
    var out = "WEBVTT\n\n"
    for (i, c) in caps.enumerated() {
        out += "\(i + 1)\n\(ts(c.start)) --> \(ts(c.end))\n\(c.title)\n\(c.body)\n\n"
    }
    try out.write(to: url, atomically: true, encoding: .utf8)
}

// MARK: Map driver

/// Drives a real MapController on a fixed clock. Animation start times come from
/// CACurrentMediaTime(), so each trigger records that instant and later frames step
/// the controller with `trigger + film time elapsed`.
@MainActor
final class MapDirector {
    let map = MapController()
    let fixture = MapFixture.developerWorkspace(aspectRatio: Float(size.width / size.height))
    private var animOrigin: (real: CFTimeInterval, film: Double)?

    init() {
        map.view.frame = CGRect(origin: .zero, size: size)
        map.appearance = .dark
        map.labelProvider = { [fixture] in fixture.label(for: $0) }
        map.setLayout(fixture.layout)
    }

    func trigger(at t: Double, _ action: (MapController) -> Void) {
        let real = CACurrentMediaTime()
        action(map)
        animOrigin = (real, t)
    }

    private var cameraMove: (from: MapCamera, to: MapCamera, start: Double, duration: Double)?

    /// A scripted camera glide (same interpolation as the controller's own animations).
    func move(from: MapCamera, to: MapCamera, at t: Double, duration: Double) {
        cameraMove = (from, to, t, duration)
    }

    func render(at t: Double) -> CGImage {
        if let o = animOrigin { map.stepAnimation(now: o.real + (t - o.film)) }
        if let m = cameraMove {
            let u = Float(smooth((t - m.start) / m.duration))
            map.state.camera = MapCamera.lerp(m.from, m.to, u)
            if t >= m.start + m.duration { cameraMove = nil }
        }
        return map.renderImage(size: size, scale: 1)!
    }

    func cancelMove() { cameraMove = nil }

    /// A camera that frames the union of `boxes`, using the renderer's own fit.
    func camera(fitting boxes: [MapBox], yaw: Float, pitch: Float, margin: Float) -> MapCamera {
        let g = map.state.geometry(aspect: fixture.layout.aspectRatio)
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for b in boxes { let r = g.bounds(of: b); lo = simd_min(lo, r.min); hi = simd_max(hi, r.max) }
        var cam = map.state.camera
        cam.yaw = yaw
        cam.pitch = pitch
        cam.fit(points: MapSceneGeometry.corners(min: lo, max: hi), viewAspect: Float(size.width / size.height),
                flat: false, margin: margin)
        return cam
    }

    /// Path inside the fixture without the fixture's root folder name.
    func displayPath(_ id: UInt32) -> String {
        let p = fixture.nodes[id]?.path ?? ""
        return p.split(separator: "/").dropFirst(2).joined(separator: "/")
    }

    func bytes(_ id: UInt32) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(fixture.nodes[id]?.bytes ?? 0), countStyle: .file)
    }

    /// Leaf boxes ordered by footprint, largest first.
    func boxes(where match: (MapBox, MapFixture.Node) -> Bool) -> [MapBox] {
        (0..<fixture.layout.count).map { fixture.layout.box(at: $0) }
            .filter { b in fixture.nodes[b.nodeID].map { match(b, $0) } ?? false }
            .sorted { $0.width * $0.depth > $1.width * $1.depth }
    }

    func nodeID(path suffix: String) -> UInt32? {
        fixture.nodes.values.first { $0.path.hasSuffix(suffix) }?.id
    }

    func totalBytes(underPath prefix: String) -> UInt64 {
        fixture.nodes.values.filter { $0.path == prefix }.map(\.bytes).first ?? 0
    }
}

// MARK: Film 1 — map exploration

@MainActor
func mapExploration(out: URL, icon: CGImage?) throws {
    let d = MapDirector()
    let careful = d.boxes { b, _ in b.category == .careful }.first!
    let carefulFolder = d.displayPath(careful.nodeID).split(separator: "/").dropLast().joined(separator: "/")
    // The careful leaf sits in build/obj/; describe and highlight the whole build folder.
    let buildFolder = carefulFolder.split(separator: "/").dropLast().joined(separator: "/")
    let buildNode = d.fixture.nodes.values.first { d.displayPath($0.id) == buildFolder }
    let buildSize = ByteCountFormatter.string(fromByteCount: Int64(buildNode?.bytes ?? 0), countStyle: .file)
    let safeIDs = Set(d.boxes { b, _ in b.category == .safe }.map(\.nodeID))
    let safeBytes = d.fixture.nodes.values.filter { $0.category == .safe && safeIDs.contains($0.id) }.reduce(UInt64(0)) { $0 + $1.bytes }
    let safeLabel = ByteCountFormatter.string(fromByteCount: Int64(safeBytes), countStyle: .file)

    let total = 25.0
    let caps = [
        Caption(start: 2.6, end: 8.2, title: "Your disk as a city of folders",
                body: "Each block is a file or folder. Its footprint is the space it takes on disk."),
        Caption(start: 8.4, end: 13.6, title: "A \(buildSize) build folder",
                body: "\(buildFolder). Amber stripes mark items that need extra confirmation or are locked."),
        Caption(start: 13.8, end: 18.4, title: "Mint blocks match a cleanup rule",
                body: "\(safeLabel) of caches and build folders that tools can rebuild. Heft only recommends them."),
        Caption(start: 18.6, end: 22.2, title: "Flat view for side-by-side sizes",
                body: "Switch between 3D and flat at any time. Patterns keep categories readable without color."),
    ]
    let film = try Film(url: out.appendingPathComponent("map-exploration.mp4"), posterFrame: Int(11.5 * 30), bitrate: 1_000_000)
    let n = Int(total * Double(FPS))
    var fired = Set<String>()
    func once(_ key: String, _ t: Double, at: Double, _ body: () -> Void) {
        if t >= at && !fired.contains(key) { fired.insert(key); body() }
    }
    var baseYaw: Float = 0
    for f in 0..<n {
        let t = Double(f) / Double(FPS)
        once("rise", t, at: 1.9) {
            d.trigger(at: t) { $0.setLayout(d.fixture.layout, transition: .diveIn(from: CGRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1))) }
            baseYaw = d.map.state.camera.yaw
        }
        // a slow orbit while the overview caption is up
        if t >= 2.4 && t < 8.4 && d.map.state.flat == false {
            d.map.state.camera.yaw = baseYaw + Float(smooth((t - 2.4) / 6.0)) * 0.32
        }
        once("focus", t, at: 8.4) {
            d.map.selectedNodeID = careful.nodeID
            d.map.emphasizedNodeIDs = Set(d.boxes { _, n in n.path.contains(buildFolder + "/") }.map(\.nodeID))
            let start = d.map.state.camera
            let build = d.boxes { _, n in n.path.contains(buildFolder + "/") }
            let end = d.camera(fitting: build, yaw: start.yaw + 0.12, pitch: 0.82, margin: 0.78)
            d.move(from: start, to: end, at: t, duration: 2.4)
        }
        once("safe", t, at: 13.8) {
            d.map.selectedNodeID = nil
            d.map.emphasizedNodeIDs = safeIDs
            d.trigger(at: t) { $0.resetCamera() }
            d.cancelMove()
        }
        once("flat", t, at: 18.6) {
            d.map.emphasizedNodeIDs = []
            d.trigger(at: t) { $0.displayMode = .flat }
        }
        once("flat-room", t, at: 19.1) {
            var end = d.map.state.camera
            end.distance *= 1.22
            end.target.z += 0.05
            d.move(from: d.map.state.camera, to: end, at: t, duration: 1.6)
        }
        let mapImage = d.render(at: t)
        film.add { cv in
            cv.fill(CGRect(x: 0, y: 0, width: W, height: H), color(0x18202B))
            cv.image(mapImage, in: CGRect(x: 0, y: 0, width: W, height: H))
            drawBadge(cv, alpha: window(t, 2.2, 22.6, fade: 0.5))
            drawCaption(cv, caps, t: t)
            drawTitleCard(cv, icon: icon, title: "Heft", line: "See what fills your Mac. Map exploration.",
                          alpha: 1 - smooth((t - 1.6) / 0.7))
            drawTitleCard(cv, icon: icon, title: "Heft for macOS", line: "Free and open source. github.com/etphli/heft",
                          alpha: smooth((t - 22.4) / 0.7))
        }
    }
    film.finish(poster: out.appendingPathComponent("map-exploration.jpg"))
    try writeVTT(caps, to: out.appendingPathComponent("map-exploration.vtt"))
}

// MARK: Film 2 — preview and undo

struct Still {
    var image: CGImage
    /// Keyframes: time, crop centre (0…1 of image), crop width as a fraction of the image width.
    var keys: [(t: Double, cx: Double, cy: Double, w: Double)]
    var cardAspect: Double
    var maxBox = CGSize(width: 1160, height: 470)

    func draw(_ cv: Canvas, t: Double, alpha: Double, lift: Double) {
        guard alpha > 0.001 else { return }
        let iw = Double(image.width), ih = Double(image.height)
        let aspect = cardAspect
        var card = CGSize(width: maxBox.width, height: maxBox.width / aspect)
        if card.height > maxBox.height { card = CGSize(width: maxBox.height * aspect, height: maxBox.height) }
        let origin = CGPoint(x: (CGFloat(W) - card.width) / 2, y: 92 + (maxBox.height - card.height) / 2 + CGFloat(lift))
        // interpolate keyframes
        var k = keys[0]
        if let j = keys.firstIndex(where: { $0.t > t }), j > 0 {
            let a = keys[j - 1], b = keys[j], u = smooth((t - a.t) / (b.t - a.t))
            k = (t, lerp(a.cx, b.cx, u), lerp(a.cy, b.cy, u), lerp(a.w, b.w, u))
        } else if t >= keys.last!.t { k = keys.last! }
        var cw = k.w * iw, ch = cw / aspect
        if ch > ih { ch = ih; cw = ch * aspect }
        let cx = min(max(k.cx * iw, cw / 2), iw - cw / 2), cy = min(max(k.cy * ih, ch / 2), ih - ch / 2)
        let crop = CGRect(x: cx - cw / 2, y: cy - ch / 2, width: cw, height: ch).integral
        guard let piece = image.cropping(to: crop) else { return }
        let r = CGRect(origin: origin, size: card)
        cv.ctx.saveGState(); cv.ctx.setAlpha(CGFloat(alpha))
        cv.ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 50, color: color(0x000000, 0.7))
        cv.fill(r, color(0x1E2128), radius: 14)
        cv.ctx.setShadow(offset: .zero, blur: 0, color: nil)
        cv.image(piece, in: r, radius: 14)
        cv.ctx.setStrokeColor(color(0xFFFFFF, 0.12)); cv.ctx.setLineWidth(1)
        cv.ctx.addPath(CGPath(roundedRect: cv.rect(r).insetBy(dx: 0.5, dy: 0.5), cornerWidth: 14, cornerHeight: 14, transform: nil))
        cv.ctx.strokePath()
        cv.ctx.restoreGState()
    }
}

@MainActor
func previewUndo(out: URL, captures: URL, icon: CGImage?) throws {
    let d = MapDirector()
    let targetFolder = "projects/indexer/target"
    let targetIDs = Set(d.boxes { _, n in n.path.contains(targetFolder + "/") }.map(\.nodeID))

    let cleanupImage = loadImage(captures.appendingPathComponent("fixture-cleanup.png").path)
    // Crop keys: time, centre x/y (fraction of the capture), crop width (fraction).
    let cleanup = Still(image: cleanupImage,
                        keys: [(7.0, 0.5, 0.3, 1.0), (8.2, 0.5, 0.3, 1.0), (10.2, 0.28, 0.43, 0.56), (11.4, 0.28, 0.43, 0.56), (12.6, 0.70, 0.86, 0.56)],
                        cardAspect: 2.3)
    let previewPath = captures.appendingPathComponent("fixture-preview.png").path
    let preview: Still
    if CommandLine.arguments.contains("--preview-from-cleanup") {
        // Until a clean preview-sheet capture exists, show the cleanup footer that opens it.
        preview = Still(image: cleanupImage, keys: [(12.6, 0.70, 0.86, 0.56), (16.8, 0.80, 0.93, 0.42)], cardAspect: 2.3)
    } else {
        // Path lines sit at y 196…262 of the 1320×780 sheet capture.
        let img = loadImage(previewPath) { raw in
            guard raw.width == 1320, raw.height == 780 else { return raw }
            return maskFixturePrefix(raw, lines: CGRect(x: 52, y: 196, width: 1218, height: 68),
                                     tail: "/Workspace/indexer/target", fontSize: 24)
        }
        preview = Still(image: img, keys: [(12.6, 0.5, 0.5, 1.0), (14.0, 0.5, 0.5, 1.0), (16.8, 0.40, 0.42, 0.8)],
                        cardAspect: Double(img.width) / Double(img.height))
    }
    let undo = Still(image: loadImage(captures.appendingPathComponent("fixture-undo.png").path),
                     keys: [(17.0, 0.39, 0.5, 0.78), (18.4, 0.39, 0.5, 0.78), (21.8, 0.31, 0.30, 0.62)],
                     cardAspect: 2.3)

    let caps = [
        Caption(start: 2.6, end: 6.8, title: "Heft spots a Rust build folder",
                body: "indexer/target is build output that cargo build can recreate. Heft recommends it, nothing more."),
        Caption(start: 7.0, end: 12.4, title: "You choose each item",
                body: "Recommendations show confidence, git state, open files and rebuild cost. Locked items stay locked."),
        Caption(start: 12.6, end: 16.8, title: "Preview before anything moves",
                body: "The sheet lists every selected path. Heft checks each item again, then moves it to Trash."),
        Caption(start: 17.0, end: 21.8, title: "Undo puts it back",
                body: "The ledger restores items from Trash and reports the measured change in free space."),
    ]
    let steps = ["Find", "Select", "Preview", "Undo"]
    let total = 25.0
    let film = try Film(url: out.appendingPathComponent("preview-undo.mp4"), posterFrame: Int(10.6 * 30), bitrate: 1_000_000)
    var fired = Set<String>()
    for f in 0..<Int(total * Double(FPS)) {
        let t = Double(f) / Double(FPS)
        if t >= 1.9 && !fired.contains("rise") {
            fired.insert("rise")
            d.map.emphasizedNodeIDs = targetIDs
            d.trigger(at: t) { $0.setLayout(d.fixture.layout, transition: .diveIn(from: CGRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1))) }
        }
        if t >= 2.5 && !fired.contains("push") {
            fired.insert("push")
            let start = d.map.state.camera
            let target = d.boxes { _, n in n.path.contains(targetFolder + "/") }
            let end = d.camera(fitting: target, yaw: start.yaw - 0.3, pitch: 0.86, margin: 0.42)
            d.move(from: start, to: end, at: t, duration: 4.2)
        }
        let mapImage = t < 7.4 ? d.render(at: t) : nil
        let step = t < 7.0 ? 0 : t < 12.6 ? 1 : t < 17.0 ? 2 : 3
        film.add { cv in
            cv.fill(CGRect(x: 0, y: 0, width: W, height: H), color(0x000000))
            if let mapImage {
                cv.image(mapImage, in: CGRect(x: 0, y: 0, width: W, height: H), alpha: CGFloat(1 - smooth((t - 6.8) / 0.5)))
            }
            cleanup.draw(cv, t: t, alpha: window(t, 6.9, 12.6, fade: 0.45), lift: 14 * (1 - smooth((t - 6.9) / 0.6)))
            preview.draw(cv, t: t, alpha: window(t, 12.5, 17.0, fade: 0.45), lift: 14 * (1 - smooth((t - 12.5) / 0.6)))
            undo.draw(cv, t: t, alpha: window(t, 16.9, 22.2, fade: 0.45), lift: 14 * (1 - smooth((t - 16.9) / 0.6)))
            drawSteps(cv, steps, active: step, alpha: window(t, 2.2, 22.6, fade: 0.5))
            drawBadge(cv, alpha: window(t, 2.2, 22.6, fade: 0.5))
            drawCaption(cv, caps, t: t)
            drawTitleCard(cv, icon: icon, title: "Heft", line: "Recommend, preview, undo.",
                          alpha: 1 - smooth((t - 1.6) / 0.7))
            drawTitleCard(cv, icon: icon, title: "Nothing leaves without you", line: "Heft never deletes on its own. github.com/etphli/heft",
                          alpha: smooth((t - 22.4) / 0.7))
        }
    }
    film.finish(poster: out.appendingPathComponent("preview-undo.jpg"))
    try writeVTT(caps, to: out.appendingPathComponent("preview-undo.vtt"))
}

// MARK: Entry

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: heft-film <captures-dir> <out-dir> [map|undo]"); exit(2)
}
let captures = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
let which = args.dropFirst(3).first { !$0.hasPrefix("--") } ?? "all"
MainActor.assumeIsolated {
    _ = NSApplication.shared
    guard MTLCreateSystemDefaultDevice() != nil else { print("Metal is unavailable."); exit(1) }
    let icon = iconImage()
    do {
        if which != "undo" { try mapExploration(out: out, icon: icon) }
        if which != "map" { try previewUndo(out: out, captures: captures, icon: icon) }
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1)
    }
}
print("Wrote films to \(out.path)")
