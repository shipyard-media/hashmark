import Foundation

/// Answers a thumbnail request once, and by a deadline. The work (drawing the page) calls
/// `finish` with its image when it's done; if it hasn't by `deadline` seconds, `finish(nil)` is
/// called instead, so the caller can draw its fallback. A result that arrives after that, or a
/// second result, is dropped. Use it from the main thread only.
public final class ThumbnailDeadline<Answer> {
    public let deadline: TimeInterval
    private var reply: ((Answer?) -> Void)?

    /// Starts the clock now.
    public init(deadline: TimeInterval, reply: @escaping (Answer?) -> Void) {
        self.deadline = deadline
        self.reply = reply
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in self?.finish(nil) }
    }

    /// Whether the answer has been given.
    public var isAnswered: Bool { reply == nil }

    public func finish(_ image: Answer?) {
        guard let reply else { return }
        self.reply = nil
        reply(image)
    }
}
