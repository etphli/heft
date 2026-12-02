import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

struct MapBrowser: View {
    let model: HeftModel
    @State private var location = MapLocation.initial
    @State private var loaded: MapPage?
    @State private var search = ""
    @State private var offset: UInt32 = 0
    @State private var selection: UInt32?
    @State private var loadError: (query: MapQuery, message: String)?
    @State private var inspection: MapInspection?
    @State private var explorerLayout = ExplorerLayout.map
    #if HEFT_MAP
    @State private var heightMetric = MapHeight.age
    #endif
    private let pageSize: UInt32 = 100

    private enum ExplorerLayout: Hashable {
        case map, flat, list
    }

    var body: some View {
        if let snapshot = model.snapshot {
            let query = currentQuery(for: snapshot)
            browser(snapshot, query: query)
                .task(id: query) { await load(snapshot, query: query) }
                .onChange(of: query.snapshot) {
                    offset = 0
                    selection = nil
                }
                .onExitCommand(perform: goUp)
                .sheet(item: $inspection) { inspection in
                    MapExplanation(inspection: inspection, displayPath: model.listPath(inspection.node.path),
                                   disabledRules: model.disabledRules, ignoredPaths: model.ignoredPaths)
                }
        } else {
            ContentUnavailableView {
                Label(model.scanning ? "Scanning folders" : "Explore your disk", systemImage: "square.grid.2x2")
            } description: {
                Text("Browse folders by allocated size and see the items Heft can recommend for cleanup.")
            } actions: {
                Button("Scan Folders", action: model.scan)
                    .disabled(model.scanning || model.roots.isEmpty || model.changingFiles)
            }
        }
    }

    private func browser(_ snapshot: HeftSnapshot, query: MapQuery) -> some View {
        let page = loaded.flatMap {
            $0.query.snapshot == query.snapshot && $0.query.search == query.search ? $0 : nil
        }
        let isCurrent = page?.query == query
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Up", systemImage: "chevron.up") {
                    goUp()
                }
                .disabled(!isCurrent || page?.levels.isEmpty != false)
                .keyboardShortcut(.upArrow, modifiers: [.command])
                .labelStyle(.iconOnly)
                .help("Go up one folder")
                breadcrumbs(page?.levels ?? [], snapshot: snapshot)
                    .disabled(!isCurrent)
                Spacer()
                #if HEFT_MAP
                if query.search.isEmpty, page?.levels.last != nil {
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
                }
                #endif
                TextField("Search names", text: Binding(get: { search }, set: {
                    search = $0
                    offset = 0
                    selection = nil
                }))
                .textFieldStyle(.roundedBorder)
                .frame(width: 166)
            }
            .padding(.horizontal, 22).padding(.vertical, 11)
            Divider().overlay(HeftColor.rule)
            if let loadError, loadError.query == query {
                ContentUnavailableView("Folder unavailable", systemImage: "exclamationmark.folder",
                                       description: Text(loadError.message))
            } else if let page {
                explorer(page, snapshot: snapshot).disabled(!isCurrent)
            } else {
                ProgressView(query.search.isEmpty ? "Loading folder…" : "Searching…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func explorer(_ page: MapPage, snapshot: HeftSnapshot) -> some View {
        #if HEFT_MAP
        if let focus = page.levels.last, explorerLayout != .list, page.query.search.isEmpty {
            HSplitView {
                AppMapCanvas(snapshot: snapshot, focus: focus, displayPath: model.listPath(focus.path),
                             flat: explorerLayout == .flat,
                             heightMetric: heightMetric, growth: model.history.growth,
                             recommendationRevision: model.recommendationRevision,
                             matchedRules: model.matchedRules,
                             selection: $selection,
                             emphasized: [],
                             navigateUp: goUp,
                             activate: { node in
                                 if location == page.query.location { enter(node, snapshot: snapshot) }
                             },
                             action: { action, node in
                                 if location == page.query.location { handleMapAction(action, node, snapshot: snapshot) }
                             })
                    .frame(minWidth: 390)
                directoryList(page, snapshot: snapshot).frame(minWidth: 265, idealWidth: 320)
            }
        } else {
            directoryList(page, snapshot: snapshot)
        }
        #else
        directoryList(page, snapshot: snapshot)
        #endif
    }

    private func breadcrumbs(_ levels: [NodeSummary], snapshot: HeftSnapshot) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                Button("Folders") {
                    navigate(to: .folders)
                }.buttonStyle(.plain)
                ForEach(Array(levels.enumerated()), id: \.element.id) { index, level in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    Button(level.name) {
                        navigate(to: MapLocation(level, snapshot: snapshot))
                    }
                    .buttonStyle(.plain)
                    .fontWeight(index == levels.count - 1 ? .semibold : .regular)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
    }

    private func directoryList(_ page: MapPage, snapshot: HeftSnapshot) -> some View {
        let rows = page.rows
        let isSearch = !page.query.search.isEmpty
        let offset = page.query.offset
        let isPaged = page.canAdvance || offset > 0
        return VStack(spacing: 0) {
            if rows.isEmpty {
                ContentUnavailableView(isSearch ? "No matching names" : page.levels.isEmpty ? "No scanned folders" : "Empty folder",
                                       systemImage: isSearch ? "magnifyingglass" : "folder")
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
                                if let status = node.scanStatusText {
                                    Text(status).font(.caption).foregroundStyle(HeftColor.caution)
                                }
                                if isSearch {
                                    Text(model.listPath(node.path)).lineLimit(1).truncationMode(.middle)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 6)
                            Text(sizeLabel(node.allocatedBytes))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            if node.canBrowse {
                                Button("Browse \(node.name)", systemImage: "chevron.right") { enter(node, snapshot: snapshot) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 5)
                        .tag(node.id)
                        .contextMenu { nodeMenu(node, snapshot: snapshot) }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
                .scrollContentBackground(.hidden)
                .onKeyPress(.return) {
                    guard let selection, let row = rows.first(where: { $0.id == selection }) else { return .ignored }
                    enter(row, snapshot: snapshot)
                    return .handled
                }
                .id(isSearch ? offset : 0)
            }
            if isPaged || (isSearch && !rows.isEmpty) {
                HStack {
                    let start = Int(offset) + 1
                    let end = Int(offset) + rows.count
                    Group {
                        if let total = page.totalMatches {
                            if rows.isEmpty {
                                Text("\(total) results")
                            } else {
                                Text("Results \(start)–\(end) of \(total)")
                            }
                        } else {
                            Text("Items \(start)–\(end)")
                        }
                    }
                    .foregroundStyle(.secondary)
                    Spacer()
                    if isPaged {
                        Button("Previous") {
                            changePage(to: max(offset, pageSize) - pageSize, clearSelection: isSearch)
                        }
                        .disabled(offset == 0)
                        Button("Next") {
                            changePage(to: offset + pageSize, clearSelection: isSearch)
                        }
                        .disabled(!page.canAdvance)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
            }
        }
    }

    private func nodeMenu(_ node: NodeSummary, snapshot: HeftSnapshot) -> some View {
        Group {
            Button("Reveal in Finder") { reveal(node) }
            Button("Copy Path") { copy(node) }
            Button("Explain") { inspect(node, snapshot: snapshot) }
            if model.recommendations.contains(where: { $0.path == node.path }) {
                Button("Show in Cleanup") { showInCleanup(node) }
            }
            let ignored = model.ignoredPaths.contains(node.path)
            Button(ignored ? "Remove from Ignore List" : "Add to Ignore List") {
                model.setIgnore(node.path, ignored: !ignored)
            }
        }
    }

    private func changePage(to offset: UInt32, clearSelection: Bool) {
        self.offset = offset
        if clearSelection { selection = nil }
    }

    private func navigate(to destination: MapLocation) {
        location = destination
        search = ""
        offset = 0
        selection = nil
    }

    private func enter(_ node: NodeSummary, snapshot: HeftSnapshot) {
        guard model.snapshot?.identity == snapshot.identity else { return }
        if node.canBrowse {
            navigate(to: MapLocation(node, snapshot: snapshot))
        } else {
            inspect(node, snapshot: snapshot)
        }
    }

    private func goUp() {
        guard let snapshot = model.snapshot, let loaded, loaded.query.snapshot == snapshot.identity,
              loaded.query.location == location, !loaded.levels.isEmpty else { return }
        navigate(to: MapLocation(loaded.levels.dropLast().last, snapshot: snapshot))
    }

    private func inspect(_ node: NodeSummary, snapshot: HeftSnapshot) {
        guard model.snapshot?.identity == snapshot.identity else { return }
        selection = node.id
        inspection = MapInspection(node: node, snapshot: snapshot)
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
    private func handleMapAction(_ action: HeftMap.MapContextAction, _ node: NodeSummary, snapshot: HeftSnapshot) {
        guard model.snapshot?.identity == snapshot.identity else { return }
        switch action {
        case .revealInFinder: reveal(node)
        case .copyPath: copy(node)
        case .explain: inspect(node, snapshot: snapshot)
        case .showInCleanup:
            if model.recommendations.contains(where: { $0.path == node.path }) {
                showInCleanup(node)
            } else {
                model.error = "\(node.name) has no recommendation in the current scan."
            }
        case .addToIgnoreList: model.setIgnore(node.path, ignored: true)
        }
    }
    #endif

    private func currentQuery(for snapshot: HeftSnapshot) -> MapQuery {
        MapQuery(snapshot: snapshot.identity, location: location,
                 search: search.trimmingCharacters(in: .whitespacesAndNewlines), offset: offset)
    }

    private func load(_ snapshot: HeftSnapshot, query: MapQuery) async {
        guard loaded?.query != query else { return }
        let pageSize = pageSize
        do {
            if !query.search.isEmpty,
               loaded?.query.search != query.search || loaded?.query.snapshot != query.snapshot {
                try await Task.sleep(for: .milliseconds(140))
            }
            let loaded = try await Task.detached {
                try MapPage(snapshot: snapshot, query: query, pageSize: pageSize)
            }.value
            try Task.checkCancellation()
            guard model.snapshot?.identity == query.snapshot, currentQuery(for: snapshot) == query else { return }
            self.loaded = loaded
            location = loaded.query.location
            offset = loaded.query.offset
            loadError = nil
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, model.snapshot?.identity == query.snapshot, currentQuery(for: snapshot) == query {
                loadError = (query, error.localizedDescription)
            }
        }
    }
}

#if HEFT_MAP
import HeftMap
#endif
