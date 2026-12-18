import CoreGraphics
import Foundation
import MachCore
import MachShared
import Synchronization

/// Offline self-test for the native MCP stdio server (`MCPProtocolHandler`,
/// `MCPConfigPrinter`) and the `DoctorReport` diagnostic builder.
/// Zero mouse/keyboard input, zero Keychain access, zero network calls.
package func checkMCPAndDoctor() async throws {
    try await checkMCPProtocol()
    try checkMCPConfigSnippets()
    try checkDoctorReportBuilder()
    print("MCP and Doctor checks passed for JSON-RPC 2.0, 6 tools, token TTL/revocation, destructive refusal, same-pipe stop, config snippets, and secret-free diagnostics.")
}

// MARK: - Deterministic Mock Backend & Clock

private final class MockClock: Sendable {
    private let nowNs = Atomic<UInt64>(10_000_000_000)

    func now() -> UInt64 {
        nowNs.load(ordering: .acquiring)
    }

    func advance(seconds: Double) {
        let delta = UInt64(max(0, seconds) * 1_000_000_000.0)
        _ = nowNs.wrappingAdd(delta, ordering: .acquiringAndReleasing)
    }
}

private final class MockMCPBackend: MCPBackend, Sendable {
    struct Counters {
        var observeCalls = 0
        var clickCalls = 0
        var backgroundAXClicks = 0
        var typeCalls = 0
        var annotateCalls = 0
        var cancelCalls = 0
        var secureFocus = false
        var frontmostContext = DesktopContext(
            appPID: 4242,
            windowID: 9001,
            frame: CGRect(x: 100, y: 100, width: 1200, height: 800),
            title: "Project Budget",
            appName: "FixtureApp",
            appBundleId: "dev.slipstream.fixture"
        )
    }

    let state = Mutex(Counters())

    func observe(includeOCR: Bool, maxElements: Int) async throws -> MCPObservationSnapshot {
        let (ctx, secure) = state.withLock { st -> (DesktopContext, Bool) in
            st.observeCalls += 1
            return (st.frontmostContext, st.secureFocus)
        }
        let controls: [MCPObservedControl] = [
            MCPObservedControl(label: "Export PDF", role: "AXButton", frame: CGRect(x: 200, y: 200, width: 120, height: 36)),
            MCPObservedControl(label: "Delete Account", role: "AXButton", frame: CGRect(x: 400, y: 200, width: 140, height: 36)),
            MCPObservedControl(label: "Search", role: "AXTextField", frame: CGRect(x: 200, y: 140, width: 280, height: 30))
        ]
        return MCPObservationSnapshot(
            context: ctx,
            controls: Array(controls.prefix(maxElements)),
            ocrLines: includeOCR ? ["Project Budget", "Export PDF"] : [],
            secureFocus: secure,
            captureMs: 2.4,
            groundMs: includeOCR ? 14.1 : 0.0
        )
    }

    func currentFrontmost() throws -> DesktopContext {
        state.withLock { $0.frontmostContext }
    }

    func isFocusedElementSecure(in context: DesktopContext) -> Bool {
        state.withLock { $0.secureFocus }
    }

    func click(token: MCPObservationTokenRecord, label: String?, point: CGPoint?,
               backgroundAX: Bool, doubleClick: Bool, rightClick: Bool,
               fence: InputFence, lease: InputLease) async throws -> MCPClickExecutionResult {
        try fence.acceptNative(lease)
        state.withLock { st in
            st.clickCalls += 1
            if backgroundAX { st.backgroundAXClicks += 1 }
        }
        let pt = point ?? CGPoint(x: 260, y: 218)
        let method = backgroundAX ? "background_ax" : (doubleClick ? "double_click" : (rightClick ? "right_click" : "native_click"))
        return MCPClickExecutionResult(
            dispatched: true,
            method: method,
            point: pt,
            resolvedLabel: label,
            groundMs: 1.2,
            dispatchMs: 0.8
        )
    }

    func typeText(token: MCPObservationTokenRecord, text: String, pressEnter: Bool,
                  fence: InputFence, lease: InputLease) async throws -> MCPTypeExecutionResult {
        try fence.acceptNative(lease)
        state.withLock { $0.typeCalls += 1 }
        return MCPTypeExecutionResult(charactersTyped: text.count, pressedEnter: pressEnter, dispatchMs: 1.1)
    }

    func annotate(_ request: MCPAnnotateRequest) async throws {
        state.withLock { $0.annotateCalls += 1 }
    }

    func listApps(includeBackground: Bool) -> [MCPAppInfo] {
        [
            MCPAppInfo(
                name: "FixtureApp",
                bundle_id: "dev.slipstream.fixture",
                pid: 4242,
                active: true,
                windows: [
                    MCPWindowInfo(
                        window_id: 9001,
                        title: "Project Budget",
                        frame: MCPRect(CGRect(x: 100, y: 100, width: 1200, height: 800)),
                        layer: 0
                    )
                ]
            )
        ]
    }

    func cancelInFlight() async {
        state.withLock { $0.cancelCalls += 1 }
    }

    func shutdown() async {}
}

// MARK: - MCP Protocol Tests

private func checkMCPProtocol() async throws {
    let clock = MockClock()
    let backend = MockMCPBackend()
    let handler = MCPProtocolHandler(backend: backend, clock: { clock.now() })

    func rpc(_ obj: [String: Any]) async throws -> [String: Any]? {
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let reply = await handler.handle(data) else { return nil }
        guard let parsed = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw AgentError("MCP reply was not a JSON object.")
        }
        return parsed
    }

    func toolCall(_ id: Int, name: String, arguments: [String: Any] = [:]) async throws -> (envelope: [String: Any], payload: [String: Any], isError: Bool) {
        guard let reply = try await rpc([
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": ["name": name, "arguments": arguments]
        ]) else {
            throw AgentError("tools/call \(name) returned nil.")
        }
        guard let result = reply["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String,
              let payload = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw AgentError("tools/call \(name) did not return structured JSON content.")
        }
        let isError = result["isError"] as? Bool ?? false
        return (reply, payload, isError)
    }

    // 1. initialize
    guard let initReply = try await rpc([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": ["protocolVersion": "2024-11-05", "clientInfo": ["name": "self-test", "version": "1.0"]]
    ]),
          let initResult = initReply["result"] as? [String: Any],
          initResult["protocolVersion"] as? String == "2024-11-05",
          let serverInfo = initResult["serverInfo"] as? [String: Any],
          serverInfo["name"] as? String == "slipstream" else {
        throw AgentError("MCP initialize handshake failed.")
    }

    // 2. notifications/initialized must return nil; ping must succeed.
    let notifReply = try await rpc(["jsonrpc": "2.0", "method": "notifications/initialized"])
    guard notifReply == nil else {
        throw AgentError("MCP notification must not produce a JSON-RPC response.")
    }
    guard let pingReply = try await rpc(["jsonrpc": "2.0", "id": 2, "method": "ping"]),
          pingReply["result"] is [String: Any] else {
        throw AgentError("MCP ping failed.")
    }

    // 3. tools/list verifies all 6 required tools are advertised.
    guard let listReply = try await rpc(["jsonrpc": "2.0", "id": 3, "method": "tools/list"]),
          let listResult = listReply["result"] as? [String: Any],
          let tools = listResult["tools"] as? [[String: Any]] else {
        throw AgentError("MCP tools/list failed.")
    }
    let toolNames = Set(tools.compactMap { $0["name"] as? String })
    let expectedTools: Set<String> = [
        "desktop_observe", "desktop_click", "desktop_type",
        "desktop_annotate", "desktop_list_apps", "desktop_stop"
    ]
    guard toolNames == expectedTools else {
        throw AgentError("MCP tools/list mismatch. Expected \(expectedTools), got \(toolNames).")
    }

    // 4. desktop_observe mints obs_<uuid> token + timing receipt.
    let (_, observePayload, observeErr) = try await toolCall(4, name: "desktop_observe", arguments: ["include_ocr": true])
    guard !observeErr,
          observePayload["ok"] as? Bool == true,
          let token = observePayload["observation_token"] as? String,
          token.hasPrefix("obs_"),
          observePayload["bundle_id"] as? String == "dev.slipstream.fixture",
          let obsTiming = observePayload["timing"] as? [String: Any],
          obsTiming["capture_ms"] != nil, obsTiming["ground_ms"] != nil,
          obsTiming["dispatch_ms"] != nil, obsTiming["total_ms"] != nil else {
        throw AgentError("desktop_observe did not mint a valid observation_token with timing receipt.")
    }

    // 5a. desktop_click rejects missing token.
    let (_, missingPayload, missingErr) = try await toolCall(5, name: "desktop_click", arguments: ["label": "Export PDF"])
    guard missingErr, missingPayload["error"] as? String == "observation_token_missing" else {
        throw AgentError("desktop_click did not reject missing observation_token.")
    }

    // 5b. desktop_click rejects destructive target self-approval (label + coordinates + fake approval flags).
    for destructiveLabel in ["Delete Account", "Send Email", "Purchase Now", "Erase Disk", "Quit"] {
        let (_, destPayload, destErr) = try await toolCall(6, name: "desktop_click", arguments: [
            "observation_token": token,
            "label": destructiveLabel,
            "approved": true,
            "confirm": true,
            "force": true
        ])
        guard destErr,
              destPayload["requires_local_user_approval"] as? Bool == true,
              destPayload["self_approval_forbidden"] as? Bool == true,
              destPayload["dispatched"] as? Bool == false else {
            throw AgentError("desktop_click failed to block destructive target '\(destructiveLabel)'.")
        }
    }
    // Also verify coordinate-only click inside observed "Delete Account" button frame (400..540, 200..236).
    let (_, coordDestPayload, coordDestErr) = try await toolCall(7, name: "desktop_click", arguments: [
        "observation_token": token,
        "x": 450,
        "y": 215
    ])
    guard coordDestErr, coordDestPayload["requires_local_user_approval"] as? Bool == true else {
        throw AgentError("desktop_click failed to block coordinate click on destructive control.")
    }
    guard backend.state.withLock({ $0.clickCalls }) == 0 else {
        throw AgentError("A destructive click reached the backend.")
    }

    // 5c. desktop_click accepts benign control with background_ax: true.
    let (_, bgClickPayload, bgClickErr) = try await toolCall(8, name: "desktop_click", arguments: [
        "observation_token": token,
        "label": "Export PDF",
        "background_ax": true
    ])
    guard !bgClickErr,
          bgClickPayload["ok"] as? Bool == true,
          bgClickPayload["method"] as? String == "background_ax",
          backend.state.withLock({ $0.backgroundAXClicks }) == 1 else {
        throw AgentError("desktop_click background_ax benign click failed.")
    }

    // 5d. desktop_click rejects expired observation_token (> 15s).
    clock.advance(seconds: 16.0)
    let (_, expiredPayload, expiredErr) = try await toolCall(9, name: "desktop_click", arguments: [
        "observation_token": token,
        "label": "Export PDF"
    ])
    guard expiredErr, expiredPayload["error"] as? String == "observation_token_expired" else {
        throw AgentError("desktop_click did not reject expired observation_token.")
    }

    // Mint a fresh token for desktop_type and desktop_stop checks.
    let (_, obs2, _) = try await toolCall(10, name: "desktop_observe")
    guard let token2 = obs2["observation_token"] as? String else {
        throw AgentError("Second desktop_observe failed.")
    }

    // 6. desktop_type blocks secure/password fields and allows normal fields.
    backend.state.withLock { $0.secureFocus = true }
    let (_, secPayload, secErr) = try await toolCall(11, name: "desktop_type", arguments: [
        "observation_token": token2,
        "text": "my-secret"
    ])
    guard secErr, secPayload["blocked_reason"] as? String == "secure_field",
          backend.state.withLock({ $0.typeCalls }) == 0 else {
        throw AgentError("desktop_type did not block secure/password field.")
    }
    backend.state.withLock { $0.secureFocus = false }
    let (_, typePayload, typeErr) = try await toolCall(12, name: "desktop_type", arguments: [
        "observation_token": token2,
        "text": "Q4 Report",
        "press_enter": true
    ])
    guard !typeErr,
          typePayload["ok"] as? Bool == true,
          typePayload["characters_typed"] as? Int == 9,
          typePayload["pressed_enter"] as? Bool == true,
          backend.state.withLock({ $0.typeCalls }) == 1 else {
        throw AgentError("desktop_type benign typing failed.")
    }

    // 7. desktop_annotate is read-only and posts zero input.
    let (_, annPayload, annErr) = try await toolCall(13, name: "desktop_annotate", arguments: [
        "kind": "card",
        "text": "Click Export PDF here",
        "x": 200,
        "y": 200
    ])
    guard !annErr, annPayload["ok"] as? Bool == true, annPayload["posts_input"] as? Bool == false,
          backend.state.withLock({ $0.annotateCalls }) == 1 else {
        throw AgentError("desktop_annotate failed.")
    }

    // 8. desktop_list_apps returns running apps & windows.
    let (_, appsPayload, appsErr) = try await toolCall(14, name: "desktop_list_apps")
    guard !appsErr, appsPayload["ok"] as? Bool == true, appsPayload["count"] as? Int == 1 else {
        throw AgentError("desktop_list_apps failed.")
    }

    // 9. desktop_stop same-pipe preemption bumps epoch and revokes prior tokens.
    let stopRequestData = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 15,
        "method": "tools/call",
        "params": ["name": "desktop_stop", "arguments": ["reason": "self-test preemption"]]
    ])
    guard MCPProtocolHandler.isImmediateStopRequest(stopRequestData) else {
        throw AgentError("MCPProtocolHandler.isImmediateStopRequest failed to detect desktop_stop.")
    }
    let epochBefore = handler.currentEpoch
    let (_, stopPayload, stopErr) = try await toolCall(15, name: "desktop_stop", arguments: ["reason": "self-test preemption"])
    guard !stopErr,
          stopPayload["ok"] as? Bool == true,
          stopPayload["stopped"] as? Bool == true,
          let invalidated = (stopPayload["invalidated_epoch"] as? NSNumber)?.uint64Value,
          let newEpoch = (stopPayload["new_epoch"] as? NSNumber)?.uint64Value,
          invalidated == epochBefore,
          newEpoch == epochBefore + 1,
          backend.state.withLock({ $0.cancelCalls }) == 1 else {
        throw AgentError("desktop_stop did not bump epoch or cancel in-flight work.")
    }

    // Pre-stop token2 must now be rejected.
    let (_, postStopPayload, postStopErr) = try await toolCall(16, name: "desktop_click", arguments: [
        "observation_token": token2,
        "label": "Export PDF"
    ])
    guard postStopErr, postStopPayload["ok"] as? Bool == false else {
        throw AgentError("Pre-stop observation_token was still accepted after desktop_stop.")
    }
}

// MARK: - Config Snippet Tests

private func checkMCPConfigSnippets() throws {
    let fixtureBin = MCPConfigPrinter.defaultAppBinaryPath

    for jsonTarget in ["claude", "cursor", "gemini"] {
        let rendered = try MCPConfigPrinter.render(target: jsonTarget, binaryPath: fixtureBin)
        guard let obj = try JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any],
              let servers = obj["mcpServers"] as? [String: Any],
              let slipstream = servers["slipstream"] as? [String: Any],
              slipstream["command"] as? String == fixtureBin,
              slipstream["args"] as? [String] == ["mcp"] else {
            throw AgentError("--print-config \(jsonTarget) produced invalid MCP JSON config.")
        }
    }

    let codexToml = try MCPConfigPrinter.render(target: "codex", binaryPath: fixtureBin)
    guard codexToml.contains("[mcp_servers.slipstream]"),
          codexToml.contains("command = \"\(fixtureBin)\""),
          codexToml.contains("args = [\"mcp\"]") else {
        throw AgentError("--print-config codex produced invalid TOML config.")
    }

    let allSnippets = try MCPConfigPrinter.render(target: "all", binaryPath: fixtureBin)
    guard allSnippets.contains("Claude Code"),
          allSnippets.contains("Cursor"),
          allSnippets.contains("Codex"),
          allSnippets.contains(fixtureBin) else {
        throw AgentError("--print-config all is missing expected client sections.")
    }
}

// MARK: - Doctor Report & Zero-Secret-Leak Tests

private func checkDoctorReportBuilder() throws {
    let canaryDeepSeek = "sk-canary-DEEPSEEK-998877665544"
    let canaryOpenRouter = "sk-or-canary-OPENROUTER-1122334455"
    let report = DoctorReport.buildOfflineForTest(
        environment: [
            "DEEPSEEK_API_KEY": canaryDeepSeek,
            "OPENROUTER_API_KEY": canaryOpenRouter
        ],
        keychainConfigured: false,
        keychainNeedsResave: false,
        holoOnline: false
    )

    // Verify all 6 macOS permissions are reported with remediation hints.
    let permIDs = Set(report.permissions.map(\.id))
    let expectedPerms: Set<String> = [
        "screenRecording", "accessibility", "postEvents",
        "listenEvents", "microphone", "speechRecognition"
    ]
    guard permIDs == expectedPerms,
          report.permissions.allSatisfy({ !$0.remediation.isEmpty }) else {
        throw AgentError("DoctorReport is missing one or more of the 6 macOS permissions or remediation hints.")
    }

    // Verify optional Holo offline is marked optional and does NOT fail the report.
    guard report.holoHelper.optional == true,
          report.holoHelper.status == .warn,
          report.summary.failCount == 0,
          report.summary.status != "action_required" else {
        throw AgentError("Optional offline Holo helper must warn without failing DoctorReport.")
    }

    // Verify synthetic coordinate conversion & action parser check passed.
    guard report.syntheticCheck.status == .pass,
          report.syntheticCheck.coordinateConversionPassed,
          report.syntheticCheck.actionParserPassed else {
        throw AgentError("DoctorReport synthetic coordinate/parser check failed: \(report.syntheticCheck.detail)")
    }

    // Verify credentials detected without leaking ANY secret characters.
    guard report.credentials.anyCloudConfigured,
          report.credentials.providers.first(where: { $0.envVar == "DEEPSEEK_API_KEY" })?.configured == true,
          report.credentials.providers.first(where: { $0.envVar == "OPENROUTER_API_KEY" })?.configured == true else {
        throw AgentError("DoctorReport failed to detect configured cloud credentials.")
    }

    let json = try report.renderJSON()
    let terminal = report.renderTerminal()

    // Ensure valid JSON with all required diagnostic sections.
    guard let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
        throw AgentError("DoctorReport.renderJSON() did not produce valid JSON.")
    }
    let requiredKeys = [
        "hardware", "permissions", "functionalAX", "screenCaptureKit",
        "holoHelper", "credentials", "syntheticCheck", "summary"
    ]
    for key in requiredKeys where parsed[key] == nil {
        throw AgentError("DoctorReport JSON is missing required section '\(key)'.")
    }

    // Strict zero-secret-leak assertion across both JSON and terminal renderers.
    for canary in [canaryDeepSeek, canaryOpenRouter, "998877665544", "1122334455"] {
        guard !json.contains(canary), !terminal.contains(canary) else {
            throw AgentError("SECURITY FAILURE: DoctorReport leaked secret material!")
        }
    }
}
