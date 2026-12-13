import AppKit
import WebKit
import XCTest
@testable import Hashmark
@testable import HashmarkCore

/// Find highlights after the document changes on disk (a background reload) or in the editor:
/// the preview's highlights are found again in the new page, the current one follows the old
/// current match, and the editor keeps the top of the document in view.
final class FindHighlightReloadTests: XCTestCase {
    static let doc = """
    # Find

    alpha needle beta

    Needle gamma needles

    last needle

    """

    static let longDoc: String = {
        var t = "# Find\n\nalpha needle beta\n\n"
        for i in 1...150 { t += "Paragraph \(i) of filler text.\n\n" }
        return t + "middle needle\n\n" + (1...100).map { "More \($0).\n\n" }.joined() + "last needle\n"
    }()

    private func open(_ text: String, mode: ViewMode) throws -> (MarkdownDocument, DocumentWindowController, URL) {
        let dir = try makeTempDirectory()
        let url = dir.appendingPathComponent("Find.md")
        try Data(text.utf8).write(to: url)
        let previous = ViewMode.stored
        ViewMode.stored = mode
        defer { ViewMode.stored = previous }
        let document = try MarkdownDocument(contentsOf: url, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        document.showWindows()
        addTeardownBlock {
            document.updateChangeCount(.changeCleared)
            document.close()
        }
        let controller = try XCTUnwrap(document.mainController)
        XCTAssertTrue(spin(until: { controller.preview.hasShownContent }, timeout: 15))
        spin(for: 1.5) // file modification dates have 1 s resolution
        return (document, controller, url)
    }

    private func findMenu(_ action: NSTextFinder.Action, in window: NSWindow) -> Bool {
        let item = NSMenuItem(title: "Find", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "")
        item.tag = action.rawValue
        var responder: NSResponder? = window.firstResponder
        while let r = responder, !r.responds(to: item.action) { responder = r.nextResponder }
        guard let target = responder else { return false }
        if let validator = target as? NSMenuItemValidation, !validator.validateMenuItem(item) { return false }
        return target.tryToPerform(item.action!, with: item)
    }

    private func editableFields(in view: NSView) -> [NSTextField] {
        var fields: [NSTextField] = []
        if let field = view as? NSTextField, field.isEditable { fields.append(field) }
        for sub in view.subviews { fields += editableFields(in: sub) }
        return fields
    }

    private func bridge(_ controller: DocumentWindowController, _ script: String) -> Any? {
        var result: Result<Any, Error>?
        controller.preview.evaluateInBridgeWorld(script) { result = $0 }
        spin(until: { result != nil })
        return try? result?.get()
    }

    /// Changes the file from another process's point of view (a coordinated write).
    private func writeOnDisk(_ text: String, to url: URL) {
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { target in
            try? Data(text.utf8).write(to: target)
        }
        XCTAssertNil(error)
    }

    private func searchInPreview(_ query: String, _ controller: DocumentWindowController, returns: Int = 0) throws {
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.makeFirstResponder(controller.preview.webView))
        XCTAssertTrue(findMenu(.showFindInterface, in: window), "Edit ▸ Find reaches the preview")
        let bar = try XCTUnwrap(controller.previewFindBarForTesting)
        let field = try XCTUnwrap(editableFields(in: bar).first)
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        field.currentEditor()?.insertText(query)
        // Typing finds the first match only with incremental search. The plain find bar (macOS 27.0
        // and 27.1, which is what the hosted CI runner has) searches on Return.
        if !FindBarSupport.searchesIncrementally {
            field.currentEditor()?.insertNewline(nil)
            spin(for: 0.6)
        }
        for _ in 0..<returns {
            field.currentEditor()?.insertNewline(nil)
            spin(for: 0.6)
        }
        spin(for: 1.0)
    }

    struct Box { let current: Bool; let rect: CGRect }
    struct Snapshot { let boxes: [Box]; let matches: [CGRect] }

    /// The highlight boxes in the page, and where the matches of "needle" are in the page's text.
    private func snapshot(_ controller: DocumentWindowController, query: String = "needle") -> Snapshot {
        let json = bridge(controller, """
        const layer = document.getElementById("mdr-find-layer");
        const boxes = layer ? [...layer.children].map(b => [b.id === "mdr-find-current", parseFloat(b.style.left),
          parseFloat(b.style.top), parseFloat(b.style.width), parseFloat(b.style.height)]) : [];
        const text = [];
        const root = document.getElementById("mdr-content");
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        const q = query.toLowerCase();
        let n; while ((n = walker.nextNode())) {
          const s = n.nodeValue.toLowerCase(); let i = 0;
          while ((i = s.indexOf(q, i)) >= 0) {
            const r = document.createRange(); r.setStart(n, i); r.setEnd(n, i + q.length);
            const b = r.getBoundingClientRect(); text.push([b.left + window.scrollX, b.top + window.scrollY, b.width, b.height]);
            i += q.length;
          }
        }
        return JSON.stringify({boxes, text});
        """.replacingOccurrences(of: "const q = query", with: "const q = \(Self.jsString(query))")) as? String ?? "{}"
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        func rects(_ key: String) -> [[Double]] { (object[key] as? [[Any]])?.map { $0.compactMap { ($0 as? NSNumber)?.doubleValue } } ?? [] }
        let boxes = (object["boxes"] as? [[Any]] ?? []).map { row -> Box in
            let n = row.dropFirst().compactMap { ($0 as? NSNumber)?.doubleValue }
            return Box(current: (row.first as? Bool) ?? false, rect: CGRect(x: n[0], y: n[1], width: n[2], height: n[3]))
        }
        let matches = rects("text").map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
        return Snapshot(boxes: boxes, matches: matches)
    }

    private static func jsString(_ s: String) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)!.dropFirst().dropLast().description
    }

    /// Every match has a highlight over it, and no highlight is anywhere else.
    private func covers(_ s: Snapshot, matches expected: Int) -> Bool {
        let highlights = s.boxes.filter { !$0.current }
        guard s.matches.count == expected, highlights.count == expected else { return false }
        return s.matches.allSatisfy { match in
            highlights.contains { box in
                abs(box.rect.midY - match.midY) < 4 && abs(box.rect.minX - match.minX) < 4 && abs(box.rect.maxX - match.maxX) < 4
            }
        }
    }

    /// Waits until the preview page itself shows (or no longer shows) `text`: the model has the new
    /// text before the page does, and the old page's highlights still cover its old matches.
    private func waitForPage(_ controller: DocumentWindowController, containing text: String, is shown: Bool = true,
                             file: StaticString = #filePath, line: UInt = #line) {
        let script = "return document.getElementById('mdr-content').innerText.includes(\(Self.jsString(text)))"
        XCTAssertTrue(spin(until: { (self.bridge(controller, script) as? Bool) == shown }, timeout: 20),
                      "the preview page \(shown ? "shows" : "no longer shows") \(text)", file: file, line: line)
    }

    /// The page's highlights once they cover the matches (and `also` holds). Find draws them a
    /// moment after WebKit reports its matches, and a reload redraws them on the page's next
    /// animation frame, which a busy runner can delay by seconds: wait for that, not a fixed time.
    /// If it never happens the last snapshot comes back, and the caller's assertions say what's wrong.
    private func settledSnapshot(_ controller: DocumentWindowController, matches expected: Int,
                                 also: (Snapshot) -> Bool = { _ in true }) -> Snapshot {
        var last = snapshot(controller)
        _ = spin(until: {
            last = snapshot(controller)
            return covers(last, matches: expected) && also(last)
        }, timeout: 20)
        return last
    }

    /// Every match has a highlight over it, and no highlight is anywhere else.
    private func assertHighlightsCoverMatches(_ s: Snapshot, matches expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.matches.count, expected, "matches in the page", file: file, line: line)
        let highlights = s.boxes.filter { !$0.current }
        XCTAssertEqual(highlights.count, s.matches.count, "one highlight per match: \(s)", file: file, line: line)
        for match in s.matches {
            let covered = highlights.contains { box in
                abs(box.rect.midY - match.midY) < 4 && abs(box.rect.minX - match.minX) < 4 && abs(box.rect.maxX - match.maxX) < 4
            }
            XCTAssertTrue(covered, "no highlight over the match at \(match): \(s)", file: file, line: line)
        }
    }

    private func currentBox(_ s: Snapshot) -> CGRect? { s.boxes.first { $0.current }?.rect }

    // MARK: Preview

    func testPreviewHighlightsFollowABackgroundReloadThatAddsLinesAbove() throws {
        let (_, controller, url) = try open(Self.doc, mode: .preview)
        try searchInPreview("needle", controller)
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 4), matches: 4)

        writeOnDisk("Inserted line one\n\nInserted line two\n\n" + Self.doc, to: url)
        XCTAssertTrue(spin(until: { controller.lastRendered?.html.contains("Inserted") == true }, timeout: 15))
        waitForPage(controller, containing: "Inserted line two")
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 4), matches: 4)
    }

    /// The page marks every match even when WebKit's report is short of them: only the current
    /// match came (it can arrive before the full list, or the full list never does), or the list
    /// lacks rectangles. It once left one highlight for four matches, for good.
    func testPreviewHighlightsEveryMatchWhenWebKitReportsOnlyTheCurrentOne() throws {
        let (_, controller, _) = try open(Self.doc, mode: .preview)
        let matches = snapshot(controller).matches
        XCTAssertEqual(matches.count, 4)
        let first = try XCTUnwrap(matches.first)
        let current = [first.minX, first.minY, first.width, first.height]
        _ = bridge(controller, """
            window.__mdr.setCurrentFindMatch(\(current), "needle", true, 0);
            return 1;
            """)
        let afterCurrent = snapshot(controller)
        assertHighlightsCoverMatches(afterCurrent, matches: 4)
        XCTAssertNotNil(currentBox(afterCurrent), "the current match is marked")
    }

    func testPreviewHighlightsEveryMatchWhenWebKitReportsFewerRectangles() throws {
        let (_, controller, _) = try open(Self.doc, mode: .preview)
        let matches = snapshot(controller).matches
        XCTAssertEqual(matches.count, 4)
        let some = matches.prefix(2).map { [$0.minX, $0.minY, $0.width, $0.height] }
        _ = bridge(controller, """
            window.__mdr.setFindHighlights(\(some), null, "needle", true, 0);
            return 1;
            """)
        assertHighlightsCoverMatches(snapshot(controller), matches: 4)
    }

    func testPreviewHighlightsFollowABackgroundReloadThatRemovesLinesAbove() throws {
        let (_, controller, url) = try open(Self.longDoc, mode: .preview)
        try searchInPreview("needle", controller)
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 3), matches: 3)

        var parts = Self.longDoc.components(separatedBy: "\n\n")
        parts.removeSubrange(3..<(3 + 140)) // filler between the first and the middle match
        writeOnDisk(parts.joined(separator: "\n\n"), to: url)
        XCTAssertTrue(spin(until: { !controller.textView.string.contains("Paragraph 100 of filler") }, timeout: 15))
        waitForPage(controller, containing: "Paragraph 100 of filler", is: false)
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 3), matches: 3)
    }

    func testSplitViewPreviewHighlightsFollowABackgroundReload() throws {
        let (_, controller, url) = try open(Self.longDoc, mode: .split)
        try searchInPreview("needle", controller)
        writeOnDisk("Inserted at top\n\n" + Self.longDoc, to: url)
        XCTAssertTrue(spin(until: { controller.textView.string.hasPrefix("Inserted") }, timeout: 15))
        waitForPage(controller, containing: "Inserted at top")
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 3), matches: 3)
    }

    /// The current (orange) match stays on the match it was on, even when the change adds a
    /// match above it.
    func testPreviewCurrentMatchFollowsTheOldCurrentMatch() throws {
        let (_, controller, url) = try open(Self.longDoc, mode: .preview)
        // The search makes the first match current; each Return moves to the next.
        try searchInPreview("needle", controller, returns: 2)
        let before = settledSnapshot(controller, matches: 3, also: { self.currentMatchIndex($0) != nil })
        let indexBefore = try XCTUnwrap(currentMatchIndex(before), "a current match is marked")
        XCTAssertGreaterThan(indexBefore, 0, "Return moved the current match past the first")

        writeOnDisk("needle added at the top\n\n" + Self.longDoc, to: url)
        XCTAssertTrue(spin(until: { controller.textView.string.hasPrefix("needle added") }, timeout: 15))
        let after = settledSnapshot(controller, matches: 4, also: { self.currentMatchIndex($0) == indexBefore + 1 })
        assertHighlightsCoverMatches(after, matches: 4)
        let indexAfter = try XCTUnwrap(currentMatchIndex(after), "the current match is still marked")
        // One match was added above it, so it's one place further down the list.
        XCTAssertEqual(indexAfter, indexBefore + 1, "the current match is still the same one")
    }

    /// Which match (in page order) the current-match marker is on.
    private func currentMatchIndex(_ s: Snapshot) -> Int? {
        guard let current = currentBox(s) else { return nil }
        return s.matches.firstIndex { abs($0.midY - current.midY) < 4 }
    }

    /// No matches any more: the highlights go. Matches again later: they come back.
    func testPreviewHighlightsClearWhenNothingMatchesAndReturnWithTheMatches() throws {
        let (_, controller, url) = try open(Self.doc, mode: .preview)
        try searchInPreview("needle", controller)
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 4), matches: 4)

        let without = Self.doc.replacingOccurrences(of: "needle", with: "pin", options: .caseInsensitive)
        writeOnDisk(without, to: url)
        XCTAssertTrue(spin(until: { controller.textView.string == without }, timeout: 15))
        XCTAssertTrue(spin(until: { snapshot(controller).boxes.isEmpty }, timeout: 20),
                      "no highlights when nothing matches: \(snapshot(controller))")

        writeOnDisk(Self.doc, to: url)
        XCTAssertTrue(spin(until: { controller.textView.string == Self.doc }, timeout: 15))
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 4), matches: 4)
    }

    /// An edit in the editor re-renders the preview too.
    func testPreviewHighlightsFollowAnEditInTheEditor() throws {
        let (_, controller, _) = try open(Self.doc, mode: .split)
        try searchInPreview("needle", controller)
        let tv = controller.textView
        tv.insertText("Inserted in the editor\n\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(spin(until: { controller.lastRendered?.html.contains("Inserted in the editor") == true }, timeout: 15))
        waitForPage(controller, containing: "Inserted in the editor")
        assertHighlightsCoverMatches(settledSnapshot(controller, matches: 4), matches: 4)
    }

    // MARK: Editor

    /// Live reload used to clamp the editor's scroll to 0, but the top of the document is at a
    /// negative offset (under the toolbar, and the editor's find bar when it's open): the first
    /// lines, and the find match on them, scrolled out of sight.
    func testEditorKeepsTheTopOfTheDocumentInViewAfterABackgroundReload() throws {
        for mode in [ViewMode.editor, .live] {
            let (_, controller, url) = try open(Self.doc, mode: mode)
            let window = try XCTUnwrap(controller.window)
            let tv = controller.textView
            XCTAssertTrue(window.makeFirstResponder(tv))
            XCTAssertTrue(findMenu(.showFindInterface, in: window))
            let bar = try XCTUnwrap(tv.enclosingScrollView?.findBarView)
            let field = try XCTUnwrap(editableFields(in: bar).first)
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
            field.currentEditor()?.insertText("needle")
            field.currentEditor()?.insertNewline(nil)
            spin(for: 1.0)
            let clip = tv.enclosingScrollView!.contentView
            let before = clip.bounds.minY
            XCTAssertLessThan(before, 0, "\(mode): the top of the document is above offset 0")
            let selection = tv.selectedRange()

            writeOnDisk("Inserted line one\nInserted line two\n" + Self.doc, to: url)
            XCTAssertTrue(spin(until: { tv.string.hasPrefix("Inserted") }, timeout: 15))
            spin(for: 1.5)
            XCTAssertEqual(clip.bounds.minY, before, accuracy: 0.5, "\(mode): the top stays in view")
            // The selection (the current match) moved with its text.
            let expected = (tv.string as NSString).range(of: "needle", options: .caseInsensitive)
            XCTAssertEqual(tv.selectedRange().location, expected.location, "\(mode): selection \(selection)")
        }
    }
}
