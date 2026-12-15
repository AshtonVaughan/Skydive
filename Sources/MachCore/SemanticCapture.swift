import AppKit
import MachShared
import Metal
import Synchronization

/// Use a dedicated worker for bounded ScreenCaptureKit waits, so neither
/// the recognizer nor the Swift cooperative executor waits for a video frame.
struct SemanticCapture {
    let stream: ScreenCapturePipeline
    let frame: CapturedFrame

    static func open(_ context: DesktopContext) async throws -> Self {
        guard CGPreflightScreenCaptureAccess(), context.windowID != kCGNullWindowID,
              let device = MTLCreateSystemDefaultDevice() else { throw DesktopStateEngine.Failure.offDisplay }
        let stream = try ScreenCapturePipeline(device: device, retainLatest: true)
        try await stream.start(windowID: context.windowID, fps: 60)
        do {
            let first: CapturedFrame? = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try stream.nextFrame(timeoutMs: 1_500) })
                }
            }
            try Task.checkCancellation()
            guard let first, first.windowID == context.windowID,
                  try DesktopStateEngine.frontmost() == context else { throw DesktopStateEngine.Failure.staleWindow }
            return SemanticCapture(stream: stream, frame: first)
        } catch {
            await stream.stop()
            throw error
        }
    }
}

/// Once Holo has located a target, the serial worker owns its Metal engine
/// and updates a single session-local anchor. Only the small template persists.
final class GroundFollow: Sendable {
    let context: DesktopContext
    var latest: CapturedFrame? { capture.latest }
    private let capture: ScreenCapturePipeline
    private let stopped = Atomic(false)
    private let queue = DispatchQueue(label: "mach.visual-follow", qos: .userInteractive)

    init(context: DesktopContext, capture: ScreenCapturePipeline) {
        self.context = context
        self.capture = capture
    }

    func stop() async {
        stopped.store(true, ordering: .releasing)
        await capture.stop()
    }

    /// A coarse neural point can land on plain padding beside a control.
    /// Only refine such points, never move a prediction off a detailed glyph.
    @available(macOS 26.0, *)
    static func refined(_ pixel: CGPoint, frame: CapturedFrame, engine: MetalPerceptionEngine) throws -> CGPoint {
        let texture = frame.pixelBuffer
        guard CVPixelBufferLockBaseAddress(texture, .readOnly) == kCVReturnSuccess else { return pixel }
        let uniform: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(texture, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(texture) else { return false }
            let stride = CVPixelBufferGetBytesPerRow(texture)
            let box = CGRect(x: pixel.x-6, y: pixel.y-6, width: 13, height: 13).intersection(frame.contentPixels)
            let center = base.advanced(by: Int(pixel.y)*stride + Int(pixel.x)*4).assumingMemoryBound(to: UInt8.self)
            for y in Int(box.minY)..<Int(box.maxY) {
                let row = base.advanced(by: y*stride).assumingMemoryBound(to: UInt8.self)
                for x in Int(box.minX)..<Int(box.maxX) {
                    for c in 0..<3 where abs(Int(row[4*x+c]) - Int(center[c])) > 20 { return false }
                }
            }
            return true
        }()
        guard uniform else { return pixel }
        let radius = min(320, max(192, frame.contentPixels.width * 0.2))
        let roi = CGRect(x: pixel.x-radius, y: pixel.y-radius, width: 2*radius, height: 2*radius)
            .intersection(frame.contentPixels)
        engine.reset()
        guard let target = try engine.detect(in: frame.texture, content: roi).target else { return pixel }
        let box = target.bounds
        let distance = hypot(pixel.x - target.clickPoint.x, pixel.y - target.clickPoint.y)
        // A nonrectangular object can still have background pixels inside
        // its bounding box. Use the foreground coordinate from its mask.
        guard Double(target.pixelCount) > 0.4 * box.width * box.height,
              distance <= min(radius/2, max(box.width, box.height)) else { return pixel }
        return target.clickPoint
    }

    @available(macOS 26.0, *)
    func begin(frame: CapturedFrame, pixel: CGPoint, label: String,
               state: PersistentDesktopState, push: Bool) throws -> (item: TrackedObject, visualHash: String?)? {
        let engine = try MetalPerceptionEngine(device: frame.texture.device)
        let tracker = GroundedTemplateTracker(engine: engine)
        let anchor = try Self.refined(pixel, frame: frame, engine: engine)
        try tracker.register(frame: frame, pixelPoint: anchor)
        // Inference can span many video frames. Check the patch against the
        // newest surface before publishing a coordinate for the first time.
        let latest = try capture.nextFrame(timeoutMs: 0) ?? frame
        guard latest.screenFrame == frame.screenFrame,
              let hit = try tracker.track(frame: latest), hit.confidence >= 0.72 else { return nil }
        let object = TrackedObject(in: context, role: "Grounded", text: label,
                                   frame: hit.screenBounds, confidence: Float(hit.confidence),
                                   activationPoint: hit.screenPoint)
        // Bind the reference to the same frame the GPU just verified.
        let digest = ExperienceCache.fingerprint(latest, at: hit.screenPoint, in: context)
        state.register(object, in: context)
        let original = frame.screenFrame
        let id = object.id
        queue.async { [self] in
            defer {
                state.refresh(id, match: nil, in: context)
                Task { await capture.stop() }
            }
            var lastCheck = MachClock.nowNanos()
            var samples: [Double] = []
            while !stopped.load(ordering: .acquiring) {
                if MachClock.elapsedMs(since: lastCheck) > 250 {
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == context.appPID else { break }
                    lastCheck = MachClock.nowNanos()
                }
                do {
                    let keepTracking = try autoreleasepool {
                        guard let current = try capture.nextFrame(timeoutMs: 50) else { return true }
                        guard !stopped.load(ordering: .acquiring), current.screenFrame == original,
                              let match = try tracker.track(frame: current), match.confidence >= 0.72,
                              state.refresh(id, match: match, in: context) else { return false }
                        if push {
                            samples.append(match.gpuMs)
                            if samples.count == 60 {
                                let stats = LatencyStats.compute(from: samples)
                                samples.removeAll(keepingCapacity: true)
                                DashboardClient.shared.postAsync(path: "/api/pipeline/obj-track", payload: [
                                    "measuredMs": stats.meanMs, "note": "Metal SAD, p95 \(stats.p95Ms) ms, 60 frames"
                                ])
                            }
                        }
                        return true
                    }
                    if !keepTracking { break }
                } catch { break }
            }
        }
        return (object, digest)
    }
}

/// A short window of zero-copy access for repeated OCR and vision actions.
/// The stream stops on replacement, application switch or idle timeout.
final class VisualPreview: Sendable {
    let context: DesktopContext
    private let stream: ScreenCapturePipeline
    private let expiry: Task<Void, Never>

    init(_ stream: ScreenCapturePipeline, in context: DesktopContext) {
        self.stream = stream
        self.context = context
        expiry = Task {
            for _ in 0..<60 {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { break }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == context.appPID else { break }
            }
            await stream.stop()
        }
    }

    var latest: CapturedFrame? { stream.latest }
    deinit { expiry.cancel() }
}
