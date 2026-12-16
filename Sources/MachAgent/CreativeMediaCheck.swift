import CoreGraphics
import Foundation
import ImageIO
import MachCore
import UniformTypeIdentifiers

/// Synthetic inputs only. No live screen capture, mail composition or script execution.
package enum CreativeMediaCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    package static func run() async throws {
        try checkStoryboard()
        try checkDigest()

        let draft = await CreativeMediaTools.draftEmail(to: "review@example.org", subject: "Review",
                                                       body: #"First line\npassword=fixture"#, attachmentPath: nil)
        guard !draft.ok, draft.data == nil, !draft.summary.contains("fixture") else {
            throw Failure("Sensitive draft content was accepted or echoed.")
        }
        for enabled in [false, true] {
            let blender = await CreativeMediaTools.blenderScriptHelper(
                scriptBody: "pass", blendFilePath: nil, approved: enabled, approval: { _ in !enabled })
            guard !blender.ok else { throw Failure("An unapproved Blender script was accepted.") }
        }

        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        try await checkWrites(in: directory)
    }

    private static func checkStoryboard() throws {
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)]
        var frames: [(image: CGImage, timestampSec: Double)] = []
        for (index, color) in colors.enumerated() {
            guard let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space, bitmapInfo: format)
            else { throw Failure("Could not allocate a storyboard frame.") }
            context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            guard let image = context.makeImage() else { throw Failure("Could not draw a storyboard frame.") }
            frames.append((image, Double(index)))
        }
        let start = ContinuousClock.now
        let jpeg = try TemporalScreenWatcher.composeContactSheet(images: frames)
        let elapsed = start.duration(to: .now)
        guard elapsed < .milliseconds(100) else { throw Failure("Storyboard composition took \(elapsed).") }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil), sheet.width <= 1280
        else { throw Failure("The storyboard was not a decodable JPEG within the width limit.") }

        // Sample the four cell centers to catch blank frames, duplicates and reversed rows.
        var pixels = [UInt8](repeating: 0, count: 16)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let sample = CGContext(data: bytes.baseAddress, width: 2, height: 2, bitsPerComponent: 8,
                                         bytesPerRow: 8, space: space, bitmapInfo: format)
            else { throw Failure("Could not sample the storyboard.") }
            sample.interpolationQuality = .none
            sample.draw(sheet, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        for (index, color) in colors.enumerated() {
            for (channel, value) in [color.0, color.1, color.2].enumerated() {
                guard (pixels[index * 4 + channel] > 127) == (value == 1)
                else { throw Failure("Storyboard frame \(index) is missing or out of order.") }
            }
        }
        print("Composed four storyboard frames in \(elapsed).")
    }

    private static func checkDigest() throws {
        let focus = try JSONDecoder().decode(UniversalAppObserver.Element.self, from: Data("""
            {"id":1,"label":"Volume","role":"AXSlider","value":"73%","focused":true,
             "frame":[[12,23],[80,32]],"center":[40,50],"screenCenter":[30,40]}
            """.utf8))
        func digest(secure: Bool) -> String {
            let snapshot = UniversalAppObserver.Snapshot(
                appName: "Player", bundleID: "test.video", pid: 12, windowID: 7, windowTitle: "Coast.mov",
                windowFrame: CGRect(x: -1320, y: 50, width: 1280, height: 720), runningApps: [],
                menuBar: [], openMenuItems: [], elements: [], ocr: [], focused: focus,
                secureFocus: secure, modal: false, fingerprint: "fixture", readouts: ["24 fps", "Playing"],
                visibleWindows: ["Notes · Agenda (left)", "Preview · Map (right)"])
            return TemporalScreenWatcher.analyzeScreenDigest(snapshot: snapshot, extraOCR: ["Chapter three"])
        }
        let plain = digest(secure: false)
        let expected = ["Player", "Coast.mov", "1280", "720", "Volume", "Agenda", "Map", "24 fps", "Playing",
                        "Chapter three"]
        guard plain.split(separator: "\n").count >= 4, expected.allSatisfy({ plain.contains($0) }) else {
            throw Failure("The screen digest omitted window geometry, focus, visible windows, readouts or OCR.")
        }
        let protected = digest(secure: true)
        guard !protected.contains("73%"), !protected.contains("Chapter three") else {
            throw Failure("The digest exposed protected focus or unmasked OCR.")
        }
    }

    private static func checkWrites(in directory: URL) async throws {
        let deck = directory.appendingPathComponent("Review.html")
        let input = directory.appendingPathComponent("Source.mov")
        let output = directory.appendingPathComponent("Trim.mov")
        let fixture = Data("Video placeholder".utf8)
        try fixture.write(to: input)
        func presentation(enabled: Bool, accepted: Bool) async -> ToolResult {
            await CreativeMediaTools.buildPresentationHTML(
                title: "Sound & Picture",
                slides: [("Opening", ["Arrive at dawn"], nil), ("The <coast>", ["<script>"], "Cue waves </aside>"),
                         ("Finale", ["Fade out"], nil)],
                theme: "editorial", outputPath: deck.path, approved: enabled, approval: { _ in accepted })
        }
        // Exercise each approval gate independently, before attempting to parse the media.
        for enabled in [false, true] {
            let declined = await presentation(enabled: enabled, accepted: !enabled)
            let video = await CreativeMediaTools.videoOperate(
                op: "trim", inputPath: input.path, outputPath: output.path, startSec: 0, durationSec: 1,
                approved: enabled, approval: { _ in !enabled })
            guard [declined, video].allSatisfy({ !$0.ok && $0.summary.localizedCaseInsensitiveContains("approval") }),
                  !FileManager.default.fileExists(atPath: deck.path), !FileManager.default.fileExists(atPath: output.path),
                  try Data(contentsOf: input) == fixture else {
                throw Failure("Presentation or video writes bypassed an approval gate.")
            }
        }
        let result = await presentation(enabled: true, accepted: true)
        guard result.ok else { throw Failure("Could not write an approved presentation.") }
        let html = try String(contentsOf: deck, encoding: .utf8).lowercased()
        let expected = ["<!doctype html>", "sound &amp; picture", "the &lt;coast&gt;", "cue waves &lt;/aside&gt;", "&lt;script&gt;",
                        "arrowleft", "arrowright", "space", "progress", "notes", "@media print"]
        guard html.components(separatedBy: #"<section class="slide""#).count == 4,
              expected.allSatisfy({ html.contains($0) }) else {
            throw Failure("The deck omitted slides, escaped content, navigation, speaker notes or print styling.")
        }
        let overwrite = await CreativeMediaTools.videoOperate(
            op: "trim", inputPath: input.path, outputPath: input.path, startSec: 0, durationSec: 1,
            approved: true, approval: { _ in true })
        guard !overwrite.ok, try Data(contentsOf: input) == fixture else {
            throw Failure("A video export could overwrite its source.")
        }
    }
}
