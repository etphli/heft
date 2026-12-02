import CoreGraphics
import Foundation
import Metal
import simd

/// Mirrors `Uniforms` in HeftMap.metal. Field order and types must match.
struct MapUniforms {
    var viewProjection = matrix_identity_float4x4
    var cameraPosition = SIMD4<Float>.zero
    var lightDirection = SIMD4<Float>.zero
    var sceneTransform = SIMD4<Float>(1, 1, 0, 0)
    var edgeColor = SIMD4<Float>.zero
    var rimColor = SIMD4<Float>.zero
    var selectionColor = SIMD4<Float>.zero
    var plinthColor = SIMD4<Float>.zero
    var backgroundColor = SIMD4<Float>.zero
    var layoutAspect: Float = 1
    var heightScale: Float = 0.22
    var heightAnimation: Float = 1
    var minimumHeight: Float = 0.006
    var inset: Float = 0.0012
    var patternPeriod: Float = 0.01
    var edgeWidth: Float = 1
    var patternBoost: Float = 1
    var boxCount: UInt32 = 0
    var hoveredIndex: UInt32 = .max
    var selectedIndex: UInt32 = .max
    var flags: UInt32 = 0
}

struct MapCategoryStyle {
    var color: SIMD4<Float>
    var params: SIMD4<Float>
}

/// Everything the renderer needs to draw one frame.
struct MapFrameState {
    var camera = MapCamera()
    var flat = false
    var theme = MapTheme.dark
    var heightScale: Float = 0.22
    var sceneTransform = SIMD4<Float>(1, 1, 0, 0)
    var heightAnimation: Float = 1
    var hoveredIndex: Int?
    var selectedIndex: Int?
    var emphasisActive = false

    static let minimumHeight: Float = 0.006
    static let inset: Float = 0.0012

    func geometry(aspect: Float) -> MapSceneGeometry {
        MapSceneGeometry(aspect: aspect, heightScale: heightScale, minimumHeight: Self.minimumHeight,
                         inset: Self.inset, flat: flat, sceneTransform: sceneTransform,
                         heightAnimation: heightAnimation)
    }
}

enum MapRendererError: Error {
    case noDevice, shaderMissing, pipeline(String)
}

/// Owns GPU state and encodes the box pass and the picking pass.
final class MapRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
    let depthFormat: MTLPixelFormat = .depth32Float
    let sampleCount: Int

    private let colorPipeline: MTLRenderPipelineState
    private let pickPipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState

    private(set) var layout = MapLayout.empty
    private var geometryBuffer: MTLBuffer?
    private var categoryBuffer: MTLBuffer?
    private var emphasisBuffer: MTLBuffer?
    private var pickTargets: (color: MTLTexture, depth: MTLTexture)?
    private let pickReadback: MTLBuffer

    /// Last measured GPU time for the colour pass, in milliseconds.
    var lastGPUTimeMilliseconds: Double? { gpuTime.value }
    private let gpuTime = GPUTimeBox()

    init(device: MTLDevice, sampleCount: Int = 4) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw MapRendererError.noDevice }
        self.queue = queue
        self.sampleCount = device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1

        let library = try Self.makeLibrary(device: device)
        func pipeline(fragment: String, format: MTLPixelFormat, samples: Int) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = "HeftMap.\(fragment)"
            d.vertexFunction = library.makeFunction(name: "map_vertex")
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = format
            d.depthAttachmentPixelFormat = .depth32Float
            d.rasterSampleCount = samples
            do { return try device.makeRenderPipelineState(descriptor: d) }
            catch { throw MapRendererError.pipeline("\(error)") }
        }
        colorPipeline = try pipeline(fragment: "map_fragment", format: colorFormat, samples: self.sampleCount)
        pickPipeline = try pipeline(fragment: "map_pick_fragment", format: .r32Uint, samples: 1)

        let ds = MTLDepthStencilDescriptor()
        ds.depthCompareFunction = .less
        ds.isDepthWriteEnabled = true
        depthState = device.makeDepthStencilState(descriptor: ds)!
        pickReadback = device.makeBuffer(length: 4, options: .storageModeShared)!
    }

    private static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        // Xcode may precompile the shader into the bundle; SwiftPM command-line builds ship
        // the source, which compiles in a few milliseconds on first use.
        if let lib = try? device.makeDefaultLibrary(bundle: .module), lib.makeFunction(name: "map_vertex") != nil {
            return lib
        }
        guard let url = Bundle.module.url(forResource: "HeftMap", withExtension: "metal"),
              let source = try? String(contentsOf: url, encoding: .utf8)
        else { throw MapRendererError.shaderMissing }
        do { return try device.makeLibrary(source: source, options: MTLCompileOptions()) }
        catch { throw MapRendererError.pipeline("\(error)") }
    }

    // MARK: Content

    func setLayout(_ layout: MapLayout) {
        self.layout = layout
        func buffer(_ data: Data, _ label: String) -> MTLBuffer? {
            guard !data.isEmpty else { return nil }
            let b = data.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: data.count, options: .storageModeShared) }
            b?.label = label
            return b
        }
        geometryBuffer = buffer(layout.geometry, "HeftMap.geometry")
        categoryBuffer = buffer(layout.colors, "HeftMap.categories")
        emphasisBuffer = layout.count > 0 ? device.makeBuffer(length: layout.count, options: .storageModeShared) : nil
    }

    /// Marks which boxes stay bright while emphasis is active.
    func setEmphasis(_ indices: Set<Int>) {
        guard let b = emphasisBuffer else { return }
        let p = b.contents().bindMemory(to: UInt8.self, capacity: layout.count)
        memset(p, 0, layout.count)
        for i in indices where i >= 0 && i < layout.count { p[i] = 1 }
    }

    // MARK: Encoding

    private func uniforms(_ s: MapFrameState, viewSize: CGSize) -> MapUniforms {
        var s = s
        s.theme = s.theme.linear
        let viewAspect = Float(max(viewSize.width, 1) / max(viewSize.height, 1))
        var u = MapUniforms()
        u.viewProjection = s.camera.viewProjection(viewAspect: viewAspect, flat: s.flat)
        u.cameraPosition = SIMD4(s.camera.eye, 1)
        u.lightDirection = SIMD4(simd_normalize(SIMD3<Float>(-0.55, 0.8, 0.35)), 0)
        u.sceneTransform = s.sceneTransform
        u.edgeColor = s.theme.edge
        u.rimColor = s.theme.rim
        u.selectionColor = s.theme.selection
        u.plinthColor = s.theme.plinth
        u.backgroundColor = s.theme.background
        u.layoutAspect = layout.aspectRatio
        u.heightScale = s.heightScale
        u.heightAnimation = s.heightAnimation
        u.minimumHeight = MapFrameState.minimumHeight
        u.inset = MapFrameState.inset
        u.edgeWidth = s.theme.edgeWidth
        u.patternBoost = s.theme.patternBoost
        u.boxCount = UInt32(layout.count)
        u.hoveredIndex = s.hoveredIndex.map(UInt32.init) ?? .max
        u.selectedIndex = s.selectedIndex.map(UInt32.init) ?? .max
        u.flags = (s.flat ? 1 : 0) | (s.emphasisActive ? 2 : 0)
        // Pattern period ≈ 7 px on screen at the orbit target, snapped to powers of two so
        // it only changes in steps while zooming.
        let worldPerPixel = 2 * s.camera.distance * tan(s.camera.fovY / 2) / Float(max(viewSize.height, 1))
        u.patternPeriod = exp2(round(log2(max(worldPerPixel * 7, 1e-5))))
        return u
    }

    private func styles(_ theme: MapTheme) -> [MapCategoryStyle] {
        theme.categories.map { MapCategoryStyle(color: $0.color, params: SIMD4(Float($0.pattern.rawValue), $0.strength, 0, 0)) }
    }

    private func encodeBoxes(_ enc: MTLRenderCommandEncoder, uniforms u: MapUniforms, pick: Bool, theme: MapTheme) {
        var u = u
        enc.setDepthStencilState(depthState)
        enc.setCullMode(.none)
        enc.setVertexBytes(&u, length: MemoryLayout<MapUniforms>.stride, index: 0)
        // A 1-box dummy keeps the plinth drawable when the layout is empty.
        enc.setVertexBuffer(geometryBuffer ?? pickReadback, offset: 0, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<MapUniforms>.stride, index: 0)
        if !pick {
            var st = styles(theme)
            enc.setFragmentBytes(&st, length: MemoryLayout<MapCategoryStyle>.stride * st.count, index: 1)
            enc.setFragmentBuffer(categoryBuffer ?? pickReadback, offset: 0, index: 2)
            enc.setFragmentBuffer(emphasisBuffer ?? pickReadback, offset: 0, index: 3)
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 30, instanceCount: layout.count + 1)
    }

    /// Encodes one colour frame into `pass` (which must match `colorFormat`/`sampleCount`).
    func encodeFrame(_ state: MapFrameState, pass: MTLRenderPassDescriptor, viewSize: CGSize,
                     commandBuffer: MTLCommandBuffer) {
        let bg = state.theme.linear.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)
        pass.colorAttachments[0].loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "HeftMap.boxes"
        enc.setRenderPipelineState(colorPipeline)
        encodeBoxes(enc, uniforms: uniforms(state, viewSize: viewSize), pick: false, theme: state.theme.linear)
        enc.endEncoding()
        let box = gpuTime
        commandBuffer.addCompletedHandler { cb in
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            if ms > 0 { box.value = ms }
        }
    }

    // MARK: Picking

    private func pickTargets(width: Int, height: Int) -> (color: MTLTexture, depth: MTLTexture) {
        if let t = pickTargets, t.color.width == width, t.color.height == height { return t }
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: width, height: height, mipmapped: false)
        c.usage = [.renderTarget]
        c.storageMode = .private
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        let t = (device.makeTexture(descriptor: c)!, device.makeTexture(descriptor: d)!)
        pickTargets = t
        return t
    }

    /// Renders the ID pass restricted (via scissor) to `region` in drawable pixels and returns
    /// the box index per pixel, row-major, or nil for the background.
    func pickRegion(_ state: MapFrameState, drawableSize: CGSize, viewSize: CGSize,
                    region: MTLRegion) -> [Int?] {
        let w = Int(drawableSize.width), h = Int(drawableSize.height)
        guard w > 0, h > 0, region.origin.x + region.size.width <= w, region.origin.y + region.size.height <= h
        else { return [] }
        let targets = pickTargets(width: w, height: h)
        let count = region.size.width * region.size.height
        let readback = count == 1 ? pickReadback : device.makeBuffer(length: count * 4, options: .storageModeShared)!

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare

        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return [] }
        cb.label = "HeftMap.pick"
        enc.setRenderPipelineState(pickPipeline)
        enc.setScissorRect(MTLScissorRect(x: region.origin.x, y: region.origin.y,
                                          width: region.size.width, height: region.size.height))
        encodeBoxes(enc, uniforms: uniforms(state, viewSize: viewSize), pick: true, theme: state.theme)
        enc.endEncoding()
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: targets.color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin,
                  sourceSize: region.size, to: readback, destinationOffset: 0,
                  destinationBytesPerRow: region.size.width * 4, destinationBytesPerImage: count * 4)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let p = readback.contents().bindMemory(to: UInt32.self, capacity: count)
        return (0..<count).map { p[$0] == 0 ? nil : Int(p[$0] - 1) }
    }

    /// Box index under one drawable pixel.
    func pick(_ state: MapFrameState, drawableSize: CGSize, viewSize: CGSize, pixel: (x: Int, y: Int)) -> Int? {
        guard pixel.x >= 0, pixel.y >= 0, pixel.x < Int(drawableSize.width), pixel.y < Int(drawableSize.height)
        else { return nil }
        let region = MTLRegionMake2D(pixel.x, pixel.y, 1, 1)
        return pickRegion(state, drawableSize: drawableSize, viewSize: viewSize, region: region).first ?? nil
    }

    // MARK: Offscreen

    /// Renders one frame into a new image. Used for screenshot tests and fixtures.
    func renderImage(_ state: MapFrameState, pixelSize: CGSize, viewSize: CGSize) -> CGImage? {
        let w = Int(pixelSize.width), h = Int(pixelSize.height)
        guard w > 0, h > 0 else { return nil }
        let resolve = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorFormat, width: w, height: h, mipmapped: false)
        resolve.usage = [.renderTarget, .shaderRead]
        resolve.storageMode = .shared
        guard let output = device.makeTexture(descriptor: resolve) else { return nil }

        let pass = MTLRenderPassDescriptor()
        if sampleCount > 1 {
            let ms = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorFormat, width: w, height: h, mipmapped: false)
            ms.textureType = .type2DMultisample
            ms.sampleCount = sampleCount
            ms.usage = [.renderTarget]
            ms.storageMode = .private
            pass.colorAttachments[0].texture = device.makeTexture(descriptor: ms)
            pass.colorAttachments[0].resolveTexture = output
            pass.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].storeAction = .store
        }
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthFormat, width: w, height: h, mipmapped: false)
        dd.textureType = sampleCount > 1 ? .type2DMultisample : .type2D
        dd.sampleCount = sampleCount
        dd.usage = [.renderTarget]
        dd.storageMode = .private
        pass.depthAttachment.texture = device.makeTexture(descriptor: dd)

        guard let cb = queue.makeCommandBuffer() else { return nil }
        encodeFrame(state, pass: pass, viewSize: viewSize, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()

        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        output.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: space, bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Times `frames` offscreen colour frames; returns GPU milliseconds per frame.
    func benchmark(_ state: MapFrameState, pixelSize: CGSize, frames: Int) -> [Double] {
        var times: [Double] = []
        for i in 0..<frames {
            var s = state
            s.camera.yaw += Float(i) * 0.01   // keep work realistic: camera moving
            _ = renderImageGPUOnly(s, pixelSize: pixelSize, into: &times)
        }
        return times
    }

    private var benchTargets: MTLRenderPassDescriptor?
    private func renderImageGPUOnly(_ state: MapFrameState, pixelSize: CGSize, into times: inout [Double]) -> Bool {
        let w = Int(pixelSize.width), h = Int(pixelSize.height)
        if benchTargets?.colorAttachments[0].texture?.width != w {
            let pass = MTLRenderPassDescriptor()
            let ms = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorFormat, width: w, height: h, mipmapped: false)
            ms.textureType = sampleCount > 1 ? .type2DMultisample : .type2D
            ms.sampleCount = sampleCount
            ms.usage = [.renderTarget]
            ms.storageMode = .private
            let rs = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorFormat, width: w, height: h, mipmapped: false)
            rs.usage = [.renderTarget]
            rs.storageMode = .private
            pass.colorAttachments[0].texture = device.makeTexture(descriptor: ms)
            if sampleCount > 1 {
                pass.colorAttachments[0].resolveTexture = device.makeTexture(descriptor: rs)
                pass.colorAttachments[0].storeAction = .multisampleResolve
            }
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthFormat, width: w, height: h, mipmapped: false)
            dd.textureType = ms.textureType
            dd.sampleCount = sampleCount
            dd.usage = [.renderTarget]
            dd.storageMode = .private
            pass.depthAttachment.texture = device.makeTexture(descriptor: dd)
            benchTargets = pass
        }
        guard let pass = benchTargets, let cb = queue.makeCommandBuffer() else { return false }
        encodeFrame(state, pass: pass, viewSize: CGSize(width: w / 2, height: h / 2), commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        times.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
        return true
    }
}

/// Written from Metal's completion queue, read on the main actor.
private final class GPUTimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?
    var value: Double? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
