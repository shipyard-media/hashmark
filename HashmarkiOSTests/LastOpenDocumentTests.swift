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
        LastOpenDocument.startAccess = { $0.startAccessingSecurityScopedResource() }
        LastOpenDocument.stopAccess = { $0.stopAccessingSecurityScopedResource() }
        LastOpenDocument.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        LastOpenDocument.resolve = { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            return (url, stale)
        }
    }

    // MARK: Security scope (a document outside the container, as from iCloud Drive)

    /// What the access calls and the existence check did, in order. A real security-scoped
    /// bookmark needs a file the user picked in Files, which a test can't do: these stand in for
    /// startAccessing/stopAccessingSecurityScopedResource, so the order is what's checked.
    private var events: [String] = []

    private func recordAccess(scoped: Bool = true, exists: Bool = true) {
        LastOpenDocument.startAccess = { [unowned self] _ in events.append("start"); return scoped }
        LastOpenDocument.stopAccess = { [unowned self] _ in events.append("stop") }
        LastOpenDocument.fileExists = { [unowned self] _ in events.append("exists"); return exists }
    }

    func testRestoreStartsAccessBeforeLookingAndHandsItToTheDocument() {
        rememberAndWait()
        recordAccess()
        let url = LastOpenDocument.url(onlyWhileOpen: true, holdingAccess: true)
        XCTAssertEqual(url?.standardizedFileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(events, ["start", "exists"], "access before the existence check, and not stopped")
        XCTAssertTrue(LastOpenDocument.takeHeldAccess(for: file), "the document takes over the access")
        XCTAssertFalse(LastOpenDocument.takeHeldAccess(for: file), "only once")
    }

    func testLookingWithoutRestoringStopsAccess() {
        rememberAndWait()
        recordAccess()
        _ = LastOpenDocument.url(onlyWhileOpen: true)
        XCTAssertEqual(events, ["start", "exists", "stop"])
        XCTAssertFalse(LastOpenDocument.takeHeldAccess(for: file))
    }

    func testAFileThatIsGoneStopsAccessAndIsForgotten() {
        rememberAndWait()
        recordAccess(exists: false)
        XCTAssertNil(LastOpenDocument.url(onlyWhileOpen: true, holdingAccess: true))
        XCTAssertEqual(events, ["start", "exists", "stop"])
        XCTAssertFalse(LastOpenDocument.takeHeldAccess(for: file))
    }

    func testAStaleBookmarkIsMadeAgainWhileAccessIsHeld() {
        rememberAndWait()
        let old = Data("an old bookmark".utf8)
        UserDefaults.standard.set(old, forKey: "lastOpenDocumentBookmark")
        recordAccess()
        let file = self.file!
        LastOpenDocument.resolve = { _ in (file, true) }
        XCTAssertNotNil(LastOpenDocument.url(onlyWhileOpen: true, holdingAccess: true))
        XCTAssertEqual(events, ["start", "exists"], "refreshed with access held, before anything stops it")
        let refreshed = UserDefaults.standard.data(forKey: "lastOpenDocumentBookmark")
        XCTAssertNotNil(refreshed)
        XCTAssertNotEqual(refreshed, old, "a new bookmark replaced the stale one")
        _ = LastOpenDocument.takeHeldAccess(for: file)
    }

    func testClosingRemovesTheBookmark() {
        rememberAndWait()
        LastOpenDocument.forget()
        XCTAssertNil(UserDefaults.standard.data(forKey: "lastOpenDocumentBookmark"), "outside UI tests, closing removes it")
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
        // Closing removes the bookmark (outside UI-test launches, where the reopen hook needs it).
        XCTAssertNil(LastOpenDocument.url(), "closed: nothing remembered")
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

    /// A bookmark that will not resolve is not the same as a missing file. The path
    /// remembered with it reopens the document when that file is still there.
    func testABookmarkThatDoesNotResolveReopensTheFileFromItsPath() {
        rememberAndWait()
        LastOpenDocument.resolve = { _ in throw CocoaError(.fileReadUnknown) }
        XCTAssertEqual(LastOpenDocument.url()?.standardizedFileURL.path, file.standardizedFileURL.path)
    }

    func testABookmarkThatDoesNotResolveAndAMissingFileShowsTheBrowser() throws {
        rememberAndWait()
        try FileManager.default.removeItem(at: file)
        LastOpenDocument.resolve = { _ in throw CocoaError(.fileReadUnknown) }
        XCTAssertNil(LastOpenDocument.url())
    }
}
