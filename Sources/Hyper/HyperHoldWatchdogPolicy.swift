import Foundation

/// Pure decision layer for the stuck-Hyper safety watchdog.
///
/// Keeping this separate from the event tap makes the safety contract executable in
/// tests: a readable physical down state must keep an arbitrarily long hold alive; a
/// readable up state releases immediately; missing raw-HID access gets a finite grace
/// period rather than being mistaken for a key-up.
enum HyperHoldWatchdogPolicy {
    static let unknownStateTimeout: TimeInterval = 10

    /// The ceiling that applies even to a confidently readable "still down".
    ///
    /// A readable down state is trusted, but it is not infallible: a HID element can
    /// latch at 1 and stay there when a device is yanked mid-press or a Bluetooth
    /// keyboard drops out while the key is held, and the raw element has no key-up to
    /// send. That reads as an honest, indefinite hold — four modifiers latched and every
    /// keystroke eaten as part of a chord, with no way out but quitting the app.
    ///
    /// 15 seconds is far past any ordinary hold. It used to be 30, and the logs showed
    /// what that costs: four holds in two days whose trigger key-up never arrived, each
    /// kept alive by a raw HID reading of "down" for the full 30 seconds — half a minute
    /// in which every letter went out as ⌘⌃⌥⇧+letter and nothing could be typed.
    /// Releasing a genuine hold early costs the user one repeated press; a stale one
    /// costs them the keyboard. The ceiling is the last line, not the first: secure
    /// input and the per-keystroke recheck in `HyperTap` end most stale holds long
    /// before it.
    static let absoluteHoldLimit: TimeInterval = 15

    /// The same ceiling while a peek is on screen.
    ///
    /// Peek's whole contract is "it stays up as long as you hold the keys" — the user is
    /// *reading* the application they pulled forward, and half a minute of that is not
    /// unusual. Cutting them off at 30s would hide the window mid-sentence and put the
    /// previous application back, which reads as the feature breaking rather than as a
    /// safety net. The ceiling is still there, four times further out, because a latched
    /// HID element during a peek is the same hazard as during any other hold.
    static let peekHoldLimit: TimeInterval = 120

    static func holdLimit(peekActive: Bool) -> TimeInterval {
        peekActive ? peekHoldLimit : absoluteHoldLimit
    }

    /// How long a hold adopted ahead of its trigger event may wait for that event.
    ///
    /// The real key-down lags the physical press by 100–150ms. A hold that has gone
    /// longer without it was adopted on a reading that lied, and with raw HID unreadable
    /// nothing else would end it before `unknownStateTimeout` — ten seconds in which
    /// every keystroke is eaten as a chord.
    static let pendingTriggerGrace: TimeInterval = 0.35

    /// The same wait when raw HID *does* say the key is down.
    ///
    /// A readable "down" earns a little more patience — the event may just be late under
    /// load — but not unlimited patience. The adoption exists to shave 100–150ms off a
    /// chord; the trigger event is guaranteed to follow a genuine press, and a hold whose
    /// event still has not shown up a full second later was adopted on two readings that
    /// both lied. Trusting raw HID here without a bound is what let one stale element keep
    /// an adopted hold — and every keystroke inside it — alive until the absolute ceiling.
    static let pendingTriggerHardLimit: TimeInterval = 1.0

    static func shouldRelease(
        physicalKeyDown: Bool?, heldFor: TimeInterval, peekActive: Bool = false,
        awaitingTriggerEvent: Bool = false
    ) -> Bool {
        if heldFor >= holdLimit(peekActive: peekActive) { return true }
        if awaitingTriggerEvent {
            if heldFor >= pendingTriggerHardLimit { return true }
            if physicalKeyDown != true, heldFor >= pendingTriggerGrace { return true }
        }
        switch physicalKeyDown {
        case true: return false
        case false: return true
        case nil: return heldFor >= unknownStateTimeout
        }
    }

    /// Whether a keystroke that arrives with no hold active should start one because
    /// the trigger looks physically down already (see `HyperTap.adoptPendingHold`).
    ///
    /// `eventStateDown` is `CGEventSource.keyState(F19)`, and it can latch at "down"
    /// for good: one lost F19 key-up in the window server and it says the key is held
    /// until the next real press clears it. Trusted alone, that turned every letter into
    /// a hyper chord — bound ones switched applications, the rest went out wearing
    /// ⌘⌃⌥⇧ — so nothing could be typed. The watchdog let go after 400ms each time, and
    /// the next keystroke adopted a fresh hold off the same stale reading.
    ///
    /// So the raw HID element, which sits below the remap and sees Caps Lock itself,
    /// gets the final word whenever it is readable. Only when it is not does the event
    /// state decide alone, and not even then once it has been caught lying.
    ///
    /// `adoptionSuspended` overrides all of it. It is set whenever a hold had to be ended
    /// abnormally, and cleared only by a genuine trigger event. Without it, a raw element
    /// latched at 1 plus a latched event state agree with each other on every keystroke,
    /// and each letter the user types adopts a fresh hold that the watchdog then has to
    /// unwind — the keyboard looks dead indefinitely, not just for one hold. Adoption is a
    /// latency optimisation; it is never worth that.
    static func shouldAdoptPendingHold(
        eventStateDown: Bool, physicalKeyDown: Bool?, eventStateDistrusted: Bool,
        adoptionSuspended: Bool = false
    ) -> Bool {
        guard eventStateDown, !adoptionSuspended else { return false }
        switch physicalKeyDown {
        case true: return true
        case false: return false
        case nil: return !eventStateDistrusted
        }
    }

    // MARK: - Secure input

    /// Whether secure event input switching on mid-hold means the hold must end now.
    ///
    /// **This is the most likely way a trigger key-up goes missing.** While any process
    /// holds secure event input — a password field, a sudo prompt, Terminal's Secure
    /// Keyboard Entry, a password manager — key events are not delivered to event taps
    /// at all. Press Caps Lock, land in such a field (very often *because* the Hyper chord
    /// just switched to that app), let go: the F19 key-up is simply never seen, and the
    /// raw HID element can stay frozen at its last value for the same reason. Meanwhile
    /// ⌘⌃⌥⇧ stay latched in the very field the user is typing a password into, and once
    /// secure input ends every keystroke is read as part of a hold that ended long ago.
    ///
    /// Only the transition counts. Secure input already on when the hold started means
    /// the tap evidently *is* receiving these events (it saw the trigger), so it says
    /// nothing about this hold. Some application holding secure input for good is a known
    /// macOS failure, and ending every hold under it would take Hyper away for no reason.
    static func secureInputInterrupted(atPress: Bool, now: @autoclosure () -> Bool) -> Bool {
        !atPress && now()
    }

    // MARK: - Per-keystroke recheck

    /// Whether an ordinary key arriving mid-hold should first end that hold, because raw
    /// HID says the trigger is already up.
    ///
    /// The watchdog asks the same question, but only on its own tick; a stale hold eats
    /// every keystroke that lands before the next one. Asking again when the keystroke
    /// arrives closes that gap. The minimum age keeps this exactly as strict as the
    /// watchdog and no stricter: a hold younger than the first tick is never cut short on
    /// a raw reading alone, so a trigger sent by a device whose elements are not readable
    /// — a virtual keyboard, a macro pad — still gets its quick chords.
    static func keystrokeEndsHold(physicalKeyDown: Bool?, heldFor: TimeInterval,
                                  minimumAge: TimeInterval) -> Bool {
        physicalKeyDown == false && heldFor >= minimumAge
    }

    // MARK: - Orphaned key-downs

    /// What to do with a key-down for a key whose swallowed press never saw its release.
    enum OrphanKeyDown: Equatable {
        /// Auto-repeat of the key whose press was swallowed: still the same press, eat it.
        case swallow
        /// A fresh press: the release we were waiting to eat was lost. Forget it and let
        /// this keystroke through — otherwise an ordinary letter silently vanishes.
        case forgetAndPass
    }

    static func orphanKeyDown(isAutorepeat: Bool) -> OrphanKeyDown {
        isAutorepeat ? .swallow : .forgetAndPass
    }
}
