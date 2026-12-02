import Foundation
import Testing
@testable import HeftMap
@testable import HeftMapFixtures

@Suite struct MapLayoutTests {
    @Test func roundTripsBoxes() throws {
        let boxes = [
            MapBox(x: 0, y: 0, width: 0.5, depth: 1, height: 0.3, category: .safe, nodeID: 7),
            MapBox(x: 0.5, y: 0, width: 0.5, depth: 0.5, height: 2, category: .cloud, nodeID: MapLayout.otherNodeID),
        ]
        let layout = try MapLayout(boxes: boxes, aspectRatio: 1.6)
        #expect(layout.count == 2)
        #expect(layout.box(at: 0) == boxes[0])
        #expect(layout.box(at: 1).height == 1, "heights clamp to 0…1")
        #expect(layout.box(at: 1).isOther)
        #expect(layout.index(ofNode: 7) == 0)
        #expect(layout.index(ofNode: 99) == nil)
    }

    @Test func acceptsRawCoreBuffers() throws {
        // Exactly what HeftKit's LayoutBuffer carries: little-endian f32×5, u32, u32.
        var g = Data(), c = Data(), n = Data()
        for f: Float in [0.25, 0.25, 0.5, 0.5, 0.1] { withUnsafeBytes(of: f.bitPattern.littleEndian) { g.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt32(9).littleEndian) { c.append(contentsOf: $0) } // unknown category
        withUnsafeBytes(of: UInt32(42).littleEndian) { n.append(contentsOf: $0) }
        let layout = try MapLayout(geometry: g, colors: c, nodeIDs: n, aspectRatio: 2)
        #expect(layout.box(at: 0).category == .personal, "unknown categories read as personal")
        #expect(layout.box(at: 0).nodeID == 42)
    }

    @Test func rejectsMalformedBuffers() {
        #expect(throws: MapLayoutError.geometryNotMultipleOfBox(byteCount: 3)) {
            try MapLayout(geometry: Data(count: 3), colors: Data(), nodeIDs: Data(), aspectRatio: 1)
        }
        #expect(throws: MapLayoutError.mismatchedCounts(boxes: 1, colors: 0, nodeIDs: 1)) {
            try MapLayout(geometry: Data(count: 20), colors: Data(), nodeIDs: Data(count: 4), aspectRatio: 1)
        }
        #expect(throws: MapLayoutError.nonFiniteValue(box: 0)) {
            try MapLayout(boxes: [MapBox(x: .nan, y: 0, width: 0.1, depth: 0.1, height: 0, category: .safe, nodeID: 1)], aspectRatio: 1)
        }
        #expect(throws: MapLayoutError.footprintOutOfBounds(box: 0)) {
            try MapLayout(boxes: [MapBox(x: 0.8, y: 0, width: 0.5, depth: 0.1, height: 0, category: .safe, nodeID: 1)], aspectRatio: 1)
        }
        #expect(throws: MapLayoutError.invalidAspectRatio(0)) {
            try MapLayout(boxes: [], aspectRatio: 0)
        }
    }

    @Test func fixtureIsDeterministicAndNonOverlapping() {
        let a = MapFixture.developerWorkspace(), b = MapFixture.developerWorkspace()
        #expect(a.layout == b.layout)
        #expect(a.layout.count > 800)
        let boxes = a.layout.boxes
        // Sweep for footprint overlaps (allowing float slop).
        let eps: Float = 1e-5
        let sorted = boxes.indices.sorted { boxes[$0].x < boxes[$1].x }
        for (k, i) in sorted.enumerated() {
            let p = boxes[i]
            for j in sorted[(k + 1)...] {
                let q = boxes[j]
                if q.x >= p.x + p.width - eps { break }
                let overlapY = min(p.y + p.depth, q.y + q.depth) - max(p.y, q.y)
                #expect(overlapY <= eps, "boxes \(i) and \(j) overlap")
            }
        }
        // The two Chromium-scale build dirs dominate, as on the reference machine.
        let careful = boxes.filter { $0.category == .careful }.reduce(Float(0)) { $0 + $1.width * $1.depth }
        #expect(careful > 0.3)
    }

    @Test func navigatorFollowsArrowDirection() {
        // 3×3 grid of centers, index = row * 3 + col.
        let centers: [CGPoint?] = (0..<9).map { CGPoint(x: CGFloat($0 % 3) * 100, y: CGFloat($0 / 3) * 100) }
        #expect(MapNavigator.neighbor(from: 4, direction: .right, centers: centers) == 5)
        #expect(MapNavigator.neighbor(from: 4, direction: .left, centers: centers) == 3)
        #expect(MapNavigator.neighbor(from: 4, direction: .up, centers: centers) == 1)
        #expect(MapNavigator.neighbor(from: 4, direction: .down, centers: centers) == 7)
        #expect(MapNavigator.neighbor(from: 2, direction: .right, centers: centers) == nil)
        var offscreen = centers
        offscreen[5] = nil
        #expect(MapNavigator.neighbor(from: 4, direction: .right, centers: offscreen) == 2)
    }
}
