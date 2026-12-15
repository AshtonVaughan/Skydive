// MicroBenchmarks.swift — Project Mach Phase 1 M6 hardware baselines.
//
//   gpu-diff    1920×1080 BGRA tile-diff compute kernel (MSL compiled at runtime)
//   input-disp  CGEvent mouseMoved create+post at the current cursor position
//   ax-resolve  AX system-wide → focused app → focused window → children
//   frame-acq   ScreenCaptureKit 60 FPS delivery interval + CVMetalTextureCache conversion
//   ocr-assist  Vision VNRecognizeTextRequest (.fast / .accurate)

import Foundation
import AppKit
import Metal
import CoreVideo
import CoreMedia
import CoreImage
import CoreGraphics
import ApplicationServices
import ScreenCaptureKit
import Vision
import MachShared

// MARK: - Options & report model

struct MicroOptions {
    var iterations: Int = 200
    var pushDashboard = false
    var outPath: String? = nil
    var only: Set<String>? = nil
    var requestPermissions = false
    var stimulus = true
    var frames = 60
    var syntheticOCR = false
}

struct MicroResult: Codable {
    let id: String
    let title: String
    var status: String = "ok"           // ok | skipped | error
    var note: String = ""
    var primaryMetric: String = ""
    var stats: LatencyStats? = nil
    var secondary: [String: LatencyStats] = [:]
    /// Same samples in MICROseconds — LatencyStats rounds to 0.01 units, which erases
    /// sub-10 µs stages when expressed in ms.
    var statsUs: LatencyStats? = nil
    var secondaryUs: [String: LatencyStats] = [:]
    var values: [String: Double] = [:]

    mutating func setPrimary(_ samplesMs: [Double]) {
        stats = LatencyStats.compute(from: samplesMs)
        statsUs = LatencyStats.compute(from: samplesMs.map { $0 * 1000 })
    }

    mutating func setSecondary(_ key: String, _ samplesMs: [Double]) {
        secondary[key] = LatencyStats.compute(from: samplesMs)
        secondaryUs[key] = LatencyStats.compute(from: samplesMs.map { $0 * 1000 })
    }
}

struct MachineInfo: Codable {
    let model: String
    let cpu: String
    let logicalCores: Int
    let perfLevels: [String]
    let memoryGB: Double
    let os: String
    let gpu: String
    let gpuUnifiedMemory: Bool
    let mainDisplay: String
}

struct MicroReport: Codable {
    let tool: String
    let timestamp: String
    let iterations: Int
    let machine: MachineInfo
    let methodology: [String]
    let results: [MicroResult]
}

// MARK: - Helpers

private func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "?" }
    return String(cString: buf)
}

private func sysctlInt(_ name: String) -> Int? {
    var v: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
    return Int(v)
}

private let machTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private func machAbsToNs(_ t: UInt64) -> UInt64 {
    t &* UInt64(machTimebase.numer) / UInt64(machTimebase.denom)
}

private func elapsedMs(_ t0: UInt64, _ t1: UInt64) -> Double { Double(t1 &- t0) / 1e6 }

private func log(_ s: String) {
    FileHandle.standardError.write(("[micro] " + s + "\n").data(using: .utf8)!)
}

func collectMachineInfo() -> MachineInfo {
    let nLevels = sysctlInt("hw.nperflevels") ?? 0
    var levels: [String] = []
    for i in 0..<nLevels {
        let name = sysctlString("hw.perflevel\(i).name")
        let cores = sysctlInt("hw.perflevel\(i).logicalcpu") ?? 0
        levels.append("\(name)×\(cores)")
    }
    let dev = MTLCreateSystemDefaultDevice()
    let main = CGMainDisplayID()
    let mode = CGDisplayCopyDisplayMode(main)
    let hz = mode?.refreshRate ?? 0
    return MachineInfo(
        model: sysctlString("hw.model"),
        cpu: sysctlString("machdep.cpu.brand_string"),
        logicalCores: ProcessInfo.processInfo.activeProcessorCount,
        perfLevels: levels,
        memoryGB: (Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 * 10).rounded() / 10,
        os: ProcessInfo.processInfo.operatingSystemVersionString,
        gpu: dev?.name ?? "none",
        gpuUnifiedMemory: dev?.hasUnifiedMemory ?? false,
        mainDisplay: "\(CGDisplayPixelsWide(main))x\(CGDisplayPixelsHigh(main))@\(Int(hz))Hz")
}

// MARK: - Stimulus window (guarantees SCStream has changing content to deliver)

@MainActor
final class StimulusWindow {
    private var window: NSWindow?
    private var timer: Timer?
    private var flip = false

    func start() {
        guard window == nil, let screen = NSScreen.main else { return }
        let rect = NSRect(x: screen.frame.minX + 8, y: screen.frame.minY + 8, width: 64, height: 64)
        let w = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        w.level = .statusBar
        w.ignoresMouseEvents = true
        w.isOpaque = true
        w.isReleasedWhenClosed = false
        w.hasShadow = false
        let v = NSView(frame: NSRect(origin: .zero, size: rect.size))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        w.contentView = v
        w.orderFrontRegardless()
        window = w
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        flip.toggle()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window?.contentView?.layer?.backgroundColor = flip ? NSColor.white.cgColor : NSColor.black.cgColor
        CATransaction.commit()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        window = nil
    }
}

// MARK: - ScreenCaptureKit collector

final class FrameCollector: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let cache: CVMetalTextureCache
    private let target: Int
    private(set) var intervals: [Double] = []
    private(set) var conversions: [Double] = []
    private(set) var deliveryLags: [Double] = []
    private(set) var completeFrames = 0
    private(set) var idleFrames = 0
    private(set) var otherFrames = 0
    private(set) var futureDisplayTimes = 0
    private(set) var streamError: Error?
    private(set) var retainedFrame: CVPixelBuffer?
    private var lastCompleteNs: UInt64 = 0
    private var textureSink: [MTLTexture] = [] // keep last texture alive (defeat dead-code elimination)

    init(cache: CVMetalTextureCache, target: Int) {
        self.cache = cache
        self.target = target
    }

    var done: Bool { lock.lock(); defer { lock.unlock() }; return completeFrames >= target || streamError != nil }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        let arrivalNs = MachClock.nowNanos()
        let arrivalAbs = mach_absolute_time()
        guard type == .screen else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }

        lock.lock(); defer { lock.unlock() }
        guard status == .complete else {
            if status == .idle { idleFrames += 1 } else { otherFrames += 1 }
            return
        }
        guard completeFrames < target, let pb = CMSampleBufferGetImageBuffer(sb) else { return }

        // CVPixelBuffer (IOSurface-backed) → MTLTexture, zero-copy.
        let t0 = MachClock.nowNanos()
        var cvTex: CVMetalTexture?
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rc = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex)
        let tex = cvTex.flatMap { CVMetalTextureGetTexture($0) }
        let t1 = MachClock.nowNanos()
        guard rc == kCVReturnSuccess, let tex else { otherFrames += 1; return }
        textureSink = [tex]

        completeFrames += 1
        conversions.append(elapsedMs(t0, t1))
        if lastCompleteNs != 0 { intervals.append(elapsedMs(lastCompleteNs, arrivalNs)) }
        lastCompleteNs = arrivalNs
        if let displayTime = (info[.displayTime] as? NSNumber)?.uint64Value, displayTime > 0 {
            // Signed: negative = callback arrived BEFORE the frame's scheduled display time.
            let lagNs = arrivalAbs >= displayTime ? Double(machAbsToNs(arrivalAbs - displayTime))
                                                  : -Double(machAbsToNs(displayTime - arrivalAbs))
            deliveryLags.append(lagNs / 1e6)
            if arrivalAbs < displayTime { futureDisplayTimes += 1 }
        }
        if completeFrames == min(target, 30) { retainedFrame = pb }
        if completeFrames % 8 == 0 { CVMetalTextureCacheFlush(cache, 0) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); streamError = error; lock.unlock()
    }
}

// MARK: - Runner

final class MicroBenchmarkRunner: @unchecked Sendable {
    let opts: MicroOptions
    private var capturedFrame: CGImage?
    private var screenCaptureGranted = false

    init(options: MicroOptions) { self.opts = options }

    private func enabled(_ id: String) -> Bool { opts.only?.contains(id) ?? true }

    func run() async -> Int32 {
        let machine = collectMachineInfo()
        log("machine: \(machine.model) · \(machine.cpu) · \(machine.gpu) · \(machine.memoryGB) GB · \(machine.os)")

        if opts.requestPermissions {
            _ = CGRequestScreenCaptureAccess()
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        }
        screenCaptureGranted = CGPreflightScreenCaptureAccess()

        var results: [MicroResult] = []
        if enabled("gpu-diff") { log("gpu-diff …"); results.append(benchGPUDiff()) }
        if enabled("input-disp") { log("input-disp …"); results.append(benchInputDispatch()) }
        if enabled("ax-resolve") { log("ax-resolve …"); results.append(benchAXResolve()) }
        if enabled("frame-acq") { log("frame-acq …"); results.append(await benchFrameAcquisition()) }
        if enabled("ocr-assist") { log("ocr-assist …"); results.append(await benchOCR()) }

        let report = MicroReport(
            tool: "mach-bench micro",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            iterations: opts.iterations, machine: machine,
            methodology: [
                "All timings: MachClock.nowNanos() (mach_continuous_time) around the measured call; stats via LatencyStats.compute.",
                "gpu-diff: 5 warmup + N dispatches; each = new command buffer + encode + commit + waitUntilCompleted (CPU round-trip). Secondary 'gpu-kernel' = MTLCommandBuffer gpuEndTime − gpuStartTime.",
                "input-disp: CGEvent create + post(.cghidEventTap) of mouseMoved at the live cursor position; measures enqueue cost only, NOT delivery to the target app. 2 ms spacing between posts.",
                "ax-resolve: full chain systemWide → focusedApplication → focusedWindow → children, fresh lookups each iteration (no caching).",
                "frame-acq: SCStream 60 FPS BGRA at native resolution, queueDepth 5, cursor hidden; a 64 px flicker window (120 Hz) guarantees content changes. Primary = CVMetalTextureCache conversion; secondary = complete-frame interval and signed (callback − SCStreamFrameInfo.displayTime); negative means the frame was handed over before its scheduled display time.",
                "ocr-assist: VNRecognizeTextRequest on one 1920×1080 frame, new VNImageRequestHandler per iteration, 1 warmup + 15 timed per level.",
            ],
            results: results)

        let path = opts.outPath ?? "benchmarks/micro-\(fileTimestamp()).json"
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(report).write(to: url, options: .atomic)
        } catch {
            log("failed to write report: \(error)")
        }

        printTable(report, path: url.path)

        if opts.pushDashboard {
            for r in results where r.status == "ok" {
                guard let s = r.stats else { continue }
                DashboardClient.shared.recordPipelineStage(
                    id: r.id, measuredMs: s.medianMs,
                    note: "M6 micro-bench p50 (n=\(s.count), p95=\(s.p95Ms) ms, p99=\(s.p99Ms) ms) — \(r.primaryMetric)")
            }
            log("pushed \(results.filter { $0.status == "ok" }.count) pipeline stages to dashboard")
        }
        return results.contains { $0.status == "error" } ? 1 : 0
    }

    // MARK: 1. gpu-diff

    private static let tileDiffMSL = """
    #include <metal_stdlib>
    using namespace metal;

    struct DiffParams { uint tileSize; uint tilesPerRow; float threshold; };

    kernel void tile_diff(texture2d<half, access::read> prevFrame [[texture(0)]],
                          texture2d<half, access::read> currFrame [[texture(1)]],
                          device atomic_uint *tileCounts [[buffer(0)]],
                          device atomic_uint *totalChanged [[buffer(1)]],
                          constant DiffParams &p [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]],
                          uint2 tid [[thread_position_in_threadgroup]],
                          uint2 tgSize [[threads_per_threadgroup]])
    {
        threadgroup atomic_uint tgCount;
        if (tid.x == 0 && tid.y == 0) { atomic_store_explicit(&tgCount, 0u, memory_order_relaxed); }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gid.x < prevFrame.get_width() && gid.y < prevFrame.get_height()) {
            half4 a = prevFrame.read(gid);
            half4 b = currFrame.read(gid);
            half3 d = abs(a.rgb - b.rgb);
            if (max(max(d.r, d.g), d.b) > half(p.threshold)) {
                atomic_fetch_add_explicit(&tgCount, 1u, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (tid.x == 0 && tid.y == 0) {
            uint c = atomic_load_explicit(&tgCount, memory_order_relaxed);
            if (c > 0) {
                uint tx = gid.x / p.tileSize;
                uint ty = gid.y / p.tileSize;
                atomic_fetch_add_explicit(&tileCounts[ty * p.tilesPerRow + tx], c, memory_order_relaxed);
                atomic_fetch_add_explicit(totalChanged, c, memory_order_relaxed);
            }
        }
    }
    """

    private struct DiffParams { var tileSize: UInt32; var tilesPerRow: UInt32; var threshold: Float }

    private func benchGPUDiff() -> MicroResult {
        var r = MicroResult(id: "gpu-diff", title: "Metal tile-diff 1920×1080 BGRA (runtime MSL)")
        r.primaryMetric = "CPU round-trip: encode+commit+waitUntilCompleted"
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            r.status = "error"; r.note = "no Metal device"; return r
        }
        let W = 1920, H = 1080, tile = 16
        let tilesX = (W + tile - 1) / tile, tilesY = (H + tile - 1) / tile

        // Runtime shader compile (offline `xcrun metal` is unavailable on this machine).
        let c0 = MachClock.nowNanos()
        let pipeline: MTLComputePipelineState
        do {
            let lib = try device.makeLibrary(source: Self.tileDiffMSL, options: nil)
            guard let fn = lib.makeFunction(name: "tile_diff") else { r.status = "error"; r.note = "kernel missing"; return r }
            pipeline = try device.makeComputePipelineState(function: fn)
        } catch {
            r.status = "error"; r.note = "MSL compile failed: \(error)"; return r
        }
        r.values["shaderCompileMs"] = round3(elapsedMs(c0, MachClock.nowNanos()))

        // Deterministic grey-noise base frame; current frame = base + one 48×48 Skydive-blue tile.
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: W, height: H, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let prevTex = device.makeTexture(descriptor: desc), let currTex = device.makeTexture(descriptor: desc) else {
            r.status = "error"; r.note = "texture alloc failed"; return r
        }
        var rng = SplitMix64(seed: 0x4D41_4348)
        var base = [UInt8](repeating: 255, count: W * H * 4)
        for i in stride(from: 0, to: base.count, by: 4) {
            let g = UInt8(truncatingIfNeeded: 40 + (rng.next() & 0x3F)) // 40…103
            base[i] = g; base[i + 1] = g; base[i + 2] = g
        }
        var curr = base
        let tx0 = 936, ty0 = 516, tileSide = 48
        for y in ty0..<(ty0 + tileSide) {
            for x in tx0..<(tx0 + tileSide) {
                let o = (y * W + x) * 4
                curr[o] = 0xEB; curr[o + 1] = 0x63; curr[o + 2] = 0x25 // BGRA of #2563eb
            }
        }
        let region = MTLRegionMake2D(0, 0, W, H)
        prevTex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: W * 4)
        currTex.replace(region: region, mipmapLevel: 0, withBytes: curr, bytesPerRow: W * 4)

        let tileBytes = tilesX * tilesY * MemoryLayout<UInt32>.stride
        guard let tileBuf = device.makeBuffer(length: tileBytes, options: .storageModeShared),
              let totalBuf = device.makeBuffer(length: 4, options: .storageModeShared) else {
            r.status = "error"; r.note = "buffer alloc failed"; return r
        }
        var params = DiffParams(tileSize: UInt32(tile), tilesPerRow: UInt32(tilesX), threshold: 0.04)
        let tg = MTLSize(width: tile, height: tile, depth: 1)
        let grid = MTLSize(width: W, height: H, depth: 1)

        var roundTrip: [Double] = [], gpuKernel: [Double] = []
        var lastTotal: UInt32 = 0, lastTiles = 0
        let n = max(1, opts.iterations)
        for i in 0..<(5 + n) {
            memset(tileBuf.contents(), 0, tileBytes)
            memset(totalBuf.contents(), 0, 4)
            let t0 = MachClock.nowNanos()
            guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
                r.status = "error"; r.note = "command encode failed"; return r
            }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(prevTex, index: 0)
            enc.setTexture(currTex, index: 1)
            enc.setBuffer(tileBuf, offset: 0, index: 0)
            enc.setBuffer(totalBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<DiffParams>.stride, index: 2)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            let t1 = MachClock.nowNanos()
            if cb.status != .completed { r.status = "error"; r.note = "command buffer failed: \(String(describing: cb.error))"; return r }
            if i >= 5 {
                roundTrip.append(elapsedMs(t0, t1))
                gpuKernel.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
            }
            lastTotal = totalBuf.contents().load(as: UInt32.self)
            let tp = tileBuf.contents().bindMemory(to: UInt32.self, capacity: tilesX * tilesY)
            lastTiles = (0..<(tilesX * tilesY)).reduce(0) { $0 + (tp[$1] > 0 ? 1 : 0) }
        }
        r.setPrimary(roundTrip)
        r.setSecondary("gpu-kernel", gpuKernel)
        r.values["changedPixels"] = Double(lastTotal)
        r.values["changedTiles16px"] = Double(lastTiles)
        r.values["expectedChangedPixels"] = Double(tileSide * tileSide)
        // Tiles spanned by the modified 48×48 region (it is deliberately NOT tile-aligned).
        let expectedTiles = ((tx0 + tileSide - 1) / tile - tx0 / tile + 1) * ((ty0 + tileSide - 1) / tile - ty0 / tile + 1)
        r.values["expectedChangedTiles16px"] = Double(expectedTiles)
        let ok = Int(lastTotal) == tileSide * tileSide && lastTiles == expectedTiles
        r.values["validated"] = ok ? 1 : 0
        r.note = ok ? "validated: \(lastTotal) px / \(lastTiles) tiles changed (exact)"
                    : "VALIDATION MISMATCH: \(lastTotal) px, \(lastTiles) tiles (expected \(tileSide * tileSide) px, \(expectedTiles) tiles)"
        if !ok { r.status = "error" }
        return r
    }

    // MARK: 2. input-disp

    private func benchInputDispatch() -> MicroResult {
        var r = MicroResult(id: "input-disp", title: "CGEvent mouseMoved create+post (.cghidEventTap)")
        r.primaryMetric = "create + post enqueue cost"
        let canPost = CGPreflightPostEventAccess()
        r.values["postEventAccess"] = canPost ? 1 : 0
        var total: [Double] = [], create: [Double] = [], post: [Double] = []
        let n = max(1, opts.iterations)
        for i in 0..<(5 + n) {
            // Re-read the live cursor position (outside the timed region) so we never fight the user.
            let pos = CGEvent(source: nil)?.location ?? .zero
            let t0 = MachClock.nowNanos()
            guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pos, mouseButton: .left) else {
                r.status = "error"; r.note = "CGEvent creation failed"; return r
            }
            let t1 = MachClock.nowNanos()
            ev.post(tap: .cghidEventTap)
            let t2 = MachClock.nowNanos()
            if i >= 5 {
                total.append(elapsedMs(t0, t2)); create.append(elapsedMs(t0, t1)); post.append(elapsedMs(t1, t2))
            }
            usleep(2000)
        }
        r.setPrimary(total)
        r.setSecondary("create", create)
        r.setSecondary("post", post)
        r.note = canPost ? "post-event access granted"
                         : "post-event (Accessibility) access NOT granted — events may be silently dropped; timing is enqueue-only"
        return r
    }

    // MARK: 3. ax-resolve

    private func benchAXResolve() -> MicroResult {
        var r = MicroResult(id: "ax-resolve", title: "AX focused app → window → children")
        r.primaryMetric = "full chain latency"
        guard AXIsProcessTrusted() else {
            r.status = "skipped"
            r.note = "Accessibility permission not granted to the host process (grant in System Settings › Privacy & Security › Accessibility, or run with --request-permissions)"
            return r
        }
        var total: [Double] = [], appS: [Double] = [], winS: [Double] = [], kidsS: [Double] = []
        var failures = 0, childCount = 0, lastError: AXError = .success

        // Probe: AXUIElementCreateSystemWide → kAXFocusedApplicationAttribute can return
        // kAXErrorCannotComplete (-25204) for some host processes (e.g. Electron/IDE terminals).
        // If so, resolve the focused app via NSWorkspace frontmost pid instead (still a live AX lookup).
        let probeSys = AXUIElementCreateSystemWide()
        var probeRef: CFTypeRef?
        let probe = AXUIElementCopyAttributeValue(probeSys, kAXFocusedApplicationAttribute as CFString, &probeRef)
        let useSystemWide = probe == .success
        r.values["systemWideFocusedAppError"] = Double(probe.rawValue)

        let n = max(1, min(opts.iterations, 500))
        for i in 0..<(3 + n) {
            let t0 = MachClock.nowNanos()
            var app: AXUIElement
            if useSystemWide {
                let sys = AXUIElementCreateSystemWide()
                var appRef: CFTypeRef?
                let e1 = AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &appRef)
                guard e1 == .success, let appObj = appRef, CFGetTypeID(appObj) == AXUIElementGetTypeID() else { failures += 1; lastError = e1; continue }
                app = appObj as! AXUIElement
            } else {
                guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { failures += 1; continue }
                app = AXUIElementCreateApplication(pid)
            }
            let t1 = MachClock.nowNanos()
            var winRef: CFTypeRef?
            let e2 = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef)
            let t2 = MachClock.nowNanos()
            guard e2 == .success, let winObj = winRef, CFGetTypeID(winObj) == AXUIElementGetTypeID() else { failures += 1; lastError = e2; continue }
            let win = winObj as! AXUIElement
            var kidsRef: CFTypeRef?
            let e3 = AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &kidsRef)
            let t3 = MachClock.nowNanos()
            guard e3 == .success else { failures += 1; lastError = e3; continue }
            childCount = (kidsRef as? [AnyObject])?.count ?? 0
            if i >= 3 {
                total.append(elapsedMs(t0, t3)); appS.append(elapsedMs(t0, t1))
                winS.append(elapsedMs(t1, t2)); kidsS.append(elapsedMs(t2, t3))
            }
        }
        r.values["usedSystemWidePath"] = useSystemWide ? 1 : 0
        r.values["lastAXError"] = Double(lastError.rawValue)
        r.values["failures"] = Double(failures)
        r.values["childrenOfFocusedWindow"] = Double(childCount)
        if total.isEmpty {
            r.status = "error"; r.note = "AX chain failed every iteration (last AXError \(lastError.rawValue); no focused window?)"; return r
        }
        r.setPrimary(total)
        r.setSecondary("focused-app", appS)
        r.setSecondary("focused-window", winS)
        r.setSecondary("children", kidsS)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        r.note = "focused app: \(front) via \(useSystemWide ? "systemWide.focusedApplication" : "frontmost pid (systemWide err \(probe.rawValue))"); \(childCount) children; \(failures) failed iterations"
        return r
    }

    // MARK: 4. frame-acq

    private func benchFrameAcquisition() async -> MicroResult {
        var r = MicroResult(id: "frame-acq", title: "ScreenCaptureKit 60 FPS → MTLTexture")
        r.primaryMetric = "CVMetalTextureCache conversion overhead per frame"
        guard screenCaptureGranted else {
            r.status = "skipped"
            r.note = "Screen Recording permission not granted (System Settings › Privacy & Security › Screen & System Audio Recording, or --request-permissions)"
            return r
        }
        guard let device = MTLCreateSystemDefaultDevice() else { r.status = "error"; r.note = "no Metal device"; return r }
        var cacheOut: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cacheOut) == kCVReturnSuccess, let cache = cacheOut else {
            r.status = "error"; r.note = "CVMetalTextureCacheCreate failed"; return r
        }

        let stimulus = opts.stimulus ? await MainActor.run { StimulusWindow() } : nil
        if let stimulus { await MainActor.run { stimulus.start() } }
        defer { if let stimulus { Task { @MainActor in stimulus.stop() } } }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                r.status = "error"; r.note = "no SCDisplay"; return r
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            cfg.width = Int(filter.contentRect.width * scale)
            cfg.height = Int(filter.contentRect.height * scale)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            cfg.queueDepth = 5
            cfg.showsCursor = false

            let collector = FrameCollector(cache: cache, target: max(10, opts.frames))
            let stream = SCStream(filter: filter, configuration: cfg, delegate: collector)
            let q = DispatchQueue(label: "mach.bench.frame-acq", qos: .userInteractive)
            try stream.addStreamOutput(collector, type: .screen, sampleHandlerQueue: q)

            let s0 = MachClock.nowNanos()
            try await stream.startCapture()
            r.values["startCaptureMs"] = round3(elapsedMs(s0, MachClock.nowNanos()))
            let deadline = MachClock.nowNanos() + 8_000_000_000
            while !collector.done && MachClock.nowNanos() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            try? await stream.stopCapture()

            if let err = collector.streamError { r.status = "error"; r.note = "stream stopped: \(err)"; return r }
            r.values["captureWidth"] = Double(cfg.width)
            r.values["captureHeight"] = Double(cfg.height)
            r.values["completeFrames"] = Double(collector.completeFrames)
            r.values["idleFrames"] = Double(collector.idleFrames)
            r.values["otherFrames"] = Double(collector.otherFrames)
            r.values["displayTimeAfterCallback"] = Double(collector.futureDisplayTimes)
            let interval = LatencyStats.compute(from: collector.intervals)
            r.values["effectiveFps"] = interval.meanMs > 0 ? round3(1000 / interval.meanMs) : 0
            guard collector.completeFrames > 0 else {
                r.status = "error"; r.note = "no complete frames delivered in 8 s"; return r
            }
            r.setPrimary(collector.conversions)
            r.setSecondary("frame-interval", collector.intervals)
            if !collector.deliveryLags.isEmpty {
                r.setSecondary("callback-displayTime", collector.deliveryLags)
            }
            if let pb = collector.retainedFrame {
                let ci = CIImage(cvPixelBuffer: pb)
                capturedFrame = CIContext(options: [.useSoftwareRenderer: false]).createCGImage(ci, from: ci.extent)
            }
            r.note = String(format: "%d complete frames @ %.1f fps effective; frame interval p50 %.2f ms",
                            collector.completeFrames, r.values["effectiveFps"] ?? 0, interval.medianMs)
        } catch {
            r.status = "error"
            r.note = "ScreenCaptureKit error: \(error.localizedDescription)"
        }
        return r
    }

    // MARK: 5. ocr-assist

    private func benchOCR() async -> MicroResult {
        var r = MicroResult(id: "ocr-assist", title: "Vision VNRecognizeTextRequest 1920×1080")
        r.primaryMetric = ".fast recognition latency"

        var image: CGImage? = opts.syntheticOCR ? nil : capturedFrame
        var source = "captured SCStream frame"
        if image == nil, !opts.syntheticOCR, screenCaptureGranted {
            // frame-acq not run (e.g. --only ocr-assist): grab a single still.
            image = await captureStill()
        }
        if image == nil {
            image = await MainActor.run { renderSyntheticUI() }
            source = "synthetic 1920×1080 macOS UI render"
        }
        guard let cg = image else { r.status = "error"; r.note = "no image for OCR"; return r }
        r.values["imageWidth"] = Double(cg.width)
        r.values["imageHeight"] = Double(cg.height)

        func runLevel(_ level: VNRequestTextRecognitionLevel) -> (samples: [Double], observations: Int, sample: [String], error: Error?) {
            var samples: [Double] = []
            var obs = 0
            var strings: [String] = []
            for i in 0..<16 { // 1 warmup + 15 timed
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = level
                req.usesLanguageCorrection = level == .accurate
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                let t0 = MachClock.nowNanos()
                do { try handler.perform([req]) } catch { return (samples, obs, strings, error) }
                let t1 = MachClock.nowNanos()
                if i > 0 { samples.append(elapsedMs(t0, t1)) }
                let results = req.results ?? []
                obs = results.count
                strings = results.prefix(6).compactMap { $0.topCandidates(1).first?.string }
            }
            return (samples, obs, strings, nil)
        }

        let fast = runLevel(.fast)
        if let e = fast.error { r.status = "error"; r.note = "Vision .fast failed: \(e)"; return r }
        let accurate = runLevel(.accurate)
        r.setPrimary(fast.samples)
        if accurate.error == nil { r.setSecondary("accurate", accurate.samples) }
        r.values["fastObservations"] = Double(fast.observations)
        r.values["accurateObservations"] = Double(accurate.observations)
        let sample = source.hasPrefix("synthetic") ? " · sample: " + fast.sample.joined(separator: " | ") : ""
        r.note = "source: \(source); fast \(fast.observations) / accurate \(accurate.observations) text observations\(sample)"
        return r
    }

    private func captureStill() async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            cfg.width = Int(filter.contentRect.width * scale)
            cfg.height = Int(filter.contentRect.height * scale)
            cfg.showsCursor = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            log("still capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Table

    private func printTable(_ report: MicroReport, path: String) {
        func fmt(_ v: Double?) -> String { v.map { String(format: "%8.3f", $0) } ?? "       —" }
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count) }
        var out = "\n Project Mach — M6 micro-benchmarks   \(report.machine.model) · \(report.machine.gpu) · \(report.machine.memoryGB) GB · \(report.machine.mainDisplay)\n"
        out += " " + String(repeating: "─", count: 116) + "\n"
        out += " \(pad("stage", 24)) \(pad("status", 8)) \(pad("n", 5))     mean      p50      p95      p99      max  (ms) │  p50 µs   p95 µs\n"
        out += " " + String(repeating: "─", count: 116) + "\n"
        func us(_ v: Double?) -> String { v.map { String(format: "%8.1f", $0) } ?? "       —" }
        func row(_ label: String, _ status: String, _ s: LatencyStats?, _ u: LatencyStats?) {
            out += " \(pad(label, 24)) \(pad(status, 8)) \(pad(s.map { "\($0.count)" } ?? "-", 5)) \(fmt(s?.meanMs)) \(fmt(s?.medianMs)) \(fmt(s?.p95Ms)) \(fmt(s?.p99Ms)) \(fmt(s?.maxMs))      │ \(us(u?.medianMs)) \(us(u?.p95Ms))\n"
        }
        for r in report.results {
            row(r.id, r.status, r.stats, r.statsUs)
            for k in r.secondary.keys.sorted() { row("  ↳ " + k, "", r.secondary[k], r.secondaryUs[k]) }
            if !r.note.isEmpty { out += "     \(r.note)\n" }
        }
        out += " " + String(repeating: "─", count: 116) + "\n"
        out += " report → \(path)\n"
        print(out)
    }
}

// MARK: - Synthetic macOS-like UI (OCR fallback / reproducible input)

@MainActor
func renderSyntheticUI() -> CGImage? {
    let W = 1920, H = 1080
    guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    // Flip to top-left origin for convenient UI layout.
    ctx.translateBy(x: 0, y: CGFloat(H))
    ctx.scaleBy(x: 1, y: -1)
    let gctx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    defer { NSGraphicsContext.restoreGraphicsState() }

    func fill(_ r: CGRect, _ hex: UInt32, radius: CGFloat = 0) {
        ctx.setFillColor(Palette.cg(hex))
        if radius > 0 { ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)); ctx.fillPath() }
        else { ctx.fill(r) }
    }
    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: UInt32 = 0x1F2937) {
        (s as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: Palette.ns(color)])
    }
    func button(_ label: String, _ r: CGRect, primary: Bool = false) {
        fill(r, primary ? 0x2563EB : 0xE5E7EB, radius: 6)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let w = (label as NSString).size(withAttributes: [.font: font]).width
        text(label, r.midX - w / 2, r.minY + (r.height - 16) / 2, weight: .medium, color: primary ? 0xFFFFFF : 0x111827)
    }

    // Desktop + menu bar
    fill(CGRect(x: 0, y: 0, width: W, height: H), 0x1E3A5F)
    fill(CGRect(x: 0, y: 0, width: W, height: 26), 0xF3F4F6)
    var mx: CGFloat = 40
    for (i, m) in ["Finder", "File", "Edit", "View", "Go", "Window", "Help"].enumerated() {
        text(m, mx, 5, weight: i == 0 ? .bold : .regular, color: 0x111827)
        mx += CGFloat(m.count) * 8 + 26
    }
    text("Tue 15 Dec  11:42 PM", CGFloat(W) - 190, 5, color: 0x111827)

    // Main window
    let win = CGRect(x: 260, y: 120, width: 1100, height: 720)
    fill(win, 0xFFFFFF, radius: 10)
    fill(CGRect(x: win.minX, y: win.minY, width: win.width, height: 40), 0xF9FAFB, radius: 10)
    for (i, c) in [UInt32(0xEF4444), 0xF59E0B, 0x10B981].enumerated() {
        ctx.setFillColor(Palette.cg(c)); ctx.fillEllipse(in: CGRect(x: win.minX + 16 + CGFloat(i) * 20, y: win.minY + 14, width: 12, height: 12))
    }
    text("Project Mach — Settings", win.midX - 85, win.minY + 11, weight: .semibold)

    // Sidebar
    fill(CGRect(x: win.minX, y: win.minY + 40, width: 220, height: win.height - 40), 0xF3F4F6)
    for (i, item) in ["General", "Appearance", "Notifications", "Privacy & Security", "Screen Recording", "Accessibility", "Keyboard Shortcuts", "Network"].enumerated() {
        let y = win.minY + 60 + CGFloat(i) * 34
        if i == 4 { fill(CGRect(x: win.minX + 10, y: y - 6, width: 200, height: 28), 0xDBEAFE, radius: 6) }
        text(item, win.minX + 24, y, color: i == 4 ? 0x1D4ED8 : 0x374151)
    }

    // Content
    let cx = win.minX + 260
    text("Screen Recording", cx, win.minY + 64, size: 22, weight: .bold, color: 0x111827)
    text("Allow the applications below to record the contents of your screen and audio.", cx, win.minY + 100, color: 0x4B5563)
    for (i, app) in ["mach-agent", "mach-bench", "Terminal", "Safari", "Xcode"].enumerated() {
        let y = win.minY + 150 + CGFloat(i) * 46
        fill(CGRect(x: cx, y: y - 10, width: 780, height: 40), i % 2 == 0 ? 0xF9FAFB : 0xFFFFFF, radius: 6)
        text(app, cx + 16, y, size: 14, weight: .medium)
        fill(CGRect(x: cx + 720, y: y - 2, width: 40, height: 22), i < 3 ? 0x22C55E : 0xD1D5DB, radius: 11)
    }
    text("Search", cx, win.minY + 410, weight: .semibold)
    fill(CGRect(x: cx, y: win.minY + 434, width: 420, height: 30), 0xF3F4F6, radius: 6)
    text("Filter applications by name…", cx + 12, win.minY + 441, color: 0x9CA3AF)
    text("Latency budget: 50 ms primary, 25 ms stretch. Current median 41.7 ms.", cx, win.minY + 490, color: 0x374151)
    text("Changes take effect after the application is restarted.", cx, win.minY + 516, color: 0x6B7280)
    button("Cancel", CGRect(x: win.maxX - 300, y: win.maxY - 60, width: 120, height: 32))
    button("Save Changes", CGRect(x: win.maxX - 166, y: win.maxY - 60, width: 140, height: 32), primary: true)
    button("Open System Settings", CGRect(x: cx, y: win.maxY - 60, width: 190, height: 32))

    // Context menu
    let menu = CGRect(x: 1420, y: 300, width: 240, height: 230)
    fill(menu, 0xFFFFFF, radius: 8)
    for (i, item) in ["Open", "Open With", "Get Info", "Rename", "Compress", "Duplicate", "Move to Trash"].enumerated() {
        text(item, menu.minX + 16, menu.minY + 12 + CGFloat(i) * 30, color: i == 6 ? 0xDC2626 : 0x111827)
    }

    // Dock
    fill(CGRect(x: 660, y: CGFloat(H) - 76, width: 600, height: 64), 0x374151, radius: 16)

    return ctx.makeImage()
}

/// Entry point for `micro`. Never returns.
@MainActor
func runMicroBenchmarks(_ opts: MicroOptions) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let runner = MicroBenchmarkRunner(options: opts)
    Task.detached(priority: .userInitiated) {
        let code = await runner.run()
        exit(code)
    }
    app.run()
    exit(0)
}
