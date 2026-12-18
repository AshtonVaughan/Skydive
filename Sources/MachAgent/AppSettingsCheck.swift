import Foundation
import MachCore

/// No user preferences, Keychain credentials or network requests are touched.
@MainActor
func checkAppSettings() throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let file = folder.appending(path: "settings.json")
    defer { try? manager.removeItem(at: folder) }
    let store = AppSettingsStore(file: file)
    guard store.settings.mode == .collaborate, store.settings.modelSpeed == .fast, store.settings.cursorSpeed == .balanced,
          !store.settings.keepFocus, store.settings.localOnly, store.settings.provider == .localMLX,
          store.settings.customInstructions.isEmpty,
          store.saveError == nil else { throw AgentError("Incorrect desktop settings defaults.") }

    let instructions = "Prefer “Quarterly” filenames.\nUse metric units."
    store.settings.mode = .observe
    store.settings.modelSpeed = .deep
    store.settings.cursorSpeed = .deliberate
    store.settings.keepFocus = true
    store.settings.localOnly = false
    store.settings.customInstructions = instructions
    let reloaded = AppSettingsStore(file: file)
    let permissions = try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
    guard store.saveError == nil, reloaded.saveError == nil, reloaded.settings == store.settings,
          !reloaded.settings.localOnly, reloaded.settings.provider == .localMLX,
          permissions?.intValue == 0o600, let stored, Set(stored.keys) == [
              "mode", "modelSpeed", "cursorSpeed", "keepFocus", "localOnly", "customInstructions",
              "ambientTimelineEnabled", "readOnlyNativeToolsEnabled", "autoSkillDistillationEnabled"
          ], try manager.contentsOfDirectory(atPath: folder.path) == ["settings.json"] else {
        throw AgentError("Settings failed to round-trip privately.")
    }

    store.settings.provider = .deepseek
    let reloadedRemote = AppSettingsStore(file: file)
    guard reloadedRemote.saveError == nil, reloadedRemote.settings.provider == .deepseek,
          !reloadedRemote.settings.localOnly else {
        throw AgentError("Non-default provider failed to round-trip.")
    }

    let context = StructuredDesktopContext(objective: "Save the draft", application: "Fixture",
                                          window: "Editor", observationId: "test", visibleElements: [])
    for planning in [false, true] {
        func messages(_ preferences: String) throws -> [[String: String]] {
            let data = try DeepSeekCloudBrain.requestBody(prompt: context.objective, context: context, crop: nil,
                model: planning ? .thinking : .flash, stateJSON: planning ? "{}" : nil, customInstructions: preferences)
            guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = body["messages"] as? [[String: String]], result.count == 2,
                  result[0]["role"] == "system", result[1]["role"] == "user" else {
                throw AgentError("Expected separate system and user messages.")
            }
            return result
        }
        let plain = try messages("")
        let customized = try messages(reloaded.settings.customInstructions)
        guard let base = plain[0]["content"], let system = customized[0]["content"],
              system.hasPrefix(base), system.contains(instructions), plain[1] == customized[1],
              try messages(" \n ") == plain else { throw AgentError("Custom instructions were misplaced or dropped.") }
    }

    try Data(#"{"localOnly":false}"#.utf8).write(to: file)
    let partialFalse = AppSettingsStore(file: file)
    guard !partialFalse.settings.localOnly, partialFalse.settings.mode == .collaborate,
          partialFalse.settings.provider == .localMLX, partialFalse.saveError == nil else {
        throw AgentError("Explicit localOnly=false was not preserved on decode.")
    }
    try Data(#"{"mode":"Control"}"#.utf8).write(to: file)
    let partialDefault = AppSettingsStore(file: file)
    guard partialDefault.settings.localOnly, partialDefault.settings.mode == .control,
          partialDefault.settings.provider == .localMLX, partialDefault.saveError == nil else {
        throw AgentError("Missing preferences erased default local-only settings.")
    }
    let invalid = Data("invalid".utf8)
    try invalid.write(to: file)
    let damaged = AppSettingsStore(file: file)
    guard damaged.saveError != nil, damaged.settings.localOnly, damaged.settings.mode == .teach,
          try Data(contentsOf: file) == invalid else { throw AgentError("Invalid settings enabled live control.") }
    print("App settings passed for private persistence, defaults, recovery and custom routing and planning instructions.")
}
