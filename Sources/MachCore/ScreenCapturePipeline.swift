import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import MachShared
import Metal
import ScreenCaptureKit
import Synchronization

/// A read-only view of one ScreenCaptureKit surface. Keep the frame alive until
/// the last GPU command reading its texture finishes, including temporal reads.
public struct CapturedFrame {
    public let pixelBuffer: CVPixelBuffer
    public let surface: IOSurface
    public let texture: MTLTexture
    fileprivate let textureOwner: CVMetalTexture

    public let captureNs: UInt64
    /// WindowServer display to callback latency, when reported by the stream.
    public let displayToCaptureMs: Double?
    public let sequence: UInt64
    public let dirtyRects: [CGRect]    // texture pixels since the last consumed frame
    public let contentPixels: CGRect   // excludes padding if the window was resized
    public let scaleFactor: CGFloat
    public let contentScale: CGFloat
    public let windowID: CGWindowID?
    public let screenFrame: CGRect     // global, top-left CG coordinates in points

    public func screenPoint(_ pixel: CGPoint) -> CGPoint {
        CGPoint(
            x: screenFrame.minX + (pixel.x - contentPixels.minX) * screenFrame.width / contentPixels.width,
            y: screenFrame.minY + (pixel.y - contentPixels.minY) * screenFrame.height / contentPixels.height
        )
    }

    public func screenRect(_ pixel: CGRect) -> CGRect {
        CGRect(origin: screenPoint(pixel.origin), size: CGSize(
            width: pixel.width * screenFrame.width / contentPixels.width,
            height: pixel.height * screenFrame.height / contentPixels.height
        ))
    }

    /// SCK captures occluded content. Ask the WindowServer which window
    /// would actually receive a mouse down, then verify the captured geometry.
    /// Bounding-box occlusion alone would reject click-through system overlays.
    public func isClickSafe(at screenPoint: CGPoint) -> Bool {
        guard screenFrame.contains(screenPoint) else { return false }
        let display = CGDisplayBounds(CGMainDisplayID())
        guard let windowID else { return display == screenFrame }
        guard TopmostWindowGuard.topmostWindowID(at: screenPoint) == windowID,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let info = windows.first, info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = rectValue(info[kCGWindowBounds as String]) else { return false }
        return bounds == screenFrame
    }
}

private func rectValue(_ value: Any?) -> CGRect? {
    if let rect = value as? CGRect { return rect }
    if let dictionary = value as? NSDictionary {
        return CGRect(dictionaryRepresentation: dictionary)
    }
    return nil
}

private struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Lifecycle is actor-isolated. The frame consumer runs on its own worker,
/// independent of the actor and the serial ScreenCaptureKit callback queue.
public actor ScreenCapturePipeline {
    private static let overlays = Mutex<Set<CGWindowID>>([])

    public nonisolated static func setOverlayWindowIDs(_ ids: Set<CGWindowID>) {
        overlays.withLock { $0 = ids }
        overlayWindowsDidChange()
    }

    /// Defaults to `.none` so screen shares never expose agent HUDs or overlays.
    /// Set `SLIPSTREAM_RECORDABLE_UI=1` when intentionally recording product demos;
    /// Slipstream's own ScreenCaptureKit filter still excludes this process.
    public nonisolated static var preferredWindowSharingType: NSWindow.SharingType {
        ProcessInfo.processInfo.environment["SLIPSTREAM_RECORDABLE_UI"] == "1" ? .readOnly : .none
    }

    /// Delivered synchronously within this process, including when a panel
    /// is first created during a display capture. Other running agents get
    /// a content-free wakeup to rediscover the list of excluded applications.
    public nonisolated static func overlayWindowsDidChange() {
        NotificationCenter.default.post(name: OverlayChanges.name, object: nil)
        DistributedNotificationCenter.default().postNotificationName(OverlayChanges.name,
            object: String(getpid()), userInfo: nil, deliverImmediately: true)
    }

    private static func excludedApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        let ids = overlays.withLock { $0 }
        let owners = Set(content.windows.compactMap { ids.contains($0.windowID) ? $0.owningApplication?.processID : nil })
        return content.applications.filter {
            $0.processID == getpid() || owners.contains($0.processID) ||
                $0.bundleIdentifier == "com.ashtonvaughan.slipstream" || $0.applicationName == "mach-agent" ||
                $0.applicationName == "Mach Agent" || $0.applicationName == "Slipstream"
        }
    }

    private var filterTask: Task<Void, Never>?
    package private(set) var filterUpdates = 0

    private func refreshDisplay(_ source: SCStream, id: CGDirectDisplayID, revision: UInt64) async throws {
        guard stream === source else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard stream === source else { return }
        guard let display = content.displays.first(where: { $0.displayID == id }) else {
            throw CaptureError("The captured display is no longer connected.")
        }
        let filter = SCContentFilter(display: display, excludingApplications: Self.excludedApplications(in: content),
                                     exceptingWindows: [])
        try await source.updateContentFilter(filter)
        guard stream === source else { return }
        filterUpdates += 1
        output.acceptFilter(revision)
    }

    private func watchOverlays(_ changes: OverlayChanges, source: SCStream, display: CGDirectDisplayID) {
        filterTask = Task { [weak self, changes, output] in
            do {
                for await revision in changes.revisions {
                    guard !Task.isCancelled, let self else { break }
                    try await self.refreshDisplay(source, id: display, revision: revision)
                }
            } catch {
                // A failed filter update must never expose an unfiltered frame.
                output.finish(source, error: error)
            }
        }
    }

    private nonisolated let output: FrameOutput
    private let queue = DispatchQueue(label: "mach.capture", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private var stream: SCStream?
    private var starting = false
    private var generation: UInt64 = 0

    public init(device: MTLDevice, retainLatest: Bool = false) throws {
        output = try FrameOutput(device: device, retainLatest: retainLatest)
    }

    deinit { filterTask?.cancel() }

    /// Semantic sessions can inspect the newest complete surface without
    /// stealing an update from the GPU tracker. Invalidated on suspend/stop.
    nonisolated var latest: CapturedFrame? { output.snapshot }

    public nonisolated var capturedCount: Int { output.counts.captured }
    public nonisolated var droppedCount: Int { output.counts.dropped }

    /// Single-consumer, bounded blocking wait. Call on a dedicated thread.
    public nonisolated func nextFrame(timeoutMs: Int) throws -> CapturedFrame? {
        guard let frame = try output.take(timeoutMs: timeoutMs) else { return nil }
        // A recycled surface may still be waiting on the WindowServer writer.
        // Synchronize only the selected frame before submitting it to Metal 4.
        // No pixels are read by the CPU and the texture still aliases the IOSurface.
        guard CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly) == kCVReturnSuccess,
              CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) == kCVReturnSuccess else {
            throw CaptureError("Could not synchronize the selected frame.")
        }
        return frame
    }

    public func start(windowTitle: String?, fps: Int) async throws {
        try await start(target: windowTitle.map(Target.title) ?? .display, fps: fps)
    }

    public func start(windowID: CGWindowID, fps: Int) async throws {
        try await start(target: .window(windowID), fps: fps)
    }

    private enum Target {
        case display, title(String), window(CGWindowID)
    }

    private func start(target: Target, fps: Int) async throws {
        guard stream == nil, !starting else { throw CaptureError("Capture already started") }
        guard (60...120).contains(fps) else { throw CaptureError("Capture requires 60–120 fps") }
        starting = true
        defer { starting = false }
        let currentGeneration = generation
        // ScreenCaptureKit omits the owner of a hidden-only panel from its
        // on-screen application list. Include off-screen windows when building
        // a display filter so an idle HUD or cursor stays excluded when shown.
        let visibleOnly: Bool
        if case .display = target { visibleOnly = false } else { visibleOnly = true }
        let filterSession = UUID()
        output.beginFiltering(filterSession)
        let changes = visibleOnly ? nil : OverlayChanges(output, session: filterSession)
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: visibleOnly)
        try Task.checkCancellation()
        guard generation == currentGeneration else { throw CancellationError() }

        let ids = Self.overlays.withLock { $0 }
        // Exclude entire processes, including other running agent instances.
        // This covers panels they add later when the display layout changes.
        let excluded = Self.excludedApplications(in: content)
        let excludedPIDs = Set(excluded.map(\.processID)).union([getpid()])
        let candidates = content.windows.lazy.filter {
            !ids.contains($0.windowID) && !excludedPIDs.contains($0.owningApplication?.processID ?? -1)
        }
        let window: SCWindow?
        switch target {
        case .display:
            window = nil
        case .window(let id):
            guard let match = candidates.first(where: { $0.windowID == id && $0.isOnScreen }) else {
                throw CaptureError("Window \(id) is no longer on screen")
            }
            window = match
        case .title(let title):
            let matches = Array(candidates.filter {
                $0.isOnScreen && !$0.frame.isEmpty && $0.title?.localizedCaseInsensitiveContains(title) == true
            })
            let exact = matches.filter { $0.title?.caseInsensitiveCompare(title) == .orderedSame }
            let candidates = exact.isEmpty ? matches : exact
            guard !title.isEmpty, let match = candidates.first else {
                throw CaptureError("No visible window matches ‘\(title)’")
            }
            guard candidates.count == 1 else {
                throw CaptureError("Multiple windows match ‘\(title)’. Use a unique window title.")
            }
            window = match
        }

        let filter: SCContentFilter
        let frame: CGRect
        let mainDisplay = CGMainDisplayID()
        if let window {
            filter = SCContentFilter(desktopIndependentWindow: window)
            frame = window.frame
        } else {
            guard let display = content.displays.first(where: { $0.displayID == mainDisplay }) else {
                throw CaptureError("Main display is unavailable for capture")
            }
            filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            frame = display.frame
        }

        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = Int((frame.width * scale).rounded())
        config.height = Int((frame.height * scale).rounded())
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.showMouseClicks = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.scalesToFit = false
        let source = SCStream(filter: filter, configuration: config, delegate: output)
        try source.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        output.prepare(source, windowID: window?.windowID, frame: frame, scale: scale)
        do {
            try await source.startCapture()
            guard generation == currentGeneration, !Task.isCancelled else {
                try? await source.stopCapture()
                throw CancellationError()
            }
            stream = source
            if let changes { watchOverlays(changes, source: source, display: mainDisplay) }
        } catch {
            output.finish(source, error: error)
            try? source.removeStreamOutput(output, type: .screen)
            throw error
        }
    }

    public func stop() async {
        generation &+= 1
        guard let source = stream else { return }
        stream = nil
        filterTask?.cancel()
        filterTask = nil
        output.finish(source)
        try? await source.stopCapture()
        try? source.removeStreamOutput(output, type: .screen)
    }
}

/// Fold panel bursts into the newest revision. Serial consumption prevents
/// a delayed filter update from replacing a more recent exclusion list.
private final class OverlayChanges: @unchecked Sendable {
    static let name = Notification.Name("org.project-mach.overlay-change")
    let revisions: AsyncStream<UInt64>
    private let tokens: [(NotificationCenter, NSObjectProtocol)]

    init(_ output: FrameOutput, session: UUID) {
        let (events, sink) = AsyncStream<UInt64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        revisions = events
        tokens = [NotificationCenter.default, DistributedNotificationCenter.default()].map { center in
            let token = center.addObserver(forName: Self.name, object: nil, queue: nil) { change in
                if change.object as? String != String(getpid()),
                   let revision = output.invalidateFilter(session) { sink.yield(revision) }
            }
            return (center, token)
        }
    }

    deinit { for (center, token) in tokens { center.removeObserver(token) } }
}

/// The callback queue serializes texture-cache access. The condition protects
/// the latest-frame slot, counters, stream identity, geometry and failure state.
private final class FrameOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let millisecondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1_000_000
    }()

    private let cache: CVMetalTextureCache
    private let condition = NSCondition()
    private weak var active: SCStream?
    private var windowID: CGWindowID?
    private var initialFrame = CGRect.zero
    private var initialScale: CGFloat = 1
    private var pending: CapturedFrame?
    private let retainLatest: Bool
    private var latest: CapturedFrame?
    var snapshot: CapturedFrame? { condition.withLock { latest } }
    private var revision: UInt64 = 0
    private var accepted: UInt64 = 0

    private var filterSession: UUID?
    private var validAfter: UInt64 = 0

    func beginFiltering(_ session: UUID) {
        condition.withLock {
            filterSession = session
            accepted = revision
            validAfter = 0
        }
    }

    func invalidateFilter(_ session: UUID) -> UInt64? {
        condition.withLock {
            guard filterSession == session else { return nil }
            revision &+= 1
            pending = nil
            latest = nil
            return revision
        }
    }

    func acceptFilter(_ number: UInt64) {
        condition.withLock {
            if revision == number {
                accepted = number
                validAfter = mach_absolute_time()
            }
        }
    }

    private var failure: Error?
    private var captured = 0
    private var dropped = 0

    init(device: MTLDevice, retainLatest: Bool) throws {
        self.retainLatest = retainLatest
        var result: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &result)
        guard status == kCVReturnSuccess, let result else {
            throw CaptureError("Could not create the Metal texture cache (\(status))")
        }
        cache = result
        super.init()
    }

    var counts: (captured: Int, dropped: Int) {
        condition.withLock { (captured, dropped) }
    }

    func prepare(_ stream: SCStream, windowID: CGWindowID?, frame: CGRect, scale: CGFloat) {
        condition.withLock {
            active = stream
            self.windowID = windowID
            initialFrame = frame
            initialScale = scale
            captured = 0
            dropped = 0
            pending = nil
            latest = nil
            failure = nil
        }
    }

    func finish(_ stream: SCStream, error: Error? = nil) {
        condition.withLock {
            guard active === stream else { return }
            active = nil
            filterSession = nil
            failure = error
            pending = nil
            latest = nil
            condition.broadcast()
        }
    }

    func take(timeoutMs: Int) throws -> CapturedFrame? {
        condition.lock()
        defer { condition.unlock() }
        if pending == nil, active != nil, timeoutMs > 0 {
            let deadline = Date(timeIntervalSinceNow: Double(timeoutMs) / 1_000)
            while pending == nil, active != nil {
                if !condition.wait(until: deadline) { break }
            }
        }
        if let failure { throw failure }
        defer { pending = nil }
        return pending
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finish(stream, error: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        let captureNs = MachClock.nowNanos()
        // SCK displayTime is mach_absolute_time, which excludes system sleep.
        // Subtracting that value from the continuous MachClock would mix epochs.
        let callbackTicks = mach_absolute_time()
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]], let info = attachments.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .stopped:
            finish(stream, error: CaptureError("Screen capture stopped"))
            return
        case .blank, .suspended:
            condition.withLock { if active === stream { pending = nil; latest = nil } }
            return
        case .complete, .started: break
        default: return
        }

        guard let buffer = sampleBuffer.imageBuffer else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var owner: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, .bgra8Unorm, width, height, 0, &owner
        )
        guard result == kCVReturnSuccess, let owner, let texture = CVMetalTextureGetTexture(owner),
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else {
            finish(stream, error: CaptureError("Failed to map captured IOSurface to Metal (\(result))"))
            return
        }
        let pixels = CGRect(x: 0, y: 0, width: width, height: height)
        let acquisitionMs = (info[.displayTime] as? UInt64).flatMap { ticks -> Double? in
            guard ticks > 0, ticks <= callbackTicks else { return nil }
            return Double(callbackTicks - ticks) * Self.millisecondsPerTick
        }
        let screenRect = rectValue(info[.screenRect])
        let contentRect = rectValue(info[.contentRect])
        var damage = (info[.dirtyRects] as? [Any] ?? []).compactMap(rectValue)
            .map { $0.intersection(pixels) }.filter { !$0.isEmpty }

        condition.withLock {
            // A previously queued callback can arrive after the new filter
            // was installed. Reject surfaces produced by the earlier filter.
            guard active === stream, accepted == revision,
                  (info[.displayTime] as? UInt64 ?? callbackTicks) >= validAfter else { return }
            let scale = info[.scaleFactor] as? CGFloat ?? initialScale
            let contentScale = info[.contentScale] as? CGFloat ?? 1
            let screen = windowID != nil ? (screenRect ?? initialFrame) : initialFrame
            guard !screen.isEmpty, scale > 0, contentScale > 0 else { return }
            // Display capture always fills the surface. The window attachment
            // is in surface points and already adjusted by contentScale.
            let scaled = contentRect?.applying(CGAffineTransform(scaleX: scale, y: scale))
            let content = windowID == nil ? pixels : (scaled?.intersection(pixels) ?? pixels)
            guard !content.isEmpty else { return }

            if damage.isEmpty { damage = [pixels] }
            if let prior = pending {
                // SCK damage refers to the previous delivered sample. Carry the
                // damage of overwritten samples forward without retaining them.
                damage.append(prior.dirtyRects.reduce(.null) { $0.union($1) })
                dropped += 1
            }
            captured += 1
            pending = CapturedFrame(
                pixelBuffer: buffer, surface: surface as IOSurface, texture: texture, textureOwner: owner,
                captureNs: captureNs, displayToCaptureMs: acquisitionMs,
                sequence: UInt64(captured), dirtyRects: damage,
                contentPixels: content, scaleFactor: scale, contentScale: contentScale,
                windowID: windowID, screenFrame: screen
            )
            if retainLatest { latest = pending }
            condition.signal()
        }
    }
}
