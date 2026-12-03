import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

func cleanupCategoryLabel(_ category: String) -> String {
    switch category {
    case "dev-build": "Build output"
    case "dev-deps": "Dependencies"
    case "dev-venv": "Virtual environments"
    case "toolchain": "Developer tools"
    case "download": "Downloads"
    case "app-cache": "App caches"
    case "other": "Other"
    default: category
    }
}

struct CleanupView: View {
    @Bindable var model: HeftModel
    @State private var sortBy = SortBy.ranked
    @State private var expanded = Set<UInt64>()
    @State private var emptyPreview: EmptyTrashPreview?

    private enum SortBy: String, CaseIterable {
        case ranked = "Ranked"
        case size = "Size"
        case age = "Age"
    }

    private var ordered: [Recommendation] {
        switch sortBy {
        case .ranked: model.recommendations
        case .size: model.recommendations.sorted { $0.allocatedBytes > $1.allocatedBytes }
        case .age: model.recommendations.sorted { $0.lastActivity < $1.lastActivity }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Cleanup").font(.system(size: 25, weight: .semibold))
                    if !model.recommendations.isEmpty {
                        Text("\(model.recommendations.count.formatted()) recommendations")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !model.recommendations.isEmpty {
                    Picker("Sort by", selection: $sortBy) {
                        ForEach(SortBy.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 13)
            Divider()
            if let report = model.report {
                CleanupResultView(report: report) { model.report = nil }
            }
            if model.recommendations.isEmpty {
                ContentUnavailableView {
                    Label(model.scanning ? "Checking recommendations" : "No current recommendations",
                          systemImage: "tray")
                } description: {
                    Text("Scan the configured folders to check for known build output, caches, and other cleanup candidates.")
                } actions: {
                    Button("Scan Folders", action: model.scan)
                        .disabled(model.scanning || model.changingFiles || model.roots.isEmpty)
                }
            } else {
                recommendationList
            }
            if model.changingFiles {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Working on the selected items…")
                    Spacer()
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
            }
            footer
        }
        .sheet(item: $model.preview) { PreviewSheet(model: model, request: $0) }
        .sheet(item: $emptyPreview) { request in
            EmptyTrashSheet(request: request) {
                emptyPreview = nil
                model.act(.empty(request))
            }
        }
    }

    private var recommendationList: some View {
        ScrollViewReader { scroll in
            List {
                ForEach(categoryOrder, id: \.self) { category in
                    Section(cleanupCategoryLabel(category)) {
                        ForEach(ordered.filter { $0.category == category }, id: \.id) { item in
                            row(item).id(item.path)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.inset)
            .onChange(of: model.highlightedPath, initial: true) {
                guard let path = model.highlightedPath, let item = ordered.first(where: { $0.path == path }) else { return }
                expanded.insert(item.id)
                scroll.scrollTo(path, anchor: .center)
            }
        }
    }

    private var categoryOrder: [String] {
        var seen = Set<String>()
        return ordered.map(\.category).filter { seen.insert($0).inserted }
    }

    private func row(_ item: Recommendation) -> some View {
        let hours = item.rebuildCost.caseInsensitiveCompare("hours") == .orderedSame
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 12) {
                if item.state == .locked {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                        .accessibilityLabel("Locked")
                } else {
                    Toggle(isOn: Binding(get: { model.selected.contains(item.id) }, set: { selected in
                        model.setRecommendationSelected(item.id, selected: selected)
                    })) { Text("Select \(item.path)") }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(reviewPath(item.path.split(separator: "/").suffix(2).joined(separator: " / ")))
                        .fontWeight(.medium)
                    Text(model.listPath(item.path)).lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(.secondary)
                    if item.state == .locked {
                        Text([item.git, item.inUse].joined(separator: " · "))
                            .font(.caption).foregroundStyle(HeftColor.caution)
                    }
                }
                Spacer(minLength: 10)
                VStack(alignment: .trailing, spacing: 5) {
                    Text("Up to \(sizeLabel(item.reclaimEstimateBytes))")
                        .font(.system(.body, design: .monospaced).weight(.medium))
                    Text("Rebuild: \(item.rebuildCost.lowercased())")
                        .font(.caption.weight(hours ? .semibold : .regular))
                        .foregroundStyle(hours ? HeftColor.caution : .secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(item.id) }, set: { open in
                if open { expanded.insert(item.id) }
                else { expanded.remove(item.id) }
            })) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(reviewPath(item.path)).textSelection(.enabled)
                    Text([item.confidence.capitalized + " confidence", item.git, item.inUse].joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Last active") { Text(Date(timeIntervalSince1970: Double(item.lastActivity)), style: .relative) }
                    Text(item.ruleID).font(.system(.caption, design: .monospaced))
                    ForEach(Array(item.reasons.enumerated()), id: \.offset) { _, reason in Text(reason) }
                    if !item.rebuildHint.isEmpty {
                        Text(item.rebuildHint).font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Button("Ignore This Path") { model.setIgnore(item.path, ignored: true) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
            } label: {
                Text("Explain").foregroundStyle(HeftColor.accent)
            }
            .font(.callout).padding(.leading, 26)
        }
        .padding(.vertical, 5)
        .disabled(model.changingFiles)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            let items = model.pendingCandidates
            if !items.isEmpty {
                Text("\(items.count) selected, up to \(sizeLabel(totalBytes(items.map(\.estimate))))")
                    .monospacedDigit()
            } else {
                Text("Space is reclaimed when selected items are emptied from Trash.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !recentlyMoved.isEmpty {
                Button("Undo") { model.act(.restore(recentlyMoved, alongside: false)) }
                    .disabled(model.scanning || model.changingFiles)
                Button("Empty Trash…") { Task { emptyPreview = await model.previewEmpty(recentlyMoved) } }
                    .disabled(model.scanning || model.changingFiles)
            } else if model.entries.contains(where: { $0.state == .trashed }) {
                Button("Review Trash…") { model.tab = .history }
            }
            Button("Preview…", action: model.presentPreview)
                .buttonStyle(.borderedProminent)
                .disabled(items.isEmpty || model.scanning || model.changingFiles)
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
        .background(HeftColor.panel)
    }

    private var recentlyMoved: [LedgerItem] {
        guard model.report?.title == "Move to Trash" else { return [] }
        return model.report?.results.compactMap(\.item) ?? []
    }
}

private struct PreviewSheet: View {
    let model: HeftModel
    let request: SelectedRecommendations
    @Environment(\.dismiss) private var dismiss
    @State private var extraConfirmed = false

    private var requiresExtra: Bool { request.candidates.contains { $0.extraReason != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preview move to Trash").font(.title2.bold())
            Text(request.candidates.count == 1
                 ? "Heft will check this item again before moving it. Emptying Trash is a separate action."
                 : "Heft will check these \(request.candidates.count) items again before moving them. Emptying Trash is a separate action.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(request.candidates) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(reviewPath(item.path)).textSelection(.enabled)
                        Text("\(sizeLabel(item.bytes)) allocated").foregroundStyle(.secondary)
                        if let reason = item.extraReason { Text(reason).foregroundStyle(HeftColor.caution) }
                    }
                    .padding(.vertical, 6)
                }
            }
            .listStyle(.bordered)
            .frame(height: min(234, CGFloat(request.candidates.count) * (requiresExtra ? 84 : 68) + 12))
            if requiresExtra {
                Toggle("I reviewed the extra conditions shown for these items.", isOn: $extraConfirmed)
                    .toggleStyle(.checkbox)
            }
            HStack {
                Text("Up to \(sizeLabel(totalBytes(request.candidates.map(\.estimate)))) after emptying")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Move to Trash") { model.move(request, extraConfirmed: extraConfirmed) }
                    .buttonStyle(.borderedProminent)
                    .disabled(requiresExtra && !extraConfirmed)
            }
        }
        .padding(22)
        .frame(width: 660)
        .background(HeftColor.panel)
        .preferredColorScheme(.dark)
    }
}

struct CleanupResultView: View {
    let report: CleanupReport
    let dismiss: () -> Void
    @State private var details = false

    var body: some View {
        let successful = report.results.filter(\.succeeded)
        let partial = report.results.filter(\.partiallyEmptied).count
        let failures = report.results.count - successful.count - partial
        let summary = "\(successful.count) completed, \(failures) skipped or failed"
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(report.title).font(.headline)
                Spacer()
                Button("Dismiss", action: dismiss)
            }
            if report.title == "Move to Trash", !successful.isEmpty {
                Text("Moved \(sizeLabel(totalBytes(successful.compactMap { $0.item?.allocatedBytes }))) to Trash. Space is reclaimed when items are emptied.")
            }
            if let estimate = report.reclaimEstimate, !successful.isEmpty {
                Text("Emptied \(successful.count == 1 ? "1 item" : "\(successful.count) items"). The reclaim estimate was up to \(sizeLabel(estimate)).")
            }
            if let restored = report.restoredBytes, !successful.isEmpty {
                Text("Restored \(sizeLabel(restored)) of allocated files.")
            }
            if let difference = report.freeSpaceDelta {
                let change = difference > 0 ? "rose by" : "fell by"
                let measured = difference == 0 ? "Free space on the volume stayed the same."
                    : "Free space on the volume \(change) \(sizeLabel(difference.magnitude))."
                Text(measured).monospacedDigit()
                Text("This reading includes other disk activity. APFS clones and snapshots can delay or reduce a gain.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if report.title != "Move to Trash", !successful.isEmpty {
                Text("A free-space change could not be measured for this batch.")
            }
            DisclosureGroup(partial == 0 ? summary : "\(summary), \(partial) partially emptied", isExpanded: $details) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(report.results) { result in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.message).foregroundStyle(result.succeeded ? .primary : HeftColor.caution)
                                Text(reviewPath(result.path)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
        .background(HeftColor.panel)
    }
}

func reviewPath(_ path: String) -> String {
    path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        ? path.debugDescription
        : path
}
