import ApplicationServices
import CoreGraphics
import Foundation
import MachCore
import MachShared
import Synchronization

/// Offline deterministic self-test for all Phase A & Phase B upgrades:
/// adaptive voice endpointing, partial voice steering safety, temporal confirmation
/// guard, typed action safety policy & confirmation tickets, BYOK provider registry,
/// explicit AX dispatch classification, and Holo norm_1000/px coordinate grounding.
package func checkPhaseABFeatures() async throws {
    try checkAdaptiveEndpointPolicy()
    try checkVoiceSteeringAndWarmup()
    try checkTemporalConfirmationGuard()
    try checkActionSafetyAndTickets()
    try checkProviderRegistry()
    try await checkLocalOnlyNetworkGuardAndThinkStripping()
    try checkAXDispatchOutcome()
    try checkLocalGroundingCoordSpace()
    print("Phase A & B checks passed for adaptive endpointing, partial voice steering safety, temporal confirmation guard, typed safety policy/tickets, Local-Only MLX provider registry & loopback network guard, AX outcome classification, and Holo norm_1000/px coordinates.")
}

// MARK: - 1. Adaptive Endpointing

private func checkAdaptiveEndpointPolicy() throws {
    for shortCmd in ["stop", "click Save", "scroll down"] {
        let ms = AdaptiveEndpointPolicy.recommendedSilenceMs(for: shortCmd)
        guard ms == 280 else {
            throw AgentError("AdaptiveEndpointPolicy expected 280 ms for '\(shortCmd)', got \(ms).")
        }
    }

    let standardMs = AdaptiveEndpointPolicy.recommendedSilenceMs(for: "open Safari and check inbox")
    guard standardMs == 480 else {
        throw AgentError("AdaptiveEndpointPolicy expected 480 ms for standard utterance, got \(standardMs).")
    }

    for trailing in ["click the button and", "move the window to"] {
        let ms = AdaptiveEndpointPolicy.recommendedSilenceMs(for: trailing)
        guard ms == 1150 else {
            throw AgentError("AdaptiveEndpointPolicy expected 1150 ms for trailing connector '\(trailing)', got \(ms).")
        }
    }

    guard AdaptiveEndpointPolicy.recommendedSettleMs(for: 280) == 180.0,
          AdaptiveEndpointPolicy.recommendedSettleMs(for: 480) == 240.0,
          AdaptiveEndpointPolicy.recommendedSettleMs(for: 1150) == 350.0 else {
        throw AgentError("AdaptiveEndpointPolicy settle windows did not match expected values.")
    }
}

// MARK: - 2. VoiceSteeringClassifier & Read-Only Warmup

private func checkVoiceSteeringAndWarmup() throws {
    let warmups = Mutex<[String]>([])
    let classifier = VoiceSteeringClassifier(dedupWindowMs: 1500) { text in
        warmups.withLock { $0.append(text) }
    }

    // Mutating intents must NEVER fire on partial transcripts (Tier 0 #4).
    guard classifier.classifyPartial("undo", expectingClarification: false) == nil,
          classifier.classifyPartial("never mind", expectingClarification: false) == nil else {
        throw AgentError("VoiceSteeringClassifier must return nil for partial 'undo' / 'never mind'.")
    }

    // Non-mutating hard stop fires immediately on partial.
    guard classifier.classifyPartial("stop", expectingClarification: false) == .hardStop else {
        throw AgentError("VoiceSteeringClassifier failed to fire .hardStop on partial 'stop'.")
    }
    // Duplicate partial inside the same utterance must deduplicate.
    guard classifier.classifyPartial("stop", expectingClarification: false) == nil else {
        throw AgentError("VoiceSteeringClassifier fired duplicate .hardStop on repeated partial.")
    }
    _ = classifier.classifyFinal("stop", expectingClarification: false)

    // Finalized 'undo' fires .undo cleanly.
    let undoClassifier = VoiceSteeringClassifier(dedupWindowMs: 1500)
    guard undoClassifier.classifyPartial("undo", expectingClarification: false) == nil,
          undoClassifier.classifyFinal("undo", expectingClarification: false) == .undo,
          undoClassifier.fireFinal("undo", expectingClarification: false) == .undo else {
        throw AgentError("VoiceSteeringClassifier failed to fire .undo on finalized 'undo'.")
    }

    // onStablePartialWarmup fires at most once per utterance for >= 2 meaningful words.
    warmups.withLock { $0.removeAll() }
    let warmupClassifier = VoiceSteeringClassifier(dedupWindowMs: 1500) { text in
        warmups.withLock { $0.append(text) }
    }
    _ = warmupClassifier.classifyPartial("click", expectingClarification: false)
    guard warmups.withLock({ $0.isEmpty }) else {
        throw AgentError("onStablePartialWarmup should not fire for a single-word partial.")
    }
    _ = warmupClassifier.classifyPartial("click Export", expectingClarification: false)
    _ = warmupClassifier.classifyPartial("click Export PDF", expectingClarification: false)
    let firstUtteranceWarmups = warmups.withLock { $0 }
    guard firstUtteranceWarmups == ["click Export"] else {
        throw AgentError("onStablePartialWarmup should fire exactly once per utterance for >= 2 words, got \(firstUtteranceWarmups).")
    }

    // Finalizing closes the utterance and allows a fresh warmup on the next utterance.
    _ = warmupClassifier.fireFinal("click Export PDF", expectingClarification: false)
    _ = warmupClassifier.classifyPartial("open Safari", expectingClarification: false)
    let allWarmups = warmups.withLock { $0 }
    guard allWarmups == ["click Export", "open Safari"] else {
        throw AgentError("onStablePartialWarmup did not reset after utterance finalization: \(allWarmups).")
    }
}

// MARK: - 3. TemporalConfirmationGuard

private func checkTemporalConfirmationGuard() throws {
    let presentedAt = Date(timeIntervalSince1970: 1_700_000_100)
    let preSpeech = presentedAt.addingTimeInterval(-0.25)
    let postSpeech = presentedAt.addingTimeInterval(0.35)
    let expiresAt = presentedAt.addingTimeInterval(30)

    // Reject pre-existing speech (utteranceStartedAt < confirmationPresentedAt).
    let preDecision = TemporalConfirmationGuard.evaluate(
        transcript: "yes",
        utteranceStartedAt: preSpeech,
        confirmationPresentedAt: presentedAt,
        expiresAt: expiresAt,
        now: postSpeech
    )
    guard case .rejectPreExistingSpeech(let started, let shown) = preDecision,
          started == preSpeech, shown == presentedAt,
          !TemporalConfirmationGuard.canApprove(
              transcript: "yes",
              utteranceStartedAt: preSpeech,
              confirmationPresentedAt: presentedAt,
              expiresAt: expiresAt,
              now: postSpeech
          ) else {
        throw AgentError("TemporalConfirmationGuard failed to reject pre-existing 'yes' utterance.")
    }

    // Accept speech starting at or after presentation.
    let exactDecision = TemporalConfirmationGuard.evaluate(
        transcript: "yes",
        utteranceStartedAt: presentedAt,
        confirmationPresentedAt: presentedAt,
        expiresAt: expiresAt,
        now: postSpeech
    )
    let postDecision = TemporalConfirmationGuard.evaluate(
        transcript: "yes please",
        utteranceStartedAt: postSpeech,
        confirmationPresentedAt: presentedAt,
        expiresAt: expiresAt,
        now: postSpeech
    )
    guard exactDecision == .allow(phrase: "yes"),
          postDecision == .allow(phrase: "yes"),
          TemporalConfirmationGuard.canApprove(
              transcript: "yes",
              utteranceStartedAt: postSpeech,
              confirmationPresentedAt: presentedAt,
              expiresAt: expiresAt,
              now: postSpeech
          ) else {
        throw AgentError("TemporalConfirmationGuard failed to allow valid post-presentation 'yes'.")
    }

    // Partial transcripts can never approve.
    let partialTranscript = SpeechTranscript(text: "yes", isFinal: false, utteranceStartedAt: postSpeech)
    guard TemporalConfirmationGuard.evaluate(partialTranscript, confirmationPresentedAt: presentedAt, expiresAt: expiresAt, now: postSpeech) == .notAffirmative else {
        throw AgentError("TemporalConfirmationGuard must not approve partial transcripts.")
    }

    // Reject expired confirmation tickets.
    let expiredNow = expiresAt.addingTimeInterval(1)
    let expiredDecision = TemporalConfirmationGuard.evaluate(
        transcript: "yes",
        utteranceStartedAt: postSpeech,
        confirmationPresentedAt: presentedAt,
        expiresAt: expiresAt,
        now: expiredNow
    )
    guard case .rejectExpired = expiredDecision else {
        throw AgentError("TemporalConfirmationGuard failed to reject expired confirmation ticket.")
    }

    // Recognize denials accurately.
    for denial in ["no", "nope", "cancel", "stop", "don't", "deny please"] {
        guard TemporalConfirmationGuard.isDenial(denial) else {
            throw AgentError("TemporalConfirmationGuard failed to recognize denial '\(denial)'.")
        }
    }
    guard !TemporalConfirmationGuard.isDenial("yes"),
          !TemporalConfirmationGuard.isDenial("click Save") else {
        throw AgentError("TemporalConfirmationGuard misclassified non-denial as denial.")
    }
}

// MARK: - 4. ActionSafetyPolicy & ConfirmationTicket

private func checkActionSafetyAndTickets() throws {
    let baseContext = ActionSafetyContext(
        appName: "Notes",
        appBundleID: "com.apple.Notes",
        windowID: 4242,
        windowTitle: "Drafts",
        operatingMode: .collaborate
    )

    // .readOnly actions auto-approve.
    let readOnlyAction = DesktopAction.highlight("h1", 10, 20, 120, 40, "green")
    let readOnlyDecision = ActionSafetyPolicy.evaluate(readOnlyAction, context: baseContext)
    guard readOnlyDecision.isAutoApproved,
          ActionSafetyPolicy.riskTier(for: readOnlyAction, context: baseContext) == .readOnly else {
        throw AgentError("ActionSafetyPolicy failed to auto-approve .readOnly highlight action.")
    }

    // Destructive shortcut ⌘Q requires confirmation.
    let quitDecision = ActionSafetyPolicy.evaluate(.shortcut("⌘Q"), context: baseContext)
    guard case .requireConfirmation(let quitRisk, _) = quitDecision,
          quitRisk == .destructiveOrPrivileged else {
        throw AgentError("ActionSafetyPolicy failed to require confirmation for ⌘Q.")
    }

    // "Delete Permanently" requires confirmation (both semantic HybridCommand and element context).
    let deleteHybridDecision = ActionSafetyPolicy.evaluate(.hybrid(.clickLabel("Delete Permanently")), context: baseContext)
    let deleteContext = ActionSafetyContext(
        appName: "Notes",
        appBundleID: "com.apple.Notes",
        windowID: 4242,
        windowTitle: "Drafts",
        targetLabel: "Delete Permanently",
        targetRole: "AXButton",
        operatingMode: .collaborate
    )
    let deleteElementDecision = ActionSafetyPolicy.evaluate(.element(12), context: deleteContext)
    guard deleteHybridDecision.requiresConfirmation,
          deleteElementDecision.requiresConfirmation else {
        throw AgentError("ActionSafetyPolicy failed to require confirmation for 'Delete Permanently'.")
    }

    // Password / secure field must deny or require confirmation (hard deny in policy).
    let passwordContext = ActionSafetyContext(
        appName: "Safari",
        appBundleID: "com.apple.Safari",
        windowID: 7777,
        windowTitle: "Sign In",
        targetLabel: "Password",
        targetRole: "AXSecureTextField",
        isSecureField: true,
        operatingMode: .collaborate
    )
    let passwordTypeDecision = ActionSafetyPolicy.evaluate(.type("hunter2"), context: passwordContext)
    let passwordFillDecision = ActionSafetyPolicy.evaluate(.hybrid(.fillLabel(label: "Password", text: "hunter2")), context: baseContext)
    guard (passwordTypeDecision.isDenied || passwordTypeDecision.requiresConfirmation),
          (passwordFillDecision.isDenied || passwordFillDecision.requiresConfirmation) else {
        throw AgentError("ActionSafetyPolicy failed to protect password field.")
    }

    // ConfirmationTicket validation: valid vs windowID mismatch, leaseEpoch mismatch, pre-existing speech onset, expiry.
    let presentedAt = Date(timeIntervalSince1970: 1_700_000_500)
    let ticket = ActionSafetyPolicy.issueTicket(
        for: .shortcut("⌘Q"),
        context: baseContext,
        leaseEpoch: 9,
        risk: .destructiveOrPrivileged,
        summary: "Quit Notes",
        presentedAt: presentedAt,
        ttlSeconds: 30
    )
    let validNow = presentedAt.addingTimeInterval(2.0)
    let postOnset = presentedAt.addingTimeInterval(0.5)
    let preOnset = presentedAt.addingTimeInterval(-0.5)

    guard ticket.isValid(
        at: validNow,
        currentWindowID: 4242,
        currentLeaseEpoch: 9,
        utteranceStartedAt: postOnset,
        expectedActionDigest: ticket.actionDigest
    ) else {
        throw AgentError("ConfirmationTicket failed valid verification.")
    }

    // Window ID mismatch
    guard !ticket.isValid(at: validNow, currentWindowID: 9999, currentLeaseEpoch: 9, utteranceStartedAt: postOnset),
          !ticket.isValid(at: validNow, currentWindowID: nil, currentLeaseEpoch: 9, utteranceStartedAt: postOnset) else {
        throw AgentError("ConfirmationTicket accepted mismatched windowID.")
    }

    // Lease epoch mismatch
    guard !ticket.isValid(at: validNow, currentWindowID: 4242, currentLeaseEpoch: 10, utteranceStartedAt: postOnset) else {
        throw AgentError("ConfirmationTicket accepted mismatched leaseEpoch.")
    }

    // Pre-existing speech onset
    guard !ticket.isValid(at: validNow, currentWindowID: 4242, currentLeaseEpoch: 9, utteranceStartedAt: preOnset) else {
        throw AgentError("ConfirmationTicket accepted pre-existing speech onset.")
    }

    // Expired ticket
    guard !ticket.isValid(at: presentedAt.addingTimeInterval(31), currentWindowID: 4242, currentLeaseEpoch: 9, utteranceStartedAt: postOnset) else {
        throw AgentError("ConfirmationTicket accepted expired timestamp.")
    }
}

// MARK: - 5. ProviderRegistry

private func checkProviderRegistry() throws {
    guard ProviderRegistry.defaultProvider == .localMLX,
          ModelProviderID.allCases.first == .localMLX else {
        throw AgentError("ProviderRegistry defaultProvider must be .localMLX and first in ModelProviderID.")
    }

    let defaults = AppSettings()
    guard defaults.localOnly == true, defaults.provider == .localMLX else {
        throw AgentError("AppSettings must default to localOnly=true and provider=.localMLX.")
    }

    let localMLX = ProviderRegistry.preset(for: .localMLX)
    guard localMLX.displayName == "Local MLX (Apple Silicon)",
          localMLX.defaultBaseURL == "http://127.0.0.1:4791/v1",
          localMLX.defaultFastModel == "mlx-community/Qwen3.5-9B-4bit",
          localMLX.defaultDeepModel == "mlx-community/Qwen3.5-9B-4bit",
          !localMLX.requiresAPIKey,
          localMLX.wireFormat == .openAICompatible,
          localMLX.keychainAccount == "LOCAL_MLX_API_KEY",
          localMLX.environmentVariable == "SLIPSTREAM_LOCAL_MLX_KEY" else {
        throw AgentError("Local MLX preset mismatch.")
    }

    let ollama = ProviderRegistry.preset(for: .ollama)
    guard ollama.defaultFastModel == "qwen3.5:9b",
          ollama.defaultDeepModel == "qwen3.5:9b",
          !ollama.requiresAPIKey else {
        throw AgentError("Ollama preset mismatch: expected qwen3.5:9b.")
    }

    let deepseek = ProviderRegistry.preset(for: .deepseek)
    guard deepseek.defaultFastModel == "deepseek-flash",
          deepseek.defaultDeepModel == "deepseek-flash",
          deepseek.defaultBaseURL == "https://api.deepseek.com/v1" else {
        throw AgentError("DeepSeek preset mismatch: expected deepseek-flash @ https://api.deepseek.com/v1.")
    }

    // Verify all 7 presets exist and contain zero references to DeepSeek Pro.
    guard ProviderRegistry.allPresets.count == 7,
          ModelProviderID.allCases.count == 7 else {
        throw AgentError("ProviderRegistry expected 7 presets, found \(ProviderRegistry.allPresets.count).")
    }

    // Verify strict loopback URL & provider classification.
    guard ProviderRegistry.isLoopbackURL(URL(string: "http://127.0.0.1:4791/v1/chat/completions")!),
          ProviderRegistry.isLoopbackURL(URL(string: "http://localhost:11434/v1/chat/completions")!),
          ProviderRegistry.isLoopbackURL(URL(string: "http://[::1]:4791/v1/chat/completions")!),
          !ProviderRegistry.isLoopbackURL(URL(string: "https://api.deepseek.com/v1/chat/completions")!),
          !ProviderRegistry.isLoopbackURL(URL(string: "https://127.0.0.1.evil.example/v1/chat/completions")!),
          !ProviderRegistry.isLoopbackURL(URL(string: "file:///tmp/model")!) else {
        throw AgentError("ProviderRegistry.isLoopbackURL misclassified a loopback or remote URL.")
    }

    guard ModelProviderID.localMLX.isLocalLoopback(),
          ModelProviderID.ollama.isLocalLoopback(),
          ModelProviderID.custom.isLocalLoopback(customBaseURL: "http://127.0.0.1:8080/v1"),
          ModelProviderID.custom.isLocalLoopback(customBaseURL: "http://localhost:8080/v1"),
          !ModelProviderID.custom.isLocalLoopback(customBaseURL: "https://api.example.com/v1"),
          !ModelProviderID.localMLX.isLocalLoopback(customBaseURL: "https://api.example.com/v1"),
          !ModelProviderID.deepseek.isLocalLoopback(),
          !ModelProviderID.openai.isLocalLoopback(),
          !ModelProviderID.anthropic.isLocalLoopback() else {
        throw AgentError("ModelProviderID.isLocalLoopback misclassified a provider.")
    }

    for preset in ProviderRegistry.allPresets {
        let fields = [preset.displayName, preset.defaultFastModel, preset.defaultDeepModel, preset.privacyDisclosure]
            .map { $0.lowercased() }
        for text in fields {
            guard !text.contains("deepseek-pro"), !text.contains("deepseek pro") else {
                throw AgentError("ProviderRegistry must not contain DeepSeek Pro references.")
            }
        }

        if preset.id == .custom {
            let endpoint = ProviderRegistry.resolvedEndpoint(for: .custom, customBaseURL: "http://127.0.0.1:8080/v1")
            let model = ProviderRegistry.resolvedModel(for: .custom, speed: .fast, customModelName: "local-vlm")
            guard endpoint?.absoluteString == "http://127.0.0.1:8080/v1/chat/completions",
                  model == "local-vlm" else {
                throw AgentError("Custom provider resolution failed.")
            }
        } else {
            guard let endpoint = ProviderRegistry.resolvedEndpoint(for: preset.id) else {
                throw AgentError("ProviderRegistry failed to resolve endpoint for \(preset.id.rawValue).")
            }
            let expectedSuffix = preset.wireFormat == .anthropic ? "/messages" : "/chat/completions"
            guard endpoint.path.hasSuffix(expectedSuffix) else {
                throw AgentError("Unexpected endpoint suffix for \(preset.id.rawValue): \(endpoint.absoluteString).")
            }
            let fastModel = ProviderRegistry.resolvedModel(for: preset.id, speed: .fast)
            let deepModel = ProviderRegistry.resolvedModel(for: preset.id, speed: .deep)
            guard !fastModel.isEmpty, !deepModel.isEmpty else {
                throw AgentError("ProviderRegistry resolved empty model name for \(preset.id.rawValue).")
            }
        }
    }
}

private func checkLocalOnlyNetworkGuardAndThinkStripping() async throws {
    let fromDefaults = DeepSeekCloudBrain.BrainConfig.fromSettings(AppSettings())
    guard fromDefaults.provider == .localMLX, fromDefaults.enforceLocalOnly == true else {
        throw AgentError("BrainConfig.fromSettings did not propagate default localOnly=true and provider=.localMLX.")
    }

    // Remote provider with enforceLocalOnly=true must be blocked before any network call.
    let context = StructuredDesktopContext(
        objective: "Open Notes",
        application: "Finder",
        window: "Desktop",
        observationId: "local-guard-test",
        visibleElements: []
    )
    let blockedDeepSeek = DeepSeekCloudBrain(
        config: .init(provider: .deepseek, enforceLocalOnly: true)
    )
    var planBlocked = false
    do {
        _ = try await blockedDeepSeek.planTurn(
            systemPrompt: "Test",
            history: [],
            stateJSON: "{}",
            context: context,
            model: .flash
        )
    } catch {
        planBlocked = error.localizedDescription.contains("Local-Only Mode blocked a remote request")
    }
    guard planBlocked else {
        throw AgentError("DeepSeekCloudBrain.planTurn did not block remote DeepSeek host when enforceLocalOnly=true.")
    }

    let blockedCustom = DeepSeekCloudBrain(
        config: .init(
            provider: .custom,
            customBaseURL: "https://remote.example.com/v1",
            customModelName: "remote-vlm",
            enforceLocalOnly: true
        )
    )
    var collectBlocked = false
    do {
        _ = try await blockedCustom.collect(prompt: "Open Notes", context: context)
    } catch {
        collectBlocked = error.localizedDescription.contains("Local-Only Mode blocked a remote request")
    }
    guard collectBlocked else {
        throw AgentError("DeepSeekCloudBrain.collect did not block remote custom host when enforceLocalOnly=true.")
    }

    // Verify inline and split-chunk <think>...</think> blocks are stripped cleanly.
    var fullDecoder = ActionDecoder(planning: true)
    let fullActions = try fullDecoder.receiveFullText(
        "<think>\nStep 1: inspect screen\n</think>\nOPEN Notes\nDONE Opened Notes",
        elapsedMs: 12.0
    )
    guard fullActions == [.open("Notes"), .completed("Opened Notes")] else {
        throw AgentError("ActionDecoder failed to strip <think>...</think> from full text: \(fullActions).")
    }

    var streamDecoder = ActionDecoder(planning: true)
    let sseLines = [
        #"data: {"choices":[{"delta":{"content":"<thi"},"finish_reason":null}]}"#,
        #"data: {"choices":[{"delta":{"content":"nk>internal reasoning\nmore thought</thi"},"finish_reason":null}]}"#,
        #"data: {"choices":[{"delta":{"content":"nk>OPEN Safari\nDONE Opened Safari"},"finish_reason":null}]}"#,
        #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#,
        "data: [DONE]"
    ]
    var streamedActions: [DesktopAction] = []
    for line in sseLines {
        streamedActions.append(contentsOf: try streamDecoder.receive(line, elapsedMs: 10.0))
    }
    guard streamedActions == [.open("Safari"), .completed("Opened Safari")] else {
        throw AgentError("ActionDecoder failed to strip split-chunk <think>...</think> in SSE stream: \(streamedActions).")
    }
}

// MARK: - 6. AXDispatchOutcome Classification

private func checkAXDispatchOutcome() throws {
    guard AXDispatchOutcome.classify(.success) == .performed,
          AXDispatchOutcome.classify(.actionUnsupported) == .unsupported(.actionUnsupported),
          AXDispatchOutcome.classify(.attributeUnsupported) == .unsupported(.attributeUnsupported),
          AXDispatchOutcome.classify(.notImplemented) == .unsupported(.notImplemented),
          AXDispatchOutcome.classify(.cannotComplete) == .ambiguous(.cannotComplete),
          AXDispatchOutcome.classify(.failure) == .ambiguous(.failure) else {
        throw AgentError("AXDispatchOutcome.classify returned unexpected classification.")
    }
}

// MARK: - 7. LocalGroundingClient Coordinate Spaces (norm_1000 vs px)

private func checkLocalGroundingCoordSpace() throws {
    let content = CGRect(x: 0, y: 0, width: 2000, height: 1000)

    // norm_1000: (1, 1) must resolve to (0.001 * w, 0.001 * h) = (2, 1), NOT bottom-right corner!
    let normPayload: [String: Any] = [
        "ok": true,
        "mode": "single",
        "coord_space": "norm_1000",
        "x": 1,
        "y": 1,
        "ttft_ms": 20.0,
        "total_ms": 45.0,
        "raw": "{\"x\":1,\"y\":1}"
    ]
    let normData = try JSONSerialization.data(withJSONObject: normPayload)
    let normResult = try LocalGroundingClient.resolve(normData, content: content, mode: .single, start: MachClock.nowNanos())
    let expectedX = (0.001 * Double(content.width)).rounded()
    let expectedY = (0.001 * Double(content.height)).rounded()
    guard normResult.pixelPoint == CGPoint(x: expectedX, y: expectedY),
          normResult.pixelPoint.x < content.width * 0.05,
          normResult.pixelPoint.y < content.height * 0.05 else {
        throw AgentError("LocalGroundingClient norm_1000 (1, 1) resolved to \(normResult.pixelPoint), expected (\(expectedX), \(expectedY)).")
    }

    // px: raw pixel coordinates must be preserved verbatim (plus any content origin offset).
    let offsetContent = CGRect(x: 10, y: 20, width: 1600, height: 900)
    let pxPayload: [String: Any] = [
        "ok": true,
        "mode": "single",
        "coord_space": "px",
        "x": 321,
        "y": 123,
        "ttft_ms": 18.0,
        "total_ms": 40.0,
        "raw": "{\"x\":321,\"y\":123}"
    ]
    let pxData = try JSONSerialization.data(withJSONObject: pxPayload)
    let pxResult = try LocalGroundingClient.resolve(pxData, content: offsetContent, mode: .single, start: MachClock.nowNanos())
    guard pxResult.pixelPoint == CGPoint(x: 331, y: 143) else {
        throw AgentError("LocalGroundingClient px (321, 123) resolved to \(pxResult.pixelPoint), expected (331, 143).")
    }
}
