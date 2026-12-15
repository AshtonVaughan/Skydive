import CoreVideo
import Foundation
import ImageIO
import MachCore
import MachShared

/// Inspect the production HTTP payload and JPEG headers without contacting Holo.
func checkGroundingPayloads() throws {
    var storage: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, 1610, 914, kCVPixelFormatType_32BGRA, nil, &storage) == kCVReturnSuccess,
          let buffer = storage, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
        throw AgentError("Cannot allocate the grounding fixture.")
    }
    if let pixels = CVPixelBufferGetBaseAddress(buffer) {
        memset(pixels, 255, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    let content = CGRect(x: 5, y: 7, width: 1600, height: 900)
    let client = LocalGroundingClient(baseURL: "http://127.0.0.1:4790")
    let prompt = "Click the test control"
    func check(_ request: URLRequest, mode: String, maxSide: Int, width: Int, height: Int) throws {
        guard request.httpMethod == "POST", request.url?.path == "/ground",
              let body = request.httpBody,
              let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["prompt"] as? String == prompt, json["mode"] as? String == mode,
              json["max_side"] as? Int == maxSide, json["width"] as? Int == 1600, json["height"] as? Int == 900,
              (json["crop_size"] as? Int) == (mode == "foveated" ? 384 : nil),
              let encoded = json["image_b64"] as? String, let jpeg = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              header[kCGImagePropertyPixelWidth] as? Int == width, header[kCGImagePropertyPixelHeight] as? Int == height
        else { throw AgentError("Unexpected \(mode) grounding payload for max_side \(maxSide).") }
    }
    try check(client.groundingRequest(prompt: prompt, buffer: buffer, content: content),
              mode: "single", maxSide: 1280, width: 1280, height: 720)
    try check(client.groundingRequest(prompt: prompt, buffer: buffer, content: content, mode: .foveated),
              mode: "foveated", maxSide: 1280, width: 1600, height: 900)
    try check(client.groundingRequest(prompt: prompt, buffer: buffer, content: content, maxSide: 720, mode: .single),
              mode: "single", maxSide: 720, width: 720, height: 405)
    guard (try? client.groundingRequest(prompt: prompt, buffer: buffer, content: content, maxSide: 0)) == nil
    else { throw AgentError("An invalid grounding size was accepted.") }

    func reply(_ mode: String, requested: GroundingMode,
               crop: [Int]? = nil, x: Int = 480) throws -> GroundingResult {
        var fields: [String: Any] = ["ok": true, "mode": mode, "x": x, "y": 110,
                                     "ttft_ms": 83, "total_ms": 241, "raw": "{}"]
        if let crop {
            fields["crop_rect"] = crop
            fields["coarse_ms"] = 143
            fields["fine_ms"] = 98
        }
        return try LocalGroundingClient.resolve(JSONSerialization.data(withJSONObject: fields),
                                                content: content, mode: requested, start: MachClock.nowNanos())
    }
    let single = try reply("single", requested: .defaultMode)
    let refined = try reply("foveated", requested: .foveated, crop: [216, 0, 512, 256])
    guard single.mode == .single, single.pixelPoint == CGPoint(x: 485, y: 117),
          refined.pixelPoint == single.pixelPoint, refined.coarseMs == 143, refined.fineMs == 98,
          !refined.usedCoarseFallback, try reply("foveated-coarse-fallback", requested: .foveated).usedCoarseFallback,
          (try? reply("single", requested: .foveated)) == nil,
          (try? reply("foveated", requested: .single)) == nil,
          (try? reply("foveated", requested: .foveated, x: 1600)) == nil,
          (try? reply("foveated", requested: .foveated, crop: [0, 0, 384, 384])) == nil else {
        throw AgentError("Grounding response mode, crop or coordinate checks failed.")
    }
    print("Grounding checks passed for Holo single by default at 1280×720, foveated opt-in, fallback and surface offsets.")
}
