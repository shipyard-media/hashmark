import XCTest
@testable import HashmarkReader

/// Relaunch restore: a document that was still open and is still there is reopened; one that was
/// closed, or whose file is gone, leaves the browser showing.
final class LastOpenDocumentTests: XCTestCase {
    private var file: URL!

    /// remember() makes the bookmark off the main thread: wait until it's written.
    private func rememberAndWait() {
        LastOpenDocument.remember(file)
        let deadline = Date().addingTimeInterval(5)
        while LastOpenDocument.url()?.standardizedFileURL.path != file.standardizedFileURL.path && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory
            .appendingPathComponent("LastOpen-\(UUID().uuidString).md")
        try Data("# Notes\n".utf8).write(to: file)
        LastOpenDocument.forget()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: file)
        LastOpenDocument.forget()
    }

    func testStillOpenAndStillThereIsReopened() {
        rememberAndWait()
        XCTAssertEqual(LastOpenDocument.url(onlyWhileOpen: true)?.standardizedFileURL.path,
                       file.standardizedFileURL.path)
    }

    func testClosedShowsTheBrowser() {
        rememberAndWait()
        LastOpenDocument.forget()
        XCTAssertNil(LastOpenDocument.url(onlyWhileOpen: true), "closed: the browser")
        // The bookmark stays for the UI-test hook, which reopens a document even after it was closed.
        XCTAssertEqual(LastOpenDocument.url()?.standardizedFileURL.path, file.standardizedFileURL.path)
    }

    func testFileGoneShowsTheBrowser() throws {
        rememberAndWait()
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(LastOpenDocument.url(onlyWhileOpen: true), "gone: the browser")
        XCTAssertNil(LastOpenDocument.url())
    }

    func testNothingRememberedShowsTheBrowser() {
        XCTAssertNil(LastOpenDocument.url(onlyWhileOpen: true))
    }
}
