#if HEFT_MAP
import HeftKit
import HeftMap
import SwiftUI

enum MapHeight: String, CaseIterable, Identifiable {
    case age, fileCount = "count", growth

    var id: Self { self }
    var title: String {
        switch self {
        case .age: "Age"
        case .fileCount: "File count"
        case .growth: "Folder growth"
        }
    }
}

struct AppMapCanvas: View {
    let snapshot: HeftSnapshot
    let focus: NodeSummary
    let flat: Bool
    let heightMetric: MapHeight
    let growth: [DirectoryGrowth]
    @Binding var selection: UInt32?
    let emphasized: Set<UInt32>
    let navigateUp: () -> Void
    let activate: (NodeSummary) -> Void
    let action: (MapContextAction, NodeSummary) -> Void

    @StateObject private var controller = MapController()
    @State private var previousFocus: NodeSummary?
    @State private var previousSnapshot: ObjectIdentifier?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if controller.isMetalAvailable {
                GeometryReader { proxy in
                    let request = Request(snapshot: ObjectIdentifier(snapshot), focus: focus.id,
                                          width: Int(proxy.size.width.rounded() / 8) * 8,
                                          height: Int(proxy.size.height.rounded() / 8) * 8,
                                          metric: heightMetric, growth: heightMetric == .growth ? growth : [])
                    ZStack {
                        HeftMapCanvas(controller: controller)
                        if let failure {
                            ContentUnavailableView("Map unavailable", systemImage: "square.grid.2x2",
                                                   description: Text(failure + " Browse the folder list."))
                        }
                    }
                    .task(id: request) { await load(request) }
                    .onChange(of: flat, initial: true) { controller.displayMode = flat ? .flat : .perspective }
                    .onChange(of: selection, initial: true) { controller.selectedNodeID = selection }
                    .onChange(of: emphasized, initial: true) { controller.emphasizedNodeIDs = emphasized }
                }
            } else {
                ContentUnavailableView("Metal unavailable", systemImage: "square.grid.2x2",
                                       description: Text("Use the folder list to browse this scan."))
            }
            HStack {
                Text(focus.path).lineLimit(1).truncationMode(.middle)
                if !flat && heightMetric == .growth && growth.isEmpty {
                    Spacer()
                    Text("No measured growth yet")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private struct Request: Equatable {
        let snapshot: ObjectIdentifier
        let focus: UInt32
        let width: Int
        let height: Int
        let metric: MapHeight
        let growth: [DirectoryGrowth]
    }

    private func load(_ request: Request) async {
        guard request.width > 0, request.height > 0 else { return }
        let snapshot = snapshot
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let width = Float(request.width)
                let height = Float(request.height)
                let growth = Dictionary(request.growth.map { ($0.path, $0.added) }, uniquingKeysWith: max)
                let buffer = try snapshot.layout(nodeID: request.focus, width: width, height: height,
                                                 maxBoxes: 20_000, minimumPixelArea: 4,
                                                 heightMetric: request.metric.rawValue, growth: growth)
                let layout = try MapLayout(geometry: buffer.geometry, colors: buffer.colors,
                                           nodeIDs: buffer.nodeIDs, aspectRatio: width / height)
                let labels = (0..<min(layout.count, 64)).reduce(into: [UInt32: NodeSummary]()) { labels, index in
                    let id = layout.box(at: index).nodeID
                    if id != MapLayout.otherNodeID, let node = try? snapshot.node(id: id) { labels[id] = node }
                }
                return (layout, labels)
            }.value
            try Task.checkCancellation()
            let (layout, labels) = loaded
            let parentSize = focus.allocatedBytes
            let transition = transition(to: layout, snapshotID: request.snapshot)
            controller.labelProvider = { id in
                if id == MapLayout.otherNodeID {
                    return MapNodeLabel(title: "Other items", detail: "Grouped by the current zoom level")
                }
                guard let node = labels[id] ?? (try? snapshot.node(id: id)) else { return nil }
                let share = parentSize > 0
                    ? (Double(node.allocatedBytes) / Double(parentSize)).formatted(.percent.precision(.fractionLength(1)))
                    : "0%"
                let detail = "\(sizeLabel(node.allocatedBytes)) allocated, \(share) of current folder"
                return MapNodeLabel(title: node.name, detail: detail,
                                    accessibilityDescription: "\(node.path), \(detail)")
            }
            controller.onNavigateUp = navigateUp
            controller.onActivate = { hit in
                if let node = labels[hit.nodeID] ?? (try? snapshot.node(id: hit.nodeID)) { activate(node) }
            }
            controller.onSelectionChange = { selection = $0?.nodeID }
            controller.onContextAction = { choice, hit in
                if let node = labels[hit.nodeID] ?? (try? snapshot.node(id: hit.nodeID)) { action(choice, node) }
            }
            controller.setLayout(layout, transition: transition)
            previousFocus = focus
            previousSnapshot = request.snapshot
            failure = nil
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func transition(to layout: MapLayout, snapshotID: ObjectIdentifier) -> MapTransition {
        guard previousSnapshot == snapshotID, let previousFocus, previousFocus.id != focus.id else {
            return .none
        }
        if let index = controller.layout.index(ofNode: focus.id) {
            return .diveIn(from: controller.layout.box(at: index).rect)
        }
        if let index = layout.index(ofNode: previousFocus.id) {
            return .riseOut(to: layout.box(at: index).rect)
        }
        return .none
    }
}
#endif
