import Foundation

/// Answers a thumbnail request once, and by a deadline. The work (drawing the page) calls
/// "finish" with its image when it's done; if it hasn't by "deadline" seconds, "finish(nil)" is
/// called instead, so the caller can draw its fallback. A result that arrives after that, or a
/// second result, is dropped.
///
/// The clock runs on its own queue, not the main queue: a render that keeps the main thread busy
/// (a web view launching, a page laying out) cannot delay the deadline. So "reply" can run on any
/// thread: the deadline's thread, or the one that called "finish".
public final class ThumbnailDeadline<Answer> {
    public let deadline: TimeInterval
    private let lock = NSLock()
    private var reply: ((Answer?) -> Void)?
    private var timer: DispatchSourceTimer?

    /// Starts the clock now.
    public init(deadline: TimeInterval, reply: @escaping (Answer?) -> Void) {
        self.deadline = deadline
        self.reply = reply
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ThumbnailDeadline", qos: .userInitiated))
        timer.schedule(deadline: .now() + deadline)
        timer.setEventHandler { [self] in finish(nil) }
        self.timer = timer
        timer.resume()
    }

    /// Whether the answer has been given.
    public var isAnswered: Bool {
        lock.lock(); defer { lock.unlock() }
        return reply == nil
    }

    public func finish(_ image: Answer?) {
        lock.lock()
        let reply = self.reply, timer = self.timer
        self.reply = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        reply?(image)
    }

    /// Ends the clock without an answer (the caller answered some other way).
    public func cancel() {
        lock.lock()
        let timer = self.timer
        reply = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
    }

    /// How long the extension itself may take. Files' clock starts at the request, and a process
    /// that was launched for it (its age is only a few seconds) spent part of the time already: the
    /// deadline counts from the launch then. An older process was running before the request, and
    /// gets the whole deadline. At least a second, so the fallback itself can be answered.
    public static func budget(deadline: TimeInterval, processAge: TimeInterval?) -> TimeInterval {
        guard let age = processAge, age >= 0, age < deadline else { return deadline }
        return max(1, deadline - age)
    }
}
