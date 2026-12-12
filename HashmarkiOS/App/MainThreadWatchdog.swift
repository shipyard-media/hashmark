import Foundation
import os

/// UI tests only (started when a HASHMARK_UITEST_ variable is set): notices when the main thread
/// hasn't answered for 2 seconds, and logs how long, at public privacy, so a hung test leaves a
/// trace in the simulator's log. While the stall lasts it logs again every 5 seconds. CI's
/// scripts/sample-on-stall.sh watches for these lines and samples the app's process from the host
/// (a simulator app is a host process), which shows where the main thread is.
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()
    private let log = Logger(subsystem: "com.toddw.Hashmark", category: "watchdog")
    private let queue = DispatchQueue(label: "com.toddw.Hashmark.watchdog", qos: .userInteractive)
    private let lock = NSLock()
    private var lastAnswer = Date()
    private var waiting = false
    private var nextReport: TimeInterval = 2
    private var timer: DispatchSourceTimer?

    static var isUITest: Bool {
        ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("HASHMARK_UITEST_") }
    }

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        self.timer = timer
        log.notice("main-thread watchdog started")
        DispatchQueue.main.async { AnimationProbe.start() }
    }

    private func check() {
        lock.lock()
        let pending = waiting
        let silent = Date().timeIntervalSince(lastAnswer)
        let report = pending && silent >= nextReport
        if report { nextReport = silent + 5 }
        if !pending { waiting = true }
        lock.unlock()

        if report {
            log.error("WATCHDOG main thread hasn't answered for \(String(format: "%.1f", silent), privacy: .public) s")
        }
        guard !pending else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wasSilent = Date().timeIntervalSince(self.lastAnswer)
            let reported = self.nextReport > 2
            self.lastAnswer = Date()
            self.waiting = false
            self.nextReport = 2
            self.lock.unlock()
            if reported {
                self.log.notice("WATCHDOG main thread answered again after \(String(format: "%.1f", wasSilent), privacy: .public) s")
            }
        }
    }
}
