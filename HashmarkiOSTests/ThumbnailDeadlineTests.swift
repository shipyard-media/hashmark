import HashmarkCore
import XCTest

/// Files always gets a thumbnail answer by the deadline, even when the page never commits.
final class ThumbnailDeadlineTests: XCTestCase {
    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testAPageThatNeverCommitsGetsTheFallbackByTheDeadline() {
        var answers: [String?] = []
        let started = ProcessInfo.processInfo.systemUptime
        // Nothing ever calls finish: the page never commits.
        let answer = ThumbnailDeadline<String>(deadline: 1) { answers.append($0) }
        while answers.isEmpty && ProcessInfo.processInfo.systemUptime - started < 5 { spin(0.02) }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(answers.count, 1, "answered once")
        XCTAssertEqual(answers.first ?? "missing", nil, "nil: the caller draws the plain-text fallback")
        XCTAssertGreaterThanOrEqual(elapsed, 0.9, "not before the deadline")
        XCTAssertLessThan(elapsed, 3, "by the deadline, not later")
        XCTAssertTrue(answer.isAnswered)

        // The snapshot finishes late: it can't answer a second time.
        answer.finish("late image")
        spin(0.2)
        XCTAssertEqual(answers.count, 1, "a late snapshot doesn't call back again")
    }

    func testASnapshotInTimeAnswersOnceAndTheDeadlineDoesNothing() {
        var answers: [String?] = []
        let answer = ThumbnailDeadline<String>(deadline: 1) { answers.append($0) }
        answer.finish("image")
        answer.finish("again")
        spin(1.5)
        XCTAssertEqual(answers, ["image"], "the image, once; the deadline and a repeat are ignored")
    }
}
