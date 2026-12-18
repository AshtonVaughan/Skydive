import AppKit
import CoreImage
import ImageIO
import Metal
import MachShared
import Synchronization

/// One immutable goal-step observation. Keep the stream open while planning
/// so changes immediately following dispatch cannot fall between captures.
final class GoalObservation {
    let context: DesktopContext
    let controls: [TrackedObject]
    let words: [TrackedObject]
    let capture: SemanticCapture
    let crop: DeepSeekCloudBrain.Crop
    private let tree: UniversalAppObserver.Result
    var snapshot: UniversalAppObserver.Snapshot { tree.snapshot }
    private let changes = GoalChanges()
    private let selection: String?
    private let ownsStream: Bool
    let isLightweight: Bool
    var focusHandle: AXUIElement? { tree.focus?.handle }
    var focusedNode: UniversalAppObserver.Node? { tree.focus }

    private static func selectionOf(_ node: UniversalAppObserver.Node?) -> String? {
        guard let node, !node.secure,
              let value = DesktopStateEngine.read(node.handle, [kAXSelectedTextRangeAttribute], timeout: 0.05)?.first,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return "\(range.location):\(range.length)"
    }

    func matchesBeforeInterruption(_ earlier: GoalObservation) -> Bool {
        guard context == earlier.context else { return false }
        if let focus = tree.focus {
            guard let old = earlier.tree.focus, old.agrees(with: focus) else { return false }
        }
        // A caret blink can change a few pixels. Require stronger equality
        // on canvases where there is no editable element to cross-check.
        let delta = ObservationImage.measuredDelta(capture.frame, from: earlier.capture.frame)
        return PlanningPolicy.mayResume(before: earlier.snapshot, after: snapshot,
                                        sameSelection: selection == earlier.selection,
                                        hasTextRange: selection != nil, delta: delta)
    }

    func targetForQuestion(_ id: Int) throws -> PendingClarification.Target {
        let live = try verifiedElement(id)
        guard ["AXTextField", "AXSearchField", "AXComboBox", "AXSlider", "AXIncrementor"].contains(live.item.role),
              !live.secure, let value = live.value, value.count < 120 else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        return .init(context: context, id: id, role: live.item.role, label: live.item.text,
                     frame: live.item.frame, value: value, selection: Self.selectionOf(live))
    }

    private init(context: DesktopContext, tree: UniversalAppObserver.Result, words: [TrackedObject],
                 capture: SemanticCapture, crop: DeepSeekCloudBrain.Crop, ownsStream: Bool = true,
                 isLightweight: Bool = false) {
        self.context = context
        self.selection = Self.selectionOf(tree.focus)
        self.controls = tree.controls
        self.words = words
        self.capture = capture
        self.crop = crop
        self.tree = tree
        self.ownsStream = ownsStream
        self.isLightweight = isLightweight
    }

    func visualDeltaPct(from before: GoalObservation) -> Double {
        ObservationImage.visualDeltaPct(capture.frame, from: before.capture.frame)
    }

    func screenPoint(x: Int, y: Int) -> CGPoint {
        capture.frame.screenPoint(CGPoint(x: x, y: y))
    }

    /// Dense windows normally skip OCR. Obtain additional visual evidence
    /// only when requested, with the same protected-field exclusions.
    func verificationWords() throws -> [String] {
        guard !snapshot.secureFocus else { return [] }
        if !words.isEmpty { return words.map(\.text) }
        return try UniversalAppObserver.maskedText(capture.frame.pixelBuffer, in: context,
            masking: tree.masked, screenRect: capture.frame.screenRect).map(\.text)
    }

    func verifiedElement(_ id: Int) throws -> UniversalAppObserver.Node {
        guard let entry = tree.byID[id], !entry.isMenu, context.windowID != kCGNullWindowID else {
            throw DesktopStateEngine.Failure.staleWindow
        }
        return try UniversalAppObserver.validate(entry, context: context)
    }

    func verifiedMenuItem(_ id: Int) throws -> AXUIElement {
        guard let entry = tree.byID[id], entry.isMenu else { throw DesktopStateEngine.Failure.staleWindow }
        return try UniversalAppObserver.validate(entry, context: context).handle
    }

    func verifyFocus() throws {
        let live = UniversalAppObserver.focus(in: context)
        guard !snapshot.secureFocus, !live.secure,
              try DesktopStateEngine.frontmostOrDesktop() == context else { throw DesktopStateEngine.Failure.staleWindow }
        switch (tree.focus, live.node) {
        case (nil, nil): return
        case let (before?, after?):
            if before.agrees(with: after) && selection == Self.selectionOf(after) { return }
            // Tolerate autocomplete updating AXSelectedTextRange or AXValue on the same focused editable control.
            let editableRoles: Set<String> = [
                kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSearchFieldSubrole
            ]
            if editableRoles.contains(before.item.role),
               CFEqual(before.handle, after.handle),
               before.item.role == after.item.role,
               before.item.frame == after.item.frame,
               !before.secure, !after.secure, after.enabled {
                return
            }
            throw DesktopStateEngine.Failure.staleWindow
        default: throw DesktopStateEngine.Failure.staleWindow
        }
    }

    private struct TitleMismatch: LocalizedError {
        var errorDescription: String? { "The focused window does not match --window-title." }
    }

    private struct SendableFrame: @unchecked Sendable {
        let frame: CapturedFrame
    }

    private struct SendableDiscovery: @unchecked Sendable {
        let value: UniversalAppObserver.Discovery
    }

    private static let cloudCIContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

    /// Fast 1024px / 0.62-quality GPU JPEG crop for cloud vision prefill (~45% smaller upload)
    /// while preserving original capture pixelRect so 0...1000 coordinates map with pixel accuracy.
    static func fastCloudCrop(_ frame: CapturedFrame, masking secure: [CGRect],
                              maxDimension: CGFloat = 1024, quality: CGFloat = 0.62) throws -> DeepSeekCloudBrain.Crop {
        let bounds = frame.contentPixels.integral.intersection(CGRect(
            x: 0, y: 0, width: frame.texture.width, height: frame.texture.height
        ))
        let input = CIImage(cvPixelBuffer: frame.pixelBuffer)
        guard !bounds.isEmpty, input.extent.contains(bounds),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw DesktopStateEngine.Failure.offDisplay
        }
        let screen = frame.screenFrame
        let masks = secure.map { rect in
            CGRect(x: (rect.minX - screen.minX) * bounds.width / screen.width,
                   y: (screen.maxY - rect.maxY) * bounds.height / screen.height,
                   width: rect.width * bounds.width / screen.width,
                   height: rect.height * bounds.height / screen.height)
        }
        let ciRect = CGRect(x: bounds.minX, y: input.extent.height - bounds.maxY,
                            width: bounds.width, height: bounds.height)
        var image = input.cropped(to: ciRect)
            .transformed(by: .init(translationX: -ciRect.minX, y: -ciRect.minY))
        for mask in masks {
            let rect = mask.insetBy(dx: -2, dy: -2).integral.intersection(image.extent)
            if !rect.isEmpty { image = CIImage(color: .black).cropped(to: rect).composited(over: image) }
        }
        let maxSide = max(image.extent.width, image.extent.height)
        if maxSide > maxDimension {
            let factor = maxDimension / maxSide
            let width = max(1, (image.extent.width * factor).rounded())
            let height = max(1, (image.extent.height * factor).rounded())
            let sy = height / bounds.height
            image = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: sy, kCIInputAspectRatioKey: width / bounds.width / sy
            ]).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let qualityKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = cloudCIContext.jpegRepresentation(of: image, colorSpace: space,
                                                           options: [qualityKey: quality]) else {
            throw DesktopStateEngine.Failure.offDisplay
        }
        return .init(jpeg: data, pixelRect: bounds)
    }

    /// Lightweight observation for intermediate semantic-reflex batch steps:
    /// re-binds to the current frontmost window and warm SCK stream without running
    /// a full AX tree walk, Vision OCR, or JPEG encode.
    static func openLightweight(windowTitle: String? = nil,
                                observer: UniversalAppObserver = UniversalAppObserver(),
                                capturePool: FastCapturePool) async throws -> GoalObservation {
        try Task.checkCancellation()
        let context = try DesktopStateEngine.frontmostOrDesktop()
        if let windowTitle, windowTitle.isEmpty || context.windowID == 0 ||
            !context.title.localizedCaseInsensitiveContains(windowTitle) { throw TitleMismatch() }
        let acquired = try await capturePool.acquire(context: context, fps: 60)
        let frame = acquired.stream.latest ?? acquired.frame
        var discovery = UniversalAppObserver.Discovery()
        if AXIsProcessTrusted() {
            let focus = UniversalAppObserver.focus(in: context)
            discovery.focused = focus.node
            discovery.secureFocus = focus.secure
        }
        let details = observer.summarize(discovery, context: context, words: [], fingerprint: "lightweight")
        let placeholderCrop = DeepSeekCloudBrain.Crop(jpeg: Data(), pixelRect: frame.contentPixels)
        return GoalObservation(context: context, tree: details, words: [],
                               capture: SemanticCapture(stream: acquired.stream, frame: frame),
                               crop: placeholderCrop, ownsStream: false, isLightweight: true)
    }

    private static func encodeCropOffThread(_ boxed: SendableFrame) async throws -> DeepSeekCloudBrain.Crop {
        try await Task.detached(priority: .userInitiated) {
            try Self.fastCloudCrop(boxed.frame, masking: [])
        }.value
    }

    private static func fingerprintOffThread(_ boxed: SendableFrame) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try ObservationImage.fingerprint(boxed.frame)
        }.value
    }

    private static func speculativeOCROffThread(_ boxed: SendableFrame, in context: DesktopContext,
                                                isVisual: Bool) async throws -> [TrackedObject]? {
        guard isVisual else { return nil }
        return try await Task.detached(priority: .userInitiated) {
            try UniversalAppObserver.maskedText(boxed.frame.pixelBuffer, in: context,
                                                masking: [], screenRect: boxed.frame.screenRect)
        }.value
    }

    static func open(windowTitle: String?, observer: UniversalAppObserver = UniversalAppObserver(),
                     capturePool: FastCapturePool? = nil) async throws -> GoalObservation {
        try Task.checkCancellation()
        let context = try DesktopStateEngine.frontmostOrDesktop()
        if let windowTitle, windowTitle.isEmpty || context.windowID == 0 ||
            !context.title.localizedCaseInsensitiveContains(windowTitle) { throw TitleMismatch() }
        // Run the AX tree walk in parallel with capture acquisition, GPU JPEG encoding,
        // GPU fingerprinting, and (for visual apps) Vision OCR.
        let treeTask = Task.detached(priority: .userInitiated) {
            SendableDiscovery(value: try await UniversalAppObserver.discover(context))
        }
        defer { treeTask.cancel() }
        let source: SemanticCapture
        let ownsStream: Bool
        if let capturePool {
            let acquired = try await capturePool.acquire(context: context, fps: 60)
            source = SemanticCapture(stream: acquired.stream, frame: acquired.frame)
            ownsStream = false
        } else {
            source = try await openCapture(context)
            ownsStream = true
        }
        do {
            try Task.checkCancellation()
            let frame = source.stream.latest ?? source.frame
            guard (frame.windowID ?? kCGNullWindowID) == context.windowID, frame.screenFrame == context.frame else {
                throw DesktopStateEngine.Failure.staleWindow
            }
            let boxed = SendableFrame(frame: frame)
            let isVisual = UniversalAppObserver.isVisualApp(bundleID: context.appBundleId, appName: context.appName)
            async let parallelCrop = Self.encodeCropOffThread(boxed)
            async let parallelFingerprint = Self.fingerprintOffThread(boxed)
            async let parallelOCR = Self.speculativeOCROffThread(boxed, in: context, isVisual: isVisual)

            let discovery = try await treeTask.value.value
            try Task.checkCancellation()
            let fingerprint = try await parallelFingerprint
            let words: [TrackedObject]
            if let preOCR = try await parallelOCR {
                words = discovery.masked.isEmpty
                    ? preOCR
                    : preOCR.filter { word in !discovery.masked.contains(where: { $0.intersects(word.frame) }) }
            } else {
                words = try UniversalAppObserver.hybridOCR(
                    frame.pixelBuffer, in: context, controlCount: discovery.controls.count,
                    bundleID: context.appBundleId, appName: context.appName,
                    masking: discovery.masked, screenRect: frame.screenRect
                )
            }
            let crop: DeepSeekCloudBrain.Crop
            if discovery.masked.isEmpty {
                crop = try await parallelCrop
            } else {
                _ = try? await parallelCrop
                crop = try Self.fastCloudCrop(frame, masking: discovery.masked)
            }
            let details = observer.summarize(discovery, context: context, words: words, fingerprint: fingerprint)
            let scene = GoalObservation(context: context, tree: details, words: words,
                                         capture: SemanticCapture(stream: source.stream, frame: frame), crop: crop,
                                         ownsStream: ownsStream, isLightweight: false)
            try Task.checkCancellation()
            await scene.changes.listen(pid: context.appPID)
            try Task.checkCancellation()
            guard try DesktopStateEngine.frontmostOrDesktop() == context else { throw DesktopStateEngine.Failure.staleWindow }
            return scene
        } catch {
            if ownsStream { await source.stream.stop() }
            throw error
        }
    }

    private static func openCapture(_ context: DesktopContext) async throws -> SemanticCapture {
        if context.windowID != kCGNullWindowID { return try await SemanticCapture.open(context) }
        guard context.frame == CGDisplayBounds(CGMainDisplayID()), CGPreflightScreenCaptureAccess(),
              let device = MTLCreateSystemDefaultDevice() else { throw DesktopStateEngine.Failure.offDisplay }
        let stream = try ScreenCapturePipeline(device: device, retainLatest: true)
        try await stream.start(windowTitle: nil, fps: 60)
        do {
            let first: CapturedFrame? = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try stream.nextFrame(timeoutMs: 1_500) })
                }
            }
            guard let first else { throw DesktopStateEngine.Failure.offDisplay }
            return SemanticCapture(stream: stream, frame: first)
        } catch {
            await stream.stop()
            throw error
        }
    }

    /// One wait per observation. A transition (even closing the window)
    /// prompts a fresh observation. It does not imply success of the goal.
    func waitForChange(after ns: UInt64, timeoutMs: Int = 800) async throws -> Bool {
        try Task.checkCancellation()
        let end = ns &+ UInt64(max(0, min(800, timeoutMs))) * 1_000_000
        let baseline = Baseline(capture.frame)
        let stream = capture.stream
        let events = changes
        if Self.transitioned(from: context) { return true }
        // NSCondition's wall-clock timeout may coalesce on an idle desktop.
        // Cap the whole wait with a monotonic deadline measured from dispatch.
        let now = MachClock.nowNanos()
        guard now < end else { return false }
        let timeout = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
        timeout.schedule(deadline: .now() + .nanoseconds(Int(end - now)))
        timeout.setEventHandler { events.sink.finish() }
        timeout.resume()
        defer { timeout.cancel() }
        // nextFrame uses the capture condition variable. Wait only on a GCD
        // worker so the Swift executor and AX callback remain free to run.
        DispatchQueue.global(qos: .userInitiated).async {
            defer { events.sink.finish() }
            do {
                var reference = baseline
                while !events.closed {
                    let now = MachClock.nowNanos()
                    guard now < end else { return }
                    let remaining = Int((end - now + 999_999) / 1_000_000)
                    guard let frame = try stream.nextFrame(timeoutMs: remaining) else { return }
                    guard frame.windowID == baseline.windowID, frame.sequence > reference.sequence else { continue }
                    // A queued pre-dispatch surface can arrive later. Compare
                    // durations to avoid mixing SCK and MachClock epochs.
                    if frame.captureNs <= ns ||
                        (frame.displayToCaptureMs ?? 0) >= Double(frame.captureNs - ns) / 1e6 {
                        reference = Baseline(frame)
                    } else if reference.changed(in: frame) {
                        events.sink.yield(frame.captureNs)
                        return
                    }
                }
            } catch {
                events.sink.finish(throwing: error)
            }
        }
        do {
            for try await time in events.notifications where time > ns && time <= end {
                try Task.checkCancellation()
                return true
            }
            try Task.checkCancellation()
            return Self.transitioned(from: context)
        } catch {
            try Task.checkCancellation()
            // Closing a window can terminate SCK before AX reports the change.
            if Self.transitioned(from: context) { return true }
            throw error
        }
    }

    private static func transitioned(from context: DesktopContext) -> Bool {
        !DesktopStateEngine.isCurrent(context) && (try? DesktopStateEngine.frontmostOrDesktop()) != context
    }

    /// SCK sometimes reports full-frame damage when two surfaces actually
    /// match, especially during stream startup. Compare only the damaged
    /// bytes. The immutable SCK buffers are locked for read access only.
    private struct Baseline: @unchecked Sendable {
        let sequence: UInt64
        let windowID: CGWindowID?
        let screenFrame, contentPixels: CGRect
        let buffer: CVPixelBuffer

        init(_ frame: CapturedFrame) {
            sequence = frame.sequence
            windowID = frame.windowID
            screenFrame = frame.screenFrame
            contentPixels = frame.contentPixels
            buffer = frame.pixelBuffer
        }

        func changed(in frame: CapturedFrame) -> Bool {
            if frame.screenFrame != screenFrame || frame.contentPixels != contentPixels { return true }
            let other = frame.pixelBuffer
            guard buffer !== other, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard CVPixelBufferLockBaseAddress(other, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(other, .readOnly) }
            guard let a = CVPixelBufferGetBaseAddress(buffer), let b = CVPixelBufferGetBaseAddress(other)
            else { return false }
            let strideA = CVPixelBufferGetBytesPerRow(buffer), strideB = CVPixelBufferGetBytesPerRow(other)
            for rect in frame.dirtyRects {
                let box = rect.intersection(contentPixels).integral
                guard !box.isEmpty else { continue }
                let x = Int(box.minX) * 4, length = Int(box.width) * 4
                for y in Int(box.minY)..<Int(box.maxY) {
                    if memcmp(a + y * strideA + x, b + y * strideB + x, length) != 0 { return true }
                }
            }
            return false
        }
    }

    func close() async {
        changes.stop()
        if ownsStream { await capture.stream.stop() }
    }

    deinit {
        if !changes.closed {
            changes.stop()
            if ownsStream {
                let stream = capture.stream
                Task { await stream.stop() }
            }
        }
    }
}

/// AXObserver requires a running CFRunLoop even in a command-line process.
/// Notifications contain timestamps only. No typed values are read or stored.
private final class GoalChanges: Sendable {
    let notifications: AsyncThrowingStream<UInt64, Error>
    let sink: AsyncThrowingStream<UInt64, Error>.Continuation
    private let loop = Mutex<CFRunLoop?>(nil)
    private let activation = Mutex<NSObjectProtocol?>(nil)
    private let stopped = Atomic(false)
    var closed: Bool { stopped.load(ordering: .acquiring) }

    init() {
        (notifications, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func listen(pid: pid_t) async {
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.sink.yield(MachClock.nowNanos()) }
        activation.withLock { $0 = token }
        guard AXIsProcessTrusted() else { return }
        await withCheckedContinuation { ready in
            let thread = Thread { [self] in
                var observer: AXObserver?
                let result = AXObserverCreate(pid, { _, _, _, info in
                    guard let info else { return }
                    let events = Unmanaged<GoalChanges>.fromOpaque(info).takeUnretainedValue()
                    events.sink.yield(MachClock.nowNanos())
                }, &observer)
                guard result == .success, let observer else { ready.resume(); return }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.05)
                let keys = [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
                            kAXValueChangedNotification, kAXSelectedTextChangedNotification,
                            kAXSelectedChildrenChangedNotification, kAXWindowCreatedNotification,
                            kAXTitleChangedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
                            kAXSheetCreatedNotification, kAXSelectedRowsChangedNotification]
                let info = Unmanaged.passUnretained(self).toOpaque()
                let registered = keys.filter { AXObserverAddNotification(observer, app, $0 as CFString, info) == .success }
                guard !registered.isEmpty else { ready.resume(); return }
                let current = CFRunLoopGetCurrent()!
                let source = AXObserverGetRunLoopSource(observer)
                CFRunLoopAddSource(current, source, .defaultMode)
                loop.withLock { $0 = current }
                ready.resume()
                CFRunLoopRun()
                CFRunLoopRemoveSource(current, source, .defaultMode)
                for key in registered { AXObserverRemoveNotification(observer, app, key as CFString) }
                loop.withLock { $0 = nil }
            }
            thread.name = "Mach goal AX events"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func stop() {
        guard !stopped.exchange(true, ordering: .acquiringAndReleasing) else { return }
        sink.finish()
        activation.withLock { token in
            if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            token = nil
        }
        loop.withLock { current in
            guard let current else { return }
            CFRunLoopPerformBlock(current, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(current)
        }
    }
}
