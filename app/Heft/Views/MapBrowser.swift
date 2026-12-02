import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

struct MapBrowser: View {
    let model: HeftModel
    @State private var levels: [NodeSummary] = []
    @State private var rows: [NodeSummary] = []
    @State private var search = ""
    @State private var offset: UInt32 = 0
    @State private var canAdvance = false
    @State private var selection: UInt32?
    @State private var loadError: String?
    @State private var explorerLayout = ExplorerLayout.map
    #if HEFT_MAP
    @State private var heightMetric = MapHeight.age
    #endif
    private let pageSize: UInt32 = 100

    private enum ExplorerLayout: Hashable {
        case map, flat, list
    }

    var body: some View {
        if model.snapshot == nil {
            ContentUnavailableView {
                Label(model.scanning ? "Scanning folders" : "Explore your disk", systemImage: "square.grid.2x2")
            } description: {
                Text("Browse folders by allocated size and see the items Heft can recommend for cleanup.")
            } actions: {
                Button("Scan Folders", action: model.scan)
                    .disabled(model.scanning || model.roots.isEmpty || model.changingFiles)
            }
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button("Up", systemImage: "chevron.up") {
                        goUp()
                    }
                    .disabled(levels.isEmpty)
                    .keyboardShortcut(.upArrow, modifiers: [.command])
                    .labelStyle(.iconOnly)
                    .help("Go up one folder")
                    breadcrumbs
                    Spacer()
                    #if HEFT_MAP
                    Picker("Map view", selection: $explorerLayout) {
                        Text("3D").tag(ExplorerLayout.map)
                        Text("2D").tag(ExplorerLayout.flat)
                        Text("List").tag(ExplorerLayout.list)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 143)
                    if explorerLayout == .map {
                        Picker("Height", selection: $heightMetric) {
                            ForEach(MapHeight.allCases) { metric in
                                Text(metric.title).tag(metric)
                            }
                        }
                        .fixedSize()
                    }
                    #endif
                    TextField("Search names", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 166)
                }
                .padding(.horizontal, 22).padding(.vertical, 11)
                Divider().overlay(HeftColor.rule)
                if let loadError {
                    ContentUnavailableView("Folder unavailable", systemImage: "exclamationmark.folder",
                                           description: Text(loadError))
                } else {
                    #if HEFT_MAP
                    if let snapshot = model.snapshot, let focus = levels.last ?? snapshot.roots.first,
                       explorerLayout != .list {
                        HSplitView {
                            AppMapCanvas(snapshot: snapshot, focus: focus, displayPath: model.listPath(focus.path),
                                         flat: explorerLayout == .flat,
                                         heightMetric: heightMetric, growth: model.history.growth,
                                         recommendationRevision: model.recommendationRevision,
                                         matchedRules: model.matchedRules,
                                         selection: $selection,
                                         emphasized: search.isEmpty ? [] : Set(rows.map(\.id)),
                                         navigateUp: goUp,
                                         activate: { enter($0, source: .map) },
                                         action: handleMapAction)
                                .frame(minWidth: 390)
                            directoryList.frame(minWidth: 265, idealWidth: 320)
                        }
                    } else { directoryList }
                    #else
                    directoryList
                    #endif
                }
            }
            .task(id: Query(focus: levels.last?.id, search: search, offset: offset, scan: model.scannedAt)) {
                await load()
            }
            .onChange(of: model.scannedAt) {
                levels = []
                offset = 0
                selection = nil
            }
            .onChange(of: search) {
                offset = 0
                selection = nil
            }
            .onExitCommand(perform: goUp)
        }
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                Button("Folders") {
                    levels = []
                    offset = 0
                    search = ""
                }.buttonStyle(.plain)
                ForEach(Array(levels.enumerated()), id: \.element.id) { index, level in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    Button(level.name) {
                        levels = Array(levels.prefix(index + 1))
                        offset = 0
                        search = ""
                    }
                    .buttonStyle(.plain)
                    .fontWeight(index == levels.count - 1 ? .semibold : .regular)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
    }

    private var directoryList: some View {
        VStack(spacing: 0) {
            if rows.isEmpty {
                ContentUnavailableView(search.isEmpty ? "Empty folder" : "No matching names",
                                       systemImage: search.isEmpty ? "folder" : "magnifyingglass")
            } else {
                List(selection: $selection) {
                    ForEach(rows, id: \.id) { node in
                        HStack(spacing: 10) {
                            Image(systemName: node.isDirectory ? "folder" : "doc")
                                .foregroundStyle(HeftColor.accent)
                                .frame(width: 18)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(node.name).lineLimit(1).truncationMode(.middle)
                                if node.isUnreadable {
                                    Text("Unreadable").font(.caption).foregroundStyle(HeftColor.caution)
                                } else if node.isDataless {
                                    Text("In cloud").font(.caption).foregroundStyle(.secondary)
                                } else if !search.isEmpty {
                                    Text(model.listPath(node.path)).lineLimit(1).truncationMode(.middle)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 6)
                            Text(sizeLabel(node.allocatedBytes))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            if node.isDirectory, !node.isUnreadable {
                                Button("Browse \(node.name)", systemImage: "chevron.right") { enter(node) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 5)
                        .tag(node.id)
                        .contextMenu { nodeMenu(node) }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
                .scrollContentBackground(.hidden)
                .onKeyPress(.return) {
                    guard let selection, let row = rows.first(where: { $0.id == selection }) else { return .ignored }
                    enter(row)
                    return .handled
                }
            }
            if canAdvance || offset > 0 {
                HStack {
                    Text("Items \(Int(offset) + 1)–\(Int(offset) + rows.count)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Previous") { offset -= pageSize }.disabled(offset == 0)
                    Button("Next") { offset += pageSize }.disabled(!canAdvance)
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
            }
        }
    }

    private func nodeMenu(_ node: NodeSummary) -> some View {
        Group {
            Button("Reveal in Finder") { reveal(node) }
            Button("Copy Path") { copy(node) }
            if model.recommendations.contains(where: { $0.path == node.path }) {
                Button("Show in Cleanup") { showInCleanup(node) }
                Button("Ignore This Path") { model.setIgnore(node.path, ignored: true) }
            }
        }
    }

    private enum Source { case list, map }

    private func enter(_ node: NodeSummary, source: Source = .list) {
        guard node.isDirectory, !node.isUnreadable else {
            selection = node.id
            return
        }
        search = ""
        offset = 0
        selection = nil
        if levels.last?.id != node.id {
            if source == .map, levels.isEmpty, let root = model.snapshot?.roots.first, root.id != node.id {
                levels.append(root)
            }
            levels.append(node)
        }
    }

    private func goUp() {
        guard !levels.isEmpty else { return }
        levels.removeLast()
        search = ""
        offset = 0
        selection = nil
    }

    private func reveal(_ node: NodeSummary) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
    }

    private func copy(_ node: NodeSummary) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(node.path, forType: .string)
    }

    private func showInCleanup(_ node: NodeSummary) {
        model.highlightedPath = node.path
        model.tab = .cleanup
    }

    #if HEFT_MAP
    private func handleMapAction(_ action: HeftMap.MapContextAction, _ node: NodeSummary) {
        switch action {
        case .revealInFinder: reveal(node)
        case .copyPath: copy(node)
        case .explain, .showInCleanup:
            if model.recommendations.contains(where: { $0.path == node.path }) {
                showInCleanup(node)
            } else {
                loadError = nil
                model.error = "\(node.name) has no recommendation in the current scan."
            }
        case .addToIgnoreList: model.setIgnore(node.path, ignored: true)
        }
    }
    #endif

    private struct Query: Equatable {
        let focus: UInt32?
        let search: String
        let offset: UInt32
        let scan: Date?
    }

    private func load() async {
        guard let snapshot = model.snapshot else { return }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let focus = levels.last?.id
        let offset = offset
        let limit = pageSize + 1
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
            let loaded = try await Task.detached {
                if !query.isEmpty { return try snapshot.searchNames(query, limit: limit - 1) }
                if let focus { return try snapshot.children(nodeID: focus, limit: limit, offset: offset) }
                return snapshot.roots
            }.value
            try Task.checkCancellation()
            canAdvance = query.isEmpty && loaded.count > pageSize
            rows = Array(loaded.prefix(Int(pageSize)))
            loadError = nil
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }
}

#if HEFT_MAP
import HeftMap
#endif
