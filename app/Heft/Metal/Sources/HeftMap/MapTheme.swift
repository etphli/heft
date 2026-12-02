import Foundation
import simd

public enum MapAppearance: Sendable { case dark, light, system }
public enum MapDisplayMode: Sendable { case perspective, flat }

/// Top-face pattern ids understood by the shader.
enum MapPattern: UInt32 {
    case none = 0, stripes = 1, dots = 2, crosshatch = 3, lines = 4
}

/// The map palette. Like an architectural massing model: matte blocks on a plinth, lit
/// from the upper left, with category carried by hue, lightness step, and pattern.
struct MapTheme {
    var background: SIMD4<Float>
    var plinth: SIMD4<Float>
    var edge: SIMD4<Float>          // seam colour on side faces (alpha = strength)
    var rim: SIMD4<Float>           // highlight on top-face edges (alpha = strength)
    var selection: SIMD4<Float>
    var categories: [(color: SIMD4<Float>, pattern: MapPattern, strength: Float)]
    var edgeWidth: Float
    var patternBoost: Float

    static func hex(_ v: UInt32, _ a: Float = 1) -> SIMD4<Float> {
        SIMD4(Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255, a)
    }

    static let dark = MapTheme(
        background: hex(0x18202B),
        plinth: hex(0x232D3A),
        edge: hex(0x070B10, 0.55),
        rim: hex(0xFFFFFF, 0.16),
        selection: hex(0xFFF3D6),
        categories: [
            (hex(0x4FD1B5), .none, 0),          // safe — mint
            (hex(0xF2A23A), .stripes, 0.26),    // careful — amber
            (hex(0x8C95A6), .none, 0),          // personal — fog
            (hex(0x56637A), .none, 0),          // system — slate
            (hex(0xA9B8F0), .dots, 0.30),       // cloud — periwinkle
            (hex(0x3A404C), .crosshatch, 0.30), // unreadable — graphite
            (hex(0x6E7584), .lines, 0.18),      // other — grey
        ],
        edgeWidth: 1.0,
        patternBoost: 1)

    static let light = MapTheme(
        background: hex(0xE7EAEF),
        plinth: hex(0xD3D8E0),
        edge: hex(0x1A2230, 0.30),
        rim: hex(0xFFFFFF, 0.35),
        selection: hex(0x141B26),
        categories: [
            (hex(0x1E9E85), .none, 0),
            (hex(0xD9861A), .stripes, 0.26),
            (hex(0xA7AFBC), .none, 0),
            (hex(0x76839A), .none, 0),
            (hex(0x8095E0), .dots, 0.30),
            (hex(0x575D69), .crosshatch, 0.32),
            (hex(0x9197A3), .lines, 0.18),
        ],
        edgeWidth: 1.0,
        patternBoost: 1)

    /// The drawable is `bgra8Unorm_srgb`, so the shader works in linear light. Palette
    /// values are authored in sRGB; this converts them (alpha unchanged).
    var linear: MapTheme {
        func lin(_ c: SIMD4<Float>) -> SIMD4<Float> {
            func f(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return SIMD4(f(c.x), f(c.y), f(c.z), c.w)
        }
        var t = self
        t.background = lin(background); t.plinth = lin(plinth); t.edge = lin(edge)
        t.rim = lin(rim); t.selection = lin(selection)
        t.categories = categories.map { (lin($0.color), $0.pattern, $0.strength) }
        return t
    }

    func withIncreasedContrast() -> MapTheme {
        var t = self
        t.edge.w = min(1, edge.w * 1.6)
        t.edgeWidth = 1.6
        t.patternBoost = 1.6
        return t
    }
}
