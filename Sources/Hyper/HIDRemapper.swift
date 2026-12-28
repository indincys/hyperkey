import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import os

/// Remaps Caps Lock to F19 at the IOKit HID layer.
///
/// This has to happen below the event-tap layer. macOS resolves the caps-lock state
/// and its LED inside IOHIDSystem *before* events reach a `CGEventTap`, so a tap can
/// swallow the event but cannot stop the lock state from toggling, and it still eats
/// the built-in caps-lock press delay. Remapping the HID usage sidesteps both: the key
/// never reaches the caps-lock logic at all, it arrives as a plain F19.
///
/// `UserKeyMapping` is a single system-wide list, so this takes care to own exactly one
/// entry in it. Whatever else is in the list when we start is carried through untouched
/// and put back on exit.
enum HIDRemapper {
    private static let log = Logger(subsystem: Hyper.subsystem, category: "hid")

    private static let capsLockUsage: UInt64 = 0x7000_00039
    /// F19 — see `Keys.hyperTrigger` for why it is not F18.
    private static let triggerUsage: UInt64 = 0x7000_0006E
    /// F18 — what `tapAction` synthesizes, and what Caps Lock is *temporarily* mapped
    /// to during a recording window. See `beginRecordingWindow`.
    private static let tapKeyUsage: UInt64 = 0x7000_0006D

    private static let userKeyMappingKey = kIOHIDUserKeyUsageMapKey as CFString

    /// Everything that reads or writes `UserKeyMapping` runs here, in order.
    ///
    /// The list is a single system-wide property and every write is a whole-list replace,
    /// so two overlapping writers do not merge — the loser's entries simply vanish. The
    /// overlap is real: a keyboard attaching schedules a reapply while quit is restoring
    /// the baseline, and the reapply that lands last leaves Caps Lock remapped to a key
    /// belonging to a process that no longer exists.
    private static let queue = DispatchQueue(label: "\(Hyper.subsystem).hid", qos: .utility)
    private static var notifyPort: IONotificationPortRef?
    private static var matchIterator: io_iterator_t = 0
    private static var terminateIterator: io_iterator_t = 0

    /// Queue-confined. `dispatchPrecondition` in every accessor is what keeps that true
    /// as the file changes.
    private static var reapplyTimer: DispatchSourceTimer?
    private static var reapplyForce = false

    /// Set the instant `restore()` is entered, so every later `apply()` is a no-op.
    ///
    /// Behind a lock rather than on `queue`, because the ordering it exists to guarantee
    /// is the one thing the queue cannot give it: if this were set from inside a queued
    /// block, a reapply already sitting ahead of it in the queue would still run, put our
    /// mapping back, and be the last write before the process exits.
    private static let shuttingDown = OSAllocatedUnfairLock(initialState: false)
    private static var isShuttingDown: Bool { shuttingDown.withLock { $0 } }

    /// Whether Caps Lock is, as far as we last verified, remapped by us right now.
    ///
    /// Read from the event tap's queue by `HyperTap`, which only lets the keyboard's own
    /// Caps Lock reports start a hold while this is true: before the first apply and after
    /// restore, Caps Lock is a real Caps Lock, and a hold started from it would land ⌘⌃⌥⇧
    /// on top of a caps-lock toggle. Behind a lock for the same reason as `shuttingDown`.
    private static let mappingActive = OSAllocatedUnfairLock(initialState: false)
    static var isMappingActive: Bool { mappingActive.withLock { $0 } }

    /// A copy of the baseline that anything may read, published by `captureBaseline`.
    ///
    /// `nil` means no baseline was ever captured — the state in which writing the list
    /// would be destructive. This exists purely so `restore()`'s timeout path has
    /// something to write that it does not have to read off `queue` from another thread.
    private static let publishedBaseline = OSAllocatedUnfairLock<[Mapping]?>(initialState: nil)

    /// Mappings that existed before we touched anything. Captured once, restored on exit.
    private static var foreignMappings: [Mapping] = []
    private static var baselineCaptured = false

    private struct Mapping: Hashable, Sendable {
        let src: UInt64
        let dst: UInt64
        var json: String {
            "{\"HIDKeyboardModifierMappingSrc\":\(src),\"HIDKeyboardModifierMappingDst\":\(dst)}"
        }
    }

    // MARK: - In-process IOHIDEventSystemClient

    /// Resolved once via `dlsym` so `UserKeyMapping` reads and writes run in-process
    /// (<0.2ms, zero `fork+exec`), falling back to `/usr/bin/hidutil` if any symbol is
    /// unavailable or a call fails.
    private struct EventSystemClientAPI {
        typealias CreateSimpleClientFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
        typealias SetPropertyFn = @convention(c) (CFTypeRef, CFString, CFTypeRef) -> UInt8
        typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        typealias ServiceCopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?

        let createSimpleClient: CreateSimpleClientFn
        let copyProperty: CopyPropertyFn
        let setProperty: SetPropertyFn
        let copyServices: CopyServicesFn?
        let serviceCopyProperty: ServiceCopyPropertyFn?

        static let shared: EventSystemClientAPI? = {
            // `RTLD_DEFAULT` is `((void *) -2)` in `<dlfcn.h>` (a C pointer-cast macro
            // not imported directly into Swift).
            let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
            guard let createSym = dlsym(rtldDefault, "IOHIDEventSystemClientCreateSimpleClient"),
                  let copySym = dlsym(rtldDefault, "IOHIDEventSystemClientCopyProperty"),
                  let setSym = dlsym(rtldDefault, "IOHIDEventSystemClientSetProperty")
            else { return nil }
            let servicesSym = dlsym(rtldDefault, "IOHIDEventSystemClientCopyServices")
            let serviceCopySym = dlsym(rtldDefault, "IOHIDServiceClientCopyProperty")
            return EventSystemClientAPI(
                createSimpleClient: unsafeBitCast(createSym, to: CreateSimpleClientFn.self),
                copyProperty: unsafeBitCast(copySym, to: CopyPropertyFn.self),
                setProperty: unsafeBitCast(setSym, to: SetPropertyFn.self),
                copyServices: servicesSym.map { unsafeBitCast($0, to: CopyServicesFn.self) },
                serviceCopyProperty: serviceCopySym.map {
                    unsafeBitCast($0, to: ServiceCopyPropertyFn.self)
                }
            )
        }()
    }

    // MARK: - Apply / restore

    /// Applies the mapping. Returns whether it verifiably took effect.
    @discardableResult
    static func apply() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isShuttingDown else {
            log.info("apply skipped: the mapping is being restored for shutdown")
            return false
        }
        guard captureBaseline() else {
            // Writing our one entry over a list we could not read would delete every
            // mapping some other tool had set, with no record of what they were.
            log.error("UserKeyMapping read failed; not applying over an unread baseline")
            // Nothing else would bring the mapping up until the next wake or plug-in.
            // Bounded, so an unavailable HID service is not polled forever.
            if baselineReadRetries < 5 {
                baselineReadRetries += 1
                scheduleReapplyOnQueue(delay: 2, force: true)
            }
            return false
        }
        baselineReadRetries = 0
        let destination = currentDestination
        let entries = foreignMappings + [Mapping(src: capsLockUsage, dst: destination)]
        let ok: Bool
        if writeInProcess(entries) {
            if isApplied(for: destination) {
                ok = true
            } else {
                log.warning("in-process UserKeyMapping write did not verify; falling back to hidutil")
                ok = writeViaHIDUtil(entries) && isApplied(for: destination)
            }
        } else {
            ok = writeViaHIDUtil(entries) && isApplied(for: destination)
        }
        mappingActive.withLock { $0 = ok }
        guard ok else {
            log.error("UserKeyMapping write failed")
            return false
        }
        log.info("caps lock -> \(keyName(destination), privacy: .public) mapping applied: \(ok, privacy: .public)")
        if destination == triggerUsage { clearCapsLockLatch() }
        return true
    }

    /// Turns the caps lock *latch* off if it happens to be on as we take the key over.
    ///
    /// The window this closes is small and entirely self-inflicted: between `restore()`
    /// on quit and `apply()` on the next launch, Caps Lock is a real Caps Lock again.
    /// An update installs itself exactly that way — quit, replace, relaunch — so any
    /// press landing in those few seconds latches caps on. And once we remap the key,
    /// nothing can turn it back off: the only key that toggles caps is now an F19.
    ///
    /// The user is left holding a keyboard stuck in capitals with no key that fixes it,
    /// and no reason to connect it to this app. So it is cleared here rather than left
    /// for them to discover.
    private static func clearCapsLockLatch() {
        var conn: io_connect_t = 0
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &conn) == KERN_SUCCESS
        else { return }
        defer { IOServiceClose(conn) }

        var latched = false
        IOHIDGetModifierLockState(conn, Int32(kIOHIDCapsLockState), &latched)
        guard latched else { return }
        IOHIDSetModifierLockState(conn, Int32(kIOHIDCapsLockState), false)
        log.info("caps lock was latched on while unmapped; cleared it")
    }

    static func applyAsync() {
        queue.async { _ = apply() }
    }

    /// Puts `UserKeyMapping` back the way we found it — our entry gone, everyone
    /// else's entries intact.
    ///
    /// Synchronous on purpose: this is the last thing that runs before the process exits,
    /// and a `queue.async` would be thrown away with the process. It is also the one place
    /// that must not block forever, because a wedged HID call would then hang the quit
    /// and leave Caps Lock remapped anyway — hence the bounded wait and the last-resort
    /// write on this thread.
    ///
    /// **One-way latch: exit paths only.** `shuttingDown` is never cleared, so from the
    /// moment this is entered every `apply()` and every `scheduleReapply()` for the rest
    /// of the process is a no-op. That is the point — a keyboard attaching a second after
    /// the user hits Quit must not put our mapping back on the way out. There is
    /// deliberately no way to reopen it: a caller that wanted the mapping back would have
    /// to be sure nothing had already restored the baseline, and nothing here can know
    /// that. Anything that needs Hyper live again relaunches the app.
    static func restore() {
        // Blocking on `queue` from `queue` would deadlock outright.
        dispatchPrecondition(condition: .notOnQueue(queue))

        // Before anything is queued: a reapply already waiting in line has to find the
        // door shut, not shut it behind them.
        shuttingDown.withLock { $0 = true }
        mappingActive.withLock { $0 = false }
        // Read once, here, from the lock-protected copy. The timeout path below runs on
        // this thread while `queue` may still be live, and `foreignMappings` belongs to
        // `queue` — so it is never touched from here.
        let snapshot = publishedBaseline.withLock { $0 }

        let finished = DispatchSemaphore(value: 0)
        queue.async {
            reapplyTimer?.cancel()
            reapplyTimer = nil
            reapplyForce = false
            restoreOnQueue()
            finished.signal()
        }

        guard finished.wait(timeout: .now() + 2) == .timedOut else { return }
        // The queued write may still be in flight, but the two writes have identical
        // content, and an unrestored Caps Lock is worse than a duplicate write.
        log.error("hid queue did not drain within 2s; restoring on the calling thread")
        writeBaseline(snapshot, source: "timeout fallback")
    }

    private static func restoreOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
        writeBaseline(baselineCaptured ? foreignMappings : nil, source: "hid queue")
    }

    /// Never writes the list without having read it first. An absent baseline and an
    /// empty one look identical once written — and in the absent case the write would
    /// delete whatever mappings some *other* tool set, which we have no way to put back.
    private static func writeBaseline(_ mappings: [Mapping]?, source: String) {
        guard let mappings else {
            log.info("no baseline captured (\(source, privacy: .public)); leaving UserKeyMapping untouched")
            return
        }
        _ = write(mappings)
        log.info("caps lock mapping removed via \(source, privacy: .public), \(mappings.count) foreign mapping(s) restored")
    }

    static func isApplied() -> Bool {
        isApplied(for: currentDestination)
    }

    private static func isApplied(for destination: UInt64) -> Bool {
        (currentMappings() ?? []).contains { $0.src == capsLockUsage && $0.dst == destination }
    }

    // MARK: - Recording window

    /// Whether Caps Lock is, right now, temporarily behaving as F18.
    ///
    /// Written from the main thread when the window opens and closes, read on `queue` by
    /// `currentDestination` — the same cross-thread shape as `shuttingDown`, behind the
    /// same kind of lock. What an unsynchronised read costs here is the wrong key code
    /// written into `UserKeyMapping`, in either direction: Caps Lock left as F18 after
    /// the window closed, so every hyper hold fires whatever shortcut the user just
    /// recorded, or back to F19 while it is still open, so the recorder captures the
    /// trigger key the window exists to hide from it.
    private static let recordingWindow = OSAllocatedUnfairLock(initialState: false)
    static var isRecordingWindowOpen: Bool { recordingWindow.withLock { $0 } }

    private static let recordingWindowEndsAt = OSAllocatedUnfairLock<Date?>(initialState: nil)

    /// Whole seconds remaining in an active F18 recording window, or 0 when closed.
    static var recordingWindowRemainingSeconds: Int {
        guard let endsAt = recordingWindowEndsAt.withLock({ $0 }) else { return 0 }
        return max(0, Int(ceil(endsAt.timeIntervalSinceNow)))
    }

    /// Main-thread-only, like every other timer in this file.
    private static var recordingEnd: DispatchWorkItem?

    private static var currentDestination: UInt64 { isRecordingWindowOpen ? tapKeyUsage : triggerUsage }

    private static func keyName(_ usage: UInt64) -> String { usage == tapKeyUsage ? "F18" : "F19" }

    /// Turns Caps Lock into a plain F18 for a few seconds.
    ///
    /// This exists because of a genuine chicken-and-egg problem. The point of `tapAction`
    /// sending F18 is that no keyboard has that key, so nothing else can produce it — but
    /// that also means the user cannot *press* it to record it in the application they
    /// want to trigger. Pressing Caps Lock in a recorder captures F19, the trigger key,
    /// and then every hold fires that application's shortcut too.
    ///
    /// So for the length of this window the physical key really is F18: the recorder has
    /// nothing else to capture. The hyper key stops working for those seconds — F19 never
    /// arrives — which is exactly the point.
    static func beginRecordingWindow(seconds: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(.main))
        recordingEnd?.cancel()
        let duration = max(0, seconds)
        recordingWindowEndsAt.withLock { $0 = Date().addingTimeInterval(duration) }
        recordingWindow.withLock { $0 = true }
        applyAsync()
        log.info("recording window open: caps lock is F18 for \(Int(duration))s")

        let item = DispatchWorkItem { endRecordingWindow() }
        recordingEnd = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    static func endRecordingWindow() {
        dispatchPrecondition(condition: .onQueue(.main))
        recordingWindowEndsAt.withLock { $0 = nil }
        // Tested and cleared in one critical section: the timer firing and the settings
        // window closing the recorder are two callers for the same close, and both
        // getting past a separate guard would post two redundant `apply()` runs.
        guard recordingWindow.withLock({ open -> Bool in
            guard open else { return false }
            open = false
            return true
        }) else { return }
        recordingEnd?.cancel()
        recordingEnd = nil
        applyAsync()
        log.info("recording window closed: caps lock is F19 again")
    }

    /// Accessed only on `queue`.
    private static var baselineReadRetries = 0

    /// Records what was already mapped, so we neither clobber it now nor delete it on exit.
    ///
    /// Returns false, and stays uncaptured, when the list could not be read. A failed
    /// read used to count as an empty list: the baseline was recorded as "nothing", the
    /// next `apply` wrote over whatever was really there, and quitting "restored" the
    /// same nothing — the exact absent-versus-empty confusion `writeBaseline` guards
    /// against, one step upstream of the guard. The next `apply` tries again.
    @discardableResult
    private static func captureBaseline() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !baselineCaptured else { return true }
        guard let existing = currentMappings() else { return false }
        baselineCaptured = true
        foreignMappings = existing.filter { $0.src != capsLockUsage }
        publishedBaseline.withLock { $0 = foreignMappings }
        if !foreignMappings.isEmpty {
            log.info("preserving \(foreignMappings.count) pre-existing key mapping(s)")
        }
        return true
    }

    /// Reapply when a keyboard is plugged in or the machine wakes. Debounced with a
    /// coalesced timer, because a single device attachment fires several notifications.
    static func scheduleReapply(delay: TimeInterval = 0.5) {
        queue.async {
            scheduleReapplyOnQueue(delay: delay, force: true)
        }
    }

    private static func scheduleReapplyOnQueue(delay: TimeInterval = 0.5, force: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isShuttingDown else { return }
        if force { reapplyForce = true }
        reapplyTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(max(0, Int(delay * 1000))),
            leeway: .milliseconds(200)
        )
        timer.setEventHandler {
            reapplyTimer?.cancel()
            reapplyTimer = nil
            guard !isShuttingDown else { return }
            let shouldForce = reapplyForce
            reapplyForce = false
            if !shouldForce, isApplied() {
                log.info("keyboard detached but Caps Lock mapping is still intact; skipping reapply")
                return
            }
            _ = apply()
        }
        reapplyTimer = timer
        timer.resume()
    }

    // MARK: - Device attachment

    static func startWatchingDevices() {
        guard notifyPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        // Deliver peripheral notifications directly on our utility queue so mice,
        // headsets, sensors, or even keyboards never wake the main thread.
        IONotificationPortSetDispatchQueue(port, queue)

        let matchCallback: IOServiceMatchingCallback = { _, iterator in
            var sawKeyboard = false
            var obj = IOIteratorNext(iterator)
            while obj != 0 {
                if !sawKeyboard, HIDRemapper.isKeyboardService(obj) {
                    sawKeyboard = true
                }
                IOObjectRelease(obj)
                obj = IOIteratorNext(iterator)
            }
            if sawKeyboard { HIDRemapper.scheduleReapplyOnQueue(force: true) }
        }

        let terminateCallback: IOServiceMatchingCallback = { _, iterator in
            var sawKeyboard = false
            var obj = IOIteratorNext(iterator)
            while obj != 0 {
                if !sawKeyboard, HIDRemapper.isKeyboardService(obj) {
                    sawKeyboard = true
                }
                IOObjectRelease(obj)
                obj = IOIteratorNext(iterator)
            }
            // Detachment only needs a reapply if the mapping actually disappeared.
            if sawKeyboard { HIDRemapper.scheduleReapplyOnQueue(force: false) }
        }

        // Only keyboard attachments and removals trigger work; mice, AirPods, ambient
        // light sensors, and USB audio devices are drained and ignored.
        armNotification(port, kIOFirstMatchNotification, matchCallback, &matchIterator)
        armNotification(port, kIOTerminatedNotification, terminateCallback, &terminateIterator)
        log.info("watching for keyboard HID attachment and removal on utility queue")
    }

    private static func isKeyboardService(_ service: io_service_t) -> Bool {
        if let page = IORegistryEntryCreateCFProperty(
            service, kIOHIDPrimaryUsagePageKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber,
           let usage = IORegistryEntryCreateCFProperty(
            service, kIOHIDPrimaryUsageKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber,
           page.intValue == 1, usage.intValue == 6 {
            return true
        }

        if let pairs = IORegistryEntryCreateCFProperty(
            service, kIOHIDDeviceUsagePairsKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [[String: Any]] {
            for pair in pairs {
                let page = (pair[kIOHIDDeviceUsagePageKey] as? NSNumber)?.intValue
                    ?? (pair[kIOHIDElementUsagePageKey] as? NSNumber)?.intValue
                let usage = (pair[kIOHIDDeviceUsageKey] as? NSNumber)?.intValue
                    ?? (pair[kIOHIDElementUsageKey] as? NSNumber)?.intValue
                if page == 1, usage == 6 { return true }
            }
        }
        return false
    }

    private static func armNotification(
        _ port: IONotificationPortRef,
        _ type: String,
        _ callback: @escaping IOServiceMatchingCallback,
        _ iterator: inout io_iterator_t
    ) {
        let result = IOServiceAddMatchingNotification(
            port, type, IOServiceMatching("IOHIDDevice"), callback, nil, &iterator
        )
        guard result == KERN_SUCCESS else {
            log.error("IOServiceAddMatchingNotification(\(type, privacy: .public)) failed: \(result)")
            return
        }
        // The iterator must be drained once to arm the notification.
        var obj = IOIteratorNext(iterator)
        while obj != 0 {
            IOObjectRelease(obj)
            obj = IOIteratorNext(iterator)
        }
    }

    // MARK: - UserKeyMapping I/O (in-process IOKit + hidutil fallback)

    private static func write(_ mappings: [Mapping]) -> Bool {
        if writeInProcess(mappings) { return true }
        return writeViaHIDUtil(mappings)
    }

    private static func writeInProcess(_ mappings: [Mapping]) -> Bool {
        guard let api = EventSystemClientAPI.shared,
              let client = api.createSimpleClient(kCFAllocatorDefault)?.takeRetainedValue()
        else { return false }
        let payload: [[String: NSNumber]] = mappings.map {
            [
                kIOHIDKeyboardModifierMappingSrcKey: NSNumber(value: $0.src),
                kIOHIDKeyboardModifierMappingDstKey: NSNumber(value: $0.dst),
            ]
        }
        return api.setProperty(client, userKeyMappingKey, payload as CFArray) != 0
    }

    private static func appendMappings(
        from raw: CFTypeRef,
        into result: inout [Mapping],
        seen: inout Set<Mapping>
    ) -> Bool {
        guard let array = raw as? [[String: Any]] else { return false }
        for dict in array {
            guard let src = (dict[kIOHIDKeyboardModifierMappingSrcKey] as? NSNumber)?.uint64Value,
                  let dst = (dict[kIOHIDKeyboardModifierMappingDstKey] as? NSNumber)?.uint64Value
            else { continue }
            let mapping = Mapping(src: src, dst: dst)
            if seen.insert(mapping).inserted {
                result.append(mapping)
            }
        }
        return true
    }

    private static func readInProcess() -> [Mapping]? {
        guard let api = EventSystemClientAPI.shared,
              let copyServices = api.copyServices,
              let serviceCopyProperty = api.serviceCopyProperty,
              let client = api.createSimpleClient(kCFAllocatorDefault)?.takeRetainedValue(),
              let services = copyServices(client)?.takeRetainedValue()
        else { return nil }

        var seen = Set<Mapping>()
        var result: [Mapping] = []

        if let raw = api.copyProperty(client, userKeyMappingKey)?.takeRetainedValue() {
            guard appendMappings(from: raw, into: &result, seen: &seen) else { return nil }
        }
        for service in services as [AnyObject] {
            if let raw = serviceCopyProperty(service, userKeyMappingKey)?.takeRetainedValue() {
                guard appendMappings(from: raw, into: &result, seen: &seen) else { return nil }
            }
        }
        return result
    }

    /// `nil` when neither IOKit nor `hidutil` could be asked — which is not the same
    /// answer as "none".
    private static func currentMappings() -> [Mapping]? {
        if let mappings = readInProcess() { return mappings }
        return currentMappingsViaHIDUtil()
    }

    // MARK: - hidutil fallback

    private static let srcFieldRegex = try! NSRegularExpression(
        pattern: "HIDKeyboardModifierMappingSrc\\s*=\\s*(0[xX][0-9a-fA-F]+|[0-9]+)"
    )
    private static let dstFieldRegex = try! NSRegularExpression(
        pattern: "HIDKeyboardModifierMappingDst\\s*=\\s*(0[xX][0-9a-fA-F]+|[0-9]+)"
    )

    private static func writeViaHIDUtil(_ mappings: [Mapping]) -> Bool {
        let json = "{\"UserKeyMapping\":[\(mappings.map(\.json).joined(separator: ","))]}"
        return runHIDUtil(["property", "--set", json]) != nil
    }

    private static func currentMappingsViaHIDUtil() -> [Mapping]? {
        guard let output = runHIDUtil(["property", "--get", "UserKeyMapping"]) else { return nil }
        // hidutil prints a CoreFoundation description: one brace-delimited dictionary
        // per mapping (often repeated per HID service), values either decimal or hex.
        var seen = Set<Mapping>()
        var result: [Mapping] = []
        for chunk in output.components(separatedBy: "}") {
            guard let src = parseField(using: srcFieldRegex, in: chunk),
                  let dst = parseField(using: dstFieldRegex, in: chunk)
            else { continue }
            let mapping = Mapping(src: src, dst: dst)
            if seen.insert(mapping).inserted {
                result.append(mapping)
            }
        }
        return result
    }

    private static func parseField(using regex: NSRegularExpression, in text: String) -> UInt64? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: text)
        else { return nil }
        let raw = text[valueRange]
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
            return UInt64(raw.dropFirst(2), radix: 16)
        }
        return UInt64(raw)
    }

    private static func runHIDUtil(_ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            log.error("cannot run hidutil: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
