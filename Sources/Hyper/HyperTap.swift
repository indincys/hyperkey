import Carbon.HIToolbox
import Cocoa
import os

/// The event tap: turns F19 (the remapped Caps Lock) into a real Hyper modifier,
/// and intercepts bound Hyper+key combinations to launch applications.
///
/// Two behaviours have to coexist:
///
///   * Keys listed in the config are swallowed and turned into a launch. The
///     downstream application never sees them, so nothing else can react.
///   * Every other key passes through — with ⌘⌃⌥⇧ merged into its flags and the
///     modifiers additionally posted as real `flagsChanged` events, when
///     `Config.hyperSendsModifiers` is on. That is what makes Hyper+K work in other
///     applications, not just in this one. With it off, those keys pass untouched.
///
/// ## Where the truth comes from
///
/// Whether Caps Lock is held is decided by the keyboard's own reports
/// (`PhysicalTriggerMonitor`), not by the F19 events. The event stream this tap sees is
/// filtered — secure input hides key events from it, another HID-level tap sits in front
/// of it, the system switches it off when it is slow — and a single lost F19 key-up used
/// to leave Hyper holding ⌘⌃⌥⇧ over every keystroke that followed. The hardware's reports
/// are independent of all of that. The F19 events still arrive, late, and are matched to
/// the presses they echo (`TriggerEchoLedger`). Until the hardware has proved it sees
/// the trigger (`HardwareTriggerTrust`), and for triggers it cannot see, holds run on the
/// event stream with the older safety nets.
///
/// ## Threading
///
/// Every piece of state lives on `queue`, and the tap's run loop source is on a thread of
/// its own. The tap is synchronous for the *whole machine*: until its callback returns, no
/// key reaches any application. It used to share the main thread with the settings
/// window, the clipboard panel and the launcher's accessibility calls, so any of them
/// being slow was felt as the entire keyboard stalling. Nothing on `queue` waits for the
/// main thread; everything that needs main hops there asynchronously.
///
/// The dangerous failure mode is a stuck modifier: if the trigger key-up is ever missed,
/// four modifiers stay latched and the machine becomes unusable. Every exit path —
/// hardware release, tap timeout, disable, sleep, quit — funnels through
/// `releaseHyper`/`resetStateOnQueue`.
final class HyperTap {
    static let shared = HyperTap()

    private let log = Logger(subsystem: Hyper.subsystem, category: "tap")

    private static let queueKey = DispatchSpecificKey<UInt8>()

    /// The one serial context every bit of hyper state is confined to. The tap callback,
    /// the hardware monitor's callbacks and every timer below all run here.
    let queue: DispatchQueue = {
        let q = DispatchQueue(label: "\(Hyper.subsystem).tap", qos: .userInteractive)
        q.setSpecific(key: queueKey, value: 1)
        return q
    }()

    /// Tags events we post ourselves so the tap ignores them instead of recursing.
    /// Shared with the clipboard paster, which synthesizes ⌘V and ⌘C.
    private let magic: Int64 = Hyper.syntheticEventMarker
    private let hyperMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    /// Real keyboard events always carry this bit; synthesized ones should too.
    private let nonCoalesced = CGEventFlags(rawValue: 0x100)
    private let ownPID = Int64(getpid())

    /// The order the four modifiers are pressed in — and, reversed, released in.
    ///
    /// Not arbitrary. Two of them must never be seen on their own by anything downstream:
    ///
    ///   * **Shift** — a lone shift press-and-release is precisely what Chinese input
    ///     methods (微信输入法, 搜狗, 系统拼音 …) watch for to toggle 中/英. Holding hyper
    ///     without typing anything — a bare tap, or hyper+a key we swallow — would
    ///     otherwise emit exactly that pattern and flip the user's input method.
    ///     So Shift goes down *after* another modifier and comes up *before* one:
    ///     every shift event carries company in its flags, and other events always sit
    ///     between its down and its up.
    ///   * **Command** — a moment where Command is the only modifier down makes some
    ///     apps flash their menu-bar hints. It goes down last and comes up first.
    ///
    /// That leaves Option outermost, held alone for the instant at each end. Nothing on
    /// macOS reads a lone Option press, which is why it draws that straw.
    ///
    /// Precomputed as `(key, flag)` pairs in press order (`⌥ → ⌃ → ⇧ → ⌘`) and exact
    /// reverse release order (`⌘ → ⇧ → ⌃ → ⌥`) so `postModifierTransition` allocates
    /// zero arrays and performs zero dictionary lookups.
    private static let modifierPressOrder: [(key: CGKeyCode, flag: CGEventFlags)] = [
        (Keys.option, .maskAlternate),
        (Keys.control, .maskControl),
        (Keys.shift, .maskShift),
        (Keys.command, .maskCommand),
    ]
    private static let modifierReleaseOrder: [(key: CGKeyCode, flag: CGEventFlags)] = [
        (Keys.command, .maskCommand),
        (Keys.shift, .maskShift),
        (Keys.control, .maskControl),
        (Keys.option, .maskAlternate),
    ]

    // MARK: Tap plumbing — managed from the main thread

    /// The live tap port, readable from any thread (`isHealthy` is asked on main, the
    /// re-enable happens in the callback).
    private let tapPort = Locked<CFMachPort?>(nil)
    /// Lightweight presence flag updated whenever `tapPort` is installed or torn down,
    /// so callers like `AppDelegate`'s app-switch observer can check whether a tap exists
    /// without a `CGEvent.tapIsEnabled` WindowServer IPC on every switch.
    private let tapPortPresent = Locked(false)
    private var tapThread: TapThread?
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    /// Whether a tap port currently exists (fast lock read, no WindowServer IPC).
    var hasTapPort: Bool { tapPortPresent.current }

    /// Is the tap there *and* still enabled?
    ///
    /// This is deliberately the only state anything outside this file can ask about.
    /// A tap disabled by the system is still an object, and every caller that branched
    /// on "does a tap exist" concluded "running fine" about a tap delivering nothing.
    ///
    /// macOS disables a tap whose callback overran, and the disable notification can be
    /// missed. A tap that exists but is disabled delivers nothing at all — which is the
    /// "Hyper silently stopped working" report.
    var isHealthy: Bool {
        guard let tap = tapPort.current else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// Bounded backoff for rebuilding a tap that refuses to re-enable in place.
    /// Main-thread-only, like `start`/`stop`.
    private var tapRecoveryAttempts = 0
    private let tapRecoveryDelays: [TimeInterval] = [0.2, 0.5, 1.0]
    private var tapRebuildScheduled = false

    // MARK: Configuration

    /// Slim hot-path mirror of the fields `HyperTap` actually reads on `queue`.
    /// Avoids acquiring `configStore` and retaining/releasing the full `Config` graph
    /// (profiles, clipboard settings, binding names) on every keystroke.
    private struct TapConfig {
        var enabled: Bool
        var debug: Bool
        var bindings: [CGKeyCode: LaunchTarget]
        var hyperSendsModifiers: Bool
        var repeatPress: RepeatPress
        var tapAction: TapAction
        var tapThresholdMs: Int
        var tapActionHoldMs: Int

        init(_ config: Config) {
            self.enabled = config.enabled
            self.debug = config.debug
            self.bindings = config.bindings
            self.hyperSendsModifiers = config.hyperSendsModifiers
            self.repeatPress = config.repeatPress
            self.tapAction = config.tapAction
            self.tapThresholdMs = config.tapThresholdMs
            self.tapActionHoldMs = config.tapActionHoldMs
        }
    }

    /// Written by the settings UI on main, read synchronously by main-thread callers.
    private let configStore = Locked(Config())
    /// Queue-confined hot-path configuration. Synchronized on every `config` write.
    private var tapConfig = TapConfig(Config())

    var config: Config {
        get { configStore.current }
        set {
            configStore.set(newValue)
            let snapshot = TapConfig(newValue)
            if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
                tapConfig = snapshot
            } else {
                queue.sync { tapConfig = snapshot }
            }
        }
    }

    // MARK: Hardware truth — queue-confined

    private lazy var monitor: PhysicalTriggerMonitor = {
        let monitor = PhysicalTriggerMonitor(queue: queue)
        monitor.onChange = { [weak self] down in self?.physicalTriggerChanged(down: down) }
        return monitor
    }()
    private var echoes = TriggerEchoLedger()
    private var trust = HardwareTriggerTrust()
    /// Counts unreported F19 presses while `monitor.isRunning` and `!trust.isTrusted`, so
    /// even a keyboard that never earned initial trust widens its HID filter after
    /// `HardwareTriggerTrust.missesToWithdraw` misses.
    private var untrustedHardwareMisses = 0
    /// The source PID hardware events carry. 0 is what macOS uses; re-learnt from a
    /// trigger event the hardware vouched for — see `SyntheticInputPolicy.isForeign`.
    private var hardwarePID: Int64 = 0

    // MARK: Hold state — queue-confined

    private enum HoldSource {
        /// Started by the keyboard's own report of Caps Lock going down.
        case hardware
        /// Started by an F19 event: the hardware has not earned trust yet, or this
        /// trigger came from something the hardware cannot see.
        case event
    }

    private var hyperDown = false
    private var holdSource = HoldSource.event
    /// Whether the hardware saw this hold's press, so that its report of the release is
    /// what ends it. True for every hardware hold, and for an event hold whose echo the
    /// hardware had reported first.
    private var holdEndsOnHardwareRelease = false
    /// Whether ⌘⌃⌥⇧ have actually been pressed for the current hold — see
    /// `armModifierInjection`. A short tap never gets this far.
    private var modifiersInjected = false
    private var usedDuringHold = false
    private var hyperDownAt: CFAbsoluteTime = 0
    private var swallowedKeys: Set<CGKeyCode> = {
        var set = Set<CGKeyCode>()
        set.reserveCapacity(8)
        return set
    }()
    /// Ordinary keys currently held, and when each went down. Kept so that a key which
    /// beat the hyper key to the wire can still be recognised — see `adoptRacingChord`.
    private var heldKeys: [CGKeyCode: CFAbsoluteTime] = {
        var dict = [CGKeyCode: CFAbsoluteTime]()
        dict.reserveCapacity(8)
        return dict
    }()
    /// The current hold was adopted ahead of its trigger key-down, which has not arrived
    /// yet. See `HyperHoldWatchdogPolicy.pendingTriggerGrace`.
    private var awaitingTriggerEvent = false
    /// `CGEventSource.keyState(F19)` has been caught reporting a key nobody is holding.
    /// Deliberately not cleared by `resetState`: the stale reading lives in the window
    /// server, not here, and outlasts anything we reset.
    private var eventStateDistrusted = false
    /// Early adoption is off until the trigger key is next seen for real. Set by every
    /// abnormal end of a hold — see `HyperHoldWatchdogPolicy.shouldAdoptPendingHold`.
    private var adoptionSuspended = false
    /// Whether secure event input was already on when the current hold began. See
    /// `HyperHoldWatchdogPolicy.secureInputInterrupted`.
    private var secureInputAtPress = false
    private var holdWatchdog: DispatchSourceTimer?
    private var injectWorkItem: DispatchWorkItem?
    private var afterRelease: [() -> Void] = []

    /// What the user is physically holding, as flags — the base every synthesized
    /// sequence is built on top of.
    ///
    /// Copied from each real event's own flags rather than inferred by flipping the
    /// previous state: events *are* missed, and a single miss would invert a modifier
    /// permanently and union it into everything we post. The flags on a real event are
    /// the system's own answer to the same question, so every event re-syncs us. Storing
    /// flags rather than key codes matters too: left and right share one flag bit.
    private var realFlags: CGEventFlags = []

    // MARK: - Lifecycle (main thread)

    @discardableResult
    func start() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if tapPort.current != nil {
            if isHealthy { return true }
            // Re-enabling in place has already been tried by the time anything calls
            // start() again; a tap that is still disabled has to be thrown away.
            log.warning("existing event tap is disabled; rebuilding it")
            stop()
        }

        // Listening to the keyboards is independent of the tap and outlives rebuilds.
        queue.sync { monitor.start() }

        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<HyperTap>.fromOpaque(refcon).takeUnretainedValue()
                return tap.queue.sync { tap.handle(type: type, event: event) }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log.error("CGEvent.tapCreate failed — accessibility permission is probably missing")
            return false
        }

        tapPort.set(tap)
        tapPortPresent.set(true)
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)!
        let thread = TapThread(source: source)
        thread.startAndWait()
        tapThread = thread
        CGEvent.tapEnable(tap: tap, enable: true)
        tapRecoveryAttempts = 0
        log.info("event tap started on its own thread, enabled=\(CGEvent.tapIsEnabled(tap: tap))")
        return true
    }

    /// Rebuilds the tap after a re-enable that did not take, with a bounded backoff.
    ///
    /// Never from inside the tap callback: tearing down the mach port the callback is
    /// running on is a good way to crash. Bounded, because a tap that cannot be re-enabled
    /// three times running is a permission or system problem.
    private func scheduleTapRebuild() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !tapRebuildScheduled else { return }
        guard tapRecoveryAttempts < tapRecoveryDelays.count else {
            log.error("""
                event tap could not be re-enabled after \(self.tapRecoveryDelays.count) \
                rebuild attempts; leaving it to the next permission or wake event
                """)
            return
        }
        let delay = tapRecoveryDelays[tapRecoveryAttempts]
        tapRecoveryAttempts += 1
        tapRebuildScheduled = true
        log.warning("event tap still disabled; rebuilding in \(delay)s (attempt \(self.tapRecoveryAttempts))")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.tapRebuildScheduled = false
            let attempt = self.tapRecoveryAttempts
            self.stop()
            _ = self.start()
            if self.isHealthy {
                self.log.info("event tap rebuilt successfully on attempt \(attempt)")
            } else {
                self.tapRecoveryAttempts = attempt
                self.scheduleTapRebuild()
            }
        }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        // Synchronously, peek teardown included: `stop()` is what `applicationWillTerminate`
        // calls, and anything left queued there is never run — the process exits first,
        // leaving modifiers latched or the peeked application in front.
        resetState(synchronously: true)
        if let tap = tapPort.current {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tapThread?.stopRunLoop()
        tapThread = nil
        tapPort.set(nil)
        tapPortPresent.set(false)
        log.info("event tap stopped")
    }

    /// Drops any latched hyper modifiers. Safe to call at any time, from main.
    ///
    /// `synchronously` controls only the peek teardown: normally it is a hop to main
    /// later, but on the way out there is no later to hop to.
    func resetState(synchronously: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        queue.sync { resetStateOnQueue(peekTeardown: !synchronously) }
        if synchronously { AppLauncher.shared.endActivePeek() }
    }

    private func resetStateOnQueue(peekTeardown: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        cancelHoldWatchdog()
        injectWorkItem?.cancel()
        injectWorkItem = nil
        hyperDown = false
        awaitingTriggerEvent = false
        holdEndsOnHardwareRelease = false
        if modifiersInjected {
            modifiersInjected = false
            // State is already suspect here, so clear outright rather than trying to
            // restore: a dropped modifier is recoverable, a stuck one is not.
            postModifierTransition(pressing: false, base: [], mask: hyperMask)
        }
        realFlags = []
        swallowedKeys.removeAll(keepingCapacity: true)
        heldKeys.removeAll(keepingCapacity: true)
        usedDuringHold = false
        // Echoes in flight are deliberately kept: a press this reset forgot is still
        // marked handled, so its late F19 does not open a new hold — and clearing them
        // would count those echoes as presses the hardware missed.
        monitor.resyncFromPoll()
        finishTapActionInFlight()
        if peekTeardown, tapConfig.repeatPress == .peek || AppLauncher.shared.isPeekActiveSnapshot {
            DispatchQueue.main.async { AppLauncher.shared.endActivePeek() }
        }
        // Anything queued behind the hyper release still has to run: the modifiers are
        // gone either way, and dropping it would strand a paste the user asked for.
        drainAfterRelease()
    }

    // MARK: - Event handling

    /// Every field of a `flagsChanged` event that a downstream matcher could possibly be
    /// reading. Used to diff a real hardware chord against the one we synthesize.
    private func dump(_ event: CGEvent, key: CGKeyCode, synthetic: Bool) -> String {
        let fields: [(String, CGEventField)] = [
            ("kbdType", .keyboardEventKeyboardType),
            ("autorep", .keyboardEventAutorepeat),
            ("srcPID", .eventSourceUnixProcessID),
            ("srcState", .eventSourceStateID),
            ("srcUser", .eventSourceUserData),
            ("srcUID", .eventSourceUserID),
            ("srcGID", .eventSourceGroupID),
        ]
        let rest = fields
            .map { "\($0.0)=\(event.getIntegerValueField($0.1))" }
            .joined(separator: " ")
        return "flagsChanged keycode=\(key) flags=\(String(event.flags.rawValue, radix: 16)) "
            + "\(rest) synthetic=\(synthetic)"
    }

    // MARK: - Routing

    /// What the tap does with one event, before any state is touched.
    enum Route: Equatable {
        /// Hand it downstream unchanged.
        case passThrough
        /// Eat it and do nothing else.
        case swallowTrigger
        /// The hyper key itself, going down (`true`) or up (`false`).
        case trigger(down: Bool)
        /// An ordinary key during an active hold — the stateful path below.
        case process
    }

    /// The routing rule, pulled out of `handle` so it can be tested without a live tap.
    ///
    ///   * **Synthetic first.** Our own posted events must never be reprocessed.
    ///   * **Trigger before `enabled`.** Caps Lock stays remapped to F19 while paused, so
    ///     letting it through would deliver a bare F19 to whatever is in front. Paused
    ///     means the key does nothing: swallowed, no modifiers, no tap action.
    ///   * **Everything else passes through while paused.**
    static func routeDecision(
        type: CGEventType, key: CGKeyCode, enabled: Bool, isSynthetic: Bool
    ) -> Route {
        if isSynthetic { return .passThrough }

        if key == Keys.hyperTrigger, type == .keyDown || type == .keyUp {
            return enabled ? .trigger(down: type == .keyDown) : .swallowTrigger
        }

        return enabled ? .process : .passThrough
    }

    /// Whether swallowing a paused trigger event must first unwind a hold that is
    /// already in progress — pausing lands wherever the user's hands are, and a key-up
    /// swallowed without unwinding would leave nothing that can clear the hold.
    static func pausedTriggerNeedsRelease(type: CGEventType, hyperDown: Bool) -> Bool {
        type == .keyUp && hyperDown
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        dispatchPrecondition(condition: .onQueue(queue))

        // The system disables a tap whose callback took too long, or on certain user
        // input. Not re-enabling here is the single most common reason tools like this
        // "randomly stop working".
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            log.warning("tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input")); re-enabling")
            resetStateOnQueue(peekTeardown: true)
            // Read the state back rather than trusting the call: the difference is a
            // keyboard that silently stops responding to Hyper.
            if let tap = tapPort.current {
                CGEvent.tapEnable(tap: tap, enable: true)
                if CGEvent.tapIsEnabled(tap: tap) {
                    DispatchQueue.main.async { self.tapRecoveryAttempts = 0 }
                    log.info("tap re-enabled in place")
                    return nil
                }
            }
            DispatchQueue.main.async { self.scheduleTapRebuild() }
            return nil
        }

        let debug = tapConfig.debug
        let synthetic = event.getIntegerValueField(.eventSourceUserData) == magic
        if !debug, synthetic {
            return Unmanaged.passUnretained(event)
        }

        let key = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        // Traced at info level on purpose, even though this is the debug switch: os_log's
        // debug level is memory-only, so it is already gone by the time anyone reads the
        // log for a bug that just happened.
        if debug {
            let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
            let foreign = !synthetic && SyntheticInputPolicy.isForeign(
                sourcePID: sourcePID, ownPID: ownPID, hardwarePID: hardwarePID
            )
            if type == .flagsChanged {
                log.info("\(self.dump(event, key: key, synthetic: synthetic), privacy: .public)")
            } else {
                log.info("""
                    saw \(String(describing: type), privacy: .public) keycode=\(key) \
                    flags=\(String(event.flags.rawValue, radix: 16), privacy: .public) \
                    synthetic=\(synthetic) foreign=\(foreign) srcPID=\(sourcePID) \
                    hyperDown=\(self.hyperDown)
                    """)
            }
        }

        switch Self.routeDecision(
            type: type, key: key, enabled: tapConfig.enabled, isSynthetic: synthetic
        ) {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .swallowTrigger:
            if Self.pausedTriggerNeedsRelease(type: type, hyperDown: hyperDown) {
                log.info("paused mid-hold; unwinding the hold before swallowing the key-up")
                releaseHyper(allowTapAction: false)
            }
            // Keep the echo ledger honest while paused, so the first press after
            // resuming is not mistaken for the echo of one made while paused.
            let now = CFAbsoluteTimeGetCurrent()
            if type == .keyUp {
                _ = echoes.consumeUp(at: now)
            } else if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                _ = echoes.consumeDown(at: now)
            }
            log.info("paused: swallowed the hyper trigger \(type == .keyDown ? "down" : "up", privacy: .public)")
            return nil
        case .trigger(let down):
            // A real trigger event: whatever made early adoption untrustworthy, the key
            // is demonstrably being pressed and released through the tap again.
            if adoptionSuspended {
                adoptionSuspended = false
                log.info("hyper key seen again; early chord adoption re-enabled")
            }
            if down {
                let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
                triggerKeyDownEvent(event, sourcePID: sourcePID)
            } else {
                triggerKeyUpEvent()
            }
            return nil
        case .process:
            break
        }

        switch type {
        case .flagsChanged:
            let mask = Keys.modifierFlag(for: key)
            guard mask != nil || modifiersInjected else {
                return Unmanaged.passUnretained(event)
            }
            let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
            let foreign = SyntheticInputPolicy.isForeign(
                sourcePID: sourcePID, ownPID: ownPID, hardwarePID: hardwarePID
            )
            // Another program's modifier events say nothing about what the user is
            // holding; letting them in could leave one in the base of our release.
            if !foreign, let mask {
                if modifiersInjected {
                    // Our own four are in these flags as well, so the event cannot say
                    // what the user is really holding; toggle this one bit and wait.
                    realFlags.formSymmetricDifference(mask)
                } else {
                    realFlags = event.flags.intersection(hyperMask)
                }
            }
            if modifiersInjected, !(foreign && !foreignJoinsHold()) {
                event.flags = event.flags.union(hyperMask)
            }
            return Unmanaged.passUnretained(event)

        case .keyDown, .keyUp:
            let isAutorepeat = type == .keyDown
                && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
            let foreign = SyntheticInputPolicy.isForeign(
                sourcePID: sourcePID, ownPID: ownPID, hardwarePID: hardwarePID
            )

            // Before this keystroke is read as part of a chord, make sure there still is
            // one. A hold whose trigger key-up was lost would otherwise turn it — and
            // every keystroke after it — into ⌘⌃⌥⇧+key. Once ended, the key falls through
            // below as the ordinary keystroke it is.
            if type == .keyDown, hyperDown, let reason = staleHoldReason() {
                let wereInjected = modifiersInjected
                endStaleHold(reason: reason)
                // The releases just posted cannot reach back into this event: it was
                // stamped while our four were still down. Leave it only what the user is
                // really holding, or the first "rescued" key still lands as a chord.
                if wereInjected {
                    event.flags = event.flags.subtracting(hyperMask).union(realFlags)
                }
            }

            // Another program's keystroke — an automation typing unattended, say — is
            // never read as part of a hold the hardware cannot vouch for, never starts
            // one, and never counts as a key the user is holding.
            if foreign {
                if hyperDown, foreignJoinsHold() {
                    // A person is genuinely holding Caps Lock; treat it like theirs.
                } else {
                    noticeCopyKeystroke(type: type, key: key, flags: event.flags)
                    return Unmanaged.passUnretained(event)
                }
            }

            // Only while the hardware has not earned trust: once it has, its report of
            // the press arrives before any letter does and there is nothing to adopt.
            if type == .keyDown, !hyperDown, !foreign, !trust.isTrusted, shouldAdoptPendingHold() {
                adoptPendingHold(triggeredBy: key)
            }

            if !foreign {
                if type == .keyDown {
                    // The time of the *press*. An auto-repeat is not one: stamping it
                    // made a key held for seconds look, to `adoptRacingChord`, like a
                    // key that went down a few milliseconds before the hyper key. A
                    // repeat whose press was never seen is recorded as held, but old.
                    if !isAutorepeat {
                        heldKeys[key] = CFAbsoluteTimeGetCurrent()
                    } else if heldKeys[key] == nil {
                        heldKeys[key] = 0
                    }
                } else {
                    heldKeys[key] = nil
                }
            }

            if hyperDown {
                usedDuringHold = true
                if let target = tapConfig.bindings[key] {
                    if type == .keyDown {
                        // An auto-repeat is never a request. Listed, it repeats a press
                        // already handled. Unlisted, its press reached the application
                        // before the hold began — someone holding J to scroll who then
                        // touched Caps Lock, or a racing chord `adoptRacingChord` has
                        // already run — and dispatching it switched applications under
                        // them, or ran the binding a second time and hid what the first
                        // had just opened. Eaten without being listed, so the release
                        // still reaches the application that saw the press.
                        if isAutorepeat { return nil }
                        // A *fresh* press is dispatched even if the key is still listed:
                        // that entry is a release that never arrived.
                        swallowedKeys.insert(key)
                        log.info("hyper+\(Keys.name(for: key), privacy: .public) -> \(target.description, privacy: .public)")
                        dispatch(target, key: key, repeatPress: tapConfig.repeatPress)
                        return nil
                    }
                    // A hold-to-peek chord ends when either half of the chord is
                    // released, including for a racing chord with no swallowed entry.
                    if tapConfig.repeatPress == .peek || AppLauncher.shared.isPeekActiveSnapshot {
                        DispatchQueue.main.async { AppLauncher.shared.endPeek(for: key) }
                    }
                    // Only swallow a release whose press we swallowed: eating the release
                    // of a key already delivered would leave that application holding it.
                    guard swallowedKeys.remove(key) != nil else {
                        return Unmanaged.passUnretained(event)
                    }
                    return nil
                }
                guard tapConfig.hyperSendsModifiers else {
                    // Hyper only acts on its own bindings; everything else is untouched.
                    return Unmanaged.passUnretained(event)
                }
                // A key joined the hold, so this is definitely not a tap: the
                // modifiers have to be down before the key reaches the application.
                if type == .keyDown { injectModifiers() }
                event.flags = event.flags.union(hyperMask)
                return Unmanaged.passUnretained(event)
            }

            // Hyper was released between this key's down and up; swallow the orphan
            // key-up so the application never sees an unpaired release, and the
            // auto-repeat of a key still held so it does not start typing. A *fresh*
            // key-down means the release we were waiting to eat was lost — swallowing it
            // would make the user's next ordinary press of that letter vanish.
            if swallowedKeys.contains(key) {
                if type == .keyUp {
                    swallowedKeys.remove(key)
                    return nil
                }
                switch HyperHoldWatchdogPolicy.orphanKeyDown(isAutorepeat: isAutorepeat) {
                case .swallow:
                    return nil
                case .forgetAndPass:
                    swallowedKeys.remove(key)
                    log.warning("""
                        release of swallowed \(Keys.name(for: key), privacy: .public) was \
                        never delivered; letting this fresh press through
                        """)
                }
            }

            noticeCopyKeystroke(type: type, key: key, flags: event.flags)
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - The trigger

    /// The keyboard reports Caps Lock (or a real F19) going down or up.
    private func physicalTriggerChanged(down: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = CFAbsoluteTimeGetCurrent()
        // Echoes only follow while Caps Lock is actually remapped to F19. During the
        // recording window it is F18, and before apply / after restore it is Caps Lock.
        let remapped = HIDRemapper.isMappingActive && !HIDRemapper.isRecordingWindowOpen

        guard down else {
            if remapped { echoes.recordHardwareUp(at: now) }
            // A release always ends a hold the hardware saw, whatever else changed
            // meanwhile — the guards below only decide whether a hold may *start*.
            guard hyperDown, holdEndsOnHardwareRelease else { return }
            releaseHyper(allowTapAction: true)
            return
        }

        guard remapped else { return }
        if hyperDown {
            // An adopted or event-driven hold the hardware now confirms. Its echo is
            // already accounted for by that hold.
            echoes.recordHardwareDown(at: now, handled: true)
            holdEndsOnHardwareRelease = true
            return
        }
        // Only with a live tap: without one nothing would be intercepted, and a hold
        // that only presses modifiers is Hyper half-working.
        let starts = tapConfig.enabled && trust.isTrusted && hasTapPort
        echoes.recordHardwareDown(at: now, handled: starts)
        if starts { pressHyper(source: .hardware) }
    }

    /// An F19 key-down event: the echo of a press the hardware already reported, or a
    /// trigger the hardware did not see.
    private func triggerKeyDownEvent(_ event: CGEvent, sourcePID: Int64) {
        // A held key repeating is never a new press.
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()

        if let handled = echoes.consumeDown(at: now) {
            untrustedHardwareMisses = 0
            // The hardware vouched for this press, so this event is hardware too: learn
            // what source PID hardware events carry, and let the hardware drive holds.
            if hardwarePID != sourcePID {
                log.notice("hardware key events carry source PID \(sourcePID); using that")
                hardwarePID = sourcePID
            }
            if trust.confirm() {
                log.notice("raw keyboard reports confirmed; Caps Lock is now tracked from the hardware")
            }
            awaitingTriggerEvent = false
            // The press already had its hold (possibly already over — a quick tap), or a
            // hold is running anyway: this echo adds nothing.
            guard !handled, !hyperDown else { return }
            // Seen by the hardware but never handled — the press that earned trust. If
            // it is still held, start the hold now and let the hardware end it. If it is
            // already over, do nothing: a hold opened from a late echo is exactly the
            // phantom that fired the tap action twice and, with its own echo lost, could
            // latch ⌘⌃⌥⇧ again. One tap action missed, once per launch, is the price.
            guard monitor.isDown else {
                log.info("hyper press that earned hardware trust was already released; not replaying it")
                return
            }
            pressHyper(source: .event)
            holdEndsOnHardwareRelease = true
            return
        }

        if trust.isTrusted {
            if trust.miss() {
                log.error("""
                    \(HardwareTriggerTrust.missesToWithdraw) hyper key presses arrived that the \
                    keyboards never reported; tracking it from the event stream again
                    """)
                if monitor.isRunning { monitor.widenFilteringIfNeeded() }
            }
        } else if monitor.isRunning {
            untrustedHardwareMisses += 1
            if untrustedHardwareMisses >= HardwareTriggerTrust.missesToWithdraw {
                untrustedHardwareMisses = 0
                monitor.widenFilteringIfNeeded()
            }
        }
        awaitingTriggerEvent = false
        pressHyper(source: .event)
    }

    /// An F19 key-up event.
    private func triggerKeyUpEvent() {
        let isEcho = echoes.consumeUp(at: CFAbsoluteTimeGetCurrent())
        guard hyperDown else { return }
        // The echo of an *earlier* press's release, landing after this hold already
        // began (a quick double tap). This hold ends on its own hardware release.
        if holdEndsOnHardwareRelease, isEcho { return }
        releaseHyper(allowTapAction: true)
    }

    // MARK: - Binding dispatch

    private func dispatch(_ target: LaunchTarget, key: CGKeyCode, repeatPress: RepeatPress) {
        switch target {
        case .action(let action):
            // Off the tap's queue: `togglePanel` builds and shows the whole clipboard
            // panel. A paste queued from here still waits for the hyper release through
            // `runAfterHyperRelease`, which is checked when the block runs.
            DispatchQueue.main.async { ClipboardManager.shared.perform(action) }
        case .bundleID, .path:
            DispatchQueue.main.async {
                if repeatPress == .peek {
                    AppLauncher.shared.beginPeek(target, key: key)
                } else {
                    AppLauncher.shared.activate(target, repeatPress: repeatPress)
                }
            }
        }
    }

    /// Runs `body` on main once the hyper key is no longer held.
    ///
    /// Anything that synthesizes a keystroke has to wait: at the moment a hyper
    /// binding fires, ⌘⌃⌥⇧ are latched, so a ⌘V posted right then arrives as ⌘⌃⌥⇧V
    /// and pastes nothing. The delay after the release lets the four `flagsChanged`
    /// events land in the target application first.
    func runAfterHyperRelease(_ body: @escaping () -> Void) {
        queue.async {
            guard self.hyperDown else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: body)
                return
            }
            self.afterRelease.append(body)
        }
    }

    private func drainAfterRelease() {
        guard !afterRelease.isEmpty else { return }
        let pending = afterRelease
        afterRelease.removeAll(keepingCapacity: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            for body in pending { body() }
        }
    }

    /// The clipboard monitor's fast path. Seeing ⌘C or ⌘X here means the pasteboard is
    /// about to change, which is a far better signal than a poll.
    private func noticeCopyKeystroke(type: CGEventType, key: CGKeyCode, flags: CGEventFlags) {
        guard type == .keyDown, flags.contains(.maskCommand),
              key == Keys.cKey || key == Keys.xKey else { return }
        // Snapshot now, before the command reaches the application: looked up after the
        // pasteboard changes, a fast app switch could misattribute the copy. The mirror
        // is empty only between launch and the first application switch; main answers
        // that one case, a moment later.
        if let source = AppLauncher.shared.frontmostCaptureSourceSnapshot {
            DispatchQueue.main.async { ClipboardManager.shared.copyKeystrokeObserved(source: source) }
        } else {
            DispatchQueue.main.async {
                let source = NSWorkspace.shared.frontmostApplication
                    .map(ClipboardCaptureSource.init(application:)) ?? .unknown
                ClipboardManager.shared.copyKeystrokeObserved(source: source)
            }
        }
    }

    // MARK: - Hyper modifier synthesis

    private func pressHyper(source: HoldSource, awaitingTriggerEvent: Bool = false) {
        guard !hyperDown else { return }
        hyperDown = true
        holdSource = source
        holdEndsOnHardwareRelease = source == .hardware
        self.awaitingTriggerEvent = awaitingTriggerEvent
        usedDuringHold = false
        hyperDownAt = CFAbsoluteTimeGetCurrent()
        secureInputAtPress = Self.secureInputEnabled
        log.info("hyper down (\(source == .hardware ? "hardware" : "event", privacy: .public))")
        pruneReleasedKeys()
        adoptRacingChord()
        armHoldWatchdog()
        armModifierInjection()
    }

    /// Whether the hyper key is held *right now*, according to the window server's key
    /// state — fast, but known to latch; see `shouldAdoptPendingHold`.
    private var triggerEventStateDown: Bool {
        CGEventSource.keyState(.combinedSessionState, key: Keys.hyperTrigger)
    }

    /// Starts the hold early, on the first key that arrives while the hyper key is
    /// already physically down but its delayed event has not.
    ///
    /// **macOS delivers the Caps Lock key-down late — measured here at 100–150ms.** A
    /// letter pressed inside that blind window arrived before the hyper key-down and was
    /// typed instead of launching. Only used until the hardware has earned trust: after
    /// that, its report of the press arrives first and nothing needs adopting.
    private func adoptPendingHold(triggeredBy key: CGKeyCode) {
        log.info("""
            hyper key is physically down but its event has not arrived — \
            adopting \(Keys.name(for: key), privacy: .public) into the hold
            """)
        pressHyper(source: .event, awaitingTriggerEvent: true)
        holdEndsOnHardwareRelease = monitor.isDown
    }

    /// The fast question first: the event state is free to read and almost always "up",
    /// so the raw read only happens when it claims otherwise. See
    /// `HyperHoldWatchdogPolicy.shouldAdoptPendingHold` for why it cannot decide alone.
    private func shouldAdoptPendingHold() -> Bool {
        if adoptionSuspended, !eventStateDistrusted { return false }
        guard triggerEventStateDown else {
            if eventStateDistrusted {
                eventStateDistrusted = false
                log.info("hyper key event state reads up again; trusting it for early chords")
            }
            return false
        }
        guard !adoptionSuspended else { return false }
        let physical: Bool? = monitor.isDown ? true : monitor.polledDown
        if physical == false { distrustEventState() }
        return HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: physical,
            eventStateDistrusted: eventStateDistrusted,
            adoptionSuspended: adoptionSuspended
        )
    }

    private func distrustEventState() {
        guard !eventStateDistrusted else { return }
        eventStateDistrusted = true
        log.error("""
            system reports the hyper key down while it is not; ignoring that reading \
            until it recovers, so ordinary typing is not read as hyper chords
            """)
    }

    // MARK: - Stale holds

    /// Whether any process holds secure event input right now. See
    /// `HyperHoldWatchdogPolicy.secureInputInterrupted` for why this matters to a hold.
    private static var secureInputEnabled: Bool { IsSecureEventInputEnabled() }

    /// The best available answer to "is Caps Lock physically held right now?" for the
    /// current hold.
    ///
    ///   * A hold the hardware saw: its callbacks, cross-checked against a poll of the
    ///     devices holding it — a release whose callback was missed still reads "up".
    ///   * Any other hold: the poll alone, exactly as before the hardware was tracked.
    ///     Never "cannot tell" for a hold the poll can answer: that would hand the hold
    ///     the 10-second unknown-state fallback instead of the 0.4s first check.
    private func physicalReading() -> Bool? {
        if holdEndsOnHardwareRelease {
            guard monitor.isDown else { return false }
            // The poll may overrule a callback's "down" only once the hold is as old as
            // the watchdog's first check always was — no stricter than before.
            let heldFor = CFAbsoluteTimeGetCurrent() - hyperDownAt
            if heldFor >= rawCheckMinimumAge, monitor.pressedDevicesPolledDown == false {
                return false
            }
            return true
        }
        return monitor.polledDown
    }

    /// Whether another program's keystroke may be read as part of the current hold.
    private func foreignJoinsHold() -> Bool {
        SyntheticInputPolicy.foreignKeyJoinsHold(physicalKeyDown: physicalReading())
    }

    /// Why the current hold can no longer be trusted, or `nil` if it still can.
    ///
    /// Asked when an ordinary key arrives mid-hold, so a stale hold is ended *before*
    /// the keystroke is turned into a chord rather than on the watchdog's next tick.
    private func staleHoldReason() -> String? {
        if HyperHoldWatchdogPolicy.secureInputInterrupted(
            atPress: secureInputAtPress, now: Self.secureInputEnabled
        ) {
            return "secure input switched on during the hold"
        }
        let heldFor = CFAbsoluteTimeGetCurrent() - hyperDownAt
        // A hold the hardware saw has an authoritative answer at any age; one it did
        // not is given the watchdog's first-tick grace, exactly as before.
        let minimumAge = holdEndsOnHardwareRelease ? 0 : rawCheckMinimumAge
        if HyperHoldWatchdogPolicy.keystrokeEndsHold(
            physicalKeyDown: physicalReading(), heldFor: heldFor, minimumAge: minimumAge
        ) {
            return "the keyboard reports the hyper key up but its release never reached the tap"
        }
        return nil
    }

    /// The one way a hold ends when its own release did not end it.
    ///
    /// Everything abnormal funnels through here so that every such end leaves a
    /// persistent record of *why*, drops keys whose releases were probably lost alongside
    /// the trigger's, releases the modifiers without firing a tap action, and stops early
    /// adoption from immediately starting the same stale hold over again.
    private func endStaleHold(reason: String) {
        guard hyperDown else { return }
        let heldMs = Int((CFAbsoluteTimeGetCurrent() - hyperDownAt) * 1000)
        log.error("""
            ending hyper hold after \(heldMs)ms: \(reason, privacy: .public) — \
            \(self.stateReport(), privacy: .public)
            """)
        pruneReleasedKeys()
        monitor.resyncFromPoll()
        releaseHyper(allowTapAction: false)
        suspendAdoption()
    }

    private func suspendAdoption() {
        guard !adoptionSuspended else { return }
        adoptionSuspended = true
        log.info("early chord adoption suspended until the hyper key is seen again")
    }

    /// Everything a post-mortem of a stuck hold needs, on one line.
    private func stateReport() -> String {
        var secure = "secureInput=\(Self.secureInputEnabled)"
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           let pid = session["kCGSSessionSecureInputPID"] as? pid_t {
            let name = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
            secure += " (\(name))"
        }
        let eventState = triggerEventStateDown
        return """
            \(secure) secureAtPress=\(secureInputAtPress) \
            source=\(holdSource == .hardware ? "hardware" : "event") \
            hardwareTrusted=\(trust.isTrusted) endsOnHardwareRelease=\(holdEndsOnHardwareRelease) \
            adopted=\(awaitingTriggerEvent) injected=\(modifiersInjected) \
            eventStateF19=\(eventState) raw=[\(monitor.report)] \
            held=[\(heldKeys.keys.map { Keys.name(for: $0) }.joined(separator: ","))] \
            swallowed=[\(swallowedKeys.map { Keys.name(for: $0) }.joined(separator: ","))]
            """
    }

    /// Handles the chord where the other key beat the hyper key to the wire.
    ///
    /// Pressed as one gesture, the two key-downs can arrive in either order. The letter
    /// that won has already been typed — that cannot be taken back — but a key already
    /// held means this was never a bare tap, and if that key is bound, running its
    /// binding is what the user was asking for. The window is deliberately tight:
    /// anything older is someone mid-sentence who then reached for Caps Lock.
    private func adoptRacingChord() {
        guard !heldKeys.isEmpty else { return }
        usedDuringHold = true

        let now = CFAbsoluteTimeGetCurrent()
        for (key, downAt) in heldKeys where now - downAt < chordGrace {
            guard let target = tapConfig.bindings[key] else { continue }
            log.info("""
                hyper+\(Keys.name(for: key), privacy: .public) -> \
                \(target.description, privacy: .public) \
                (key arrived \(Int((now - downAt) * 1000))ms before the hyper key)
                """)
            dispatch(target, key: key, repeatPress: tapConfig.repeatPress)
        }
    }

    private let chordGrace: CFAbsoluteTime = 0.03

    /// Drops keys that are latched here but not actually held, according to the system.
    ///
    /// **A key-up can go missing outright**, and nothing on the release path clears these
    /// two sets: `heldKeys` keeping a key nobody holds makes every later press a "chord"
    /// so `tapAction` never fires again, and `swallowedKeys` keeping it eats the next
    /// press of that key. So ask, and drop anything the system says is up.
    private func pruneReleasedKeys() {
        for (key, _) in heldKeys where !CGEventSource.keyState(.combinedSessionState, key: key) {
            log.warning("""
                key-up for \(Keys.name(for: key), privacy: .public) was never delivered; \
                dropping it rather than counting it as held
                """)
            heldKeys[key] = nil
            swallowedKeys.remove(key)
        }
    }

    /// Why the four modifiers are **not** pressed at the moment the key goes down.
    ///
    /// At this instant we cannot yet know whether this is a hold or a tap, and a tap wants
    /// the machine left completely alone: a modifier press is a real event downstream
    /// (微信输入法's voice panel reads one as "the user started typing"). So the modifiers
    /// go down when another key joins the hold, or when the press outlives the tap
    /// threshold — and never at all with `hyperSendsModifiers` off.
    private func armModifierInjection() {
        injectWorkItem?.cancel()
        injectWorkItem = nil
        guard tapConfig.hyperSendsModifiers else { return }
        let item = DispatchWorkItem { [weak self] in self?.injectModifiers() }
        injectWorkItem = item
        queue.asyncAfter(deadline: .now() + .milliseconds(tapConfig.tapThresholdMs), execute: item)
    }

    private func injectModifiers() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard hyperDown, !modifiersInjected, tapConfig.hyperSendsModifiers else { return }
        modifiersInjected = true
        injectWorkItem?.cancel()
        injectWorkItem = nil
        // Added one at a time, the way hardware would — see `modifierPressOrder`.
        postModifierTransition(pressing: true, base: realFlags, mask: hyperMask)
    }

    /// Guards the failures the hardware callbacks cannot see on their own.
    ///
    /// A single repeating `DispatchSourceTimer` per hold (cancelled and cleared on
    /// release or reset), avoiding per-100ms `DispatchWorkItem` allocations. Secure input
    /// is checked on every tick, and the ticks stay at 100ms when secure input was off at
    /// press so transitions are caught while secure input is still active. When secure
    /// input was already on at press (and we are not awaiting an adopted trigger event),
    /// the first tick waits until `rawCheckMinimumAge` (0.4s) and repeats every 0.25s.
    private func armHoldWatchdog() {
        cancelHoldWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let firstTick: DispatchTimeInterval
        let repeatInterval: DispatchTimeInterval
        if secureInputAtPress && !awaitingTriggerEvent {
            firstTick = .milliseconds(Int(rawCheckMinimumAge * 1000))
            repeatInterval = .milliseconds(250)
        } else {
            let intervalMs = Int(holdWatchdogInterval * 1000)
            firstTick = .milliseconds(intervalMs)
            repeatInterval = .milliseconds(intervalMs)
        }
        timer.schedule(
            deadline: .now() + firstTick,
            repeating: repeatInterval,
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            self?.holdWatchdogTick()
        }
        holdWatchdog = timer
        timer.resume()
    }

    private func cancelHoldWatchdog() {
        holdWatchdog?.cancel()
        holdWatchdog = nil
    }

    private func holdWatchdogTick() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard hyperDown else {
            cancelHoldWatchdog()
            return
        }
        if HyperHoldWatchdogPolicy.secureInputInterrupted(
            atPress: secureInputAtPress, now: Self.secureInputEnabled
        ) {
            endStaleHold(reason: "secure input switched on during the hold")
            return
        }
        let heldFor = CFAbsoluteTimeGetCurrent() - hyperDownAt
        guard heldFor >= rawCheckMinimumAge else { return }
        let physicalState = physicalReading()
        let peekActive = AppLauncher.shared.isPeekActiveSnapshot
        if tapConfig.debug {
            let state = physicalState.map { $0 ? "down" : "up" } ?? "unavailable"
            log.info("hold watchdog physical=\(state, privacy: .public) heldMs=\(Int(heldFor * 1000)) peek=\(peekActive)")
        }
        guard HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: physicalState, heldFor: heldFor, peekActive: peekActive,
            awaitingTriggerEvent: awaitingTriggerEvent
        ) else { return }

        let reason: String
        if awaitingTriggerEvent {
            // Adopted on the event state's word, and the trigger never showed:
            // that reading was stale, so stop letting it start holds.
            reason = "adopted hold never received its hyper key-down"
            distrustEventState()
        } else if heldFor >= HyperHoldWatchdogPolicy.holdLimit(peekActive: peekActive) {
            reason = "hold reached its \(Int(HyperHoldWatchdogPolicy.holdLimit(peekActive: peekActive)))s ceiling without a release"
        } else {
            reason = "hyper key release was never delivered"
        }
        endStaleHold(reason: reason)
    }

    /// The tick. Short for the secure-input check — see `armHoldWatchdog`.
    private let holdWatchdogInterval: TimeInterval = 0.1
    /// How old a hold the hardware did not see must be before a raw reading alone may end
    /// it. Younger holds are left to their key-up, so a trigger from a device without
    /// readable elements keeps its quick chords.
    private let rawCheckMinimumAge: TimeInterval = 0.4

    private func releaseHyper(allowTapAction: Bool) {
        guard hyperDown else { return }
        hyperDown = false
        awaitingTriggerEvent = false
        holdEndsOnHardwareRelease = false
        cancelHoldWatchdog()
        injectWorkItem?.cancel()
        injectWorkItem = nil

        if modifiersInjected {
            modifiersInjected = false
            postModifierTransition(pressing: false, base: realFlags, mask: hyperMask)
        }

        // Releasing Hyper also releases the chord, even if the letter is still down.
        if tapConfig.repeatPress == .peek || AppLauncher.shared.isPeekActiveSnapshot {
            DispatchQueue.main.async { AppLauncher.shared.endActivePeek() }
        }

        let heldMs = (CFAbsoluteTimeGetCurrent() - hyperDownAt) * 1000
        log.info("hyper up after \(Int(heldMs))ms, usedWithOtherKey=\(self.usedDuringHold)")
        if allowTapAction, !usedDuringHold, heldMs < Double(tapConfig.tapThresholdMs) {
            fireTapAction()
        }
        drainAfterRelease()
    }

    /// Posts each modifier in `mask` one at a time in `⌥ → ⌃ → ⇧ → ⌘` press order
    /// (and exact reverse on release), re-unioning `base` on release so physically held
    /// modifiers survive. Zero array allocations and zero dictionary lookups.
    private func postModifierTransition(pressing: Bool, base: CGEventFlags, mask: CGEventFlags) {
        guard let eventSource else { return }
        let debug = tapConfig.debug
        var trace = ""
        var flags = pressing ? base : base.union(mask)
        let order = pressing ? Self.modifierPressOrder : Self.modifierReleaseOrder
        for (key, flag) in order where mask.contains(flag) {
            if pressing {
                flags.formUnion(flag)
            } else {
                flags.subtract(flag)
                flags.formUnion(base)
            }
            if debug {
                if !trace.isEmpty { trace += " " }
                trace += "\(key):\(String(flags.rawValue, radix: 16))"
            }
            guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: key, keyDown: true)
            else { continue }
            event.type = .flagsChanged
            event.flags = flags.union(nonCoalesced)
            event.setIntegerValueField(.eventSourceUserData, value: magic)
            event.post(tap: .cghidEventTap)
        }
        if debug {
            log.info("posting flags \(trace, privacy: .public)")
        }
    }

    /// Long enough for the modifier releases posted just before to land first —
    /// otherwise the tap action arrives decorated with ⌘⌃⌥⇧.
    private let tapActionDelayMs = 20

    private func fireTapAction() {
        switch tapConfig.tapAction {
        case .none: return
        case .key(let code, let flags): fireKeyTap(code: code, flags: flags)
        case .modifiers(let mask): fireModifierTap(mask: mask)
        }
    }

    /// The release half of a tap action whose press has gone out, or nil. Bumping
    /// `tapActionGeneration` cancels a press not yet sent.
    private var tapActionRelease: (() -> Void)?
    private var tapActionGeneration = 0

    /// Called by every reset — quit included. A press still waiting is cancelled, and a
    /// press already sent gets its release now: otherwise quitting within those few
    /// milliseconds leaves F18, or the tap's modifiers, held down system-wide.
    private func finishTapActionInFlight() {
        tapActionGeneration &+= 1
        let release = tapActionRelease
        tapActionRelease = nil
        release?()
    }

    /// Sends the press now and schedules its release, both owned by this generation.
    private func runTapAction(press: @escaping () -> Void, release: @escaping () -> Void) {
        let generation = tapActionGeneration
        queue.asyncAfter(deadline: .now() + .milliseconds(tapActionDelayMs)) { [weak self] in
            guard let self, self.tapActionGeneration == generation else { return }
            press()
            self.tapActionRelease = release
            self.queue.asyncAfter(deadline: .now() + .milliseconds(self.tapConfig.tapActionHoldMs)) {
                guard self.tapActionGeneration == generation, let pending = self.tapActionRelease
                else { return }
                self.tapActionRelease = nil
                pending()
            }
        }
    }

    private func fireKeyTap(code: CGKeyCode, flags: CGEventFlags) {
        guard let eventSource else { return }
        let debug = tapConfig.debug

        let post = { [magic, nonCoalesced, log] (down: Bool) in
            guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down)
            else { return }
            event.flags = flags.union(nonCoalesced)
            event.setIntegerValueField(.eventSourceUserData, value: magic)
            event.post(tap: .cghidEventTap)
            if debug { log.info("tap action \(down ? "down" : "up", privacy: .public) keycode=\(code)") }
        }
        runTapAction(press: { post(true) }, release: { post(false) })
    }

    /// A tap made of nothing but modifiers — for recorders that refuse to store a key
    /// code (see `TapAction.modifiers`). They go down in `modifierPressOrder`, stay down
    /// for `tapActionHoldMs`, and unwind. Only runs on a path where no hyper modifier was
    /// ever injected, so nothing collides with the hyper mask.
    private func fireModifierTap(mask: CGEventFlags) {
        guard eventSource != nil else { return }
        // Decided when the press goes out, and captured for the release: a modifier the
        // user presses meanwhile must not remove a key from the release, or ours stays
        // down. `base` is still read live, so their new modifier shows up in the flags.
        var emit: CGEventFlags = []
        runTapAction(press: { [weak self] in
            guard let self else { return }
            // Whatever the user already holds is left alone: a second key-down for a
            // modifier that is physically down would make our key-up read as its release.
            emit = mask.subtracting(self.realFlags)
            guard !emit.isEmpty else {
                self.log.info("tap action modifiers already held; nothing to send")
                return
            }
            if self.tapConfig.debug {
                self.log.info("tap action modifiers \(String(emit.rawValue, radix: 16), privacy: .public)")
            }
            self.postModifierTransition(pressing: true, base: self.realFlags, mask: emit)
        }, release: { [weak self] in
            guard let self, !emit.isEmpty else { return }
            self.postModifierTransition(pressing: false, base: self.realFlags, mask: emit)
        })
    }
}

/// The thread the tap's run loop source lives on.
///
/// Its only job is to receive events and hand them to `HyperTap.queue`; nothing else is
/// ever scheduled here, so nothing can sit between a keystroke and its handling.
private final class TapThread: Thread {
    private let source: CFRunLoopSource
    private let ready = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?

    init(source: CFRunLoopSource) {
        self.source = source
        super.init()
        name = "\(Hyper.subsystem).tap"
        qualityOfService = .userInteractive
    }

    override func main() {
        let loop = CFRunLoopGetCurrent()!
        runLoop = loop
        CFRunLoopAddSource(loop, source, .commonModes)
        ready.signal()
        CFRunLoopRun()
    }

    func startAndWait() {
        start()
        ready.wait()
    }

    func stopRunLoop() {
        guard let runLoop else { return }
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        CFRunLoopStop(runLoop)
    }
}
