import HashmarkCore
import XCTest

/// Files always gets a thumbnail answer by the deadline, even when the page never commits.
final class ThumbnailDeadlineTests: XCTestCase {
    /// The answers, written from the deadline's own queue and read here.
    private final class Answers<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
        var isEmpty: Bool { all.isEmpty }
        var count: Int { all.count }
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testAPageThatNeverCommitsGetsTheFallbackByTheDeadline() {
        let answers = Answers<String?>()
        let started = ProcessInfo.processInfo.systemUptime
        // Nothing ever calls finish: the page never commits.
        let answer = ThumbnailDeadline<String>(deadline: 1) { answers.append($0) }
        while answers.isEmpty && ProcessInfo.processInfo.systemUptime - started < 5 { spin(0.02) }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(answers.count, 1, "answered once")
        XCTAssertEqual(answers.all.first ?? "missing", nil, "nil: the caller draws the plain-text fallback")
        XCTAssertGreaterThanOrEqual(elapsed, 0.9, "not before the deadline")
        XCTAssertLessThan(elapsed, 3, "by the deadline, not later")
        XCTAssertTrue(answer.isAnswered)

        // The snapshot finishes late: it can't answer a second time.
        answer.finish("late image")
        spin(0.2)
        XCTAssertEqual(answers.count, 1, "a late snapshot doesn't call back again")
    }

    func testASnapshotInTimeAnswersOnceAndTheDeadlineDoesNothing() {
        let answers = Answers<String?>()
        let answer = ThumbnailDeadline<String>(deadline: 1) { answers.append($0) }
        answer.finish("image")
        answer.finish("again")
        spin(1.5)
        XCTAssertEqual(answers.all, ["image"], "the image, once; the deadline and a repeat are ignored")
    }

    /// The clock is not on the main queue: a render that keeps the main thread busy for longer than
    /// the deadline does not delay the answer.
    func testTheDeadlineFiresWhileTheMainThreadIsBlocked() {
        let fired = DispatchSemaphore(value: 0)
        let firedAt = Answers<TimeInterval>()
        let started = ProcessInfo.processInfo.systemUptime
        let answer = ThumbnailDeadline<String>(deadline: 1) { _ in
            firedAt.append(ProcessInfo.processInfo.systemUptime - started)
            fired.signal()
        }
        Thread.sleep(forTimeInterval: 3) // this is the main thread
        XCTAssertEqual(fired.wait(timeout: .now() + 1), .success, "answered")
        XCTAssertLessThan(firedAt.all.first ?? 99, 1.6, "at the deadline (1 s), while the main thread was blocked for 3 s")
        XCTAssertTrue(answer.isAnswered)
    }

    func testAnAnswerFromAnotherThreadCountsOnce() {
        let answers = Answers<String?>()
        let answer = ThumbnailDeadline<String>(deadline: 1) { answers.append($0) }
        DispatchQueue.global().async { answer.finish("from a thread") }
        spin(1.5)
        XCTAssertEqual(answers.all, ["from a thread"])
    }

    func testAProcessLaunchedForTheRequestSpentPartOfTheDeadline() {
        XCTAssertEqual(ThumbnailDeadline<String>.budget(deadline: 10, processAge: 3), 7, accuracy: 0.001)
        XCTAssertEqual(ThumbnailDeadline<String>.budget(deadline: 10, processAge: 9.5), 1, accuracy: 0.001, "at least a second")
        XCTAssertEqual(ThumbnailDeadline<String>.budget(deadline: 10, processAge: 60), 10, "a process that was already running")
        XCTAssertEqual(ThumbnailDeadline<String>.budget(deadline: 10, processAge: nil), 10)
    }
}
