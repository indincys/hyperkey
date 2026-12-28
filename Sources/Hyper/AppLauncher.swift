import ApplicationServices
import Cocoa
import os

/// A return target is needed only while LaunchServices has not yet confirmed the
/// activation requested by Hyper. Once the target really reaches the front,
/// `previousFrontmostApplication` is the authoritative, up-to-date fallback.
struct PendingApplicationReturns<Key: Hashable, Application> {
    private var applications: [Key: Application] = [:]

    mutating func remember(_ application: Application, for key: Key) {
        applications[key] = application
    }

    mutating func confirmActivation(of key: Key) {
        applications.removeValue(forKey: key)
    }

    mutating func take(for key: Key) -> Application? {
        applications.removeValue(forKey: key)
    }
}

/// Launches, activates, or hides the application bound to a key.
///
/// Resolution runs off the event-tap callback: a LaunchServices lookup can take
/// milliseconds, and a slow tap callback gets the tap disabled by the system. The
/// decision and the action itself happen on the main thread.
final class AppLauncher {
    static let shared = AppLauncher()

    private let log = Logger(subsystem: Hyper.subsystem, category: "launcher")
    private let queue = DispatchQueue(label: "\(Hyper.subsystem).launcher", qos: .userInitiated)

    private struct Resolved {
        let url: URL
        let bundleID: String?
    }

    /// One press-and-hold application switch.
    ///
    /// Resolution and application launch are both asynchronous. Keeping the session
    /// after the physical chord has ended is intentional: a cold application can finish
    /// launching after the user has already released the keys, and without this state it
    /// would steal focus several hundred milliseconds after the peek was supposedly over.
    private struct PeekSession {
        let id: UUID
        let key: CGKeyCode
        /// The switch this peek belongs to — see `switchGeneration`.
        let generation: Int
        let targetDescription: String
        let previousApplication: NSRunningApplication?
        var resolved: Resolved?
        var targetApplication: NSRunningApplication?
        var activationRequested = false
        var activationCompleted = false
        var ended = false
        var restorePrevious = true
        var shouldDismissTarget = true
    }

    /// Keyed by the raw config value. Touched only on `queue`.
    private var cache: [String: Resolved] = [:]

    /// What is in front, as far as we know. Main thread only.
    ///
    /// Activation is asynchronous, so asking `NSWorkspace` at the moment of a second
    /// keypress can still report the *previous* application — which is exactly the
    /// "hold hyper, tap the key twice to peek and go back" case. Updating this
    /// optimistically the instant we ask for activation makes the second press hide,
    /// and the workspace notification corrects it either way.
    private var frontmostBundleID: String?

    /// The workspace's confirmed activation history. This is also the fallback return
    /// destination when the target was already frontmost before Hyper saw the press.
    private var currentFrontmostApplication: NSRunningApplication?
    private var previousFrontmostApplication: NSRunningApplication?

    /// The frontmost application without asking `NSWorkspace`.
    ///
    /// `NSWorkspace.shared.frontmostApplication` is a synchronous round trip, and the two
    /// callers that used it most — the ⌘C sniffer and the start of a peek — both run on
    /// the event-tap path, where time spent is time the system counts against the tap
    /// before switching it off. `didActivateApplicationNotification` already tells us the
    /// same answer for free; callers fall back to the workspace only when it has never
    /// fired (right after launch).
    var cachedFrontmostApplication: NSRunningApplication? {
        dispatchPrecondition(condition: .onQueue(.main))
        return currentFrontmostApplication
    }

    /// Where an app-switch request came from while its activation is still pending.
    ///
    /// A rapid second press can arrive before the workspace activation notification. In
    /// that narrow window, this preserves the application to use if hiding is refused.
    /// Confirmation removes the entry so it can never become a stale long-term return
    /// destination after the user switches applications by some other route.
    private var pendingReturnApplications =
        PendingApplicationReturns<String, NSRunningApplication>()

    /// Peek state is main-thread-only, like `frontmostBundleID`.
    private var peekSessions: [UUID: PeekSession] = [:]
    private var activePeekID: UUID? {
        didSet { tapMirror.mutate { $0.peekActive = activePeekID != nil } }
    }

    /// Copies of two main-thread facts that the event tap reads from its own thread.
    ///
    /// The tap moved off the main thread so that nothing here — an accessibility call to
    /// a slow application, a launch — can hold up every keystroke on the machine. It
    /// still needs to know whether a peek is on screen (the watchdog gives it a longer
    /// leash) and which application is in front when ⌘C goes by. Both are written here,
    /// on main, at the moment they change; the tap only ever reads the copy.
    private struct TapMirror {
        var peekActive = false
        var frontmostSource: ClipboardCaptureSource?
    }
    private let tapMirror = Locked(TapMirror())

    /// `isPeekActive`, readable from any thread.
    var isPeekActiveSnapshot: Bool { tapMirror.current.peekActive }

    /// The frontmost application as a clipboard source, readable from any thread. `nil`
    /// until the first activation notification — the caller then asks on main.
    var frontmostCaptureSourceSnapshot: ClipboardCaptureSource? { tapMirror.current.frontmostSource }

    /// Bumped by every switch the user asks for.
    ///
    /// Hiding and returning both schedule a check 0.2s later that activates a fallback
    /// application when the request did not take. Two hundred milliseconds is plenty of
    /// time for the user to press another binding, and the stale check would then drag
    /// the *new* application off the screen in favour of an application from the previous
    /// gesture. Capturing the generation makes each check apply only to the switch that
    /// scheduled it.
    ///
    /// A press that goes nowhere still takes a number: one whose target fails to resolve,
    /// and one dropped as a duplicate of a cold launch already in flight. That is
    /// deliberate. The number is claimed at the keypress, before anything is known about
    /// where it will lead — claiming it later would put it after a peek the user started
    /// in the meantime, which is the ordering bug this exists to prevent. What a wasted
    /// number costs is that an in-flight verification is invalidated by a press that
    /// turned out to do nothing, and an invalidated check simply does not fire: the hide
    /// it was watching stands, and the user's next press is the recovery. Nothing is left
    /// stuck.
    private var switchGeneration = 0 {
        didSet { switchGenerationMirror.set(switchGeneration) }
    }
    private let switchGenerationMirror = Locked<Int>(0)

    /// Bundle IDs whose cold launch we have asked for but not yet heard back about,
    /// and when we asked. Main thread only.
    private var launchesInFlight: [String: Date] = [:]

    /// How long a cold launch is allowed to be "still starting".
    ///
    /// A cold application can take seconds to appear, and nothing happens on screen in
    /// the meantime — so the natural reaction is to press the binding again. Each press
    /// posts another `openApplication` and another activation, and the burst of them is
    /// what turns a slow launch into a window that flickers, or an application that
    /// steals focus back several times after the user has moved on. Long enough to cover
    /// a genuinely slow start, short enough that a launch which never reports back cannot
    /// wedge the binding for the session.
    static let launchInFlightTimeout: TimeInterval = 8

    /// Whether a press should be dropped because that application is already launching.
    ///
    /// Internal so the rule is pinned by tests rather than by timing. A `startedAt` in
    /// the future — a clock jump, a sleep — counts as not in flight: erring towards
    /// launching twice is recoverable, erring towards a dead binding is not.
    static func shouldIgnoreRepeatLaunch(
        startedAt: Date?,
        now: Date,
        timeout: TimeInterval = AppLauncher.launchInFlightTimeout
    ) -> Bool {
        guard let startedAt else { return false }
        let elapsed = now.timeIntervalSince(startedAt)
        return elapsed >= 0 && elapsed < timeout
    }

    /// The bundle ID to register as launching, or `nil` when this activation is not a
    /// cold start and must not be de-duplicated.
    ///
    /// Two conditions, both load-bearing. A target with no bundle ID has no key to
    /// register under. And an application that is *already running* is the repeat-press
    /// case — pressing its binding again is supposed to hide or cycle it, so registering
    /// it in flight would swallow the user's next eight seconds of presses on the very
    /// binding they are pressing repeatedly. Only a launch with nothing on screen to
    /// react to earns the suppression.
    static func coldLaunchToTrack(bundleID: String?, isAlreadyRunning: Bool) -> String? {
        guard let bundleID, !isAlreadyRunning else { return nil }
        return bundleID
    }

    func updateFrontmost(_ application: NSRunningApplication?) {
        if let bundleID = application?.bundleIdentifier {
            pendingReturnApplications.confirmActivation(of: bundleID)
        }
        if let application,
           currentFrontmostApplication?.processIdentifier != application.processIdentifier {
            previousFrontmostApplication = currentFrontmostApplication
            currentFrontmostApplication = application
        } else if application == nil {
            currentFrontmostApplication = nil
        }
        frontmostBundleID = application?.bundleIdentifier
        let source = currentFrontmostApplication.map(ClipboardCaptureSource.init(application:))
        tapMirror.mutate { $0.frontmostSource = source }
    }

    func activate(_ target: LaunchTarget, repeatPress: RepeatPress) {
        dispatchPrecondition(condition: .onQueue(.main))
        // Claimed here, not in `perform`. Resolution happens on a background queue, so
        // `perform` runs two hops after the keypress that asked for it — long enough for
        // a peek started afterwards to have taken a number first. Numbering the switch
        // when the user actually pressed the key is what keeps the two in order.
        switchGeneration &+= 1
        let generation = switchGeneration

        queue.async { [weak self] in
            guard let self else { return }
            guard let resolved = self.resolve(target) else {
                self.log.error("cannot resolve target \(target.description, privacy: .public)")
                DispatchQueue.main.async { NSSound.beep() }
                return
            }
            DispatchQueue.main.async {
                self.perform(resolved, repeatPress: repeatPress, generation: generation)
            }
        }
    }

    /// Shows an application for exactly as long as a Hyper chord is held.
    ///
    /// Starting a second peek while the first key is still physically down replaces the
    /// first one and preserves the original return destination. This avoids building a
    /// fragile stack whose result would depend on which letter the user releases first.
    func beginPeek(_ target: LaunchTarget, key: CGKeyCode) {
        dispatchPrecondition(condition: .onQueue(.main))

        // A re-entry for the key that is already peeking is not a new switch, so it must
        // not invalidate the verification the current one has in flight.
        if let activePeekID, let active = peekSessions[activePeekID],
           active.key == key, !active.ended { return }

        switchGeneration &+= 1
        // Live answer first, cache as the fallback. This runs on a main-queue hop, not
        // in the tap callback, so the round trip costs nothing that matters — and the
        // cache trails by one notification exactly when it is least affordable, at the
        // start of a switch, where a stale `previous` is the application the peek returns
        // the user to when they let go.
        var previous = NSWorkspace.shared.frontmostApplication ?? currentFrontmostApplication
        if let activePeekID, peekSessions[activePeekID] != nil {
            previous = peekSessions[activePeekID]?.previousApplication
            requestPeekEnd(activePeekID, restorePrevious: false)
        }

        // A replacement peek returns to the application from before the whole gesture,
        // not to the first peek target. `requestPeekEnd` activates nothing in this path,
        // so the new target can take focus without an asynchronous fight in between.
        let id = UUID()
        peekSessions[id] = PeekSession(
            id: id,
            key: key,
            generation: switchGeneration,
            targetDescription: target.description,
            previousApplication: previous
        )
        self.activePeekID = id

        queue.async { [weak self] in
            guard let self else { return }
            let resolved = self.resolve(target)
            DispatchQueue.main.async { self.startPeek(id, resolved: resolved) }
        }
    }

    /// Ends a peek when its letter is released. A stale release from a replaced chord
    /// must not close the newer application, hence the key comparison.
    func endPeek(for key: CGKeyCode) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let id = activePeekID, peekSessions[id]?.key == key else { return }
        requestPeekEnd(id, restorePrevious: true)
    }

    /// Ends whichever peek is active when Hyper itself is released or tap state resets.
    func endActivePeek() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let id = activePeekID else { return }
        requestPeekEnd(id, restorePrevious: true)
    }

    /// Whether an application is currently being held on screen by a peek chord.
    ///
    /// Read by the hold watchdog, which gives a peek a longer leash than an ordinary
    /// hold — see `HyperHoldWatchdogPolicy.peekHoldLimit`.
    var isPeekActive: Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return activePeekID != nil
    }

    func invalidateCache() {
        queue.async { self.cache.removeAll() }
    }

    private func perform(_ resolved: Resolved, repeatPress: RepeatPress, generation: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        let bundleID = resolved.bundleID
        let now = Date()

        // Ahead of everything else, including the repeat-press branch: while a cold
        // launch is in flight the application is not frontmost and not yet hideable, so
        // "press again" means "I did not see it happen", not "put it away".
        if let bundleID {
            guard !Self.shouldIgnoreRepeatLaunch(
                startedAt: launchesInFlight[bundleID], now: now
            ) else {
                log.info("\(bundleID, privacy: .public) is still launching; ignoring this press")
                return
            }
            launchesInFlight[bundleID] = nil
        }

        if repeatPress != .none, let bundleID, frontmostBundleID == bundleID,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           !running.isHidden {
            switch repeatPress {
            case .hide:
                dismiss(running, bundleID: bundleID, generation: generation)
                return
            case .cycle:
                // A refusal from the accessibility API falls through to a plain
                // activation, which is harmless: the application is already in front.
                if cycleWindows(pid: running.processIdentifier, bundleID: bundleID) { return }
            case .peek, .none:
                break
            }
        }

        if let bundleID {
            let previous = NSWorkspace.shared.frontmostApplication
            if let previous, previous.bundleIdentifier != bundleID {
                pendingReturnApplications.remember(previous, for: bundleID)
            }
            frontmostBundleID = bundleID
        }

        let coldLaunchBundleID = Self.coldLaunchToTrack(
            bundleID: bundleID, isAlreadyRunning: runningApplication(for: resolved) != nil
        )
        if let coldLaunchBundleID {
            launchesInFlight[coldLaunchBundleID] = now
            log.info("cold launch started for \(coldLaunchBundleID, privacy: .public)")
        }

        openAndRaise(resolved) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let coldLaunchBundleID {
                    self.launchesInFlight[coldLaunchBundleID] = nil
                    self.log.info(
                        "cold launch settled for \(coldLaunchBundleID, privacy: .public)"
                    )
                }
                if let error {
                    self.log.error("open failed: \(error.localizedDescription, privacy: .public)")
                    // The optimistic guess did not happen; fall back to the truth.
                    self.frontmostBundleID =
                        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                }
            }
        }
    }

    /// Hides a frontmost target like Raycast's Toggle Visibility action.
    ///
    /// Asking another process to hide through `NSRunningApplication` is unreliable for
    /// menu-bar accessory applications on current macOS, and accessibility's writable
    /// `AXHidden` process attribute — the locale-independent equivalent of the app's own
    /// Hide command — is silently ignored by others, so `hideApplication` sends both and
    /// then checks. The menu command is the next rung. No path synthesizes Command-H:
    /// the Hyper chord may still have Control, Option and Shift physically latched,
    /// which would turn the shortcut into something else.
    private func dismiss(_ running: NSRunningApplication, bundleID: String, generation: Int) {
        let previous = pendingReturnApplications.take(for: bundleID) ?? {
            if let currentFrontmostApplication,
               currentFrontmostApplication.processIdentifier != running.processIdentifier {
                // Activation notifications can trail the optimistic target update.
                return currentFrontmostApplication
            }
            return previousFrontmostApplication
        }()
        hideApplication(running, bundleID: bundleID, fallback: previous, generation: generation)
    }

    /// One way of asking an application to hide. Tried in order, each one only when the
    /// application is still visible after the one before it.
    enum HideRung: Int, CaseIterable {
        /// `NSRunningApplication.hide()` and the `AXHidden` process attribute, together.
        case processRequests
        /// The application's own Hide command, pressed through its menu bar.
        case menuCommand

        var next: HideRung? { HideRung(rawValue: rawValue + 1) }

        /// How long the application gets to act on this rung before it is looked at.
        ///
        /// A hide that takes is reflected within tens of milliseconds, so this is headroom
        /// rather than a wait for the common case. Looking too early costs nothing but a
        /// redundant request: every rung is idempotent on an application that is already
        /// on its way out.
        var settleTime: TimeInterval { 0.15 }
    }

    enum HideVerdict: Equatable {
        /// The application is hidden, or gone. Nothing more to do.
        case done
        /// Still visible, and there is another rung to try.
        case escalate
        /// Still visible and in front, with nothing left to try: bring the previous
        /// application forward so the press at least does *something*.
        case activateFallback
        /// Still visible, nothing left to try, but another application is in front —
        /// taking focus away from it would be worse than leaving the target behind it.
        case leftVisible
    }

    /// What to do about an application some time after it was asked to hide.
    ///
    /// Deliberately takes no "did the request succeed" input, because that is the one
    /// thing no hide API reports truthfully. Dia answers `.success` to an `AXHidden`
    /// write and stays exactly where it is; `NSRunningApplication.hide()` returns `false`
    /// for the same application and hides it within a frame or two. Going by the
    /// acknowledgement is what made Dia's binding alternate between "in front" and
    /// "behind the previous application" while every other binding alternated between
    /// "in front" and "hidden". Only the application's observed state decides.
    ///
    /// Not being in front does not count as hidden either: an application sitting
    /// behind another one is the inconsistent outcome, not a success, so it earns the
    /// next rung just the same.
    static func hideVerdict(
        isTerminated: Bool, isHidden: Bool, isFrontmost: Bool, rungsRemain: Bool
    ) -> HideVerdict {
        if isTerminated || isHidden { return .done }
        if rungsRemain { return .escalate }
        return isFrontmost ? .activateFallback : .leftVisible
    }

    /// The verified hide, shared by the repeat-press dismiss and the end of a peek.
    ///
    /// Peeks used to call `NSRunningApplication.hide()` on its own, which menu-bar
    /// accessory applications simply ignore on current macOS, so releasing a peek chord
    /// left the peeked application sitting in front. The two paths want the same
    /// escalation, so there is one of it.
    ///
    /// `fallback` is where focus goes if the application is still in front after every
    /// rung. A `nil` fallback means the caller has its own plan for what comes forward
    /// next — a replaced peek, whose successor is activated over the top a moment later —
    /// so a failure there is logged and nothing else: there is no return destination to
    /// go to, and nothing for the user to act on.
    private func hideApplication(
        _ running: NSRunningApplication,
        bundleID: String,
        fallback: NSRunningApplication?,
        generation: Int
    ) {
        // Make another immediate press show the target again even if the workspace
        // notification for the application revealed by macOS has not arrived yet.
        frontmostBundleID = nil
        attemptHide(
            .processRequests, of: running, bundleID: bundleID, fallback: fallback,
            generation: generation, startedAt: Date()
        )
    }

    private func attemptHide(
        _ rung: HideRung,
        of running: NSRunningApplication,
        bundleID: String,
        fallback: NSRunningApplication?,
        generation: Int,
        startedAt: Date
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let pid = running.processIdentifier

        switch rung {
        case .processRequests:
            // Both, not the first one that says yes. Each covers the applications the
            // other one misses — accessory applications ignore the workspace request,
            // Dia ignores the accessibility one — and neither reports honestly which
            // kind it is talking to. The workspace request goes first because it does
            // not wait on the target; the accessibility write runs off the main thread
            // so a hung target app can never stall Hyper's main run loop.
            let workspace = running.hide()
            queue.async { [weak self, running, fallback] in
                guard let self, self.switchGenerationMirror.current == generation else { return }
                if running.isTerminated || running.isHidden {
                    let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                    self.log.notice("\(bundleID, privacy: .public) hidden, confirmed after \(elapsed)ms on rung \(rung.rawValue) workspace=\(workspace)")
                    return
                }
                let accessibility = self.setHiddenThroughAccessibility(
                    pid: pid, bundleID: bundleID
                )
                self.log.notice("hide requested for \(bundleID, privacy: .public) workspace=\(workspace) accessibility=\(accessibility)")
                DispatchQueue.main.async {
                    guard generation == self.switchGeneration else { return }
                    self.scheduleHideVerification(
                        rung, of: running, bundleID: bundleID, fallback: fallback,
                        generation: generation, startedAt: startedAt
                    )
                }
            }
        case .menuCommand:
            queue.async { [weak self, running, fallback] in
                guard let self, self.switchGenerationMirror.current == generation else { return }
                if running.isTerminated || running.isHidden {
                    let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                    self.log.notice("\(bundleID, privacy: .public) hidden, confirmed after \(elapsed)ms on rung \(rung.rawValue)")
                    return
                }
                let pressed = self.pressStandardHideMenuItem(
                    pid: pid, bundleID: bundleID
                )
                self.log.notice("\(bundleID, privacy: .public) still visible; hide menu command pressed=\(pressed)")
                DispatchQueue.main.async {
                    guard generation == self.switchGeneration else { return }
                    self.scheduleHideVerification(
                        rung, of: running, bundleID: bundleID, fallback: fallback,
                        generation: generation, startedAt: startedAt
                    )
                }
            }
        }
    }

    private func scheduleHideVerification(
        _ rung: HideRung,
        of running: NSRunningApplication,
        bundleID: String,
        fallback: NSRunningApplication?,
        generation: Int,
        startedAt: Date
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        if running.isTerminated || running.isHidden {
            let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
            log.notice("\(bundleID, privacy: .public) hidden, confirmed after \(elapsed)ms on rung \(rung.rawValue)")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + rung.settleTime) {
            [weak self, running, fallback] in
            guard let self, generation == self.switchGeneration else { return }
            let frontmost = NSWorkspace.shared.frontmostApplication
            let verdict = Self.hideVerdict(
                isTerminated: running.isTerminated,
                isHidden: running.isHidden,
                isFrontmost: frontmost?.processIdentifier == running.processIdentifier,
                rungsRemain: rung.next != nil
            )
            switch verdict {
            case .done:
                let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                self.log.notice("\(bundleID, privacy: .public) hidden, confirmed after \(elapsed)ms on rung \(rung.rawValue)")
            case .escalate:
                guard let next = rung.next else { return }
                self.attemptHide(
                    next, of: running, bundleID: bundleID, fallback: fallback,
                    generation: generation, startedAt: startedAt
                )
            case .leftVisible:
                self.log.error("could not hide \(bundleID, privacy: .public); it is no longer in front, leaving it")
            case .activateFallback:
                guard fallback != nil else {
                    // No beep. `activateFallback` sounds one when it has nowhere to go,
                    // which is the right signal for a hide the user asked for and did not
                    // get — but a replaced peek never had a return destination to begin
                    // with, and the newer peek's target is about to come forward
                    // regardless. Beeping here reports a failure the user cannot see and
                    // did not cause.
                    self.log.error("could not hide \(bundleID, privacy: .public); no return destination, leaving it to the newer switch")
                    return
                }
                self.log.error("could not hide \(bundleID, privacy: .public); activating fallback")
                self.activateFallback(
                    fallback, from: running, bundleID: bundleID, generation: generation
                )
            }
        }
    }

    private func setHiddenThroughAccessibility(pid: pid_t, bundleID: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)

        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            app, kAXHiddenAttribute as CFString, &settable
        ) == .success, settable.boolValue else {
            log.error("AXHidden is not writable for \(bundleID, privacy: .public)")
            return false
        }

        let result = AXUIElementSetAttributeValue(
            app, kAXHiddenAttribute as CFString, kCFBooleanTrue
        )
        guard result == .success else {
            log.error("AXHidden refused by \(bundleID, privacy: .public) error=\(result.rawValue)")
            return false
        }
        return true
    }

    /// Performs the target application's own Command-H menu item without posting a
    /// keyboard event. `AXMenuItemCmdModifiers == 0` distinguishes Hide Application
    /// from the adjacent Option-Command-H Hide Others command in every localization.
    private func pressStandardHideMenuItem(pid: pid_t, bundleID: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)

        guard let menuBar = elementValue(app, kAXMenuBarAttribute),
              let topLevelItems = elementArrayValue(menuBar, kAXChildrenAttribute),
              topLevelItems.count > 1,
              let appMenu = elementArrayValue(topLevelItems[1], kAXChildrenAttribute)?.first,
              let menuItems = elementArrayValue(appMenu, kAXChildrenAttribute)
        else {
            log.error("no application menu for \(bundleID, privacy: .public)")
            return false
        }

        guard let hideItem = menuItems.first(where: {
            // Check the shortcut key first so non-H menu items skip the second cross-process
            // modifiers IPC altogether.
            guard let character = stringValue($0, kAXMenuItemCmdCharAttribute),
                  character.caseInsensitiveCompare("h") == .orderedSame
            else { return false }
            return Self.isStandardHideShortcut(
                character: character,
                modifiers: intValue($0, kAXMenuItemCmdModifiersAttribute)
            )
        }) else {
            log.error("no standard Hide menu item for \(bundleID, privacy: .public)")
            return false
        }

        let result = AXUIElementPerformAction(hideItem, kAXPressAction as CFString)
        guard result == .success else {
            log.error("Hide menu action refused by \(bundleID, privacy: .public) error=\(result.rawValue)")
            return false
        }
        return true
    }

    /// Internal so regression tests pin the locale-independent menu matching rule.
    static func isStandardHideShortcut(character: String?, modifiers: Int?) -> Bool {
        character?.caseInsensitiveCompare("h") == .orderedSame && modifiers == 0
    }

    private func activateFallback(
        _ previous: NSRunningApplication?,
        from running: NSRunningApplication,
        bundleID: String,
        generation: Int
    ) {
        guard let previous,
              !previous.isTerminated,
              previous.processIdentifier != running.processIdentifier
        else {
            frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            log.error("could not hide \(bundleID, privacy: .public): no fallback application")
            NSSound.beep()
            return
        }

        let activationAccepted = previous.activate(options: [.activateAllWindows])
        frontmostBundleID = previous.bundleIdentifier
        log.info("fallback=\(previous.bundleIdentifier ?? "unknown", privacy: .public) activationAccepted=\(activationAccepted)")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, previous] in
            guard let self, generation == self.switchGeneration else { return }
            guard !previous.isTerminated else { return }
            let actual = NSWorkspace.shared.frontmostApplication
            guard actual?.processIdentifier != previous.processIdentifier else {
                self.log.info(
                    "return verified frontmost=\(previous.bundleIdentifier ?? "unknown", privacy: .public)"
                )
                return
            }

            guard let url = previous.bundleURL else {
                self.frontmostBundleID = actual?.bundleIdentifier
                self.log.error(
                    "return verification failed for \(previous.bundleIdentifier ?? "unknown", privacy: .public): no bundle URL"
                )
                return
            }

            self.openAndRaise(Resolved(url: url, bundleID: previous.bundleIdentifier)) {
                [weak self] application, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.frontmostBundleID =
                            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                        self.log.error(
                            "return retry failed: \(error.localizedDescription, privacy: .public)"
                        )
                    } else {
                        self.frontmostBundleID = application?.bundleIdentifier
                        self.log.info(
                            "return retried via workspace app=\(application?.bundleIdentifier ?? "unknown", privacy: .public)"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Hold to peek

    private func startPeek(_ id: UUID, resolved: Resolved?) {
        guard var session = peekSessions[id] else { return }
        guard let resolved else {
            log.error("cannot resolve peek target \(session.targetDescription, privacy: .public)")
            peekSessions[id] = nil
            if activePeekID == id { activePeekID = nil }
            NSSound.beep()
            return
        }

        // If the chord ended while LaunchServices was resolving the bundle, nothing has
        // been activated yet and there is nothing to undo. Most ordinary resolutions hit
        // the cache, but this makes a very fast tap deterministic even on a cold cache.
        guard !session.ended else {
            peekSessions[id] = nil
            return
        }

        session.resolved = resolved
        if let bundleID = resolved.bundleID {
            session.targetApplication = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID).first
            session.shouldDismissTarget =
                session.previousApplication?.bundleIdentifier != bundleID
            frontmostBundleID = bundleID
        } else if let previousURL = session.previousApplication?.bundleURL {
            session.shouldDismissTarget =
                previousURL.standardizedFileURL != resolved.url.standardizedFileURL
        }
        session.activationRequested = true
        peekSessions[id] = session

        openAndRaise(resolved) {
            [weak self] application, error in
            DispatchQueue.main.async {
                self?.peekActivationCompleted(id, application: application, error: error)
            }
        }
    }

    private func peekActivationCompleted(
        _ id: UUID, application: NSRunningApplication?, error: Error?
    ) {
        guard var session = peekSessions[id] else { return }
        session.activationCompleted = true
        if let application {
            session.targetApplication = application
            if session.previousApplication?.processIdentifier == application.processIdentifier {
                session.shouldDismissTarget = false
            }
        }
        peekSessions[id] = session

        if let error {
            log.error("peek open failed: \(error.localizedDescription, privacy: .public)")
            frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }

        // The common warm-app path gets here before the user releases the keys. A cold
        // app can get here afterwards; dismissing again here prevents its late activation
        // from jumping over the application we already restored.
        if session.ended {
            dismissPeek(session)
            peekSessions[id] = nil
        }
    }

    private func requestPeekEnd(_ id: UUID, restorePrevious: Bool) {
        guard var session = peekSessions[id], !session.ended else { return }
        session.ended = true
        session.restorePrevious = restorePrevious
        peekSessions[id] = session
        if activePeekID == id { activePeekID = nil }

        guard session.activationRequested else {
            // The resolver's main-thread callback will see that the session disappeared
            // and refrain from opening the application at all.
            peekSessions[id] = nil
            return
        }

        dismissPeek(session)
        if session.activationCompleted { peekSessions[id] = nil }
    }

    private func dismissPeek(_ session: PeekSession) {
        guard session.shouldDismissTarget else { return }

        // `hideApplication` clears the optimistic guess as part of hiding, which is right
        // for the two branches below that go on to set it themselves. The third — a
        // replaced peek whose successor has already finished and gone — sets nothing, and
        // would be left claiming nothing is in front. Kept here so it can be put back.
        let frontmostBeforeHide = frontmostBundleID

        // An older, slow launch must not hide a newer peek that targets the same app.
        let newerTargetsSameApplication: Bool = {
            guard let activePeekID, activePeekID != session.id,
                  let active = peekSessions[activePeekID], !active.ended else { return false }
            if let lhs = session.resolved?.bundleID, let rhs = active.resolved?.bundleID {
                return lhs == rhs
            }
            return session.targetDescription == active.targetDescription
        }()

        if !newerTargetsSameApplication {
            let target = session.targetApplication
                ?? session.resolved?.bundleID.flatMap {
                    NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
                }
            if let target, !target.isTerminated {
                hideApplication(
                    target,
                    bundleID: target.bundleIdentifier ?? session.targetDescription,
                    // Only offer a fallback when this peek is the one that owes the user
                    // their previous application back. A replaced peek is followed by the
                    // newer target being re-activated below, and a fallback here would
                    // race it.
                    fallback: session.restorePrevious ? session.previousApplication : nil,
                    // The session's own number, not the current one: a peek torn down
                    // long after a newer switch took over must not be able to yank focus
                    // away from it.
                    generation: session.generation
                )
            }
        }

        if session.restorePrevious {
            if let previous = session.previousApplication, !previous.isTerminated {
                previous.activate(options: [.activateAllWindows])
                frontmostBundleID = previous.bundleIdentifier
            } else {
                frontmostBundleID = nil
            }
        } else if let activePeekID, let active = peekSessions[activePeekID] {
            // A replaced cold launch may finish after the new peek is visible. Put the
            // current target back in front after hiding that stale application.
            if let current = active.targetApplication, !current.isTerminated {
                current.activate(options: [.activateAllWindows])
                frontmostBundleID = current.bundleIdentifier
            } else {
                // The hide above cleared the optimistic guess, which belonged to the
                // newer peek, not to the stale session being torn down here.
                frontmostBundleID = active.resolved?.bundleID
            }
        } else {
            frontmostBundleID = frontmostBeforeHide
        }

        log.info("ended peek for \(session.targetDescription, privacy: .public)")
    }

    // MARK: - Application activation

    /// Gives an already-running application the same semantic nudge as a Dock click.
    ///
    /// `openApplication(... activates: true)` can make a process own the menu bar without
    /// ordering any of its windows forward. WeChat is a repeat offender: the menu changes
    /// to Weixin while the previous Chrome window remains visible and inactive. Raising
    /// every existing window covers windows that are merely behind another application;
    /// the reopen Apple event covers applications whose last visible window was closed.
    private func openAndRaise(
        _ resolved: Resolved,
        completion: @escaping (NSRunningApplication?, Error?) -> Void
    ) {
        let running = runningApplication(for: resolved)
        var runningProcessIdentifier: pid_t?
        if let running, !running.isTerminated {
            runningProcessIdentifier = running.processIdentifier
            let accepted = running.activate(options: [.activateAllWindows])
            log.info(
                "raised running app \(resolved.bundleID ?? resolved.url.lastPathComponent, privacy: .public) accepted=\(accepted)"
            )
        }

        let configuration = Self.activationConfiguration(
            runningProcessIdentifier: runningProcessIdentifier
        )
        NSWorkspace.shared.openApplication(
            at: resolved.url, configuration: configuration, completionHandler: completion
        )
    }

    private func runningApplication(for resolved: Resolved) -> NSRunningApplication? {
        if let bundleID = resolved.bundleID {
            return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first { !$0.isTerminated }
        }
        let targetURL = resolved.url.standardizedFileURL
        return NSWorkspace.shared.runningApplications.first {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL == targetURL
        }
    }

    /// Internal for the regression tests: a warm launch must carry a reopen event, while
    /// a cold launch must retain LaunchServices' normal open-application event.
    static func activationConfiguration(
        runningProcessIdentifier: pid_t?
    ) -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        guard let pid = runningProcessIdentifier else { return configuration }

        let target = NSAppleEventDescriptor(processIdentifier: pid)
        configuration.appleEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        return configuration
    }

    // MARK: - Window cycling

    private static let cycleWindowAttributes: CFArray = [
        kAXMinimizedAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXMainAttribute as CFString,
        kAXFocusedAttribute as CFString,
    ] as CFArray

    private struct CycleWindowCandidate {
        let element: AXUIElement
        let isMain: Bool
        let isFocused: Bool
    }

    /// Raises the application's next window, rcmd-style.
    ///
    /// Returns false only when the accessibility API would not tell us enough to act, so
    /// the caller can fall back; a deliberate no-op (one window, nothing to cycle to)
    /// still returns true. No permission dance here — the event tap already requires
    /// accessibility trust, so if we are running at all, we have it.
    private func cycleWindows(pid: pid_t, bundleID: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        // Every call below is synchronous on the main thread, and a target that has
        // stopped answering — spinning beachball, stopped in a debugger — would hold
        // each one for the accessibility default of six seconds. That is long enough
        // for the system to decide our event tap is too slow and switch it off, which
        // takes the whole hyper key down with it. An application that is answering at
        // all answers well inside 300ms; one that is not falls through to a plain
        // activation, which is what the caller does with a `false` anyway.
        AXUIElementSetMessagingTimeout(app, 0.3)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement]
        else {
            log.error("no window list for \(bundleID, privacy: .public)")
            return false
        }

        var candidates: [CycleWindowCandidate] = []
        candidates.reserveCapacity(windows.count)
        for window in windows {
            var rawValues: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(
                window, Self.cycleWindowAttributes, [], &rawValues
            )
            if status == .success, let values = rawValues as? [Any], values.count == 4 {
                if (values[0] as? Bool) == true { continue }
                // Panels, sheets and popovers are not places to cycle to. But plenty of
                // ordinary windows answer nothing at all when asked for a subrole, so only a
                // window that positively claims to be something else is dropped.
                if let subrole = values[1] as? String, subrole != kAXStandardWindowSubrole {
                    continue
                }
                candidates.append(CycleWindowCandidate(
                    element: window,
                    isMain: (values[2] as? Bool) == true,
                    isFocused: (values[3] as? Bool) == true
                ))
            } else {
                if boolValue(window, kAXMinimizedAttribute) == true { continue }
                if let subrole = stringValue(window, kAXSubroleAttribute),
                   subrole != kAXStandardWindowSubrole {
                    continue
                }
                candidates.append(CycleWindowCandidate(
                    element: window,
                    isMain: boolValue(window, kAXMainAttribute) == true,
                    isFocused: boolValue(window, kAXFocusedAttribute) == true
                ))
            }
        }
        guard candidates.count > 1 else { return true }

        // `main` is the one the application considers its document window; `focused`
        // covers applications that keep the two apart. Neither being set is odd but
        // survivable — start from the end so the first window is what comes next.
        let current = candidates.firstIndex { $0.isMain }
            ?? candidates.firstIndex { $0.isFocused }
        let next = candidates[((current ?? candidates.count - 1) + 1) % candidates.count].element

        guard AXUIElementPerformAction(next, kAXRaiseAction as CFString) == .success else {
            log.error("raise refused by \(bundleID, privacy: .public)")
            return false
        }
        // Raising orders the window in front; making it main is what moves the
        // application's own idea of "the current window", and with it the menu bar.
        AXUIElementSetAttributeValue(next, kAXMainAttribute as CFString, kCFBooleanTrue)

        if HyperTap.shared.config.debug {
            let title = stringValue(next, kAXTitleAttribute) ?? "(untitled)"
            log.info("""
                cycled \(bundleID, privacy: .public) to \(title, privacy: .private) \
                (\(candidates.count, privacy: .public) windows)
                """)
        } else {
            log.info("cycled \(bundleID, privacy: .public) (\(candidates.count, privacy: .public) windows)")
        }
        return true
    }

    private func boolValue(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? Bool
    }

    private func stringValue(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    private func intValue(_ element: AXUIElement, _ attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let number = value as? NSNumber
        else { return nil }
        return number.intValue
    }

    private func elementValue(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private func elementArrayValue(
        _ element: AXUIElement, _ attribute: String
    ) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? [AXUIElement]
    }

    private func resolve(_ target: LaunchTarget) -> Resolved? {
        let key = target.description
        if let hit = cache[key], FileManager.default.fileExists(atPath: hit.url.path) { return hit }

        let url: URL?
        switch target {
        case .path(let raw):
            let candidate = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            url = FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        case .bundleID(let id):
            url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        case .action:
            // Built-in actions never reach here — `HyperTap` routes them itself.
            url = nil
        }

        guard let url else { return nil }
        let resolved = Resolved(url: url, bundleID: AppCatalog.bundleIdentifier(at: url))
        cache[key] = resolved
        return resolved
    }
}
