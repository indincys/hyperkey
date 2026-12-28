import Cocoa
import CoreFoundation

struct InstalledApp: Identifiable, Hashable {
    var id: String { target }
    let name: String
    /// Bundle identifier when it has one, otherwise the path.
    let target: String
    let url: URL

    var icon: NSImage {
        AppIconCache.shared.fileIcon(path: url.path)
    }
}

/// Enumerates installed applications for the picker.
///
/// Reads the well-known application directories directly rather than querying
/// LaunchServices: it is fast, needs no extra permission, and returns exactly the
/// applications a person thinks of as "installed".
enum AppCatalog {
    private static let searchPaths: [String] = [
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
        "/System/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
    ]

    /// Reads a bundle's `CFBundleIdentifier` without registering a permanent `CFBundle`
    /// entry in CoreFoundation's global process cache.
    static func bundleIdentifier(at url: URL) -> String? {
        let infoDict: CFDictionary? = CFBundleCopyInfoDictionaryForURL(url as CFURL)
        guard let info = infoDict as? [String: Any],
              let id = info[kCFBundleIdentifierKey as String] as? String,
              !id.isEmpty
        else { return nil }
        return id
    }

    static func scan(completion: @escaping ([InstalledApp]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let apps = scanSync()
            DispatchQueue.main.async { completion(apps) }
        }
    }

    private static func scanSync() -> [InstalledApp] {
        let fileManager = FileManager.default
        var seen = Set<String>()
        var apps: [InstalledApp] = []

        for path in searchPaths {
            let directory = URL(fileURLWithPath: path)
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in entries where url.pathExtension == "app" {
                let name = url.deletingPathExtension().lastPathComponent
                let target = bundleIdentifier(at: url) ?? url.path
                guard seen.insert(target).inserted else { continue }
                apps.append(InstalledApp(name: name, target: target, url: url))
            }
        }

        return apps.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
