import CoreGraphics
import Foundation

/// What a box represents. Raw values are the `colors` indices emitted by the core layout.
public enum MapCategory: UInt32, CaseIterable, Sendable {
    /// Rule match in the Ready state.
    case safe = 0
    /// NeedsExtraConfirm or Locked.
    case careful = 1
    /// The user's own or unknown files. View-only.
    case personal = 2
    /// System paths. View-only.
    case system = 3
    /// Dataless iCloud / File Provider placeholders.
    case cloud = 4
    /// Privacy-blocked directories.
    case unreadable = 5
    /// Merged sub-pixel items.
    case other = 6

    /// Category for an arbitrary raw value; unknown values read as `.personal`.
    public init(lenient rawValue: UInt32) {
        self = MapCategory(rawValue: rawValue) ?? .personal
    }

    /// Short description for tooltips and VoiceOver.
    public var displayName: String {
        switch self {
        case .safe: "Safe to clean"
        case .careful: "Needs care"
        case .personal: "Your files"
        case .system: "System"
        case .cloud: "In iCloud"
        case .unreadable: "Unreadable without Full Disk Access"
        case .other: "Smaller items"
        }
    }
}

/// One box of a layout. Footprint coordinates are normalized to the layout rectangle.
public struct MapBox: Sendable, Equatable {
    public var x: Float
    public var y: Float
    public var width: Float
    public var depth: Float
    /// Height metric normalized to 0…1.
    public var height: Float
    public var category: MapCategory
    public var nodeID: UInt32

    public init(x: Float, y: Float, width: Float, depth: Float, height: Float,
                category: MapCategory, nodeID: UInt32) {
        self.x = x
        self.y = y
        self.width = width
        self.depth = depth
        self.height = height
        self.category = category
        self.nodeID = nodeID
    }

    /// Normalized footprint, for `MapTransition.diveIn(from:)`.
    public var rect: CGRect {
        CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(depth))
    }

    public var isOther: Bool { nodeID == MapLayout.otherNodeID }
}

public enum MapLayoutError: Error, Equatable, CustomStringConvertible {
    case geometryNotMultipleOfBox(byteCount: Int)
    case mismatchedCounts(boxes: Int, colors: Int, nodeIDs: Int)
    case nonFiniteValue(box: Int)
    case footprintOutOfBounds(box: Int)
    case invalidAspectRatio(Float)

    public var description: String {
        switch self {
        case .geometryNotMultipleOfBox(let n): "Layout geometry has \(n) bytes, not a multiple of 20."
        case .mismatchedCounts(let b, let c, let i): "Layout has \(b) boxes, \(c) colors, \(i) node IDs."
        case .nonFiniteValue(let i): "Layout box \(i) has a non-finite value."
        case .footprintOutOfBounds(let i): "Layout box \(i) lies outside the layout rectangle."
        case .invalidAspectRatio(let a): "Layout aspect ratio \(a) is not positive."
        }
    }
}

/// A validated treemap layout ready for the GPU.
///
/// Holds the three flat little-endian buffers from `HeftSnapshot.layout` unchanged, so they
/// upload to Metal with a single copy each.
public struct MapLayout: Sendable, Equatable {
    public static let otherNodeID: UInt32 = .max
    static let floatsPerBox = 5
    static let bytesPerBox = floatsPerBox * MemoryLayout<Float32>.size

    public let geometry: Data
    public let colors: Data
    public let nodeIDs: Data
    public let aspectRatio: Float
    public let count: Int

    public static let empty = try! MapLayout(geometry: Data(), colors: Data(), nodeIDs: Data(), aspectRatio: 1.6)

    public init(geometry: Data, colors: Data, nodeIDs: Data, aspectRatio: Float) throws {
        guard aspectRatio.isFinite, aspectRatio > 0 else { throw MapLayoutError.invalidAspectRatio(aspectRatio) }
        guard geometry.count % Self.bytesPerBox == 0 else {
            throw MapLayoutError.geometryNotMultipleOfBox(byteCount: geometry.count)
        }
        let n = geometry.count / Self.bytesPerBox
        guard colors.count == n * 4, nodeIDs.count == n * 4 else {
            throw MapLayoutError.mismatchedCounts(boxes: n, colors: colors.count / 4, nodeIDs: nodeIDs.count / 4)
        }
        // Validate in place; tolerate tiny float error at the rectangle's edge.
        let epsilon: Float = 1e-4
        try geometry.withUnsafeBytes { raw in
            for i in 0..<n {
                var v = [Float](repeating: 0, count: Self.floatsPerBox)
                for k in 0..<Self.floatsPerBox {
                    v[k] = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(
                        fromByteOffset: (i * Self.floatsPerBox + k) * 4, as: UInt32.self)))
                }
                guard v.allSatisfy(\.isFinite) else { throw MapLayoutError.nonFiniteValue(box: i) }
                guard v[0] >= -epsilon, v[1] >= -epsilon, v[2] >= 0, v[3] >= 0,
                      v[0] + v[2] <= 1 + epsilon, v[1] + v[3] <= 1 + epsilon
                else { throw MapLayoutError.footprintOutOfBounds(box: i) }
            }
        }
        self.geometry = geometry
        self.colors = colors
        self.nodeIDs = nodeIDs
        self.aspectRatio = aspectRatio
        self.count = n
    }

    public init(boxes: [MapBox], aspectRatio: Float) throws {
        var geometry = Data(capacity: boxes.count * Self.bytesPerBox)
        var colors = Data(capacity: boxes.count * 4)
        var ids = Data(capacity: boxes.count * 4)
        func append(_ value: UInt32, to data: inout Data) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        for b in boxes {
            for f in [b.x, b.y, b.width, b.depth, b.height] { append(f.bitPattern, to: &geometry) }
            append(b.category.rawValue, to: &colors)
            append(b.nodeID, to: &ids)
        }
        try self.init(geometry: geometry, colors: colors, nodeIDs: ids, aspectRatio: aspectRatio)
    }

    public func box(at index: Int) -> MapBox {
        precondition(index >= 0 && index < count, "box index out of range")
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        let base = index * Self.bytesPerBox
        let f = (0..<Self.floatsPerBox).map { Float(bitPattern: u32(geometry, base + $0 * 4)) }
        return MapBox(x: f[0], y: f[1], width: f[2], depth: f[3], height: min(max(f[4], 0), 1),
                      category: MapCategory(lenient: u32(colors, index * 4)),
                      nodeID: u32(nodeIDs, index * 4))
    }

    public var boxes: [MapBox] { (0..<count).map(box(at:)) }

    public func index(ofNode nodeID: UInt32) -> Int? {
        nodeIDs.withUnsafeBytes { raw in
            (0..<count).first { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) == nodeID }
        }
    }
}
