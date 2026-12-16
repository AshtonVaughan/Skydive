import Foundation

/// One observable milestone of a goal, e.g. "Save report to Desktop".
package struct ChecklistMilestone: Codable, Sendable, Equatable, Identifiable {
    package enum Status: String, Codable, Sendable, Equatable {
        case pending, active, done, failed
    }

    package let id: String
    package var title: String
    package var status: Status
    /// Observed proof for `.done`, or the failure reason for `.failed`.
    package var evidence: String?
    package var updatedAt: Date

    package init(id: String, title: String, status: Status = .pending, evidence: String? = nil, updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.status = status
        self.evidence = evidence
        self.updatedAt = updatedAt
    }
}

/// A checklist the planner keeps current while it works. Seeded from the
/// objective's clauses, then edited with `apply(op:id:text:)` as the plan evolves.
package struct LivingChecklist: Codable, Sendable {
    package let objective: String
    package private(set) var milestones: [ChecklistMilestone]
    /// True once the planner added or revised a milestone itself, rather than
    /// relying only on the clauses seeded from the objective.
    package private(set) var plannerEdited: Bool = false

    package init(objective: String, initialClauses: [String] = []) {
        self.objective = objective
        let now = Date()
        var seen = Set<String>()
        var seeded: [ChecklistMilestone] = []
        for clause in initialClauses {
            let title = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, seen.insert(title.lowercased()).inserted else { continue }
            seeded.append(ChecklistMilestone(id: "c\(seeded.count + 1)", title: title, updatedAt: now))
        }
        milestones = seeded
    }

    /// Apply one planner edit. Ops are case-insensitive:
    /// - `add`: create (or retitle) milestone `id` with `text`.
    /// - `active`: mark `id` in progress; any other active milestone returns to pending.
    /// - `done`: mark `id` complete; `text` is the observed evidence.
    /// - `fail`: mark `id` failed; `text` is the reason.
    /// - `revise`: retitle `id` to `text`, keeping its status.
    /// `active` on an unknown `id` creates the milestone when `text` is given;
    /// `done`/`fail` on an unknown `id` are ignored.
    /// Unknown ops and empty ids are ignored.
    package mutating func apply(op: String, id: String, text: String?) {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let body = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = (body?.isEmpty ?? true) ? nil : body
        let now = Date()

        switch op.trimmingCharacters(in: .whitespaces).lowercased() {
        case "add":
            guard let title = note else { return }
            plannerEdited = true
            if let i = index(of: key) {
                milestones[i].title = title
                milestones[i].updatedAt = now
            } else {
                milestones.append(ChecklistMilestone(id: key, title: title, updatedAt: now))
            }
        case "revise":
            guard let title = note, let i = index(of: key) else { return }
            plannerEdited = true
            milestones[i].title = title
            milestones[i].updatedAt = now
        case "active":
            guard let i = ensure(key, title: note, now: now) else { return }
            for j in milestones.indices where j != i && milestones[j].status == .active {
                milestones[j].status = .pending
                milestones[j].updatedAt = now
            }
            milestones[i].status = .active
            milestones[i].updatedAt = now
        case "done":
            guard let i = index(of: key) else { return }
            milestones[i].status = .done
            if let note { milestones[i].evidence = note }
            milestones[i].updatedAt = now
        case "fail", "failed":
            guard let i = index(of: key) else { return }
            milestones[i].status = .failed
            if let note { milestones[i].evidence = note }
            milestones[i].updatedAt = now
        default:
            return
        }
    }

    /// Milestones not yet done: pending, active or failed.
    package var incompleteItems: [ChecklistMilestone] { milestones.filter { $0.status != .done } }
    package var completedCount: Int { milestones.count(where: { $0.status == .done }) }
    package var totalCount: Int { milestones.count }
    package var allComplete: Bool { !milestones.isEmpty && incompleteItems.isEmpty }

    /// E.g. `"2/4 · Save report to Desktop"`: progress plus the current focus.
    package var progressSummary: String {
        let focus: String
        if milestones.isEmpty {
            focus = objective
        } else if allComplete {
            focus = "All milestones done"
        } else {
            let current = milestones.first { $0.status == .active }
                ?? milestones.first { $0.status == .failed }
                ?? milestones.first { $0.status == .pending }
            focus = current?.title ?? objective
        }
        return "\(completedCount)/\(totalCount) · \(focus)"
    }

    /// Compact JSON with sorted keys for the planner's context window.
    /// Timestamps are omitted; they carry no planning signal.
    package func promptJSON() -> String {
        struct Item: Encodable {
            let id: String
            let title: String
            let status: String
            let evidence: String?
        }
        struct Payload: Encodable {
            let objective: String
            let progress: String
            let milestones: [Item]
        }
        let payload = Payload(objective: objective, progress: "\(completedCount)/\(totalCount)",
                              milestones: milestones.map {
                                  Item(id: $0.id, title: $0.title, status: $0.status.rawValue, evidence: $0.evidence)
                              })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Private

    private func index(of id: String) -> Int? { milestones.firstIndex { $0.id == id } }

    private mutating func ensure(_ id: String, title: String?, now: Date) -> Int? {
        if let i = index(of: id) { return i }
        guard let title else { return nil }
        plannerEdited = true
        milestones.append(ChecklistMilestone(id: id, title: title, updatedAt: now))
        return milestones.count - 1
    }
}
