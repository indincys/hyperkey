import Foundation
import IOKit
import IOKit.hid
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
///   * **Value callbacks** — every press and release of Caps Lock (or a real F19), as it
///     happens. This is what starts and ends holds once `HardwareTriggerTrust` is earned.
///   * **Polling** (`polledDown`) — the element's current value, read on demand. Kept as
///     a cross-check for the watchdog: a release whose callback was somehow missed still
///     reads as "up" here.
///
/// Confined to the queue it was created with — `HyperTap.queue` — which is also where
/// IOKit delivers every callback.
final class PhysicalTriggerMonitor {
    /// Caps Lock (0x39) as it is before the remap, and a genuine F19 key (0x6E) should a
    /// keyboard actually have one.
    static let triggerUsages: Set<UInt32> = [0x39, 0x6E]
    private static let keyboardUsagePage: UInt32 = 0x07

    private struct Press: Hashable {
        let device: UInt64
        let usage: UInt32
    }

    private struct Device {
        let handle: IOHIDDevice
        let name: String
        let triggerElements: [IOHIDElement]
    }

    private let queue: DispatchQueue
    private let log = Logger(subsystem: Hyper.subsystem, category: "hid.trigger")
    private var manager: IOHIDManager?
    private var devices: [UInt64: Device] = [:]
    private var pressed: Set<Press> = []

    /// Whether the keyboards are open for listening. False without Input Monitoring
    /// permission, in which case every caller falls back to the event stream alone.
    private(set) var isRunning = false

    /// Called on the queue whenever "a trigger key is physically down" flips.
    var onChange: ((Bool) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Whether any keyboard currently reports a trigger key down, per the callbacks.
    var isDown: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return !pressed.isEmpty
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard manager == nil else { return }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey as String: 1,  // Generic Desktop
            kIOHIDDeviceUsageKey as String: 6,      // Keyboard
        ] as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<PhysicalTriggerMonitor>.fromOpaque(context).takeUnretainedValue()
                .deviceAdded(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<PhysicalTriggerMonitor>.fromOpaque(context).takeUnretainedValue()
                .deviceRemoved(device)
        }, context)
        // No input-value matching on purpose. Keyboards that report keys as an array
        // deliver Caps Lock through elements a usage filter may not match, and a filter
        // that silently matched nothing would look exactly like "Caps Lock never pressed".
        // Filtering in `valueArrived` costs one cheap callback per keystroke.
        IOHIDManagerRegisterInputValueCallback(manager, { context, _, _, value in
            guard let context else { return }
            Unmanaged<PhysicalTriggerMonitor>.fromOpaque(context).takeUnretainedValue()
                .valueArrived(value)
        }, context)

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            log.error("""
                cannot listen to keyboards (IOHIDManagerOpen \(result)); Input Monitoring \
                permission is probably missing — the hyper key falls back to the event stream
                """)
            return
        }
        IOHIDManagerSetDispatchQueue(manager, queue)
        IOHIDManagerActivate(manager)
        self.manager = manager
        isRunning = true
        log.notice("listening to keyboards for the physical hyper key")
    }

    // MARK: - Callbacks

    private func deviceAdded(_ device: IOHIDDevice) {
        dispatchPrecondition(condition: .onQueue(queue))
        let id = Self.registryID(of: device)
        let elements = (IOHIDDeviceCopyMatchingElements(
            device,
            [kIOHIDElementUsagePageKey as String: Self.keyboardUsagePage] as CFDictionary,
            IOOptionBits(kIOHIDOptionsTypeNone)
        ) as? [IOHIDElement] ?? []).filter {
            Self.triggerUsages.contains(IOHIDElementGetUsage($0))
        }
        let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "?"
        devices[id] = Device(handle: device, name: name, triggerElements: elements)
        log.info("keyboard attached: \(name, privacy: .public), \(elements.count) trigger element(s)")
    }

    /// Unplugging a keyboard — or a Bluetooth one dropping out — mid-press sends no
    /// release. Whatever that device had down is up now, by definition.
    private func deviceRemoved(_ device: IOHIDDevice) {
        dispatchPrecondition(condition: .onQueue(queue))
        let id = Self.registryID(of: device)
        let name = devices.removeValue(forKey: id)?.name ?? "?"
        let wasDown = !pressed.isEmpty
        pressed = pressed.filter { $0.device != id }
        log.info("keyboard detached: \(name, privacy: .public)")
        if wasDown, pressed.isEmpty {
            log.notice("a keyboard holding the hyper key went away; treating it as released")
            onChange?(false)
        }
    }

    private func valueArrived(_ value: IOHIDValue) {
        dispatchPrecondition(condition: .onQueue(queue))
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == Self.keyboardUsagePage else { return }
        let usage = IOHIDElementGetUsage(element)
        guard Self.triggerUsages.contains(usage) else { return }

        let press = Press(device: Self.registryID(of: IOHIDElementGetDevice(element)), usage: usage)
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

    private static func integerValue(device: IOHIDDevice, element: IOHIDElement) -> CFIndex? {
        let pointer = UnsafeMutablePointer<Unmanaged<IOHIDValue>>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard IOHIDDeviceGetValue(device, element, pointer) == kIOReturnSuccess else { return nil }
        return IOHIDValueGetIntegerValue(pointer.pointee.takeUnretainedValue())
    }

    private static func registryID(of device: IOHIDDevice) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id)
        return id
    }
}
