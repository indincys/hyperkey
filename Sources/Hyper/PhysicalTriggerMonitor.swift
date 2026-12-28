import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import os

/// Caps Lock as the keyboard itself reports it: below the `hidutil` remap, below every
/// event tap, and without the 100–150ms delay macOS puts on the Caps Lock key event.
///
/// **Why this is the source of truth for the hyper key.** The event tap sees a filtered
/// stream. Secure input hides key events from it outright; another active tap at the HID
/// level — on this machine, 微信输入法's — sits in front of it and decides what it gets to
/// see; the system switches it off when it is slow. A trigger key-up that goes missing in
/// any of those leaves Hyper believing Caps Lock is held, and every keystroke after it is
/// turned into ⌘⌃⌥⇧+key. The keyboard's own reports go to every reader independently
/// and in order, so a release seen here is a release, whatever happened to the event.
///
/// This is the one idea worth taking from Karabiner-Elements, which drives its whole
/// state machine from raw reports for the same reason. Karabiner goes further — it seizes
/// the device from a root daemon and replays everything through a virtual keyboard — which
/// a user-level app cannot do; listening is the part that is available.
///
/// Two channels, used for different things:
///
///   * **Value callbacks** — registered per keyboard with input-value matching scoped to
///     Caps Lock (0x39) and F19 (0x6E) whenever the device exposes those elements, so
///     ordinary typing, media keys, rollover slots, and LED changes never wake
///     `HyperTap.queue`. Exotic keyboards without discrete trigger elements fall back to
///     the full keyboard usage page (0x07), and `widenFilteringIfNeeded()` can widen any
///     narrowly filtered device once if expected hardware reports ever go missing.
///   * **Polling** (`polledDown`) — the element's current value, read on demand. Kept as
///     a cross-check for the watchdog: a release whose callback was somehow missed still
///     reads as "up" here.
///
/// Confined to the queue it was created with — `HyperTap.queue` — which is also where
/// IOKit delivers every callback.
final class PhysicalTriggerMonitor {
    private static let capsLockUsage: UInt32 = 0x39
    private static let f19Usage: UInt32 = 0x6E

    /// Caps Lock (0x39) as it is before the remap, and a genuine F19 key (0x6E) should a
    /// keyboard actually have one.
    static let triggerUsages: Set<UInt32> = [capsLockUsage, f19Usage]
    private static let keyboardUsagePage: UInt32 = 0x07

    private static let triggerMatching: [[String: UInt32]] = [
        [
            kIOHIDElementUsagePageKey: keyboardUsagePage,
            kIOHIDElementUsageKey: capsLockUsage,
        ],
        [
            kIOHIDElementUsagePageKey: keyboardUsagePage,
            kIOHIDElementUsageKey: f19Usage,
        ],
    ]
    private static let keyboardPageMatching: [String: UInt32] = [
        kIOHIDElementUsagePageKey: keyboardUsagePage,
    ]

    private final class WeakBox {
        weak var monitor: PhysicalTriggerMonitor?
        init(_ monitor: PhysicalTriggerMonitor) { self.monitor = monitor }
    }

    private static let inputValueCallback: IOHIDValueCallback = { context, _, _, value in
        guard let context else { return }
        Unmanaged<WeakBox>.fromOpaque(context).takeUnretainedValue()
            .monitor?.valueArrived(value)
    }

    private struct Press: Hashable {
        let device: UInt64
        let usage: UInt32
    }

    private struct Device {
        /// The original handle handed to `deviceAdded` / `deviceRemoved` by `IOHIDManager`.
        let managerHandle: IOHIDDevice
        /// The active, open `IOHIDDevice` receiving input value callbacks and polls.
        /// Identical to `managerHandle` unless `widenFilteringIfNeeded()` recreated it.
        let handle: IOHIDDevice
        let name: String
        let triggerElements: [IOHIDElement]
        let narrowlyFiltered: Bool
    }

    private let queue: DispatchQueue
    private let log = Logger(subsystem: Hyper.subsystem, category: "hid.trigger")
    private var manager: IOHIDManager?
    private var devices: [UInt64: Device] = [:]
    /// Cached `ObjectIdentifier(activeHandle) -> registryID` so `valueArrived` never pays
    /// an `IORegistryEntryGetRegistryEntryID` IPC per trigger press/release, and stale
    /// callbacks from cancelled handles are ignored immediately.
    private var deviceIDs: [ObjectIdentifier: UInt64] = [:]
    private var pressed: Set<Press> = []
    private var filteringWidened = false

    /// Whether the keyboards are open for listening. False without Input Monitoring
    /// permission, in which case every caller falls back to the event stream alone.
    private(set) var isRunning = false

    /// Called on the queue whenever "a trigger key is physically down" flips.
    var onChange: ((Bool) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    deinit {
        for device in devices.values {
            IOHIDDeviceCancel(device.handle)
        }
        if let manager {
            IOHIDManagerCancel(manager)
        }
    }

    /// Whether any keyboard currently reports a trigger key down, per the callbacks.
    var isDown: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return !pressed.isEmpty
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard manager == nil else { return }

        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        guard access == kIOHIDAccessTypeGranted else {
            log.error("""
                cannot listen to keyboards (Input Monitoring permission \
                \(access == kIOHIDAccessTypeDenied ? "denied" : "unknown", privacy: .public)) — \
                the hyper key falls back to the event stream
                """)
            return
        }

        // `independentDevices` keeps the manager from opening or activating devices
        // behind our back, so `deviceAdded` can inspect each keyboard's elements, set
        // per-device input-value matching, and register its callback *before* calling
        // `IOHIDDeviceActivate` (IOKit asserts if either is called after activation).
        let manager = IOHIDManagerCreate(
            kCFAllocatorDefault,
            IOHIDManagerOptions.independentDevices.rawValue
        )
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: 1,  // Generic Desktop
            kIOHIDDeviceUsageKey: 6,      // Keyboard
        ] as CFDictionary)

        let box = Unmanaged.passRetained(WeakBox(self))
        let raw = box.toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<WeakBox>.fromOpaque(context).takeUnretainedValue()
                .monitor?.deviceAdded(device)
        }, raw)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<WeakBox>.fromOpaque(context).takeUnretainedValue()
                .monitor?.deviceRemoved(device)
        }, raw)

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            box.release()
            log.error("""
                cannot listen to keyboards (IOHIDManagerOpen \(result)); Input Monitoring \
                permission is probably missing — the hyper key falls back to the event stream
                """)
            return
        }
        IOHIDManagerSetDispatchQueue(manager, queue)
        IOHIDManagerSetCancelHandler(manager) {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            Unmanaged<WeakBox>.fromOpaque(raw).release()
        }
        self.manager = manager
        isRunning = true
        IOHIDManagerActivate(manager)
        log.notice("listening to keyboards for the physical hyper key")
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let manager else { return }
        self.manager = nil
        isRunning = false
        for device in devices.values {
            IOHIDDeviceCancel(device.handle)
        }
        devices.removeAll()
        deviceIDs.removeAll()
        pressed.removeAll()
        IOHIDManagerCancel(manager)
    }

    /// Widens any trigger-only filtered keyboards to the full keyboard usage page (0x07)
    /// once. Called if expected hardware reports go missing while listening, guaranteeing
    /// compatibility with keyboards whose Caps Lock reports arrive on an unexpected element.
    func widenFilteringIfNeeded() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRunning, !filteringWidened else { return }
        filteringWidened = true

        var widenedCount = 0
        for (id, entry) in devices where entry.narrowlyFiltered {
            let service = IOHIDDeviceGetService(entry.handle)
            guard service != 0,
                  let fresh = IOHIDDeviceCreate(kCFAllocatorDefault, service)
            else { continue }

            let openResult = IOHIDDeviceOpen(fresh, IOOptionBits(kIOHIDOptionsTypeNone))
            guard openResult == kIOReturnSuccess else {
                log.warning("could not reopen \(entry.name, privacy: .public) to widen HID filter (\(openResult))")
                continue
            }

            let elements = Self.triggerElements(for: fresh)
            configureAndActivate(fresh, narrowFilter: false)

            deviceIDs.removeValue(forKey: ObjectIdentifier(entry.handle))
            deviceIDs[ObjectIdentifier(fresh)] = id
            devices[id] = Device(
                managerHandle: entry.managerHandle,
                handle: fresh,
                name: entry.name,
                triggerElements: elements,
                narrowlyFiltered: false
            )
            IOHIDDeviceCancel(entry.handle)
            widenedCount += 1
        }

        if widenedCount > 0 {
            log.notice("widened HID input filter to full keyboard usage page for \(widenedCount) keyboard(s)")
        }
    }

    // MARK: - Callbacks

    private func deviceAdded(_ device: IOHIDDevice) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRunning else { return }

        let id = Self.registryID(of: device)
        if let existing = devices[id],
           existing.managerHandle === device || existing.handle === device {
            return
        }

        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "?"
        guard openResult == kIOReturnSuccess else {
            log.warning("cannot open keyboard \(name, privacy: .public) (IOHIDDeviceOpen \(openResult))")
            if openResult == kIOReturnNotPermitted, devices.isEmpty {
                log.error("Input Monitoring not permitted for keyboard HID device; stopping monitor so start() can retry")
                stop()
            }
            return
        }

        if let existing = devices.removeValue(forKey: id) {
            deviceIDs.removeValue(forKey: ObjectIdentifier(existing.handle))
            IOHIDDeviceCancel(existing.handle)
        }

        let elements = Self.triggerElements(for: device)
        let narrow = !filteringWidened && !elements.isEmpty
        configureAndActivate(device, narrowFilter: narrow)

        devices[id] = Device(
            managerHandle: device,
            handle: device,
            name: name,
            triggerElements: elements,
            narrowlyFiltered: narrow
        )
        deviceIDs[ObjectIdentifier(device)] = id
        log.info("""
            keyboard attached: \(name, privacy: .public), \(elements.count) trigger element(s), \
            filter=\(narrow ? "trigger-only" : "keyboard-page", privacy: .public)
            """)
    }

    /// Unplugging a keyboard — or a Bluetooth one dropping out — mid-press sends no
    /// release. Whatever that device had down is up now, by definition.
    private func deviceRemoved(_ device: IOHIDDevice) {
        dispatchPrecondition(condition: .onQueue(queue))
        let id = deviceIDs.removeValue(forKey: ObjectIdentifier(device))
            ?? devices.first(where: { $0.value.managerHandle === device })?.key
            ?? Self.registryID(of: device)
        let removed = devices.removeValue(forKey: id)
        if let removed {
            deviceIDs.removeValue(forKey: ObjectIdentifier(removed.handle))
            IOHIDDeviceCancel(removed.handle)
        }
        let name = removed?.name ?? "?"
        let wasDown = !pressed.isEmpty
        pressed = pressed.filter { $0.device != id }
        log.info("keyboard detached: \(name, privacy: .public)")
        if wasDown, pressed.isEmpty {
            log.notice("a keyboard holding the hyper key went away; treating it as released")
            onChange?(false)
        }
    }

    private func configureAndActivate(_ device: IOHIDDevice, narrowFilter: Bool) {
        if narrowFilter {
            IOHIDDeviceSetInputValueMatchingMultiple(device, Self.triggerMatching as CFArray)
        } else {
            IOHIDDeviceSetInputValueMatching(device, Self.keyboardPageMatching as CFDictionary)
        }
        let raw = Unmanaged.passRetained(WeakBox(self)).toOpaque()
        IOHIDDeviceRegisterInputValueCallback(device, Self.inputValueCallback, raw)
        IOHIDDeviceSetDispatchQueue(device, queue)
        IOHIDDeviceSetCancelHandler(device) {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            Unmanaged<WeakBox>.fromOpaque(raw).release()
        }
        IOHIDDeviceActivate(device)
    }

    private func valueArrived(_ value: IOHIDValue) {
        dispatchPrecondition(condition: .onQueue(queue))
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == Self.keyboardUsagePage else { return }
        let usage = IOHIDElementGetUsage(element)
        guard usage == Self.capsLockUsage || usage == Self.f19Usage else { return }

        let device = IOHIDElementGetDevice(element)
        guard let deviceID = deviceIDs[ObjectIdentifier(device)] else { return }

        let press = Press(device: deviceID, usage: usage)
        let wasDown = !pressed.isEmpty
        if IOHIDValueGetIntegerValue(value) != 0 {
            pressed.insert(press)
        } else {
            pressed.remove(press)
        }
        let isDown = !pressed.isEmpty
        if isDown != wasDown { onChange?(isDown) }
    }

    // MARK: - Polling

    /// `true`/`false` when at least one keyboard exposes a readable trigger element;
    /// `nil` when none does and the caller must not pretend the key is up.
    var polledDown: Bool? {
        dispatchPrecondition(condition: .onQueue(queue))
        var readAny = false
        for device in devices.values {
            for element in device.triggerElements {
                guard let value = Self.integerValue(device: device.handle, element: element)
                else { continue }
                readAny = true
                if value != 0 { return true }
            }
        }
        return readAny ? false : nil
    }

    /// The poll, asked only of the keyboards the callbacks say are holding the trigger.
    ///
    /// Polling every keyboard would let the built-in one — readable, and reading 0 —
    /// overrule a Caps Lock genuinely held on an external keyboard whose element cannot be
    /// polled. Only the devices actually involved get a say; `nil` if none can answer.
    var pressedDevicesPolledDown: Bool? {
        dispatchPrecondition(condition: .onQueue(queue))
        var readAny = false
        for press in pressed {
            guard let device = devices[press.device] else { continue }
            for element in device.triggerElements where IOHIDElementGetUsage(element) == press.usage {
                guard let value = Self.integerValue(device: device.handle, element: element)
                else { continue }
                readAny = true
                if value != 0 { return true }
            }
        }
        return readAny ? false : nil
    }

    /// Drops presses whose device now polls as up — a release callback that never came.
    ///
    /// Without this, one missed release leaves `isDown` true until the next full press
    /// cycle, and the next press produces no "down" transition at all. Silent: the caller
    /// is already dealing with the hold.
    func resyncFromPoll() {
        dispatchPrecondition(condition: .onQueue(queue))
        let stale = pressed.filter { press in
            guard let device = devices[press.device] else { return true }
            let values = device.triggerElements
                .filter { IOHIDElementGetUsage($0) == press.usage }
                .compactMap { Self.integerValue(device: device.handle, element: $0) }
            return !values.isEmpty && values.allSatisfy { $0 == 0 }
        }
        guard !stale.isEmpty else { return }
        pressed.subtract(stale)
        log.notice("dropped \(stale.count) trigger press(es) whose release callback never arrived")
    }

    /// Every device and what it says right now — for the log line written when a hold
    /// has to be ended abnormally, never for a decision.
    var report: String {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRunning else { return "not listening" }
        let devicesText = devices.values.map { device -> String in
            let values = device.triggerElements.map { element -> String in
                let usage = String(IOHIDElementGetUsage(element), radix: 16)
                let value = Self.integerValue(device: device.handle, element: element)
                    .map(String.init) ?? "unreadable"
                return "0x\(usage)=\(value)"
            }.joined(separator: " ")
            return "\(device.name)[\(values)]"
        }.joined(separator: ", ")
        return "callbackDown=\(!pressed.isEmpty) \(devicesText)"
    }

    // MARK: - Helpers

    private static func triggerElements(for device: IOHIDDevice) -> [IOHIDElement] {
        (IOHIDDeviceCopyMatchingElements(
            device,
            keyboardPageMatching as CFDictionary,
            IOOptionBits(kIOHIDOptionsTypeNone)
        ) as? [IOHIDElement] ?? []).filter {
            let usage = IOHIDElementGetUsage($0)
            return usage == capsLockUsage || usage == f19Usage
        }
    }

    private static func integerValue(device: IOHIDDevice, element: IOHIDElement) -> CFIndex? {
        withUnsafeTemporaryAllocation(of: Unmanaged<IOHIDValue>.self, capacity: 1) { buffer in
            guard let baseAddress = buffer.baseAddress,
                  IOHIDDeviceGetValue(device, element, baseAddress) == kIOReturnSuccess
            else { return nil }
            return IOHIDValueGetIntegerValue(baseAddress.pointee.takeUnretainedValue())
        }
    }

    private static func registryID(of device: IOHIDDevice) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id)
        return id
    }
}
