import AppKit
import SwiftUI

/// SwiftUI host for a `MapController`'s canvas, with the hover tooltip.
public struct HeftMapCanvas: View {
    @ObservedObject private var controller: MapController
    private let showsTooltip: Bool

    public init(controller: MapController, showsTooltip: Bool = true) {
        self.controller = controller
        self.showsTooltip = showsTooltip
    }

    public var body: some View {
        GeometryReader { proxy in
            let bounds = proxy.size
            ZStack(alignment: .topLeading) {
                MapViewHost(controller: controller)
                if showsTooltip, let hit = controller.hovered, let point = hit.pointInView {
                    MapTooltip(hit: hit, label: controller.labelProvider?(hit.nodeID))
                        .fixedSize()
                        .alignmentGuide(.leading) { d in
                            -min(point.x + 14, bounds.width - d.width - 8)
                        }
                        .alignmentGuide(.top) { d in
                            let below = point.y + 18
                            return -(below + d.height > bounds.height - 8 ? point.y - d.height - 10 : below)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

private struct MapViewHost: NSViewRepresentable {
    let controller: MapController
    func makeNSView(context: Context) -> NSView { controller.view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MapTooltip: View {
    let hit: MapHit
    let label: MapNodeLabel?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            MapCategorySwatch(category: hit.box.category)
                .frame(width: 10, height: 10)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 2) {
                Text(label?.title ?? (hit.box.isOther ? "Smaller items" : "Item"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = label?.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                Text(hit.box.category.displayName)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 320, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }
}

/// A small sample of a category: its colour and its pattern, as drawn on the map.
public struct MapCategorySwatch: View {
    let category: MapCategory
    @Environment(\.colorScheme) private var scheme

    public init(category: MapCategory) { self.category = category }

    public var body: some View {
        Canvas { ctx, size in
            let theme = scheme == .dark ? MapTheme.dark : MapTheme.light
            let style = theme.categories[Int(category.rawValue)]
            let rect = CGRect(origin: .zero, size: size)
            let c = style.color
            let color = Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            let shape = Path(roundedRect: rect, cornerRadius: 2)
            ctx.fill(shape, with: .color(color))
            ctx.clip(to: shape)
            let ink = GraphicsContext.Shading.color(.black.opacity(Double(style.strength) * 1.4))
            let step: CGFloat = 4
            switch style.pattern {
            case .stripes, .crosshatch:
                var p = Path()
                var x = -size.height
                while x < size.width {
                    p.move(to: CGPoint(x: x, y: size.height)); p.addLine(to: CGPoint(x: x + size.height, y: 0))
                    if style.pattern == .crosshatch {
                        p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x + size.height, y: size.height))
                    }
                    x += step
                }
                ctx.stroke(p, with: ink, lineWidth: 1.2)
            case .dots:
                var y = step / 2
                while y < size.height {
                    var x = step / 2
                    while x < size.width { ctx.fill(Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)), with: ink); x += step }
                    y += step
                }
            case .lines:
                var p = Path(); var y: CGFloat = 1.5
                while y < size.height { p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y)); y += 3 }
                ctx.stroke(p, with: ink, lineWidth: 0.8)
            case .none: break
            }
        }
        .accessibilityHidden(true)
    }
}

/// A compact key for the map's categories, for placing beside or over the canvas.
public struct HeftMapLegend: View {
    let categories: [MapCategory]

    public init(categories: [MapCategory] = MapCategory.allCases) { self.categories = categories }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(categories, id: \.rawValue) { c in
                HStack(spacing: 7) {
                    MapCategorySwatch(category: c).frame(width: 12, height: 12)
                    Text(c.displayName).font(.system(size: 11))
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Map key")
    }
}
