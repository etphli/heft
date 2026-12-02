import Foundation
import HeftMap

/// Deterministic synthetic map content for previews, screenshot tests, and the demo.
///
/// The layout here is a test stand-in: the product computes layouts in Rust
/// (`HeftSnapshot.layout`). This one only needs to look and behave like real input:
/// non-overlapping leaf boxes with baked group padding, normalized to 0…1.
public struct MapFixture: Sendable {
    public struct Node: Sendable {
        public var id: UInt32
        public var name: String
        public var path: String
        public var bytes: UInt64
        public var category: MapCategory
        public var ageDays: Double
        public var parentBytes: UInt64
    }

    public let layout: MapLayout
    public let nodes: [UInt32: Node]

    public func label(for id: UInt32) -> MapNodeLabel? {
        guard let n = nodes[id] else {
            return id == MapLayout.otherNodeID ? MapNodeLabel(title: "Smaller items", detail: "Too small to draw individually") : nil
        }
        let share = n.parentBytes > 0 ? Double(n.bytes) / Double(n.parentBytes) : 1
        let size = ByteCountFormatter.string(fromByteCount: Int64(n.bytes), countStyle: .file)
        let detail = "\(size) · \(Int((share * 100).rounded()))% of parent\n\(n.path)"
        return MapNodeLabel(title: n.name, detail: detail,
                            accessibilityDescription: "\(n.name), \(size), \(n.category.displayName)")
    }

    // MARK: Fixtures

    /// A developer workspace shaped like the reference machine's `~/.t3` (≈62 GB):
    /// two Chromium-scale `build/` dirs in worktrees, a Rust `target/`, `node_modules`,
    /// scratch virtualenvs, cloud placeholders and a privacy-blocked folder.
    public static func developerWorkspace(aspectRatio: Float = 1.6, seed: UInt64 = 7) -> MapFixture {
        var rng = SplitMix64(seed: seed)
        let GB: Double = 1_073_741_824, MB: Double = 1_048_576

        func build(_ name: String, _ gb: Double, _ cat: MapCategory, age: Double) -> Spec {
            .dir(name, [
                .spread("obj", gb * GB * 0.55, parts: 90, cat, age),
                .spread("gen", gb * GB * 0.22, parts: 40, cat, age),
                .spread("lib", gb * GB * 0.15, parts: 24, cat, age),
                .spread("bin", gb * GB * 0.08, parts: 10, cat, age),
            ])
        }
        func source(_ name: String, _ gb: Double, age: Double) -> Spec {
            .spread(name, gb * GB, parts: 30, .personal, age)
        }

        var scratch: [Spec] = []
        for i in 0..<14 {
            let age = 30 + Double(i * 9)
            let deps: Double = (100 + Double(rng.next() % 600)) * MB
            let notes: Double = (4 + Double(rng.next() % 30)) * MB
            scratch.append(.dir("experiment-\(i + 1)", [
                .spread(i % 3 == 0 ? "node_modules" : ".venv", deps, parts: 14, .safe, age),
                .spread("notes", notes, parts: 3, .personal, age),
            ]))
        }

        let tree: Spec = .dir("~/.t3", [
            .dir("worktrees", [
                .dir("observatory", [
                    .dir("t3-e7ef5687", [
                        build("build", 20, .careful, age: 23),
                        source("third_party", 3.1, age: 40),
                        source("src", 1.6, age: 23),
                        .leaf(".git", 0.4 * GB, .personal, 23),
                    ]),
                    .dir("rust-performance-experiments", [
                        build("build", 10, .careful, age: 61),
                        source("third_party", 2.2, age: 61),
                        source("src", 1.1, age: 61),
                    ]),
                ]),
                .dir("indexer", [
                    .spread("wt-indexer/target", 1.3 * GB, parts: 20, .safe, 12),
                    source("wt-indexer/src", 0.05, age: 12),
                ]),
            ]),
            .dir("projects", [
                .dir("indexer", [
                    .spread("target", 4.9 * GB, parts: 60, .safe, 9),
                    source("src", 0.06, age: 1),
                    .leaf(".git", 0.3 * GB, .personal, 1),
                ]),
                .dir("centre", [
                    .spread("node_modules", 866 * MB, parts: 120, .safe, 19),
                    source("app", 0.12, age: 3),
                ]),
                .dir("observatory", [
                    .spread("build", 822 * MB, parts: 30, .careful, 4),
                    source("src", 0.6, age: 2),
                ]),
                .dir("heft", [
                    .spread("target", 0.4 * GB, parts: 12, .safe, 0),
                    source("crates", 0.01, age: 0),
                ]),
            ]),
            .dir("scratch", scratch),
            .dir("userdata", [
                .spread("attachments", 1.4 * GB, parts: 40, .personal, 5),
                .spread("cloud-docs", 2.1 * GB, parts: 24, .cloud, 90),
                .spread("private", 0.9 * GB, parts: 1, .unreadable, 0),
            ]),
            .dir("caches", [
                .spread("swiftpm", 1.2 * GB, parts: 16, .safe, 14),
                .spread("cargo-registry", 1.8 * GB, parts: 22, .safe, 14),
                .spread("toolchains", 2.4 * GB, parts: 6, .system, 120),
            ]),
        ])
        return make(tree: tree, aspectRatio: aspectRatio, rng: &rng)
    }

    /// `count` random boxes for performance work (no labels beyond node ids).
    public static func stress(boxes count: Int, aspectRatio: Float = 1.6, seed: UInt64 = 42) -> MapFixture {
        var rng = SplitMix64(seed: seed)
        let groups = max(1, count / 400)
        let per = count / groups
        let tree: Spec = .dir("stress", (0..<groups).map { g in
            .dir("group-\(g)", (0..<per).map { i in
                .leaf("item-\(i)", Double(1 + rng.next() % 1000) * 1_000_000,
                      MapCategory(rawValue: UInt32(rng.next() % 7))!, Double(rng.next() % 400))
            })
        })
        return make(tree: tree, aspectRatio: aspectRatio, rng: &rng, minimumBoxArea: 0)
    }

    // MARK: Building

    indirect enum Spec {
        case dir(String, [Spec])
        case leaf(String, Double, MapCategory, Double)
        /// A folder whose contents are `parts` files of random sizes summing to `bytes`.
        case spread(String, Double, parts: Int, MapCategory, Double)
    }

    private struct Item {
        var name: String
        var path: String
        var bytes: Double
        var category: MapCategory
        var age: Double
        var children: [Item]
    }

    private static func expand(_ spec: Spec, parentPath: String, rng: inout SplitMix64) -> Item {
        switch spec {
        case .leaf(let name, let bytes, let cat, let age):
            return Item(name: name, path: "\(parentPath)/\(name)", bytes: bytes, category: cat, age: age, children: [])
        case .dir(let name, let specs):
            let path = parentPath.isEmpty ? name : "\(parentPath)/\(name)"
            let kids = specs.map { expand($0, parentPath: path, rng: &rng) }
            let worst = kids.map(\.category).min { $0.rawValue < $1.rawValue } ?? .personal
            return Item(name: name, path: path, bytes: kids.reduce(0) { $0 + $1.bytes }, category: worst,
                        age: kids.map(\.age).min() ?? 0, children: kids)
        case .spread(let name, let bytes, let parts, let cat, let age):
            let path = "\(parentPath)/\(name)"
            // Long-tailed sizes, like real directories.
            let weights = (0..<parts).map { _ in pow(Double(rng.next() % 10_000 + 1) / 10_000, 3) + 0.002 }
            let total = weights.reduce(0, +)
            let kids = weights.enumerated().map { i, w in
                Item(name: "\(name.split(separator: "/").last!)-\(i)", path: "\(path)/part-\(i)", bytes: bytes * w / total,
                     category: cat, age: age + Double(rng.next() % 20), children: [])
            }
            return Item(name: name, path: path, bytes: bytes, category: cat, age: age, children: kids)
        }
    }

    private static func make(tree: Spec, aspectRatio: Float, rng: inout SplitMix64,
                             minimumBoxArea: Double = 2.5e-6) -> MapFixture {
        let root = expand(tree, parentPath: "", rng: &rng)
        var boxes: [MapBox] = []
        var nodes: [UInt32: Node] = [:]
        var nextID: UInt32 = 1
        var otherRects: [Rect] = []

        // Work in "aspect space" (width = aspect, height = 1) so padding is square.
        func place(_ item: Item, in rect: Rect, depth: Int, parentBytes: Double) {
            let id = nextID; nextID += 1
            nodes[id] = Node(id: id, name: item.name, path: item.path, bytes: UInt64(item.bytes),
                             category: item.category, ageDays: item.age, parentBytes: UInt64(parentBytes))
            if item.children.isEmpty || rect.w * rect.h < minimumBoxArea * 40 {
                if rect.w * rect.h < minimumBoxArea { otherRects.append(rect); return }
                boxes.append(MapBox(x: Float(rect.x) / aspectRatio, y: Float(rect.y), width: Float(rect.w) / aspectRatio,
                                    depth: Float(rect.h), height: Float(min(item.age / 120, 1)),
                                    category: item.category, nodeID: id))
                return
            }
            let pad = depth == 0 ? 0.012 : max(0.0016, 0.007 / Double(depth))
            let inner = rect.inset(min(pad, min(rect.w, rect.h) * 0.08))
            let sorted = item.children.sorted { $0.bytes > $1.bytes }
            let rects = squarify(sorted.map(\.bytes), in: inner)
            for (child, r) in zip(sorted, rects) { place(child, in: r, depth: depth + 1, parentBytes: item.bytes) }
        }
        place(root, in: Rect(x: 0, y: 0, w: Double(aspectRatio), h: 1), depth: 0, parentBytes: root.bytes)
        for r in otherRects where r.w > 0 && r.h > 0 {
            boxes.append(MapBox(x: Float(r.x) / aspectRatio, y: Float(r.y), width: Float(r.w) / aspectRatio, depth: Float(r.h),
                                height: 0, category: .other, nodeID: MapLayout.otherNodeID))
        }
        for i in boxes.indices { // clamp float error at the outer edge
            boxes[i].width = min(boxes[i].width, 1 - boxes[i].x)
            boxes[i].depth = min(boxes[i].depth, 1 - boxes[i].y)
        }
        return MapFixture(layout: try! MapLayout(boxes: boxes, aspectRatio: aspectRatio), nodes: nodes)
    }

    struct Rect {
        var x, y, w, h: Double
        func inset(_ d: Double) -> Rect { Rect(x: x + d, y: y + d, w: max(w - 2 * d, 0), h: max(h - 2 * d, 0)) }
    }

    /// Squarified treemap (Bruls, Huizing, van Wijk). `values` must be sorted descending.
    static func squarify(_ values: [Double], in rect: Rect) -> [Rect] {
        let total = values.reduce(0, +)
        guard total > 0, rect.w > 0, rect.h > 0 else { return values.map { _ in Rect(x: rect.x, y: rect.y, w: 0, h: 0) } }
        let scale = rect.w * rect.h / total
        var areas = values.map { $0 * scale }[...]
        var out: [Rect] = []
        var r = rect
        while !areas.isEmpty {
            let side = min(r.w, r.h)
            var row: [Double] = []
            func worst(_ row: [Double]) -> Double {
                let s = row.reduce(0, +), mx = row.max()!, mn = row.min()!
                return max(side * side * mx / (s * s), (s * s) / (side * side * max(mn, 1e-12)))
            }
            while let next = areas.first {
                if row.isEmpty || worst(row + [next]) <= worst(row) { row.append(next); areas.removeFirst() } else { break }
            }
            let sum = row.reduce(0, +)
            if r.w >= r.h {
                let colW = sum / r.h
                var y = r.y
                for a in row { let h = a / colW; out.append(Rect(x: r.x, y: y, w: colW, h: h)); y += h }
                r = Rect(x: r.x + colW, y: r.y, w: max(r.w - colW, 0), h: r.h)
            } else {
                let rowH = sum / r.w
                var x = r.x
                for a in row { let w = a / rowH; out.append(Rect(x: x, y: r.y, w: w, h: rowH)); x += w }
                r = Rect(x: r.x, y: r.y + rowH, w: r.w, h: max(r.h - rowH, 0))
            }
        }
        return out
    }
}

/// Small deterministic PRNG so fixtures are identical on every machine.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
