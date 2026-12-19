import AppKit
import Darwin
import ScreenCaptureKit

public enum MediaTools {
    public enum Failure: LocalizedError {
        case windowUnavailable, encoding, pasteboard

        public var errorDescription: String? {
            switch self {
            case .windowUnavailable: return "The requested window is unavailable for capture."
            case .encoding: return "Couldn’t encode the window image."
            case .pasteboard: return "Couldn’t copy the capture to the clipboard."
            }
        }
    }

    public static func captureWindowToFileAndClipboard(context: DesktopContext) async throws -> URL {
        let capture = try await captureWindow(context: context)
        try Task.checkCancellation()
        let url = try capture.save()
        do {
            try await MainActor.run { try capture.copy(fileURL: url, to: .general) }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Capture only the observed window. A stale context must never fall back
    /// to capturing the display or another window belonging to the same app.
    package static func captureWindow(context: DesktopContext) async throws -> Capture {
        try Task.checkCancellation()
        guard context.windowID != kCGNullWindowID, context.appPID > 0, context.appPID != getpid() else {
            throw Failure.windowUnavailable
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == context.windowID }),
              window.isOnScreen, let owner = window.owningApplication, owner.processID == context.appPID,
              owner.bundleIdentifier != "com.ashtonvaughan.slipstream",
              !["Slipstream", "mach-agent", "Mach Agent"].contains(owner.applicationName)
        else { throw Failure.windowUnavailable }

        // The single-window filter excludes overlapping HUDs and cursor panels
        // even if they appear after the shareable-content snapshot.
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let size = filter.contentRect.size
        let scale = CGFloat(filter.pointPixelScale)
        guard let width = Int(exactly: (size.width * scale).rounded()), width > 0,
              let height = Int(exactly: (size.height * scale).rounded()), height > 0
        else { throw Failure.windowUnavailable }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return try Capture(image: image, size: size)
    }

    /// Only call for workflows that explicitly request a clipboard write.
    @MainActor public static func copyTextToClipboard(_ text: String) {
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
    }

    /// Only call for workflows that explicitly request clipboard contents.
    @MainActor public static func readClipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// Only immutable image data crosses to the main actor for clipboard access.
    package struct Capture: Sendable {
        private let png: Data
        private let tiff: Data

        package init(image: CGImage, size: CGSize) throws {
            let bitmap = NSBitmapImageRep(cgImage: image)
            bitmap.size = size
            let nativeImage = NSImage(size: size)
            nativeImage.addRepresentation(bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]),
                  let tiff = nativeImage.tiffRepresentation else { throw Failure.encoding }
            self.png = png
            self.tiff = tiff
        }

        /// A single item gives image editors and file attachment targets their
        /// preferred representation without pasting two copies of the capture.
        @MainActor package func copy(fileURL: URL, to board: NSPasteboard) throws {
            let item = NSPasteboardItem()
            guard item.setData(png, forType: .png), item.setData(tiff, forType: .tiff),
                  item.setString(fileURL.absoluteString, forType: .fileURL) else { throw Failure.pasteboard }
            try Task.checkCancellation()
            board.prepareForNewContents(with: .currentHostOnly)
            guard board.writeObjects([item]) else { throw Failure.pasteboard }
        }

        package func save() throws -> URL {
            let directory = URL.cachesDirectory.appending(path: "Slipstream/captures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard dir >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(dir) }
            guard fchmod(dir, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }

            // Create with owner-only access before writing the first pixel.
            let name = "Slipstream-\(UUID().uuidString).png"
            let fd = openat(dir, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try file.write(contentsOf: png)
                try file.close()
                Self.pruneCaptures(in: directory, keepMostRecent: 20)
                return directory.appending(path: name)
            } catch {
                unlinkat(dir, name, 0)
                throw error
            }
        }

        private static func pruneCaptures(in directory: URL, keepMostRecent: Int) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            let captures = items.compactMap { url -> (url: URL, date: Date)? in
                let name = url.lastPathComponent
                guard name.hasPrefix("Slipstream-"), name.hasSuffix(".png"),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey]),
                      values.isRegularFile == true else { return nil }
                let date = values.contentModificationDate ?? values.creationDate ?? .distantPast
                return (url, date)
            }.sorted { $0.date > $1.date }
            guard captures.count > keepMostRecent else { return }
            for old in captures.dropFirst(keepMostRecent) {
                try? fm.removeItem(at: old.url)
            }
        }
    }
}
