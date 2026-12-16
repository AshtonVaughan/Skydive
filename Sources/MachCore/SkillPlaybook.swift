import Foundation

/// Reusable guidance. A match is a hint to verify against the current UI.
package struct SkillPlaybook: Codable, Sendable, Identifiable {
    package let id: String
    package let name: String
    package let category: String
    package let bundleIDs: [String]
    package let appNames: [String]
    package let intentKeywords: [String]
    package let windowTitlePatterns: [String]
    package let entrypoints: [String]
    package let recipes: [String]
    package let pitfalls: [String]
    package let verificationSignals: [String]
    package var successCount: Int
    package var failureCount: Int
    package var lastUsed: Date?
    package let isBuiltIn: Bool

    package init(id: String, name: String, category: String,
                 bundleIDs: [String] = [], appNames: [String] = [],
                 intentKeywords: [String] = [], windowTitlePatterns: [String] = [],
                 entrypoints: [String], recipes: [String], pitfalls: [String],
                 verificationSignals: [String], successCount: Int = 0, failureCount: Int = 0,
                 lastUsed: Date? = nil, isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.category = category
        self.bundleIDs = bundleIDs
        self.appNames = appNames
        self.intentKeywords = intentKeywords
        self.windowTitlePatterns = windowTitlePatterns
        self.entrypoints = entrypoints
        self.recipes = recipes
        self.pitfalls = pitfalls
        self.verificationSignals = verificationSignals
        self.successCount = successCount
        self.failureCount = failureCount
        self.lastUsed = lastUsed
        self.isBuiltIn = isBuiltIn
    }
}

package struct SkillMatch: Sendable {
    package let playbook: SkillPlaybook
    package let score: Double
    package let matchedSignals: [String]

    package init(playbook: SkillPlaybook, score: Double, matchedSignals: [String]) {
        self.playbook = playbook
        self.score = score
        self.matchedSignals = matchedSignals
    }
}
