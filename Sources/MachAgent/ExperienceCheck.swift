import CoreVideo
import Foundation
import MachCore

/// Cache checks use a memory-only JSON round trip and a real BGRA buffer.
func checkExperience() throws {
    let frame = CGRect(x: 100, y: 200, width: 640, height: 480)
    func window(_ rect: CGRect, bundle: String = "test.mach", title: String = " Demo   Form ") -> DesktopContext {
        DesktopContext(appPID: 50, windowID: 11, frame: rect, title: title, appBundleId: bundle)
    }
    func button(_ context: DesktopContext, title: String = "Submit", dx: CGFloat = 0) -> TrackedObject {
        let box = CGRect(x: context.frame.minX + 65 + dx, y: context.frame.minY + 42, width: 70, height: 24)
        return TrackedObject(in: context, role: "AXButton", text: title, frame: box, confidence: 1)
    }
    let context = window(frame)
    let key = ExperienceCache.Key(context: context, prompt: "Click Submit")
    let target = button(context)
    var cache = ExperienceCache()
    cache.remember(prompt: "  CLICK\t submit ", context: context, point: target.activationPoint,
                   item: target, visualHash: nil, latencyMs: 53)
    let moved = window(frame.offsetBy(dx: 25, dy: -51), title: "demo form")
    guard cache[ExperienceCache.Key(context: window(frame, bundle: "other"), prompt: "Click Submit")] == nil,
          cache[ExperienceCache.Key(context: window(frame, title: "Other"), prompt: "Click Submit")] == nil,
          cache[ExperienceCache.Key(context: context, prompt: "Click Cancel")] == nil,
          let hit = cache.reuse(key, in: moved, live: button(moved), hash: nil),
          hit.relativeWindowPoint == CGPoint(x: 100, y: 54), hit.action == .click(225, 203),
          hit.hitCount == 1, hit.lastVerifiedNs > 0, hit.originalLatencyMs == 53 else {
        throw AgentError("Experience identity, normalization or window-relative remapping failed.")
    }
    var restored = ExperienceCache()
    restored.restore(try cache.encoded())
    let resized = window(frame.insetBy(dx: 10, dy: 10))
    guard let entry = restored[key], entry.hitCount == 1,
          !entry.verifies(in: resized, live: button(resized), hash: nil),
          !entry.verifies(in: moved, live: nil, hash: nil),
          !entry.verifies(in: moved, live: button(moved, title: "Delete"), hash: nil),
          restored.reuse(key, in: moved, live: button(moved, dx: 5), hash: nil) == nil,
          restored[key] == nil else { throw AgentError("Stale AX experience was retained.") }

    var storage: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &storage) == kCVReturnSuccess,
          let buffer = storage else { throw AgentError("Cannot allocate experience fixture.") }
    func fingerprint(_ value: UInt8) throws -> String? {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw AgentError("Cannot write experience fixture.")
        }
        let size = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = CVPixelBufferGetBaseAddress(buffer)!
        memset(pixels, 0, 64 * size)
        memset(pixels.advanced(by: size * 32 + 32 * 4), Int32(value), 4)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return ExperienceCache.patchHash(buffer, area: CGRect(x: 0, y: 0, width: 64, height: 64),
                                          x: 32, y: 32, radius: 24)
    }
    guard try fingerprint(0) == nil, let baseline = try fingerprint(255),
          let changed = try fingerprint(254), baseline != changed else {
        throw AgentError("Visual digest did not distinguish a pixel change or accepted empty padding.")
    }
    cache.remember(prompt: "Click submit", context: context, point: target.activationPoint, item: nil,
                   visualHash: baseline, latencyMs: 150)
    guard cache.reuse(key, in: context, live: nil, hash: try fingerprint(255))?.action == .click(200, 254),
          cache.reuse(key, in: context, live: nil, hash: changed) == nil, cache[key] == nil else {
        throw AgentError("Visual experience failed reuse or invalidation.")
    }
    print("Experience checks passed for AX and visual hits, JSON, moved windows and stale targets.")
}
