import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

package struct TemporalStoryboard: Sendable {
    package let frameCount: Int
    package let durationSeconds: Double
    package let motionPctPerInterval: [Double]
    package let contactSheetJPEG: Data
    package let summary: String
}

package enum TemporalScreenWatcher {
    private static let renderer = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    private enum Failure: LocalizedError {
        case invalidSheet, unavailable, protectedField, motion

        var errorDescription: String? {
            switch self {
            case .invalidSheet: return "A storyboard needs 2–6 timestamped images and room for their labels."
            case .unavailable: return "Screen capture is unavailable. Check Screen Recording access and the target window."
            case .protectedField: return "Capture stopped because a secure field is focused."
            case .motion: return "Could not measure the change between frames."
            }
        }
    }

    /// Downsample large frames in a single Core Image graph. Near-native tiles
    /// can draw directly into the label bitmap and skip cold GPU initialization.
    package static func composeContactSheet(images: [(image: CGImage, timestampSec: Double)],
                                            maxWidth: Int = 1280) throws -> Data {
        let columns = images.count == 3 || images.count > 4 ? 3 : 2
        guard (2...6).contains(images.count), maxWidth >= 48 * columns,
              images.allSatisfy({ $0.timestampSec.isFinite && $0.timestampSec >= 0 }),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.invalidSheet }
        let rows = (images.count + columns - 1) / columns
        let width = min(maxWidth, 4096)
        let gutter = max(1, width / 320)
        let tileWidth = (width - (columns - 1) * gutter) / columns
        let first = images[0].image
        let ratio = min(1.6, max(0.32, Double(first.height) / Double(first.width)))
        let tileHeight = Int((Double(tileWidth) * ratio).rounded())
        let height = rows * tileHeight + (rows - 1) * gutter
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MediaTools.Failure.encoding }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var sheet: CIImage?
        if images.contains(where: { $0.image.width > tileWidth * 3 / 2 || $0.image.height > tileHeight * 3 / 2 }) {
            sheet = CIImage(color: .black).cropped(to: canvas)
        } else {
            bitmap.setFillColor(gray: 0, alpha: 1)
            bitmap.fill(canvas)
            bitmap.interpolationQuality = .high
        }
        for (index, frame) in images.enumerated() {
            let row = index / columns
            let unused = max(0, (row + 1) * columns - images.count)
            let x = (index % columns) * (tileWidth + gutter) + unused * (tileWidth + gutter) / 2
            let y = (rows - 1 - row) * (tileHeight + gutter)
            let tile = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)
            let size = CGSize(width: frame.image.width, height: frame.image.height)
            let scale = min(tile.width / size.width, tile.height / size.height)
            let move = CGAffineTransform(translationX: (tile.midX - size.width * scale / 2).rounded(),
                                         y: (tile.midY - size.height * scale / 2).rounded())
            let fit = move.scaledBy(x: scale, y: scale)
            if let background = sheet {
                let image = CIImage(cgImage: frame.image).transformed(by: fit, highQualityDownsample: true)
                sheet = image.cropped(to: tile).composited(over: background)
            } else {
                bitmap.draw(frame.image, in: CGRect(origin: .zero, size: size).applying(fit))
            }
            drawTimestamp(frame.timestampSec, in: tile, on: bitmap)
        }
        guard let overlay = bitmap.makeImage() else { throw MediaTools.Failure.encoding }
        if let sheet {
            let result = CIImage(cgImage: overlay).composited(over: sheet)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            guard let jpeg = renderer.jpegRepresentation(of: result, colorSpace: space, options: [quality: 0.92])
            else { throw MediaTools.Failure.encoding }
            return jpeg
        }
        let jpeg = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw MediaTools.Failure.encoding }
        CGImageDestinationAddImage(output, overlay, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw MediaTools.Failure.encoding }
        return jpeg as Data
    }

    private static func drawTimestamp(_ seconds: Double, in tile: CGRect, on labels: CGContext) {
        let size = min(28, tile.width / 7, max(13, (tile.width / 32).rounded()))
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let text = NSAttributedString(string: String(format: "t=%.1fs", seconds), attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(text)
        let pad = (size * 0.4).rounded()
        let badge = CGRect(x: tile.minX + pad, y: tile.minY + pad,
                           width: ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 2 * pad,
                           height: size + pad)
        labels.saveGState()
        defer { labels.restoreGState() }
        labels.clip(to: tile)
        labels.setFillColor(gray: 0, alpha: 0.92)
        labels.addPath(CGPath(roundedRect: badge, cornerWidth: pad, cornerHeight: pad, transform: nil))
        labels.fillPath()
        labels.textPosition = CGPoint(x: badge.minX + pad, y: (badge.midY - CTFontGetCapHeight(font) / 2).rounded())
        CTLineDraw(line, labels)
    }

    package static func watchScreen(durationSeconds: Double = 3.0, frameCount: Int = 4,
                                    context: DesktopContext?,
                                    existingStream: ScreenCapturePipeline? = nil) async throws -> TemporalStoryboard {
        try Task.checkCancellation()
        let count = min(6, max(2, frameCount))
        let duration = durationSeconds.isNaN ? 3 : min(8, max(0.5, durationSeconds))
        guard CGPreflightScreenCaptureAccess(), let device = MTLCreateSystemDefaultDevice()
        else { throw Failure.unavailable }

        // Reuse the caller's live stream (from FastCapturePool) when available to avoid
        // opening a conflicting duplicate SCStream on the same window.
        let ownsStream = existingStream == nil
        let stream: ScreenCapturePipeline
        var masks: [CGRect] = []
        if let context, context.windowID != kCGNullWindowID {
            let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, context.windowID) as? [NSDictionary]
            guard windows?.first?[kCGWindowOwnerPID] as? pid_t == context.appPID,
                  windows?.first?[kCGWindowIsOnscreen] as? Bool == true else { throw MediaTools.Failure.windowUnavailable }
            let discovery = try await UniversalAppObserver.discover(context)
            guard !discovery.secureFocus else { throw Failure.protectedField }
            masks = discovery.masked
            if let existingStream {
                stream = existingStream
            } else {
                stream = try ScreenCapturePipeline(device: device, retainLatest: true)
                try await stream.start(windowID: context.windowID, fps: 60)
            }
        } else {
            guard context == nil || context?.frame == CGDisplayBounds(CGMainDisplayID())
            else { throw MediaTools.Failure.windowUnavailable }
            if let existingStream {
                stream = existingStream
            } else {
                stream = try ScreenCapturePipeline(device: device, retainLatest: true)
                try await stream.start(windowTitle: nil, fps: 60)
            }
        }

        var images: [(image: CGImage, timestampSec: Double)] = []
        var deltas: [Double] = []
        do {
            let timeout = ContinuousClock.now + .milliseconds(1500)
            while stream.latest == nil {
                guard ContinuousClock.now < timeout else { throw Failure.unavailable }
                try await Task.sleep(for: .milliseconds(5))
            }
            // Schedule from one monotonic origin, without accumulating rendering time.
            // An idle screen legitimately reuses its last complete sample.
            let start = ContinuousClock.now
            var previous: CapturedFrame?
            for index in 0..<count {
                let offset = duration * Double(index) / Double(count - 1)
                try await Task.sleep(until: start + .seconds(offset), tolerance: .milliseconds(2))
                try Task.checkCancellation()
                guard let frame = stream.latest else { throw Failure.unavailable }
                let seconds = index == 0 ? 0 : start.duration(to: .now) / .seconds(1)
                if let context, UniversalAppObserver.focus(in: context).secure { throw Failure.protectedField }
                if let previous {
                    guard let delta = ObservationImage.measuredDelta(frame, from: previous) else { throw Failure.motion }
                    deltas.append(delta)
                }
                images.append((try preview(frame, masking: masks), seconds))
                previous = frame
            }
        } catch {
            if ownsStream { await stream.stop() }
            throw error
        }
        if ownsStream { await stream.stop() }
        try Task.checkCancellation()
        let elapsed = images[count - 1].timestampSec
        let jpeg = try composeContactSheet(images: images)
        let motion = deltas.map { String(format: "%.1f%%", $0) }.joined(separator: ", ")
        let summary = String(format: "Captured %d keyframes over %.1fs", count, elapsed) + " (motion deltas: \(motion))"
        return TemporalStoryboard(frameCount: count, durationSeconds: elapsed, motionPctPerInterval: deltas,
                                  contactSheetJPEG: jpeg, summary: summary)
    }

    /// Copy a bounded preview before releasing the live surface. The capture
    /// geometry uses top-left coordinates while Core Image measures from below.
    private static func preview(_ frame: CapturedFrame, masking masks: [CGRect]) throws -> CGImage {
        let source = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let pixels = frame.contentPixels
        let bounds = CGRect(x: pixels.minX, y: source.extent.height - pixels.maxY,
                            width: pixels.width, height: pixels.height)
        var image = source.cropped(to: bounds)
        let screen = frame.screenFrame
        for mask in masks {
            let rect = CGRect(x: bounds.minX + (mask.minX - screen.minX) * bounds.width / screen.width,
                              y: bounds.minY + (screen.maxY - mask.maxY) * bounds.height / screen.height,
                              width: mask.width * bounds.width / screen.width,
                              height: mask.height * bounds.height / screen.height)
            image = CIImage(color: .black).cropped(to: rect.insetBy(dx: -2, dy: -2)).composited(over: image)
        }
        let scale = min(1, 1280 / bounds.width, 1280 / bounds.height)
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        let small = image.cropped(to: bounds).transformed(by: transform, highQualityDownsample: true)
        guard let result = renderer.createCGImage(small, from: small.extent, format: .BGRA8,
                                                  colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false)
        else { throw MediaTools.Failure.encoding }
        return result
    }

    /// Pure snapshot formatting. No second AX walk, screen capture or OCR pass.
    package static func analyzeScreenDigest(snapshot: UniversalAppObserver.Snapshot, extraOCR: [String]) -> String {
        func clean(_ text: String) -> String {
            guard text.utf8.count <= 2048, !HybridToolkit.containsSecret(text) else { return "[redacted]" }
            return String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(160))
        }
        func list(_ values: [String], limit: Int, separator: String = " · ") -> String {
            var seen = Set<String>()
            var lines: [String] = []
            for value in values {
                let line = clean(value)
                if !line.isEmpty, seen.insert(line).inserted { lines.append(line) }
                if lines.count == limit { break }
            }
            return lines.isEmpty ? "none" : lines.joined(separator: separator)
        }
        let frame = snapshot.windowFrame
        let geometry = String(format: "%.0f×%.0f at (%.0f, %.0f)", frame.width, frame.height, frame.minX, frame.minY)
        var lines = [
            "Active app: \(clean(snapshot.appName)) (\(clean(snapshot.bundleID)), PID \(snapshot.pid))",
            "Window: \(clean(snapshot.windowTitle)) · \(geometry) pt" + (snapshot.modal ? " · modal" : ""),
            "Visible windows: \(list(snapshot.visibleWindows, limit: snapshot.visibleWindows.count, separator: " | "))"
        ]
        if snapshot.secureFocus {
            lines.append("Focused control: [secure]")
        } else if let focus = snapshot.focused ?? snapshot.elements.first(where: \.focused) {
            let detail = [focus.role, focus.label, focus.value].compactMap { $0 }.joined(separator: " ")
            lines.append("Focused control: \(clean(detail))")
        } else {
            lines.append("Focused control: none")
        }
        lines.append("Readouts: \(list(snapshot.readouts, limit: 25))")
        if !snapshot.openMenuItems.isEmpty {
            lines.append("Open menu: \(list(snapshot.openMenuItems, limit: 15))")
        }
        if !snapshot.secureFocus {
            let controls = snapshot.elements.filter { !$0.menu && !$0.label.isEmpty }
            if !controls.isEmpty { lines.append("Controls: \(list(controls.map(\.label), limit: 12))") }
            let words = Array(extraOCR.prefix(20)) + snapshot.ocr.map(\.label) + extraOCR.dropFirst(20).prefix(20)
            lines.append("OCR: \(list(words, limit: 40))")
        }
        return lines.joined(separator: "\n")
    }
}
