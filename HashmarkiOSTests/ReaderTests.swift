import HashmarkCore
import UIKit
import WebKit
import XCTest
@testable import HashmarkReader

/// The iOS reader: the Mac app's rendering pipeline, in a page with no script and no network.
final class ReaderTests: XCTestCase {
    /// Waits on the monotonic clock. A wait measured with `Date` ended early on the hosted runner (a
    /// 5 s wait gave up after about a second: its wall clock stepped forward in the middle), which
    /// failed assertions that had not had their time. A step is logged when it happens.
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime, wallStarted = Date()
        var met = condition()
        while !met && ProcessInfo.processInfo.systemUptime - started < timeout {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            met = condition()
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started, wall = Date().timeIntervalSince(wallStarted)
        if abs(wall - elapsed) > 0.5 { print("SPIN-CLOCK-STEP a \(timeout) s wait: \(elapsed) s monotonic, \(wall) s on the wall clock") }
        // The evaluation that ended the loop: asking again could read a different moment.
        return met
    }

    private func spin(for seconds: TimeInterval) {
        let started = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - started < seconds { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Rendering

    func testRendersWithTheSharedPipeline() {
        let rendered = ReaderPage.render(ReaderSample.markdown + "\n<script>alert(1)</script>\n<img src=x onerror=alert(1)>\n")
        XCTAssertTrue(rendered.html.contains("<table"), "GFM tables (cmark-gfm)")
        XCTAssertTrue(rendered.html.contains("class=\"katex"), "KaTeX math")
        XCTAssertTrue(rendered.html.contains("hljs-"), "highlighted code")
        XCTAssertFalse(rendered.html.contains("<script"), "sanitized (SwiftSoup allowlist)")
        XCTAssertFalse(rendered.html.contains("onerror"), "sanitized")
        XCTAssertFalse(rendered.html.contains("mdr-math-pending"), "all math rendered: the page has no script to finish it")
        XCTAssertTrue(rendered.html.contains("task-list-item-checkbox"))
        XCTAssertFalse(ReaderPage.body(of: rendered).contains("<input type=\"checkbox\" class"), "task checkboxes read-only")
        XCTAssertTrue(ReaderPage.body(of: rendered).contains("<input type=\"checkbox\" disabled class=\"task-list-item-checkbox\""))
        XCTAssertEqual(rendered.headings.map(\.title), ["Tidepool", "Install", "Usage", "Tides", "Maths", "Flow", "Links", "Changelog", "Stations", "License"])
    }

    func testDecodesTheEncodingsTheMacAppReads() throws {
        let samples: [Data] = [
            Data([0xEF, 0xBB, 0xBF]) + Data("# Café".utf8),
            Data([0xFF, 0xFE]) + "# Café".data(using: .utf16LittleEndian)!,
            Data([0x23, 0x20, 0x43, 0x61, 0x66, 0xE9]), // Latin-1
        ]
        for (index, data) in samples.enumerated() {
            let document = MarkdownFileDocument(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("x.md"))
            try document.load(fromContents: data, ofType: nil)
            XCTAssertEqual(document.text, "# Café", "sample \(index)")
        }
        // One BOM marks the encoding; a second U+FEFF is content (as on the Mac).
        XCTAssertEqual(try TextDecoding.decode(Data([0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF]) + Data("x".utf8)), "\u{FEFF}x")
        // Written back the way it was read (the editor saves in place).
        let document = MarkdownFileDocument(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("y.md"))
        try document.load(fromContents: samples[1], ofType: nil)
        XCTAssertEqual(try document.contents(forType: "net.daringfireball.markdown") as? Data, samples[1])
    }

    // MARK: No network

    func testNoNetworkUnlessRemoteImagesAreOn() {
        let off = PreviewTemplate.contentSecurityPolicy(allowRemoteImages: false)
        for directive in ["default-src 'none'", "connect-src 'none'", "script-src 'none'", "frame-src 'none'", "form-action 'none'"] {
            XCTAssertTrue(off.contains(directive), directive)
        }
        XCTAssertFalse(off.contains("https:") || off.contains("http:"), off)
        let on = PreviewTemplate.contentSecurityPolicy(allowRemoteImages: true)
        XCTAssertTrue(on.contains("img-src md-preview: data: https: http:"), on)
        XCTAssertTrue(on.contains("connect-src 'none'"), "images only, nothing else")

        UserDefaults.standard.removeObject(forKey: ReaderSettings.remoteImagesKey)
        XCTAssertFalse(ReaderSettings.loadsRemoteImages, "off by default")
    }

    func testOnlyThePageLoadsAndTappedLinksOpenOutside() {
        let page = URL(string: "md-preview://local/docs/.mdr-preview-1.html")!
        XCTAssertEqual(ReaderPage.action(for: page, pageURL: page, isTap: false), .load)
        XCTAssertEqual(ReaderPage.action(for: URL(string: page.absoluteString + "#install")!, pageURL: page, isTap: true), .load)
        let web = URL(string: "https://example.com/tidepool")!
        XCTAssertEqual(ReaderPage.action(for: web, pageURL: page, isTap: true), .openOutside(web))
        XCTAssertEqual(ReaderPage.action(for: web, pageURL: page, isTap: false), .ignore, "never loaded without a tap")
        XCTAssertEqual(ReaderPage.action(for: URL(string: "javascript:alert(1)")!, pageURL: page, isTap: true), .ignore)
        XCTAssertEqual(ReaderPage.action(for: URL(string: "file:///etc/hosts")!, pageURL: page, isTap: true), .ignore)
    }

    // MARK: The app

    func testInfoPlist() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.toddw.Hashmark", "one universal purchase with the Mac app")
        XCTAssertEqual(info["ITSAppUsesNonExemptEncryption"] as? Bool, false)
        XCTAssertEqual(info["UISupportsDocumentBrowser"] as? Bool, true)
        XCTAssertEqual(info["LSSupportsOpeningDocumentsInPlace"] as? Bool, true)
        let types = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertTrue(types.contains { ($0["LSItemContentTypes"] as? [String])?.contains("net.daringfireball.markdown") == true })
        XCTAssertTrue(types.contains { $0["CFBundleTypeRole"] as? String == "Editor" }, "Markdown documents are edited in place")
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom == .pad || UIDevice.current.userInterfaceIdiom == .phone, true)
    }

    func testOutlineLabelsForVoiceOver() {
        let heading = OutlineHeading(level: 2, title: "Install", line: 5, anchor: "install")
        XCTAssertEqual(OutlineViewController.accessibilityLabel(for: heading), "Install, heading level 2")
    }

    /// The whole document in the real reader: math in KaTeX's fonts, Mermaid drawn as an inert
    /// image, the outline, and a jump to a heading.
    func testReaderShowsTheDocument() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Reader-\(UUID().uuidString).md")
        // Longer than any screen, so the jump to the last heading has to scroll.
        let filler = (1...60).map { "Paragraph \($0) of filler text, long enough to wrap onto a second line on a phone." }
        try Data((ReaderSample.markdown + "\n\n" + filler.joined(separator: "\n\n") + "\n\n## End\n").utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url))
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }

        func page(_ script: String) -> Any? {
            var result: Any?, done = false
            reader.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result = try? $0.get(); done = true }
            _ = spin(until: { done }, timeout: 10)
            return result
        }
        XCTAssertTrue(spin(until: { reader.pagesLoaded > 0 }, timeout: 20), "page loaded")
        XCTAssertEqual(reader.rendered?.headings.count, 11)
        XCTAssertTrue(spin(until: {
            (page("return document.querySelectorAll('img[src^=\"data:image/svg+xml\"]').length") as? Int ?? 0) > 0
        }, timeout: 30), "Mermaid diagram drawn")
        XCTAssertGreaterThan(page("return document.querySelectorAll('.katex').length") as? Int ?? 0, 0)
        XCTAssertTrue(spin(until: {
            page("await document.fonts.ready; return [...document.fonts].some(f => f.family.includes('KaTeX') && f.status === 'loaded')") as? Bool == true
        }, timeout: 10), "KaTeX's fonts loaded from the app")
        XCTAssertEqual(page("return document.body.classList.contains('mdr-remote-off')") as? Bool, true, "remote images off")
        let speech = page("return [...document.querySelectorAll('.mdr-math-speech')].map(e => e.textContent)") as? [String] ?? []
        XCTAssertEqual(speech.first, "h sub max minus h sub min", "VoiceOver reads math")
        XCTAssertEqual(speech.count, page("return document.querySelectorAll('.katex').length") as? Int)
        XCTAssertEqual(page("return [...document.querySelectorAll('.katex')].every(e => e.getAttribute('aria-hidden') === 'true')") as? Bool, true)

        let before = page("return window.scrollY") as? Double ?? 0
        reader.scroll(to: try XCTUnwrap(reader.rendered?.headings.last))
        XCTAssertTrue(spin(until: { (page("return window.scrollY") as? Double ?? 0) > before + 100 }, timeout: 5), "outline jump")
    }

    // MARK: Reloads

    private func showReader(_ markdown: String) throws -> ReaderViewController {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Reader-\(UUID().uuidString).md")
        try Data(markdown.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        TestHooks.pageScripts = [ScrollTracer.script]
        addTeardownBlock { TestHooks.pageScripts = [] }
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url))
        // Every step of every load, with the uptime, to read against HOST-TICK (a starved runner or a waiting web view).
        reader.onNavigationEvent = { name in
            print(String(format: "NAV-TRACE %@ at uptime %.2f", name, ProcessInfo.processInfo.systemUptime))
        }
        addTeardownBlock { reader.onNavigationEvent = nil }
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        // Runs first at the end (last added): the page's own log, if it bounced.
        addTeardownBlock { [self] in dumpTrace(reader, "at the end of the test", onlyIfBounced: true) }
        // 20 s is enough: BundleWarmUp starts WebKit before any test, waits use the monotonic
        // clock (a Date wait once ended early when the runner's wall clock stepped), and the
        // first ReaderTests page on CI finishes in about a second. A page that never loads
        // still fails.
        XCTAssertTrue(spin(until: { reader.pagesLoaded > 0 }, timeout: 20), "page loaded")
        if let t = reader.firstLoadTimings {
            print(String(format: "READER-FIRST-LOAD commit %.2f s, finish %.2f s", t.commit, t.finish))
        }
        return reader
    }

    /// Prints what the page logged (ScrollTracer): its last 80 entries, when it bounced or when asked.
    private func dumpTrace(_ reader: ReaderViewController, _ why: String, onlyIfBounced: Bool) {
        let answer = page(reader, "return [window.mdrBounced === true, (window.mdrTrace || []).slice(-80).join(' | ')]") as? [Any]
        let bounced = answer?.first as? Bool ?? false
        guard !onlyIfBounced || bounced else { return }
        let entries = (answer?.last as? String ?? "no log").components(separatedBy: " | ")
        print("SCROLL-TRACE \(why), the page bounced to the top: \(bounced)\n" + entries.map { "SCROLL-TRACE   \($0)" }.joined(separator: "\n"))
    }

    /// Every height the page's viewport had, as the page saw it (ScrollTracer): one value means the
    /// viewport never resized while the page loaded, became scrollable, was restored and scrolled.
    private func viewportHeights(_ reader: ReaderViewController) -> [String] {
        let keys = page(reader, "return Object.keys(window.mdrViewports || {})") as? [String] ?? []
        return keys.sorted()
    }

    private func page(_ reader: ReaderViewController, _ script: String) -> Any? {
        var result: Any?, done = false
        reader.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result = try? $0.get(); done = true }
        _ = spin(until: { done }, timeout: 10)
        return result
    }

    /// Turning Load Remote Images on or off reloads the page (its Content-Security-Policy
    /// changes); it opens where the reader was, not back at the top.
    func testLoadRemoteImagesKeepsTheReadingPosition() throws {
        let previous = ReaderSettings.loadsRemoteImages
        ReaderSettings.loadsRemoteImages = false
        addTeardownBlock { ReaderSettings.loadsRemoteImages = previous }
        let filler = (1...200).map { "Paragraph \($0) of filler text, long enough to wrap onto a second line on a phone." }
        let reader = try showReader("# Long\n\n" + filler.joined(separator: "\n\n") + "\n")
        func scrollY() -> Double { page(reader, "return window.scrollY") as? Double ?? -1 }

        scrollDown(reader, to: 3000)
        for on in [true, false] {
            let loaded = reader.pagesLoaded
            let committed = reader.pagesCommitted
            reader.setLoadsRemoteImages(on)
            // The new page is in place once it commits, and has finished once it loads. Before the
            // commit the old page is still showing, at 3000: waiting for the position then would
            // pass on the old page.
            XCTAssertTrue(spin(until: { reader.pagesCommitted > committed }, timeout: 20), "the new page committed")
            var sinceCommit: [String] = []
            let commitTime = ProcessInfo.processInfo.systemUptime
            // What the new page's position is from its commit on: a 0 here is the new page at the top.
            XCTAssertTrue(spin(until: {
                sinceCommit.append(String(format: "%.2fs:%.0f", ProcessInfo.processInfo.systemUptime - commitTime, scrollY()))
                return reader.pagesLoaded > loaded
            }, timeout: 20), "reloaded")
            XCTAssertEqual(page(reader, "return document.body.classList.contains('mdr-remote-off')") as? Bool, !on,
                           "the new page has remote images \(on ? "on" : "off")")
            // Each poll's value and time are kept, and printed if the wait fails.
            var polls: [String] = []
            let waitStarted = ProcessInfo.processInfo.systemUptime
            let reached = spin(until: {
                let y = scrollY()
                polls.append(String(format: "%.2fs:%.1f", ProcessInfo.processInfo.systemUptime - waitStarted, y))
                return abs(y - 3000) < 2
            }, timeout: 5)
            print("RESTORE-FROM-COMMIT remote images \(on ? "on" : "off"): \(sinceCommit.joined(separator: " "))")
            if !reached {
                print("RESTORE-POLL-LOG remote images \(on ? "on" : "off"): \(polls.joined(separator: " ")); restoring \(reader.isRestoringScroll), tries \(reader.restoreAttempts[reader.restoreToken] ?? 0), looks \(reader.restoreLooks[reader.restoreToken] ?? 0)")
            }
            XCTAssertTrue(reached, "still where the reader was with remote images \(on ? "on" : "off"): \(scrollY()); polls \(polls.joined(separator: " "))")
        }
    }

    /// A reload that opens where the reader was never shows the new page at the top: it is kept
    /// out of sight (alpha only) from its commit until the scroll view has the position. Sampled at
    /// every commit, every run-loop turn and the end: what is drawn is the page with alpha above 0.
    func testTheReloadedPageNeverPaintsAtTheTopWhenThereIsASavedPosition() throws {
        let previous = ReaderSettings.loadsRemoteImages
        ReaderSettings.loadsRemoteImages = false
        addTeardownBlock { ReaderSettings.loadsRemoteImages = previous }
        let filler = (1...200).map { "Paragraph \($0) of filler text, long enough to wrap onto a second line on a phone." }
        let reader = try showReader("# Long\n\n" + filler.joined(separator: "\n\n") + "\n")
        scrollDown(reader, to: 3000)
        let scrollView = reader.webView.scrollView
        var committedWhileHidden = 0
        var painted: [String] = []
        func sample(_ label: String, committedSince committed: Int) {
            guard reader.pagesCommitted > committed else { return } // the old page is still the one showing
            let y = Double(scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
            if reader.webView.alpha > 0, y < 1 { painted.append("\(label): alpha \(reader.webView.alpha), offset \(y)") }
        }
        for on in [true, false] {
            let loaded = reader.pagesLoaded, committed = reader.pagesCommitted
            reader.onPageCommitted = {
                if reader.webView.alpha == 0 { committedWhileHidden += 1 }
                sample("at commit", committedSince: committed)
            }
            addTeardownBlock { reader.onPageCommitted = nil }
            reader.setLoadsRemoteImages(on)
            let started = ProcessInfo.processInfo.systemUptime
            var done = false
            while !done && ProcessInfo.processInfo.systemUptime - started < 20 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                sample("run-loop turn", committedSince: committed)
                done = reader.pagesLoaded > loaded && !reader.isRestoringScroll && !reader.isPageHiddenForRestore
            }
            sample("end", committedSince: committed)
            dumpTrace(reader, "after the reload with remote images \(on ? "on" : "off")", onlyIfBounced: true)
            XCTAssertTrue(done, "the new page loaded, the position was restored and the page is shown")
            XCTAssertEqual(page(reader, "return window.scrollY") as? Double ?? -1, 3000, accuracy: 2, "the position is back")
            XCTAssertEqual(reader.webView.alpha, 1, "the page is shown")
            XCTAssertEqual(viewportHeights(reader).count, 1, "the viewport kept one height through the reload: \(viewportHeights(reader))")
            XCTAssertEqual(page(reader, "return window.mdrBounced === true") as? Bool, false, "the page never bounced to the top")
        }
        XCTAssertEqual(painted, [], "the new page was drawn at the top")
        XCTAssertEqual(committedWhileHidden, 2, "each new page was hidden from its commit")
    }

    /// The scroll view does not adjust for the safe areas by itself (it resized the viewport by the
    /// bottom inset the moment the page became scrollable, which moved the position under a restore):
    /// the page does, with padding. The viewport keeps one height while the page loads, grows tall
    /// enough to scroll, is scrolled and bounced against.
    func testTheViewportKeepsOneHeightWhileThePageLoadsAndScrolls() throws {
        let reader = try tallReader()
        scrollDown(reader, to: 3000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        scrollDown(reader, to: 5000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let heights = viewportHeights(reader)
        print("VIEWPORT-HEIGHTS \(heights) web view \(reader.webView.bounds.height) safe area \(reader.webView.safeAreaInsets)")
        XCTAssertEqual(heights.count, 1, "the viewport's height changed: \(heights)")
        XCTAssertEqual(page(reader, "return window.mdrBounced === true") as? Bool, false, "the page bounced to the top")
        XCTAssertEqual(reader.webView.scrollView.contentInsetAdjustmentBehavior, .never)
        XCTAssertEqual(reader.webView.scrollView.adjustedContentInset, .zero, "the scroll view adds no inset of its own")
    }

    /// The page pads itself for the notch and the home indicator: its first line starts below the top
    /// inset and its last line ends above the bottom inset (portrait; landscape's sides use the same env()).
    func testThePageIsPaddedForTheSafeAreas() throws {
        let reader = try tallReader()
        let insets = reader.webView.safeAreaInsets
        XCTAssertGreaterThan(insets.top, 0, "the test window has a top safe area")
        XCTAssertGreaterThan(insets.bottom, 0, "the test window has a bottom safe area")
        // At the page's first layout (DOMContentLoaded), not after the insets had time to arrive.
        let first = page(reader, "return window.mdrFirstPadding") as? [Double]
        XCTAssertEqual(first?.first ?? -1, Double(insets.top), accuracy: 1, "the top padding was right at the first layout")
        XCTAssertEqual(first?.last ?? -1, Double(insets.bottom), accuracy: 1, "the bottom padding was right at the first layout")
        let padding = page(reader, "const s = getComputedStyle(document.body); return [parseFloat(s.paddingTop), parseFloat(s.paddingBottom)]") as? [Double]
        XCTAssertEqual(padding?.first ?? -1, Double(insets.top), accuracy: 1, "top padding is the top inset")
        XCTAssertEqual(padding?.last ?? -1, Double(insets.bottom), accuracy: 1, "bottom padding is the bottom inset")
        let meta = page(reader, "return document.querySelector('meta[name=viewport]').content") as? String ?? ""
        XCTAssertTrue(meta.contains("viewport-fit=cover"), meta)
        // The document is as tall as its content plus both paddings, so the last line can be scrolled clear of the indicator.
        let end = page(reader, "const r = document.querySelector('#mdr-content').getBoundingClientRect(); return [r.top + window.scrollY, document.documentElement.scrollHeight - (r.bottom + window.scrollY)]") as? [Double]
        XCTAssertEqual(end?.first ?? -1, Double(insets.top), accuracy: 1, "content starts below the top inset")
        XCTAssertEqual(end?.last ?? -1, Double(insets.bottom), accuracy: 1, "content ends above the bottom inset")
        // For the log only: when WebKit's own env() reaches the page (0 at the first check means it was late).
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !(page(reader, "return window.mdrEnvArrived ?? null") is Double) { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        print("ENV-ARRIVAL env(safe-area-inset-top) was \(page(reader, "return window.mdrEnvFirst") ?? "?") at the first layout and reached the page \(page(reader, "return window.mdrEnvArrived ?? null") ?? "never (5 s)") ms after document start")
    }

    /// The page is padded for the part of the safe area that falls on the preview's pane, not for
    /// the whole screen's: in Split the preview is the right half, and above the keyboard the pane
    /// ends before the home indicator.
    @MainActor func testThePreviewPaneGetsItsOwnShareOfTheSafeArea() {
        let screen = CGRect(x: 0, y: 0, width: 1032, height: 1376)
        let portrait = UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)
        XCTAssertEqual(ReaderViewController.insets(of: screen, in: screen, safeArea: portrait), portrait, "full screen: all of it")
        let rightHalf = CGRect(x: 516, y: 0, width: 516, height: 1376)
        XCTAssertEqual(ReaderViewController.insets(of: rightHalf, in: screen, safeArea: portrait), portrait, "Split, portrait: top and bottom")
        let aboveKeyboard = CGRect(x: 516, y: 0, width: 516, height: 1376 - 400)
        XCTAssertEqual(ReaderViewController.insets(of: aboveKeyboard, in: screen, safeArea: portrait),
                       UIEdgeInsets(top: 24, left: 0, bottom: 0, right: 0), "above the keyboard: no home indicator")

        let wide = CGRect(x: 0, y: 0, width: 1376, height: 1032)
        let landscape = UIEdgeInsets(top: 24, left: 44, bottom: 20, right: 44)
        XCTAssertEqual(ReaderViewController.insets(of: wide, in: wide, safeArea: landscape), landscape, "full screen, landscape")
        let wideRightHalf = CGRect(x: 688, y: 0, width: 688, height: 1032)
        XCTAssertEqual(ReaderViewController.insets(of: wideRightHalf, in: wide, safeArea: landscape),
                       UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 44), "Split, landscape: no left inset in the middle of the screen")
    }

    private static let shotsMarkdown: String = {
        let tick = "\u{60}"
        let fence = tick + tick + tick
        let filler = (1...40).map { "Paragraph \($0) of text, long enough to wrap onto a second line on a phone, with **bold**, *italic* and \(tick)code\(tick)." }
        return "# Safe areas\n\nThe first line of the note.\n\n- one\n- two\n\n> A quotation.\n\n\(fence)swift\nlet a = 1\n\(fence)\n\n"
            + filler.joined(separator: "\n\n") + "\n\nThe last line of the note.\n"
    }()

    /// Light and dark screenshots of the reader's top and its end, to see that nothing sits under the
    /// notch, the navigation bar or the home indicator. Only when HASHMARK_READER_SHOTS names a folder.
    func testReaderScreenshotsInLightAndDark() throws {
        guard let folder = ProcessInfo.processInfo.environment["HASHMARK_READER_SHOTS"] else { throw XCTSkip("no screenshot folder") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let reader = try showReader(Self.shotsMarkdown)
        let window = try XCTUnwrap(reader.view.window)
        addTeardownBlock { window.overrideUserInterfaceStyle = .unspecified }
        func shoot(_ name: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: folder).appendingPathComponent("reader-\(name).png"))
        }
        for (name, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            window.overrideUserInterfaceStyle = style
            _ = page(reader, "window.scrollTo(0, 0); return window.scrollY")
            try shoot("\(name)-top")
            _ = page(reader, "window.scrollTo(0, document.documentElement.scrollHeight); return window.scrollY")
            try shoot("\(name)-end")
        }
    }

    /// The notch is at the side in landscape: one light screenshot, and the page's side padding is
    /// at least the side insets (set from here when the device turns, whatever env() does).
    func testReaderScreenshotInLandscape() throws {
        guard let folder = ProcessInfo.processInfo.environment["HASHMARK_READER_SHOTS"] else { throw XCTSkip("no screenshot folder") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let reader = try showReader(Self.shotsMarkdown)
        let window = try XCTUnwrap(reader.view.window)
        let scene = try XCTUnwrap(window.windowScene)
        window.overrideUserInterfaceStyle = .light
        addTeardownBlock {
            window.overrideUserInterfaceStyle = .unspecified
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
        var refused: Error?
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { refused = $0 }
        XCTAssertTrue(spin(until: { window.bounds.width > window.bounds.height }, timeout: 10), "the window turned to landscape: \(String(describing: refused))")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let insets = reader.view.safeAreaInsets
        let padding = page(reader, "const c = getComputedStyle(document.querySelector('#mdr-content')); return [parseFloat(c.paddingLeft), parseFloat(c.paddingRight), window.innerWidth]") as? [Double]
        print("LANDSCAPE window \(window.bounds.size) insets \(insets) side padding \(String(describing: padding))")
        XCTAssertGreaterThan(insets.left + insets.right, 0, "the notch side has an inset")
        XCTAssertGreaterThanOrEqual((padding?.first ?? -1) + 1, Double(insets.left), "text clears the left inset")
        XCTAssertGreaterThanOrEqual((padding?.dropFirst().first ?? -1) + 1, Double(insets.right), "text clears the right inset")
        _ = page(reader, "window.scrollTo(0, 0); return window.scrollY")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: folder).appendingPathComponent("reader-light-landscape.png"))
    }

    // MARK: Keeping the position: cancellation and crashes

    /// Scrolls the way a reader does: through the scroll view, once it knows the page is tall enough
    /// (WebKit's UI side learns the page's height after the page does, and clamps a scroll made in the
    /// page in between back to the top), and waits until the page and the scroll view agree.
    private func scrollDown(_ reader: ReaderViewController, to y: Double, file: StaticString = #filePath, line: UInt = #line) {
        let scrollView = reader.webView.scrollView
        XCTAssertTrue(spin(until: { Double(scrollView.contentSize.height - scrollView.bounds.height) >= y + 1 }, timeout: 20),
                      "the scroll view knows the page is tall enough: \(scrollView.contentSize.height)", file: file, line: line)
        XCTAssertTrue(spin(until: {
            scrollView.setContentOffset(CGPoint(x: 0, y: y - Double(scrollView.adjustedContentInset.top)), animated: false)
            let offset = Double(scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
            return abs(offset - y) < 1 && abs((self.page(reader, "return window.scrollY") as? Double ?? -1) - y) < 1
        }, timeout: 10), "scrolled down", file: file, line: line)
    }

    /// A reader on a long page (taller than 3200 points), settled.
    private func tallReader() throws -> ReaderViewController {
        let filler = (1...200).map { "Paragraph \($0) of filler text, long enough to wrap onto a second line on a phone." }
        let reader = try showReader("# Long\n\n" + filler.joined(separator: "\n\n") + "\n")
        XCTAssertTrue(spin(until: { (page(reader, "return document.documentElement.scrollHeight") as? Double ?? 0) > 3200 },
                           timeout: 15), "page tall enough to scroll")
        return reader
    }

    private final class StubPan: UIPanGestureRecognizer {
        private let stubbed: UIGestureRecognizer.State
        init(_ state: UIGestureRecognizer.State) { stubbed = state; super.init(target: nil, action: nil) }
        override var state: UIGestureRecognizer.State { get { stubbed } set {} }
    }

    /// Makes the page a little taller, as an image arriving would: the page tells the reader, whose
    /// restore (if it is short of its position) tries again.
    private func growPage(_ reader: ReaderViewController, by points: Int = 10) {
        _ = page(reader, "const d = document.createElement('div'); d.style.height = '\(points)px'; document.body.appendChild(d); return 1")
    }

    /// Grows the page every 0.1 s until the condition holds.
    private func growUntil(_ reader: ReaderViewController, timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        spin(until: { growPage(reader); spin(for: 0.1); return condition() }, timeout: timeout)
    }

    /// A restore that keeps trying (its position is past the end of the page) stops for good when
    /// the reader starts dragging, and does not pull the page back afterwards.
    func testDraggingTheReaderCancelsTheRestore() throws {
        let reader = try tallReader()
        reader.beginRestore(to: 1_000_000)
        let token = reader.restoreToken
        XCTAssertTrue(reader.isRestoringScroll)
        XCTAssertTrue(growUntil(reader, timeout: 10) { (reader.restoreLooks[token] ?? 0) >= 3 }, "it tries again as the page grows")

        reader.scrollPanChanged(StubPan(.changed)) // not the start of a drag: nothing happens
        XCTAssertTrue(reader.isRestoringScroll)
        reader.scrollPanChanged(StubPan(.began))
        XCTAssertFalse(reader.isRestoringScroll, "a drag ends the restore")
        XCTAssertEqual(reader.restoreAttempts[token] ?? 0, 0, "it never scrolled: the position is past the end of the page")
        let tries = reader.restoreLooks[token] ?? 0

        _ = page(reader, "window.scrollTo(0, 120); return window.scrollY")
        spin(for: 0.6)
        XCTAssertEqual(reader.restoreLooks[token], tries, "no more tries after the drag")
        let y = page(reader, "return window.scrollY") as? Double ?? -1
        XCTAssertEqual(y, 120, accuracy: 1, "the page stays where the reader put it")
    }

    /// An outline jump ends the restore as well.
    func testAnOutlineJumpCancelsTheRestore() throws {
        let reader = try tallReader()
        reader.beginRestore(to: 1_000_000)
        XCTAssertTrue(reader.isRestoringScroll)
        reader.scroll(to: OutlineHeading(level: 1, title: "Long", line: 1, anchor: "long"))
        XCTAssertFalse(reader.isRestoringScroll, "a jump ends the restore")
    }

    /// A newer load ends the older load's restore, and carries its position forward; the two do not
    /// fight over the page.
    func testANewerLoadSupersedesTheOlderRestore() throws {
        let previous = ReaderSettings.loadsRemoteImages
        addTeardownBlock { ReaderSettings.loadsRemoteImages = previous }
        let reader = try tallReader()
        reader.beginRestore(to: 1_000_000)
        let older = reader.restoreToken
        XCTAssertTrue(growUntil(reader, timeout: 10) { (reader.restoreLooks[older] ?? 0) >= 2 }, "the older restore is trying")

        let loaded = reader.pagesLoaded
        reader.setLoadsRemoteImages(!previous) // a newer load while the older restore still runs
        let tries = reader.restoreLooks[older] ?? 0
        XCTAssertNotEqual(reader.restoreToken, older, "the older restore is over")
        XCTAssertFalse(reader.isRestoringScroll)

        XCTAssertTrue(spin(until: { reader.pagesLoaded > loaded }, timeout: 20), "the newer page loaded")
        let newer = reader.restoreToken
        XCTAssertNotEqual(newer, older)
        XCTAssertTrue(reader.isRestoringScroll, "the newer load carries the position forward")
        XCTAssertTrue(growUntil(reader, timeout: 10) { (reader.restoreLooks[newer] ?? 0) >= 2 }, "the newer restore is trying")
        XCTAssertEqual(reader.restoreLooks[older], tries, "the older restore made no more tries")
        reader.scrollPanChanged(StubPan(.began))
    }

    /// The page is where the restore put it. When it is not, the log shows what the page and the
    /// scroll view say over the next second (RESTORE-DIAG), so a failure explains itself.
    private func assertAtTheReadingPosition(_ reader: ReaderViewController, file: StaticString = #filePath, line: UInt = #line) {
        func look() -> (y: Double, document: String, ready: String) {
            let a = page(reader, "return [window.scrollY, window.mdrDocumentId || '', document.readyState]") as? [Any]
            return (a?.first as? Double ?? -1, a?.dropFirst().first as? String ?? "?", a?.last as? String ?? "?")
        }
        let first = look()
        if abs(first.y - 3000) > 2 {
            var samples: [String] = []
            let started = ProcessInfo.processInfo.systemUptime
            for _ in 0..<5 {
                let l = look()
                let sv = reader.webView.scrollView
                samples.append(String(format: "%.2fs js %.0f doc %@ sv %.0f", ProcessInfo.processInfo.systemUptime - started, l.y, l.document, Double(sv.contentOffset.y + sv.adjustedContentInset.top)))
                spin(for: 0.2)
            }
            dumpTrace(reader, "the first read was off position", onlyIfBounced: false)
            let restore = reader.lastRestoreAnswer.map { "\($0.y) from doc \($0.document)" } ?? "none"
            print("RESTORE-DIAG first read \(first.y) from doc \(first.document) (\(first.ready)); the restore's last answer \(restore); commits \(reader.pagesCommitted), loads \(reader.pagesLoaded), alpha \(reader.webView.alpha), restoring \(reader.isRestoringScroll); " + samples.joined(separator: " | "))
        }
        XCTAssertEqual(first.y, 3000, accuracy: 2, "the page is where the reader was", file: file, line: line)
    }

    private func shortReader() throws -> ReaderViewController {
        let reader = try showReader("# Short\n\nA short note.\n")
        XCTAssertLessThan(page(reader, "return document.documentElement.scrollHeight") as? Double ?? 99999, 1500)
        return reader
    }

    /// A page that grows tall enough long after the restore began (more than the 2 s the restore
    /// once waited) still gets the reader's position: the restore waits for the page's height, not for a timer.
    func testARestoreLandsWhenThePageGrowsLate() throws {
        let reader = try shortReader()
        reader.beginRestore(to: 3000)
        let token = reader.restoreToken
        spin(for: 3)
        XCTAssertTrue(reader.isRestoringScroll, "still waiting for the page to get tall enough after 3 s")
        growPage(reader, by: 4000)
        XCTAssertTrue(spin(until: { !reader.isRestoringScroll }, timeout: 5), "the restore ends once it reaches the position")
        assertAtTheReadingPosition(reader)
        print("RESTORE-DIAG grows-late: scrolls issued \(reader.restoreAttempts[token] ?? 0), looks \(reader.restoreLooks[token] ?? 0)")
        XCTAssertLessThanOrEqual(reader.restoreAttempts[token] ?? 0, 4, "it tried when the height changed, not on a timer")
    }

    /// The same with an image: it has no height until it loads, which is late (a slow network).
    func testARestoreLandsWhenAnImageGrowsThePageLate() throws {
        let reader = try shortReader()
        reader.beginRestore(to: 3000)
        spin(for: 2.5)
        XCTAssertTrue(reader.isRestoringScroll, "still waiting after 2.5 s")
        let svg = "data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%2710%27%20height%3D%274000%27%2F%3E"
        _ = page(reader, "const i = document.createElement('img'); i.src = '\(svg)'; document.body.appendChild(i); return 1")
        XCTAssertTrue(spin(until: { !reader.isRestoringScroll }, timeout: 10), "the restore ends once the image has grown the page")
        assertAtTheReadingPosition(reader)
    }

    /// A page that never gets tall enough ends the restore at the backstop, and the page stays where it is.
    func testARestoreGivesUpWhenThePageNeverGetsTallEnough() throws {
        let reader = try shortReader()
        reader.restoreGiveUpAfter = 1
        let started = ProcessInfo.processInfo.systemUptime
        reader.beginRestore(to: 1_000_000)
        XCTAssertTrue(reader.isRestoringScroll)
        XCTAssertTrue(spin(until: { !reader.isRestoringScroll }, timeout: 5), "it gives up")
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 0.9, "not before the backstop")
    }

    /// The page's process dies while a reload waits for its scroll position: the wait ends with the
    /// crash, the page reloads once, where the reader was, and the wait's 2 s timer does nothing.
    func testACrashWhileWaitingForThePositionReloadsOnce() throws {
        let previous = ReaderSettings.loadsRemoteImages
        addTeardownBlock { ReaderSettings.loadsRemoteImages = previous }
        let reader = try tallReader()
        scrollDown(reader, to: 3000)
        spin(for: 0.3)

        let loaded = reader.pagesLoaded
        reader.setLoadsRemoteImages(!previous)
        XCTAssertTrue(reader.isWaitingForPosition, "the reload is waiting for the old page's position")
        reader.webViewWebContentProcessDidTerminate(reader.webView) // the crash
        XCTAssertFalse(reader.isWaitingForPosition, "the crash ends the wait")

        XCTAssertTrue(spin(until: { reader.pagesLoaded > loaded }, timeout: 20), "the page reloaded after the crash")
        // Ask once per look: a second ask after the loop could land mid-navigation and read nothing.
        var seen: Double?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            seen = page(reader, "return window.scrollY") as? Double
            if let seen, abs(seen - 3000) < 2 { break }
            spin(for: 0.05)
        }
        XCTAssertEqual(seen ?? -1, 3000, accuracy: 2, "the page opens where the reader was")
        spin(for: 2.5) // past the cancelled timer
        XCTAssertEqual(reader.pagesLoaded, loaded + 1, "one reload, not two")
    }

    /// The position kept for a reload or a crash is what the page reported, whatever the zoom scale is
    /// at that moment (a scale of 0.41 once turned 3000 into 7313); the scroll view's offset stands in
    /// only at a scale of 1. (WebKit does not let a test set the scale, so the decision itself is tested.)
    func testTheSavedPositionIsWhatThePageReportedNotTheOffsetOverAScaleInFlight() {
        XCTAssertEqual(ReaderViewController.savedPosition(reported: 3000, offset: 1230, zoomScale: 0.41), 3000)
        XCTAssertEqual(ReaderViewController.savedPosition(reported: 3000, offset: 3000, zoomScale: 1), 3000)
        XCTAssertEqual(ReaderViewController.savedPosition(reported: nil, offset: 3000, zoomScale: 1), 3000)
        XCTAssertEqual(ReaderViewController.savedPosition(reported: nil, offset: 3000, zoomScale: 0.41), 0, "not 7313")
        XCTAssertEqual(ReaderViewController.savedPosition(reported: nil, offset: -90, zoomScale: 1), 0)
        XCTAssertEqual(ReaderViewController.savedPosition(inFlight: 3000, reported: 0, offset: 3000, zoomScale: 1), 3000, "a late settled report does not win over the page's latest")
    }

    // MARK: Files beside the note

    /// A one-second H.264 video, 64 × 64 (10 frames; made with AVAssetWriter on a Mac: encoding
    /// one here was slow to start on CI's simulator).
    private static let videoBase64 = """
    AAAAHGZ0eXBtcDQyAAAAAWlzb21tcDQxbXA0MgAAAAFtZGF0AAAAAAAAAfcAAAA1BgUtR1ZK3FxMQz+U78URPNFDqAEAAAMAAQMA
    AAMAAQIAAeYACwAAAwAAAwACoNAMA5E/AYAAAABCJbggH94I5Uz/gswem1DbsxXjonrQARKPDP577/GSeFuAuF+IF7dnM2rw+ngo
    TEDJBgAAF5QK//gGTCPok4aQl7fhAAAAJSHhEF/+QA0dH/7DxWfGmsIZsIXOUZPva1yUxnCb+KAAkKBb+zgAAAAgIaiChL/9LnYh
    w/9nEbHZaS4OrL63VIT5q8YAH/GUtkAAAAAmAajBj//+JAo/C85srttK9lO+IZmZWmcnP+ah+v3H/owAUfpuWsAAAAAmAajDj//+
    6PphH2DlzZX02U74jESw4fP6nY/z927D2cgAhWzb8YAAAAAoIeMhoiX//lMJVJ//xyf9TY9Y+M2RaaZ1lo+0UHgyjY20+AB/LFvE
    GAAAABchqQaEv0lLBV5wMyRlsjX6ScQATCOkOQAAACcBqUWJP/rJ3890j+2ToQ75AVy2HLSWuW3dhFej39WEh2QAYeUxpMAAAAAk
    AalHiT/htkPOl5Hah/56AldDyaNdZ19IGUv6WVBgAGTkipJAAAAAKSHlJaIl//5TCVSf/8eJ/1Lj/X52bGiCsUs9e+KLeEJvWuJY
    ACcrZStqAAADTG1vb3YAAABsbXZoZAAAAADnOlFZ5zpRWQAAAlgAAAJYAAEAAAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAA
    AQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAALYdHJhawAAAFx0a2hkAAAAAec6UVnnOlFZ
    AAAAAQAAAAAAAAJYAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAABAAAAAQAAAAAAA
    JGVkdHMAAAAcZWxzdAAAAAAAAAABAAACWAAAAHgAAQAAAAACUG1kaWEAAAAgbWRoZAAAAADnOlFZ5zpRWQAAAlgAAAJYVcQAAAAA
    ADFoZGxyAAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAQ29yZSBNZWRpYSBWaWRlbwAAAAH3bWluZgAAABR2bWhkAAAAAQAAAAAAAAAA
    AAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABt3N0YmwAAAChc3RzZAAAAAAAAAABAAAAkWF2YzEAAAAAAAAA
    AQAAAAAAAAAAAAAAAAAAAAAAQABAAEgAAABIAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAAn
    YXZjQwFkAAv/4QAMJ2QAC6xWUMN4EGEUAQAEKO48sP34+AAAAAAKZmllbAEAAAAACmNocm0AAAAAABhzdHRzAAAAAAAAAAEAAAAK
    AAAAPAAAAGBjdHRzAAAAAAAAAAoAAAABAAAAeAAAAAEAAAEsAAAAAQAAAHgAAAABAAAAAAAAAAEAAAA8AAAAAQAAASwAAAABAAAA
    eAAAAAEAAAAAAAAAAQAAADwAAAABAAAAeAAAABRzdHNzAAAAAAAAAAEAAAABAAAAFnNkdHAAAAAAIBAQGBgQEBgYEAAAABxzdHNj
    AAAAAAAAAAEAAAABAAAACgAAAAEAAAA8c3RzegAAAAAAAAAAAAAACgAAAH8AAAApAAAAJAAAACoAAAAqAAAALAAAABsAAAArAAAA
    KAAAAC0AAAAUc3RjbwAAAAAAAAABAAAALA==
    """

    /// A video beside the note (Files grants the note alone): the page says the folder is needed,
    /// its link opens the folder picker at that folder, and once the folder is granted the page
    /// reloads without the note and the video loads.
    func testVideoBesideTheNoteNeedsItsFolderThenPlays() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Surf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let video = try XCTUnwrap(Data(base64Encoded: Self.videoBase64, options: .ignoreUnknownCharacters))
        try video.write(to: folder.appendingPathComponent("surf-clip.mp4"))
        let note = folder.appendingPathComponent("Video-in-Markdown.md")
        try Data("# Video\n\n![Surf clip](surf-clip.mp4)\n".utf8).write(to: note)
        XCTAssertTrue(FolderAccess.referencesLocalFiles("![Surf clip](surf-clip.mp4)"))
        XCTAssertFalse(FolderAccess.referencesLocalFiles("![Surf](https://example.com/surf.mp4) [top](#video)"))

        var granted = false
        FolderAccess.readableForTesting = { _ in granted }
        addTeardownBlock { FolderAccess.readableForTesting = nil }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: note))
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        // BundleWarmUp starts WebKit before this test; the first page then finishes in about a second.
        XCTAssertTrue(spin(until: { reader.pagesLoaded > 0 }, timeout: 20), "page loaded")

        XCTAssertTrue(reader.needsFolderAccess)
        let link = page(reader, "const a = document.querySelector('.mdr-folder-note a'); return a ? a.getAttribute('href') : null") as? String
        XCTAssertEqual(link, ReaderPage.allowFolderURL.absoluteString, "the note asks for the folder")
        XCTAssertEqual((page(reader, "return document.querySelector('.mdr-folder-note').textContent") as? String)?
            .contains(folder.lastPathComponent), true, "it names the folder")
        let pageURL = try XCTUnwrap(reader.webView.url)
        XCTAssertEqual(ReaderPage.action(for: ReaderPage.allowFolderURL, pageURL: pageURL, isTap: true), .allowFolderAccess)
        XCTAssertEqual(ReaderPage.action(for: ReaderPage.allowFolderURL, pageURL: pageURL, isTap: false), .ignore)

        // The reader's part is the picker it asks for and what it does with the folder chosen. The system's
        // picker is another process's view (it takes seconds to come up and go away on a loaded runner), so
        // it is not shown; the choice below is delivered the way the picker delivers it.
        var shown: UIDocumentPickerViewController?
        reader.presentFolderPickerForTesting = { shown = $0 }
        reader.askForFolderAccess()
        let picker = try XCTUnwrap(reader.folderPicker, "the folder picker")
        XCTAssertTrue(shown === picker, "the reader hands the picker over to be shown")
        XCTAssertTrue(picker.delegate === reader, "the reader hears the choice")
        XCTAssertEqual(picker.directoryURL?.standardizedFileURL, folder.standardizedFileURL, "opened at the note's folder")

        granted = true
        let loaded = reader.pagesLoaded
        reader.documentPicker(picker, didPickDocumentsAt: [folder])
        XCTAssertTrue(spin(until: { reader.pagesLoaded > loaded }, timeout: 20), "reloaded")
        XCTAssertFalse(reader.needsFolderAccess)
        XCTAssertEqual(page(reader, "return document.querySelectorAll('.mdr-folder-note').length") as? Int, 0, "no note")
        XCTAssertTrue(spin(until: {
            (self.page(reader, "const v = document.querySelector('video'); return v && !v.error ? v.readyState : -1") as? Int ?? -1) >= 1
        }, timeout: 15), "the video beside the note loads: \(page(reader, "const v = document.querySelector('video'); return v ? [v.readyState, v.error && v.error.code, v.currentSrc].join(' ') : 'none'") ?? "nil")")
    }
}
