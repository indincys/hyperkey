import AppKit
import Foundation
import UniformTypeIdentifiers

/// The two store reads used by preview workers are explicitly documented thread-safe
/// by `ClipStore`. Keeping that narrow capability in a Sendable box prevents the worker
/// from accidentally reaching any of the store's main-thread mutation surface.
struct ClipPreviewStoreAccess: @unchecked Sendable {
    private let store: ClipStore

    init(store: ClipStore) { self.store = store }

    func payloadData(for id: UUID) -> Data? { store.payloadData(for: id) }
    func payload(for id: UUID) -> ClipPayload? { store.payload(for: id) }
    func thumbnailData(for record: ClipRecord) -> Data? { store.thumbnailData(for: record) }
}

final class ClipPreviewWeakBox<Object: AnyObject>: @unchecked Sendable {
    weak var value: Object?
    init(_ value: Object) { self.value = value }
}

/// Exact identity of pixels/metadata shown by a reusable SwiftUI row.
///
/// The store's generation is deliberately *not* part of this key. It advances on every
/// history mutation, so including it threw away every decoded pixel in the cache each
/// time an unrelated row was pinned, deleted or captured. What the key actually has to
/// describe is the bytes a row draws: the record identity, the content digest (which
/// changes whenever the payload is rewritten), whether a sidecar thumbnail exists at all
/// (the one image-preview input that can be rewritten under an unchanged digest), the
/// kind, and the pixel bucket the decode was sized for.
struct ClipPreviewIdentity: Hashable {
    let id: UUID
    let digest: String
    let kind: ClipKind
    /// A thumbnail can be written after the record was first stored, under the same
    /// digest. Keying on its presence retires the "no pixels yet" entry when it lands.
    let hasThumbnail: Bool
    /// Pixel bucket the cached bitmap was decoded into, so a row-sized and a
    /// pane-sized preview of the same record are separate entries rather than one
    /// stealing the other's pixels.
    let maxPixelSize: Int
}

struct ClipPreviewRequest {
    /// Default ceiling for a *row's* decode: the sidecar thumbnails `ClipStore` writes are
    /// capped at 720px, so this reproduces the previous full-thumbnail decode exactly.
    ///
    /// The preview card asks for more, and the loader answers anything above this from
    /// the record's original payload rather than from the sidecar — see `fullSizeImage`.
    /// The two sizes are distinct cache identities, so the card's larger bitmap never
    /// retires a row's and the grid never pays for the card's.
    static let defaultMaxPixelSize = 720

    let record: ClipRecord
    /// Retained for callers that still hand over a store generation. It no longer takes
    /// part in the cache key — see `ClipPreviewIdentity`.
    let generation: UInt64
    /// Longest edge the decode should produce. `nil` keeps the 720px default.
    let maxPixelSize: Int?

    init(record: ClipRecord, generation: UInt64, maxPixelSize: Int? = nil) {
        self.record = record
        self.generation = generation
        self.maxPixelSize = maxPixelSize
    }

    var resolvedMaxPixelSize: Int {
        max(1, maxPixelSize ?? Self.defaultMaxPixelSize)
    }

    var identity: ClipPreviewIdentity {
        ClipPreviewIdentity(
            id: record.id, digest: record.digest, kind: record.kind,
            hasThumbnail: record.hasThumbnail, maxPixelSize: resolvedMaxPixelSize
        )
    }
}

/// What is actually known about a file URL's locality.
///
/// Three states rather than a boolean because "not reachable" and "never looked" are
/// different answers, and the production loader only ever gives the second one: it
/// deliberately never stats a pasteboard URL (see `loadFiles`). Collapsing the two is
/// what made every ordinary local file wear a 「网络卷」 badge.
enum ClipFileAvailability: Equatable {
    /// Nothing was measured. The row says nothing about where the file lives.
    case unknown
    /// Confirmed present on a local volume.
    case local
    /// Confirmed to be behind a mount that did not answer.
    case unreachable
}

/// What the preview card shows beside a file name, decided here rather than in the view
/// so the rule — `.unknown` claims nothing — has one definition and can be asserted
/// without standing a SwiftUI tree up.
enum ClipFileBadge: Equatable {
    case missing
    case unreachable
    case size(Int64)
}

struct ClipFilePreviewEntry: Identifiable {
    let id: Int
    let name: String
    let directory: String
    let icon: NSImage
    let missing: Bool
    let availability: ClipFileAvailability
    let byteSize: Int64?

    /// Kept for callers that only ever asked "is this off-volume?". Only a *confirmed*
    /// unreachable file answers yes; an unmeasured one is not evidence of anything.
    var unavailable: Bool { availability == .unreachable }

    var badge: ClipFileBadge? {
        if missing { return .missing }
        if availability == .unreachable { return .unreachable }
        if let byteSize { return .size(byteSize) }
        return nil
    }
}

struct ClipPreviewAsset {
    let image: NSImage?
    let files: [ClipFilePreviewEntry]
    let overflowFileCount: Int
}

enum ClipPreviewFailure: Equatable {
    case missing
    case timedOut
    case unsupported
    case unavailable

    var message: String {
        switch self {
        case .missing: return "预览文件已不存在"
        case .timedOut: return "预览读取超时"
        case .unsupported: return "此格式没有可用预览"
        case .unavailable: return "暂时无法生成预览"
        }
    }
}

enum ClipPreviewResult {
    case ready(ClipPreviewAsset)
    case unavailable(ClipPreviewFailure)
}

enum ClipVisualState {
    case idle
    case loading
    case ready(ClipPreviewAsset)
    case unavailable(ClipPreviewFailure)
}

enum ClipPreviewLoaderResult {
    case success(ClipPreviewAsset, cost: Int)
    case failure(ClipPreviewFailure)
    /// A failure the loader expects to resolve on its own within moments — a record whose
    /// sidecar thumbnail has not finished being written yet. The row does not retry by
    /// itself, so pinning this behind the ordinary negative TTL would leave a permanent
    /// blank tile for an image that is on disk a few milliseconds later.
    case transientFailure(ClipPreviewFailure)
}

/// Cancellation is subscriber-scoped: cancelling one reused row never cancels another
/// visible row waiting on the same underlying decode.
fileprivate final class ClipPreviewCancellationState {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

final class ClipPreviewRequestToken {
    private let lock = NSLock()
    private let state: ClipPreviewCancellationState
    private var cancellation: (() -> Void)?
    /// The cache's eviction generation when this request was issued, so a delayed
    /// memory-pressure callback on the main thread never cancels a fresher request.
    let generation: UInt64

    fileprivate init(
        generation: UInt64,
        state: ClipPreviewCancellationState,
        cancellation: @escaping () -> Void
    ) {
        self.generation = generation
        self.state = state
        self.cancellation = cancellation
    }

    func cancel() {
        state.cancel()
        lock.lock()
        let action = cancellation
        cancellation = nil
        lock.unlock()
        action?()
    }

    deinit { cancel() }
}

/// A bounded, asynchronous preview pipeline. Its state queue owns the LRU and in-flight
/// maps; expensive work has a small concurrent pool, so callers never perform disk I/O,
/// image decode, Quick Look, or file metadata reads synchronously.
final class ClipPreviewCache: @unchecked Sendable {
    private static let auxiliaryWorkers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.indincys.hyper.clip-preview-cache.auxiliary"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static func performBackground(_ work: @escaping @Sendable () -> Void) {
        auxiliaryWorkers.addOperation(work)
    }

    struct Configuration {
        var maxCost: Int
        var maxCount: Int
        var workerCount: Int
        var loadTimeout: TimeInterval
        var negativeTTL: TimeInterval

        init(
            maxCost: Int = 32 * 1_024 * 1_024,
            maxCount: Int = 96,
            workerCount: Int = 4,
            loadTimeout: TimeInterval = 0.45,
            negativeTTL: TimeInterval = 2
        ) {
            self.maxCost = max(1, maxCost)
            self.maxCount = max(1, maxCount)
            self.workerCount = min(max(1, workerCount), 8)
            self.loadTimeout = max(0.01, loadTimeout)
            self.negativeTTL = max(0.01, negativeTTL)
        }
    }

    /// Ceiling on how long a "not written yet" answer is remembered.
    static let transientNegativeTTL: TimeInterval = 0.2

    struct Stats {
        let currentCost: Int
        let entryCount: Int
        let inFlightCount: Int
    }

    typealias Loader = (ClipPreviewRequest) -> ClipPreviewLoaderResult
    typealias Completion = (ClipPreviewResult) -> Void

    private final class Entry {
        let key: ClipPreviewIdentity
        var result: ClipPreviewResult
        var cost: Int
        var expiresAt: Date?
        weak var previous: Entry?
        var next: Entry?

        init(
            key: ClipPreviewIdentity, result: ClipPreviewResult, cost: Int, expiresAt: Date?
        ) {
            self.key = key
            self.result = result
            self.cost = cost
            self.expiresAt = expiresAt
        }
    }

    private struct InFlight {
        let jobID: UUID
        let operation: Operation
        let timeoutWorkItem: DispatchWorkItem
        var subscribers: [UUID: Completion]
    }

    private let configuration: Configuration
    private let loader: Loader
    private let stateQueue = DispatchQueue(label: "com.indincys.hyper.clip-preview-cache.state")
    private let workers: OperationQueue
    private var entries: [ClipPreviewIdentity: Entry] = [:]
    private var head: Entry?
    private var tail: Entry?
    private var currentCost = 0
    private var inFlight: [ClipPreviewIdentity: InFlight] = [:]
    private let generationLock = NSLock()
    private var evictionGeneration: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var purgeHandler: (() -> Void)?
    private var evictionHandler: ((Set<ClipPreviewIdentity>?, UInt64) -> Void)?

    var currentEvictionGeneration: UInt64 {
        generationLock.withLock { evictionGeneration }
    }

    init(configuration: Configuration = Configuration(), loader: @escaping Loader) {
        self.configuration = configuration
        self.loader = loader
        let workers = OperationQueue()
        workers.name = "com.indincys.hyper.clip-preview-cache.work"
        workers.qualityOfService = .userInitiated
        workers.maxConcurrentOperationCount = configuration.workerCount
        self.workers = workers

        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: stateQueue
        )
        pressure.setEventHandler { [weak self, weak pressure] in
            guard let self, let pressure else { return }
            self.handleMemoryPressure(critical: pressure.data.contains(.critical))
        }
        pressure.resume()
        memoryPressureSource = pressure
    }

    /// Deterministic seam for tests to exercise the exact warning/critical memory
    /// pressure pipeline without relying on OS-level pressure notifications.
    func simulateMemoryPressure(critical: Bool) {
        stateQueue.async { [weak self] in
            self?.handleMemoryPressure(critical: critical)
        }
    }

    private func handleMemoryPressure(critical: Bool) {
        cancelAllInFlight()
        let retained: Set<ClipPreviewIdentity>?
        if critical {
            removeAllEntries()
            Self.clearFileTypeIconCache()
            retained = nil
        } else {
            trim(
                maxCost: max(1, configuration.maxCost / 4),
                maxCount: max(1, configuration.maxCount / 4)
            )
            retained = Set(entries.keys)
        }
        let generation = generationLock.withLock { () -> UInt64 in
            evictionGeneration &+= 1
            return evictionGeneration
        }
        notifyPurge(retained: retained, generation: generation)
    }

    deinit {
        memoryPressureSource?.cancel()
        for job in inFlight.values {
            job.timeoutWorkItem.cancel()
        }
        workers.cancelAllOperations()
    }

    @discardableResult
    func request(
        _ request: ClipPreviewRequest, completion: @escaping Completion
    ) -> ClipPreviewRequestToken {
        let subscriberID = UUID()
        let key = request.identity
        let requestGeneration = generationLock.withLock { evictionGeneration }
        let cancellationState = ClipPreviewCancellationState()
        let guardedCompletion: Completion = { [weak cancellationState] result in
            guard cancellationState?.isCancelled == false else { return }
            completion(result)
        }
        stateQueue.async { [weak self] in
            self?.startOrJoin(
                request, subscriberID: subscriberID, completion: guardedCompletion
            )
        }
        return ClipPreviewRequestToken(
            generation: requestGeneration,
            state: cancellationState,
            cancellation: { [weak self] in
                self?.stateQueue.async { self?.cancel(key: key, subscriberID: subscriberID) }
            }
        )
    }

    var stats: Stats {
        stateQueue.sync {
            Stats(
                currentCost: currentCost,
                entryCount: entries.count,
                inFlightCount: inFlight.count
            )
        }
    }

    /// A hidden panel retains no decoded pixels and owns no background jobs. Reopening
    /// repopulates only the newly visible viewport.
    func handlePanelClosed() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.cancelAllInFlight()
            self.removeAllEntries()
        }
    }

    func removeAll() {
        stateQueue.async { [weak self] in self?.removeAllEntries() }
    }

    func setPurgeHandler(_ handler: @escaping () -> Void) {
        stateQueue.async { [weak self] in self?.purgeHandler = handler }
    }

    /// Notifies the panel which identities survived a memory-pressure trim (`nil` on a
    /// critical full purge) along with the monotonic eviction generation so partial
    /// warnings only drop entries evicted *before* that event and never cancel fresher
    /// requests started afterwards.
    func setEvictionHandler(_ handler: @escaping (Set<ClipPreviewIdentity>?, UInt64) -> Void) {
        stateQueue.async { [weak self] in self?.evictionHandler = handler }
    }

    private func startOrJoin(
        _ request: ClipPreviewRequest,
        subscriberID: UUID,
        completion: @escaping Completion
    ) {
        let key = request.identity
        if let cached = entries[key] {
            if let expiry = cached.expiresAt, expiry <= Date() {
                remove(cached)
            } else {
                touch(cached)
                deliver(cached.result, to: [completion])
                return
            }
        }
        if var job = inFlight[key] {
            job.subscribers[subscriberID] = completion
            inFlight[key] = job
            return
        }

        let jobID = UUID()
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, operation?.isCancelled != true else { return }
            let loaded = self.loader(request)
            self.stateQueue.async { [weak self] in
                self?.finish(key: key, jobID: jobID, loaded: loaded)
            }
        }
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.timeOut(key: key, jobID: jobID)
        }
        inFlight[key] = InFlight(
            jobID: jobID,
            operation: operation,
            timeoutWorkItem: timeoutWorkItem,
            subscribers: [subscriberID: completion]
        )
        workers.addOperation(operation)
        stateQueue.asyncAfter(
            deadline: .now() + configuration.loadTimeout, execute: timeoutWorkItem
        )
    }

    private func cancel(key: ClipPreviewIdentity, subscriberID: UUID) {
        guard var job = inFlight[key] else { return }
        job.subscribers.removeValue(forKey: subscriberID)
        guard job.subscribers.isEmpty else {
            inFlight[key] = job
            return
        }
        job.timeoutWorkItem.cancel()
        job.operation.cancel()
        inFlight.removeValue(forKey: key)
    }

    private func finish(
        key: ClipPreviewIdentity, jobID: UUID, loaded: ClipPreviewLoaderResult
    ) {
        guard let job = inFlight[key], job.jobID == jobID else { return }
        job.timeoutWorkItem.cancel()
        inFlight.removeValue(forKey: key)
        let result: ClipPreviewResult
        switch loaded {
        case .success(let asset, let rawCost):
            result = .ready(asset)
            let cost = max(1, rawCost)
            if cost <= configuration.maxCost {
                insert(key: key, result: result, cost: cost, expiresAt: nil)
            }
        case .failure(let failure):
            result = .unavailable(failure)
            insert(
                key: key, result: result, cost: 1,
                expiresAt: Date().addingTimeInterval(configuration.negativeTTL)
            )
        case .transientFailure(let failure):
            result = .unavailable(failure)
            // Still cached, so a viewport full of the same not-yet-written record cannot
            // start one decode per frame — but only for long enough to absorb that burst.
            insert(
                key: key, result: result, cost: 1,
                expiresAt: Date().addingTimeInterval(
                    min(configuration.negativeTTL, Self.transientNegativeTTL)
                )
            )
        }
        deliver(result, to: Array(job.subscribers.values))
    }

    private func timeOut(key: ClipPreviewIdentity, jobID: UUID) {
        guard let job = inFlight[key], job.jobID == jobID else { return }
        job.timeoutWorkItem.cancel()
        inFlight.removeValue(forKey: key)
        job.operation.cancel()
        let result = ClipPreviewResult.unavailable(ClipPreviewFailure.timedOut)
        insert(
            key: key, result: result, cost: 1,
            expiresAt: Date().addingTimeInterval(configuration.negativeTTL)
        )
        deliver(result, to: Array(job.subscribers.values))
    }

    private func deliver(_ result: ClipPreviewResult, to callbacks: [Completion]) {
        guard !callbacks.isEmpty else { return }
        DispatchQueue.main.async {
            for callback in callbacks { callback(result) }
        }
    }

    private func insert(
        key: ClipPreviewIdentity, result: ClipPreviewResult, cost: Int, expiresAt: Date?
    ) {
        if let existing = entries[key] { remove(existing) }
        let entry = Entry(key: key, result: result, cost: cost, expiresAt: expiresAt)
        entries[key] = entry
        entry.next = head
        head?.previous = entry
        head = entry
        if tail == nil { tail = entry }
        currentCost += cost
        trim(maxCost: configuration.maxCost, maxCount: configuration.maxCount)
    }

    private func touch(_ entry: Entry) {
        guard head !== entry else { return }
        unlink(entry)
        entry.previous = nil
        entry.next = head
        head?.previous = entry
        head = entry
        if tail == nil { tail = entry }
    }

    private func trim(maxCost: Int, maxCount: Int) {
        while (currentCost > maxCost || entries.count > maxCount), let oldest = tail {
            remove(oldest)
        }
    }

    private func remove(_ entry: Entry) {
        entries.removeValue(forKey: entry.key)
        currentCost -= entry.cost
        unlink(entry)
    }

    private func unlink(_ entry: Entry) {
        if let previous = entry.previous {
            previous.next = entry.next
        } else if head === entry {
            head = entry.next
        }
        if let next = entry.next {
            next.previous = entry.previous
        } else if tail === entry {
            tail = entry.previous
        }
        entry.previous = nil
        entry.next = nil
    }

    private func removeAllEntries() {
        entries.removeAll()
        head = nil
        tail = nil
        currentCost = 0
    }

    private func cancelAllInFlight() {
        for job in inFlight.values {
            job.timeoutWorkItem.cancel()
            job.operation.cancel()
        }
        inFlight.removeAll()
    }

    private func notifyPurge(retained: Set<ClipPreviewIdentity>?, generation: UInt64) {
        let legacy = purgeHandler
        let eviction = evictionHandler
        guard legacy != nil || eviction != nil else { return }
        DispatchQueue.main.async {
            legacy?()
            eviction?(retained, generation)
        }
    }
}

// MARK: - Production loader

extension ClipPreviewCache {
    static func loader(store: ClipStore) -> Loader {
        let access = ClipPreviewStoreAccess(store: store)
        return { request in
            autoreleasepool {
                guard !Thread.isMainThread else { return .failure(.unavailable) }
                let record = request.record
                guard !record.oversized else { return .failure(.unsupported) }
                switch record.kind {
                case .image:
                    // The preview card asks for more pixels than the sidecar thumbnail
                    // holds — it is 460pt wide, 920 device pixels on a Retina display —
                    // and it reads them from the original payload rather than from a
                    // bigger stored thumbnail, so a history of pictures does not pay
                    // double the disk for the one image being looked at. Rows keep
                    // decoding the 720px sidecar; only this larger bucket touches the
                    // payload, and only for the single row the card is on.
                    let wantsMoreThanThumbnail =
                        request.resolvedMaxPixelSize > ClipPreviewRequest.defaultMaxPixelSize
                    if wantsMoreThanThumbnail,
                       let full = fullSizeImage(
                           for: record, access: access,
                           maxPixelSize: request.resolvedMaxPixelSize
                       ) {
                        return full
                    }
                    // `hasThumbnail` is set when the record commits; the sidecar file is
                    // written just after. An absent file is a race with that write, not a
                    // verdict about the record, so it is only briefly negative-cached.
                    guard record.hasThumbnail else { return .failure(.missing) }
                    guard let data = access.thumbnailData(for: record) else {
                        return .transientFailure(.missing)
                    }
                    // Bytes that exist but will not decode are truncated or corrupt. That
                    // does not heal on its own, so it takes the full negative TTL: retrying
                    // a doomed ImageIO decode five times a second for a visible row is how
                    // a permanent failure turns into a permanent cost.
                    guard let decoded = decodedThumbnail(
                        data, maxPixelSize: request.resolvedMaxPixelSize
                    ) else { return .failure(.unsupported) }
                    return .success(
                        ClipPreviewAsset(image: decoded.image, files: [], overflowFileCount: 0),
                        cost: decoded.cost
                    )
                case .files:
                    guard let payload = access.payload(for: record.id) else {
                        return .failure(.missing)
                    }
                    let urls = ClipCapture.fileURLs(from: payload)
                    guard !urls.isEmpty else { return .failure(.unsupported) }
                    return loadFiles(urls)
                default:
                    return .failure(.unsupported)
                }
            }
        }
    }

    private static let maximumFileRows = 24

    /// The one image in the panel that is drawn large enough to need the original.
    ///
    /// Reads the record's payload — a plist of the pasteboard's representations — and
    /// picks the first image representation out of it, the same order the store uses to
    /// build the sidecar. ImageIO is asked for a downsampled decode at `maxPixelSize`, so
    /// a 6000px screenshot costs a 1024px bitmap rather than a full-size one. Nil on any
    /// failure, which sends the caller back to the sidecar thumbnail rather than to an
    /// error: a preview that is merely soft beats one that says it is broken.
    private static func fullSizeImage(
        for record: ClipRecord, access: ClipPreviewStoreAccess, maxPixelSize: Int
    ) -> ClipPreviewLoaderResult? {
        guard let payload = access.payload(for: record.id) else { return nil }
        let candidates = [
            NSPasteboard.PasteboardType.png.rawValue,
            NSPasteboard.PasteboardType.tiff.rawValue,
            UTType.jpeg.identifier,
            UTType.heic.identifier,
            UTType.gif.identifier,
        ]
        guard let bytes = candidates.lazy.compactMap({ type in
            payload.compactMap { $0[type] }.first
        }).first else { return nil }
        guard let decoded = decodedThumbnail(bytes, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return .success(
            ClipPreviewAsset(image: decoded.image, files: [], overflowFileCount: 0),
            cost: decoded.cost
        )
    }

    /// One shared rasterised 44×44px (22pt @2x) `CGImage`-backed icon per `UTType`,
    /// deduplicated across every file row instead of copying 1024px `.icns` trees per
    /// entry.
    private static let fileTypeIconLock = NSLock()
    private static var fileTypeIcons: [UTType: NSImage] = [:]
    private static let fileTypeIconPixels = 44
    private static let fileTypeIconPoints: CGFloat = 22
    private static let fileTypeIconCost = fileTypeIconPixels * fileTypeIconPixels * 4

    private static func clearFileTypeIconCache() {
        fileTypeIconLock.lock()
        fileTypeIcons.removeAll(keepingCapacity: false)
        fileTypeIconLock.unlock()
    }

    private static func cachedFileTypeIcon(for type: UTType) -> NSImage {
        fileTypeIconLock.lock()
        if let hit = fileTypeIcons[type] {
            fileTypeIconLock.unlock()
            return hit
        }
        fileTypeIconLock.unlock()

        let rasterized = rasterizeTypeIcon(NSWorkspace.shared.icon(for: type))

        fileTypeIconLock.lock()
        if let existing = fileTypeIcons[type] {
            fileTypeIconLock.unlock()
            return existing
        }
        if fileTypeIcons.count >= 256 { fileTypeIcons.removeAll(keepingCapacity: true) }
        fileTypeIcons[type] = rasterized
        fileTypeIconLock.unlock()
        return rasterized
    }

    private static func rasterizeTypeIcon(_ source: NSImage) -> NSImage {
        let pixels = fileTypeIconPixels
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
            let fallback = NSImage(
                size: NSSize(width: fileTypeIconPoints, height: fileTypeIconPoints)
            )
            return fallback
        }
        context.interpolationQuality = .high
        let canvas = CGFloat(pixels)
        var proposed = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        if let cgImage = source.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
            let srcW = CGFloat(cgImage.width)
            let srcH = CGFloat(cgImage.height)
            let drawRect: CGRect
            if srcW > 0, srcH > 0 {
                let scale = min(canvas / srcW, canvas / srcH)
                let width = srcW * scale
                let height = srcH * scale
                drawRect = CGRect(
                    x: (canvas - width) / 2,
                    y: (canvas - height) / 2,
                    width: width,
                    height: height
                )
            } else {
                drawRect = CGRect(x: 0, y: 0, width: canvas, height: canvas)
            }
            context.draw(cgImage, in: drawRect)
        } else {
            let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphicsContext
            source.draw(
                in: NSRect(x: 0, y: 0, width: canvas, height: canvas),
                from: .zero,
                operation: .copy,
                fraction: 1.0
            )
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let cgImage = context.makeImage() else {
            return NSImage(size: NSSize(width: fileTypeIconPoints, height: fileTypeIconPoints))
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: fileTypeIconPoints, height: fileTypeIconPoints)
        )
    }

    private static func loadFiles(_ urls: [URL]) -> ClipPreviewLoaderResult {
        let limited = Array(urls.prefix(maximumFileRows))
        var rows: [ClipFilePreviewEntry] = []
        rows.reserveCapacity(limited.count)
        var seenTypes: Set<UTType> = []
        var cost = 0

        for (index, url) in limited.enumerated() {
            // A pasteboard file URL carries no trustworthy locality or non-symlink
            // provenance. Do not discover those properties here: fileExists, stat,
            // resource values and icon(forFile:) can all follow an offline mount or a
            // symlink and permanently occupy one of the four preview workers. Names,
            // directories and generic type icons are derived from URL bytes/extension
            // only, so network homes, CloudStorage, FileProvider and missing paths all
            // reach the same prompt placeholder without touching their filesystem.
            let type = UTType(filenameExtension: url.pathExtension) ?? .item
            let icon = cachedFileTypeIcon(for: type)
            if seenTypes.insert(type).inserted {
                cost += fileTypeIconCost
            }
            cost += 256
            rows.append(ClipFilePreviewEntry(
                id: index,
                name: url.lastPathComponent,
                directory: url.deletingLastPathComponent().path,
                icon: icon,
                missing: false,
                // Nothing above measured anything, so the honest answer is "unknown".
                // Reporting `.unreachable` here would badge every local file 「网络卷」.
                availability: .unknown,
                byteSize: nil
            ))
        }

        return .success(
            ClipPreviewAsset(
                image: nil,
                files: rows,
                overflowFileCount: max(0, urls.count - limited.count)
            ),
            cost: max(1, cost)
        )
    }

    /// One ImageIO step to the size actually drawn.
    ///
    /// This used to decode the full-size image and then redraw it into a second bitmap
    /// context of the same dimensions purely to force the pixels resident — two full
    /// buffers and a resample for one visible image. `CGImageSourceCreateThumbnailAtIndex`
    /// decodes straight into the target bucket and returns pixels that are already
    /// materialised, so there is nothing left to force.
    static func decodedThumbnail(
        _ data: Data, maxPixelSize: Int
    ) -> (image: NSImage, cost: Int)? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithData(
            data as CFData, sourceOptions as CFDictionary
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            // Sidecar thumbnails carry no embedded thumbnail of their own, and an
            // embedded one in a pasted original would be arbitrarily small.
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(
            imageSource, 0, options as CFDictionary
        ) else { return nil }
        let width = max(1, decoded.width)
        let height = max(1, decoded.height)
        // Charge the bitmap's real stride, as the redraw-based implementation did: a row
        // is padded to an alignment ImageIO chooses, and `width * 4` understates it.
        // Bucketing already makes this smaller than the stored image whenever the caller
        // asked for a row-sized preview.
        return (
            NSImage(cgImage: decoded, size: NSSize(width: width, height: height)),
            max(1, decoded.bytesPerRow * height)
        )
    }
}
