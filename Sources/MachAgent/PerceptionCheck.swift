import Foundation
import MachCore
import MachShared
import Metal

/// In-memory fixtures only. This command never accesses the screen or posts input.
@available(macOS 26.0, *)
func checkPerception(device: MTLDevice) throws {
    let engine = try MetalPerceptionEngine(device: device)
    let width = 1920, height = 1080
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                              width: width, height: height, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    func fixture(_ rect: CGRect?, color: UInt32 = 0xffcd7031, circle: Bool = false,
                 background: UInt32 = 0xff242322, noise: Bool = false, clutter: Bool = false) throws -> MTLTexture {
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw AgentError("Texture allocation failed.") }
        var pixels = [UInt32](repeating: background, count: width * height)
        for y in stride(from: 3, to: height, by: 43) {
            for x in 0..<width { pixels[y*width+x] = 0xff797b83 }
        }
        for x in stride(from: 9, to: width, by: 57) {
            for y in 0..<height { pixels[y*width+x] = 0xff797b83 }
        }
        if noise {
            for y in 10..<28 {
                for x in 100..<220 where x % 9 < 2 { pixels[y*width+x] = 0xffeeeeee }
            }
        }
        if clutter {
            for x0 in stride(from: 220, to: 1500, by: 174) {
                for y in 455..<519 {
                    for x in x0..<(x0+64) { pixels[y*width+x] = 0xffbabac1 }
                }
            }
        }
        if let rect {
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) {
                    let distance = hypot(Double(x)+0.5-rect.midX, Double(y)+0.5-rect.midY)
                    if !circle || distance < rect.width/2 { pixels[y*width+x] = color }
                }
            }
        }
        pixels.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: base, bytesPerRow: width * 4)
            }
        }
        return texture
    }
    let a = CGRect(x: 155, y: 284, width: 48, height: 41)
    let b = CGRect(x: 918, y: 697, width: 34, height: 34)
    let first = try fixture(a)
    let second = try fixture(b, color: 0xff52bc74, circle: true, noise: true)
    let blank = try fixture(nil)
    let translated = try fixture(a.offsetBy(dx: 11, dy: -7))
    func verify(_ result: VisualDetection, _ rect: CGRect, _ stage: String) throws -> VisualTarget {
        guard let found = result.target, rect.contains(found.clickPoint),
              hypot(found.centroid.x - rect.midX, found.centroid.y - rect.midY) < 2
        else { throw AgentError("Failed \(stage), observed \(String(describing: result.target))") }
        return found
    }
    _ = try verify(engine.detect(in: fixture(a, clutter: true)), a, "repeated distractors")
    engine.reset()
    let initial = try verify(engine.detect(in: first), a, "bootstrap")
    for _ in 0..<20 {
        let held = try engine.detect(in: first, previousTarget: initial)
        guard held.target == nil, !held.previousDisappeared else {
            throw AgentError("Static content was classified as changed.")
        }
    }
    let moved = try engine.detect(in: second, previousTarget: initial,
                                  dirtyRects: [a, b, CGRect(x: 100, y: 10, width: 120, height: 18)])
    let next = try verify(moved, b, "relocation")
    let empty = try engine.detect(in: blank, previousTarget: next,
                                  dirtyRects: [b, CGRect(x: 100, y: 10, width: 120, height: 18)])
    guard moved.previousDisappeared, empty.previousDisappeared, empty.target == nil else {
        throw AgentError("Disappearance was not isolated from appearance.")
    }
    _ = try verify(engine.detect(in: second), b, "reappearance")
    engine.reset()
    let old = try verify(engine.detect(in: first), a, "tracking setup")
    let adjacent = try engine.detect(in: translated, previousTarget: old)
    _ = try verify(adjacent, a.offsetBy(dx: 11, dy: -7), "overlapping translation")
    guard adjacent.trackingMs > 0 else { throw AgentError("Overlapping change skipped SAD.") }
    engine.reset()
    _ = try engine.detect(in: blank)
    guard try engine.detect(in: fixture(nil, noise: true)).target == nil else {
        throw AgentError("Thin flicker was classified as a solid target.")
    }
    engine.reset()
    let light = try fixture(a, color: 0xff414141, background: 0xffd6d6d6)
    _ = try verify(engine.detect(in: light), a, "dark on light")
    let masked = try engine.detect(in: light, insetTop: Int(a.maxY))
    guard masked.target == nil else { throw AgentError("Top mask failed.") }

    engine.reset()
    _ = try engine.detect(in: blank)
    var gpu = [Double](), wall = [Double](), extraction = [Double](), sad = [Double]()
    for i in 0..<120 {
        try autoreleasepool {
            let left = i.isMultiple(of: 2)
            let diff = try engine.detect(in: left ? first : second)
            _ = try verify(diff, left ? a : b, "temporal change \(i)")
            gpu.append(diff.gpuMs)
            wall.append(diff.submitToCompletionMs)
            extraction.append(diff.extractionMs)
            let track = try engine.track(template: first, region: a, in: translated,
                                         around: CGPoint(x: a.midX, y: a.midY))
            guard track.meanAbsoluteError < 0.02, abs(track.center.x-a.midX-11) < 1,
                  abs(track.center.y-a.midY+7) < 1 else { throw AgentError("SAD tracking failed.") }
            sad.append(track.gpuMs)
        }
    }
    print("Synthetic Metal 4 checks passed on \(device.name), \(width)x\(height), n=\(gpu.count)")
    for (name, samples) in [("GPU change",gpu), ("submit through feedback",wall),
                            ("CPU extraction",extraction), ("GPU SAD",sad)] {
        let stats = LatencyStats.compute(from: samples)
        print("\(name) ms avg=\(stats.meanMs) p50=\(stats.medianMs) p95=\(stats.p95Ms)")
    }
}
