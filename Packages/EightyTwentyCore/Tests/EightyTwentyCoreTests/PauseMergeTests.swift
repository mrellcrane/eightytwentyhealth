import XCTest
@testable import EightyTwentyCore

final class PauseMergeTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_792_000_000)

    func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
    func interval(_ a: Double, _ b: Double) -> PauseInterval { PauseInterval(start: at(a), end: at(b)) }

    /// Health refuses a workout unless pause and resume strictly alternate.
    func assertAlternates(_ intervals: [PauseInterval], file: StaticString = #filePath, line: UInt = #line) {
        for (a, b) in zip(intervals, intervals.dropFirst()) {
            XCTAssertLessThan(a.end, b.start, "pauses touch or overlap", file: file, line: line)
        }
        for i in intervals { XCTAssertLessThan(i.start, i.end, "empty pause", file: file, line: line) }
    }

    func testTouchingStopAndPauseBecomeOne() {
        // Standing still, then you hit Pause: the stop ends the moment the pause starts.
        let merged = PauseInterval.merged([interval(100, 200), interval(200, 300)])
        XCTAssertEqual(merged, [interval(100, 300)])
    }

    func testOverlappingAndUnsortedMerge() {
        let merged = PauseInterval.merged([interval(500, 600), interval(100, 250), interval(200, 300)])
        XCTAssertEqual(merged, [interval(100, 300), interval(500, 600)])
    }

    func testEmptyPausesAreDropped() {
        XCTAssertEqual(PauseInterval.merged([interval(100, 100), interval(200, 260)]), [interval(200, 260)])
    }

    func testSeparatePausesStayAsTheyAre() {
        let pauses = [interval(100, 150), interval(300, 320)]
        XCTAssertEqual(PauseInterval.merged(pauses), pauses)
    }

    /// The run that didn't reach Health: you'd stopped moving when the app closed, it came
    /// back paused within half an hour, and was finished from disk days later.
    func testRunCutOffWhileStoppedThenFinishedLaterReachesHealth() {
        func fix(_ seconds: Double, meters: Double) -> RunJournal.Entry {
            .fix(RoutePoint(latitude: 34.0522 + meters / 111_195, longitude: -118.2437,
                            timestamp: at(seconds), horizontalAccuracy: 5))
        }
        var entries: [RunJournal.Entry] = [.start(t0, activity: .run, splitDistance: 1609.344, stopSpeed: 0.9)]
        for s in 0...600 { entries.append(fix(Double(s), meters: Double(s) * 3)) }
        // Standing still at the end, then the app closes.
        for s in 601...660 { entries.append(fix(Double(s), meters: 1800)) }
        entries.append(.stationary(at(660)))

        // Opened again 20 minutes later: comes back paused, and the pause goes to disk.
        guard let first = RunJournal.recover(entries, now: at(660 + 20 * 60)) else { return XCTFail("no recording") }
        XCTAssertEqual(first.tracker.state, .paused)
        entries.append(.pause(first.lastWritten))

        // Days later: finished where it stopped.
        guard let second = RunJournal.recover(entries, now: at(3 * 86_400)) else { return XCTFail("no recording") }
        let tracker = second.tracker
        XCTAssertEqual(tracker.state, .finished)

        let raw = (tracker.pauses + tracker.stops).sorted { $0.start < $1.start }
        let touching = zip(raw, raw.dropFirst()).contains { $0.end >= $1.start }
        XCTAssertTrue(touching || raw.contains { $0.start == $0.end }, "the shape Health refused")

        let merged = PauseInterval.merged(tracker.pauses + tracker.stops)
        assertAlternates(merged)
        XCTAssertFalse(merged.isEmpty)
    }
}
