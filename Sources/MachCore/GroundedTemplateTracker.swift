import CoreVideo
import Foundation
import MachShared
import Metal

public struct GroundedMatch: Sendable {
    public let pixelPoint: CGPoint
    public let screenPoint: CGPoint
    public let pixelBounds: CGRect
    public let screenBounds: CGRect
    /// Similarity relative to the reference patch's own contrast.
    public let confidence: Double
    public let gpuMs: Double
    public let latencyMs: Double
}

/// One anchored control. Multiple instances can share an engine on the same
/// serial worker. Only a compact, immutable reference survives registration.
@available(macOS 26.0, *)
public final class GroundedTemplateTracker {
    private struct Patch {
        let texture: MTLTexture
        let region: CGRect
        let windowID: CGWindowID?
        let pixelsPerPoint: CGSize
        let anchorOffset: CGPoint
        let contrast: Double
        var relativeCenter: CGPoint
    }

    private enum TrackingError: String, LocalizedError {
        case invalidPatch = "Invalid template region or capture pixel format."
        case allocation = "Could not create a Metal template texture."
        case unavailable = "Could not access the captured template pixels."
        var errorDescription: String? { rawValue }
    }

    private let engine: MetalPerceptionEngine
    private var patch: Patch?

    public init(engine: MetalPerceptionEngine) { self.engine = engine }

    public func reset() { patch = nil }

    public func register(frame: CapturedFrame, pixelPoint: CGPoint, patchSize: Int = 48) throws {
        reset()
        let buffer = frame.pixelBuffer
        let area = frame.contentPixels
        guard (8...256).contains(patchSize), area.contains(pixelPoint),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              area.width >= 8, area.height >= 8 else { throw TrackingError.invalidPatch }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw TrackingError.unavailable
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw TrackingError.unavailable }
        let stride = CVPixelBufferGetBytesPerRow(buffer)

        // Shift inward at a boundary to keep a full patch. The model's point
        // can be anywhere in it, so keep its displacement from the center.
        func region(side: Int) -> CGRect {
            let width = min(CGFloat(side), floor(area.maxX) - ceil(area.minX))
            let height = min(CGFloat(side), floor(area.maxY) - ceil(area.minY))
            let x = min(max(ceil(area.minX), (pixelPoint.x - width / 2).rounded()), floor(area.maxX) - width)
            let y = min(max(ceil(area.minY), (pixelPoint.y - height / 2).rounded()), floor(area.maxY) - height)
            return CGRect(x: x, y: y, width: width, height: height)
        }
        func address(_ box: CGRect) -> UnsafeRawPointer {
            UnsafeRawPointer(base.advanced(by: Int(box.minY) * stride + Int(box.minX) * 4))
        }
        var box = region(side: patchSize)
        var contrast = Self.contrast(address(box), stride: stride, size: box.size)
        // Flat button interiors have no translational information. Include
        // surrounding edges when available, keeping the reference bounded.
        if contrast < 0.01, patchSize < 128 {
            box = region(side: min(128, patchSize * 2))
            contrast = Self.contrast(address(box), stride: stride, size: box.size)
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Int(box.width), height: Int(box.height), mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let reference = frame.texture.device.makeTexture(descriptor: descriptor) else {
            throw TrackingError.allocation
        }
        reference.replace(region: MTLRegionMake2D(0, 0, reference.width, reference.height),
                          mipmapLevel: 0, withBytes: address(box), bytesPerRow: stride)
        let anchor = CGPoint(x: pixelPoint.x - box.minX, y: pixelPoint.y - box.minY)
        let region = Self.edgeRegion(address(box), stride: stride, size: box.size, anchor: anchor)
        let center = CGPoint(x: box.minX + region.midX, y: box.minY + region.midY)
        patch = Patch(texture: reference, region: region, windowID: frame.windowID,
                      pixelsPerPoint: Self.scale(frame),
                      anchorOffset: CGPoint(x: pixelPoint.x - center.x, y: pixelPoint.y - center.y),
                      contrast: contrast,
                      relativeCenter: CGPoint(x: center.x - area.minX, y: center.y - area.minY))
    }

    /// Loss clears the reference. Re-ground after a backing-scale change, a
    /// window switch, a featureless reference or a weak match.
    public func track(frame: CapturedFrame, radius: Int = 32) throws -> GroundedMatch? {
        let start = MachClock.nowNanos()
        guard var patch else { return nil }
        self.patch = nil
        let area = frame.contentPixels
        let scale = Self.scale(frame)
        guard patch.windowID == frame.windowID, patch.contrast >= 0.004,
              abs(scale.width / patch.pixelsPerPoint.width - 1) < 0.01,
              abs(scale.height / patch.pixelsPerPoint.height - 1) < 0.01 else { return nil }
        let region = patch.region
        let predicted = CGPoint(x: area.minX + patch.relativeCenter.x, y: area.minY + patch.relativeCenter.y)
        guard region.width <= area.width, region.height <= area.height, area.contains(predicted) else { return nil }
        let result = try engine.track(template: patch.texture, region: region, in: frame.texture,
                                      around: predicted, radius: radius)
        let error = Double(result.meanAbsoluteError)
        let center = result.center
        let box = region.offsetBy(dx: center.x - region.midX, dy: center.y - region.midY)
        let point = CGPoint(x: center.x + patch.anchorOffset.x, y: center.y + patch.anchorOffset.y)
        guard error <= min(0.055, 0.42 * patch.contrast),
              area.contains(box), area.contains(point) else { return nil }
        patch.relativeCenter = CGPoint(x: center.x - area.minX, y: center.y - area.minY)
        self.patch = patch
        return GroundedMatch(pixelPoint: point, screenPoint: frame.screenPoint(point),
                             pixelBounds: box, screenBounds: frame.screenRect(box),
                             confidence: 1 - error / patch.contrast, gpuMs: result.gpuMs,
                             latencyMs: MachClock.elapsedMs(since: start))
    }

    private static func scale(_ frame: CapturedFrame) -> CGSize {
        CGSize(width: frame.contentPixels.width / frame.screenFrame.width,
               height: frame.contentPixels.height / frame.screenFrame.height)
    }

    /// The shader samples both sides of the supplied region's exact edges.
    /// Align those samples with strong image gradients around the anchor to
    /// disambiguate translations smaller than the shader's interior stride.
    private static func edgeRegion(_ bytes: UnsafeRawPointer, stride: Int, size: CGSize,
                                   anchor: CGPoint) -> CGRect {
        var columns = [Int](repeating: 0, count: Int(size.width))
        var rows = [Int](repeating: 0, count: Int(size.height))
        for y in rows.indices {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in columns.indices {
                for c in 0..<3 {
                    let i = 4 * x + c
                    if x > 0 { columns[x] += abs(Int(row[i]) - Int(row[i - 4])) }
                    if y > 0 { rows[y] += abs(Int(row[i]) - Int(row[i - stride])) }
                }
            }
        }
        func span(_ energy: [Int], _ position: CGFloat) -> Range<Int> {
            let pivot = min(energy.count, Int(position) + 1)
            let lower = (0..<pivot).max { energy[$0] < energy[$1] } ?? 0
            let upper = (pivot..<energy.count).max { energy[$0] < energy[$1] } ?? 0
            let end = energy[upper] > 0 ? upper : energy.count
            if end - lower >= 8 { return lower..<end }
            // A single thin stroke needs some context to constrain motion.
            return lower >= energy.count / 2 ? 0..<end : lower..<energy.count
        }
        let x = span(columns, anchor.x), y = span(rows, anchor.y)
        return CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
    }

    /// Compute mean absolute RGB deviation once on registration. Using this
    /// baseline rejects disappearance of a small glyph on a uniform surface,
    /// even when the absolute SAD across the entire patch is small.
    private static func contrast(_ bytes: UnsafeRawPointer, stride: Int, size: CGSize) -> Double {
        let width = Int(size.width), height = Int(size.height)
        let count = Double(width * height)
        var mean = SIMD3<Double>.zero
        for y in 0..<height {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let i = 4 * x
                mean += SIMD3(Double(row[i]), Double(row[i + 1]), Double(row[i + 2]))
            }
        }
        mean /= count
        var absolute = 0.0
        for y in 0..<height {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let i = 4 * x
                absolute += abs(Double(row[i]) - mean.x) + abs(Double(row[i + 1]) - mean.y)
                    + abs(Double(row[i + 2]) - mean.z)
            }
        }
        return absolute / (count * 3 * 255)
    }
}
