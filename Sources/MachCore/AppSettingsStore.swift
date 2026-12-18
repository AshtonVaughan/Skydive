import Combine
import Darwin
import Foundation

package enum OperatingMode: String, CaseIterable, Codable, Sendable {
    case control = "Control"
    case collaborate = "Collaborate"
    case teach = "Teach"
    case observe = "Observe"
    case execute = "Execute"
    /// Work-in-Background AX mode: executes accessibility actions without stealing the user's cursor.
    case background = "Background"
}

package enum ModelSpeed: String, CaseIterable, Codable, Sendable {
    case fast = "Fast"
    case deep = "Deep"
}

/// These are the only settings written to disk. Credentials live in Keychain.
package struct AppSettings: Codable, Equatable, Sendable {
    package var mode = OperatingMode.collaborate
    package var modelSpeed = ModelSpeed.fast
    package var cursorSpeed = CursorSpeed.balanced
    package var localOnly = true
    package var keepFocus = false
    package var customInstructions = ""
    package var ambientTimelineEnabled = true
    package var readOnlyNativeToolsEnabled = true
    package var autoSkillDistillationEnabled = true
    package var voiceRepliesEnabled = true
    package var provider: ModelProviderID = .localMLX
    package var customBaseURL: String = ""
    package var customModelName: String = ""
    package var completedOnboarding: Bool = false
    package var adaptiveVoiceEndpointing: Bool = true

    private enum CodingKeys: String, CodingKey {
        case mode
        case modelSpeed
        case cursorSpeed
        case localOnly
        case keepFocus
        case customInstructions
        case ambientTimelineEnabled
        case readOnlyNativeToolsEnabled
        case autoSkillDistillationEnabled
        case voiceRepliesEnabled
        case provider
        case customBaseURL
        case customModelName
        case completedOnboarding
        case adaptiveVoiceEndpointing
    }

    package init() {}

    /// Preserve existing preferences when new settings are introduced.
    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decodeIfPresent(OperatingMode.self, forKey: .mode) ?? mode
        modelSpeed = try values.decodeIfPresent(ModelSpeed.self, forKey: .modelSpeed) ?? modelSpeed
        cursorSpeed = try values.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed) ?? cursorSpeed
        keepFocus = try values.decodeIfPresent(Bool.self, forKey: .keepFocus) ?? keepFocus
        localOnly = try values.decodeIfPresent(Bool.self, forKey: .localOnly) ?? localOnly
        customInstructions = try values.decodeIfPresent(String.self, forKey: .customInstructions) ?? customInstructions
        ambientTimelineEnabled = try values.decodeIfPresent(Bool.self, forKey: .ambientTimelineEnabled) ?? ambientTimelineEnabled
        readOnlyNativeToolsEnabled = try values.decodeIfPresent(Bool.self, forKey: .readOnlyNativeToolsEnabled) ?? readOnlyNativeToolsEnabled
        autoSkillDistillationEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoSkillDistillationEnabled) ?? autoSkillDistillationEnabled
        voiceRepliesEnabled = try values.decodeIfPresent(Bool.self, forKey: .voiceRepliesEnabled) ?? voiceRepliesEnabled
        provider = try values.decodeIfPresent(ModelProviderID.self, forKey: .provider) ?? provider
        customBaseURL = try values.decodeIfPresent(String.self, forKey: .customBaseURL) ?? customBaseURL
        customModelName = try values.decodeIfPresent(String.self, forKey: .customModelName) ?? customModelName
        completedOnboarding = try values.decodeIfPresent(Bool.self, forKey: .completedOnboarding) ?? completedOnboarding
        adaptiveVoiceEndpointing = try values.decodeIfPresent(Bool.self, forKey: .adaptiveVoiceEndpointing) ?? adaptiveVoiceEndpointing
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(modelSpeed, forKey: .modelSpeed)
        try container.encode(cursorSpeed, forKey: .cursorSpeed)
        try container.encode(localOnly, forKey: .localOnly)
        try container.encode(keepFocus, forKey: .keepFocus)
        try container.encode(customInstructions, forKey: .customInstructions)
        try container.encode(ambientTimelineEnabled, forKey: .ambientTimelineEnabled)
        try container.encode(readOnlyNativeToolsEnabled, forKey: .readOnlyNativeToolsEnabled)
        try container.encode(autoSkillDistillationEnabled, forKey: .autoSkillDistillationEnabled)
        if !voiceRepliesEnabled {
            try container.encode(voiceRepliesEnabled, forKey: .voiceRepliesEnabled)
        }
        if provider != ProviderRegistry.defaultProvider {
            try container.encode(provider, forKey: .provider)
        }
        if !customBaseURL.isEmpty {
            try container.encode(customBaseURL, forKey: .customBaseURL)
        }
        if !customModelName.isEmpty {
            try container.encode(customModelName, forKey: .customModelName)
        }
        if completedOnboarding {
            try container.encode(completedOnboarding, forKey: .completedOnboarding)
        }
        if !adaptiveVoiceEndpointing {
            try container.encode(adaptiveVoiceEndpointing, forKey: .adaptiveVoiceEndpointing)
        }
    }
}

/// One source of truth for menu commands, SwiftUI bindings, and the next run.
/// Commit small edits immediately so quitting never loses a pending setting.
@MainActor
package final class AppSettingsStore: ObservableObject {
    nonisolated package static var defaultSettingsURL: URL {
        URL.applicationSupportDirectory.appending(path: "Slipstream/settings.json")
    }

    nonisolated package static var legacySkydiveSettingsURL: URL {
        URL.applicationSupportDirectory.appending(path: "Skydive/settings.json")
    }

    @Published package var settings: AppSettings {
        didSet {
            guard oldValue != settings else { return }
            do {
                try file.save(settings)
                saveError = nil
            } catch {
                saveError = "Couldn’t save settings. Changes apply only until Slipstream quits."
            }
        }
    }
    @Published package private(set) var saveError: String?
    private let file: SettingsFile

    package init(file url: URL = AppSettingsStore.defaultSettingsURL, legacyFallback: URL? = nil) {
        let file = SettingsFile(url: url)
        self.file = file
        let fallbackURL = legacyFallback ?? (url == Self.defaultSettingsURL ? Self.legacySkydiveSettingsURL : nil)
        do {
            if let existing = try file.read() {
                settings = existing
            } else if let fallbackURL,
                      FileManager.default.fileExists(atPath: fallbackURL.path),
                      let migrated = try SettingsFile(url: fallbackURL).read() {
                settings = migrated
            } else {
                settings = AppSettings()
            }
        } catch {
            // A damaged preference file must never silently re-enable cloud
            // inference or input. Leave it intact until a preference changes.
            var fallback = AppSettings()
            fallback.localOnly = true
            fallback.mode = .teach
            settings = fallback
            saveError = "Couldn’t read settings. Using Teach and Local-Only until you change a setting."
        }
    }
}

private struct SettingsFile {
    let url: URL

    private func withDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(descriptor) }
        return try body(descriptor)
    }

    func read() throws -> AppSettings? {
        try withDirectory { directory in
            let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd == -1 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 || fchmod(fd, 0o600) == 0 else {
                throw CocoaError(.fileReadNoPermission)
            }
            return try JSONDecoder().decode(AppSettings.self, from: file.readToEnd() ?? Data())
        }
    }

    /// A sibling opened exclusively with 0600 keeps custom instructions
    /// private throughout the write. Rename commits the complete JSON at once.
    func save(_ settings: AppSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        try withDirectory { directory in
            let temporary = ".settings-\(UUID().uuidString)"
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { unlinkat(directory, temporary, 0) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try file.write(contentsOf: data)
            try file.close()
            guard renameat(directory, temporary, directory, url.lastPathComponent) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
