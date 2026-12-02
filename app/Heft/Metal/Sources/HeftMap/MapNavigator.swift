import CoreGraphics

enum MapDirection: Sendable { case left, right, up, down }

/// Keyboard selection logic over boxes' on-screen centers.
enum MapNavigator {
    /// Nearest box in `direction` from `current`, favouring boxes straight ahead.
    /// Centers are in view coordinates (y grows downward). Nil entries are off-screen.
    static func neighbor(from current: Int, direction: MapDirection, centers: [CGPoint?]) -> Int? {
        guard current >= 0, current < centers.count, let origin = centers[current] else { return nil }
        var best: (index: Int, cost: CGFloat)?
        for (i, c) in centers.enumerated() where i != current {
            guard let c else { continue }
            let dx = c.x - origin.x, dy = c.y - origin.y
            let (along, across): (CGFloat, CGFloat) = switch direction {
            case .right: (dx, dy)
            case .left: (-dx, dy)
            case .down: (dy, dx)
            case .up: (-dy, dx)
            }
            guard along > 0.5 else { continue }
            // Off-axis distance costs more than distance ahead, so the move tracks the key.
            let cost = along + abs(across) * 2.5
            if best == nil || cost < best!.cost { best = (i, cost) }
        }
        return best?.index
    }

    /// Box indices ordered by footprint area, largest first (ties by index).
    static func sizeOrder(_ layout: MapLayout) -> [Int] {
        let areas = (0..<layout.count).map { i -> Float in
            let b = layout.box(at: i)
            return b.width * b.depth
        }
        return areas.indices.sorted { areas[$0] != areas[$1] ? areas[$0] > areas[$1] : $0 < $1 }
    }
}
