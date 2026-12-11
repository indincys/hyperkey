import Carbon
import XCTest
@testable import Hyper

final class LaunchIntentTests: XCTestCase {
    func testOrdinaryOpenApplicationEventIsAUserLaunch() {
        XCTAssertEqual(LaunchIntent.classify(event: applicationEvent(), arguments: []), .user)
    }

    func testLoginItemLaunchPropertyKeepsStartupUnattended() {
        let event = applicationEvent()
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem),
                       forKeyword: keyAEPropData)
        XCTAssertEqual(LaunchIntent.classify(event: event, arguments: []), .unattended)
    }

    func testDirectLoginItemParameterStillKeepsStartupUnattended() {
        let event = applicationEvent()
        event.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsLogInItem)
        XCTAssertEqual(LaunchIntent.classify(event: event, arguments: []), .unattended)
    }

    func testMarkedReopenIsRecognizedWithoutSuppressingAnOrdinaryReopen() {
        let reopen = applicationEvent(kAEReopenApplication)
        XCTAssertFalse(LaunchIntent.isLoginItemEvent(reopen))
        reopen.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem),
                        forKeyword: keyAEPropData)
        XCTAssertTrue(LaunchIntent.isLoginItemEvent(reopen))
    }

    func testLaunchWithNoOpenApplicationEventWaitsForTheUser() {
        XCTAssertEqual(LaunchIntent.classify(event: nil, arguments: []), .unattended)
    }

    func testBackgroundArgumentTakesPriorityOverOpenApplicationEvent() {
        XCTAssertEqual(
            LaunchIntent.classify(
                event: applicationEvent(),
                arguments: [LaunchIntent.backgroundArgument]
            ),
            .unattended
        )
    }

    func testUnrelatedArgumentsDoNotChangeTheAnswer() {
        XCTAssertEqual(
            LaunchIntent.classify(
                event: applicationEvent(),
                arguments: ["/Applications/Hyper.app/Contents/MacOS/Hyper", "-psn_0_1234"]
            ),
            .user
        )
    }

    /// The argument crosses a shell and `open --args` before it arrives, so it has to be a
    /// single token that survives that trip unquoted.
    func testTheBackgroundArgumentSurvivesTheShell() {
        XCTAssertEqual(LaunchIntent.backgroundArgument, "--hyper-background-launch")
        XCTAssertFalse(LaunchIntent.backgroundArgument.contains(" "))
        XCTAssertTrue(LaunchIntent.backgroundArgument.hasPrefix("--"))
    }

    func testTheDescriptionNamesTheTwoOutcomes() {
        XCTAssertEqual(LaunchIntent.user.description, "user")
        XCTAssertEqual(LaunchIntent.unattended.description, "unattended")
    }

    private func applicationEvent(_ id: AEEventID = kAEOpenApplication) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: kCoreEventClass,
            eventID: id,
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
    }
}
