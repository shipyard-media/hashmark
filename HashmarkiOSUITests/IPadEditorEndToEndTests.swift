import XCTest

/// End to end on iPad: a document opened, edited, saved and opened again keeps the edit (saved by
/// closing, by going to the background, and by ⌘S), a new document made from the document browser
/// is written and reopens, and the editor's modes, formatting bar and Find and Replace change the
/// file that's saved. Every check reopens the app, so what's asserted is what reached the disk.
///
/// The sample lives in the app's temporary folder: HASHMARK_UITEST_SAMPLE=1 writes it fresh,
/// HASHMARK_UITEST_SAMPLE=reopen opens what's there (see TestHooks).
final class IPadEditorEndToEndTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("The iPad editor end-to-end tests run on an iPad simulator") }
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: Helpers

    private func launch(_ sample: String? = "1", mode: String = "preview", formattingBar: Bool = false,
                        extra: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        for (key, value) in extra { app.launchEnvironment[key] = value }
        if let sample { app.launchEnvironment["HASHMARK_UITEST_SAMPLE"] = sample }
        app.launchEnvironment["HASHMARK_UITEST_MODE"] = mode
        app.launchEnvironment["HASHMARK_UITEST_APPEARANCE"] = "light"
        app.launchEnvironment["HASHMARK_UITEST_CARET"] = "end" // see TestHooks
        if formattingBar { app.launchEnvironment["HASHMARK_UITEST_FORMATTING_BAR"] = "1" }
        app.launch()
        return app
    }

    private func page(_ app: XCUIApplication) -> XCUIElement { app.webViews["reader.page"] }
    private func editor(_ app: XCUIApplication) -> XCUIElement { app.textViews["editor.text"] }
    private func modes(_ app: XCUIApplication) -> XCUIElement { app.segmentedControls["document.mode"] }

    private func token() -> String { String(UUID().uuidString.prefix(8)) }

    /// The buttons on screen, in the log: what a failing step looked for among.
    private func logButtons(_ app: XCUIApplication, _ context: String) {
        let buttons = app.buttons.allElementsBoundByIndex.prefix(80).map { "\($0.identifier)|\($0.label)" }
        print("BUTTONS \(context): \(buttons.joined(separator: " ; "))")
    }

    private func browserSummary(_ app: XCUIApplication) -> String {
        let texts = app.staticTexts.allElementsBoundByIndex.prefix(30).map { $0.label }.joined(separator: " ; ")
        let cells = app.cells.allElementsBoundByIndex.prefix(30).map { $0.label }.joined(separator: " ; ")
        return "texts[\(texts)] cells[\(cells)]"
    }

    /// The find bar's own Done (not the document's), or Escape.
    private func dismissFindNavigator(_ app: XCUIApplication) {
        let done = app.buttons.matching(NSPredicate(format: "(label == %@ OR identifier CONTAINS[c] %@) AND identifier != %@", "Done", "find.done", "document.done")).firstMatch
        if done.exists { done.tap() } else { app.typeKey(.escape, modifierFlags: []) }
    }

    private func text(of element: XCUIElement) -> String { (element.value as? String) ?? "" }

    @discardableResult
    private func wait(_ element: XCUIElement, toContain text: String, timeout: TimeInterval = 10, not: Bool = false) -> Bool {
        let predicate = NSPredicate(format: not ? "NOT (value CONTAINS %@)" : "value CONTAINS %@", text)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Types at the end of the editor's text. The launch hook (HASHMARK_UITEST_CARET=end) puts the
    /// caret there, and the editor takes the focus when it's shown (Edit, Split). A tap or ⌘↓ would
    /// be unreliable: the simulator on the runner has no hardware keyboard, and ⌘-keys don't reach
    /// the app. The typed text is checked to be at the very end.
    private func append(_ text: String, in app: XCUIApplication) {
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "the editor")
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        func isFocused() -> Bool { XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: editor)], timeout: 10) == .completed }
        XCTAssertTrue(isFocused(), "the editor has the keyboard focus")
        let before = self.text(of: editor)
        editor.typeText(text)
        let grown = NSPredicate { _, _ in (editor.value as? String ?? "").count == before.count + text.count }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: grown, object: nil)], timeout: 10), .completed,
                       "the typed text is in the editor: \(self.text(of: editor).suffix(120))")
        let after = self.text(of: editor)
        XCTAssertTrue(after.hasPrefix(before) && after.hasSuffix(text), "typed at the end of the text: \(after.suffix(160))")
    }

    /// Opens the sample again from disk (a fresh process) in the editor and returns its text.
    private func reopenedText(mode: String = "edit") -> (XCUIApplication, String) {
        let app = launch("reopen", mode: mode)
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 60), "the reopened document in the editor")
        return (app, text(of: editor))
    }

    /// The Close button: UIDocument saves unsaved edits as it closes. Back at the document browser.
    private func closeDocument(_ app: XCUIApplication) {
        let close = app.buttons["Close Document"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "Close")
        close.tap()
        XCTAssertTrue(editor(app).waitForNonExistence(timeout: 10), "closed")
        XCTAssertTrue(page(app).waitForNonExistence(timeout: 10), "closed")
    }

    // MARK: Open, edit, save, reopen

    /// Opened as a reader, edited in Edit, checked in Preview, closed (saved), and opened again:
    /// the edit is in the file, in the editor and in the preview.
    func testOpenEditCloseAndReopenKeepsTheChange() throws {
        let app = launch()
        XCTAssertTrue(page(app).staticTexts["Tidepool"].waitForExistence(timeout: 60), "opens as a reader")
        XCTAssertTrue(modes(app).buttons["Preview"].isSelected)
        modes(app).buttons["Edit"].tap()
        XCTAssertTrue(editor(app).waitForExistence(timeout: 5))
        XCTAssertTrue(text(of: editor(app)).hasPrefix("# Tidepool\n\nA small library"), "the Markdown source")

        let line = "Saved from the iPad editor \(token())."
        append("\n\n\(line)\n", in: app)
        XCTAssertTrue(wait(editor(app), toContain: line), "typed: \(text(of: editor(app)))")

        modes(app).buttons["Preview"].tap()
        XCTAssertTrue(page(app).staticTexts[line].waitForExistence(timeout: 10), "the preview shows the edit")
        closeDocument(app)
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let reopened = launch("reopen", mode: "preview")
        XCTAssertTrue(page(reopened).staticTexts[line].waitForExistence(timeout: 60), "the reopened preview has the edit")
        modes(reopened).buttons["Edit"].tap()
        XCTAssertTrue(editor(reopened).waitForExistence(timeout: 5))
        let saved = text(of: editor(reopened))
        XCTAssertTrue(saved.hasPrefix("# Tidepool\n\nA small library"), "the rest of the document is intact")
        XCTAssertTrue(saved.hasSuffix(line + "\n"), "the edit, where it was typed: \(saved.suffix(120))")
        XCTAssertEqual(saved.components(separatedBy: line).count - 1, 1, "written once")
    }

    /// Opens the sample in Edit and waits for the editor as long as the other editor tests do (a
    /// document can take longer than 10 s to be presented on the CI simulator). No tap: a tap puts
    /// the caret where it lands. Launched in Edit, the editor doesn't always take the keyboard focus
    /// by itself (typeText needs it, and fails without it), and the runner's simulator has no hardware
    /// keyboard, so no key press can move the caret. If the editor doesn't have the focus, the app is
    /// asked (TestHooks.focusEditorAtEnd, a Darwin notification) to focus it with the caret at the end.
    /// The editor is on screen before the document has opened: the focus is waited for once its text
    /// is in (documentOpened). On a cold simulator one accessibility snapshot can take 9 s, so the
    /// waits leave room for a few.
    private func launchInEditMode(extra: [String: String]) -> XCUIApplication {
        let app = launch(mode: "edit", extra: extra)
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 60), "the editor")
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "# Tidepool"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 60), .completed, "the document opened in the editor")
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: editor)], timeout: 20) != .completed {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName(Self.focusEditorAtEnd as CFString), nil, nil, true)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: editor)], timeout: 20), .completed,
                           "the editor has the keyboard focus")
        }
        return app
    }

    /// Edited in Split, then the app goes to the background (it saves) and is killed: the edit is kept.
    // MARK: Review fixes (PR #1): a second document, and a failed save

    private static let focusEditorAtEnd = "com.toddw.Hashmark.uitest.focusEditorAtEnd"
    private static let secondMarker = "@@open-second@@"
    private var saveFailedAlert: String { "The document couldn’t be saved." }

    /// Another document opened over one being edited (as "Open in Hashmark" from Files does): the
    /// first is saved and closed before the second shows, so its edit is on disk.
    func testOpeningAnotherDocumentSavesTheFirst() throws {
        // Autosave is off: the edit reaches the disk only if opening the second document saves the
        // first (it would otherwise be saved by an autosave during the wait, masking a regression).
        let app = launchInEditMode(extra: ["HASHMARK_UITEST_SECOND": Self.secondMarker, "HASHMARK_UITEST_NO_AUTOSAVE": "1"])
        let line = "Saved before another opens \(token())"
        append("\n\n\(line)", in: app)
        // The marker opens the second document, which replaces the editor's text: typed on its own.
        editor(app).typeText(" \(Self.secondMarker)")
        XCTAssertTrue(wait(editor(app), toContain: "Opened over the first.", timeout: 30), "the second document opens: \(text(of: editor(app)).prefix(80))")
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.contains(line), "the first document's edit is on disk: \(saved.suffix(160))")
    }

    /// The first document can't be saved when another is opened: it stays open and editable,
    /// the save-failed alert shows, and the second isn't opened. Kept editing, it saves.
    func testAFailedSaveKeepsTheFirstDocumentOpen() throws {
        let app = launchInEditMode(extra: ["HASHMARK_UITEST_SECOND": Self.secondMarker, "HASHMARK_UITEST_FAIL_SAVES": "1"])
        let line = "Not saved yet \(token()) \(Self.secondMarker)"
        append("\n\n\(line)", in: app)
        XCTAssertTrue(app.alerts[saveFailedAlert].waitForExistence(timeout: 30), "the save-failed alert")
        app.alerts[saveFailedAlert].buttons["Keep Editing"].tap()
        XCTAssertTrue(editor(app).exists, "the first document is still open")
        XCTAssertTrue(wait(editor(app), toContain: line), "with its edit")
        XCTAssertFalse(text(of: editor(app)).contains("Opened over the first."), "the second wasn't opened")

        let more = "Kept editing \(token())."
        append("\n\(more)", in: app)
        closeDocument(app)
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.contains(line) && saved.contains(more), "both edits are on disk: \(saved.suffix(200))")
    }

    /// Closing fails to save; Keep Editing: the document is still open and editable. A later
    /// edit and close reach the disk, with the first edit.
    func testKeepEditingAfterAFailedCloseStillSaves() throws {
        let app = launchInEditMode(extra: ["HASHMARK_UITEST_FAIL_SAVES": "1"])
        let first = "Before the failed close \(token())."
        append("\n\n\(first)", in: app)
        app.buttons["Close Document"].tap()
        XCTAssertTrue(app.alerts[saveFailedAlert].waitForExistence(timeout: 30), "the save-failed alert")
        app.alerts[saveFailedAlert].buttons["Keep Editing"].tap()
        XCTAssertTrue(editor(app).exists, "still open")
        XCTAssertTrue(wait(editor(app), toContain: first), "with the edit")

        let second = "After Keep Editing \(token())."
        append("\n\(second)", in: app)
        closeDocument(app) // saves now: the document was still open
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.contains(first) && saved.contains(second), "both edits are on disk: \(saved.suffix(200))")
    }

    func testEditsAreSavedWhenTheAppGoesToTheBackground() throws {
        let app = launch()
        XCTAssertTrue(page(app).staticTexts["Tidepool"].waitForExistence(timeout: 60))
        modes(app).buttons["Split"].tap()
        let line = "Kept through the background \(token())."
        append("\n\n\(line)\n", in: app)
        XCTAssertTrue(wait(editor(app), toContain: line), "typed: \(text(of: editor(app)).suffix(120))")
        XCTAssertTrue(page(app).staticTexts[line].waitForExistence(timeout: 30), "the preview follows")
        XCUIDevice.shared.press(.home)
        // Suspended once the app's background work (the save) is done.
        if !app.wait(for: .runningBackgroundSuspended, timeout: 60) { sleep(3) }
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.hasSuffix(line + "\n"), "saved on going to the background: \(saved.suffix(120))")
    }

    /// ⌘S saves at once: the app is killed straight after (no close, no background save), and the edit is kept.
    func testCommandSSavesAtOnce() throws {
        let app = launch(mode: "edit")
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 60))
        editor.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            throw XCTSkip("The simulator has no hardware keyboard connected, so ⌘S can't be sent")
        }
        let line = "Saved with Command-S \(token())."
        append("\n\n\(line)\n", in: app)
        XCTAssertTrue(wait(editor, toContain: line))
        app.typeKey("s", modifierFlags: .command)
        sleep(2) // the save is written off the main thread
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.hasSuffix(line + "\n"), "saved by ⌘S: \(saved.suffix(120))")
    }

    // MARK: The editor's interactions reach the file

    /// The formatting bar's Bold, Heading and Task write Markdown, which is saved and reopens.
    func testFormattingBarEditsAreSaved() throws {
        let app = launch(formattingBar: true)
        XCTAssertTrue(page(app).staticTexts["Tidepool"].waitForExistence(timeout: 60))
        modes(app).buttons["Edit"].tap()
        let editor = editor(app)
        append("\n\n", in: app)
        XCTAssertTrue(app.buttons["format.task"].waitForExistence(timeout: 5), "the formatting bar")
        // No ⌘-arrow to move the caret: it needs a hardware keyboard, and on the runner it left the app
        // never idle. Task first (a list item on the empty line), its text, then Bold at the end of it.
        app.buttons["format.task"].tap()
        let task = "Pack the tide tables \(token())"
        editor.typeText(task)
        XCTAssertTrue(wait(editor, toContain: "- [ ] " + task), "Task: \(text(of: editor).suffix(80))")
        app.buttons["format.bold"].tap()
        XCTAssertTrue(wait(editor, toContain: "**bold text**"), "Bold: \(text(of: editor).suffix(80))")
        closeDocument(app)
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.contains("**bold text**"), "bold saved: \(saved.suffix(160))")
        XCTAssertTrue(saved.contains("- [ ] " + task), "task saved: \(saved.suffix(160))")
    }

    /// Find and Replace in the editor: Replace All changes every match, and the change is saved.
    func testFindAndReplaceIsSaved() throws {
        let app = launch(mode: "edit")
        XCTAssertTrue(editor(app).waitForExistence(timeout: 60))
        XCTAssertTrue(text(of: editor(app)).contains("Chart datum"))
        app.buttons["More"].tap()
        let item = app.buttons["Find and Replace…"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()

        let find = app.searchFields.firstMatch.exists ? app.searchFields.firstMatch : app.textFields["Find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), "the find field")
        find.tap()
        find.typeText("Chart datum")
        let replace = app.textFields.matching(NSPredicate(format: "placeholderValue == %@ OR label == %@", "Replace", "Replace")).firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 5), "the replace field")
        replace.tap()
        replace.typeText("Lowest astronomical tide")
        logButtons(app, "find and replace")
        // Replace All where the bar shows it; otherwise Replace, once for each of the four matches.
        let replaceAll = app.buttons.matching(NSPredicate(format: "label ==[c] %@ OR identifier CONTAINS[c] %@", "Replace All", "replaceAll")).firstMatch
        if replaceAll.exists {
            replaceAll.tap()
        } else {
            let replaceOne = app.buttons.matching(NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", "Replace", "find.replaceButton")).firstMatch
            XCTAssertTrue(replaceOne.waitForExistence(timeout: 5), "Replace in the find bar")
            for _ in 0..<4 { replaceOne.tap() }
        }
        XCTAssertTrue(wait(editor(app), toContain: "Chart datum", not: true), "every match replaced: \(text(of: editor(app)).suffix(200))")
        XCTAssertTrue(text(of: editor(app)).contains("Lowest astronomical tide"))
        dismissFindNavigator(app)
        closeDocument(app)
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertFalse(saved.contains("Chart datum"), "replaced in the file")
        XCTAssertEqual(saved.components(separatedBy: "Lowest astronomical tide").count - 1, 4, "all four")
    }

    /// Edit, Split and Preview: switching modes keeps unsaved typing, Split shows both side by side,
    /// and the text typed across modes is saved.
    func testSwitchingModesKeepsTheText() throws {
        let app = launch()
        XCTAssertTrue(page(app).staticTexts["Tidepool"].waitForExistence(timeout: 60))
        modes(app).buttons["Edit"].tap()
        let first = "Typed in Edit \(token())."
        append("\n\n\(first)\n", in: app)
        modes(app).buttons["Split"].tap()
        XCTAssertTrue(page(app).waitForExistence(timeout: 5))
        XCTAssertTrue(editor(app).exists)
        XCTAssertLessThanOrEqual(editor(app).frame.maxX, page(app).frame.minX + 1, "editor left, preview right")
        XCTAssertTrue(page(app).staticTexts[first].waitForExistence(timeout: 10))
        let second = "Typed in Split \(token())."
        append("\n\(second)\n", in: app)
        XCTAssertTrue(page(app).staticTexts[second].waitForExistence(timeout: 30), "the preview follows")
        modes(app).buttons["Preview"].tap()
        XCTAssertTrue(editor(app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(page(app).staticTexts[second].exists)
        closeDocument(app)
        sleep(2) // the save that closing starts reaches the disk
        app.terminate()

        let (_, saved) = reopenedText()
        XCTAssertTrue(saved.hasSuffix(first + "\n\n" + second + "\n"), "both, in order: \(saved.suffix(160))")
    }

    // MARK: A new document

    /// The document browser's Create Document makes "Untitled.md", which opens in the editor with
    /// the keyboard focus; what's typed is saved, and the file opens again from the browser.
    func testNewDocumentFromTheBrowserIsSavedAndReopens() throws {
        var app = launch(nil)
        let browse = app.buttons.matching(NSPredicate(format: "label == %@", "Browse")).firstMatch
        if browse.waitForExistence(timeout: 10) { browse.tap() }
        let onDevice = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On My iPad")).firstMatch
        if onDevice.waitForExistence(timeout: 5) { onDevice.tap() }
        let create = app.buttons.matching(NSPredicate(format: "label == %@", "Create Document")).firstMatch
        if !create.waitForExistence(timeout: 15) { logButtons(app, "document browser") }
        XCTAssertTrue(create.exists, "Create Document in the browser")
        create.tap()

        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 60), "the new document opens in the editor")
        XCTAssertEqual(text(of: editor), "", "empty")
        let heading = "Field notes \(token())"
        editor.tap()
        editor.typeText("# \(heading)\n\nWritten on iPad.\n")
        XCTAssertTrue(wait(editor, toContain: "Written on iPad."))
        closeDocument(app)

        // Reopen it. The browser's Recents lists the new document on some CI runs and not others
        // ("No Recents"), and its folder view stays "Folder is Empty", so a fresh launch reopens the
        // exact URL the browser imported it to (HASHMARK_UITEST_OPEN_NEW=1, see TestHooks), which
        // shows what was saved.
        let listedInRecents = app.buttons.matching(NSPredicate(format: "label == %@", "Recents")).firstMatch
        if listedInRecents.waitForExistence(timeout: 30) {
            listedInRecents.tap()
            sleep(3)
            print("BROWSER recents: \(browserSummary(app))")
        }
        app.terminate()
        app = XCUIApplication()
        app.launchEnvironment["HASHMARK_UITEST_OPEN_NEW"] = "1"
        app.launch()
        XCTAssertTrue(modes(app).waitForExistence(timeout: 30), "the new document reopens: \(app.debugDescription.prefix(3000))")
        modes(app).buttons["Edit"].tap()
        XCTAssertTrue(self.editor(app).waitForExistence(timeout: 5))
        XCTAssertTrue(wait(self.editor(app), toContain: "Written on iPad."), "the typed text is still there")
        XCTAssertEqual(text(of: self.editor(app)), "# \(heading)\n\nWritten on iPad.\n")
    }
}

/// Relaunch restore: a document left open comes back when the app is launched again; one that was
/// closed doesn't, and the browser shows. HASHMARK_UITEST_RESTORE turns the restore on for these
/// launches (other UI-test launches start at the browser or the sample).
final class RelaunchRestoreUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launchSample() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HASHMARK_UITEST_SAMPLE"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["Close Document"].waitForExistence(timeout: 60), "the sample opens")
        return app
    }

    private func relaunchRestoring() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HASHMARK_UITEST_RESTORE"] = "1"
        app.launch()
        return app
    }

    func testADocumentLeftOpenIsOpenAgainAfterARelaunch() {
        var app = launchSample()
        app.terminate()
        app = relaunchRestoring()
        XCTAssertTrue(app.buttons["Close Document"].waitForExistence(timeout: 60), "the document is open again")
        XCTAssertTrue(app.navigationBars["Sample"].waitForExistence(timeout: 10), "the same document")
    }

    func testADocumentThatWasClosedStaysClosedAfterARelaunch() {
        var app = launchSample()
        app.buttons["Close Document"].tap()
        XCTAssertTrue(app.buttons["Close Document"].waitForNonExistence(timeout: 10), "closed")
        app.terminate()
        app = relaunchRestoring()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Recents")).firstMatch
            .waitForExistence(timeout: 60), "the document browser")
        XCTAssertFalse(app.buttons["Close Document"].exists, "nothing reopened")
    }
}

/// The iPad editor in Split (the Markdown and its preview), portrait and landscape, light and dark,
/// saved as PNGs to TEST_RUNNER_HASHMARK_SHOTS_DIR (CI uploads them) and attached to the result.
final class IPadEditorScreenshotTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad screenshots") }
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    /// One launch per test, each with its own 240 s allowance. The four shots (and the four with the
    /// keyboard up) keep the same file names. One test that launched four times crossed the allowance
    /// during the fourth launch, and terminating the app then failed (run 50423912088).
    func testCaptureTheEditorPortraitLight() throws { try capture(.portrait, "portrait", "light") }
    func testCaptureTheEditorPortraitDark() throws { try capture(.portrait, "portrait", "dark") }
    func testCaptureTheEditorLandscapeLight() throws { try capture(.landscapeLeft, "landscape", "light") }
    func testCaptureTheEditorLandscapeDark() throws { try capture(.landscapeLeft, "landscape", "dark") }

    private func capture(_ orientation: UIDeviceOrientation, _ label: String, _ appearance: String) throws {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchEnvironment["HASHMARK_UITEST_SAMPLE"] = "1"
        app.launchEnvironment["HASHMARK_UITEST_MODE"] = "split"
        app.launchEnvironment["HASHMARK_UITEST_APPEARANCE"] = appearance
        app.launchEnvironment["HASHMARK_UITEST_FORMATTING_BAR"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let editor = app.textViews["editor.text"], page = app.webViews["reader.page"]
        XCTAssertTrue(editor.waitForExistence(timeout: 60))
        XCTAssertTrue(page.staticTexts["Tidepool"].waitForExistence(timeout: 60))
        // The reader sets the page's value to "loaded" in didFinish: its fonts and images are in.
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "loaded"), object: page)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 60), .completed, "the preview finished loading")
        if orientation == .portrait {
            XCTAssertLessThan(window.frame.width, window.frame.height, "portrait")
        } else {
            XCTAssertGreaterThan(window.frame.width, window.frame.height, "landscape")
        }
        try save(name: "ipad-editor-\(label)-\(appearance)", landscape: orientation != .portrait)

        // Editing: the formatting bar and, when the simulator shows one, the keyboard. The
        // panes end at the keyboard, so neither covers the text.
        editor.tap()
        XCTAssertTrue(app.buttons["format.bold"].waitForExistence(timeout: 10), "the formatting bar")
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 5) {
            let clear = NSPredicate { _, _ in editor.frame.maxY <= keyboard.frame.minY + 1 && page.frame.maxY <= keyboard.frame.minY + 1 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: clear, object: nil)], timeout: 10), .completed,
                           "the panes end at the keyboard: editor \(editor.frame), preview \(page.frame), keyboard \(keyboard.frame)")
        }
        try save(name: "ipad-editor-\(label)-\(appearance)-editing", landscape: orientation != .portrait)
        app.terminate()
    }

    /// The screen's capture in landscape is stored in the display's portrait pixels, with the
    /// content turned a quarter turn, and an EXIF orientation (8) that says so. Viewers that ignore
    /// the tag show it sideways. So in landscape the stored pixels are turned upright and saved
    /// without the tag: wider than tall, the status bar at the top.
    private func save(name: String, landscape: Bool) throws {
        let screenshot = XCUIScreen.main.screenshot()
        var png = screenshot.pngRepresentation
        if landscape, let stored = UIImage(data: png)?.cgImage, stored.height > stored.width {
            let pixels = CGSize(width: stored.width, height: stored.height)
            let size = CGSize(width: stored.height, height: stored.width)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let upright = UIGraphicsImageRenderer(size: size, format: format).image { context in
                context.cgContext.translateBy(x: 0, y: size.height)
                context.cgContext.rotate(by: -.pi / 2)
                UIImage(cgImage: stored).draw(in: CGRect(origin: .zero, size: pixels))
            }
            png = upright.pngData() ?? png
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let path = ProcessInfo.processInfo.environment["HASHMARK_SHOTS_DIR"] else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name + ".png")
        try png.write(to: url)
        print("IPAD_EDITOR_SHOT \(url.path)")
    }
}
