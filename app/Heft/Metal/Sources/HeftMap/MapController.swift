import AppKit
import Combine
import Metal
import MetalKit
import QuartzCore
import simd

public enum MapTransition: Sendable, Equatable {
    case none
    /// The new layout grows out of this normalized rect of the previous layout.
    case diveIn(from: CGRect)
    /// The new (parent) layout shrinks so the previous view lands in this normalized rect.
    case riseOut(to: CGRect)
}

public struct MapHit: Sendable, Equatable {
    public let index: Int
    public let nodeID: UInt32
    public let box: MapBox
    /// Nil when the hit came from the keyboard.
    public let pointInView: CGPoint?
}

public struct MapNodeLabel: Sendable, Equatable {
    public var title: String
    public var allocatedSize: String?
    public var detail: String?
    public var accessibilityDescription: String?

    public init(title: String, detail: String? = nil, allocatedSize: String? = nil, accessibilityDescription: String? = nil) {
        self.title = title
        self.allocatedSize = allocatedSize
        self.detail = detail
        self.accessibilityDescription = accessibilityDescription
    }
}

public enum MapContextAction: String, CaseIterable, Sendable {
    case revealInFinder, copyPath, explain, addToIgnoreList, showInCleanup

    public var title: String {
        switch self {
        case .revealInFinder: "Reveal in Finder"
        case .copyPath: "Copy Path"
        case .explain: "Explain"
        case .addToIgnoreList: "Add to Ignore List"
        case .showInCleanup: "Show in Cleanup"
        }
    }
}

/// Owns one interactive map: the Metal view, renderer, camera, selection, and input.
@MainActor
public final class MapController: NSObject, ObservableObject {
    // MARK: Public state

    public private(set) var layout = MapLayout.empty
    @Published public var selectedNodeID: UInt32? { didSet { selectionDidChange(oldValue) } }
    /// Current hover, for overlays. Updated on mouse movement.
    @Published public private(set) var hovered: MapHit?

    public var emphasizedNodeIDs: Set<UInt32> = [] { didSet { applyEmphasis() } }
    public var displayMode: MapDisplayMode = .perspective { didSet { if displayMode != oldValue { modeDidChange() } } }
    public var appearance: MapAppearance = .dark { didSet { refreshTheme() } }
    public var heightScale: Float {
        get { state.heightScale }
        set { state.heightScale = min(max(newValue, 0), 1); requestDraw() }
    }

    public var labelProvider: ((UInt32) -> MapNodeLabel?)?
    public var onActivate: ((MapHit) -> Void)?
    public var onNavigateUp: (() -> Void)?
    public var onHover: ((MapHit?) -> Void)?
    public var onSelectionChange: ((MapHit?) -> Void)?
    public var onContextAction: ((MapContextAction, MapHit) -> Void)?
    public var contextActions: [MapContextAction] = MapContextAction.allCases

    public var isMetalAvailable: Bool { renderer != nil }
    public var view: NSView { mapView ?? fallbackView }

    /// GPU time of the most recent frame, in milliseconds (nil until measured).
    public var lastFrameGPUTimeMilliseconds: Double? { renderer?.lastGPUTimeMilliseconds }

    // MARK: Internals

    let renderer: MapRenderer?
    private(set) var mapView: HeftMapView?
    private lazy var fallbackView: NSView = {
        let label = NSTextField(wrappingLabelWithString: "The 3D map needs Metal, which isn't available on this Mac. Use the list view instead.")
        label.alignment = .center
        return label
    }()

    var state = MapFrameState()
    private var sizeOrder: [Int] = []
    private var cameraIsHome = true
    private var animation: MapAnimation?
    private var accessibilityCache: [MapAccessibilityElement]?
    private var observers: [NSObjectProtocol] = []

    public override init() {
        if let device = MTLCreateSystemDefaultDevice() {
            renderer = try? MapRenderer(device: device)
        } else {
            renderer = nil
        }
        super.init()
        if let renderer {
            let v = HeftMapView(frame: CGRect(x: 0, y: 0, width: 800, height: 500), device: renderer.device)
            v.colorPixelFormat = renderer.colorFormat
            v.isPaused = true
            v.enableSetNeedsDisplay = true
            v.preferredFramesPerSecond = 120
            v.controller = self
            v.delegate = self
            mapView = v
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTheme() }
        })
        refreshTheme()
        renderer?.setLayout(layout)
    }

    // MARK: Content

    public func setLayout(_ newLayout: MapLayout, transition: MapTransition = .none) {
        let keepSelection = selectedNodeID
        layout = newLayout
        renderer?.setLayout(newLayout)
        sizeOrder = MapNavigator.sizeOrder(newLayout)
        state.hoveredIndex = nil
        hovered = nil
        accessibilityCache = nil
        applyEmphasis()
        if let id = keepSelection, newLayout.index(ofNode: id) == nil { selectedNodeID = nil } else { syncSelectedIndex() }

        let home = homeCamera(viewSize: viewSize)
        let from: (scene: SIMD4<Float>, height: Float)
        switch transition {
        case .none: from = (SIMD4(1, 1, 0, 0), 1)
        case .diveIn(let r):
            from = (SIMD4(Float(r.width), Float(r.height), Float(r.minX), Float(r.minY)), 0.25)
        case .riseOut(let r):
            let w = Float(max(r.width, 1e-3)), h = Float(max(r.height, 1e-3))
            from = (SIMD4(1 / w, 1 / h, -Float(r.minX) / w, -Float(r.minY) / h), 1)
        }
        cameraIsHome = true
        if transition == .none || reduceMotion {
            animation = nil
            state.camera = home
            state.sceneTransform = SIMD4(1, 1, 0, 0)
            state.heightAnimation = 1
            requestDraw()
        } else {
            state.sceneTransform = from.scene
            state.heightAnimation = from.height
            animate(to: home, scene: SIMD4(1, 1, 0, 0), height: 1, duration: 0.48)
        }
    }

    // MARK: Camera

    public func resetCamera(animated: Bool = true) {
        cameraIsHome = true
        let home = homeCamera(viewSize: viewSize)
        if animated && !reduceMotion { animate(to: home, duration: 0.35) } else { state.camera = home; requestDraw() }
    }

    public func frame(nodeID: UInt32, animated: Bool = true) {
        guard let i = layout.index(ofNode: nodeID) else { return }
        let g = state.geometry(aspect: layout.aspectRatio)
        let b = g.bounds(of: layout.box(at: i))
        var cam = state.camera
        cam.fit(points: MapSceneGeometry.corners(min: b.min, max: b.max), viewAspect: viewAspect,
                flat: state.flat, margin: 0.5)
        cam.distance = max(cam.distance, 0.08)
        cameraIsHome = false
        if animated && !reduceMotion { animate(to: cam, duration: 0.4) } else { state.camera = cam; requestDraw() }
    }

    func homeCamera(viewSize: CGSize) -> MapCamera {
        var cam = MapCamera()
        cam.yaw = state.camera.yaw
        cam.pitch = state.flat ? MapCamera.flatPitch : (cameraIsHome ? MapCamera().pitch : state.camera.pitch)
        if state.flat { cam.yaw = 0 }
        let aspect = Float(max(viewSize.width, 1) / max(viewSize.height, 1))
        let g = state.geometry(aspect: layout.aspectRatio)
        cam.fit(points: g.footprintCorners, viewAspect: aspect, flat: state.flat, margin: state.flat ? 0.96 : 0.9)
        return cam
    }

    func orbit(dx: CGFloat, dy: CGFloat) {
        guard !state.flat else { return pan(dx: dx, dy: dy) }
        animation = nil
        cameraIsHome = false
        state.camera.yaw -= Float(dx) * 0.008
        state.camera.pitch = min(max(state.camera.pitch + Float(dy) * 0.006, MapCamera.minPitch), MapCamera.maxPitch)
        requestDraw()
    }

    /// Pans by a screen-space delta in points (y up, matching AppKit).
    func pan(dx: CGFloat, dy: CGFloat) {
        animation = nil
        cameraIsHome = false
        let worldPerPoint = 2 * state.camera.distance * tan(state.camera.fovY / 2) / Float(max(viewSize.height, 1))
        let yaw = state.flat ? 0 : state.camera.yaw
        let right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        let forward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw)) // away from the viewer, on the ground
        let pitchStretch: Float = state.flat ? 1 : 1 / max(sin(state.camera.pitch), 0.35)
        state.camera.target -= right * Float(dx) * worldPerPoint
        state.camera.target -= forward * Float(dy) * worldPerPoint * pitchStretch
        clampTarget()
        requestDraw()
    }

    /// Zooms by `factor` (>1 zooms in), toward `point` in view coordinates (top-left origin) when given.
    func zoom(by factor: CGFloat, toward point: CGPoint? = nil) {
        animation = nil
        cameraIsHome = false
        let f = Float(max(min(factor, 4), 0.25))
        let before = state.camera.distance
        let home = homeCamera(viewSize: viewSize).distance
        state.camera.distance = min(max(before / f, 0.04), home * 3)
        if let point, let ground = groundPoint(under: point) {
            let t = 1 - state.camera.distance / before
            state.camera.target += (ground - state.camera.target) * t
            clampTarget()
        }
        requestDraw()
    }

    private func clampTarget() {
        let hx = layout.aspectRatio / 2, hz: Float = 0.5
        state.camera.target.x = min(max(state.camera.target.x, -hx), hx)
        state.camera.target.z = min(max(state.camera.target.z, -hz), hz)
        state.camera.target.y = 0
    }

    private func groundPoint(under point: CGPoint) -> SIMD3<Float>? {
        let vp = state.camera.viewProjection(viewAspect: viewAspect, flat: state.flat)
        let nx = Float(point.x / max(viewSize.width, 1)) * 2 - 1
        let ny = 1 - Float(point.y / max(viewSize.height, 1)) * 2
        return MapCamera.ground(ndc: SIMD2(nx, ny), inverse: vp.inverse)
    }

    // MARK: Animation

    private func animate(to camera: MapCamera, scene: SIMD4<Float>? = nil, height: Float? = nil, duration: CFTimeInterval) {
        animation = MapAnimation(start: CACurrentMediaTime(), duration: duration,
                                 fromCamera: state.camera, toCamera: camera,
                                 fromScene: state.sceneTransform, toScene: scene ?? state.sceneTransform,
                                 fromHeight: state.heightAnimation, toHeight: height ?? state.heightAnimation)
        mapView?.isPaused = false
        requestDraw()
    }

    /// Advances the running animation; returns true while it continues.
    @discardableResult
    func stepAnimation(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard let a = animation else { return false }
        let raw = Float(min(max((now - a.start) / a.duration, 0), 1))
        let t = 1 - pow(1 - raw, 3) // ease-out cubic
        state.camera = MapCamera.lerp(a.fromCamera, a.toCamera, t)
        state.sceneTransform = simd_mix(a.fromScene, a.toScene, SIMD4(repeating: t))
        state.heightAnimation = a.fromHeight + (a.toHeight - a.fromHeight) * t
        if raw >= 1 {
            animation = nil
            mapView?.isPaused = true
            accessibilityCache = nil
            return false
        }
        return true
    }

    /// Finishes any running animation immediately (tests, screenshots).
    func finishAnimations() { stepAnimation(now: .infinity) }

    // MARK: Selection & hover

    private func syncSelectedIndex() {
        state.selectedIndex = selectedNodeID.flatMap { layout.index(ofNode: $0) }
        requestDraw()
    }

    private func selectionDidChange(_ old: UInt32?) {
        guard old != selectedNodeID else { return }
        syncSelectedIndex()
        accessibilityCache = nil
        let selectedHit = state.selectedIndex.map { self.hit(index: $0, point: nil) }
        onSelectionChange?(selectedHit)
        if let i = state.selectedIndex, let v = mapView {
            let el = accessibilityElement(for: i)
            NSAccessibility.post(element: el, notification: .focusedUIElementChanged)
            NSAccessibility.post(element: v, notification: .selectedChildrenChanged)
        }
    }

    func select(index: Int?) {
        selectedNodeID = index.map { layout.box(at: $0).nodeID }
        // "Other" boxes share one id; keep the exact index chosen.
        if let index { state.selectedIndex = index }
        requestDraw()
    }

    func hit(index: Int, point: CGPoint?) -> MapHit {
        let box = layout.box(at: index)
        return MapHit(index: index, nodeID: box.nodeID, box: box, pointInView: point)
    }

    func updateHover(at point: CGPoint?) {
        let index = point.flatMap { hitIndex(at: $0, viewSize: viewSize, scale: backingScale) }
        guard index != state.hoveredIndex else { return }
        state.hoveredIndex = index
        hovered = index.map { hit(index: $0, point: point) }
        onHover?(hovered)
        requestDraw()
    }

    func moveSelection(_ direction: MapDirection) {
        guard layout.count > 0 else { return }
        guard let current = state.selectedIndex else { return select(index: sizeOrder.first) }
        let proj = projector(viewSize: viewSize)
        let g = state.geometry(aspect: layout.aspectRatio)
        let centers = (0..<layout.count).map { i -> CGPoint? in
            let b = g.bounds(of: layout.box(at: i))
            return proj.project(SIMD3((b.min.x + b.max.x) / 2, b.max.y, (b.min.z + b.max.z) / 2))
        }
        if let next = MapNavigator.neighbor(from: current, direction: direction, centers: centers) {
            select(index: next)
        }
    }

    func selectLargest() { select(index: sizeOrder.first) }

    func activateSelection() {
        guard let i = state.selectedIndex else { return }
        onActivate?(hit(index: i, point: nil))
    }

    func activate(at point: CGPoint) {
        guard let i = hitIndex(at: point, viewSize: viewSize, scale: backingScale) else { return }
        select(index: i)
        onActivate?(hit(index: i, point: point))
    }

    func navigateUp() { onNavigateUp?() }

    private func applyEmphasis() {
        let indices = Set((0..<layout.count).filter { emphasizedNodeIDs.contains(layout.box(at: $0).nodeID) })
        renderer?.setEmphasis(indices)
        state.emphasisActive = !emphasizedNodeIDs.isEmpty
        requestDraw()
    }

    // MARK: Context menu

    func contextMenu(at point: CGPoint?) -> NSMenu? {
        let index = point.flatMap { hitIndex(at: $0, viewSize: viewSize, scale: backingScale) } ?? state.selectedIndex
        guard let index, onContextAction != nil else { return nil }
        let h = hit(index: index, point: point)
        let menu = NSMenu(title: "Map item")
        for action in contextActions {
            let item = NSMenuItem(title: action.title, action: #selector(performContextAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MapMenuPayload(action: action, hit: h)
            // "Other" is a merged box; only actions that make sense for a real node apply.
            item.isEnabled = !h.box.isOther
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        return menu
    }

    @objc private func performContextAction(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? MapMenuPayload else { return }
        onContextAction?(p.action, p.hit)
    }

    // MARK: Picking

    public func hitTest(_ pointInView: CGPoint) -> MapHit? {
        hitIndex(at: pointInView, viewSize: viewSize, scale: backingScale).map { hit(index: $0, point: pointInView) }
    }

    /// Exact GPU pick. `point` is in view points with a top-left origin.
    func hitIndex(at point: CGPoint, viewSize: CGSize, scale: CGFloat) -> Int? {
        guard let renderer, layout.count > 0 else { return nil }
        let drawable = CGSize(width: (viewSize.width * scale).rounded(), height: (viewSize.height * scale).rounded())
        let px = (Int(floor(point.x * scale)), Int(floor(point.y * scale)))
        return renderer.pick(frameState(for: viewSize), drawableSize: drawable, viewSize: viewSize, pixel: px)
    }

    func frameState(for size: CGSize) -> MapFrameState {
        var s = state
        if cameraIsHome && animation == nil && size != viewSize { s.camera = homeCamera(viewSize: size) }
        return s
    }

    // MARK: Offscreen

    public func renderImage(size: CGSize, scale: CGFloat = 2) -> CGImage? {
        guard let renderer else { return nil }
        let px = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        return renderer.renderImage(frameState(for: size), pixelSize: px, viewSize: size)
    }

    // MARK: View plumbing

    var viewSize: CGSize { mapView?.bounds.size ?? CGSize(width: 800, height: 500) }
    var viewAspect: Float { Float(max(viewSize.width, 1) / max(viewSize.height, 1)) }
    var backingScale: CGFloat { mapView?.window?.backingScaleFactor ?? 2 }
    var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func projector(viewSize: CGSize) -> MapProjector {
        MapProjector(viewProjection: state.camera.viewProjection(
            viewAspect: Float(max(viewSize.width, 1) / max(viewSize.height, 1)), flat: state.flat), viewSize: viewSize)
    }

    func requestDraw() {
        accessibilityCache = animation == nil ? nil : accessibilityCache
        mapView?.needsDisplay = true
    }

    func viewDidResize() {
        if cameraIsHome { state.camera = homeCamera(viewSize: viewSize) }
        accessibilityCache = nil
        requestDraw()
    }

    func refreshTheme() {
        let dark: Bool = switch appearance {
        case .dark: true
        case .light: false
        case .system: (mapView?.effectiveAppearance ?? NSApp?.effectiveAppearance)?
                .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        var theme = dark ? MapTheme.dark : MapTheme.light
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { theme = theme.withIncreasedContrast() }
        state.theme = theme
        requestDraw()
    }

    private func modeDidChange() {
        state.flat = displayMode == .flat
        cameraIsHome = true
        let home = homeCamera(viewSize: viewSize)
        if reduceMotion { state.camera = home; requestDraw() } else { animate(to: home, duration: 0.4) }
    }

    func drawCaptions(in bounds: CGRect) {
        guard cameraIsHome, animation == nil, let labelProvider else { return }
        let projection = projector(viewSize: bounds.size)
        let geometry = state.geometry(aspect: layout.aspectRatio)
        let palette = state.theme.linear.categories
        var occupied: [CGRect] = []
        for index in sizeOrder.prefix(8) {
            let box = layout.box(at: index)
            let face = geometry.bounds(of: box)
            let lo = face.min, hi = face.max
            let corners = [SIMD3(lo.x, hi.y, lo.z), SIMD3(hi.x, hi.y, lo.z),
                           SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z)].compactMap(projection.project)
            guard corners.count == 4, let label = labelProvider(box.nodeID) else { continue }
            if state.emphasisActive && !emphasizedNodeIDs.contains(box.nodeID) { continue }
            let color = palette[Int(box.category.rawValue)].color
            let luminance = color.x * 0.2126 + color.y * 0.7152 + color.z * 0.0722
            let ink = luminance > 0.20 ? NSColor(white: 0.07, alpha: 1) : NSColor.white
            let title = NSAttributedString(string: (label.title as NSString).lastPathComponent,
                                           attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                        .foregroundColor: ink])
            let amount = label.allocatedSize.map {
                NSAttributedString(string: $0, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                                            .foregroundColor: ink])
            }
            let center = CGPoint(x: corners.map(\.x).reduce(0, +) / 4, y: corners.map(\.y).reduce(0, +) / 4)
            let facePath = NSBezierPath()
            facePath.move(to: corners[0])
            corners.dropFirst().forEach { facePath.line(to: $0) }
            facePath.close()
            let candidates = amount.map { [[title, $0], [title]] } ?? [[title]]
            for lines in candidates {
                let sizes = lines.map { $0.size() }
                let width = sizes.map(\.width).max() ?? 0
                let height = sizes.map(\.height).reduce(0, +)
                let rect = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
                    .insetBy(dx: -5, dy: -3)
                let fits = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
                    .allSatisfy { facePath.contains($0) }
                guard fits, bounds.contains(rect), !occupied.contains(where: { $0.intersects(rect) }) else { continue }
                var y = center.y - height / 2
                for (line, size) in zip(lines, sizes) {
                    line.draw(at: CGPoint(x: center.x - size.width / 2, y: y))
                    y += size.height
                }
                occupied.append(rect)
                break
            }
        }
    }

    // MARK: Accessibility

    func accessibilityElements() -> [MapAccessibilityElement] {
        if let accessibilityCache { return accessibilityCache }
        var indices = Array(sizeOrder.prefix(64))
        if let s = state.selectedIndex, !indices.contains(s) { indices.append(s) }
        let els = indices.map { accessibilityElement(for: $0) }
        accessibilityCache = els
        return els
    }

    func accessibilityElement(for index: Int) -> MapAccessibilityElement {
        if let cached = accessibilityCache?.first(where: { $0.index == index }) { return cached }
        let box = layout.box(at: index)
        let label = labelProvider?(box.nodeID)
        let el = MapAccessibilityElement(index: index, controller: self)
        let title = label?.title ?? (box.isOther ? "Smaller items" : "Item")
        el.setAccessibilityLabel(label?.accessibilityDescription ?? [title, label?.detail, box.category.displayName]
            .compactMap { $0 }.joined(separator: ", "))
        el.setAccessibilityParent(mapView)
        return el
    }

    func screenFrame(of index: Int) -> CGRect {
        guard let v = mapView, let window = v.window else { return .zero }
        let g = state.geometry(aspect: layout.aspectRatio)
        let b = g.bounds(of: layout.box(at: index))
        guard let r = projector(viewSize: viewSize).rect(min: b.min, max: b.max) else { return .zero }
        // Projector uses a top-left origin; AppKit views use bottom-left.
        let flipped = CGRect(x: r.minX, y: v.bounds.height - r.maxY, width: r.width, height: r.height)
        return window.convertToScreen(v.convert(flipped, to: nil))
    }
}

private struct MapAnimation {
    var start: CFTimeInterval
    var duration: CFTimeInterval
    var fromCamera: MapCamera
    var toCamera: MapCamera
    var fromScene: SIMD4<Float>
    var toScene: SIMD4<Float>
    var fromHeight: Float
    var toHeight: Float
}

private final class MapMenuPayload: NSObject {
    let action: MapContextAction
    let hit: MapHit
    init(action: MapContextAction, hit: MapHit) {
        self.action = action
        self.hit = hit
    }
}

extension MapController: MTKViewDelegate {
    public nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated { viewDidResize() }
    }

    public nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawFrame(in: view) }
    }

    private func drawFrame(in view: MTKView) {
        guard let renderer, let drawable = view.currentDrawable, let pass = renderer.framePass(output: drawable.texture),
              let cb = renderer.queue.makeCommandBuffer() else { return }
        stepAnimation()
        mapView?.captions.needsDisplay = true
        cb.label = "HeftMap.frame"
        renderer.encodeFrame(state, pass: pass, viewSize: view.bounds.size, commandBuffer: cb)
        cb.present(drawable)
        cb.commit()
    }
}

/// One box exposed to VoiceOver. Only touched on the main thread (AppKit accessibility).
final class MapAccessibilityElement: NSAccessibilityElement {
    let index: Int
    weak var controller: MapController?

    init(index: Int, controller: MapController) {
        self.index = index
        self.controller = controller
        super.init()
        setAccessibilityRole(.layoutItem)
    }

    override func accessibilityFrame() -> NSRect {
        let c = controller, i = index
        return MainActor.assumeIsolated { c?.screenFrame(of: i) ?? .zero }
    }

    override func isAccessibilityFocused() -> Bool {
        let c = controller, i = index
        return MainActor.assumeIsolated { c?.state.selectedIndex == i }
    }

    override func isAccessibilitySelected() -> Bool { isAccessibilityFocused() }

    override func accessibilityPerformPress() -> Bool {
        let c = controller, i = index
        return MainActor.assumeIsolated {
            guard let c else { return false }
            c.select(index: i)
            c.activateSelection()
            return true
        }
    }
}
