import Foundation
import IOKit.pwr_mgt
import XCTest
@testable import TailRemote

@MainActor
final class PlatformPowerTests: XCTestCase {
    private enum Event: Equatable {
        case declare(inputID: IOPMAssertionID, outputID: IOPMAssertionID)
        case createDisplaySleep(outputID: IOPMAssertionID)
        case release(id: IOPMAssertionID)
    }

    @MainActor
    private final class Harness {
        var currentTime: TimeInterval = 100.0
        var events: [Event] = []
        var scheduledTimers: [(fireAt: TimeInterval, cancelled: Bool, action: @MainActor () -> Void)] = []
        var nextDeclareIDs: [IOPMAssertionID] = []
        var nextDeclareResults: [IOReturn] = []
        var nextDisplaySleepIDs: [IOPMAssertionID] = []
        var nextDisplaySleepResults: [IOReturn] = []

        lazy var power: PlatformPower = PlatformPower(
            declareUserActivity: { [unowned self] userType, assertionID in
                XCTAssertEqual(userType, kIOPMUserActiveLocal)
                let inputID = assertionID
                let result = self.nextDeclareResults.isEmpty ? kIOReturnSuccess : self.nextDeclareResults.removeFirst()
                if result == kIOReturnSuccess, !self.nextDeclareIDs.isEmpty {
                    assertionID = self.nextDeclareIDs.removeFirst()
                }
                self.events.append(.declare(inputID: inputID, outputID: assertionID))
                return result
            },
            createDisplaySleepAssertion: { [unowned self] assertionID in
                let result = self.nextDisplaySleepResults.isEmpty ? kIOReturnSuccess : self.nextDisplaySleepResults.removeFirst()
                if result == kIOReturnSuccess, !self.nextDisplaySleepIDs.isEmpty {
                    assertionID = self.nextDisplaySleepIDs.removeFirst()
                }
                self.events.append(.createDisplaySleep(outputID: assertionID))
                return result
            },
            releaseAssertion: { [unowned self] assertionID in
                self.events.append(.release(id: assertionID))
                return kIOReturnSuccess
            },
            now: { [unowned self] in self.currentTime },
            scheduleAfter: { [unowned self] delay, action in
                let index = self.scheduledTimers.count
                self.scheduledTimers.append((fireAt: self.currentTime + delay, cancelled: false, action: action))
                return { [weak self] in
                    self?.scheduledTimers[index].cancelled = true
                }
            }
        )

        func advanceAndFire(to time: TimeInterval) {
            currentTime = time
            var index = 0
            while index < scheduledTimers.count {
                let timer = scheduledTimers[index]
                if !timer.cancelled, timer.fireAt <= currentTime {
                    scheduledTimers[index].cancelled = true
                    timer.action()
                }
                index += 1
            }
        }
    }

    func testWakeDisplayDoesNotImmediatelyReleaseAndReusesAssertionID() {
        let harness = Harness()
        harness.nextDeclareIDs = [11, 11, 22]

        harness.power.wakeDisplay()
        harness.power.wakeDisplay()
        harness.power.wakeDisplay()

        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 11),
            .declare(inputID: 11, outputID: 11),
            .declare(inputID: 11, outputID: 22),
        ])
    }

    func testSetSessionActiveAcquiresDisplaySleepProtectionBeforeWake() {
        let harness = Harness()
        harness.nextDisplaySleepIDs = [50]
        harness.nextDeclareIDs = [51]

        harness.power.setSessionActive(true)

        XCTAssertEqual(harness.events, [
            .createDisplaySleep(outputID: 50),
            .declare(inputID: 0, outputID: 51),
        ])
        XCTAssertTrue(harness.scheduledTimers.isEmpty)
    }

    func testOfferWakeThenSessionActivationCancelsBoundedTimerAndReleasesBothOnDisconnect() {
        let harness = Harness()
        harness.nextDeclareIDs = [31]
        harness.nextDisplaySleepIDs = [41]

        harness.power.wakeDisplay()
        XCTAssertEqual(harness.scheduledTimers.count, 1)
        let staleAction = harness.scheduledTimers[0].action

        harness.power.setSessionActive(true)
        XCTAssertTrue(harness.scheduledTimers[0].cancelled)

        // Simulate a stale timer callback racing after cancellation.
        harness.currentTime = 200.0
        staleAction()
        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 31),
            .createDisplaySleep(outputID: 41),
            .declare(inputID: 31, outputID: 31),
        ])

        harness.power.setSessionActive(false)
        XCTAssertEqual(harness.events.suffix(2), [
            .release(id: 41),
            .release(id: 31),
        ])
    }

    func testUnattachedWakeReleasesAfterBoundedTimeout() {
        let harness = Harness()
        harness.nextDeclareIDs = [61]

        harness.power.wakeDisplay()
        harness.advanceAndFire(to: 129.0)
        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 61),
        ])

        harness.advanceAndFire(to: 130.0)
        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 61),
            .release(id: 61),
        ])
    }

    func testPrivilegedInputBurstThrottlesDeclareExtendsDeadlineAndReleasesWhenIdle() {
        let harness = Harness()
        harness.nextDeclareIDs = [71]

        // Burst from t=100.0 to t=108.0.
        harness.currentTime = 100.0
        harness.power.wakeDisplay(minInterval: 1.0)
        harness.currentTime = 100.2
        harness.power.wakeDisplay(minInterval: 1.0)
        harness.currentTime = 100.8
        harness.power.wakeDisplay(minInterval: 1.0)
        harness.currentTime = 101.0
        harness.power.wakeDisplay(minInterval: 1.0)
        harness.currentTime = 108.0
        harness.power.wakeDisplay(minInterval: 1.0)

        // Only 3 declares (t=100.0, 101.0, 108.0) and only 1 timer allocated during burst.
        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 71),
            .declare(inputID: 71, outputID: 71),
            .declare(inputID: 71, outputID: 71),
        ])
        XCTAssertEqual(harness.scheduledTimers.count, 1)

        // Original 30s timer fires at t=130.0 -> re-arms for remaining 8s until t=138.0.
        harness.advanceAndFire(to: 130.0)
        XCTAssertEqual(harness.events.count, 3)
        XCTAssertEqual(harness.scheduledTimers.count, 2)
        XCTAssertEqual(harness.scheduledTimers[1].fireAt, 138.0, accuracy: 0.001)

        // Final idle timeout fires at t=138.0 -> releases assertion.
        harness.advanceAndFire(to: 138.0)
        XCTAssertEqual(harness.events.last, .release(id: 71))
    }

    func testMultipleSessionsAndRepeatedDeactivate() {
        let harness = Harness()
        harness.nextDisplaySleepIDs = [80]
        harness.nextDeclareIDs = [81]

        harness.power.setSessionActive(true)
        harness.power.setSessionActive(true)
        harness.power.setSessionActive(false)
        harness.power.setSessionActive(false)

        XCTAssertEqual(harness.events, [
            .createDisplaySleep(outputID: 80),
            .declare(inputID: 0, outputID: 81),
            .declare(inputID: 81, outputID: 81),
            .release(id: 80),
            .release(id: 81),
        ])
    }

    func testCreateDisplaySleepFailureStillKeepsSessionActiveAndRetries() {
        let harness = Harness()
        harness.nextDisplaySleepResults = [kIOReturnError, kIOReturnSuccess]
        harness.nextDisplaySleepIDs = [90]
        harness.nextDeclareIDs = [91]

        harness.power.setSessionActive(true)
        // Standalone wake during an active session must NOT arm the bounded release timer.
        harness.power.wakeDisplay()
        XCTAssertTrue(harness.scheduledTimers.isEmpty)

        // Next setSessionActive(true) retries display-sleep acquisition.
        harness.power.setSessionActive(true)
        XCTAssertEqual(harness.events, [
            .createDisplaySleep(outputID: 0),
            .declare(inputID: 0, outputID: 91),
            .declare(inputID: 91, outputID: 91),
            .createDisplaySleep(outputID: 90),
            .declare(inputID: 91, outputID: 91),
        ])
    }

    func testDeclareUserActivityFailurePreservesTrackedID() {
        let harness = Harness()
        harness.nextDeclareResults = [kIOReturnSuccess, kIOReturnError, kIOReturnSuccess]
        harness.nextDeclareIDs = [101]

        harness.power.wakeDisplay()
        harness.power.wakeDisplay()
        harness.power.wakeDisplay()

        XCTAssertEqual(harness.events, [
            .declare(inputID: 0, outputID: 101),
            .declare(inputID: 101, outputID: 101),
            .declare(inputID: 101, outputID: 101),
        ])
    }
}
