import AppKit
import SwiftUI

// MARK: - View models

package struct SettingsMemoryItem: Sendable, Equatable, Identifiable {
    package enum Scope: String, Sendable, Equatable, CaseIterable, Identifiable {
        case rule, preference, fact, project
        package var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var tint: Color {
            switch self {
            case .rule: .orange
            case .preference: .purple
            case .fact: .teal
            case .project: .blue
            }
        }
    }

    package var id: String
    package var scope: Scope
    package var key: String
    package var value: String

    package init(id: String = UUID().uuidString, scope: Scope, key: String, value: String) {
        self.id = id
        self.scope = scope
        self.key = key
        self.value = value
    }
}

package struct SettingsSkillItem: Sendable, Equatable, Identifiable {
    package var id: String
    package var name: String
    package var summary: String
    package var successCount: Int
    package var failureCount: Int

    package init(id: String, name: String, summary: String = "", successCount: Int = 0, failureCount: Int = 0) {
        self.id = id
        self.name = name
        self.summary = summary
        self.successCount = successCount
        self.failureCount = failureCount
    }
}

package enum MemorySkillsToggle: String, Sendable, Equatable, CaseIterable {
    case ambientTimeline, readOnlyNativeTools, autoSkillDistillation
}

/// Persistence lives with the host; the view only reports intent.
package struct MemorySkillsSettingsCallbacks: Sendable {
    package var onAddInstruction: @MainActor @Sendable (SettingsMemoryItem) -> Void
    package var onDeleteInstruction: @MainActor @Sendable (String) -> Void
    package var onDeleteSkill: @MainActor @Sendable (String) -> Void
    package var onResetAll: @MainActor @Sendable () -> Void
    package var onResetAllAsync: (@MainActor @Sendable () async throws -> Void)?
    package var onToggleChanged: @MainActor @Sendable (MemorySkillsToggle, Bool) -> Void

    package init(onAddInstruction: @escaping @MainActor @Sendable (SettingsMemoryItem) -> Void = { _ in },
                 onDeleteInstruction: @escaping @MainActor @Sendable (String) -> Void = { _ in },
                 onDeleteSkill: @escaping @MainActor @Sendable (String) -> Void = { _ in },
                 onResetAll: @escaping @MainActor @Sendable () -> Void = {},
                 onResetAllAsync: (@MainActor @Sendable () async throws -> Void)? = nil,
                 onToggleChanged: @escaping @MainActor @Sendable (MemorySkillsToggle, Bool) -> Void = { _, _ in }) {
        self.onAddInstruction = onAddInstruction
        self.onDeleteInstruction = onDeleteInstruction
        self.onDeleteSkill = onDeleteSkill
        self.onResetAll = onResetAll
        self.onResetAllAsync = onResetAllAsync
        self.onToggleChanged = onToggleChanged
    }
}

@MainActor
package final class MemorySkillsViewModel: ObservableObject {
    @Published package private(set) var instructions: [SettingsMemoryItem]
    @Published package private(set) var learnedSkills: [SettingsSkillItem]
    @Published package private(set) var ambientTimelineEnabled: Bool
    @Published package private(set) var readOnlyNativeToolsEnabled: Bool
    @Published package private(set) var autoSkillDistillationEnabled: Bool
    @Published package var builtInSkillCount: Int
    @Published package var draftScope: SettingsMemoryItem.Scope = .rule
    @Published package var draftKey = ""
    @Published package var draftValue = ""
    @Published package private(set) var statusMessage: String?
    @Published package private(set) var resetting = false
    package var callbacks: MemorySkillsSettingsCallbacks

    package init(instructions: [SettingsMemoryItem] = [], learnedSkills: [SettingsSkillItem] = [],
                 builtInSkillCount: Int = 20, ambientTimelineEnabled: Bool = false,
                 readOnlyNativeToolsEnabled: Bool = true, autoSkillDistillationEnabled: Bool = true,
                 callbacks: MemorySkillsSettingsCallbacks = .init()) {
        self.instructions = instructions
        self.learnedSkills = learnedSkills
        self.builtInSkillCount = builtInSkillCount
        self.ambientTimelineEnabled = ambientTimelineEnabled
        self.readOnlyNativeToolsEnabled = readOnlyNativeToolsEnabled
        self.autoSkillDistillationEnabled = autoSkillDistillationEnabled
        self.callbacks = callbacks
    }

    package var canAddDraft: Bool { Self.clean(draftKey) != nil && Self.clean(draftValue) != nil }

    /// Replaces displayed state from the host store without echoing callbacks.
    package func replaceContents(instructions: [SettingsMemoryItem]? = nil, learnedSkills: [SettingsSkillItem]? = nil,
                                 toggles: [MemorySkillsToggle: Bool] = [:]) {
        if let instructions { self.instructions = instructions }
        if let learnedSkills { self.learnedSkills = learnedSkills }
        for (toggle, value) in toggles { store(toggle, value) }
    }

    @discardableResult
    package func addDraft() -> SettingsMemoryItem? {
        let item = addInstruction(scope: draftScope, key: draftKey, value: draftValue)
        if item != nil {
            draftKey = ""
            draftValue = ""
        }
        return item
    }

    @discardableResult
    package func addInstruction(scope: SettingsMemoryItem.Scope, key: String, value: String) -> SettingsMemoryItem? {
        guard let key = Self.clean(key), let value = Self.clean(value) else {
            statusMessage = "Enter both a name and a value."
            return nil
        }
        let item = SettingsMemoryItem(id: key, scope: scope, key: key, value: value)
        if let index = instructions.firstIndex(where: { $0.scope == scope && $0.key.caseInsensitiveCompare(key) == .orderedSame }) {
            let replaced = instructions[index]
            instructions.remove(at: index)
            callbacks.onDeleteInstruction(replaced.id)
        }
        instructions.append(item)
        statusMessage = nil
        callbacks.onAddInstruction(item)
        return item
    }

    package func deleteInstruction(id: String) {
        guard let index = instructions.firstIndex(where: { $0.id == id }) else { return }
        instructions.remove(at: index)
        callbacks.onDeleteInstruction(id)
    }

    package func deleteSkill(id: String) {
        guard let index = learnedSkills.firstIndex(where: { $0.id == id }) else { return }
        learnedSkills.remove(at: index)
        callbacks.onDeleteSkill(id)
    }

    package func resetAll() {
        guard !resetting else { return }
        if let asyncReset = callbacks.onResetAllAsync {
            resetting = true
            statusMessage = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.resetting = false }
                do {
                    try await asyncReset()
                    self.instructions.removeAll()
                    self.learnedSkills.removeAll()
                    self.draftKey = ""
                    self.draftValue = ""
                    self.statusMessage = "Memory and learned skills cleared ✓"
                } catch {
                    self.statusMessage = error.localizedDescription
                }
            }
            return
        }
        instructions.removeAll()
        learnedSkills.removeAll()
        draftKey = ""
        draftValue = ""
        statusMessage = "Memory and learned skills cleared ✓"
        callbacks.onResetAll()
    }

    package func value(of toggle: MemorySkillsToggle) -> Bool {
        switch toggle {
        case .ambientTimeline: ambientTimelineEnabled
        case .readOnlyNativeTools: readOnlyNativeToolsEnabled
        case .autoSkillDistillation: autoSkillDistillationEnabled
        }
    }

    package func setToggle(_ toggle: MemorySkillsToggle, _ enabled: Bool) {
        guard value(of: toggle) != enabled else { return }
        store(toggle, enabled)
        callbacks.onToggleChanged(toggle, enabled)
    }

    func binding(_ toggle: MemorySkillsToggle) -> Binding<Bool> {
        Binding(get: { [weak self] in self?.value(of: toggle) ?? false },
                set: { [weak self] in self?.setToggle(toggle, $0) })
    }

    private func store(_ toggle: MemorySkillsToggle, _ enabled: Bool) {
        switch toggle {
        case .ambientTimeline: ambientTimelineEnabled = enabled
        case .readOnlyNativeTools: readOnlyNativeToolsEnabled = enabled
        case .autoSkillDistillation: autoSkillDistillationEnabled = enabled
        }
    }

    private static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - View

package struct MemorySkillsSettingsView: View {
    @ObservedObject package var viewModel: MemorySkillsViewModel
    @State private var confirmingReset = false

    package init(viewModel: MemorySkillsViewModel) {
        self.viewModel = viewModel
    }

    package static func makeHostingController(viewModel: MemorySkillsViewModel) -> NSViewController {
        let host = NSHostingController(rootView: MemorySkillsSettingsView(viewModel: viewModel))
        host.sizingOptions = []
        host.preferredContentSize = CGSize(width: 568, height: 560)
        return host
    }

    package var body: some View {
        Form {
            instructionsSection
            togglesSection
            skillsSection
            dangerSection
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset all memory and learned skills?", isPresented: $confirmingReset) {
            Button("Reset Everything", role: .destructive) { viewModel.resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Standing instructions and learned playbooks will be removed. Built-in skills and settings stay.")
        }
    }

    private var instructionsSection: some View {
        Section {
            if viewModel.instructions.isEmpty {
                Text("No standing instructions yet.").foregroundStyle(.secondary)
            }
            ForEach(viewModel.instructions) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ScopeBadge(scope: item.scope)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.key).fontWeight(.medium)
                        Text(item.value).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    DeleteButton(label: "Delete \(item.key)") { viewModel.deleteInstruction(id: item.id) }
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                Picker("Scope", selection: $viewModel.draftScope) {
                    ForEach(SettingsMemoryItem.Scope.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                TextField("Name", text: $viewModel.draftKey)
                    .frame(maxWidth: 130)
                TextField("Value", text: $viewModel.draftValue)
                    .onSubmit { viewModel.addDraft() }
                Button("Add") { viewModel.addDraft() }
                    .disabled(!viewModel.canAddDraft)
                    .keyboardShortcut(.defaultAction)
            }
            .textFieldStyle(.roundedBorder)
            if let message = viewModel.statusMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text("Standing instructions")
        } footer: {
            Text("Rules, preferences, facts and project notes accompany every task. Leave out passwords and private keys.")
        }
    }

    private var togglesSection: some View {
        Section("Ambient context & native tools") {
            ToggleRow(title: "Ambient timeline", detail: "Watch desktop context passively in RAM — pauses on passwords",
                      symbol: "eye", isOn: viewModel.binding(.ambientTimeline))
            ToggleRow(title: "Read-only native tools", detail: "Allow fast read-only file, tab & git inspection",
                      symbol: "doc.text.magnifyingglass", isOn: viewModel.binding(.readOnlyNativeTools))
            ToggleRow(title: "Skill distillation", detail: "Automatically save learned playbooks after complex tasks",
                      symbol: "sparkles", isOn: viewModel.binding(.autoSkillDistillation))
        }
    }

    private var skillsSection: some View {
        Section {
            LabeledContent("Built-in skills") {
                Text("\(viewModel.builtInSkillCount)").monospacedDigit().foregroundStyle(.secondary)
            }
            if viewModel.learnedSkills.isEmpty {
                Text("No learned playbooks yet.").foregroundStyle(.secondary)
            }
            ForEach(viewModel.learnedSkills) { skill in
                HStack(spacing: 10) {
                    Image(systemName: "book.pages").foregroundStyle(Color.accentColor).frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skill.name).fontWeight(.medium)
                        if !skill.summary.isEmpty {
                            Text(skill.summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    CountPill(symbol: "checkmark", count: skill.successCount, tint: .green, label: "successes")
                    CountPill(symbol: "xmark", count: skill.failureCount, tint: .orange, label: "failures")
                    DeleteButton(label: "Delete \(skill.name)") { viewModel.deleteSkill(id: skill.id) }
                }
            }
        } header: {
            Text("Learned skills & playbooks")
        }
    }

    private var dangerSection: some View {
        Section("Danger zone") {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reset all memory")
                    Text("Removes standing instructions and every learned playbook.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset All Memory & Learned Skills", role: .destructive) { confirmingReset = true }
                    .tint(.red)
                    .disabled(viewModel.resetting)
            }
        }
    }
}

private struct ScopeBadge: View {
    let scope: SettingsMemoryItem.Scope

    var body: some View {
        Text(scope.rawValue)
            .font(.caption.weight(.semibold))
            .foregroundStyle(scope.tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(scope.tint.opacity(0.14), in: Capsule())
            .frame(width: 84, alignment: .leading)
            .accessibilityLabel("\(scope.title) scope")
    }
}

private struct CountPill: View {
    let symbol: String
    let count: Int
    let tint: Color
    let label: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).imageScale(.small)
            Text("\(count)").monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(count > 0 ? tint : .secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background((count > 0 ? tint : .secondary).opacity(0.13), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) \(label)")
    }
}

private struct DeleteButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Delete")
        .accessibilityLabel(label)
    }
}

private struct ToggleRow: View {
    let title: String
    let detail: String
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
    }
}
