import HashmarkCore
import UIKit
import WebKit
import XCTest
@testable import HashmarkReader

/// The iOS reader: the Mac app's rendering pipeline, in a page with no script and no network.
final class ReaderTests: XCTestCase {
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    private func spin(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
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
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url))
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        XCTAssertTrue(spin(until: { reader.pagesLoaded > 0 }, timeout: 60), "page loaded")
        return reader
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

        // Scroll once the page is tall enough to reach 3000 (layout can lag didFinish on a cold
        // simulator, and an early scrollTo stops short), and scroll again if a late layout reset it.
        XCTAssertTrue(spin(until: { (page(reader, "return document.documentElement.scrollHeight") as? Double ?? 0) > 3200 },
                           timeout: 15), "page tall enough to scroll")
        XCTAssertTrue(spin(until: {
            if abs(scrollY() - 3000) < 1 { return true }
            _ = page(reader, "window.scrollTo(0, 3000); return window.scrollY")
            return abs(scrollY() - 3000) < 1
        }, timeout: 10), "scrolled down: \(scrollY())")
        for on in [true, false] {
            let loaded = reader.pagesLoaded
            reader.setLoadsRemoteImages(on)
            XCTAssertTrue(spin(until: { reader.pagesLoaded > loaded }, timeout: 20), "reloaded")
            XCTAssertEqual(page(reader, "return document.body.classList.contains('mdr-remote-off')") as? Bool, !on,
                           "the new page has remote images \(on ? "on" : "off")")
            XCTAssertTrue(spin(until: { abs(scrollY() - 3000) < 2 }, timeout: 5),
                          "still where the reader was with remote images \(on ? "on" : "off"): \(scrollY())")
        }
    }

    // MARK: Keeping the position: cancellation and crashes

    /// A reader on a long page (taller than 3200 points), settled.
    private func tallReader() throws -> ReaderViewController {
        let filler = (1...200).map { "Paragraph \($0) of filler text, long enough to wrap onto a second line on a phone." }
        let reader = try showReader("# Long\n\n" + filler.joined(separator: "\n\n") + "\n")
        XCTAssertTrue(spin(until: { (page(reader, "return document.documentElement.scrollHeight") as? Double ?? 0) > 3200 },
                           timeout: 15), "page tall enough to scroll")
        reader.restoreRetryInterval = 0.05
        return reader
    }

    private final class StubPan: UIPanGestureRecognizer {
        private let stubbed: UIGestureRecognizer.State
        init(_ state: UIGestureRecognizer.State) { stubbed = state; super.init(target: nil, action: nil) }
        override var state: UIGestureRecognizer.State { get { stubbed } set {} }
    }

    /// A restore that keeps trying (its position is past the end of the page) stops for good when
    /// the reader starts dragging, and does not pull the page back afterwards.
    func testDraggingTheReaderCancelsTheRestore() throws {
        let reader = try tallReader()
        reader.beginRestore(to: 1_000_000)
        let token = reader.restoreToken
        XCTAssertTrue(reader.isRestoringScroll)
        XCTAssertTrue(spin(until: { (reader.restoreAttempts[token] ?? 0) >= 3 }, timeout: 10), "it keeps trying")

        reader.scrollPanChanged(StubPan(.changed)) // not the start of a drag: nothing happens
        XCTAssertTrue(reader.isRestoringScroll)
        reader.scrollPanChanged(StubPan(.began))
        XCTAssertFalse(reader.isRestoringScroll, "a drag ends the restore")
        let tries = reader.restoreAttempts[token] ?? 0

        _ = page(reader, "window.scrollTo(0, 120); return window.scrollY")
        spin(for: 0.6)
        XCTAssertEqual(reader.restoreAttempts[token], tries, "no more tries after the drag")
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
        XCTAssertTrue(spin(until: { (reader.restoreAttempts[older] ?? 0) >= 2 }, timeout: 10), "the older restore is trying")

        let loaded = reader.pagesLoaded
        reader.setLoadsRemoteImages(!previous) // a newer load while the older restore still runs
        let tries = reader.restoreAttempts[older] ?? 0
        XCTAssertNotEqual(reader.restoreToken, older, "the older restore is over")
        XCTAssertFalse(reader.isRestoringScroll)

        XCTAssertTrue(spin(until: { reader.pagesLoaded > loaded }, timeout: 20), "the newer page loaded")
        let newer = reader.restoreToken
        XCTAssertNotEqual(newer, older)
        XCTAssertTrue(reader.isRestoringScroll, "the newer load carries the position forward")
        XCTAssertTrue(spin(until: { (reader.restoreAttempts[newer] ?? 0) >= 2 }, timeout: 10), "the newer restore is trying")
        XCTAssertEqual(reader.restoreAttempts[older], tries, "the older restore made no more tries")
        reader.scrollPanChanged(StubPan(.began))
    }

    /// The page's process dies while a reload waits for its scroll position: the wait ends with the
    /// crash, the page reloads once, where the reader was, and the wait's 2 s timer does nothing.
    func testACrashWhileWaitingForThePositionReloadsOnce() throws {
        let previous = ReaderSettings.loadsRemoteImages
        addTeardownBlock { ReaderSettings.loadsRemoteImages = previous }
        let reader = try tallReader()
        _ = page(reader, "window.scrollTo(0, 3000); return window.scrollY")
        XCTAssertTrue(spin(until: { abs((page(reader, "return window.scrollY") as? Double ?? 0) - 3000) < 1 }, timeout: 10))
        let scrollView = reader.webView.scrollView
        scrollView.setContentOffset(CGPoint(x: 0, y: 3000 - scrollView.adjustedContentInset.top), animated: false)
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
        // A cold simulator can take most of 20 s to launch the WebContent process (18.7 s once on CI).
        XCTAssertTrue(spin(until: { reader.pagesLoaded > 0 }, timeout: 60), "page loaded")

        XCTAssertTrue(reader.needsFolderAccess)
        let link = page(reader, "const a = document.querySelector('.mdr-folder-note a'); return a ? a.getAttribute('href') : null") as? String
        XCTAssertEqual(link, ReaderPage.allowFolderURL.absoluteString, "the note asks for the folder")
        XCTAssertEqual((page(reader, "return document.querySelector('.mdr-folder-note').textContent") as? String)?
            .contains(folder.lastPathComponent), true, "it names the folder")
        let pageURL = try XCTUnwrap(reader.webView.url)
        XCTAssertEqual(ReaderPage.action(for: ReaderPage.allowFolderURL, pageURL: pageURL, isTap: true), .allowFolderAccess)
        XCTAssertEqual(ReaderPage.action(for: ReaderPage.allowFolderURL, pageURL: pageURL, isTap: false), .ignore)

        reader.askForFolderAccess()
        let picker = try XCTUnwrap(reader.folderPicker, "the folder picker")
        XCTAssertEqual(picker.directoryURL?.standardizedFileURL, folder.standardizedFileURL, "opened at the note's folder")
        // It comes up a moment later on iOS 27 (it's another process's view); put it away again.
        if spin(until: { reader.presentedViewController === picker }, timeout: 10) {
            var dismissed = false
            reader.dismiss(animated: false) { dismissed = true }
            XCTAssertTrue(spin(until: { dismissed }, timeout: 5))
        }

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
