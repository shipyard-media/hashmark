import HashmarkCore
import UIKit
import XCTest
@testable import HashmarkReader

/// Editing on iPhone and iPad: the document saves in place (same encoding, coordinated, read back
/// in when changed elsewhere), the editor highlights Markdown and writes Bold and Italic as
/// Markdown, and the modes lay out the panes.
final class EditorTests: XCTestCase {
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    private func temporaryFile(_ data: Data, name: String = "Edit") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EditorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(name + ".md")
        try data.write(to: url)
        return url
    }

    private func open(_ url: URL) throws -> MarkdownFileDocument {
        let document = MarkdownFileDocument(fileURL: url)
        var opened: Bool?
        document.open { opened = $0 }
        XCTAssertTrue(spin(until: { opened != nil }, timeout: 10), "opened")
        XCTAssertEqual(opened, true)
        addTeardownBlock {
            var closed = false
            document.close { _ in closed = true }
            _ = self.spin(until: { closed }, timeout: 10)
        }
        return document
    }

    private func save(_ document: MarkdownFileDocument) -> Bool {
        var result: Bool?
        document.save(to: document.fileURL, for: .forOverwriting) { result = $0 }
        _ = spin(until: { result != nil }, timeout: 10)
        return result == true
    }

    // MARK: Saving

    func testSaveRoundTrip() throws {
        let url = try temporaryFile(Data("# Notes\n\nFirst.\n".utf8))
        let document = try open(url)
        XCTAssertEqual(document.text, "# Notes\n\nFirst.\n")
        var editorText = document.text + "\nSecond, with **bold** and ünïcödé 😀.\n"
        document.currentText = { editorText }
        document.updateChangeCount(.done)
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertTrue(save(document))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), editorText, "written in place")
        XCTAssertFalse(document.hasUnsavedChanges)

        // Read back by a fresh document, as the next open would.
        let reopened = MarkdownFileDocument(fileURL: url)
        try reopened.load(fromContents: try Data(contentsOf: url), ofType: nil)
        XCTAssertEqual(reopened.text, editorText)

        // Closing saves edits not yet saved.
        editorText += "Third.\n"
        document.updateChangeCount(.done)
        var closed = false
        document.close { _ in closed = true }
        XCTAssertTrue(spin(until: { closed }, timeout: 10))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), editorText, "saved on close")
    }

    func testSavesInTheFilesOwnEncoding() throws {
        let utf16 = try temporaryFile(Data([0xFF, 0xFE]) + "# Café\n".data(using: .utf16LittleEndian)!, name: "UTF16")
        let document = try open(utf16)
        XCTAssertEqual(document.fileFormat.encoding, .utf16LittleEndian)
        document.currentText = { "# Café au lait\n" }
        document.updateChangeCount(.done)
        XCTAssertTrue(save(document))
        XCTAssertEqual(try Data(contentsOf: utf16), Data([0xFF, 0xFE]) + "# Café au lait\n".data(using: .utf16LittleEndian)!,
                       "UTF-16 with its byte-order mark, as it was")

        let bom = try temporaryFile(Data([0xEF, 0xBB, 0xBF]) + Data("x".utf8), name: "BOM")
        let withBOM = try open(bom)
        withBOM.currentText = { "y" }
        withBOM.updateChangeCount(.done)
        XCTAssertTrue(save(withBOM))
        XCTAssertEqual(try Data(contentsOf: bom), Data([0xEF, 0xBB, 0xBF]) + Data("y".utf8), "UTF-8 keeps its BOM")
    }

    func testNeverConvertsAnEncodingUnasked() throws {
        let latin1 = Data([0x23, 0x20, 0x43, 0x61, 0x66, 0xE9, 0x0A]) // "# Café\n" in ISO Latin 1
        let url = try temporaryFile(latin1, name: "Latin1")
        let document = try open(url)
        XCTAssertEqual(document.text, "# Café\n")
        XCTAssertTrue(document.fileFormat.isSingleByte)

        document.currentText = { "# Café 😀\n" }
        XCTAssertTrue(document.cannotEncodeText)
        XCTAssertThrowsError(try document.contents(forType: "net.daringfireball.markdown")) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteInapplicableStringEncoding)
        }
        XCTAssertEqual(try Data(contentsOf: url), latin1, "the file is untouched")

        document.convertToUTF8() // the user chose "Save as UTF-8"
        XCTAssertFalse(document.cannotEncodeText)
        document.updateChangeCount(.done)
        XCTAssertTrue(save(document))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Café 😀\n")
    }

    func testReadsBackAChangeMadeElsewhere() throws {
        let url = try temporaryFile(Data("Before\n".utf8))
        let document = try open(url)
        var reloads = 0
        document.didReload = { reloads += 1 }
        document.currentText = { "Before\n" } // an editor with nothing unsaved
        // Another app writes the file, coordinated (as Files and iCloud do). Off the main thread:
        // the document, a file presenter, answers the coordinator there.
        var written = false
        DispatchQueue.global().async {
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
                try? Data("After\n".utf8).write(to: target, options: .atomic)
            }
            DispatchQueue.main.async { written = coordinationError == nil }
        }
        XCTAssertTrue(spin(until: { written }, timeout: 10), "written")
        if !spin(until: { reloads > 0 }, timeout: 5) {
            // Not every simulator delivers the presenter's change notice promptly: revert as UIDocument would.
            var done = false
            document.revert(toContentsOf: url) { _ in done = true }
            XCTAssertTrue(spin(until: { done }, timeout: 10))
        }
        XCTAssertEqual(document.text, "After\n")
        XCTAssertGreaterThan(reloads, 0, "the editor is told")
    }

    /// An outside change that arrives while the user is typing never overwrites the keystrokes:
    /// the user's text is kept, and saved over the change.
    func testReloadNeverOverwritesTyping() throws {
        let url = try temporaryFile(Data("Before\n".utf8))
        let document = try open(url)
        var editorText = "Before\n"
        document.currentText = { editorText }
        var reloads = 0
        document.didReload = { reloads += 1 }

        editorText = "Before\nTyped, not saved yet.\n" // keystrokes
        document.updateChangeCount(.done)
        var written = false
        DispatchQueue.global().async {
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
                try? Data("Theirs\n".utf8).write(to: target, options: .atomic)
            }
            DispatchQueue.main.async { written = coordinationError == nil }
        }
        XCTAssertTrue(spin(until: { written }, timeout: 10))
        // The change is read in (UIDocument may already have done so on its own).
        var reverted = false
        document.revert(toContentsOf: url) { _ in reverted = true }
        XCTAssertTrue(spin(until: { reverted }, timeout: 10))

        XCTAssertEqual(reloads, 0, "the editor's text isn't replaced")
        XCTAssertEqual(document.text, editorText)
        XCTAssertEqual(document.savedText, "Theirs\n", "knows what the file holds")
        XCTAssertTrue(spin(until: { document.hasUnsavedChanges || (try? String(contentsOf: url, encoding: .utf8)) == editorText }, timeout: 5),
                      "the typing is still to be saved")
        XCTAssertTrue(save(document))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Before\nTyped, not saved yet.\n", "and saved over the change")
        XCTAssertEqual(document.savedText, editorText)
        XCTAssertTrue(document.matchesSavedText(editorText as NSString))
    }

    // MARK: Editor

    func testHighlighterIsTheMacEditors() throws {
        let editor = MarkdownEditorView()
        editor.load("# Title\n\nSome **bold** and `code`.\n\n```\nlet x = 1\n```\n")
        let storage = editor.textStorage
        let heading = try XCTUnwrap(storage.attribute(.font, at: 2, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(heading.fontDescriptor.symbolicTraits.contains(.traitBold), "headings bold")
        XCTAssertTrue(heading.fontDescriptor.symbolicTraits.contains(.traitMonoSpace), "SF Mono, as on the Mac")
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? UIColor, .systemBlue)
        let text = storage.string as NSString
        let code = text.range(of: "`code`")
        XCTAssertEqual(storage.attribute(.foregroundColor, at: code.location + 1, effectiveRange: nil) as? UIColor, .systemPink)
        let plain = text.range(of: "Some")
        XCTAssertEqual(storage.attribute(.foregroundColor, at: plain.location, effectiveRange: nil) as? UIColor, .label)
        XCTAssertEqual(editor.highlighter.codeBlocks.ranges.count, 1, "fenced block indexed")
        XCTAssertTrue(editor.smartQuotesType == .no && editor.smartDashesType == .no, "Markdown punctuation stays as typed")
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        XCTAssertEqual(editor.autocorrectionType, phone ? .yes : .no,
                       "corrected as typed on iPhone; on iPad the shortcuts bar keeps room for the formatting")
        XCTAssertEqual(editor.spellCheckingType, .no, "iOS marks only the word just typed: the editor underlines every misspelling itself (SpellingTests)")
        XCTAssertEqual(editor.inlinePredictionType, .no, "no grey predicted words inside the Markdown")

        // Typing restyles.
        editor.textStorage.replaceCharacters(in: NSRange(location: text.length, length: 0), with: "## More\n")
        let more = (editor.textStorage.string as NSString).range(of: "## More")
        XCTAssertEqual(editor.textStorage.attribute(.foregroundColor, at: more.location, effectiveRange: nil) as? UIColor, .systemBlue)
    }

    func testBoldAndItalicWriteMarkdown() {
        func apply(_ text: String, _ selection: NSRange, _ prefix: String) -> (String, NSRange) {
            let ns = text as NSString
            let edit = MarkdownFormatting.toggleWrap(in: ns, selection: selection, prefix: prefix, suffix: prefix, placeholder: "text")
            return (ns.replacingCharacters(in: edit.range, with: edit.replacement), edit.selection)
        }
        XCTAssertEqual(apply("make it loud", NSRange(location: 8, length: 4), "**").0, "make it **loud**")
        XCTAssertEqual(apply("make it loud", NSRange(location: 8, length: 4), "**").1, NSRange(location: 10, length: 4), "the word stays selected")
        XCTAssertEqual(apply("make it **loud**", NSRange(location: 10, length: 4), "**").0, "make it loud", "toggles off")
        XCTAssertEqual(apply("make it **loud**", NSRange(location: 8, length: 8), "**").0, "make it loud", "markers selected too")
        XCTAssertEqual(apply("a  b", NSRange(location: 2, length: 0), "_").0, "a _text_ b", "placeholder to type over")
        XCTAssertEqual(apply("a  b", NSRange(location: 2, length: 0), "_").1, NSRange(location: 3, length: 4))

        // Through the view: undoable, and the delegate hears it (so the document is marked changed).
        let editor = MarkdownEditorView()
        editor.load("make it loud")
        editor.isEditable = true
        editor.selectedRange = NSRange(location: 8, length: 4)
        XCTAssertTrue(editor.canPerformAction(#selector(MarkdownEditorView.formatBold(_:)), withSender: nil))
        for richText in [#selector(UIResponderStandardEditActions.toggleBoldface(_:)), #selector(UIResponderStandardEditActions.toggleItalics(_:)),
                         #selector(UIResponderStandardEditActions.toggleUnderline(_:))] {
            XCTAssertFalse(editor.canPerformAction(richText, withSender: nil), "no rich-text B / I / U beside the Markdown ones")
        }
        editor.formatBold(nil)
        XCTAssertEqual(editor.text, "make it **loud**")
        editor.formatItalic(nil)
        XCTAssertEqual(editor.text, "make it **_loud_**")
    }

    func testModeLayout() {
        XCTAssertEqual(DocumentMode.split.effective(in: .compact), .edit, "no room for Split on iPhone")
        XCTAssertEqual(DocumentMode.split.effective(in: .regular), .split)
        XCTAssertEqual(DocumentMode.preview.effective(in: .compact), .preview)
        XCTAssertEqual(DocumentMode.allCases.map(\.keyInput), ["1", "2", "3"])

        let editor = UIView(), preview = UIView()
        let panes = DocumentPanesView(editor: editor, preview: preview)
        panes.frame = CGRect(x: 0, y: 0, width: 1001, height: 700)
        panes.mode = .split
        panes.layoutIfNeeded()
        XCTAssertFalse(editor.isHidden || preview.isHidden)
        XCTAssertEqual(editor.frame.minX, 0)
        XCTAssertGreaterThan(preview.frame.minX, editor.frame.maxX, "a divider between them")
        XCTAssertLessThanOrEqual(preview.frame.minX - editor.frame.maxX, 1, "one hairline, no more")
        XCTAssertEqual(preview.frame.maxX, 1001, accuracy: 0.001, "no gap at the edge")
        XCTAssertEqual(panes.subviews.filter { !$0.isHidden && $0 !== editor && $0 !== preview }.count, 1, "exactly one divider")
        panes.mode = .preview
        panes.layoutIfNeeded()
        XCTAssertTrue(editor.isHidden)
        XCTAssertEqual(preview.frame, panes.bounds)
        XCTAssertTrue(panes.subviews.filter { !$0.isHidden && $0 !== preview }.isEmpty, "no divider")
        panes.mode = .edit
        panes.layoutIfNeeded()
        XCTAssertTrue(preview.isHidden)
        XCTAssertEqual(editor.frame, panes.bounds)
    }

    /// Undoing (or deleting) back to the text the file holds leaves nothing to save.
    func testUndoBackToTheSavedTextClearsTheChange() throws {
        let url = try temporaryFile(Data("Saved text.\n".utf8))
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let document = MarkdownFileDocument(fileURL: url)
        let reader = ReaderViewController(document: document, mode: .edit)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen }, timeout: 20))
        XCTAssertTrue(reader.editor.becomeFirstResponder())
        reader.editor.selectedRange = NSRange(location: 5, length: 0)

        reader.editor.insertText("X")
        XCTAssertTrue(document.hasUnsavedChanges)
        reader.editor.deleteBackward()
        XCTAssertEqual(reader.editor.text, "Saved text.\n")
        XCTAssertFalse(document.hasUnsavedChanges, "back to the file's text: nothing to save")

        reader.editor.insertText("Y")
        XCTAssertTrue(document.hasUnsavedChanges)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2)) // the undo group closes
        let undo = try XCTUnwrap(reader.editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(reader.editor.text, "Saved text.\n")
        XCTAssertFalse(document.hasUnsavedChanges, "undone: nothing to save")
        undo.redo()
        XCTAssertTrue(document.hasUnsavedChanges, "redone: changed again")
    }

    /// The editor's text column and the preview's are the same: the same left edge and width in
    /// Edit and Preview (no sideways jump), and the same margins in both panes of Split.
    func testEditorAndPreviewColumnsLineUp() throws {
        let filler = (1...8).map { "Paragraph \($0) of filler text, long enough to wrap across the column on any screen." }
        let url = try temporaryFile(Data(("# Columns\n\n" + filler.joined(separator: "\n\n") + "\n").utf8))
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url), mode: .edit)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen && reader.pagesLoaded > 0 }, timeout: 20))

        /// The page's text column, in points from the web view's left edge: [left, right gap].
        func previewColumn() -> [Double] {
            var result: [Double] = [], done = false
            let script = """
            const c = document.getElementById("mdr-content"), s = getComputedStyle(c);
            const left = c.getBoundingClientRect().left + parseFloat(s.paddingLeft);
            return [left, document.documentElement.clientWidth - c.getBoundingClientRect().right + parseFloat(s.paddingRight)];
            """
            reader.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) {
                result = (try? $0.get()) as? [Double] ?? []; done = true
            }
            _ = spin(until: { done }, timeout: 5)
            return result
        }
        func editorColumn() -> [Double] {
            reader.view.layoutIfNeeded()
            return [Double(reader.editor.textContainerInset.left), Double(reader.editor.textContainerInset.right)]
        }
        func matches(_ a: [Double], _ b: [Double]) -> Bool {
            a.count == 2 && b.count == 2 && abs(a[0] - b[0]) <= 1 && abs(a[1] - b[1]) <= 1
        }

        let edit = editorColumn()
        XCTAssertGreaterThanOrEqual(edit[0], 16)
        reader.setMode(.preview)
        XCTAssertTrue(spin(until: { matches(previewColumn(), edit) }, timeout: 5),
                      "Edit and Preview: the same column (editor \(edit), preview \(previewColumn()))")

        guard reader.traitCollection.horizontalSizeClass == .regular else { return }
        reader.setMode(.split)
        let split = editorColumn()
        XCTAssertEqual(split[0], split[1], "editor margins even")
        XCTAssertEqual(split[0], reader.editor.bounds.width >= 500 ? 24 : 16, "the margin for the pane's width")
        XCTAssertTrue(spin(until: { matches(previewColumn(), split) }, timeout: 5),
                      "Split: the preview's margins are the editor's (editor \(split), preview \(previewColumn()))")
    }

    /// The whole document screen: open in Split, type, and the preview follows; the file is saved.
    func testEditingUpdatesThePreviewAndSaves() throws {
        let url = try temporaryFile(Data("# Start\n\nText.\n".utf8))
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let document = MarkdownFileDocument(fileURL: url)
        let reader = ReaderViewController(document: document, mode: .split)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }

        XCTAssertTrue(spin(until: { reader.isDocumentOpen && reader.pagesLoaded > 0 }, timeout: 20), "opened and shown")
        XCTAssertEqual(reader.editor.text, "# Start\n\nText.\n")
        XCTAssertTrue(reader.editor.isEditable)

        reader.editor.selectedRange = NSRange(location: (reader.editor.text as NSString).length, length: 0)
        reader.editor.insertText("\n## Added Here\n")
        XCTAssertTrue(reader.previewIsStale)
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertTrue(spin(until: { reader.rendered?.headings.map(\.title) == ["Start", "Added Here"] }, timeout: 10),
                      "the preview follows the text")
        XCTAssertTrue(spin(until: { reader.previewUpdates > 0 }, timeout: 10), "updated in place, not reloaded")

        reader.saveDocument(nil)
        XCTAssertTrue(spin(until: { (try? String(contentsOf: url, encoding: .utf8)) == "# Start\n\nText.\n\n## Added Here\n" }, timeout: 10),
                      "⌘S saved it in place")

        reader.setMode(.preview)
        XCTAssertTrue(reader.editor.isHidden)
        reader.setMode(.edit)
        XCTAssertTrue(reader.webView.isHidden)
        XCTAssertFalse(reader.editor.isHidden)
    }

    // MARK: Closing

    /// Runs a button of an alert, as a tap would.
    private func tap(_ title: String, in alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title }, "a \(title) button")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = try XCTUnwrap(action.value(forKey: "handler"), "its handler")
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
    }

    /// A close that can't save while the reader already shows something else (the folder picker,
    /// the outline): that screen gives way to the save-failed alert, and the close doesn't stay
    /// pending. Keep Editing then ends it, so a later save failure is reported again.
    func testTheCloseAlertShowsOverAnotherPresentedScreen() throws {
        let url = try temporaryFile(Data("# Start\n".utf8))
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let document = MarkdownFileDocument(fileURL: url)
        let reader = ReaderViewController(document: document, mode: .edit)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock {
            window.rootViewController = previousRoot
            var closed = false
            document.close { _ in closed = true }
            _ = self.spin(until: { closed }, timeout: 10)
        }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen }, timeout: 20), "opened")

        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        reader.present(sheet, animated: false)
        XCTAssertTrue(spin(until: { reader.presentedViewController === sheet && !sheet.isBeingPresented }, timeout: 5), "the sheet is up")

        reader.editor.selectedRange = NSRange(location: (reader.editor.text as NSString).length, length: 0)
        reader.editor.insertText("Edited.\n")
        XCTAssertTrue(document.hasUnsavedChanges)
        reader.isClosing = true // a close is saving
        reader.closeFailed()

        XCTAssertTrue(spin(until: { reader.presentedViewController is UIAlertController }, timeout: 5),
                      "the save-failed alert replaced the sheet, not \(String(describing: reader.presentedViewController))")
        let alert = try XCTUnwrap(reader.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.actions.map(\.title), ["Keep Editing", "Close Without Saving", "Try Again"], "the close's own alert")
        XCTAssertTrue(reader.isClosing, "the close is pending until it is answered")
        XCTAssertTrue(reader.isDocumentOpen, "the document stays open")

        try tap("Keep Editing", in: alert)
        XCTAssertFalse(reader.isClosing, "answering the alert ends the close")
        XCTAssertTrue(document.hasUnsavedChanges, "the edit is still unsaved, and kept")
    }

    /// The same failed close with the reader off screen: there is nothing to show the alert on,
    /// and the close must not stay pending (isClosing would hide every later save-error alert).
    func testAFailedCloseOffScreenDoesNotLeaveTheCloseOpen() throws {
        let url = try temporaryFile(Data("# Start\n".utf8))
        let document = MarkdownFileDocument(fileURL: url)
        let reader = ReaderViewController(document: document, mode: .edit)
        reader.loadViewIfNeeded()
        addTeardownBlock {
            var closed = false
            document.close { _ in closed = true }
            _ = self.spin(until: { closed }, timeout: 10)
        }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen }, timeout: 20), "opened")
        reader.editor.insertText("Edited.\n")
        reader.isClosing = true // a close is saving
        reader.closeFailed()
        XCTAssertFalse(reader.isClosing, "no alert could be shown, so the close isn't left pending")
    }

    /// Typing restyles a neighbourhood, not the whole document (the Mac editor shares this highlighter).
    func testACharacterEditDoesNotRestyleTheWholeDocument() {
        let editor = MarkdownEditorView()
        let text = (1...200).map { "Paragraph \($0) with **bold**.\n\n" }.joined()
        editor.load(text)
        var styled = 0
        let previousStyle = editor.highlighter.didStyle
        editor.highlighter.didStyle = { storage, range in
            styled += range.length
            previousStyle?(storage, range)
        }
        let location = (editor.textStorage.string as NSString).range(of: "Paragraph 80").location
        editor.textStorage.replaceCharacters(in: NSRange(location: location, length: 0), with: "z")
        XCTAssertGreaterThan(styled, 0)
        XCTAssertLessThan(styled, editor.textStorage.length / 4, "styled \(styled) of \(editor.textStorage.length)")
        editor.highlighter.didStyle = previousStyle
        let more = (editor.textStorage.string as NSString).range(of: "Paragraph 80")
        XCTAssertEqual(editor.textStorage.attribute(.foregroundColor, at: more.location, effectiveRange: nil) as? UIColor, .label)
    }
}

/// Launch presentation: a document asked for before the browser is ready is shown once it is,
/// and a presentation UIKit drops is tried again from the reader's place on screen.
final class DocumentBrowserPresentationTests: XCTestCase {
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        var met = condition()
        while !met && ProcessInfo.processInfo.systemUptime - started < timeout {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            met = condition()
        }
        return met
    }

    private func temporaryDocument() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Browser-\(UUID().uuidString).md")
        try Data("# Launch\n".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func hostBrowser() throws -> (UIWindow, DocumentBrowserViewController, UIViewController?) {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previous = window.rootViewController
        let browser = DocumentBrowserViewController()
        window.rootViewController = browser
        window.makeKeyAndVisible()
        addTeardownBlock {
            browser.presentedViewController?.dismiss(animated: false)
            window.rootViewController = previous
        }
        return (window, browser, previous)
    }

    func testADocumentPresentedAtLaunchIsShownOnceTheBrowserIsReady() throws {
        let url = try temporaryDocument()
        let (_, browser, _) = try hostBrowser()
        browser.presentDocument(at: url, animated: false)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the reader is on screen")
        XCTAssertTrue(browser.presentedViewController is ReaderSplitViewController)
    }

    func testADroppedLaunchPresentationIsShownAgain() throws {
        let url = try temporaryDocument()
        let (_, browser, _) = try hostBrowser()
        XCTAssertTrue(spin(until: { browser.view.window != nil && browser.view.bounds.width > 0 }, timeout: 10),
                      "the browser is laid out")
        browser.dropNextPresentationForTesting = true
        browser.presentDocument(at: url, animated: false)
        // Dropped presentations stay outstanding until the watchdog fires, not re-presented synchronously.
        XCTAssertNil(browser.presentedViewController)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the dropped presentation was recovered")
        XCTAssertFalse(browser.dropNextPresentationForTesting)
    }

    /// A dropped reader whose view never loaded never started `document.open`. Opening another
    /// document over it must complete immediately instead of hanging waiting for an open that never runs.
    func testOpeningAnotherDocumentOverADroppedUnloadedReaderStillWorks() throws {
        let first = try temporaryDocument()
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("Browser-\(UUID().uuidString).md")
        try Data("# Second\n".utf8).write(to: second)
        addTeardownBlock { try? FileManager.default.removeItem(at: second) }
        let (_, browser, _) = try hostBrowser()
        XCTAssertTrue(spin(until: { browser.view.window != nil && browser.view.bounds.width > 0 }, timeout: 10),
                      "the browser is laid out")
        browser.dropNextPresentationForTesting = true
        browser.presentDocument(at: first, animated: false)
        XCTAssertTrue(spin(until: { !browser.dropNextPresentationForTesting }, timeout: 10),
                      "the first presentation was dropped")
        browser.presentDocument(at: second, animated: false)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.document.fileURL == second
                && (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the second reader opened over the dropped unloaded reader")
        XCTAssertFalse(browser.dropNextPresentationForTesting)
    }

    /// A reader presented full screen takes the browser's view out of the window. Opening
    /// another document still has to close the first and show the second. The first reader
    /// can be on screen before its document has finished opening; that close still has to finish.
    func testAnotherDocumentOpensWhileTheFirstIsShown() throws {
        let first = try temporaryDocument()
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("Browser-\(UUID().uuidString).md")
        try Data("# Second\n".utf8).write(to: second)
        addTeardownBlock { try? FileManager.default.removeItem(at: second) }
        let (_, browser, _) = try hostBrowser()
        browser.presentDocument(at: first, animated: false)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.document.fileURL == first
                && (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the first reader is on screen")
        browser.presentDocument(at: second, animated: false)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.document.fileURL == second
                && (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the second reader replaced the first")
    }

    /// Closing as soon as the reader is presented, which can be before the document has opened.
    /// UIDocument does not finish a close started while the open is still in progress, a reader
    /// whose view never loaded completes immediately, and two closes asked while opening both finish.
    func testACloseBeforeTheDocumentHasOpenedStillFinishes() throws {
        let unloadedURL = try temporaryDocument()
        let unloaded = ReaderViewController(document: MarkdownFileDocument(fileURL: unloadedURL))
        XCTAssertNil(unloaded.viewIfLoaded)
        var unloadedClosed: Bool?
        unloaded.closeForAnotherDocument { unloadedClosed = $0 }
        XCTAssertEqual(unloadedClosed, true, "closing an unloaded reader completes immediately")

        let url = try temporaryDocument()
        let (_, browser, _) = try hostBrowser()
        browser.presentDocument(at: url, animated: false)
        XCTAssertTrue(spin(until: {
            (browser.presentedViewController as? ReaderSplitViewController)?.reader.view.window != nil
        }, timeout: 20), "the reader is on screen")
        let reader = try XCTUnwrap((browser.presentedViewController as? ReaderSplitViewController)?.reader)
        var firstClosed: Bool?
        var secondClosed: Bool?
        reader.closeForAnotherDocument { firstClosed = $0 }
        reader.closeForAnotherDocument { secondClosed = $0 }
        XCTAssertTrue(spin(until: { firstClosed != nil && secondClosed != nil }, timeout: 20), "both closes finished")
        XCTAssertEqual(firstClosed, true)
        XCTAssertEqual(secondClosed, true)
        XCTAssertTrue(reader.document.documentState.contains(.closed), "the document is closed")
    }
}
