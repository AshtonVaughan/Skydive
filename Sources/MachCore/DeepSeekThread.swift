import Foundation
import MachShared
import Synchronization

/// One goal owns the entire prompt, including the protocol, standing memory,
/// matched skills and preferences. Only the observation changes between calls.
package final class DeepSeekThread: Sendable {
    private struct TurnEntry: Sendable {
        let userSummary: String
        let assistantLines: [String]
    }

    private let systemPromptStorage: Mutex<String>
    package var systemPrompt: String { systemPromptStorage.withLock { $0 } }
    package let maxLiveImages: Int
    private let history = Mutex<[TurnEntry]>([])

    package init(systemPrompt: String, maxLiveImages: Int = 2) {
        self.systemPromptStorage = Mutex(systemPrompt)
        self.maxLiveImages = max(0, maxLiveImages)
    }

    package func updateSystemPrompt(_ prompt: String) {
        systemPromptStorage.withLock { $0 = prompt }
    }

    /// Commit after observing the outcome. Committed turns use an immutable,
    /// append-only compact representation so prior message prefixes never mutate
    /// in-place and DeepSeek's KV prefix cache stays warm across turns.
    package func commitTurn(userSummary: String, stateJSON: String, imageJPEG: Data? = nil,
                            zoomJPEG: Data? = nil, assistantLines: [String]) {
        _ = (stateJSON, imageJPEG, zoomJPEG)
        let entry = TurnEntry(userSummary: userSummary, assistantLines: assistantLines)
        history.withLock { turns in
            turns.append(entry)
            if turns.count > 16 { turns.removeFirst() }
        }
    }

    /// The same bytes used by the transport, without any credential lookup.
    package func requestBody(nextStateJSON: String, nextImageJPEG: Data? = nil, zoomImageJPEG: Data? = nil,
                             model: PlanningModel = .flash, openRouter: Bool = false) throws -> Data {
        let body = try buildRequestBody(nextStateJSON: nextStateJSON, nextImageJPEG: nextImageJPEG,
                                        zoomImageJPEG: zoomImageJPEG, model: model, openRouter: openRouter)
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func buildRequestBody(nextStateJSON: String, nextImageJPEG: Data?, zoomImageJPEG: Data?,
                                  model: PlanningModel, openRouter: Bool) throws -> [String: Any] {
        let turns = history.withLock { $0 }
        let slots = maxLiveImages
        // Current observation carries up to `maxLiveImages` live images (primary + optional zoom).
        func currentContent(_ text: String, primary: String?, detail: String?) -> Any {
            let images = [primary, detail].compactMap { $0 }.prefix(slots)
            guard !images.isEmpty else { return text }
            var blocks: [[String: Any]] = [["type": "text", "text": text]]
            for jpeg in images {
                blocks.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg]])
            }
            return blocks
        }

        let primary = slots > 0 ? (nextImageJPEG ?? zoomImageJPEG)?.base64EncodedString() : nil
        let detail = slots > 1 && nextImageJPEG != nil ? zoomImageJPEG?.base64EncodedString() : nil
        let current = currentContent(nextStateJSON, primary: primary, detail: detail)

        // Append-only chronological prefix: system prompt + stable committed turns + current observation.
        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        for turn in turns {
            messages.append(["role": "user", "content": "[Frame omitted] " + turn.userSummary])
            messages.append(["role": "assistant", "content": turn.assistantLines.joined(separator: "\n")])
        }
        messages.append(["role": "user", "content": current])

        // Keep routing, thinking mode and output limits in the shared planner.
        let template = try DeepSeekCloudBrain.requestBody(prompt: "", context: nil, crop: nil,
                                                          model: model, stateJSON: nil, openRouter: openRouter)
        guard var body = try JSONSerialization.jsonObject(with: template) as? [String: Any] else {
            throw Failure.invalidRequest
        }
        body["messages"] = messages
        return body
    }

    // MARK: - Transport

    private enum Failure: LocalizedError {
        case missingKey, invalidRequest, invalidStream, http(Int)

        var errorDescription: String? {
            switch self {
            case .missingKey: "Set an API key in Settings or the environment before planning."
            case .invalidRequest: "The observation or planning request is invalid."
            case .invalidStream: "The planning stream ended without a complete reply."
            case .http(let status): "The planning request returned HTTP \(status)."
            }
        }
    }

    private enum Route: String, CaseIterable {
        case direct, openRouter

        var account: String {
            self == .direct ? DeepSeekKeychain.account : rawValue.uppercased() + "_API_KEY"
        }

        var endpoint: URL? {
            // Both service names are fixed by their credential accounts.
            let service = account.prefix { $0 != "_" }.lowercased()
            let base = self == .direct ? "api.\(service).com" : "\(service).ai/api/v1"
            return URL(string: "https://\(base)/chat/completions")
        }
    }

    private static func credentials() async throws -> (Route, String) {
        // A noninteractive Keychain read can still block. A cancelled turn
        // can stop awaiting the lookup without waiting for that read to exit.
        let lookup = AsyncStream<(Route, String)> { result in
            DispatchQueue.global(qos: .utility).async {
                defer { result.finish() }
                let environment = ProcessInfo.processInfo.environment
                let app = Bundle.main.bundlePath.hasSuffix(".app")
                for route in Route.allCases {
                    let override = DeepSeekKeychain.sanitized(environment[route.account])
                    let key = app ? DeepSeekKeychain.read(account: route.account) ?? override
                                  : override ?? DeepSeekKeychain.read(account: route.account)
                    if let key {
                        result.yield((route, key))
                        return
                    }
                }
            }
        }
        for await credential in lookup { return credential }
        try Task.checkCancellation()
        throw Failure.missingKey
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 120
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
    }()

    private static func transient(_ error: any Error) -> Bool {
        if case Failure.http(let status) = error { return status == 429 || (500...504).contains(status) }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return true
        default: return false
        }
    }

    /// The first attached image defines the coordinate system. An optional
    /// second image supplies detail only. Buffer the entire plan until [DONE],
    /// while optionally notifying `onAction` at raw TTFT as each action streams in.
    package func sendTurn(stateJSON: String, crop: DeepSeekCloudBrain.Crop? = nil,
                          zoomCrop: DeepSeekCloudBrain.Crop? = nil, context: StructuredDesktopContext,
                          model: PlanningModel = .flash,
                          onAction: (@Sendable (DesktopAction) -> Void)? = nil) async throws -> DeepSeekCloudBrain.Reply {
        try Task.checkCancellation()
        guard context.visibleElements.allSatisfy({ context.element($0.id) != nil }),
              (try? JSONSerialization.jsonObject(with: Data(stateJSON.utf8))) is [String: Any]
        else { throw Failure.invalidRequest }

        let (route, key) = try await Self.credentials()
        try Task.checkCancellation()
        guard let url = route.endpoint else { throw Failure.invalidRequest }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = model.thinkingEnabled ? 60 : 25
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try requestBody(nextStateJSON: stateJSON, nextImageJPEG: crop?.jpeg,
                                           zoomImageJPEG: zoomCrop?.jpeg, model: model, openRouter: route == .openRouter)
        let rect = maxLiveImages > 0 ? (crop ?? zoomCrop)?.pixelRect : nil

        for attempt in 0...1 {
            try Task.checkCancellation()
            var actions = [DesktopAction]()
            do {
                let start = MachClock.nowNanos()
                let (bytes, response) = try await Self.session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse else { throw Failure.invalidStream }
                guard (200..<300).contains(http.statusCode) else { throw Failure.http(http.statusCode) }
                var decoder = ActionDecoder(planning: true)
                var firstActionMs: Double?
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    for action in try decoder.receive(line, elapsedMs: MachClock.elapsedMs(since: start)) {
                        let resolved = try DeepSeekCloudBrain.resolveModelAction(action, context: context, imageRect: rect)
                        if firstActionMs == nil { firstActionMs = MachClock.elapsedMs(since: start) }
                        actions.append(resolved)
                        onAction?(resolved)
                    }
                    if decoder.ended {
                        guard let ttft = decoder.ttftMs, let firstActionMs else { throw Failure.invalidStream }
                        let timing = DeepSeekCloudBrain.Timing(ttftMs: ttft, firstActionMs: firstActionMs,
                                                               totalMs: MachClock.elapsedMs(since: start))
                        return DeepSeekCloudBrain.Reply(actions: actions, timing: timing)
                    }
                }
                if decoder.canFinishAtEOF {
                    for action in try decoder.finishEOF() {
                        let resolved = try DeepSeekCloudBrain.resolveModelAction(action, context: context, imageRect: rect)
                        if firstActionMs == nil { firstActionMs = MachClock.elapsedMs(since: start) }
                        actions.append(resolved)
                        onAction?(resolved)
                    }
                    if decoder.ended, let ttft = decoder.ttftMs, let firstActionMs {
                        let timing = DeepSeekCloudBrain.Timing(ttftMs: ttft, firstActionMs: firstActionMs,
                                                               totalMs: MachClock.elapsedMs(since: start))
                        return DeepSeekCloudBrain.Reply(actions: actions, timing: timing)
                    }
                }
                throw Failure.invalidStream
            } catch where attempt == 0 && actions.isEmpty && Self.transient(error) {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        throw Failure.invalidStream
    }
}
