import CoreGraphics
import simd

/// World space: the layout footprint lies on the y = 0 plane, centered on the origin.
/// x spans `aspect` units, z spans 1 unit, and normalized layout `y` grows toward +z
/// (toward the default viewer, i.e. down the screen like a 2D treemap).
struct MapCamera: Equatable {
    var target = SIMD3<Float>(0, 0, 0)
    var yaw: Float = -0.42            // radians around +y; 0 looks from +z
    var pitch: Float = 0.92           // radians above the ground plane
    var distance: Float = 2
    var fovY: Float = 0.62

    static let minPitch: Float = 0.18
    static let maxPitch: Float = 1.45
    static let flatPitch: Float = .pi / 2

    var eye: SIMD3<Float> {
        let p = min(pitch, Self.flatPitch - 0.0001)
        return target + distance * SIMD3(cos(p) * sin(yaw), sin(p), cos(p) * cos(yaw))
    }

    func viewMatrix(flat: Bool) -> simd_float4x4 {
        if flat {
            // Straight down, with -z at the top of the screen.
            let eye = target + SIMD3(0, distance, 0)
            return lookAt(eye: eye, target: target, up: SIMD3(0, 0, -1))
        }
        return lookAt(eye: eye, target: target, up: SIMD3(0, 1, 0))
    }

    func projectionMatrix(viewAspect: Float, flat: Bool) -> simd_float4x4 {
        let near: Float = max(0.002, distance * 0.02)
        let far: Float = distance * 4 + 4
        if flat {
            let halfH = distance * tan(fovY / 2)
            let halfW = halfH * viewAspect
            return orthographic(left: -halfW, right: halfW, bottom: -halfH, top: halfH, near: near, far: far)
        }
        return perspective(fovY: fovY, aspect: viewAspect, near: near, far: far)
    }

    func viewProjection(viewAspect: Float, flat: Bool) -> simd_float4x4 {
        projectionMatrix(viewAspect: viewAspect, flat: flat) * viewMatrix(flat: flat)
    }

    /// Smallest distance at which every given world point lands inside `margin` of NDC,
    /// with the points' projected bounding box centered on screen.
    mutating func fit(points: [SIMD3<Float>], viewAspect: Float, flat: Bool, margin: Float = 0.9) {
        guard !points.isEmpty else { return }
        let center = points.reduce(SIMD3<Float>.zero, +) / Float(points.count)
        target = SIMD3(center.x, 0, center.z)
        for _ in 0..<3 {
            searchDistance(points: points, viewAspect: viewAspect, flat: flat, margin: margin)
            // Perspective shifts the footprint's projection; move the target so it is centered.
            let vp = viewProjection(viewAspect: viewAspect, flat: flat)
            let ndc = points.map { p -> SIMD2<Float> in let c = vp * SIMD4(p, 1); return SIMD2(c.x, c.y) / c.w }
            let mid = (SIMD2(ndc.map(\.x).min()!, ndc.map(\.y).min()!) + SIMD2(ndc.map(\.x).max()!, ndc.map(\.y).max()!)) / 2
            guard let a = Self.ground(ndc: mid, inverse: vp.inverse), let b = Self.ground(ndc: .zero, inverse: vp.inverse)
            else { break }
            target += a - b
            target.y = 0
        }
        searchDistance(points: points, viewAspect: viewAspect, flat: flat, margin: margin)
    }

    private mutating func searchDistance(points: [SIMD3<Float>], viewAspect: Float, flat: Bool, margin: Float) {
        var lo: Float = 0.05, hi: Float = 200
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            var probe = self
            probe.distance = mid
            let vp = probe.viewProjection(viewAspect: viewAspect, flat: flat)
            let fits = points.allSatisfy { p in
                let c = vp * SIMD4(p, 1)
                guard c.w > 0 else { return false }
                let ndc = SIMD2(c.x, c.y) / c.w
                return abs(ndc.x) <= margin && abs(ndc.y) <= margin
            }
            if fits { hi = mid } else { lo = mid }
        }
        distance = hi
    }

    /// Where the view ray through `ndc` meets the ground plane.
    static func ground(ndc: SIMD2<Float>, inverse: simd_float4x4) -> SIMD3<Float>? {
        var a = inverse * SIMD4(ndc.x, ndc.y, 0, 1), b = inverse * SIMD4(ndc.x, ndc.y, 1, 1)
        a /= a.w; b /= b.w
        let dir = SIMD3(b.x - a.x, b.y - a.y, b.z - a.z)
        guard abs(dir.y) > 1e-6 else { return nil }
        let t = -a.y / dir.y
        guard t >= 0 else { return nil }
        return SIMD3(a.x, a.y, a.z) + dir * t
    }

    static func lerp(_ a: MapCamera, _ b: MapCamera, _ t: Float) -> MapCamera {
        var c = a
        c.target = simd_mix(a.target, b.target, SIMD3(repeating: t))
        var dyaw = b.yaw - a.yaw
        dyaw = atan2(sin(dyaw), cos(dyaw))
        c.yaw = a.yaw + dyaw * t
        c.pitch = a.pitch + (b.pitch - a.pitch) * t
        // Interpolate zoom geometrically so dives feel even.
        c.distance = exp(log(a.distance) + (log(b.distance) - log(a.distance)) * t)
        return c
    }
}

func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
    let z = simd_normalize(eye - target)
    let x = simd_normalize(simd_cross(up, z))
    let y = simd_cross(z, x)
    return simd_float4x4(columns: (
        SIMD4(x.x, y.x, z.x, 0),
        SIMD4(x.y, y.y, z.y, 0),
        SIMD4(x.z, y.z, z.z, 0),
        SIMD4(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)))
}

func perspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
    let ys = 1 / tan(fovY / 2)
    let xs = ys / aspect
    let zs = far / (near - far)
    return simd_float4x4(columns: (
        SIMD4(xs, 0, 0, 0),
        SIMD4(0, ys, 0, 0),
        SIMD4(0, 0, zs, -1),
        SIMD4(0, 0, zs * near, 0)))
}

func orthographic(left: Float, right: Float, bottom: Float, top: Float, near: Float, far: Float) -> simd_float4x4 {
    simd_float4x4(columns: (
        SIMD4(2 / (right - left), 0, 0, 0),
        SIMD4(0, 2 / (top - bottom), 0, 0),
        SIMD4(0, 0, 1 / (near - far), 0),
        SIMD4((left + right) / (left - right), (top + bottom) / (bottom - top), near / (near - far), 1)))
}

/// CPU mirror of the vertex shader's box placement. Keep in sync with `map_vertex`.
struct MapSceneGeometry {
    var aspect: Float
    var heightScale: Float
    var minimumHeight: Float
    var inset: Float
    var flat: Bool
    var sceneTransform = SIMD4<Float>(1, 1, 0, 0)
    var heightAnimation: Float = 1

    func bounds(of box: MapBox) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let s = sceneTransform
        let x = box.x * s.x + s.z, y = box.y * s.y + s.w
        let w = box.width * s.x, d = box.depth * s.y
        var origin = SIMD3<Float>((x - 0.5) * aspect, 0, y - 0.5)
        let metric = flat ? 0 : min(max(box.height, 0), 1)
        var size = SIMD3<Float>(w * aspect, (minimumHeight + metric * heightScale) * heightAnimation, d)
        let ins = min(inset, 0.18 * min(size.x, size.z))
        origin.x += ins; origin.z += ins
        size.x = max(size.x - 2 * ins, 0); size.z = max(size.z - 2 * ins, 0)
        return (origin, origin + size)
    }

    /// Corners of the whole layout footprint (including the tallest possible box).
    var footprintCorners: [SIMD3<Float>] {
        let hx = aspect / 2 * 1.04, hz: Float = 0.5 * 1.04
        let top = flat ? 0 : heightScale * 0.6
        return [SIMD3(-hx, 0, -hz), SIMD3(hx, 0, -hz), SIMD3(-hx, 0, hz), SIMD3(hx, 0, hz),
                SIMD3(-hx, top, -hz), SIMD3(hx, top, -hz), SIMD3(-hx, top, hz), SIMD3(hx, top, hz)]
    }

    static func corners(min a: SIMD3<Float>, max b: SIMD3<Float>) -> [SIMD3<Float>] {
        [SIMD3(a.x, a.y, a.z), SIMD3(b.x, a.y, a.z), SIMD3(a.x, a.y, b.z), SIMD3(b.x, a.y, b.z),
         SIMD3(a.x, b.y, a.z), SIMD3(b.x, b.y, a.z), SIMD3(a.x, b.y, b.z), SIMD3(b.x, b.y, b.z)]
    }
}

/// Projects world points into view coordinates (points, origin top-left).
struct MapProjector {
    var viewProjection: simd_float4x4
    var viewSize: CGSize

    func project(_ p: SIMD3<Float>) -> CGPoint? {
        let c = viewProjection * SIMD4(p, 1)
        guard c.w > 1e-6 else { return nil }
        let ndc = SIMD2(c.x, c.y) / c.w
        return CGPoint(x: CGFloat((ndc.x + 1) / 2) * viewSize.width,
                       y: CGFloat((1 - ndc.y) / 2) * viewSize.height)
    }

    func rect(min a: SIMD3<Float>, max b: SIMD3<Float>) -> CGRect? {
        let pts = MapSceneGeometry.corners(min: a, max: b).compactMap(project)
        guard pts.count == 8 else { return nil }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }
}
