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
    let displayPath: String
    let flat: Bool
    @Binding var heightMetric: MapHeight
    let growth: [DirectoryGrowth]
    let recommendationRevision: UInt64
    let matchedRules: [String: String]
    @Binding var selection: UInt32?
    let emphasized: Set<UInt32>
    let navigateUp: () -> Void
    let activate: (NodeSummary) -> Void
    let action: (MapContextAction, NodeSummary) -> Void

    @StateObject private var controller = MapController()
    @State private var previousFocus: NodeSummary?
    @State private var previousSnapshot: ObjectIdentifier?
    @State private var failure: String?
    @State private var showLegend = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if controller.isMetalAvailable {
                GeometryReader { proxy in
                    let request = Request(snapshot: ObjectIdentifier(snapshot), focus: focus.id,
                                          width: Int(proxy.size.width.rounded() / 8) * 8,
                                          height: Int(proxy.size.height.rounded() / 8) * 8,
                                          metric: heightMetric, growth: heightMetric == .growth ? growth : [],
                                          recommendationRevision: recommendationRevision)
                    ZStack {
                        HeftMapCanvas(controller: controller)
                            .allowsHitTesting(previousSnapshot == request.snapshot && previousFocus?.id == focus.id)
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
            footer
        }
        .background(HeftColor.well)
    }

    /// Viewport status: what the blocks' height means, and what is selected in them.
    private var footer: some View {
        HStack(spacing: 10) {
            if !flat {
                Picker("Height", selection: $heightMetric) {
                    ForEach(MapHeight.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .help("What block height shows")
            }
            selectionReadout
                .frame(maxWidth: .infinity, alignment: .leading)
            if !flat && heightMetric == .growth && growth.isEmpty {
                Text("No measured growth yet").foregroundStyle(HeftColor.caution).lineLimit(1)
            }
            Button("Map Key", systemImage: "list.bullet.rectangle") { showLegend.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Map key")
                .popover(isPresented: $showLegend) { HeftMapLegend().padding(14) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 32)
        .background(HeftColor.panel)
        .overlay(alignment: .top) { Rectangle().fill(HeftColor.rule).frame(height: 1) }
    }

    @ViewBuilder
    private var selectionReadout: some View {
        if let id = selection, id != focus.id, id != MapLayout.otherNodeID, let node = try? snapshot.node(id: id) {
            HStack(spacing: 6) {
                Text(node.name).foregroundStyle(.primary).fontWeight(.medium)
                    .lineLimit(1).truncationMode(.middle)
                Text(sizeLabel(node.allocatedBytes)).monospacedDigit().fixedSize()
                if focus.allocatedBytes > 0 {
                    Text((Double(node.allocatedBytes) / Double(focus.allocatedBytes))
                        .formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().foregroundStyle(HeftColor.accent).fixedSize()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Selected \(node.name), \(sizeLabel(node.allocatedBytes))")
        } else {
            Text(displayPath).lineLimit(1).truncationMode(.middle)
        }
    }

    private struct Request: Equatable {
        let snapshot: ObjectIdentifier
        let focus: UInt32
        let width: Int
        let height: Int
        let metric: MapHeight
        let growth: [DirectoryGrowth]
        let recommendationRevision: UInt64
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
            let matchedRules = matchedRules
            let selection = $selection
            let activate = activate
            let action = action
            controller.labelProvider = { id in
                if id == MapLayout.otherNodeID {
                    return MapNodeLabel(title: "Other items", detail: "Grouped by the current zoom level")
                }
                guard let node = labels[id] ?? (try? snapshot.node(id: id)) else { return nil }
                let share = parentSize > 0
                    ? (Double(node.allocatedBytes) / Double(parentSize)).formatted(.percent.precision(.fractionLength(1)))
                    : "0%"
                let size = "\(sizeLabel(node.allocatedBytes)) allocated, \(share) of current folder"
                let detail = [size, node.scanStatusText, matchedRules[node.path].map { "Rule " + $0 }]
                    .compactMap { $0 }.joined(separator: "\n")
                return MapNodeLabel(title: reviewPath(node.path), detail: detail, allocatedSize: sizeLabel(node.allocatedBytes),
                                    accessibilityDescription: "\(node.path), \(detail)")
            }
            controller.onNavigateUp = navigateUp
            controller.onActivate = { hit in
                if let node = labels[hit.nodeID] ?? (try? snapshot.node(id: hit.nodeID)) { activate(node) }
            }
            controller.onSelectionChange = { selection.wrappedValue = $0?.nodeID }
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
