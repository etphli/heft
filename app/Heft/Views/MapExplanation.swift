import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

struct MapInspection: Identifiable, Sendable {
    let id = UUID()
    let node: NodeSummary
    let snapshot: HeftSnapshot
}

struct MapExplanation: View {
    let inspection: MapInspection
    let displayPath: String
    let disabledRules: [String]
    let ignoredPaths: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var reasons: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(inspection.node.name)
                .font(.title3.weight(.semibold))
            Text(displayPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("\(sizeLabel(inspection.node.allocatedBytes)) allocated in this scan")
                .foregroundStyle(.secondary)
            Divider()
            if let status = inspection.node.scanStatusText {
                Label(status, systemImage: "exclamationmark.circle")
                    .foregroundStyle(HeftColor.caution)
            } else if let reasons {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(reasons.enumerated()), id: \.offset) { _, reason in
                            Text(reason).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            } else {
                ProgressView("Checking cleanup rules…")
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 460)
        .task(id: [disabledRules, ignoredPaths]) { await explain() }
    }

    private func explain() async {
        guard inspection.node.scanStatusText == nil else { return }
        reasons = nil
        let snapshot = inspection.snapshot
        let nodeID = inspection.node.id
        let disabledRules = disabledRules
        let ignoredPaths = ignoredPaths
        do {
            let explanation = try await Task.detached(priority: .userInitiated) {
                try snapshot.explainNode(id: nodeID, disabledRules: disabledRules, ignoredPaths: ignoredPaths)
            }.value
            try Task.checkCancellation()
            reasons = explanation.reasons
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { reasons = [error.localizedDescription] }
        }
    }
}
