import UIKit
import XCTest
@testable import HashmarkReader

/// The formatting bar's actions as text edits (toggle, wrap, unwrap), through the editor (one
/// step to undo, and redo), the bar itself, and Find in the editor and the preview.
final class FormattingTests: XCTestCase {
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    /// `text` with `|` for the caret or `[` … `]` around the selection → the result, marked the same way.
    private func apply(_ action: FormattingAction, _ marked: String) -> String {
        let (text, selection) = unmark(marked)
        let edit = action.edit(in: text as NSString, selection: selection)
        let result = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        return mark(result, edit.selection)
    }

    private func unmark(_ marked: String) -> (String, NSRange) {
        let ns = marked as NSString
        let caret = ns.range(of: "|")
        if caret.location != NSNotFound { return (ns.replacingCharacters(in: caret, with: ""), NSRange(location: caret.location, length: 0)) }
        let open = ns.range(of: "[["), close = ns.range(of: "]]")
        let text = (ns.replacingCharacters(in: close, with: "") as NSString).replacingCharacters(in: open, with: "")
        return (text, NSRange(location: open.location, length: close.location - open.location - 2))
    }

    private func mark(_ text: String, _ selection: NSRange) -> String {
        let ns = text as NSString
        if selection.length == 0 { return ns.replacingCharacters(in: selection, with: "|") }
        return ns.substring(to: selection.location) + "[[" + ns.substring(with: selection) + "]]" + ns.substring(from: NSMaxRange(selection))
    }

    // MARK: Text edits

    func testHeadingCycles() {
        XCTAssertEqual(apply(.heading, "Ti|tle\nNext"), "# Ti|tle\nNext")
        XCTAssertEqual(apply(.heading, "# Ti|tle\nNext"), "## Ti|tle\nNext")
        XCTAssertEqual(apply(.heading, "## Ti|tle"), "### Ti|tle")
        XCTAssertEqual(apply(.heading, "### Ti|tle"), "Ti|tle", "and back to no heading")
        XCTAssertEqual(apply(.heading, "###### Deep|"), "Deep|", "a deeper heading also ends the cycle")
        XCTAssertEqual(apply(.heading, "|"), "# |", "an empty line becomes a heading to type")
    }

    func testInlineWrapsAndUnwraps() {
        XCTAssertEqual(apply(.bold, "make it [[loud]]"), "make it **[[loud]]**")
        XCTAssertEqual(apply(.bold, "make it **[[loud]]**"), "make it [[loud]]")
        XCTAssertEqual(apply(.bold, "make it [[**loud**]]"), "make it [[loud]]", "markers selected too")
        XCTAssertEqual(apply(.italic, "a [[word]] b"), "a _[[word]]_ b")
        XCTAssertEqual(apply(.italic, "a _[[word]]_ b"), "a [[word]] b")
        XCTAssertEqual(apply(.code, "call [[run()]] now"), "call `[[run()]]` now")
        XCTAssertEqual(apply(.code, "call `[[run()]]` now"), "call [[run()]] now")
        XCTAssertEqual(apply(.bold, "a | b"), "a **[[bold text]]** b", "a placeholder to type over")
        XCTAssertEqual(apply(.code, "|"), "`[[code]]`")
    }

    func testLink() {
        XCTAssertEqual(apply(.link, "see [[the docs]]"), "see [the docs]([[https://]])", "the address to type")
        XCTAssertEqual(apply(.link, "see [[https://example.com]]"), "see [[[link text]]](https://example.com)", "a selected address is the target")
        XCTAssertEqual(apply(.link, "|"), "[link text]([[https://]])")
        XCTAssertEqual(apply(.link, "see [the d|ocs](https://x.y) now"), "see [[the docs]] now", "inside a link: back to its text")
        XCTAssertEqual(apply(.link, "see [[[the docs](https://x.y)]] now"), "see [[the docs]] now")
    }

    func testLists() {
        XCTAssertEqual(apply(.bulletList, "[[one\ntwo]]"), "[[- one\n- two]]")
        XCTAssertEqual(apply(.bulletList, "[[- one\n- two]]"), "[[one\ntwo]]", "toggles off")
        XCTAssertEqual(apply(.numberedList, "[[- one\n- two\n- three]]"), "[[1. one\n2. two\n3. three]]", "bullets become numbers")
        XCTAssertEqual(apply(.numberedList, "[[1. one\n2. two]]"), "[[one\ntwo]]")
        XCTAssertEqual(apply(.task, "buy mi|lk"), "- [ ] buy mi|lk", "the caret stays in its word")
        XCTAssertEqual(apply(.task, "- [x] buy mi|lk"), "buy mi|lk")
        XCTAssertEqual(apply(.bulletList, "- [ ] buy mi|lk"), "- buy mi|lk", "a task becomes a plain item")
        XCTAssertEqual(apply(.bulletList, "[[one\n\ntwo]]"), "[[- one\n\n- two]]", "a blank line between stays blank")
        XCTAssertEqual(apply(.numberedList, "[[  - one\n  - two]]"), "[[  1. one\n  2. two]]", "nesting kept")
        XCTAssertEqual(apply(.bulletList, "before\nmid|dle\nafter"), "before\n- mid|dle\nafter", "only the caret's line")
    }

    func testQuote() {
        XCTAssertEqual(apply(.quote, "[[one\ntwo]]"), "[[> one\n> two]]")
        XCTAssertEqual(apply(.quote, "[[> one\n> two]]"), "[[one\ntwo]]")
        XCTAssertEqual(apply(.quote, "wi|se words"), "> wi|se words")
    }

    func testCodeBlock() {
        XCTAssertEqual(apply(.codeBlock, "|"), "```\n[[code]]\n```\n")
        XCTAssertEqual(apply(.codeBlock, "text\n|"), "text\n```\n[[code]]\n```\n")
        XCTAssertEqual(apply(.codeBlock, "run [[make]] now"), "run \n```\n[[make]]\n```\n now", "a selection in a line, as on the Mac")
        XCTAssertEqual(apply(.codeBlock, "a\n[[let x = 1\nlet y = 2]]\nb"), "a\n```\n[[let x = 1\nlet y = 2]]\n```\nb", "whole lines fenced")
        XCTAssertEqual(apply(.codeBlock, "a\n```\nlet |x = 1\n```\nb"), "a\n[[let x = 1]]\nb", "inside a block: the fences go")
        XCTAssertEqual(apply(.codeBlock, "a\n[[```\nlet x = 1\n```]]\nb"), "a\n[[let x = 1]]\nb", "fences selected: they go")
    }

    // MARK: In the editor

    private func editorInWindow(_ text: String) throws -> MarkdownEditorView {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let editor = MarkdownEditorView()
        editor.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        window.addSubview(editor)
        addTeardownBlock { editor.resignFirstResponder(); editor.removeFromSuperview() }
        editor.load(text)
        editor.isEditable = true
        XCTAssertTrue(editor.becomeFirstResponder())
        return editor
    }

    /// Every action is one step to undo, and redo puts it back.
    func testEveryActionUndoesAndRedoes() throws {
        let original = "First line\nsecond line\n"
        let editor = try editorInWindow(original)
        let undo = try XCTUnwrap(editor.undoManager)
        for action in FormattingAction.allCases {
            editor.selectedRange = NSRange(location: 0, length: 5)
            editor.apply(action)
            let formatted = editor.text
            XCTAssertNotEqual(formatted, original, "\(action) changed the text")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05)) // the undo group closes
            XCTAssertTrue(undo.canUndo, "\(action) can be undone")
            XCTAssertEqual(undo.undoActionName, action.title, "Undo \(action.title)")
            undo.undo()
            XCTAssertEqual(editor.text, original, "\(action) undone")
            undo.redo()
            XCTAssertEqual(editor.text, formatted, "\(action) redone")
            undo.undo()
            XCTAssertEqual(editor.text, original)
        }
    }

    func testFormattingBar() throws {
        let editor = try editorInWindow("word")
        let bar = FormattingBar(editor: editor)
        let buttons = allSubviews(of: bar).compactMap { $0 as? UIButton }
        let identifiers = Set(buttons.compactMap(\.accessibilityIdentifier))
        for action in FormattingAction.allCases { XCTAssertTrue(identifiers.contains(action.identifier), action.identifier) }
        XCTAssertTrue(identifiers.isSuperset(of: ["format.undo", "format.redo", "format.hideKeyboard"]))
        XCTAssertTrue(buttons.allSatisfy { !($0.accessibilityLabel ?? "").isEmpty }, "every button has a name for VoiceOver")
        XCTAssertEqual(bar.inputViewStyle, .keyboard, "drawn as part of the keyboard: no edge between them")
        XCTAssertEqual(bar.intrinsicContentSize.height, FormattingBar.regularHeight)

        editor.selectedRange = NSRange(location: 0, length: 4)
        try XCTUnwrap(buttons.first { $0.accessibilityIdentifier == FormattingAction.bold.identifier }).sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(editor.text, "**word**", "the button formats the selection")

        // iPad: the same actions, in the shortcuts bar, folding into one button each when short of room.
        XCTAssertEqual(bar.inlineGroups.first?.barButtonItems.count, 5)
        XCTAssertEqual(bar.blockGroups.first?.barButtonItems.count, 5)
        XCTAssertNotNil(bar.inlineGroups.first?.representativeItem)
        XCTAssertNotNil(bar.blockGroups.first?.representativeItem)

        // Landscape (the editor's height compact): shorter.
        editor.traitOverrides.verticalSizeClass = .compact
        addTeardownBlock { editor.traitOverrides.remove(UITraitVerticalSizeClass.self) }
        editor.layoutIfNeeded()
        XCTAssertTrue(spin(until: { editor.traitCollection.verticalSizeClass == .compact }, timeout: 2))
        bar.updateSize()
        XCTAssertEqual(bar.intrinsicContentSize.height, FormattingBar.compactHeight)
        XCTAssertEqual(bar.frame.height, FormattingBar.compactHeight)
    }

    /// On a narrow iPhone the most used buttons are the ones in view, and the side with more
    /// buttons past it fades out, so it's plain the row scrolls.
    func testFormattingBarOrderAndOverflow() throws {
        XCTAssertEqual(Array(FormattingAction.allCases.prefix(7)), [.heading, .bold, .italic, .link, .bulletList, .task, .code],
                       "the most used first")
        let editor = try editorInWindow("word")
        let bar = FormattingBar(editor: editor)
        bar.frame = CGRect(x: 0, y: 0, width: 393, height: FormattingBar.regularHeight) // iPhone 15 Pro, portrait
        bar.layoutIfNeeded()
        let scroll = bar.scrollView
        let formats = allSubviews(of: scroll).compactMap { $0 as? UIButton }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(formats.map(\.accessibilityIdentifier), FormattingAction.allCases.map(\.identifier), "in that order")
        func inView(_ action: FormattingAction) -> Bool {
            let button = try! XCTUnwrap(formats.first { $0.accessibilityIdentifier == action.identifier })
            return scroll.bounds.insetBy(dx: -0.5, dy: -0.5).contains(button.convert(button.bounds, to: scroll))
        }
        for action in [FormattingAction.heading, .bold, .italic, .link, .bulletList] { XCTAssertTrue(inView(action), "\(action) in view") }
        XCTAssertFalse(inView(.codeBlock))
        let mask = try XCTUnwrap(scroll.layer.mask as? CAGradientLayer)
        func alphas() -> [CGFloat] { (mask.colors as? [CGColor] ?? []).map(\.alpha) }
        XCTAssertTrue(scroll.hiddenContent == (false, true), "more to the right")
        XCTAssertEqual(alphas(), [1, 1, 1, 0], "the right side fades")
        XCTAssertEqual(mask.frame, scroll.bounds)

        scroll.contentOffset.x = scroll.contentSize.width - scroll.bounds.width // scrolled to the end
        scroll.layoutIfNeeded()
        XCTAssertTrue(scroll.hiddenContent == (true, false), "more to the left")
        XCTAssertEqual(alphas(), [0, 1, 1, 1], "the left side fades")
        XCTAssertEqual(mask.frame, scroll.bounds, "the fade stays put while the buttons scroll")
        XCTAssertTrue(inView(.codeBlock))

        bar.frame.size.width = 1000 // room for them all: no fade
        bar.layoutIfNeeded()
        XCTAssertTrue(scroll.hiddenContent == (false, false))
        XCTAssertEqual(alphas(), [1, 1, 1, 1])
    }

    /// The bar shows with the on-screen keys, whatever is attached: decided from the keyboard's
    /// frame (a simulator says a hardware keyboard is attached while it shows the keys too).
    func testFormattingBarFollowsTheOnScreenKeyboard() throws {
        let phone = CGRect(x: 0, y: 0, width: 393, height: 852)
        XCTAssertTrue(SoftwareKeyboard.isShown(keyboardFrame: CGRect(x: 0, y: 852 - 336, width: 393, height: 336), screen: phone), "the keys")
        XCTAssertFalse(SoftwareKeyboard.isShown(keyboardFrame: CGRect(x: 0, y: 852 - 44, width: 393, height: 44), screen: phone),
                       "the bar alone, docked (hardware keyboard)")
        XCTAssertFalse(SoftwareKeyboard.isShown(keyboardFrame: CGRect(x: 0, y: 897, width: 393, height: 233), screen: phone),
                       "keys below the screen (hardware keyboard)")
        XCTAssertFalse(SoftwareKeyboard.isShown(keyboardFrame: .zero, screen: phone), "no keyboard")
        let pad = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        XCTAssertTrue(SoftwareKeyboard.isShown(keyboardFrame: CGRect(x: 0, y: 1366 - 400, width: 1024, height: 400), screen: pad))
        XCTAssertFalse(SoftwareKeyboard.isShown(keyboardFrame: CGRect(x: 300, y: 1366 - 69, width: 424, height: 69), screen: pad),
                       "iPadOS's small shortcuts bar (hardware keyboard)")

        // Through the editor, as UIKit tells it.
        let editor = try editorInWindow("text")
        let screen = try XCTUnwrap(editor.window?.screen.bounds)
        func keyboard(height: CGFloat, onScreen: Bool = true) {
            let frame = CGRect(x: 0, y: onScreen ? screen.maxY - height : screen.maxY + 40, width: screen.width, height: height)
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                                            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: frame)])
        }
        func barShown() -> Bool {
            UIDevice.current.userInterfaceIdiom == .pad
                ? editor.inputAssistantItem.trailingBarButtonGroups.contains { $0.barButtonItems.contains { $0.accessibilityIdentifier == FormattingAction.quote.identifier } }
                : editor.inputAccessoryView is FormattingBar
        }
        addTeardownBlock { keyboard(height: 336) } // leave it as it starts: ready for the keys
        keyboard(height: 336)
        XCTAssertTrue(barShown(), "keys on screen: the bar")
        keyboard(height: 44)
        XCTAssertFalse(barShown(), "only the bar itself (a hardware keyboard): no bar")
        keyboard(height: 233, onScreen: false)
        XCTAssertFalse(barShown(), "keys off screen: still none")
        keyboard(height: 69)
        XCTAssertFalse(barShown(), "iPadOS's small shortcuts bar: none")
        keyboard(height: 300)
        XCTAssertTrue(barShown(), "the keys again (the hardware keyboard detached): the bar again")
    }

    private func allSubviews(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    /// The shortcuts: ⌘S, ⌘1–3 (the document), ⌘B, ⌘I, ⌘K (the editor), and on iPhone, with no
    /// menu bar, Find's ⌘F, ⌥⌘F, ⌘G, ⇧⌘G as key commands too.
    func testKeyboardShortcutsAreWired() throws {
        func shortcuts(_ commands: [UIKeyCommand]) -> [String: Selector] {
            Dictionary(uniqueKeysWithValues: commands.compactMap { command in
                command.action.map { (Self.describe(command), $0) }
            })
        }
        let document = shortcuts(ReaderViewController.documentKeyCommands())
        XCTAssertEqual(document["⌘s"], #selector(ReaderViewController.saveDocument(_:)))
        XCTAssertEqual(document["⌘1"], #selector(ReaderViewController.showEditMode(_:)))
        XCTAssertEqual(document["⌘2"], #selector(ReaderViewController.showSplitMode(_:)))
        XCTAssertEqual(document["⌘3"], #selector(ReaderViewController.showPreviewMode(_:)))
        let format = shortcuts(MarkdownEditorView.formatKeyCommands())
        XCTAssertEqual(format["⌘b"], #selector(MarkdownEditorView.formatBold(_:)))
        XCTAssertEqual(format["⌘i"], #selector(MarkdownEditorView.formatItalic(_:)))
        XCTAssertEqual(format["⌘k"], #selector(MarkdownEditorView.insertMarkdownLink(_:)))

        let editor = try editorInWindow("see the docs")
        editor.selectedRange = NSRange(location: 4, length: 8)
        for action in format.values { XCTAssertTrue(editor.canPerformAction(action, withSender: nil), "\(action)") }
        editor.insertMarkdownLink(nil)
        XCTAssertEqual(editor.text, "see [the docs](https://)", "⌘K")

        if UIDevice.current.userInterfaceIdiom == .phone {
            let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: URL(fileURLWithPath: "/dev/null")))
            let phone = shortcuts(reader.keyCommands ?? [])
            XCTAssertEqual(phone["⌘f"], #selector(UIResponder.find(_:)))
            XCTAssertEqual(phone["⌥⌘f"], #selector(UIResponder.findAndReplace(_:)))
            XCTAssertEqual(phone["⌘g"], #selector(UIResponder.findNext(_:)))
            XCTAssertEqual(phone["⇧⌘g"], #selector(UIResponder.findPrevious(_:)))
            XCTAssertNotNil(phone["⌘1"])
            XCTAssertNotNil(shortcuts(editor.keyCommands ?? [])["⌘k"])
        }
    }

    private static func describe(_ command: UIKeyCommand) -> String {
        var text = ""
        if command.modifierFlags.contains(.alternate) { text += "⌥" }
        if command.modifierFlags.contains(.shift) { text += "⇧" }
        if command.modifierFlags.contains(.command) { text += "⌘" }
        return text + (command.input ?? "")
    }

    func testFindIsAvailableInTheEditorAndThePreview() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Find-\(UUID().uuidString).md")
        try Data("# Find me\n\nNeedle in a haystack.\n".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url), mode: .preview)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen && reader.pagesLoaded > 0 }, timeout: 20))

        XCTAssertTrue(reader.editor.isFindInteractionEnabled)
        XCTAssertNotNil(reader.editor.findInteraction)
        XCTAssertTrue(reader.webView.isFindInteractionEnabled, "Find in the preview")
        for action in [#selector(UIResponder.find(_:)), #selector(UIResponder.findNext(_:)),
                       #selector(UIResponder.findPrevious(_:)), #selector(UIResponder.findAndReplace(_:))] {
            XCTAssertTrue(reader.canPerformAction(action, withSender: nil), "\(action)")
        }

        reader.find(nil)
        XCTAssertTrue(spin(until: { reader.webView.findInteraction?.isFindNavigatorVisible == true }, timeout: 5), "the preview's Find")
        reader.webView.findInteraction?.dismissFindNavigator()
        XCTAssertTrue(spin(until: { reader.webView.findInteraction?.isFindNavigatorVisible == false }, timeout: 5))

        reader.findAndReplace(nil)
        XCTAssertEqual(reader.mode, .edit, "replacing happens in the editor")
        XCTAssertTrue(spin(until: { reader.editor.findInteraction?.isFindNavigatorVisible == true }, timeout: 5), "the editor's Find and Replace")
        reader.editor.findInteraction?.dismissFindNavigator()

        // Tear down in order: the editor's Find navigator and keyboard gone, the editor no longer
        // first responder, and the document closed, before the teardown swaps the window's root.
        // Swapping it while the keyboard was still going away removed the editor (and the
        // keyboard layout guide's constraints UIKit was still updating) from under the keyboard:
        // the "Not possible to remove variable" (aboveAssistantLayoutGuide) exception.
        XCTAssertTrue(spin(until: { reader.editor.findInteraction?.isFindNavigatorVisible == false }, timeout: 5))
        reader.editor.resignFirstResponder()
        XCTAssertTrue(spin(until: { !reader.editor.isFirstResponder }, timeout: 5))
        var closed = false
        reader.document.close { _ in closed = true }
        XCTAssertTrue(spin(until: { closed }, timeout: 10), "the document closed")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5)) // the keyboard's dismissal finishes
    }

    /// Load Remote Images, turned on and off again: the menu shown has the checkmark each time.
    func testLoadRemoteImagesCheckmarkFollowsTwoToggles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Remote-\(UUID().uuidString).md")
        try Data("# Remote\n".utf8).write(to: url)
        let original = ReaderSettings.loadsRemoteImages
        addTeardownBlock { try? FileManager.default.removeItem(at: url); ReaderSettings.loadsRemoteImages = original }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let previousRoot = window.rootViewController
        let reader = ReaderViewController(document: MarkdownFileDocument(fileURL: url), mode: .preview)
        window.rootViewController = UINavigationController(rootViewController: reader)
        addTeardownBlock { window.rootViewController = previousRoot }
        XCTAssertTrue(spin(until: { reader.isDocumentOpen && reader.pagesLoaded > 0 }, timeout: 20))

        func shownState() -> UIMenuElement.State? {
            func find(_ menu: UIMenu) -> UIAction? {
                for child in menu.children {
                    if let action = child as? UIAction, action.title == L10n.text("Load Remote Images") { return action }
                    if let sub = child as? UIMenu, let action = find(sub) { return action }
                }
                return nil
            }
            return find(reader.moreMenu)?.state
        }
        let start = ReaderSettings.loadsRemoteImages
        reader.setLoadsRemoteImages(!start)
        XCTAssertEqual(shownState(), start ? .off : .on, "first toggle")
        reader.setLoadsRemoteImages(start)
        XCTAssertEqual(shownState(), start ? .on : .off, "second toggle")

        var closed = false
        reader.document.close { _ in closed = true }
        XCTAssertTrue(spin(until: { closed }, timeout: 10), "the document closed")
    }

}
