import Foundation

/// Supported model providers for local and BYOK inference routing.
/// Default is Local MLX (`mlx-community/Qwen3.5-9B-4bit`, `http://127.0.0.1:4791/v1`).
package enum ModelProviderID: String, CaseIterable, Codable, Sendable {
    case localMLX
    case deepseek
    case openrouter
    case openai
    case anthropic
    case ollama
    case custom

    /// Returns `true` when this provider resolves to a local loopback endpoint
    /// (`127.0.0.1`, `localhost`, or `::1`) for `.localMLX`, `.ollama`, or `.custom`.
    package func isLocalLoopback(customBaseURL: String = "") -> Bool {
        switch self {
        case .localMLX, .ollama, .custom:
            guard let url = ProviderRegistry.resolvedBaseURL(for: self, customBaseURL: customBaseURL) else {
                return false
            }
            return ProviderRegistry.isLoopbackURL(url)
        case .deepseek, .openrouter, .openai, .anthropic:
            return false
        }
    }
}

/// Wire protocol family used when serializing chat/vision requests.
package enum ProviderWireFormat: String, Codable, Sendable {
    case openAICompatible
    case anthropic
}

/// Speech recognition backend selection for independent role routing.
package enum SpeechBackend: String, CaseIterable, Codable, Sendable {
    case nativeOnDevice
    case whisperLocal
}

/// Static configuration and privacy metadata for a model provider.
package struct ProviderPreset: Equatable, Codable, Sendable {
    package let id: ModelProviderID
    package let displayName: String
    package let defaultBaseURL: String
    package let defaultFastModel: String
    package let defaultDeepModel: String
    package let requiresAPIKey: Bool
    package let privacyDisclosure: String
    package let wireFormat: ProviderWireFormat
    package let keychainAccount: String
    package let environmentVariable: String

    package init(
        id: ModelProviderID,
        displayName: String,
        defaultBaseURL: String,
        defaultFastModel: String,
        defaultDeepModel: String,
        requiresAPIKey: Bool,
        privacyDisclosure: String,
        wireFormat: ProviderWireFormat,
        keychainAccount: String,
        environmentVariable: String
    ) {
        self.id = id
        self.displayName = displayName
        self.defaultBaseURL = defaultBaseURL
        self.defaultFastModel = defaultFastModel
        self.defaultDeepModel = defaultDeepModel
        self.requiresAPIKey = requiresAPIKey
        self.privacyDisclosure = privacyDisclosure
        self.wireFormat = wireFormat
        self.keychainAccount = keychainAccount
        self.environmentVariable = environmentVariable
    }
}

/// Independent provider/backend routing by functional role.
package struct ModelRoleRouting: Equatable, Codable, Sendable {
    package var plannerProvider: ModelProviderID
    package var groundingMode: GroundingMode
    package var speechBackend: SpeechBackend

    package static let `default` = ModelRoleRouting()

    package init(
        plannerProvider: ModelProviderID = ProviderRegistry.defaultProvider,
        groundingMode: GroundingMode = .defaultMode,
        speechBackend: SpeechBackend = .nativeOnDevice
    ) {
        self.plannerProvider = plannerProvider
        self.groundingMode = groundingMode
        self.speechBackend = speechBackend
    }
}

/// Registry of built-in local and BYOK model provider presets and resolution helpers.
package enum ProviderRegistry {
    package static let defaultProvider: ModelProviderID = .localMLX

    package static let allPresets: [ProviderPreset] = ModelProviderID.allCases.map(preset(for:))

    package static func preset(for id: ModelProviderID) -> ProviderPreset {
        switch id {
        case .localMLX:
            return ProviderPreset(
                id: .localMLX,
                displayName: "Local MLX (Apple Silicon)",
                defaultBaseURL: "http://127.0.0.1:4791/v1",
                defaultFastModel: "mlx-community/Qwen3.5-9B-4bit",
                defaultDeepModel: "mlx-community/Qwen3.5-9B-4bit",
                requiresAPIKey: false,
                privacyDisclosure: "Runs 100% locally on your Apple Silicon GPU via MLX (127.0.0.1:4791). Zero bytes leave your Mac.",
                wireFormat: .openAICompatible,
                keychainAccount: "LOCAL_MLX_API_KEY",
                environmentVariable: "SLIPSTREAM_LOCAL_MLX_KEY"
            )
        case .deepseek:
            return ProviderPreset(
                id: .deepseek,
                displayName: "DeepSeek",
                defaultBaseURL: "https://api.deepseek.com/v1",
                defaultFastModel: "deepseek-flash",
                defaultDeepModel: "deepseek-flash",
                requiresAPIKey: true,
                privacyDisclosure: "Sends screen snapshots and desktop context directly to api.deepseek.com using your own API key.",
                wireFormat: .openAICompatible,
                keychainAccount: DeepSeekKeychain.account,
                environmentVariable: "DEEPSEEK_API_KEY"
            )
        case .openrouter:
            return ProviderPreset(
                id: .openrouter,
                displayName: "OpenRouter",
                defaultBaseURL: "https://openrouter.ai/api/v1",
                defaultFastModel: "deepseek/deepseek-flash",
                defaultDeepModel: "deepseek/deepseek-flash",
                requiresAPIKey: true,
                privacyDisclosure: "Routes screen snapshots and desktop context through openrouter.ai using your own API key.",
                wireFormat: .openAICompatible,
                keychainAccount: "OPENROUTER_API_KEY",
                environmentVariable: "OPENROUTER_API_KEY"
            )
        case .openai:
            return ProviderPreset(
                id: .openai,
                displayName: "OpenAI",
                defaultBaseURL: "https://api.openai.com/v1",
                defaultFastModel: "gpt-4.1-mini",
                defaultDeepModel: "gpt-4.1",
                requiresAPIKey: true,
                privacyDisclosure: "Sends screen snapshots and desktop context directly to api.openai.com using your own API key.",
                wireFormat: .openAICompatible,
                keychainAccount: "OPENAI_API_KEY",
                environmentVariable: "OPENAI_API_KEY"
            )
        case .anthropic:
            return ProviderPreset(
                id: .anthropic,
                displayName: "Anthropic",
                defaultBaseURL: "https://api.anthropic.com/v1",
                defaultFastModel: "claude-haiku-4-5-20251001",
                defaultDeepModel: "claude-sonnet-4-5-20250929",
                requiresAPIKey: true,
                privacyDisclosure: "Sends screen snapshots and desktop context directly to api.anthropic.com using your own API key.",
                wireFormat: .anthropic,
                keychainAccount: "ANTHROPIC_API_KEY",
                environmentVariable: "ANTHROPIC_API_KEY"
            )
        case .ollama:
            return ProviderPreset(
                id: .ollama,
                displayName: "Ollama (Local)",
                defaultBaseURL: "http://127.0.0.1:11434/v1",
                defaultFastModel: "qwen3.5:9b",
                defaultDeepModel: "qwen3.5:9b",
                requiresAPIKey: false,
                privacyDisclosure: "Runs locally on your Mac via Ollama (127.0.0.1). No screen data leaves this device.",
                wireFormat: .openAICompatible,
                keychainAccount: "OLLAMA_API_KEY",
                environmentVariable: "OLLAMA_API_KEY"
            )
        case .custom:
            return ProviderPreset(
                id: .custom,
                displayName: "Custom",
                defaultBaseURL: "",
                defaultFastModel: "",
                defaultDeepModel: "",
                requiresAPIKey: false,
                privacyDisclosure: "Sends screen snapshots and desktop context to your configured OpenAI-compatible endpoint.",
                wireFormat: .openAICompatible,
                keychainAccount: "CUSTOM_API_KEY",
                environmentVariable: "CUSTOM_API_KEY"
            )
        }
    }

    /// Returns `true` strictly for http/https URLs targeting local loopback interfaces
    /// (`127.0.0.1`, `localhost`, or `::1`).
    package static func isLoopbackURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// Resolves the base URL for `id`, applying `customBaseURL` override when non-empty.
    package static func resolvedBaseURL(for id: ModelProviderID, customBaseURL: String = "") -> URL? {
        let trimmed = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? preset(for: id).defaultBaseURL : trimmed
        guard !raw.isEmpty, let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }

    /// Resolves the chat completions (or messages) endpoint URL for `id`.
    package static func resolvedEndpoint(for id: ModelProviderID, customBaseURL: String = "") -> URL? {
        guard let base = resolvedBaseURL(for: id, customBaseURL: customBaseURL) else { return nil }
        let suffix: String
        switch preset(for: id).wireFormat {
        case .openAICompatible:
            suffix = "chat/completions"
        case .anthropic:
            suffix = "messages"
        }
        if base.path.hasSuffix("/" + suffix) {
            return base
        }
        return base.appending(path: suffix)
    }

    /// Resolves the active model identifier for `id` and `speed`, honoring a custom override.
    package static func resolvedModel(
        for id: ModelProviderID,
        speed: ModelSpeed,
        customModelName: String = ""
    ) -> String {
        let trimmed = customModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let info = preset(for: id)
        switch speed {
        case .fast: return info.defaultFastModel
        case .deep: return info.defaultDeepModel
        }
    }
}
