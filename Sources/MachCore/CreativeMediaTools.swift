import AppKit
import AVFoundation
import CoreServices
import Darwin
import ImageIO
import Synchronization
import UniformTypeIdentifiers

package enum CreativeMediaTools {
    private static func failure(_ summary: String) -> ToolResult {
        ToolResult(ok: false, summary: summary, data: nil, groundedPoint: nil)
    }

    private static func success(_ summary: String, data: String? = nil) -> ToolResult {
        ToolResult(ok: true, summary: summary, data: data, groundedPoint: nil)
    }

    private static func fileURL(_ path: String) -> URL? {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: false).absoluteURL
    }

    private static func inputFile(_ path: String) -> URL? {
        guard let url = fileURL(path), FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return url
    }

    // MARK: - Mail

    /// Runs AppleScript via `/usr/bin/osascript` off `@MainActor` with a hard timeout,
    /// only targeting Mail when it is already running and has an enabled account.
    package static func draftEmail(to: String, subject: String, body: String, attachmentPath: String?) -> ToolResult {
        let decoded = body.contains("\n") ? body : FileAndWebTools.unescapeLiteral(body)
        let message = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard ![to, subject, body, message, attachmentPath ?? ""].contains(where: HybridToolkit.containsSecret)
        else { return failure("Sensitive draft content refused.") }

        let recipients = to.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard recipients.allSatisfy({ $0.range(of: #"^[^@\s,<>?&:#%]+@[^@\s,<>?&:#%]+$"#,
                                               options: .regularExpression) != nil }),
              (to + subject).rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !message.utf8.contains(0) else { return failure("Invalid email address or message.") }

        var attachment = ""
        if let attachmentPath {
            guard let file = inputFile(attachmentPath) else { return failure("The attachment is unavailable.") }
            attachment = file.path
        }

        let mailRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        if mailRunning,
           let rawStatus = ProAppBridge.runOsascript(mailScript, arguments: [subject, message, attachment] + recipients,
                                                     timeoutSeconds: 8.0) {
            let status = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines)
            if status == "ready" { return success("Mail draft opened for your review.") }
            if status == "partial" {
                return failure("Mail opened an incomplete draft. Check the recipients and attachment before sending.")
            }
        }

        // Encode each field separately so addresses and text cannot add headers to the URL.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let addresses = recipients.joined(separator: ",").addingPercentEncoding(
                withAllowedCharacters: allowed.union(CharacterSet(charactersIn: "@,"))),
              let title = subject.addingPercentEncoding(withAllowedCharacters: allowed),
              let text = message.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "mailto:\(addresses)?subject=\(title)&body=\(text)") else {
            return failure("Could not open a draft in a mail app.")
        }
        let opened = Thread.isMainThread ? NSWorkspace.shared.open(url) : DispatchQueue.main.sync { NSWorkspace.shared.open(url) }
        guard opened else { return failure("Could not open a draft in a mail app.") }
        return success(attachment.isEmpty ? "Opened a draft for review in your default mail app." :
            "Opened a draft for review. Add the attachment manually before sending.")
    }

    // Only the run event carries caller data. Once a window exists, avoid opening a duplicate on failure.
    private static let mailScript = """
        on run argv
            set draftSubject to item 1 of argv
            set draftBody to item 2 of argv
            set filePath to item 3 of argv
            if filePath is not "" then set attachmentFile to POSIX file filePath as alias
            with timeout of 10 seconds
                tell application id "com.apple.mail"
                    if (count of (accounts whose enabled is true)) is 0 then return "unavailable"
                    activate
                    set draftMessage to make new outgoing message with properties {subject:draftSubject, content:draftBody, visible:true}
                    try
                        tell draftMessage
                            repeat with i from 4 to (count of argv)
                                set destinationAddress to item i of argv
                                make new to recipient at end of to recipients with properties {address:destinationAddress}
                            end repeat
                            if filePath is not "" then
                                tell content to make new attachment with properties {file name:attachmentFile} at after last paragraph
                            end if
                        end tell
                    on error
                        return "partial"
                    end try
                    return "ready"
                end tell
            end timeout
        end run
        """

    // MARK: - Presentations

    package static func buildPresentationHTML(
        title: String, slides: [(heading: String, bullets: [String], note: String?)], theme: String,
        outputPath: String, approved: Bool, approval: @MainActor @Sendable (String) async -> Bool
    ) async -> ToolResult {
        guard approved else { return failure("Presentation write requires approval.") }
        let palette = theme.lowercased()
        guard ["dark", "light", "editorial", "midnight"].contains(palette),
              !slides.isEmpty,
              let safePath = try? FileAndWebTools.checkedPath(outputPath),
              let url = fileURL(safePath), ["html", "htm"].contains(url.pathExtension.lowercased())
        else { return failure("Choose a supported theme, at least one slide and a safe HTML output path.") }
        let allSlideText = ([title] + slides.flatMap { [$0.heading] + $0.bullets + [$0.note ?? ""] }).joined(separator: "\n")
        guard !HybridToolkit.containsSecret(allSlideText) else { return failure("Sensitive presentation content refused.") }
        let replacing = FileManager.default.fileExists(atPath: url.path)
        let action = replacing ? "Replace" : "Create"
        guard !Task.isCancelled, await approval("\(action) \(url.path) with a \(slides.count)-slide \(palette) presentation?"),
              !Task.isCancelled else { return failure("Presentation write refused without approval.") }

        let pages = slides.enumerated().map { index, slide in
            let bullets = slide.bullets.map { "<li>\(escapeHTML($0))</li>" }.joined()
            let list = bullets.isEmpty ? "" : "<ul>\(bullets)</ul>"
            let page = String(format: "%02d", index + 1)
            return """
                <section class="slide" aria-label="Slide \(index + 1) of \(slides.count)">
                  <header><span>\(escapeHTML(title))</span><b>\(page)</b></header>
                  <div class="copy"><div><h1>\(escapeHTML(slide.heading))</h1>\(list)</div></div>
                  <svg aria-hidden="true" viewBox="0 0 440 900"></svg>
                  <aside hidden>\(escapeHTML(slide.note ?? ""))</aside>
                </section>
                """
        }.joined(separator: "\n")
        let html = """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <title>\(escapeHTML(title))</title>
            <style>\(deckStyle)</style></head>
            <body class="\(palette)">
            <main aria-label="Presentation">\(pages)</main>
            <nav aria-label="Slide controls">
              <button id="notes" aria-pressed="false" aria-keyshortcuts="N">Notes <kbd>N</kbd></button>
              <button id="previous" aria-label="Previous slide">←</button>
              <output aria-live="polite"></output>
              <button id="next" aria-label="Next slide">→</button>
            </nav>
            <progress value="1" max="\(slides.count)" aria-label="Presentation progress"></progress>
            <script>\(deckScript)</script></body></html>
            """
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = Data(html.utf8)
            if replacing {
                try data.write(to: url, options: .atomic)
            } else {
                let folder = try temporaryDirectory(in: url.deletingLastPathComponent())
                defer { try? FileManager.default.removeItem(at: folder) }
                let staged = folder.appendingPathComponent(url.lastPathComponent)
                try data.write(to: staged)
                try publishNewFile(staged, to: url)
            }
            return success("Saved \(slides.count) slides. Open in a browser to present or print.", data: url.path)
        } catch { return failure("Could not save the presentation. \(error.localizedDescription)") }
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    private static let deckStyle = """
        * { box-sizing:border-box }
        body { --paper:#141518; --ink:#f9f8f5; --accent:#bef285; margin:0; height:100dvh;
          display:grid; place-content:center; gap:10px; background:#0a0b0d; font-family:system-ui,sans-serif }
        .light { --paper:#f8faff; --ink:#14223a; --accent:#264ce6 }
        .editorial { --paper:#fcf5e7; --ink:#282219; --accent:#b7381d }
        .midnight { --paper:#091631; --ink:#f4f6ff; --accent:#78dcff }
        main { width:min(100vw,calc((100dvh - 72px)*16/9)); container-type:inline-size }
        .slide { position:relative; overflow:hidden; aspect-ratio:16/9; background:var(--paper); color:var(--ink) }
        .slide:not(.active) { display:none }
        header { position:absolute; top:5cqw; left:6cqw; right:6cqw; display:flex; align-items:center;
          gap:1.2em; text-transform:uppercase; font-size:1.05cqw; font-weight:650; letter-spacing:.14em }
        header:before { content:""; background:var(--accent); height:3px; width:3em }
        header span { overflow:hidden; text-overflow:ellipsis; white-space:nowrap }
        header b { margin-left:auto; font-variant-numeric:tabular-nums }
        .copy { position:absolute; inset:10cqw 31cqw 5cqw 6cqw; display:grid; align-items:safe center;
          overflow:auto; overflow-wrap:anywhere; font-size:2.1cqw }
        h1 { font-size:2.55em; line-height:1.04; margin:0; letter-spacing:-.052em; text-wrap:balance }
        h1:only-child { font-size:3.5em }
        .editorial h1 { font-family:Georgia,serif; font-weight:400; font-style:italic; line-height:1.08 }
        ul { list-style:none; margin:1.45em 0 0; padding:0; line-height:1.4; letter-spacing:-.015em }
        li { display:flex; gap:.85em; margin-top:.62em }
        li:before { content:""; flex:none; width:.32em; height:.32em; margin-top:.56em;
          background:var(--accent); border-radius:50% }
        svg { position:absolute; width:31%; height:100%; right:0; top:7%; fill:none; stroke:var(--accent);
          stroke-width:1.65; pointer-events:none }
        aside { position:absolute; inset:auto 3% 5% auto; width:40%; max-height:75%; overflow:auto;
          padding:1.4em; background:var(--ink); color:var(--paper); border-radius:1em;
          white-space:pre-wrap; overflow-wrap:anywhere; font-size:max(15px,1.4cqw); line-height:1.5 }
        nav { display:flex; align-items:center; justify-content:center; gap:10px; color:#f6f6f6 }
        button { height:44px; min-width:44px; background:transparent; border:0; border-radius:9px;
          color:inherit; font-size:22px; cursor:pointer }
        button:disabled { opacity:.35; cursor:default }
        button:enabled:hover, [aria-pressed=true] { background:#36373b }
        #notes { padding:0 12px; font:500 14px system-ui }
        kbd { margin-left:4px; opacity:.7 }
        output { font:14px ui-monospace,monospace }
        progress { position:fixed; bottom:0; left:0; width:100%; height:4px; border:0; appearance:none;
          background:#27282a; accent-color:var(--accent) }
        progress::-webkit-progress-bar { background:#27282a }
        progress::-webkit-progress-value { background:var(--accent) }
        @media screen and (prefers-reduced-motion:no-preference) {
          .active svg { animation:enter .35s ease-out }
          @keyframes enter { from { transform:translateX(1.4cqw) } }
        }
        @page { size:16in 9in; margin:0 }
        @media print {
          body { display:block; height:auto; background:white; print-color-adjust:exact; -webkit-print-color-adjust:exact }
          main { width:100% }
          .slide, .slide:not(.active) { display:block; break-inside:avoid }
          .slide + .slide { break-before:page }
          aside, nav, progress { display:none }
        }
        """

    private static let deckScript = """
        const pages = [...document.querySelectorAll('.slide')];
        const previous = document.querySelector('#previous'), next = document.querySelector('#next');
        const notes = document.querySelector('#notes'), counter = document.querySelector('output');
        const progress = document.querySelector('progress');
        let current = 0, showNotes = false;
        // A family of offset ellipses gives each slide its own line drawing.
        pages.forEach((page, index) => {
          const svg = page.querySelector('svg');
          for (let i = 0; i < 46; ++i) {
            const ring = document.createElementNS(svg.namespaceURI, 'ellipse');
            ring.setAttribute('cx', 295 + i * 2);
            ring.setAttribute('cy', 424);
            ring.setAttribute('rx', 99 + i * 2.7);
            ring.setAttribute('ry', 348 - i * 1.4);
            ring.setAttribute('transform', 'rotate(' + (index * 27 + i * 1.65 - 32) + ' 330 424)');
            svg.append(ring);
          }
        });
        function fit(page) {
          const box = page.querySelector('.copy');
          box.style.fontSize = '';
          let size = 2.1;
          while (box.scrollHeight > box.clientHeight + 1 && size > .6) {
            size *= .94;
            box.style.fontSize = size + 'cqw';
          }
        }
        function show(index) {
          current = Math.max(0, Math.min(pages.length - 1, index));
          pages.forEach((page, i) => {
            page.classList.toggle('active', i === current);
            const note = page.querySelector('aside');
            note.hidden = !showNotes || !note.textContent.trim();
          });
          previous.disabled = current === 0;
          next.disabled = current === pages.length - 1;
          notes.setAttribute('aria-pressed', showNotes);
          counter.textContent = (current + 1) + ' / ' + pages.length;
          progress.value = current + 1;
          fit(pages[current]);
        }
        previous.onclick = () => show(current - 1);
        next.onclick = () => show(current + 1);
        notes.onclick = () => { showNotes = !showNotes; show(current); };
        document.addEventListener('keydown', event => {
          if (event.altKey || event.ctrlKey || event.metaKey) return;
          if (event.key === 'ArrowLeft') show(current - 1);
          else if (event.key === 'ArrowRight' || event.code === 'Space') show(current + 1);
          else if (event.key.toLowerCase() === 'n') notes.click();
          else return;
          event.preventDefault();
        });
        window.addEventListener('resize', () => fit(pages[current]));
        window.addEventListener('beforeprint', () => pages.forEach(page => {
          // Hidden slides need layout for text fitting before print styles apply.
          page.style.display = 'block';
          fit(page);
          page.style.display = '';
        }));
        show(0);
        """

    // MARK: - Video

    /// AVMutableMovie exposes synchronous AVAsset metadata for local movie containers.
    /// Reading its tracks does not decode the video or modify the source file.
    package static func videoProbe(path: String) -> ToolResult {
        guard let input = inputFile(path) else { return failure("Video file unavailable.") }
        do {
            let movie = try AVMutableMovie(url: input, options: [
                AVMovieReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ], error: ())
            guard let track = movie.tracks(withMediaType: .video).first,
                  let format = (track.formatDescriptions as? [CMFormatDescription])?.first,
                  movie.duration.seconds.isFinite else { return failure("No readable video track.") }
            let size = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform).standardized.size
            let durationSec = movie.duration.seconds
            let fps = Double(track.nominalFrameRate)
            guard durationSec.isFinite, size.width.isFinite, size.height.isFinite, fps.isFinite else {
                return failure("Video track contains non-finite metadata.")
            }
            let codec = format.mediaSubType.description.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            let summary = String(format: "%.3f s · %.0f×%.0f · %@ · %.2f fps",
                                 durationSec, size.width, size.height, codec, fps)
            let metadata: [String: Any] = ["durationSeconds": durationSec, "width": size.width,
                                           "height": size.height, "codec": codec, "fps": fps]
            let data = try JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys)
            return success(summary, data: String(decoding: data, as: UTF8.self))
        } catch { return failure("Could not read movie metadata. \(error.localizedDescription)") }
    }

    private enum Operation: String {
        case trim, extractAudio = "extract_audio", thumbnail, ffmpeg

        var extensions: [String] {
            switch self {
            case .trim: ["mov", "mp4", "m4v"]
            case .extractAudio: ["m4a"]
            case .thumbnail: ["png"]
            case .ffmpeg: ["mp4", "mov", "mkv", "m4a", "png"]
            }
        }
    }

    package static func videoOperate(
        op: String, inputPath: String, outputPath: String?, startSec: Double?, durationSec: Double?,
        approved: Bool, approval: @MainActor @Sendable (String) async -> Bool
    ) async -> ToolResult {
        guard approved else { return failure("Video export requires approval.") }
        let start = startSec ?? 0
        guard let operation = Operation(rawValue: op.lowercased()), let input = inputFile(inputPath),
              start.isFinite, start >= 0, durationSec.map({ $0.isFinite && $0 > 0 }) ?? true
        else { return failure("Invalid video operation, source or time range.") }
        let suggested = input.deletingPathExtension().path + "-\(operation.rawValue).\(operation.extensions[0])"
        guard let safeOutputPath = try? FileAndWebTools.checkedPath(outputPath ?? suggested),
              let output = fileURL(safeOutputPath), operation.extensions.contains(output.pathExtension.lowercased())
        else { return failure("Choose a safe output ending in \(operation.extensions.joined(separator: ", ")).") }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: output.path) else { return failure("Choose a new output file.") }
        let interval = durationSec.map { " for \($0)s" } ?? ""
        let prompt = "Run \(operation.rawValue) on \(input.path) at \(start)s\(interval) and create \(output.path)?"
        guard !Task.isCancelled, await approval(prompt), !Task.isCancelled
        else { return failure("Video export refused without approval.") }

        do {
            // Keep incomplete exports private. Exclusive rename also protects against a
            // destination created while approval was pending or an export was running.
            try manager.createDirectory(at: output.deletingLastPathComponent(),
                                        withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let folder = try temporaryDirectory(in: output.deletingLastPathComponent())
            defer { try? manager.removeItem(at: folder) }
            let staged = folder.appendingPathComponent(output.lastPathComponent)
            if operation == .ffmpeg {
                guard let executable = findFFmpeg() else { return failure("ffmpeg is unavailable.") }
                var arguments = ["-nostdin", "-n", "-protocol_whitelist", "file", "-ss", String(start), "-i", input.path]
                if let durationSec { arguments += ["-t", String(durationSec)] }
                switch output.pathExtension.lowercased() {
                case "png": arguments += ["-frames:v", "1", "-update", "1"]
                case "m4a": arguments += ["-vn", "-c:a", "aac"]
                default: arguments += ["-map", "0:v:0", "-map", "0:a:0?", "-c:v", "libx264", "-c:a", "aac"]
                }
                try await runProcess(executable, arguments: arguments + [staged.path])
            } else {
                try await nativeExport(operation, from: input, to: staged, start: start, duration: durationSec)
            }
            try Task.checkCancellation()
            guard (try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0
            else { return failure("The video export was empty.") }
            try publishNewFile(staged, to: output)
            return success("Created \(output.lastPathComponent).", data: output.path)
        } catch { return failure("Video export failed. \(error.localizedDescription)") }
    }

    private static func nativeExport(_ operation: Operation, from input: URL, to output: URL,
                                     start: Double, duration: Double?) async throws {
        let asset = AVURLAsset(url: input, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let length = try await asset.load(.duration)
        guard length.seconds.isFinite, start < length.seconds else { throw MediaError.invalidTime }
        let position = CMTime(seconds: start, preferredTimescale: 600_000)
        if operation == .thumbnail {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let (image, _) = try await generator.image(at: position)
            guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { throw MediaTools.Failure.encoding }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw MediaTools.Failure.encoding }
            return
        }

        let audio = operation == .extractAudio
        let preset = audio ? AVAssetExportPresetAppleM4A : AVAssetExportPresetPassthrough
        let type: AVFileType = switch output.pathExtension.lowercased() {
        case "mp4": .mp4
        case "m4v": .m4v
        case "m4a": .m4a
        default: .mov
        }
        guard try await !asset.loadTracks(withMediaType: audio ? .audio : .video).isEmpty,
              let exporter = AVAssetExportSession(asset: asset, presetName: preset),
              exporter.supportedFileTypes.contains(type) else { throw MediaError.unsupported }
        let end = duration.map { min(start + $0, length.seconds) } ?? length.seconds
        let stop = end == length.seconds ? length : CMTime(seconds: end, preferredTimescale: 600_000)
        guard stop > position else { throw MediaError.invalidTime }
        exporter.timeRange = CMTimeRange(start: position, end: stop)
        try await exporter.export(to: output, as: type)
    }

    // MARK: - Blender

    package static func blenderScriptHelper(
        scriptBody: String, blendFilePath: String?, approved: Bool,
        approval: @MainActor @Sendable (String) async -> Bool
    ) async -> ToolResult {
        guard approved else { return failure("Blender scripts require approval.") }
        let decoded = (!scriptBody.contains(where: \.isNewline) && scriptBody.utf8.contains(UInt8(ascii: "\\")))
            ? FileAndWebTools.unescapeLiteral(scriptBody) : scriptBody
        let script = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let forbidden = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\n\t"))
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              script.rangeOfCharacter(from: forbidden) == nil, !HybridToolkit.containsSecret(script)
        else { return failure("Empty, sensitive or invalid Blender script refused.") }
        let files: [String]
        if let blendFilePath {
            guard let file = inputFile(blendFilePath), file.pathExtension.lowercased() == "blend"
            else { return failure("Choose a readable .blend file.") }
            files = [file.path]
        } else { files = [] }
        let interactive = await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: "org.blenderfoundation.blender")
                .contains { $0.activationPolicy == .regular && !$0.isTerminated }
        }
        let executable = "/Applications/Blender.app/Contents/MacOS/Blender"
        guard interactive || FileManager.default.isExecutableFile(atPath: executable)
        else { return failure("Blender is unavailable in /Applications.") }
        let action = interactive ? "Copy this Blender script to the clipboard for manual review?" :
            "Run this Python script in \(executable) on \(files.first ?? "a new scene")? It can modify local files."
        guard !Task.isCancelled, await approval("\(action)\n\n\(script)"), !Task.isCancelled
        else { return failure("Blender script refused without approval.") }

        if interactive {
            return await MainActor.run {
                guard !Task.isCancelled else { return failure("Clipboard copy cancelled.") }
                let board = NSPasteboard.general
                board.prepareForNewContents(with: .currentHostOnly)
                guard board.setString(script, forType: .string) else { return failure("Clipboard copy failed.") }
                let scene = files.first.map { "Open \($0) first. " } ?? ""
                return success("Script copied for review. \(scene)In Blender choose Scripting > New > Paste > Run Script.")
            }
        }

        do {
            let folder = try temporaryDirectory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("script.py")
            try Data(script.utf8).write(to: url, options: .withoutOverwriting)
            let arguments = ["--background", "--factory-startup", "--disable-autoexec"] + files +
                ["--python-exit-code", "1", "--python", url.path]
            try await runProcess(executable, arguments: arguments)
            return success("Blender completed the script in the background.")
        } catch { return failure("Blender script failed. \(error.localizedDescription)") }
    }

    private static func temporaryDirectory(in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(".slipstream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// Both paths are on the same volume. Never replace a file that appeared after approval.
    private static func publishNewFile(_ staged: URL, to destination: URL) throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func findFFmpeg() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(String(dir) + "/ffmpeg")
            }
        }
        candidates.append(contentsOf: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"])
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private enum MediaError: LocalizedError {
        case invalidTime, unsupported, timedOut, exit(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidTime: "Choose a time range within the video."
            case .unsupported: "Missing media track or incompatible output format."
            case .timedOut: "The media process timed out."
            case .exit(let code): "The process exited with status \(code)."
            }
        }
    }

    /// Pass arguments directly, without a shell or inherited credentials. Enforces a
    /// hard timeout with SIGTERM -> SIGKILL escalation and thread-safe cancellation.
    private static func runProcess(_ executable: String, arguments: [String], timeoutSeconds: Double = 30.0) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()

        let state = Mutex<(resumed: Bool, timedOut: Bool)>((false, false))
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

        let terminateWithEscalation: @Sendable () -> Void = {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(500)) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }

        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                let finish: @Sendable (Result<Int32, Error>) -> Void = { result in
                    let shouldResume = state.withLock { s -> Bool in
                        guard !s.resumed else { return false }
                        s.resumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    timer.cancel()
                    continuation.resume(with: result)
                }

                process.terminationHandler = { finishedProcess in
                    finish(.success(finishedProcess.terminationStatus))
                }
                timer.setEventHandler {
                    state.withLock { $0.timedOut = true }
                    terminateWithEscalation()
                }
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.activate()
                do {
                    try process.run()
                    if Task.isCancelled { terminateWithEscalation() }
                } catch {
                    finish(.failure(error))
                }
            }
        } onCancel: {
            terminateWithEscalation()
        }
        if state.withLock({ $0.timedOut }) { throw MediaError.timedOut }
        try Task.checkCancellation()
        guard status == 0 else { throw MediaError.exit(status) }
    }
}
