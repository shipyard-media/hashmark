import XCTest

/// Landscape on iPad and iPhone: every mode fits the screen, the text stays clear of the notch
/// side, and the formatting bar takes a compact row. Saves a screenshot of each (printed as
/// LANDSCAPE_SHOT) for review.
final class LandscapeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func launch(mode: String, appearance: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HASHMARK_UITEST_SAMPLE"] = "1"
        app.launchEnvironment["HASHMARK_UITEST_APPEARANCE"] = appearance
        app.launchEnvironment["HASHMARK_UITEST_MODE"] = mode
        app.launchEnvironment["HASHMARK_UITEST_FORMATTING_BAR"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        return app
    }

    /// One launch per test, each with its own 240 s allowance. tearDown puts the device back in
    /// portrait. One test that launched six times finished every check and then passed the allowance
    /// while tearDown rotated back to portrait (run 50423912088).
    func testEditInLandscapeLight() throws { try oneMode("edit", appearance: "light") }
    func testSplitInLandscapeLight() throws { try oneMode("split", appearance: "light") }
    func testPreviewInLandscapeLight() throws { try oneMode("preview", appearance: "light") }
    func testEditInLandscapeDark() throws { try oneMode("edit", appearance: "dark") }
    func testSplitInLandscapeDark() throws { try oneMode("split", appearance: "dark") }
    func testPreviewInLandscapeDark() throws { try oneMode("preview", appearance: "dark") }

    private func oneMode(_ mode: String, appearance: String) throws {
        // Split too on iPhone: a Pro Max is regular width in landscape (a smaller iPhone shows it as Edit).
        let app = launch(mode: mode, appearance: appearance)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(window.frame.width, window.frame.height, "landscape")
        let editor = app.textViews["editor.text"], page = app.webViews["reader.page"]
        if mode == "split", !isPad {
            XCTAssertTrue(editor.waitForExistence(timeout: 20))
            if !app.segmentedControls["document.mode"].exists {
                XCTAssertFalse(page.exists, "no room for Split: the editor alone")
                app.terminate()
                return
            }
        }
        if mode != "preview" {
            XCTAssertTrue(editor.waitForExistence(timeout: 20))
            XCTAssertGreaterThanOrEqual(editor.frame.minX, window.frame.minX)
            XCTAssertLessThanOrEqual(editor.frame.maxX, window.frame.maxX + 1)
        }
        if mode != "edit" {
            XCTAssertTrue(page.staticTexts["Tidepool"].waitForExistence(timeout: 20))
            XCTAssertLessThanOrEqual(page.frame.maxX, window.frame.maxX + 1)
            // The page's text clears the screen's rounded corners and the notch side.
            let heading = page.staticTexts["Tidepool"].firstMatch
            XCTAssertGreaterThanOrEqual(heading.frame.minX - page.frame.minX, 15.5, "page text margin (16 pt, give or take a sub-pixel)")
        }
        if mode == "split" {
            XCTAssertLessThanOrEqual(editor.frame.maxX, page.frame.minX + 1, "side by side")
            XCTAssertEqual(editor.frame.width, page.frame.width, accuracy: 2, "even halves")
        }
        try save(app, name: "\(isPad ? "ipad" : "iphone")-landscape-\(mode)-\(appearance)")
        if mode == "edit" {
            editor.tap()
            let bar = app.buttons["format.bold"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5), "the formatting bar")
            try save(app, name: "\(isPad ? "ipad" : "iphone")-landscape-editing-\(appearance)")
            if !isPad {
                XCTAssertLessThanOrEqual(bar.frame.height, 37, "a compact row in landscape")
                XCTAssertGreaterThanOrEqual(app.buttons["format.undo"].frame.minX, window.frame.minX, "clear of the notch")
                XCTAssertLessThanOrEqual(app.buttons["format.hideKeyboard"].frame.maxX, window.frame.maxX)
            }
        }
        app.terminate()
    }

    private func save(_ app: XCUIApplication, name: String) throws {
        let screenshot = XCUIScreen.main.screenshot() // (the app's own comes out unrotated in landscape)
        // TEST_RUNNER_HASHMARK_SHOTS_DIR=<folder> on the xcodebuild command line keeps them outside
        // the runner's container (which is replaced on the next install).
        let folder = ProcessInfo.processInfo.environment["HASHMARK_SHOTS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("hashmark-landscape-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let device = UIDevice.current.name.replacingOccurrences(of: " ", with: "-") // one set per simulator
        let url = folder.appendingPathComponent(device + "-" + name + ".png")
        try screenshot.pngRepresentation.write(to: url)
        print("LANDSCAPE_SHOT \(url.path)")
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
