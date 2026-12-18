import XCTest
@testable import Skyfall

final class PilotHandMovementTests: XCTestCase {
    func testMovingTheMouseStopsWithinAFewPoints() {
        var hand = PilotHandMovement()
        hand.begin(at: 0)
        XCTAssertFalse(hand.moved(dx: 3, dy: 0, at: 5))
        XCTAssertTrue(hand.moved(dx: 4, dy: 0, at: 5.008))
    }

    func testASingleFlickIsEnough() {
        var hand = PilotHandMovement()
        hand.begin(at: 0)
        XCTAssertTrue(hand.moved(dx: -10, dy: 8, at: 2))
    }

    func testJitterAndSeparateNudgesDoNotAddUp() {
        var hand = PilotHandMovement()
        hand.begin(at: 0)
        for i in 0..<100 { XCTAssertFalse(hand.moved(dx: i.isMultiple(of: 2) ? 2 : -2, dy: 0, at: 1 + Double(i) * 0.01)) }
        for i in 0..<20 { XCTAssertFalse(hand.moved(dx: 3, dy: 0, at: 10 + Double(i))) }
    }

    func testAMovementAlreadyUnderWayWhenTheTaskStartsIsLetFinish() {
        var hand = PilotHandMovement()
        hand.begin(at: 10)
        for i in 1...50 { XCTAssertFalse(hand.moved(dx: 5, dy: 0, at: 10 + Double(i) * 0.01)) }
        // The next one is a new movement.
        XCTAssertTrue(hand.moved(dx: 8, dy: 0, at: 11))
    }

    func testOnceThePilotActsEvenThatMovementCounts() {
        var hand = PilotHandMovement()
        hand.begin(at: 10)
        XCTAssertFalse(hand.moved(dx: 5, dy: 0, at: 10.1))
        hand.pilotActed()
        XCTAssertFalse(hand.moved(dx: 5, dy: 0, at: 10.11))
        XCTAssertTrue(hand.moved(dx: 5, dy: 0, at: 10.12))
    }

    func testAJumpMadeByThePilotIsNotTheHand() {
        var hand = PilotHandMovement()
        hand.begin(at: 0)
        hand.pilotActed()
        XCTAssertFalse(hand.moved(dx: 600, dy: 300, at: 3))
        XCTAssertFalse(hand.moved(dx: 1, dy: 0, at: 3.01))
    }

    /// Pilot gliding its cursor 60 times a second must not drown out the user's hand.
    func testTheHandIsNoticedWhileThePilotIsMoving() {
        var hand = PilotHandMovement()
        hand.begin(at: 0)
        var stoppedAfter: Double?
        for i in 1...60 where stoppedAfter == nil {
            let time = 2 + Double(i) / 60
            hand.pilotActed()
            if hand.moved(dx: 12, dy: 5, at: time) { stoppedAfter = time - 2 }
        }
        XCTAssertLessThanOrEqual(stoppedAfter ?? 9, 0.06)
    }
}

@MainActor
final class PilotTakeoverMonitorTests: XCTestCase {
    private func monitor(_ signals: @escaping (PilotTakeoverMonitor.Signal) -> Void) -> PilotTakeoverMonitor {
        let monitor = PilotTakeoverMonitor()
        monitor.onSignal = signals
        monitor.start()
        addTeardownBlock { @MainActor in monitor.stop() }
        return monitor
    }

    func testMovingCountsWhileThePilotIsOnlyThinking() {
        var signals: [PilotTakeoverMonitor.Signal] = []
        let monitor = monitor { signals.append($0) }
        // Never armed: nothing is being clicked or typed.
        monitor.pointerMoved(mine: false, dx: 9, dy: 0, at: ProcessInfo.processInfo.systemUptime + 5)
        XCTAssertEqual(signals.first, .moved)
    }

    func testThePilotsOwnMovementsNeverCount() {
        var signals: [PilotTakeoverMonitor.Signal] = []
        let monitor = monitor { signals.append($0) }
        let now = ProcessInfo.processInfo.systemUptime + 100
        for i in 0..<50 { monitor.pointerMoved(mine: true, dx: 20, dy: 20, at: now + Double(i) * 0.01) }
        XCTAssertTrue(signals.isEmpty)
    }

    func testNothingIsReportedOnceStopped() {
        var signals: [PilotTakeoverMonitor.Signal] = []
        let monitor = monitor { signals.append($0) }
        monitor.stop()
        monitor.pointerMoved(mine: false, dx: 50, dy: 0, at: ProcessInfo.processInfo.systemUptime + 5)
        XCTAssertTrue(signals.isEmpty)
    }
}
