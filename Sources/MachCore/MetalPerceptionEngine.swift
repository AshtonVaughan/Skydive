import Foundation
import MachShared
import Metal
import Synchronization

public struct VisualTarget {
    public let bounds: CGRect
    public let centroid: CGPoint
    /// The nearest foreground pixel to the centroid, including for hollow shapes.
    public let clickPoint: CGPoint
    public let pixelCount: Int
    public let score: Double

    fileprivate func translated(to center: CGPoint) -> Self {
        let dx = center.x - bounds.midX, dy = center.y - bounds.midY
        return Self(bounds: bounds.offsetBy(dx: dx, dy: dy),
                    centroid: CGPoint(x: centroid.x + dx, y: centroid.y + dy),
                    clickPoint: CGPoint(x: clickPoint.x + dx, y: clickPoint.y + dy),
                    pixelCount: pixelCount, score: score)
    }
}

public struct VisualDetection {
    public let target: VisualTarget?
    public let previousDisappeared: Bool
    public let gpuMs: Double
    public let submitToCompletionMs: Double
    public let extractionMs: Double
    public let trackingMs: Double
}

public struct TemplateMatch {
    public let center: CGPoint
    public let meanAbsoluteError: Float
    public let gpuMs: Double
}

private struct MetalFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct CompiledPerceptionPipelines: @unchecked Sendable {
    let library: MTLLibrary
    let detector: MTLComputePipelineState
    let tracker: MTLComputePipelineState
}

private final class PerceptionPipelineCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UInt64: CompiledPerceptionPipelines] = [:]

    func pipelines(for device: MTLDevice) throws -> CompiledPerceptionPipelines {
        let key = device.registryID
        lock.lock()
        if let cached = entries[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let mslSource = PerceptionShaders.source
        let library = try device.makeLibrary(source: mslSource, options: nil)
        func makePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw MetalFailure("Missing \(name)") }
            return try device.makeComputePipelineState(function: function)
        }
        let detector = try makePipeline("detect_visual_change_kernel")
        let tracker = try makePipeline("track_template_kernel")
        guard detector.threadExecutionWidth == 32, MemoryLayout<VisualTile>.stride == 32
        else { throw MetalFailure("Unsupported SIMD width or tile layout.") }

        let compiled = CompiledPerceptionPipelines(library: library, detector: detector, tracker: tracker)
        lock.lock()
        if let existing = entries[key] {
            lock.unlock()
            return existing
        }
        entries[key] = compiled
        lock.unlock()
        return compiled
    }
}

/// A single consumer owns the engine. The capture callback can publish another
/// frame while the consumer waits for GPU feedback on its dedicated thread.
@available(macOS 26.0, *)
public final class MetalPerceptionEngine {
    private static let pipelineCache = PerceptionPipelineCache()
    private let device: MTLDevice
    private let queue: MTL4CommandQueue
    private let command: MTL4CommandBuffer
    private let allocator: MTL4CommandAllocator
    private let table: MTL4ArgumentTable
    private let residency: MTLResidencySet
    private let detector: MTLComputePipelineState
    private let tracker: MTLComputePipelineState
    private let params: MTLBuffer
    private var history: MTLBuffer?
    private var patchTexture: MTLTexture?
    private var tiles: MTLBuffer?
    private var scores: MTLBuffer?
    private var size = CGSize.zero
    private var activeROI = CGRect.null
    private var age: UInt32 = 0
    private var components = TileComponents()
    private static let maxRegions = 8

    public init(device: MTLDevice) throws {
        guard device.supportsFamily(.metal4), let queue = device.makeMTL4CommandQueue(),
              let command = device.makeCommandBuffer(), let allocator = device.makeCommandAllocator(),
              let params = device.makeBuffer(length: 64 + Self.maxRegions * 16, options: .storageModeShared)
        else { throw MetalFailure("A Metal 4 GPU and command queue are required.") }
        self.device = device
        self.queue = queue
        self.command = command
        self.allocator = allocator
        self.params = params
        let bindings = MTL4ArgumentTableDescriptor()
        bindings.maxBufferBindCount = 3
        bindings.maxTextureBindCount = 2
        bindings.initializeBindings = true
        table = try device.makeArgumentTable(descriptor: bindings)
        residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())

        let compiled = try Self.pipelineCache.pipelines(for: device)
        detector = compiled.detector
        tracker = compiled.tracker
    }

    public func reset() { age = 0 }

    /// Texture coordinates are physical pixels relative to the top-left corner.
    public func detect(in texture: MTLTexture, content: CGRect? = nil, insetTop: Int = 0,
                       previousTarget: VisualTarget? = nil, dirtyRects: [CGRect] = []) throws -> VisualDetection {
        let extent = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        var roi = (content ?? extent).intersection(extent).integral
        guard insetTop >= 0, !roi.isEmpty, CGFloat(insetTop) < roi.height else {
            throw MetalFailure("The top inset must leave at least one row of captured content.")
        }
        roi.origin.y += CGFloat(insetTop)
        roi.size.height -= CGFloat(insetTop)
        let columns = (texture.width + 7) / 8, rows = (texture.height + 7) / 8
        if size != extent.size {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                      width: texture.width, height: texture.height,
                                                                      mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            patchTexture = device.makeTexture(descriptor: descriptor)
            history = device.makeBuffer(length: texture.width * texture.height * 8, options: .storageModePrivate)
            tiles = device.makeBuffer(length: columns * rows * MemoryLayout<VisualTile>.stride,
                                      options: .storageModeShared)
            age = 0
            size = extent.size
        }
        if activeROI != roi { activeROI = roi; age = 0 }
        guard let history, let tiles, let patchTexture else { throw MetalFailure("Cannot allocate the perception buffers.") }
        // Freeze the prior under the acquired object even if the UI is
        // stationary for many frames. Otherwise its removal becomes novelty.
        let old = previousTarget?.bounds.intersection(roi) ?? .null
        var regions = SIMD8<UInt32>.zero
        let patch = old.isEmpty ? .null : bordered(old, in: extent)
        if age != 0, !old.isEmpty {
            regions = SIMD8(UInt32(old.minX), UInt32(old.minY), UInt32(old.maxX), UInt32(old.maxY),
                            UInt32(patch.minX), UInt32(patch.minY), UInt32(patch.maxX), UInt32(patch.maxY))
        }
        params.contents().advanced(by: 32).storeBytes(of: regions, as: SIMD8<UInt32>.self)
        let damage = age < 10 ? 0 : encodeDamage(dirtyRects, roi: roi, patch: patch)
        let args = SIMD8<UInt32>(UInt32(roi.minX), UInt32(roi.minY), UInt32(roi.maxX), UInt32(roi.maxY),
                                 age, damage, 0, 0)
        let start = MachClock.nowNanos()
        let gpu = try dispatch(detector, image: texture, output: tiles, history: history,
                               reference: patchTexture, arguments: args,
                               groups: MTLSize(width: columns, height: rows, depth: 1),
                               threads: MTLSize(width: 32, height: 1, depth: 1))
        let wall = MachClock.elapsedMs(since: start)
        let extractionStart = MachClock.nowNanos()
        let map = tiles.contents().assumingMemoryBound(to: VisualTile.self)
        let (candidate, disappeared, changed) = components.extract(
            map, columns: columns, rows: rows, roi: roi, bootstrap: age == 0, previous: age == 0 ? nil : previousTarget
        )
        var target = candidate
        let extractionMs = MachClock.elapsedMs(since: extractionStart)
        var trackerMs = 0.0
        var trackerWall = 0.0
        // A translation can expose just a thin leading edge. Refine it from
        // the saved patch, without pinning any of SCK's three surfaces.
        if changed, !disappeared, let previousTarget, roi.contains(patch),
           candidate.map({ patch.intersects($0.bounds) }) ?? true {
            let start = MachClock.nowNanos()
            let prediction = CGPoint(x: old.midX, y: old.midY)
            let match = try track(template: patchTexture, region: old, in: texture, around: prediction)
            trackerWall = MachClock.elapsedMs(since: start)
            trackerMs = match.gpuMs
            if match.meanAbsoluteError < 0.04 {
                target = match.center == prediction ? nil : previousTarget.translated(to: match.center)
            }
        }
        age = min(10, age + 1)
        return VisualDetection(target: target, previousDisappeared: disappeared, gpuMs: gpu,
                               submitToCompletionMs: wall + trackerWall, extractionMs: extractionMs,
                               trackingMs: trackerMs)
    }

    /// Scan the whole frame while learning or when metadata is missing,
    /// fragmented or already covers the full image. Always refresh the patch.
    private func encodeDamage(_ dirty: [CGRect], roi: CGRect, patch: CGRect) -> UInt32 {
        guard !dirty.isEmpty, dirty.count < Self.maxRegions else { return 0 }
        var count = 0
        func append(_ rect: CGRect) {
            let box = rect.intersection(roi).integral
            guard !box.isEmpty else { return }
            let bounds = SIMD4<UInt32>(UInt32(box.minX), UInt32(box.minY), UInt32(box.maxX), UInt32(box.maxY))
            params.contents().advanced(by: 64 + count * 16).storeBytes(of: bounds, as: SIMD4<UInt32>.self)
            count += 1
        }
        for rect in dirty {
            if rect.contains(roi) { return 0 }
            append(rect)
        }
        if !patch.isEmpty { append(patch) }
        return UInt32(count)
    }

    private func bordered(_ box: CGRect, in extent: CGRect) -> CGRect {
        let border = max(2, min(box.width, box.height) * 0.12)
        return box.insetBy(dx: -border, dy: -border).integral.intersection(extent)
    }

    /// Search the original patch plus a small border at integer offsets within
    /// radius of its predicted center. A lower residual means a closer match.
    public func track(template: MTLTexture, region: CGRect, in image: MTLTexture,
                      around center: CGPoint, radius: Int = 24) throws -> TemplateMatch {
        let extent = CGRect(x: 0, y: 0, width: template.width, height: template.height)
        let box = region.integral
        guard !box.isEmpty, extent.contains(box), (0...256).contains(radius),
              CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(center)
        else { throw MetalFailure("Invalid template region, predicted center or search radius.") }
        let patch = bordered(box, in: extent)
        let dx = box.midX - patch.minX, dy = box.midY - patch.minY
        let x = Int((center.x - dx).rounded()), y = Int((center.y - dy).rounded())
        let x0 = max(0, x - radius), y0 = max(0, y - radius)
        let nx = min(image.width - Int(patch.width), x + radius) - x0 + 1
        let ny = min(image.height - Int(patch.height), y + radius) - y0 + 1
        guard nx > 0, ny > 0 else { throw MetalFailure("Template lies outside the search area.") }
        let bytes = nx * ny * MemoryLayout<Float>.stride
        if (scores?.length ?? 0) < bytes { scores = device.makeBuffer(length: bytes, options: .storageModeShared) }
        guard let scores else { throw MetalFailure("Cannot allocate SAD scores.") }
        let args = SIMD8<UInt32>(UInt32(patch.minX), UInt32(patch.minY), UInt32(patch.width), UInt32(patch.height),
                                 UInt32(x0), UInt32(y0), UInt32(nx), UInt32(ny))
        let edges = SIMD4<UInt32>(UInt32(box.minX - patch.minX), UInt32(box.maxX - patch.minX),
                                  UInt32(box.minY - patch.minY), UInt32(box.maxY - patch.minY))
        params.contents().advanced(by: 32).storeBytes(of: edges, as: SIMD4<UInt32>.self)
        let gpu = try dispatch(tracker, image: image, output: scores, reference: template,
                               arguments: args, groups: MTLSize(width: (nx+7)/8, height: (ny+7)/8, depth: 1),
                               threads: MTLSize(width: 8, height: 8, depth: 1))
        let data = scores.contents().assumingMemoryBound(to: Float.self)
        var best = 0, distance = Int.max
        for i in 0..<(nx * ny) where data[i] <= data[best] {
            let u = x0 + i % nx - x, v = y0 + i / nx - y
            let d = u*u + v*v
            if data[i] < data[best] || d < distance { best = i; distance = d }
        }
        return TemplateMatch(center: CGPoint(x: CGFloat(x0 + best % nx) + dx,
                                             y: CGFloat(y0 + best / nx) + dy),
                             meanAbsoluteError: data[best], gpuMs: gpu)
    }

    private func dispatch(_ pipeline: MTLComputePipelineState, image: MTLTexture, output: MTLBuffer,
                          history: MTLBuffer? = nil, reference: MTLTexture? = nil,
                          arguments: SIMD8<UInt32>, groups: MTLSize, threads: MTLSize) throws -> Double {
        guard image.device.registryID == device.registryID,
              reference == nil || reference?.device.registryID == device.registryID
        else { throw MetalFailure("Texture belongs to a different Metal device.") }
        params.contents().storeBytes(of: arguments, as: SIMD8<UInt32>.self)
        residency.addAllocation(params)
        residency.addAllocation(output)
        residency.addAllocation(image)
        table.setAddress(output.gpuAddress, index: 0)
        table.setAddress(params.gpuAddress, index: 2)
        table.setTexture(image.gpuResourceID, index: 0)
        if let history {
            residency.addAllocation(history)
            table.setAddress(history.gpuAddress, index: 1)
        }
        if let reference {
            residency.addAllocation(reference)
            table.setTexture(reference.gpuResourceID, index: 1)
        }
        residency.commit()
        // The residency set must release the capture surface after completion.
        defer {
            residency.removeAllAllocations()
            residency.commit()
        }
        allocator.reset()
        command.beginCommandBuffer(allocator: allocator)
        command.useResidencySet(residency)
        guard let encoder = command.makeComputeCommandEncoder() else {
            command.endCommandBuffer()
            throw MetalFailure("Cannot create a compute encoder.")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(table)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: groups, threadsPerThreadgroup: threads)
        encoder.endEncoding()
        command.endCommandBuffer()

        let completed = DispatchSemaphore(value: 0)
        let result = Mutex<Result<Double, Error>>(.failure(MetalFailure("Missing GPU feedback.")))
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { feedback in
            result.withLock {
                if let error = feedback.error { $0 = .failure(error) }
                else { $0 = .success((feedback.gpuEndTime - feedback.gpuStartTime) * 1_000) }
            }
            completed.signal()
        }
        queue.commit([command], options: options)
        completed.wait()
        return try result.withLock { try $0.get() }
    }
}
