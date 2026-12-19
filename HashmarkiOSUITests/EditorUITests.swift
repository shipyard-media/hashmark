import XCTest

/// Editing through the accessibility system: the Edit button, the Edit / Split / Preview control
/// on iPad, ⌘1–3, the preview following the text, and ⌘B writing Markdown.
final class EditorUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func launch(mode: String? = nil, appearance: String = "light", formattingBar: Bool = false,
                        caretAtEnd: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if formattingBar { app.launchEnvironment["HASHMARK_UITEST_FORMATTING_BAR"] = "1" }
        if caretAtEnd { app.launchEnvironment["HASHMARK_UITEST_CARET"] = "end" } // see TestHooks
        app.launchEnvironment["HASHMARK_UITEST_SAMPLE"] = "1"
        app.launchEnvironment["HASHMARK_UITEST_APPEARANCE"] = appearance
        if let mode { app.launchEnvironment["HASHMARK_UITEST_MODE"] = mode }
        app.launch()
        return app
    }

    private func page(_ app: XCUIApplication) -> XCUIElement { app.webViews["reader.page"] }
    private func editor(_ app: XCUIApplication) -> XCUIElement { app.textViews["editor.text"] }

    /// The first page of a cold simulator is slow to load. Wait on the page's own signal (the reader
    /// sets the web view's value to "loaded" in didFinish), so a page that failed or never finished
    /// says so, then look for the text.
    private func pageShowsTidepool(_ app: XCUIApplication) -> Bool {
        let web = page(app)
        guard web.waitForExistence(timeout: 30) else { return false }
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "loaded"), object: web)
        guard XCTWaiter().wait(for: [loaded], timeout: 60) == .completed else {
            XCTFail("the page never finished loading; its state is \(String(describing: web.value))")
            return false
        }
        return web.staticTexts["Tidepool"].waitForExistence(timeout: 10)
    }

    /// The reader opens in Preview; Edit shows the source; Done (iPhone) or Preview (iPad) goes back.
    func testEditButtonEntersTheEditorAndBack() throws {
        let app = launch()
        XCTAssertTrue(pageShowsTidepool(app), "opens as a reader")
        XCTAssertFalse(editor(app).exists)

        if isPad {
            let modes = app.segmentedControls["document.mode"]
            XCTAssertTrue(modes.waitForExistence(timeout: 5))
            XCTAssertTrue(modes.buttons["Preview"].isSelected)
            modes.buttons["Edit"].tap()
        } else {
            XCTAssertFalse(app.segmentedControls["document.mode"].exists, "no Split on iPhone")
            app.buttons["document.edit"].tap()
        }
        XCTAssertTrue(editor(app).waitForExistence(timeout: 5), "the editor")
        XCTAssertTrue((editor(app).value as? String)?.hasPrefix("# Tidepool\n\nA small library") == true, "the Markdown source")
        XCTAssertFalse(page(app).exists, "the editor alone")

        if isPad {
            app.segmentedControls["document.mode"].buttons["Preview"].tap()
        } else {
            app.buttons["document.done"].tap()
            XCTAssertTrue(app.buttons["document.edit"].waitForExistence(timeout: 5), "Edit again")
        }
        XCTAssertTrue(page(app).waitForExistence(timeout: 5))
        XCTAssertTrue(editor(app).waitForNonExistence(timeout: 5))
    }

    /// iPad: the editor on the left, the preview on the right, and the preview follows typing.
    func testSplitShowsBothAndThePreviewFollowsTyping() throws {
        guard isPad else { throw XCTSkip("Split needs a regular width (iPad)") }
        let app = launch()
        XCTAssertTrue(pageShowsTidepool(app))
        app.segmentedControls["document.mode"].buttons["Split"].tap()
        let editor = editor(app), page = page(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(page.exists)
        XCTAssertLessThanOrEqual(editor.frame.maxX, page.frame.minX + 1, "editor left, preview right")
        XCTAssertEqual(editor.frame.minY, page.frame.minY, accuracy: 1, "side by side")
        XCTAssertGreaterThan(editor.frame.width, 300)
        XCTAssertGreaterThan(page.frame.width, 300)

        XCTAssertTrue(editor.isHittable)
        editor.tap()
        app.typeKey(.downArrow, modifierFlags: .command) // the end of the text
        editor.typeText("\n\nFresh words from the editor.\n")
        XCTAssertTrue(page.staticTexts["Fresh words from the editor."].waitForExistence(timeout: 10), "the preview follows")
        XCTAssertTrue((editor.value as? String)?.hasSuffix("Fresh words from the editor.\n") == true)
    }

    /// ⌘-key presses reach the app only through a hardware keyboard: when the simulator has none
    /// connected (its on-screen keyboard shows), the shortcut tests can't run. (Their wiring is
    /// covered by the unit tests.)
    private func hasHardwareKeyboard(_ app: XCUIApplication, focusing editor: XCUIElement) -> Bool {
        editor.tap()
        return !app.keyboards.firstMatch.waitForExistence(timeout: 5)
    }

    /// ⌘1 Edit, ⌘2 Split, ⌘3 Preview; ⌘B writes bold Markdown.
    func testKeyboardShortcuts() throws {
        guard isPad else { throw XCTSkip("Hardware keyboard shortcuts are exercised on iPad") }
        let app = launch()
        XCTAssertTrue(pageShowsTidepool(app))
        let modes = app.segmentedControls["document.mode"]
        modes.buttons["Edit"].tap()
        XCTAssertTrue(editor(app).waitForExistence(timeout: 5))
        guard hasHardwareKeyboard(app, focusing: editor(app)) else {
            throw XCTSkip("The simulator has no hardware keyboard connected, so ⌘-shortcuts can't be sent")
        }
        modes.buttons["Preview"].tap()
        XCTAssertTrue(editor(app).waitForNonExistence(timeout: 5))

        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(editor(app).waitForExistence(timeout: 5))
        XCTAssertTrue(page(app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(modes.buttons["Edit"].isSelected)

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(page(app).waitForExistence(timeout: 5))
        XCTAssertTrue(editor(app).exists)
        XCTAssertTrue(modes.buttons["Split"].isSelected)

        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(editor(app).waitForNonExistence(timeout: 5))
        XCTAssertTrue(page(app).exists)
        XCTAssertTrue(modes.buttons["Preview"].isSelected)

        app.typeKey("1", modifierFlags: .command)
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeKey("b", modifierFlags: .command)
        XCTAssertTrue(NSPredicate(format: "value ENDSWITH %@", "**bold text**").evaluate(with: editor) ||
                      waitFor(editor, valueEndingWith: "**bold text**"), "⌘B writes Markdown: \(editor.value ?? "")")
        app.typeKey("s", modifierFlags: .command) // saves; nothing to see, nothing must go wrong
        XCTAssertTrue(editor.exists)
    }

    private func waitFor(_ element: XCUIElement, valueContaining text: String, not: Bool = false) -> Bool {
        let predicate = NSPredicate(format: not ? "NOT (value CONTAINS %@)" : "value CONTAINS %@", text)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 5) == .completed
    }

    private func waitFor(_ element: XCUIElement, valueEndingWith suffix: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value ENDSWITH %@", suffix), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    /// The editor with the keyboard focus and the caret at the end of the text, without a tap or a
    /// key press. A tap puts the caret where it lands, and ⌘↓ is a hardware key event: on iPad it
    /// switches the keyboard to its hardware mode and back, and the system rebuilds the shortcuts
    /// bar (with the formatting buttons in it) each time. Launched with HASHMARK_UITEST_CARET=end,
    /// the app focuses the editor at the end when asked (TestHooks.focusEditorAtEnd). The editor is
    /// on screen before the document has opened, so the focus is waited for once its text is in; on
    /// a cold simulator one accessibility snapshot can take 9 s, so the waits leave room for a few.
    private func focusEditorAtEnd(_ app: XCUIApplication) {
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "# Tidepool"), object: editor(app))
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 60), .completed, "the document opened in the editor")
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: editor(app))
        if XCTWaiter.wait(for: [focused], timeout: 20) == .completed { return }
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.toddw.Hashmark.uitest.focusEditorAtEnd" as CFString), nil, nil, true)
        let focusedNow = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: editor(app))
        XCTAssertEqual(XCTWaiter.wait(for: [focusedNow], timeout: 20), .completed, "the editor has the keyboard focus")
    }

    /// The formatting bar formats the selection, and Undo takes it back. (The simulator's keyboard
    /// counts as a hardware keyboard, which hides the bar: the launch hook shows it anyway.)
    func testFormattingBar() throws {
        let app = launch(mode: "edit", formattingBar: true, caretAtEnd: true)
        let editor = editor(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        focusEditorAtEnd(app)
        let bold = app.buttons["format.bold"]
        XCTAssertTrue(bold.waitForExistence(timeout: 10), "the formatting bar")
        for action in ["heading", "bold", "italic", "code", "link", "bulletList", "numberedList", "task", "quote", "codeBlock"] {
            XCTAssertTrue(app.buttons["format." + action].waitForExistence(timeout: 5), action)
        }
        bold.tap()
        XCTAssertTrue(waitFor(editor, valueContaining: "**bold text**"), "bold at the caret: \(editor.value ?? "")")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Bold")).count, 1, "one Bold button, not the system's too")
        if isPad {
            // Beside the shortcuts bar's own group (Undo, Redo, Paste; Cut, Copy, Paste with a
            // selection, as now). Undo itself is covered by the unit tests.
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label IN %@", ["Undo", "Edit options", "Paste"])).firstMatch
                .waitForExistence(timeout: 5), "the shortcuts bar's own group")
            return
        } else {
            XCTAssertTrue(app.buttons["format.undo"].isEnabled)
            app.buttons["format.undo"].tap()
        }
        XCTAssertTrue(waitFor(editor, valueContaining: "**bold text**", not: true), "undone: \(editor.value ?? "")")
    }

    /// Find from the More menu, in the editor and in the preview, and ⌘F on iPad (with a
    /// hardware keyboard).
    func testFind() throws {
        let app = launch()
        XCTAssertTrue(pageShowsTidepool(app))
        func openFromMenu(_ title: String) {
            app.buttons["More"].tap()
            let item = app.buttons[title]
            XCTAssertTrue(item.waitForExistence(timeout: 5), title)
            item.tap()
        }
        func navigatorShown() -> Bool { app.searchFields.firstMatch.waitForExistence(timeout: 5) || app.textFields["Find"].waitForExistence(timeout: 1) }
        func dismissNavigator() {
            // The Find bar's Done (not the document's Done on iPhone).
            let done = app.buttons.matching(NSPredicate(format: "(label == %@ OR identifier CONTAINS[c] %@) AND identifier != %@", "Done", "find.done", "document.done")).firstMatch
            if !done.exists {
                print("BUTTONS find bar: \(app.buttons.allElementsBoundByIndex.prefix(80).map { "\($0.identifier)|\($0.label)" }.joined(separator: " ; "))")
            }
            if done.exists { done.tap() } else { app.typeKey(.escape, modifierFlags: []) }
        }

        openFromMenu("Find…")
        XCTAssertTrue(navigatorShown(), "Find in the preview")
        app.typeText("station")
        dismissNavigator()

        openFromMenu("Find and Replace…")
        XCTAssertTrue(editor(app).waitForExistence(timeout: 5), "replacing happens in the editor")
        XCTAssertTrue(navigatorShown(), "Find and Replace in the editor")
        dismissNavigator()

        if isPad {
            XCTAssertTrue(app.searchFields.firstMatch.waitForNonExistence(timeout: 5))
            guard hasHardwareKeyboard(app, focusing: editor(app)) else { return } // ⌘F needs one (see above)
            app.typeKey("f", modifierFlags: .command)
            XCTAssertTrue(navigatorShown(), "⌘F")
        }
    }

    /// The editor passes the same audits as the reader (contrast, hit areas, Dynamic Type, labels).
    func testEditorAccessibilityAudit() throws {
        for appearance in ["light", "dark"] {
            let app = launch(mode: isPad ? "split" : "edit", appearance: appearance)
            XCTAssertTrue(editor(app).waitForExistence(timeout: 20))
            if isPad { XCTAssertTrue(pageShowsTidepool(app)) }
            let page = page(app)
            try app.performAccessibilityAudit { issue in
                // As in ReaderUITests: runs of the document's own text, which aren't controls.
                if issue.auditType == .hitRegion, issue.element?.elementType == .staticText { return true }
                if issue.auditType == .sufficientElementDescription, issue.compactDescription == "Label not human-readable",
                   let element = issue.element, element.elementType == .staticText,
                   page.staticTexts.matching(NSPredicate(format: "label == %@", element.label)).count > 0 { return true }
                print("AUDIT ISSUE (\(appearance)): \(issue.compactDescription) | \(issue.element.map { "\($0.elementType.rawValue) '\($0.label)' id=\($0.identifier) \($0.frame)" } ?? "no element")")
                return false
            }
            app.terminate()
        }
    }
}
