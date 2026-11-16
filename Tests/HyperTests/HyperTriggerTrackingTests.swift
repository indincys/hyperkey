import XCTest
@testable import Hyper

/// Pins how hardware Caps Lock reports are matched to their delayed F19 events, when the
/// hardware is trusted to drive holds, and how another program's keystrokes are told
/// apart from the user's.
final class HyperTriggerTrackingTests: XCTestCase {
    // MARK: - Echo ledger

    func testAnF19EventAfterAHardwarePressIsItsEcho() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 10, handled: true)
        XCTAssertEqual(ledger.consumeDown(at: 10.12), true)
        // Consumed: the same press does not vouch for a second event.
        XCTAssertNil(ledger.consumeDown(at: 10.13))
    }

    func testAnF19EventWithNoHardwarePressIsNotAnEcho() {
        var ledger = TriggerEchoLedger()
        XCTAssertNil(ledger.consumeDown(at: 1))
        XCTAssertFalse(ledger.consumeUp(at: 1))
    }

    /// The case counting exists for: tap twice quickly and the first tap's F19 key-up
    /// lands after the second tap is already down. It must be recognised as an echo, so
    /// that it does not end the second hold.
    func testAQuickDoubleTapMatchesEachEchoToItsOwnPress() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 0, handled: true)      // tap 1 down
        ledger.recordHardwareUp(at: 0.05)                    // tap 1 up
        ledger.recordHardwareDown(at: 0.09, handled: true)   // tap 2 down
        XCTAssertEqual(ledger.consumeDown(at: 0.13), true)   // tap 1's F19 down
        XCTAssertTrue(ledger.consumeUp(at: 0.18))            // tap 1's F19 up — an echo, not tap 2's release
        XCTAssertEqual(ledger.consumeDown(at: 0.22), true)   // tap 2's F19 down
        XCTAssertFalse(ledger.consumeUp(at: 0.25))           // nothing the hardware released yet
    }

    /// Echoes get lost — that is the whole problem — so a stale entry must not label
    /// some unrelated event much later.
    func testUnmatchedHardwareReportsExpire() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 0, handled: true)
        ledger.recordHardwareUp(at: 0)
        let later = TriggerEchoLedger.expiry + 0.01
        XCTAssertNil(ledger.consumeDown(at: later))
        XCTAssertFalse(ledger.consumeUp(at: later))
    }

    func testClearForgetsEverythingInFlight() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 0, handled: true)
        ledger.clear()
        XCTAssertNil(ledger.consumeDown(at: 0.1))
    }

    /// The bug review caught: a quick tap the hardware already started *and* ended, whose
    /// F19 echo then arrived, was replayed as a fresh press — the tap action fired twice
    /// and a phantom hold opened. The echo must say the press was already handled.
    func testTheEchoOfAPressThatAlreadyHadItsHoldSaysSo() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 0, handled: true)
        ledger.recordHardwareUp(at: 0.06)
        XCTAssertEqual(ledger.consumeDown(at: 0.12), true, "handled: must not start another hold")
        XCTAssertTrue(ledger.consumeUp(at: 0.18))
    }

    /// A press the hardware saw but did not act on — the one that earns trust, or one
    /// made while paused — is reported as unhandled, so the caller can decide.
    func testAnUnhandledPressIsReportedAsSuch() {
        var ledger = TriggerEchoLedger()
        ledger.recordHardwareDown(at: 0, handled: false)
        XCTAssertEqual(ledger.consumeDown(at: 0.12), false)
    }

    // MARK: - Trust

    /// A channel that never fires would make the hyper key do nothing at all, so the
    /// hardware starts untrusted and earns it with a confirmed press.
    func testHardwareStartsUntrustedAndIsTrustedAfterAConfirmedPress() {
        var trust = HardwareTriggerTrust()
        XCTAssertFalse(trust.isTrusted)
        XCTAssertTrue(trust.confirm())
        XCTAssertTrue(trust.isTrusted)
        XCTAssertFalse(trust.confirm(), "only the first confirmation is news")
    }

    func testRepeatedUnreportedPressesWithdrawTrust() {
        var trust = HardwareTriggerTrust()
        _ = trust.confirm()
        for _ in 1..<HardwareTriggerTrust.missesToWithdraw {
            XCTAssertFalse(trust.miss())
            XCTAssertTrue(trust.isTrusted)
        }
        XCTAssertTrue(trust.miss())
        XCTAssertFalse(trust.isTrusted)
    }

    /// A single trigger from a device the hardware cannot see — a macro pad — must not
    /// cost the keyboard its hardware tracking.
    func testAConfirmedPressResetsTheMissCount() {
        var trust = HardwareTriggerTrust()
        _ = trust.confirm()
        for _ in 1..<HardwareTriggerTrust.missesToWithdraw { _ = trust.miss() }
        _ = trust.confirm()
        XCTAssertFalse(trust.miss())
        XCTAssertTrue(trust.isTrusted)
    }

    func testMissesBeforeTrustChangeNothing() {
        var trust = HardwareTriggerTrust()
        XCTAssertFalse(trust.miss())
        XCTAssertFalse(trust.isTrusted)
    }

    // MARK: - Another program's keystrokes

    func testKeystrokesFromAnotherProcessAreForeign() {
        XCTAssertTrue(SyntheticInputPolicy.isForeign(sourcePID: 4242, ownPID: 100, hardwarePID: 0))
    }

    func testHardwareAndOurOwnKeystrokesAreNotForeign() {
        XCTAssertFalse(SyntheticInputPolicy.isForeign(sourcePID: 0, ownPID: 100, hardwarePID: 0))
        XCTAssertFalse(SyntheticInputPolicy.isForeign(sourcePID: 100, ownPID: 100, hardwarePID: 0))
    }

    /// If hardware events turn out to carry some other PID, the learnt value is what
    /// counts — otherwise the user's own typing would all be classed as foreign.
    func testALearntHardwarePIDIsNotForeign() {
        XCTAssertFalse(SyntheticInputPolicy.isForeign(sourcePID: 77, ownPID: 100, hardwarePID: 77))
        XCTAssertTrue(SyntheticInputPolicy.isForeign(sourcePID: 0, ownPID: 100, hardwarePID: 77))
    }

    /// An unattended automation typing while Hyper wrongly believes Caps Lock is held
    /// must get its keystrokes through untouched — only the hardware saying "a person is
    /// holding it right now" lets them join a hold.
    func testForeignKeystrokesJoinAHoldOnlyWhenTheHardwareConfirmsIt() {
        XCTAssertTrue(SyntheticInputPolicy.foreignKeyJoinsHold(physicalKeyDown: true))
        XCTAssertFalse(SyntheticInputPolicy.foreignKeyJoinsHold(physicalKeyDown: false))
        XCTAssertFalse(SyntheticInputPolicy.foreignKeyJoinsHold(physicalKeyDown: nil))
    }
}
