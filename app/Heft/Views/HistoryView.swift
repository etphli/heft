import Charts
import SwiftUI

struct HistoryView: View {
    let model: HeftModel
    @State private var confirmation: EmptyTrashPreview?
    @State private var localSnapshots: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("History").font(.system(size: 25, weight: .semibold))
                Spacer()
                if let last = model.history.volumes.last {
                    Text(last.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Last reading \(last.date.formatted())")
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 13)
            Divider()
            if let report = model.report {
                CleanupResultView(report: report) { model.report = nil }
            }
            if model.changingFiles {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Working on the selected items and measuring free space…")
                    Spacer()
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
            }
            List {
                Section("Free space over time") {
                    if model.history.volumes.count < 2 {
                        Text("Heft needs two volume readings to draw the chart.").foregroundStyle(.secondary)
                    } else {
                        capacityChart
                    }
                    if !localSnapshots.isEmpty {
                        DisclosureGroup("Time Machine snapshots may delay reclaimed space") {
                            ForEach(localSnapshots, id: \.self) { Text($0).foregroundStyle(.secondary) }
                        }
                    }
                }
                Section("Folder growth since the previous scan") {
                    if model.history.growth.isEmpty {
                        Text(model.history.hasComparableScans ? "No measured growth in folders sampled twice." : "Growth appears after two scans of the same folders.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.history.growth.prefix(10)) { folder in
                        HStack {
                            Text(model.listPath(folder.path)).lineLimit(1).truncationMode(.middle).help(folder.path)
                            Spacer()
                            Text("+\(sizeLabel(folder.added))").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
                if !model.history.newlySampled.isEmpty {
                    Section("New to the largest 100 folders") {
                        Text("Sizes are current. These folders had no measurement in the previous sample.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(model.history.newlySampled.prefix(10), id: \.path) { folder in
                            HStack {
                                Text(model.listPath(folder.path)).lineLimit(1).truncationMode(.middle).help(folder.path)
                                Spacer()
                                Text(sizeLabel(folder.allocatedBytes)).monospacedDigit()
                            }
                        }
                    }
                }
                Section("Cleanup ledger") {
                    if model.entries.isEmpty {
                        Text("Moved items and their restore status appear here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(batches, id: \.id) { batch in
                        batchRow(batch)
                    }
                    if model.hasEarlierEntries {
                        Button("Load Earlier Items") { Task { await model.refreshEntries(older: true) } }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
        .task {
            await model.refreshHistory()
            if !model.fixture { localSnapshots = await TimeMachine.localSnapshots() }
        }
        .sheet(item: $confirmation) { request in
            EmptyTrashSheet(request: request) {
                confirmation = nil
                model.act(.empty(request))
            }
        }
    }

    private var capacityChart: some View {
        let samples = model.history.volumes
        let stride = max(1, samples.count / 450)
        let plotted = samples.enumerated().filter { $0.offset % stride == 0 || $0.offset == samples.count - 1 }
        return Chart(plotted.map(\.element), id: \.date) { sample in
            AreaMark(x: .value("Date", sample.date), y: .value("Free now", sample.free))
                .foregroundStyle(LinearGradient(colors: [HeftColor.accent.opacity(0.30), HeftColor.accent.opacity(0.02)],
                                                startPoint: .top, endPoint: .bottom))
            LineMark(x: .value("Date", sample.date), y: .value("Free now", sample.free))
                .foregroundStyle(HeftColor.accent)
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Int64.self) { Text(sizeLabel(UInt64(clamping: bytes))) }
                }
            }
        }
        .frame(height: 106)
        .padding(.vertical, 10)
        .accessibilityLabel("Strictly free volume space over time")
    }

    private var batches: [Batch] {
        let groups = Dictionary(grouping: model.entries, by: \.batch)
        var seen = Set<UUID>()
        return model.entries.compactMap {
            guard seen.insert($0.batch).inserted, let items = groups[$0.batch] else { return nil }
            return Batch(id: $0.batch, date: $0.date, items: items)
        }
    }

    private func batchRow(_ batch: Batch) -> some View {
        let available = batch.items.filter { $0.state == .trashed }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(batch.date.formatted(date: .abbreviated, time: .shortened)).fontWeight(.medium)
                    Text("\(batch.items.count) \(batch.items.count == 1 ? "item" : "items"), \(sizeLabel(totalBytes(batch.items.map(\.allocatedBytes)))) allocated")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !available.isEmpty {
                    Button("Undo") { model.act(.restore(available, alongside: false)) }
                    Menu {
                        Button("Restore Alongside") { model.act(.restore(available, alongside: true)) }
                        if available.contains(where: \.canEmpty) {
                            Button("Empty Trash…", role: .destructive) {
                                Task { confirmation = await model.previewEmpty(available) }
                            }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .disabled(model.changingFiles || model.scanning)
            DisclosureGroup("Items") {
                ForEach(batch.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(reviewPath(item.originalPath)).textSelection(.enabled)
                            Spacer()
                            Text(item.state == .trashed && item.requiresMoveRecovery == true
                                 ? "In Trash (restore only)" : item.state.label)
                                .foregroundStyle(.secondary).fixedSize()
                        }
                        if let path = item.trashPath,
                           [.moving, .returning, .restoring, .emptying].contains(item.state) {
                            Text("Last known Trash path")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(reviewPath(path)).font(.caption).textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .font(.callout)
        }
        .padding(.vertical, 6)
    }

    private struct Batch: Identifiable {
        let id: UUID
        let date: Date
        let items: [LedgerItem]
    }
}

struct EmptyTrashSheet: View {
    let request: EmptyTrashPreview
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.items.isEmpty ? "No items available to empty" : "Permanently empty these items?")
                .font(.title2.bold())
            if !request.items.isEmpty {
                Text("Heft will permanently remove the items listed under Ready to Empty. This action cannot be undone.")
                    .foregroundStyle(.secondary)
            }
            List {
                if !request.items.isEmpty {
                    Section("Ready to Empty") {
                        ForEach(request.items) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(reviewPath(item.originalPath)).textSelection(.enabled)
                                Text(reviewPath(item.trashPath)).font(.caption).foregroundStyle(.secondary)
                                Text("\(sizeLabel(item.snapshot.allocatedBytes)) allocated").foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 5)
                        }
                    }
                }
                if !request.skipped.isEmpty {
                    Section("Skipped") {
                        ForEach(request.skipped) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(reviewPath(item.path)).textSelection(.enabled)
                                Text(item.message).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 5)
                        }
                    }
                }
            }
            HStack {
                if !request.items.isEmpty {
                    Text("\(sizeLabel(totalBytes(request.items.map(\.snapshot.allocatedBytes)))) allocated")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(request.items.isEmpty ? "Close" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !request.items.isEmpty {
                    Button("Empty Selected Items", role: .destructive, action: onConfirm)
                        .buttonStyle(.borderedProminent).tint(.red)
                }
            }
        }
        .padding(22)
        .frame(width: 660, height: 355)
    }
}
