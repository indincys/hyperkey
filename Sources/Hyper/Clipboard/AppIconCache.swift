import AppKit

/// Icons for the applications entries were copied from, and for the files a file entry
/// points at.
///
/// Both lookups go through Launch Services and end in decoding an `.icns`, which is far
/// too much work to repeat per row: SwiftUI rebuilds every visible row on each
/// keystroke, each hover and each 30-second clock tick, so an uncached `icon(forFile:)`
/// in `body` would be paid dozens of times a second. Each icon is rasterised once into a
/// fixed 64×64px (32pt @2x, 16 KB) `CGImage`-backed bitmap so the cache never retains
/// multi-megabyte 1024×1024 `.icns` representations.
///
/// Main-thread only, like everything else the panel touches — `NSCache` is thread-safe,
/// but `misses` is not, and `NSWorkspace` prefers the main thread anyway.
final class AppIconCache {
    static let shared = AppIconCache()

    /// 32pt @2x Retina — crisp at every size the panel and menu bar draw (12pt–32pt)
    /// while costing 16 KB per icon instead of retaining 1024×1024 `.icns` reps.
    private static let rasterPixels = 64
    private static let rasterPointSize: CGFloat = 32
    private static let rasterByteCost = rasterPixels * rasterPixels * 4
    private static let maxMissCount = 256

    private let byBundleID = NSCache<NSString, NSImage>()
    private let byPath = NSCache<NSString, NSImage>()

    /// Bundle identifiers Launch Services could not resolve — an application that has
    /// since been deleted, or a copy that came from something with no bundle at all.
    /// `NSCache` cannot hold "no answer", and this is exactly the case that would
    /// otherwise pay for a full lookup on every redraw.
    private var misses: Set<String> = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private init() {
        byBundleID.countLimit = 64
        byBundleID.totalCostLimit = 2 * 1_024 * 1_024
        byPath.countLimit = 256
        byPath.totalCostLimit = 4 * 1_024 * 1_024

        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main
        )
        pressure.setEventHandler { [weak self] in
            self?.purge()
        }
        pressure.resume()
        memoryPressureSource = pressure
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    func purge() {
        byBundleID.removeAllObjects()
        byPath.removeAllObjects()
        misses.removeAll(keepingCapacity: false)
    }

    /// The icon of the application an entry was copied from, or nil when it cannot be
    /// found — the caller falls back to the entry's kind glyph.
    func appIcon(bundleID: String?) -> NSImage? {
        appIcon(bundleID: bundleID, resolvedURL: nil)
    }

    /// Resolves and caches the icon for `bundleID`, reusing a caller-provided URL when
    /// already known to avoid a redundant Launch Services lookup.
    func appIcon(bundleID: String?, resolvedURL: URL?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let key = bundleID as NSString
        if let cached = byBundleID.object(forKey: key) { return cached }
        if resolvedURL == nil, misses.contains(bundleID) { return nil }
        guard let url = resolvedURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else {
            if misses.count >= Self.maxMissCount { misses.removeAll(keepingCapacity: true) }
            misses.insert(bundleID)
            return nil
        }
        misses.remove(bundleID)
        let icon = rasterized(NSWorkspace.shared.icon(forFile: url.path))
        byBundleID.setObject(icon, forKey: key, cost: Self.rasterByteCost)
        return icon
    }

    /// The Finder icon for a path. Always returns something: for a path that no longer
    /// exists the workspace hands back the generic document icon, which is the right
    /// picture next to a row that says the file is gone.
    func fileIcon(path: String) -> NSImage {
        let key = path as NSString
        if let cached = byPath.object(forKey: key) { return cached }
        let icon = rasterized(NSWorkspace.shared.icon(forFile: path))
        byPath.setObject(icon, forKey: key, cost: Self.rasterByteCost)
        return icon
    }

    /// Rasterises any multi-representation icon (such as an `.icns` from `NSWorkspace`
    /// or `NSRunningApplication.icon`) into a single 64×64px `CGImage`-backed `NSImage`
    /// preserving aspect ratio.
    func rasterized(_ source: NSImage) -> NSImage {
        let pixels = Self.rasterPixels
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: pixels * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            let fallback = (source.copy() as? NSImage) ?? source
            fallback.size = NSSize(width: Self.rasterPointSize, height: Self.rasterPointSize)
            return fallback
        }
        context.interpolationQuality = .high
        let canvas = CGFloat(pixels)
        let sourceSize = source.size
        let targetRect: CGRect
        if sourceSize.width > 0, sourceSize.height > 0 {
            let scale = min(canvas / sourceSize.width, canvas / sourceSize.height)
            let width = sourceSize.width * scale
            let height = sourceSize.height * scale
            targetRect = CGRect(
                x: (canvas - width) / 2,
                y: (canvas - height) / 2,
                width: width,
                height: height
            )
        } else {
            targetRect = CGRect(x: 0, y: 0, width: canvas, height: canvas)
        }

        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        source.draw(
            in: targetRect,
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = context.makeImage() else {
            let fallback = (source.copy() as? NSImage) ?? source
            fallback.size = NSSize(width: Self.rasterPointSize, height: Self.rasterPointSize)
            return fallback
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: Self.rasterPointSize, height: Self.rasterPointSize)
        )
    }
}
