import AppKit

/// OPEN names an application, never a file, shell command or URL. Prefer an
/// exact match among running regular apps, then inspect the native application
/// directories (including localized and nested application bundles).
enum ApplicationLookup {
    static func resolve(_ supplied: String) async -> URL? {
        var name = supplied.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".app") { name.removeLast(4) }
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
              name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil,
              !Task.isCancelled else { return nil }
        let query = name
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: find(query))
            }
        }
    }

    private static func find(_ name: String) -> URL? {
        func matches(_ value: String?) -> Bool {
            value?.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { application -> URL? in
            guard application.activationPolicy == .regular, !application.isTerminated,
                  application.processIdentifier != getpid(), let url = application.bundleURL,
                  matches(application.localizedName) || matches(url.deletingPathExtension().lastPathComponent)
            else { return nil }
            return url.resolvingSymlinksInPath()
        })
        if !running.isEmpty { return running.count == 1 ? running.first : nil }

        let manager = FileManager.default
        let roots = manager.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
        let keys: Set<URLResourceKey> = [.isApplicationKey, .isAliasFileKey, .isSymbolicLinkKey, .localizedNameKey]
        var result: URL?
        for root in roots {
            guard let files = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files where url.pathExtension.lowercased() == "app" {
                guard let metadata = try? url.resourceValues(forKeys: keys), metadata.isApplication == true,
                      metadata.isAliasFile == false, metadata.isSymbolicLink == false,
                      matches(metadata.localizedName) || matches(url.deletingPathExtension().lastPathComponent),
                      let bundle = Bundle(url: url), let info = bundle.infoDictionary,
                      info["CFBundlePackageType"] as? String == "APPL", bundle.executableURL != nil,
                      !flag(info["LSUIElement"]), !flag(info["LSBackgroundOnly"]) else { continue }
                let canonical = url.resolvingSymlinksInPath()
                guard result == nil || result == canonical else { return nil }
                result = canonical
            }
        }
        return result
    }

    private static func flag(_ value: Any?) -> Bool {
        (value as? NSNumber)?.boolValue ?? (value as? NSString)?.boolValue ?? false
    }
}
