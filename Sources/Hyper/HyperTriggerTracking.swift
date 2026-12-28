import Foundation

/// Matches each Caps Lock press the keyboard reported to the F19 key event macOS delivers
/// for it 100–150ms later — its "echo".
///
/// Once holds are driven by the hardware (`PhysicalTriggerMonitor`), the F19 events still
/// arrive, late, and each has to be recognised for what it is. Most importantly a release
/// echo must never end the *next* hold: tap Caps Lock twice quickly and the first tap's
/// F19 key-up can land after the second tap is already down. Counting, rather than a time
/// window alone, is what tells the two apart.
///
/// Echoes can also be lost — that is the whole reason this exists — so entries expire.
/// A lost echo then costs nothing; a stale entry would mislabel some later event.
struct TriggerEchoLedger {
    static let expiry: TimeInterval = 1.5

    private struct Down {
        let time: TimeInterval
        let handled: Bool
    }

    private var downs: [Down] = []
    private var ups: [TimeInterval] = []

    /// `handled` says whether this press already started a hold of its own. Its echo
    /// must then do nothing at all — not even when it arrives after a quick tap has
    /// already been released, which is exactly when treating it as a fresh press used to
    /// fire the tap action a second time and open a phantom hold.
    mutating func recordHardwareDown(at time: TimeInterval, handled: Bool) {
        if !downs.isEmpty, downs.count >= 8 || time - downs[0].time > Self.expiry {
            downs.removeAll { time - $0.time > Self.expiry }
        }
        downs.append(Down(time: time, handled: handled))
    }

    mutating func recordHardwareUp(at time: TimeInterval) {
        if !ups.isEmpty, ups.count >= 8 || time - ups[0] > Self.expiry {
            ups.removeAll { time - $0 > Self.expiry }
        }
        ups.append(time)
    }

    /// Whether an F19 key-down arriving now is the echo of a press the hardware already
    /// reported — `nil` if not, otherwise whether that press was handled. Consumes it.
    mutating func consumeDown(at time: TimeInterval) -> Bool? {
        downs.removeAll { time - $0.time > Self.expiry }
        guard !downs.isEmpty else { return nil }
        return downs.removeFirst().handled
    }

    /// Whether an F19 key-up arriving now is the echo of a release the hardware already
    /// reported. Consumes that release if so.
    mutating func consumeUp(at time: TimeInterval) -> Bool {
        Self.consume(&ups, at: time)
    }

    mutating func clear() {
        downs.removeAll(keepingCapacity: true)
        ups.removeAll(keepingCapacity: true)
    }

    private static func consume(_ entries: inout [TimeInterval], at time: TimeInterval) -> Bool {
        entries.removeAll { time - $0 > expiry }
        guard !entries.isEmpty else { return false }
        entries.removeFirst()
        return true
    }
}

/// Whether the keyboards' own reports have earned the right to start and end holds.
///
/// Listening can succeed and still be useless: a trigger sent by something the HID layer
/// cannot see (a macro pad, a virtual keyboard, another app posting F19), or a keyboard
/// that reports Caps Lock in a way the callbacks miss. Driving holds from a channel that
/// never fires would make the hyper key do nothing at all — worse than the problem it
/// solves. So trust is *earned*: a press only counts once its F19 echo has followed a
/// hardware report, and it is *withdrawn* after repeated F19 presses the hardware did not
/// report. Until then, and after that, holds run on the event stream exactly as before.
struct HardwareTriggerTrust {
    static let missesToWithdraw = 3

    private(set) var isTrusted = false
    private var consecutiveMisses = 0

    /// An F19 press whose hardware report came first. Returns true when this is what
    /// newly earned trust.
    mutating func confirm() -> Bool {
        consecutiveMisses = 0
        guard !isTrusted else { return false }
        isTrusted = true
        return true
    }

    /// An F19 press the hardware said nothing about. Returns true when this is what
    /// withdrew trust.
    mutating func miss() -> Bool {
        guard isTrusted else { return false }
        consecutiveMisses += 1
        guard consecutiveMisses >= Self.missesToWithdraw else { return false }
        isTrusted = false
        consecutiveMisses = 0
        return true
    }
}

/// Telling a person's keystrokes from another program's.
///
/// Hyper's job is to turn *the user's* Caps Lock + key into a chord. Keystrokes another
/// program synthesizes — an automation typing unattended at night, a text expander, a
/// remote-control tool — are not the user's, and nothing about them should depend on
/// whether Hyper happens to believe Caps Lock is held. Before this, a hold left latched
/// by one lost key-up turned an unattended automation's typing into ⌘⌃⌥⇧ shortcuts and
/// application switches for as long as it lasted, with nobody there to notice.
enum SyntheticInputPolicy {
    /// Whether an event came from another process rather than from a keyboard.
    ///
    /// Hardware events carry a source PID of 0; posted events carry the poster's.
    /// `hardwarePID` defaults to that and is re-learnt from a trigger event the hardware
    /// has vouched for, so a system where hardware events look different does not end up
    /// classifying the user's own typing as foreign.
    static func isForeign(sourcePID: Int64, ownPID: Int64, hardwarePID: Int64) -> Bool {
        sourcePID != hardwarePID && sourcePID != ownPID
    }

    /// Whether a foreign keystroke may be read as part of the current hold.
    ///
    /// Only when the hardware itself confirms that Caps Lock is being held — a person is
    /// at the keyboard doing this on purpose. Anything less, including "cannot tell",
    /// and the keystroke goes through exactly as its program sent it.
    static func foreignKeyJoinsHold(physicalKeyDown: Bool?) -> Bool {
        physicalKeyDown == true
    }
}
