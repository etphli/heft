import SwiftUI
#if !HEFT_FIXTURE
import HeftKit
#endif

struct RuleView: View {
    let model: HeftModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Cleanup rules").font(.system(size: 25, weight: .semibold))
                    if !model.rules.isEmpty {
                        let enabled = model.rules.filter { !model.disabledRules.contains($0.id) }.count
                        Text("\(enabled) of \(model.rules.count) enabled").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("New Rule from Folder…", action: scaffold)
                    .disabled(model.fixture || model.scanning || model.changingFiles)
            }
            .padding(.horizontal, 22).padding(.vertical, 12)
            Divider().overlay(HeftColor.rule)
            List {
                Section("Cleanup options") {
                    Toggle(isOn: Binding(get: { model.allowGenericBuilds }, set: model.setAllowGenericBuilds)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Allow unidentified build folders in cleanup")
                            Text("These folders require extra confirmation because their contents may be irreplaceable.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(model.scanning || model.changingFiles)
                }
                if let errors = model.snapshot?.ruleErrors, !errors.isEmpty {
                    Section("Rule validation") {
                        ForEach(Array(errors.enumerated()), id: \.offset) { _, error in
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(HeftColor.caution)
                        }
                    }
                }
                Section("Rules in the last scan") {
                    if model.rules.isEmpty {
                        Text("Scan your folders to load rules and match totals.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.rules, id: \.id) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rule.name).font(.body.weight(.medium))
                                Text("\(cleanupCategoryLabel(rule.category)) · \(rule.confidence.capitalized) confidence")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 3) {
                                if rule.matchCount > 0 {
                                    Text(sizeLabel(rule.allocatedBytes)).font(.system(.body, design: .monospaced))
                                    Text(rule.matchCount == 1 ? "1 match" : "\(rule.matchCount) matches")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text("No matches").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Toggle(rule.name, isOn: Binding(get: { !model.disabledRules.contains(rule.id) },
                                                           set: { model.setRule(rule.id, enabled: $0) }))
                                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                                .padding(.leading, 8)
                        }
                        .padding(.vertical, 4)
                        .disabled(model.scanning || model.changingFiles)
                    }
                }
                Section("Ignored paths") {
                    if model.ignoredPaths.isEmpty {
                        Text("Ignored folders appear here.").foregroundStyle(.secondary)
                    }
                    ForEach(model.ignoredPaths, id: \.self) { path in
                        HStack {
                            Text(reviewPath(path)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Remove") { model.setIgnore(path, ignored: false) }
                                .disabled(model.scanning || model.changingFiles)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }

    private func scaffold() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Use Folder"
        picker.begin { response in
            guard response == .OK, let folder = picker.url else { return }
            saveRule(for: folder.lastPathComponent)
        }
    }

    private func saveRule(for name: String) {
        guard !name.isEmpty, name != "/" else { return }
        let panel = NSSavePanel()
        let directory = model.worker.dataDirectory.appendingPathComponent("rules.d", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            model.error = error.localizedDescription
            return
        }
        panel.directoryURL = directory
        let id = "custom-" + UUID().uuidString.lowercased()
        panel.nameFieldStringValue = id + ".toml"
        panel.message = "Fill in the sentinel before enabling this draft rule."
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            let quoted = quoteTOML(name)
            let draft = """
                id = "\(id)"
                name = "Build output draft"
                category = "other"
                match.dir_name = \(quoted)
                match.parent_has = ["REPLACE_WITH_A_REAL_PROJECT_SENTINEL"]
                regenerable = false
                confidence = "low"
                rebuild_cost = "manual"
                rebuild_hint = ""
                requires_idle_days = 30
                protect_if_in_use = true
                git_scope = "project"
                """
            do { try draft.write(to: destination, atomically: true, encoding: .utf8) }
            catch { model.error = error.localizedDescription }
        }
    }

    private func quoteTOML(_ text: String) -> String {
        var escaped = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0...31, 127: escaped += String(format: "\\u%04X", scalar.value)
            case 34: escaped += "\\\""
            case 92: escaped += "\\\\"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped + "\""
    }
}
