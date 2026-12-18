import ApplicationServices
import CoreImage
import CoreVideo
import MachShared
import Metal

/// One GPU reduction for the spatial fingerprint or exact changed-pixel
/// count. No per-pixel readback and no dependency on an offline Metal toolchain.
package final class ObservationImage {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void observe(texture2d<float, access::read> current [[texture(0)]],
                        texture2d<float, access::read> previous [[texture(1)]],
                        constant uint4& area [[buffer(0)]],
                        constant uint4& prior [[buffer(1)]],
                        device uint4* cells [[buffer(2)]],
                        uint2 cell [[threadgroup_position_in_grid]],
                        uint index [[thread_index_in_threadgroup]]) {
        const uint2 grid = uint2(32, 18);
        uint2 start = area.zw * cell / grid;
        uint2 end = area.zw * (cell + 1) / grid;
        uint2 extent = end - start;
        uint4 totals = 0;
        for (uint i = index; i < extent.x * extent.y; i += 128) {
            uint2 offset = start + uint2(i % extent.x, i / extent.x);
            float4 a = current.read(area.xy + offset);
            totals.xyz += uint3(a.xyz * 255.0f + 0.5f);
            if (prior.z > 0) {
                uint2 mapped = offset * prior.zw / area.zw;
                totals.w += uint(any(a != previous.read(prior.xy + mapped)));
            }
        }
        threadgroup uint4 sums[128];
        sums[index] = totals;
        for (uint stride = 64; stride > 0; stride >>= 1) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (index < stride) sums[index] += sums[index + stride];
        }
        if (index == 0) {
            uint pixels = max(1u, extent.x * extent.y);
            cells[cell.y * grid.x + cell.x] = uint4(sums[0].xyz / pixels, sums[0].w);
        }
    }
    """
    private static let shared: ObservationImage? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return try? ObservationImage(device: device)
    }()

    private static let fallbackContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let context: CIContext
    private let grid = MTLSize(width: 32, height: 18, depth: 1)

    package init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let kernel = library.makeFunction(name: "observe"), let queue = device.makeCommandQueue() else {
            throw DesktopStateEngine.Failure.offDisplay
        }
        self.queue = queue
        pipeline = try device.makeComputePipelineState(function: kernel)
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    /// Convert Quartz global screen-point redaction rectangles into top-left buffer
    /// pixel rectangles relative to `frame.contentPixels`.
    package static func pixelMasks(for screenRects: [CGRect], in frame: CapturedFrame) -> [CGRect] {
        guard !screenRects.isEmpty else { return [] }
        let bounds = frame.contentPixels.integral.intersection(CGRect(
            x: 0, y: 0, width: frame.texture.width, height: frame.texture.height
        ))
        let screen = frame.screenFrame
        guard !bounds.isEmpty, screen.width > 0, screen.height > 0 else { return [] }
        let sx = bounds.width / screen.width
        let sy = bounds.height / screen.height
        return screenRects.compactMap { rect in
            guard !rect.isEmpty, rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { return nil }
            let mapped = CGRect(
                x: bounds.minX + (rect.minX - screen.minX) * sx,
                y: bounds.minY + (rect.minY - screen.minY) * sy,
                width: rect.width * sx,
                height: rect.height * sy
            )
            let clipped = mapped.intersection(bounds)
            return clipped.isEmpty ? nil : clipped
        }
    }

    /// Lightweight bounded AX scan to collect secure/protected field screen rectangles
    /// when a caller encodes a frame without a pre-existing `GoalObservation` discovery.
    package static func secureScreenRects(in context: DesktopContext, budgetMs: Double = 40) -> [CGRect] {
        guard AXIsProcessTrusted(), context.appPID != 0 else { return [] }
        var rects: [CGRect] = []
        let focus = UniversalAppObserver.focus(in: context)
        if let node = focus.node, node.secure {
            rects.append(node.item.frame)
        }
        guard let window = DesktopStateEngine.focusedWindow(context.appPID) else { return rects }
        let start = MachClock.nowNanos()
        let keys = [
            kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXSubroleAttribute,
            kAXHiddenAttribute, "AXProtectedContent", kAXVisibleChildrenAttribute, kAXChildrenAttribute
        ]
        var queue = [window]
        var seen = Set<AXUIElement>()
        var index = 0
        while index < queue.count, MachClock.elapsedMs(since: start) < budgetMs {
            let ref = queue[index]
            index += 1
            guard seen.insert(ref).inserted,
                  let fields = DesktopStateEngine.read(ref, keys, timeout: 0.03),
                  fields[4] as? Bool != true else { continue }
            let role = fields[2] as? String
            let subrole = fields[3] as? String
            let isSecure = subrole == kAXSecureTextFieldSubrole ||
                role == kAXSecureTextFieldSubrole ||
                fields[5] as? Bool == true
            if isSecure {
                if let frame = DesktopStateEngine.frame(fields) {
                    rects.append(frame)
                }
                continue
            }
            if queue.count < 512 {
                let children: [AXUIElement]
                if let vis = fields[6] as? [AXUIElement], !vis.isEmpty {
                    children = vis
                } else {
                    children = (fields[7] as? [AXUIElement]) ?? []
                }
                if !children.isEmpty {
                    queue.append(contentsOf: children.prefix(512 - queue.count))
                }
            }
        }
        return rects
    }

    /// Single centralized privacy-redacted JPEG encoder.
    /// `bounds` and `redactionPixelRects` are in top-left `CVPixelBuffer` pixel coordinates.
    /// Opaque redaction bars are painted BEFORE any scaling or JPEG encoding.
    package static func encodedMaskedJPEG(
        _ buffer: CVPixelBuffer,
        bounds: CGRect,
        redactionPixelRects: [CGRect] = [],
        maxDimension: CGFloat? = nil,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        quality: CGFloat = 0.82
    ) throws -> Data {
        let ciMasks = redactionPixelRects.compactMap { rect -> CGRect? in
            guard !rect.isEmpty, rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { return nil }
            let local = CGRect(
                x: rect.minX - bounds.minX,
                y: bounds.maxY - rect.maxY,
                width: rect.width,
                height: rect.height
            )
            return local.isEmpty ? nil : local
        }
        let ctx = shared?.context ?? fallbackContext
        return try renderAndEncode(
            buffer,
            bounds: bounds,
            ciLocalMasks: ciMasks,
            maxDimension: maxDimension,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            quality: quality,
            using: ctx
        )
    }

    /// Unified crop + secure-field redaction + JPEG encoder for any captured frame.
    package static func maskedCrop(
        _ frame: CapturedFrame,
        bounds: CGRect? = nil,
        maskingScreenRects secure: [CGRect],
        maxDimension: CGFloat? = nil,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        quality: CGFloat = 0.82
    ) throws -> DeepSeekCloudBrain.Crop {
        let textureExtent = CGRect(x: 0, y: 0, width: frame.texture.width, height: frame.texture.height)
        let targetBounds = (bounds ?? frame.contentPixels).integral.intersection(textureExtent)
        guard !targetBounds.isEmpty else { throw DesktopStateEngine.Failure.offDisplay }
        let redactionPixels = pixelMasks(for: secure, in: frame)
        let jpeg = try encodedMaskedJPEG(
            frame.pixelBuffer,
            bounds: targetBounds,
            redactionPixelRects: redactionPixels,
            maxDimension: maxDimension,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            quality: quality
        )
        return .init(jpeg: jpeg, pixelRect: targetBounds)
    }

    private static func renderAndEncode(
        _ buffer: CVPixelBuffer,
        bounds: CGRect,
        ciLocalMasks: [CGRect],
        maxDimension: CGFloat?,
        maxWidth: CGFloat?,
        maxHeight: CGFloat?,
        quality: CGFloat,
        using ciContext: CIContext
    ) throws -> Data {
        let input = CIImage(cvPixelBuffer: buffer)
        guard !bounds.isEmpty, input.extent.contains(bounds),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { throw DesktopStateEngine.Failure.offDisplay }
        let ciRect = CGRect(x: bounds.minX, y: input.extent.height - bounds.maxY,
                            width: bounds.width, height: bounds.height)
        var image = input.cropped(to: ciRect)
            .transformed(by: .init(translationX: -ciRect.minX, y: -ciRect.minY))
        // Paint opaque redaction bars over every sensitive region BEFORE scaling or JPEG encoding.
        for mask in ciLocalMasks {
            let rect = mask.insetBy(dx: -2, dy: -2).integral.intersection(image.extent)
            if !rect.isEmpty {
                image = CIImage(color: .black).cropped(to: rect).composited(over: image)
            }
        }
        if let maxDimension, maxDimension > 0 {
            let maxSide = max(image.extent.width, image.extent.height)
            if maxSide > maxDimension {
                let factor = maxDimension / maxSide
                let width = max(1, (image.extent.width * factor).rounded())
                let height = max(1, (image.extent.height * factor).rounded())
                let sy = height / image.extent.height
                image = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: sy, kCIInputAspectRatioKey: width / image.extent.width / sy
                ]).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            }
        } else if let maxWidth, let maxHeight, maxWidth > 0, maxHeight > 0 {
            let factor = min(1, maxWidth / image.extent.width, maxHeight / image.extent.height)
            if factor < 1 {
                let width = max(1, (image.extent.width * factor).rounded())
                let height = max(1, (image.extent.height * factor).rounded())
                let sy = height / image.extent.height
                image = image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: sy, kCIInputAspectRatioKey: width / image.extent.width / sy
                ]).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        let qualityOption = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = ciContext.jpegRepresentation(of: image, colorSpace: space, options: [qualityOption: quality])
        else { throw DesktopStateEngine.Failure.offDisplay }
        return data
    }

    /// Preserve the original surface's coordinate space when reducing the JPEG.
    static func crop(_ frame: CapturedFrame, masking secure: [CGRect]) throws -> DeepSeekCloudBrain.Crop {
        try maskedCrop(frame, maskingScreenRects: secure, maxWidth: 1280, maxHeight: 720, quality: 0.82)
    }

    package func jpeg(_ buffer: CVPixelBuffer, bounds: CGRect, masks: [CGRect]) throws -> Data {
        try Self.renderAndEncode(
            buffer,
            bounds: bounds,
            ciLocalMasks: masks,
            maxDimension: nil,
            maxWidth: 1280,
            maxHeight: 720,
            quality: 0.82,
            using: context
        )
    }

    private func region(_ rect: CGRect, in texture: MTLTexture) throws -> SIMD4<UInt32> {
        let box = rect.integral.intersection(CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        guard !box.isEmpty else { throw DesktopStateEngine.Failure.offDisplay }
        return SIMD4(UInt32(box.minX), UInt32(box.minY), UInt32(box.width), UInt32(box.height))
    }

    package func measure(_ image: MTLTexture, bounds: CGRect, previous: MTLTexture? = nil,
                         priorBounds: CGRect? = nil) throws -> (fingerprint: String, visualDeltaPct: Double) {
        var area = try region(bounds, in: image)
        var prior = try previous.map { try region(priorBounds ?? bounds, in: $0) } ?? .zero
        let count = grid.width * grid.height
        let stride = MemoryLayout<SIMD4<UInt32>>.stride
        guard let output = queue.device.makeBuffer(length: stride * count, options: .storageModeShared),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { throw DesktopStateEngine.Failure.offDisplay }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(image, index: 0)
        encoder.setTexture(previous ?? image, index: 1)
        encoder.setBytes(&area, length: stride, index: 0)
        encoder.setBytes(&prior, length: stride, index: 1)
        encoder.setBuffer(output, offset: 0, index: 2)
        encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw DesktopStateEngine.Failure.offDisplay }
        let cells = output.contents().assumingMemoryBound(to: SIMD4<UInt32>.self)
        var digest: UInt64 = 14695981039346656037
        var changed: UInt64 = 0
        for i in 0..<count {
            let tile = cells[i]
            let quantized = (tile.x >> 3) | ((tile.y >> 3) << 5) | ((tile.z >> 3) << 10)
            digest = (digest ^ UInt64(quantized)) &* 1099511628211
            changed += UInt64(tile.w)
        }
        return (String(digest, radix: 16), Double(changed) * 100 / (Double(area.z) * Double(area.w)))
    }

    static func fingerprint(_ frame: CapturedFrame) throws -> String {
        guard let shared else { throw DesktopStateEngine.Failure.offDisplay }
        return try shared.measure(frame.texture, bounds: frame.contentPixels).fingerprint
    }

    /// Measure real RGBA changes, rather than estimating a percentage from
    /// hash distance. Resized windows are compared in normalized coordinates.
    static func visualDeltaPct(_ frame: CapturedFrame, from before: CapturedFrame) -> Double {
        // Without evidence never count a failed measurement as progress.
        measuredDelta(frame, from: before) ?? 0
    }

    static func measuredDelta(_ frame: CapturedFrame, from before: CapturedFrame) -> Double? {
        try? shared?.measure(frame.texture, bounds: frame.contentPixels,
                             previous: before.texture, priorBounds: before.contentPixels).visualDeltaPct
    }
}
