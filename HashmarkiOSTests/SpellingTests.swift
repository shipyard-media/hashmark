import UIKit
import XCTest
@testable import HashmarkReader

/// Every misspelled word in the prose is underlined, wherever it came from (typed, pasted, or
/// in the file as it opened), and code, URLs and link targets aren't checked.
final class SpellingTests: XCTestCase {
    private static let sample = """
    Every statoin keeps its own tabel.

    Run `stattion --tabell` or see https://exampel.com/tabell and [the docs](tabell.md).
    A link <https://exampel.org/statoin> and <spann>tag</spann>.

    ```
    let funcshun = tabell
    ```
    """

    private func language() throws -> String {
        try XCTUnwrap(ProseSpelling.language(typing: "en-US").flatMap { $0.hasPrefix("en") ? $0 : nil }, "no English checker")
    }

    private func words(_ ranges: [NSRange], in text: String) -> [String] {
        ranges.map { (text as NSString).substring(with: $0) }
    }

    private func editorInWindow(_ text: String) throws -> MarkdownEditorView {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let editor = MarkdownEditorView()
        editor.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        window.addSubview(editor)
        addTeardownBlock { editor.resignFirstResponder(); editor.removeFromSuperview() }
        editor.load(text)
        editor.isEditable = true
        return editor
    }

    private func isUnderlined(_ editor: MarkdownEditorView, _ word: String) -> Bool {
        let r = (editor.textStorage.string as NSString).range(of: word)
        guard r.location != NSNotFound else { return false }
        var effective = NSRange()
        let marked = editor.textStorage.attribute(.misspelled, at: r.location, longestEffectiveRange: &effective, in: r) != nil
        return marked && NSEqualRanges(effective, r) && editor.textStorage.attribute(.underlineStyle, at: r.location, effectiveRange: nil) != nil
    }

    /// The prose's misspellings, and none in code blocks, code spans, URLs, link targets or tags.
    func testFindsTheMisspelledWordsInTheProseOnly() throws {
        let text = Self.sample as NSString
        let codeBlocks = CodeBlockIndex(scanning: text).ranges
        let found = ProseSpelling.misspellings(in: text, range: NSRange(location: 0, length: text.length),
                                               codeBlocks: codeBlocks, language: try language(), checker: UITextChecker())
        XCTAssertEqual(words(found, in: Self.sample), ["statoin", "tabel"])
        // "staton" isn't one: Apple's dictionary has it (the surname Staton), in every English.
        let staton = "Every staton keeps" as NSString
        XCTAssertEqual(ProseSpelling.misspellings(in: staton, range: NSRange(location: 0, length: staton.length), codeBlocks: [],
                                                  language: try language(), checker: UITextChecker()), [])
    }

    /// Opened with misspellings in it (as pasted text is: iOS checks only the word just typed),
    /// every one is underlined; the marks follow edits and survive the highlighter's restyle;
    /// a fixed word loses its mark.
    func testTheEditorUnderlinesEveryMisspelling() throws {
        _ = try language()
        let editor = try editorInWindow(Self.sample)
        XCTAssertEqual(editor.spellCheckingType, .no, "iOS's own marks are off (they'd double the editor's)")
        XCTAssertEqual(words(editor.misspellings, in: editor.textStorage.string), ["statoin", "tabel"], "checked on opening")
        XCTAssertTrue(isUnderlined(editor, "statoin"))
        XCTAssertTrue(isUnderlined(editor, "tabel"))
        XCTAssertFalse(isUnderlined(editor, "stattion"), "code isn't checked")

        // An edit before them: the highlighter restyles everything; the marks move with the words at once.
        editor.textStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "Note: ")
        XCTAssertTrue(isUnderlined(editor, "statoin"), "still marked, in its new place")
        XCTAssertTrue(isUnderlined(editor, "tabel"))

        // Fixing one: its mark goes when it's checked again.
        let statoin = (editor.textStorage.string as NSString).range(of: "statoin")
        editor.textStorage.replaceCharacters(in: statoin, with: "station")
        XCTAssertFalse(isUnderlined(editor, "station"), "an edited word loses its mark at once")
        editor.checkSpelling()
        XCTAssertEqual(words(editor.misspellings, in: editor.textStorage.string), ["tabel"])
        XCTAssertTrue(isUnderlined(editor, "tabel"))
    }

    /// The word being typed isn't marked until the caret leaves it.
    func testTheWordBeingTypedIsMarkedWhenTheCaretLeaves() throws {
        _ = try language()
        let editor = try editorInWindow("Every statoin keeps its own tabel")
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.selectedRange = NSRange(location: editor.textStorage.length, length: 0) // just after "tabel"
        editor.checkSpelling()
        XCTAssertEqual(words(editor.misspellings, in: editor.textStorage.string), ["statoin"], "tabel may still be being typed")
        editor.selectedRange = NSRange(location: 0, length: 0)
        editor.selectionDidChange()
        XCTAssertEqual(words(editor.misspellings, in: editor.textStorage.string), ["statoin", "tabel"])
    }

    /// The edit menu on a marked word offers replacements; choosing one is one step to undo.
    func testSuggestionsReplaceTheWord() throws {
        _ = try language()
        let editor = try editorInWindow("Every statoin keeps its own table.")
        let statoin = (editor.textStorage.string as NSString).range(of: "statoin")
        let menu = try XCTUnwrap(editor.spellingMenu(for: NSRange(location: statoin.location + 2, length: 0)))
        let actions = menu.children.compactMap { $0 as? UIAction }
        let station = try XCTUnwrap(actions.first { $0.title == "station" }, "suggestions: \(actions.map(\.title))")
        XCTAssertNil(editor.spellingMenu(for: (editor.textStorage.string as NSString).range(of: "keeps")), "not on a correct word")
        XCTAssertTrue(editor.becomeFirstResponder())
        station.performWithSender(nil, target: nil)
        XCTAssertEqual(editor.textStorage.string, "Every station keeps its own table.")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.textStorage.string, "Every statoin keeps its own table.")
    }

    /// Marks move with an edit before them, stay before it, and go if it touches them.
    func testMarksFollowEdits() {
        let marks = [NSRange(location: 0, length: 5), NSRange(location: 10, length: 5), NSRange(location: 20, length: 5)]
        // Three characters typed at 12 (inside the second): it goes, the third moves on.
        XCTAssertEqual(ProseSpelling.ranges(marks, afterEditing: NSRange(location: 12, length: 3), delta: 3),
                       [NSRange(location: 0, length: 5), NSRange(location: 23, length: 5)])
        // Two characters deleted at 6 (between the first and second).
        XCTAssertEqual(ProseSpelling.ranges(marks, afterEditing: NSRange(location: 6, length: 0), delta: -2),
                       [NSRange(location: 0, length: 5), NSRange(location: 8, length: 5), NSRange(location: 18, length: 5)])
        // Typing right after a word changes it: it goes until it's checked again.
        XCTAssertEqual(ProseSpelling.ranges(marks, afterEditing: NSRange(location: 5, length: 1), delta: 1),
                       [NSRange(location: 11, length: 5), NSRange(location: 21, length: 5)])
    }
}
