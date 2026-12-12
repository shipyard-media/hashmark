import WebKit
import XCTest
@testable import HashmarkReader

/// Warms WebKit's processes once, when the test bundle starts, before any test: the first-load
/// tests then measure the app, not a cold WebContent launch on the runner (4 to 40 s).
final class BundleWarmUp: NSObject, XCTestObservation {
    static let shared = BundleWarmUp()
    private static var keptAlive: [WKWebView] = []
    private static var keptDelegates: [NSObject] = []

    func testBundleWillStart(_ testBundle: Bundle) {
        HostTicker.shared.startOnce()
        // Off for the first-load comparison (HASHMARK_NO_TEST_WARMUP): the app's own warm-up is measured alone.
        guard ProcessInfo.processInfo.environment["HASHMARK_NO_TEST_WARMUP"] == nil else { return }
        // The reader's configuration (scripts off, a non-persistent store), and a default one.
        warm(nonPersistent: true)
        warm(nonPersistent: false)
    }

    /// How pages hidden for a restore were shown again (see ReaderViewController.revealStats).
    /// Anything but "position" means a reader waited on a blank page; "backstop" is the 1 s guard.
    func testBundleDidFinish(_ testBundle: Bundle) {
        let stats = ReaderViewController.revealStats
        print(HostTicker.shared.summary)
        print("REVEAL-STATS " + stats.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }

    private func warm(nonPersistent: Bool) {
        final class Finish: NSObject, WKNavigationDelegate {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }
            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { onFinish?() }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { onFinish?() }
        }
        let configuration = WKWebViewConfiguration()
        if nonPersistent {
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.websiteDataStore = .nonPersistent()
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 520), configuration: configuration)
        let delegate = Finish()
        webView.navigationDelegate = delegate
        var finished = false
        delegate.onFinish = { finished = true }
        let started = ProcessInfo.processInfo.systemUptime
        webView.loadHTMLString("<p>warm-up</p>", baseURL: nil)
        while !finished && ProcessInfo.processInfo.systemUptime - started < 120 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        Self.keptAlive.append(webView)
        Self.keptDelegates.append(delegate)
        print(String(format: "BUNDLE-WEBKIT-WARM-UP nonPersistent \(nonPersistent) loaded \(finished) in %.1f s", ProcessInfo.processInfo.systemUptime - started))
    }
}

/// Registers the observer when the bundle is loaded, before XCTest starts the bundle.
@_cdecl("hashmarkRegisterBundleWarmUp")
func hashmarkRegisterBundleWarmUp() {
    XCTestObservationCenter.shared.addTestObserver(BundleWarmUp.shared)
}
