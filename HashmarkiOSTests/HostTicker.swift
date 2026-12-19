import Darwin
import Foundation

/// Tells a slow runner from a slow web view: a thread of the test process wakes every second and
/// notes how late it was, and each time it asks the main queue and notes how late that answered.
/// Late ticks from the process itself mean the runner starved it; on-time ticks while a page
/// waits mean the wait is the web view's. Lateness over a second is printed (HOST-TICK) with the
/// uptime, to read against the NAV-TRACE lines; a summary is printed when the bundle ends.
final class HostTicker: @unchecked Sendable {
    static let shared = HostTicker()
    private let lock = NSLock()
    private var started = false
    private var ticks = 0
    private var worstBackground = 0.0
    private var worstMain = 0.0

    func startOnce() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        // The test host's stdout is a pipe, so its prints sit in a block buffer until the process exits and
        // are lost if it hangs and is killed. Line-buffered, every diagnostic line reaches the log as it happens.
        setvbuf(stdout, nil, _IOLBF, 0)
        let thread = Thread { [self] in
            var last = ProcessInfo.processInfo.systemUptime
            while true {
                Thread.sleep(forTimeInterval: 1)
                let now = ProcessInfo.processInfo.systemUptime
                let late = now - last - 1
                last = now
                note(background: late)
                if late > 0.5 { print(String(format: "HOST-TICK background thread woke %.2f s late at uptime %.2f", late, now)) }
                DispatchQueue.main.async { [self] in
                    let answered = ProcessInfo.processInfo.systemUptime - now
                    note(main: answered)
                    if answered > 1 { print(String(format: "HOST-TICK main queue answered %.2f s late (asked at uptime %.2f)", answered, now)) }
                }
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func note(background late: Double) {
        lock.lock(); defer { lock.unlock() }
        ticks += 1
        worstBackground = max(worstBackground, late)
    }

    private func note(main late: Double) {
        lock.lock(); defer { lock.unlock() }
        worstMain = max(worstMain, late)
    }

    var summary: String {
        lock.lock(); defer { lock.unlock() }
        return String(format: "HOST-TICK-SUMMARY %d ticks, worst background lateness %.2f s, worst main-queue delay %.2f s", ticks, worstBackground, worstMain)
    }
}
