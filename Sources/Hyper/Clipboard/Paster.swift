import AppKit
import Foundation
import UniformTypeIdentifiers
import os

/// Puts content on the pasteboard and makes the frontmost application paste it.
///
/// Every fallible boundary reports a value. In particular, callers must not infer that
/// an event was delivered merely because this method returned: queue consumption is
/// committed only after `sendPaste` reports that both key events were constructed and
/// handed to Core Graphics.
enum Paster {
    private static let log = Logger(subsystem: Hyper.subsystem, category: "clipboard.paste")

    struct Placement: Equatable {
        let changeCount: Int
    }

    enum PlacementFailure: Error, Equatable {
        case emptyPayload
        case plainTextUnavailable
        case incompatiblePayload(index: Int)
        case pasteboardRejected
    }

    struct PasteboardSnapshot: Equatable {
        let payload: ClipPayload
        let changeCount: Int
        /// The "do not record this" markers the pasteboard carried when it was read.
        ///
        /// They are not content, so they are not in `payload` — but a snapshot that is
        /// written back without them turns a password manager's concealed secret into
        /// ordinary text for every other clipboard tool to record. Hyper ignores its
        /// own restore; nothing else on the machine does.
        var privacyMarkers: [String: Data] = [:]
        fileprivate var isSanitized: Bool = false

        init(
            payload: ClipPayload,
            changeCount: Int,
            privacyMarkers: [String: Data] = [:]
        ) {
            self.payload = payload
            self.changeCount = changeCount
            self.privacyMarkers = privacyMarkers
            self.isSanitized = false
        }

        fileprivate init(
            sanitizedPayload payload: ClipPayload,
            changeCount: Int,
            privacyMarkers: [String: Data]
        ) {
            self.payload = payload
            self.changeCount = changeCount
            self.privacyMarkers = privacyMarkers
            self.isSanitized = true
        }

        static func == (lhs: PasteboardSnapshot, rhs: PasteboardSnapshot) -> Bool {
            lhs.payload == rhs.payload
                && lhs.changeCount == rhs.changeCount
                && lhs.privacyMarkers == rhs.privacyMarkers
        }
    }

    enum RestoreResult: Equatable {
        case restored(changeCount: Int)
        case skippedPasteboardChanged(expected: Int, actual: Int)
        case failed(PlacementFailure)
    }

    enum ActivationResult: Equatable {
        case ready
        case targetUnavailable
    }

    enum EventFailure: Error, Equatable {
        case eventSourceUnavailable
        case eventConstructionFailed(keyDown: Bool)
        case eventPostingFailed(keyDown: Bool)
        case queueCommit(PasteQueue.DequeueCommitFailure)
    }

    struct EventDelivery: Equatable {
        let eventCount: Int
    }

    /// The smallest possible Core Graphics seam. Production still constructs genuine
    /// `CGEventSource`/`CGEvent` values; tests can fail either construction or delivery
    /// without posting a real command-V into whichever application owns the test run.
    struct EventEnvironment {
        var makeSource: () -> CGEventSource?
        var makeEvent: (CGEventSource, CGKeyCode, Bool) -> CGEvent?
        var post: (CGEvent) -> Bool

        static let live = EventEnvironment(
            makeSource: { CGEventSource(stateID: .hidSystemState) },
            makeEvent: { source, key, down in
                CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            },
            post: { event in
                event.post(tap: .cghidEventTap)
                // Core Graphics has no acknowledgement API. This means only that the
                // event was successfully constructed and handed to `post`, which is the
                // honest, observable commit boundary available on macOS.
                return true
            }
        )
    }

    // MARK: - Pasteboard writes

    static func place(
        _ payload: ClipPayload,
        plainTextOnly: Bool,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        place(payload, as: plainTextOnly ? .plainText : .original, to: pasteboard)
    }

    /// The accepted output of `prepare`, carried from a compatibility check to the write
    /// so the filtering and rich/plain degradation are not performed a second time. Its
    /// initialiser is private: a value of this type is proof that `prepare` accepted it,
    /// under the mode it records.
    struct Prepared: Equatable {
        let mode: PasteAsMode
        fileprivate let output: ClipPayload

        fileprivate init(mode: PasteAsMode, output: ClipPayload) {
            self.mode = mode
            self.output = output
        }
    }

    static func place(
        _ payload: ClipPayload,
        as mode: PasteAsMode,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        switch prepare(payload, as: mode) {
        case .success(let prepared): return place(prepared, to: pasteboard)
        case .failure(let failure): return .failure(failure)
        }
    }

    /// Writes an already-prepared payload.
    ///
    /// Callers that decide *whether* an entry can be pasted have to run `prepare` to find
    /// out; without this overload they threw the answer away and every paste re-filtered,
    /// re-encoded RTF/HTML and re-derived plain text a second time on the main thread.
    static func place(
        _ prepared: Prepared, to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        // An empty payload prepares to an empty output; rejecting it here keeps the
        // failure identical to the one the single-shot path used to report.
        write(prepared.output, privacyMarkers: [:], to: pasteboard)
    }

    /// `privacyMarkers` ride on the first item: the conventions they come from are read
    /// off the pasteboard as a whole, so one carrier is enough.
    private static func write(
        _ output: ClipPayload, privacyMarkers: [String: Data], to pasteboard: NSPasteboard
    ) -> Result<Placement, PlacementFailure> {
        guard !output.isEmpty else { return .failure(.emptyPayload) }
        var items: [NSPasteboardItem] = []
        items.reserveCapacity(output.count)
        for bucket in output {
            guard !bucket.isEmpty else { return .failure(.emptyPayload) }
            let item = NSPasteboardItem()
            if items.isEmpty {
                for (type, data) in privacyMarkers {
                    guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else {
                        return .failure(.pasteboardRejected)
                    }
                }
            }
            for (type, data) in ClipPasteboardTypePolicy.orderedRepresentations(in: bucket) {
                guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else {
                    return .failure(.pasteboardRejected)
                }
            }
            items.append(item)
        }

        pasteboard.clearContents()
        guard pasteboard.writeObjects(items) else { return .failure(.pasteboardRejected) }
        return .success(Placement(changeCount: pasteboard.changeCount))
    }

    /// Produces the complete output before touching the destination pasteboard. This is
    /// what makes type filtering and rich/plain degradation atomic: an incompatible item
    /// cannot leave half of a multi-item payload behind.
    static func prepare(
        _ payload: ClipPayload, as mode: PasteAsMode
    ) -> Result<Prepared, PlacementFailure> {
        preparedPayload(payload, as: mode).map { Prepared(mode: mode, output: $0) }
    }

    private static func preparedPayload(
        _ payload: ClipPayload, as mode: PasteAsMode
    ) -> Result<ClipPayload, PlacementFailure> {
        var output: ClipPayload = []
        output.reserveCapacity(payload.count)

        for (index, bucket) in payload.enumerated() {
            guard !bucket.isEmpty else { return .failure(.emptyPayload) }
            switch mode {
            case .original:
                let safe = bucket.filter {
                    ClipPasteboardTypePolicy.shouldPreserve($0.key, data: $0.value)
                }
                guard !safe.isEmpty else {
                    return .failure(.incompatiblePayload(index: index))
                }
                output.append(safe)
            case .plainText:
                guard let text = text(for: bucket) else {
                    return .failure(.plainTextUnavailable)
                }
                output.append([UTType.utf8PlainText.identifier: Data(text.utf8)])
            case .richText, .rtf, .html:
                guard let rendered = richRepresentations(for: bucket, mode: mode) else {
                    return .failure(.plainTextUnavailable)
                }
                output.append(rendered)
            }
        }
        return .success(output)
    }

    /// Kept for callers that only need the yes/no answer and have nothing to do with the
    /// prepared output. Anything that goes on to write should use `prepare` and hold on
    /// to what it produced.
    static func isCompatible(_ payload: ClipPayload, as mode: PasteAsMode) -> Bool {
        if case .success = prepare(payload, as: mode) { return true }
        return false
    }

    private static func text(for bucket: [String: Data]) -> String? {
        if let text = ClipCapture.plainText(from: [bucket]) { return text }
        if let url = ClipCapture.fileURLs(from: [bucket]).first { return url.path }
        return nil
    }

    private static func richRepresentations(
        for bucket: [String: Data], mode: PasteAsMode
    ) -> [String: Data]? {
        autoreleasepool {
            guard let attributed = attributedString(for: bucket) else { return nil }
            let range = NSRange(location: 0, length: attributed.length)
            let plain = Data(attributed.string.utf8)
            var result = [UTType.utf8PlainText.identifier: plain]

            if mode == .richText || mode == .rtf,
               let rtf = try? attributed.data(
                   from: range,
                   documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
               ), rtf.count <= ClipPasteboardTypePolicy.maximumRichTextBytes {
                result[UTType.rtf.identifier] = rtf
            }
            if mode == .richText || mode == .html,
               let html = try? attributed.data(
                   from: range,
                   documentAttributes: [.documentType: NSAttributedString.DocumentType.html]
               ), html.count <= ClipPasteboardTypePolicy.maximumRichTextBytes {
                result[UTType.html.identifier] = html
            }
            // If AppKit refuses a requested rich encoding, the published plain fallback is
            // still honest. It is better than retaining malformed source bytes under a rich
            // identifier and asking the target application to parse them.
            return result
        }
    }

    private static func attributedString(for bucket: [String: Data]) -> NSAttributedString? {
        if let data = bucket[UTType.rtf.identifier],
           data.count <= ClipPasteboardTypePolicy.maximumRichTextBytes,
           let value = NSAttributedString(rtf: data, documentAttributes: nil),
           !value.string.isEmpty {
            return value
        }
        if let data = bucket[UTType.html.identifier],
           data.count <= ClipPasteboardTypePolicy.maximumRichTextBytes,
           let value = try? NSAttributedString(
               data: data,
               options: [.documentType: NSAttributedString.DocumentType.html],
               documentAttributes: nil
           ), !value.string.isEmpty {
            return value
        }
        guard let plain = text(for: bucket) else { return nil }
        guard plain.utf8.count <= ClipPasteboardTypePolicy.maximumRichTextBytes else {
            return nil
        }
        return NSAttributedString(string: plain)
    }

    /// Writes several entries as one, joined by `separator`. Every input must be
    /// representable as text (file entries contribute their paths); otherwise the whole
    /// operation is rejected before the pasteboard is touched.
    static func placeMerged(
        _ payloads: [ClipPayload],
        separator: String,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        switch flatten(payloads, separator: separator) {
        case .success(let text): return placeText(text, to: pasteboard)
        case .failure(let failure): return .failure(failure)
        }
    }

    static func placeMerged(
        _ payloads: [ClipPayload],
        separator: String,
        as mode: PasteAsMode,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        switch flatten(payloads, separator: separator) {
        case .success(let text):
            return placeText(text, as: mode, to: pasteboard)
        case .failure(let failure): return .failure(failure)
        }
    }

    static func placeTransformed(
        _ payloads: [ClipPayload],
        separator: String,
        transform: PasteTransform,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        switch flatten(payloads, separator: separator) {
        case .success(let text): return placeText(transform.apply(to: text), to: pasteboard)
        case .failure(let failure): return .failure(failure)
        }
    }

    static func placeText(
        _ text: String,
        as mode: PasteAsMode,
        to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        switch mode {
        case .original, .plainText:
            return placeText(text, to: pasteboard)
        case .richText, .rtf, .html:
            return place(
                [[UTType.utf8PlainText.identifier: Data(text.utf8)]],
                as: mode, to: pasteboard
            )
        }
    }

    static func placeText(
        _ text: String, to pasteboard: NSPasteboard = .general
    ) -> Result<Placement, PlacementFailure> {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            return .failure(.pasteboardRejected)
        }
        return .success(Placement(changeCount: pasteboard.changeCount))
    }

    static func mergeableText(from payload: ClipPayload, separator: String) -> String? {
        if let text = ClipCapture.plainText(from: payload) { return text }
        let urls = ClipCapture.fileURLs(from: payload)
        guard !urls.isEmpty else { return nil }
        return urls.map(\.path).joined(separator: separator)
    }

    private static func flatten(
        _ payloads: [ClipPayload], separator: String
    ) -> Result<String, PlacementFailure> {
        guard !payloads.isEmpty else { return .failure(.emptyPayload) }
        var pieces: [String] = []
        pieces.reserveCapacity(payloads.count)
        for (index, payload) in payloads.enumerated() {
            guard let piece = mergeableText(from: payload, separator: separator) else {
                return .failure(.incompatiblePayload(index: index))
            }
            pieces.append(piece)
        }
        return .success(pieces.joined(separator: separator))
    }

    static func isMergeCompatible(_ payload: ClipPayload) -> Bool {
        if ClipCapture.plainText(from: payload) != nil { return true }
        return !ClipCapture.fileURLs(from: payload).isEmpty
    }

    private static let privacyMarkerTypes = ClipCapture.concealedTypes
        .union(ClipCapture.transientTypes)
    private static let maximumPrivacyMarkerBytes = 1024
    private static let snapshotMaximumBytes = 20 * 1024 * 1024
    private static let snapshotMaximumTypeReads = 256

    static func snapshot(_ pasteboard: NSPasteboard = .general) -> PasteboardSnapshot {
        var payload: ClipPayload = []
        var markers: [String: Data] = [:]
        var totalBytes = 0
        var typeReads = 0

        for item in pasteboard.pasteboardItems ?? [] {
            let offeredTypes = item.types
            let dropTIFF = offeredTypes.contains(.png)
            var contentTypes: [NSPasteboard.PasteboardType] = []
            contentTypes.reserveCapacity(offeredTypes.count)

            for type in offeredTypes {
                if privacyMarkerTypes.contains(type.rawValue) {
                    // A marker means something by being present. Its bytes are kept
                    // only when they are small enough to be a flag rather than content.
                    let data: Data = autoreleasepool { item.data(forType: type) ?? Data() }
                    markers[type.rawValue] = data.count <= maximumPrivacyMarkerBytes
                        ? data : Data()
                    continue
                }
                if dropTIFF, type == .tiff { continue }
                guard ClipPasteboardTypePolicy.isAllowListedIdentifier(type.rawValue) else {
                    continue
                }
                contentTypes.append(type)
            }

            if contentTypes.count > 1 {
                contentTypes.sort {
                    let left = ClipPasteboardTypePolicy.priority(of: $0.rawValue)
                    let right = ClipPasteboardTypePolicy.priority(of: $1.rawValue)
                    return left == right ? $0.rawValue < $1.rawValue : left < right
                }
            }

            var bucket: [String: Data] = [:]
            for type in contentTypes {
                guard typeReads < snapshotMaximumTypeReads,
                      totalBytes < snapshotMaximumBytes else { break }
                typeReads += 1
                let preserved: Data? = autoreleasepool {
                    guard let data = item.data(forType: type) else { return nil }
                    guard ClipPasteboardTypePolicy.shouldPreserve(type.rawValue, data: data) else {
                        return nil
                    }
                    guard data.count <= snapshotMaximumBytes - totalBytes else { return nil }
                    return data
                }
                if let preserved {
                    totalBytes += preserved.count
                    bucket[type.rawValue] = preserved
                }
            }
            if !bucket.isEmpty { payload.append(bucket) }
        }
        return PasteboardSnapshot(
            sanitizedPayload: payload, changeCount: pasteboard.changeCount, privacyMarkers: markers
        )
    }

    /// Restores only if nobody has touched the pasteboard since our paste landed. The
    /// compare happens on the same main-thread turn as the write; this is the closest
    /// public NSPasteboard offers to compare-and-swap.
    static func restore(
        _ snapshot: PasteboardSnapshot,
        ifUnchangedSince expectedChangeCount: Int,
        to pasteboard: NSPasteboard = .general
    ) -> RestoreResult {
        let actual = pasteboard.changeCount
        guard actual == expectedChangeCount else {
            return .skippedPasteboardChanged(expected: expectedChangeCount, actual: actual)
        }
        if snapshot.payload.isEmpty {
            pasteboard.clearContents()
            return .restored(changeCount: pasteboard.changeCount)
        }
        let output: ClipPayload
        if snapshot.isSanitized {
            output = snapshot.payload
        } else {
            switch prepare(snapshot.payload, as: .original) {
            case .success(let prepared):
                output = prepared.output
            case .failure(let failure):
                return .failed(failure)
            }
        }
        switch write(output, privacyMarkers: snapshot.privacyMarkers, to: pasteboard) {
        case .success(let placement): return .restored(changeCount: placement.changeCount)
        case .failure(let failure): return .failed(failure)
        }
    }

    static let minimumRestoreDelay: TimeInterval = 0.2
    static let maximumRestoreDelay: TimeInterval = 1.5

    private static let expensiveRestoreTypes: Set<String> = [
        NSPasteboard.PasteboardType.tiff.rawValue,
        NSPasteboard.PasteboardType.png.rawValue,
        NSPasteboard.PasteboardType.rtf.rawValue,
        NSPasteboard.PasteboardType.html.rawValue,
        NSPasteboard.PasteboardType.fileURL.rawValue,
    ]

    /// Gives the receiving application a bounded opportunity to consume the payload.
    /// More items, representations and bytes cost more, as does switching applications;
    /// the hard ceiling keeps a lost callback or pathological payload from turning this
    /// into an unbounded clipboard ownership window. The later CAS remains the final
    /// authority if the user copies something during that window.
    static func restoreDelay(
        for payloads: [ClipPayload], targetActivationRequired: Bool
    ) -> TimeInterval {
        let byteCostCeiling = 16 * 1024 * 1024
        var byteCount = 0
        var itemCount = 0
        var representationCount = 0
        var hasExpensiveRepresentation = false

        for payload in payloads {
            itemCount += payload.count
            for bucket in payload {
                representationCount += bucket.count
                if !hasExpensiveRepresentation,
                   bucket.keys.contains(where: expensiveRestoreTypes.contains) {
                    hasExpensiveRepresentation = true
                }
                for data in bucket.values where byteCount < byteCostCeiling {
                    byteCount += min(data.count, byteCostCeiling - byteCount)
                }
            }
        }

        let activationCost: TimeInterval = targetActivationRequired ? 0.25 : 0
        let byteCost = min(0.7, 0.7 * Double(byteCount) / Double(byteCostCeiling))
        let itemCost = min(0.25, Double(itemCount) * 0.012)
        let representationCost = min(0.12, Double(representationCount) * 0.004)
        let decodingCost: TimeInterval = hasExpensiveRepresentation ? 0.15 : 0
        let computed = minimumRestoreDelay + activationCost + byteCost
            + itemCost + representationCost + decodingCost
        return min(maximumRestoreDelay, max(minimumRestoreDelay, computed))
    }

    // MARK: - Target activation

    static func withApplicationFrontmost(
        _ app: NSRunningApplication?, then body: @escaping (ActivationResult) -> Void
    ) {
        guard let app else {
            body(.ready)
            return
        }
        guard !app.isTerminated, app.activate(options: []) else {
            body(.targetUnavailable)
            return
        }

        let targetPID = app.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { body(.ready) }
            return
        }

        let center = NSWorkspace.shared.notificationCenter
        var activationObserver: NSObjectProtocol?
        var terminationObserver: NSObjectProtocol?
        var timeoutWork: DispatchWorkItem?
        var completed = false

        func finish(_ result: ActivationResult) {
            guard !completed else { return }
            completed = true
            timeoutWork?.cancel()
            timeoutWork = nil
            if let token = activationObserver {
                center.removeObserver(token)
                activationObserver = nil
            }
            if let token = terminationObserver {
                center.removeObserver(token)
                terminationObserver = nil
            }
            switch result {
            case .ready:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { body(.ready) }
            case .targetUnavailable:
                body(.targetUnavailable)
            }
        }

        activationObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            if app.isTerminated {
                finish(.targetUnavailable)
                return
            }
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication
            if activated?.processIdentifier == targetPID
                || NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                finish(.ready)
            }
        }

        terminationObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let terminated = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication
            if terminated?.processIdentifier == targetPID || app.isTerminated {
                finish(.targetUnavailable)
            }
        }

        // Re-check once after installing observers so an activation or termination that
        // landed between `activate()` and `addObserver()` cannot be missed.
        if app.isTerminated {
            finish(.targetUnavailable)
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
            finish(.ready)
            return
        }

        let timeout = DispatchWorkItem {
            if !app.isTerminated,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                finish(.ready)
            } else {
                log.warning("target app never came to the front; paste cancelled")
                finish(.targetUnavailable)
            }
        }
        timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: timeout)
    }

    // MARK: - Synthetic keystrokes

    private static let vKey: CGKeyCode = 9
    private static let cKey: CGKeyCode = 8
    private static let nonCoalesced = CGEventFlags(rawValue: 0x100)

    static func sendPaste(
        using environment: EventEnvironment = .live
    ) -> Result<EventDelivery, EventFailure> {
        send(key: vKey, using: environment)
    }

    static func sendCopy(
        using environment: EventEnvironment = .live
    ) -> Result<EventDelivery, EventFailure> {
        send(key: cKey, using: environment)
    }

    private static func send(
        key: CGKeyCode, using environment: EventEnvironment
    ) -> Result<EventDelivery, EventFailure> {
        guard let source = environment.makeSource() else {
            log.error("could not create an event source for the synthetic keystroke")
            return .failure(.eventSourceUnavailable)
        }
        let flags: CGEventFlags = [.maskCommand, nonCoalesced]
        var events: [(event: CGEvent, keyDown: Bool)] = []
        for down in [true, false] {
            guard let event = environment.makeEvent(source, key, down) else {
                return .failure(.eventConstructionFailed(keyDown: down))
            }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Hyper.syntheticEventMarker)
            events.append((event, down))
        }

        var failedDirection: Bool?
        for pair in events where !environment.post(pair.event) {
            failedDirection = failedDirection ?? pair.keyDown
        }
        if let failedDirection { return .failure(.eventPostingFailed(keyDown: failedDirection)) }
        return .success(EventDelivery(eventCount: events.count))
    }
}
