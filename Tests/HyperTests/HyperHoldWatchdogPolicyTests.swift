import XCTest
@testable import Hyper

final class HyperHoldWatchdogPolicyTests: XCTestCase {
    func testPhysicalDownKeepsLongHoldAlive() {
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: true, heldFor: 0.4))
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: HyperHoldWatchdogPolicy.absoluteHoldLimit - 1
        ))
    }

    /// A HID element latched at 1 by a device that disappeared mid-press reports a
    /// perfectly readable "down" forever. The ceiling is what stops that from latching
    /// four modifiers for the rest of the session.
    func testReadableDownStateStillReleasesAtTheAbsoluteCeiling() {
        let limit = HyperHoldWatchdogPolicy.absoluteHoldLimit

        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: limit - 0.01
        ))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: true, heldFor: limit))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: limit + 60
        ))
    }

    /// Peek's contract is "it stays up as long as you hold the keys", so the ordinary
    /// ceiling would hide the window out from under someone still reading it.
    func testAnActivePeekGetsALongerLeashThanAnOrdinaryHold() {
        let ordinary = HyperHoldWatchdogPolicy.absoluteHoldLimit

        XCTAssertGreaterThan(HyperHoldWatchdogPolicy.peekHoldLimit, ordinary)
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: ordinary + 1, peekActive: true
        ))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: ordinary + 1, peekActive: false
        ))
    }

    /// The peek leash is longer, not infinite — a latched HID element during a peek is
    /// the same hazard as during any other hold.
    func testEvenAPeekIsReleasedAtItsOwnCeiling() {
        let limit = HyperHoldWatchdogPolicy.peekHoldLimit

        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: limit - 0.01, peekActive: true
        ))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: limit, peekActive: true
        ))
    }

    /// A peek does not extend the fallback for an unreadable state: that timeout is
    /// about not trusting a guess, and holding a peek does not make the guess better.
    func testPeekDoesNotExtendTheUnknownStateFallback() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: nil,
            heldFor: HyperHoldWatchdogPolicy.unknownStateTimeout,
            peekActive: true
        ))
    }

    func testHoldLimitSelectsTheCeilingForTheCaller() {
        XCTAssertEqual(
            HyperHoldWatchdogPolicy.holdLimit(peekActive: false),
            HyperHoldWatchdogPolicy.absoluteHoldLimit
        )
        XCTAssertEqual(
            HyperHoldWatchdogPolicy.holdLimit(peekActive: true),
            HyperHoldWatchdogPolicy.peekHoldLimit
        )
    }

    /// The ceiling sits above the unknown-state fallback, so an unreadable state is
    /// still the first thing to give up on.
    func testAbsoluteCeilingSitsAboveTheUnknownStateFallback() {
        XCTAssertGreaterThan(
            HyperHoldWatchdogPolicy.absoluteHoldLimit,
            HyperHoldWatchdogPolicy.unknownStateTimeout
        )
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: nil, heldFor: HyperHoldWatchdogPolicy.absoluteHoldLimit
        ))
    }

    func testPhysicalUpReleasesAtFirstWatchdogTick() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: false, heldFor: 0.4))
    }

    func testUnavailableRawStateHasBoundedFallback() {
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: nil, heldFor: 0.4))
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: nil, heldFor: 9.99))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: nil, heldFor: 10))
    }

    /// The reported bug: the window server kept F19 latched "down" after a lost key-up,
    /// and every ordinary letter was adopted into a hyper hold. Raw HID saying "up" must
    /// veto that reading.
    func testStaleEventStateIsVetoedByReadableRawHID() {
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: false, eventStateDistrusted: false
        ))
    }

    func testGenuineEarlyChordIsStillAdopted() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: true, eventStateDistrusted: false
        ))
        // Raw HID is the stronger witness: a genuine press is adopted even after the
        // event state was caught lying earlier.
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: true, eventStateDistrusted: true
        ))
    }

    func testUnreadableRawHIDFallsBackToEventStateUntilItIsCaughtLying() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: nil, eventStateDistrusted: false
        ))
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
            eventStateDown: true, physicalKeyDown: nil, eventStateDistrusted: true
        ))
    }

    func testNothingIsAdoptedWhenTheEventStateSaysUp() {
        for physical: Bool? in [true, false, nil] {
            XCTAssertFalse(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
                eventStateDown: false, physicalKeyDown: physical, eventStateDistrusted: false
            ))
        }
    }

    /// With raw HID unreadable, a hold adopted on a stale reading used to last the full
    /// unknown-state timeout. Its trigger key-down never arriving is the tell.
    func testAdoptedHoldWithoutItsTriggerEventIsReleasedQuickly() {
        let grace = HyperHoldWatchdogPolicy.pendingTriggerGrace
        XCTAssertLessThan(grace, HyperHoldWatchdogPolicy.unknownStateTimeout)

        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: nil, heldFor: grace - 0.01, awaitingTriggerEvent: true
        ))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: nil, heldFor: grace, awaitingTriggerEvent: true
        ))
        // Once the trigger event has arrived, the ordinary fallback applies again.
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: nil, heldFor: grace, awaitingTriggerEvent: false
        ))
    }

    /// A readable "down" means the key is probably pressed and its event merely late,
    /// so it earns more patience than the bare grace period.
    func testAwaitingTriggerGivesAReadableDownStateMorePatience() {
        let grace = HyperHoldWatchdogPolicy.pendingTriggerGrace
        let hard = HyperHoldWatchdogPolicy.pendingTriggerHardLimit
        XCTAssertGreaterThan(hard, grace)
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: (grace + hard) / 2, awaitingTriggerEvent: true
        ))
    }

    /// But not unlimited patience: an adopted hold whose trigger event never arrives was
    /// adopted on readings that lied, raw HID included. Trusting that "down" used to keep
    /// the hold — and every keystroke typed into it — alive until the absolute ceiling.
    func testAdoptedHoldIsReleasedAtTheHardLimitEvenIfRawHIDSaysDown() {
        let hard = HyperHoldWatchdogPolicy.pendingTriggerHardLimit
        XCTAssertLessThan(hard, HyperHoldWatchdogPolicy.unknownStateTimeout)
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: hard - 0.01, awaitingTriggerEvent: true
        ))
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: hard, awaitingTriggerEvent: true
        ))
        // A hold whose trigger did arrive is unaffected.
        XCTAssertFalse(HyperHoldWatchdogPolicy.shouldRelease(
            physicalKeyDown: true, heldFor: hard, awaitingTriggerEvent: false
        ))
    }

    /// The logs showed four holds kept alive by a stale raw "down" for the whole 30s
    /// ceiling, the keyboard unusable for all of it. The ceiling has to be short enough
    /// that even its worst case is a hiccup, not an outage.
    func testAbsoluteCeilingIsShortEnoughToBeAHiccupNotAnOutage() {
        XCTAssertLessThanOrEqual(HyperHoldWatchdogPolicy.absoluteHoldLimit, 15)
        XCTAssertTrue(HyperHoldWatchdogPolicy.shouldRelease(physicalKeyDown: true, heldFor: 15))
    }

    // MARK: - Adoption suspension

    /// Once a hold had to be ended abnormally, early adoption stays off until a genuine
    /// trigger event — otherwise two latched readings that agree with each other would
    /// adopt a fresh hold on every single keystroke.
    func testSuspendedAdoptionOverridesEveryReading() {
        for physical: Bool? in [true, false, nil] {
            for distrusted in [true, false] {
                XCTAssertFalse(HyperHoldWatchdogPolicy.shouldAdoptPendingHold(
                    eventStateDown: true, physicalKeyDown: physical,
                    eventStateDistrusted: distrusted, adoptionSuspended: true
                ))
            }
        }
    }

    // MARK: - Secure input

    /// Secure input switching on mid-hold hides the trigger key-up from the tap, so the
    /// hold cannot be trusted from that moment on.
    func testSecureInputSwitchingOnMidHoldEndsIt() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.secureInputInterrupted(atPress: false, now: true))
    }

    /// Already on at the press means the tap evidently sees these events — and an app
    /// that holds secure input for good must not take Hyper away entirely.
    func testSecureInputAlreadyOnAtThePressDoesNotEndTheHold() {
        XCTAssertFalse(HyperHoldWatchdogPolicy.secureInputInterrupted(atPress: true, now: true))
        XCTAssertFalse(HyperHoldWatchdogPolicy.secureInputInterrupted(atPress: true, now: false))
        XCTAssertFalse(HyperHoldWatchdogPolicy.secureInputInterrupted(atPress: false, now: false))
    }

    // MARK: - Per-keystroke recheck

    func testKeystrokeEndsAHoldThatRawHIDSaysIsOver() {
        XCTAssertTrue(HyperHoldWatchdogPolicy.keystrokeEndsHold(
            physicalKeyDown: false, heldFor: 0.4, minimumAge: 0.4
        ))
    }

    /// Never stricter than the watchdog: a young hold is left to its own key-up, so a
    /// trigger from a device without readable elements keeps its quick chords.
    func testKeystrokeNeverEndsAYoungHold() {
        XCTAssertFalse(HyperHoldWatchdogPolicy.keystrokeEndsHold(
            physicalKeyDown: false, heldFor: 0.39, minimumAge: 0.4
        ))
    }

    func testKeystrokeKeepsAHoldThatRawHIDSaysIsLiveOrCannotSee() {
        for physical: Bool? in [true, nil] {
            XCTAssertFalse(HyperHoldWatchdogPolicy.keystrokeEndsHold(
                physicalKeyDown: physical, heldFor: 5, minimumAge: 0.4
            ))
        }
    }

    // MARK: - Orphaned key-downs

    /// Auto-repeat of a key whose press was swallowed is the same press: eaten, or the
    /// key would start typing after the user lets go of hyper first.
    func testAutorepeatOfASwallowedKeyIsStillSwallowed() {
        XCTAssertEqual(HyperHoldWatchdogPolicy.orphanKeyDown(isAutorepeat: true), .swallow)
    }

    /// A fresh press means the release we were waiting for was lost; eating it would make
    /// an ordinary letter silently vanish.
    func testAFreshPressOfAnOrphanedKeyGetsThrough() {
        XCTAssertEqual(HyperHoldWatchdogPolicy.orphanKeyDown(isAutorepeat: false), .forgetAndPass)
    }
}
