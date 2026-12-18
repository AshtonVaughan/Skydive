import CoreImage
import CoreVideo
import Foundation
import ImageIO
import MachShared
import Metal

public enum GroundingMode: String, Sendable, CaseIterable, Codable {
    case single, foveated

    /// Keep the full layout in view by default. Crop refinement is experimental.
    public static let defaultMode: GroundingMode = .single
}

public enum GroundingCoordSpace: String, Sendable, Codable, Equatable {
    case px
    case norm1000 = "norm_1000"
}

public struct GroundingResult: Sendable {
    /// Top-left pixel coordinates in the original texture, including any surface padding.
    public let pixelPoint: CGPoint
    public let latencyMs: Double
    public let serverMs: Double
    public let ttftMs: Double
    public let mode: GroundingMode
    public let usedCoarseFallback: Bool
    public let coarseMs: Double?
    public let fineMs: Double?
    public let model: String
    public let raw: String
}

private struct GroundingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class GroundingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// One reusable, ephemeral HTTP connection pool. No image, prompt, cookie or
/// credential is cached on disk. A local request never follows a redirect.
public struct LocalGroundingClient: Sendable {
    public static let defaultMaxSide = 1280

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: GroundingDelegate(), delegateQueue: nil)
    }()

    private let baseURL: String
    private let localOnly: Bool

    public init(baseURL: String = ProcessInfo.processInfo.environment["HOLO_SERVER_URL"]
                    ?? "http://127.0.0.1:4790", localOnly: Bool = true) {
        self.baseURL = baseURL
        self.localOnly = localOnly
    }

    var isLoopback: Bool {
        guard let host = URLComponents(string: baseURL)?.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)
    }

    private func request(_ endpoint: String) throws -> URLRequest {
        guard var parts = URLComponents(string: baseURL),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 80) else {
            throw GroundingError("Invalid HOLO_SERVER_URL.")
        }
        if localOnly {
            // Canonicalize localhost to a literal, avoiding any name resolution.
            switch host {
            case "127.0.0.1", "localhost": parts.host = "127.0.0.1"
            case "[::1]", "::1": parts.host = "[::1]"
            default: throw GroundingError("Local grounding requires a loopback HOLO_SERVER_URL.")
            }
        }
        guard let url = parts.url else { throw GroundingError("Invalid HOLO_SERVER_URL.") }
        var request = URLRequest(url: url.appendingPathComponent(endpoint))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw GroundingError("Holo returned HTTP \(code).")
        }
        try Task.checkCancellation()
        return data
    }

    package struct Health: Decodable, Sendable {
        let ok, ready: Bool
        let activeMemoryGB: Double?

        private enum CodingKeys: String, CodingKey {
            case ok, ready
            case activeMemoryGB = "active_memory_gb"
        }
    }

    func healthReport() async throws -> Health {
        var req = try request("health")
        req.timeoutInterval = 0.75
        let data = try await send(req)
        return try JSONDecoder().decode(Health.self, from: data)
    }

    public func health() async -> Bool {
        guard let status = try? await healthReport() else { return false }
        return status.ok && status.ready
    }

    public func ground(prompt: String, frame: CapturedFrame, maxSide: Int = Self.defaultMaxSide,
                       mode: GroundingMode = .defaultMode,
                       redactionPixelRects: [CGRect] = []) async throws -> GroundingResult {
        // A resized window can have a fractional inset. Use only whole content
        // pixels so the JPEG and the server's integer dimensions stay aligned.
        let rect = frame.contentPixels
        let content = CGRect(x: ceil(rect.minX), y: ceil(rect.minY),
                             width: floor(rect.maxX) - ceil(rect.minX),
                             height: floor(rect.maxY) - ceil(rect.minY))
        guard content.size.width > 0, content.size.height > 0 else {
            throw GroundingError("The captured content is too small to ground.")
        }
        return try await ground(prompt: prompt, buffer: frame.pixelBuffer, content: content,
                                maxSide: maxSide, mode: mode, redactionPixelRects: redactionPixelRects)
    }

    public func ground(prompt: String, pixelBuffer: CVPixelBuffer, maxSide: Int = Self.defaultMaxSide,
                       mode: GroundingMode = .defaultMode,
                       redactionPixelRects: [CGRect] = []) async throws -> GroundingResult {
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer),
                            height: CVPixelBufferGetHeight(pixelBuffer))
        return try await ground(prompt: prompt, buffer: pixelBuffer, content: bounds,
                                maxSide: maxSide, mode: mode, redactionPixelRects: redactionPixelRects)
    }

    private struct Query: Encodable {
        let prompt: String
        let imageB64: Data
        let width, height, maxSide: Int
        let mode: GroundingMode
        let cropSize: Int?
    }

    private struct Reply: Decodable {
        let ok: Bool
        let coordSpace: String?
        let x, y: Int?
        let normX, normY: Double?
        let totalMs, ttftMs: Double
        let mode: String
        let coarseMs, fineMs: Double?
        let cropRect: [Int]?
        let raw: String
        let model: String?
    }

    package func groundingRequest(prompt: String, buffer: CVPixelBuffer, content: CGRect,
                                  maxSide: Int = Self.defaultMaxSide, mode: GroundingMode = .defaultMode,
                                  redactionPixelRects: [CGRect] = []) throws -> URLRequest {
        var req = try request("ground")
        guard maxSide > 0, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GroundingError("Grounding needs a prompt and positive image size.")
        }
        guard content.integral == content, !content.isEmpty,
              let width = Int(exactly: content.width), let height = Int(exactly: content.height) else {
            throw GroundingError("Grounding needs a nonempty rectangular region of whole pixels.")
        }
        // Only a single pass can downscale before upload. Foveated inference
        // needs every native pixel for the server's second, cropped pass.
        let jpeg = try Self.encode(buffer, content: content, maxSide: mode == .single ? maxSide : nil,
                                   redactionPixelRects: redactionPixelRects)
        // The server interprets width and height as the original coordinate
        // space. Its x and y have already been mapped back from inference size.
        let query = Query(prompt: prompt, imageB64: jpeg, width: width, height: height, maxSide: maxSide, mode: mode,
                          cropSize: mode == .foveated ? 384 : nil)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .withoutEscapingSlashes
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(query)
        return req
    }

    private func ground(prompt: String, buffer: CVPixelBuffer, content: CGRect,
                        maxSide: Int, mode: GroundingMode,
                        redactionPixelRects: [CGRect] = []) async throws -> GroundingResult {
        let start = MachClock.nowNanos()
        try Task.checkCancellation()
        let req = try groundingRequest(prompt: prompt, buffer: buffer, content: content,
                                       maxSide: maxSide, mode: mode, redactionPixelRects: redactionPixelRects)
        let data = try await send(req)
        return try Self.resolve(data, content: content, mode: mode, start: start)
    }

    package static func resolve(_ data: Data, content: CGRect, mode: GroundingMode,
                                start: UInt64) throws -> GroundingResult {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let reply = try decoder.decode(Reply.self, from: data)
        let fallback = mode == .foveated && reply.mode == "foveated-coarse-fallback"
        guard reply.mode == mode.rawValue || fallback else {
            throw GroundingError("Holo did not use the requested grounding mode.")
        }
        let coordSpace: GroundingCoordSpace
        if let rawSpace = reply.coordSpace {
            guard let parsed = GroundingCoordSpace(rawValue: rawSpace) else {
                throw GroundingError("Holo returned an unsupported coordinate space.")
            }
            coordSpace = parsed
        } else {
            // Safe fallback for older holo_server.py instances that omit coord_space.
            coordSpace = .px
        }
        guard reply.ok, let rawX = reply.x, let rawY = reply.y,
              let width = Int(exactly: content.width), let height = Int(exactly: content.height),
              width > 0, height > 0,
              [reply.totalMs, reply.ttftMs, reply.coarseMs, reply.fineMs].compactMap({ $0 }).allSatisfy({ $0 >= 0 }),
              [reply.normX, reply.normY].compactMap({ $0 }).allSatisfy({ (0...1).contains($0) }) else {
            throw GroundingError("Holo did not return a valid point in the captured content.")
        }
        let x: Int
        let y: Int
        switch coordSpace {
        case .px:
            guard rawX >= 0, rawX < width, rawY >= 0, rawY < height else {
                throw GroundingError("Holo did not return a valid point in the captured content.")
            }
            x = rawX
            y = rawY
        case .norm1000:
            guard (0...1000).contains(rawX), (0...1000).contains(rawY) else {
                throw GroundingError("Holo did not return a valid norm_1000 coordinate.")
            }
            x = max(0, min(width - 1, Int((Double(rawX) / 1000.0 * Double(width)).rounded())))
            y = max(0, min(height - 1, Int((Double(rawY) / 1000.0 * Double(height)).rounded())))
        }
        if let crop = reply.cropRect {
            // Coordinates already include the server's crop offset. Add
            // only the surface padding when producing the final pixel point.
            guard crop.count == 4, crop[0] >= 0, crop[1] >= 0, crop[2] > 0, crop[3] > 0,
                  crop[2] <= width - crop[0], crop[3] <= height - crop[1],
                  (0..<crop[2]).contains(x - crop[0]), (0..<crop[3]).contains(y - crop[1]) else {
                throw GroundingError("Holo returned an inconsistent refinement crop.")
            }
        }
        return GroundingResult(pixelPoint: CGPoint(x: content.minX + CGFloat(x), y: content.minY + CGFloat(y)),
                               latencyMs: MachClock.elapsedMs(since: start), serverMs: reply.totalMs,
                               ttftMs: reply.ttftMs, mode: mode, usedCoarseFallback: fallback,
                               coarseMs: reply.coarseMs, fineMs: reply.fineMs, model: reply.model ?? "Holo", raw: reply.raw)
    }

    private static func encode(_ buffer: CVPixelBuffer, content: CGRect, maxSide: Int?,
                               redactionPixelRects: [CGRect] = []) throws -> Data {
        do {
            return try ObservationImage.encodedMaskedJPEG(
                buffer,
                bounds: content,
                redactionPixelRects: redactionPixelRects,
                maxDimension: maxSide.map(CGFloat.init),
                quality: 0.82
            )
        } catch {
            throw GroundingError("Failed to encode the Holo JPEG.")
        }
    }
}
