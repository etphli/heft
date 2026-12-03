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
    @State private var heightMetric = MapHeight.fileCount
    @AppStorage("mapListFraction") private var listFraction = 0.3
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
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Button("Up", systemImage: "chevron.up") {
                            goUp()
                        }
                        .disabled(!isCurrent || page?.levels.isEmpty != false)
                        .keyboardShortcut(.upArrow, modifiers: [.command])
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Go up one folder (⌘↑)")
                        breadcrumbs(page?.levels ?? [], snapshot: snapshot)
                            .disabled(!isCurrent)
                    }
                    title(page, snapshot: snapshot)
                }
                Spacer(minLength: 8)
                #if HEFT_MAP
                if query.search.isEmpty, page?.levels.last != nil {
                    Picker("Map view", selection: $explorerLayout) {
                        Text("3D").tag(ExplorerLayout.map)
                        Text("2D").tag(ExplorerLayout.flat)
                        Text("List").tag(ExplorerLayout.list)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 124)
                }
                #endif
                TextField("Search names", text: Binding(get: { search }, set: {
                    search = $0
                    offset = 0
                    selection = nil
                }))
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
            }
            .padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 11)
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
            ExplorerSplit(trailingFraction: $listFraction, leadingMinimum: 330, trailingMinimum: 250) {
                AppMapCanvas(snapshot: snapshot, focus: focus, displayPath: model.listPath(focus.path),
                             flat: explorerLayout == .flat,
                             heightMetric: $heightMetric, growth: model.history.growth,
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
            } trailing: {
                directoryList(page, snapshot: snapshot)
            }
        } else {
            directoryList(page, snapshot: snapshot)
        }
        #else
        directoryList(page, snapshot: snapshot)
        #endif
    }

    private func breadcrumbs(_ levels: [NodeSummary], snapshot: HeftSnapshot) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    Button {
                        navigate(to: .folders)
                    } label: {
                        Label("Folders", systemImage: "internaldrive")
                    }
                    .buttonStyle(.plain)
                    .help("All scanned folders")
                    ForEach(levels.dropLast(), id: \.id) { level in
                        Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        Button(level.name) {
                            navigate(to: MapLocation(level, snapshot: snapshot))
                        }
                        .buttonStyle(.plain)
                        .lineLimit(1)
                        .id(level.id)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .onChange(of: levels.dropLast().last?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .trailing) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder path")
    }

    /// The place being explored, measured: the folder's name with its allocated bytes and files.
    private func title(_ page: MapPage?, snapshot: HeftSnapshot) -> some View {
        let name: String
        let detail: String?
        if let page, !page.query.search.isEmpty {
            name = "Search results"
            detail = page.totalMatches.map { "\($0.formatted()) \($0 == 1 ? "match" : "matches")" }
        } else if let folder = page?.levels.last {
            name = folder.name
            detail = measure(bytes: folder.allocatedBytes, files: folder.fileCount)
        } else {
            name = "Scanned folders"
            detail = page.map { page in
                measure(bytes: page.rows.reduce(0) { $0 + $1.allocatedBytes },
                        files: page.rows.reduce(0) { $0 + $1.fileCount })
            }
        }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).font(.system(size: 25, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).layoutPriority(1)
            }
        }
    }

    private func measure(bytes: UInt64, files: UInt64) -> String {
        "\(sizeLabel(bytes)) in \(files.formatted()) \(files == 1 ? "file" : "files")"
    }

    private func directoryList(_ page: MapPage, snapshot: HeftSnapshot) -> some View {
        let rows = page.rows
        let isSearch = !page.query.search.isEmpty
        let offset = page.query.offset
        let isPaged = page.canAdvance || offset > 0
        let parent = isSearch ? nil : page.levels.last
        let parentBytes = parent?.allocatedBytes ?? rows.reduce(0) { $0 + $1.allocatedBytes }
        return VStack(spacing: 0) {
            if rows.isEmpty {
                ContentUnavailableView(isSearch ? "No matching names" : page.levels.isEmpty ? "No scanned folders" : "Empty folder",
                                       systemImage: isSearch ? "magnifyingglass" : "folder")
            } else {
                List(selection: $selection) {
                    ForEach(rows, id: \.id) { node in
                        HStack(spacing: 9) {
                            Image(systemName: node.isDirectory ? "folder" : "doc")
                                .foregroundStyle(node.isDirectory ? HeftColor.accent : .secondary)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(node.name).lineLimit(1).truncationMode(.middle)
                                if !isSearch, parentBytes > 0 {
                                    ShareBar(fraction: Double(node.allocatedBytes) / Double(parentBytes),
                                             folder: node.isDirectory)
                                }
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
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            if node.canBrowse {
                                Button("Browse \(node.name)", systemImage: "chevron.right") { enter(node, snapshot: snapshot) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 3)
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
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 16).padding(.vertical, 7)
                .overlay(alignment: .top) { Rectangle().fill(HeftColor.rule).frame(height: 1) }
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

/// Map and folder list side by side. The map takes most of the width by default; dragging or
/// adjusting the divider resizes the list, and the choice is remembered.
private struct ExplorerSplit<Leading: View, Trailing: View>: View {
    @Binding var trailingFraction: Double
    let leadingMinimum: CGFloat
    let trailingMinimum: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @State private var dragStart: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let total = proxy.size.width
            let trailingWidth = clampedWidth(total * trailingFraction, in: total)
            HStack(spacing: 0) {
                leading.frame(width: max(0, total - trailingWidth - 1))
                Rectangle().fill(HeftColor.rule).frame(width: 1)
                    .overlay {
                        Color.clear.frame(width: 9).contentShape(Rectangle())
                            .onHover { inside in
                                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                            }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { value in
                                    let start = dragStart ?? trailingWidth
                                    dragStart = start
                                    let width = clampedWidth(start - value.translation.width, in: total)
                                    trailingFraction = Double(width / max(total, 1))
                                }
                                .onEnded { _ in dragStart = nil })
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Folder list width")
                    .accessibilityValue(trailingFraction.formatted(.percent.precision(.fractionLength(0))))
                    .accessibilityAdjustableAction { direction in
                        let step = direction == .increment ? 0.05 : -0.05
                        trailingFraction = Double(clampedWidth(total * (trailingFraction + step), in: total) / max(total, 1))
                    }
                trailing.frame(width: trailingWidth)
            }
        }
    }

    private func clampedWidth(_ width: CGFloat, in total: CGFloat) -> CGFloat {
        let maximum = max(trailingMinimum, total - leadingMinimum - 1)
        return min(max(width, trailingMinimum), maximum)
    }
}

/// A row's share of the folder above it, drawn under the name so size order reads at a glance.
private struct ShareBar: View {
    let fraction: Double
    let folder: Bool

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(folder ? HeftColor.accent.opacity(0.6) : Color.secondary.opacity(0.45))
                .frame(width: max(2, proxy.size.width * min(1, max(0, fraction))))
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

#if HEFT_MAP
import HeftMap
#endif
