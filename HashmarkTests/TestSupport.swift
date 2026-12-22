import AppKit
import AVFoundation
import Network
import XCTest
@testable import Hashmark
@testable import HashmarkCore

extension XCTestCase {
    /// Performs `body` as one user event would: inside its own undo group.
    func asEvent(_ document: MarkdownDocument, _ body: () -> Void) {
        let undo = document.undoManager!
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        body()
        undo.endUndoGrouping()
    }

    /// Spins the run loop until `condition` is true or the timeout passes.
    /// The timeout is monotonic: the hosted runner's wall clock can step, and a wait
    /// measured with `Date` then ends early or runs long. A file-change callback can
    /// also land during the last event pass, so the condition is checked once more
    /// after that pass.
    @discardableResult
    func spin(until condition: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        while !condition() && ProcessInfo.processInfo.systemUptime - started < timeout {
            pumpEvents()
        }
        if !condition() { pumpEvents() }
        return condition()
    }

    func spin(for seconds: TimeInterval) {
        let started = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - started < seconds { pumpEvents() }
    }

    /// Runs one pass of the real AppKit event loop. AppKit closes undo groups
    /// (and so updates the document's edited state) at the end of each event,
    /// exactly as it does for user input.
    /// `nextEvent` is not asked to wait: its deadline is a `Date`, and a wall-clock
    /// step can leave that call blocked long past the timeout. The run-loop pass
    /// afterwards is what delivers file-watcher callbacks.
    private func pumpEvents() {
        let marker = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                        timestamp: 0, windowNumber: 0, context: nil,
                                        subtype: 0, data1: 0, data2: 0)!
        NSApp.postEvent(marker, atStart: false)
        if let event = NSApp.nextEvent(matching: .any, until: Date(),
                                       inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }

    func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mdr-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

/// Hosts a PreviewController in a real (off-screen) window.
final class PreviewHarness {
    let preview: PreviewController
    let window: NSWindow

    init(allowRemoteImages: Bool = false, directory: URL? = nil) {
        preview = PreviewController(allowRemoteImages: allowRemoteImages)
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 800, height: 900),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = preview.webView
        window.orderFront(nil)
        preview.linkActionHandler = { _ in }
        preview.documentDirectory = directory
    }

    deinit { window.orderOut(nil) }

    func load(_ html: String, raw: Bool = false, in test: XCTestCase) {
        var done = false
        if raw {
            preview._unsafeSetRawHTMLForTesting(html) { done = true }
        } else {
            preview.setHTML(html)
            preview.whenContentIsCurrent { done = true }
        }
        XCTAssertTrue(test.spin(until: { done }, timeout: 15), "preview never became ready")
    }

    func eval(_ script: String, in test: XCTestCase) -> Any? {
        var result: Result<Any, Error>?
        preview.evaluateInBridgeWorld(script) { result = $0 }
        test.spin(until: { result != nil })
        switch result {
        case .success(let value): return value
        case .failure(let error): XCTFail("JS error: \(error)"); return nil
        case nil: XCTFail("JS timed out"); return nil
        }
    }
}

// MARK: Files on disk

extension XCTestCase {
    /// Writes `bytes` to a new file and opens it in a window; closed (unsaved) at teardown.
    func openFile(_ bytes: Data, name: String = "Doc.md", in dir: URL? = nil) throws -> (MarkdownDocument, DocumentWindowController, URL) {
        let folder = try dir ?? makeTempDirectory()
        let url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
        let document = try MarkdownDocument(contentsOf: url, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        document.showWindows()
        addTeardownBlock {
            document.updateChangeCount(.changeCleared)
            document.close()
        }
        return (document, try XCTUnwrap(document.mainController), url)
    }

    /// Saves through NSDocument as File ▸ Save (or an autosave) would; the error, if any.
    func saveDocument(_ document: MarkdownDocument, _ operation: NSDocument.SaveOperationType = .saveOperation) -> Error? {
        var result: Error??
        document.save(to: document.fileURL!, ofType: "net.daringfireball.markdown", for: operation) { result = .some($0) }
        XCTAssertTrue(spin(until: { result != nil }, timeout: 10))
        return result ?? nil
    }

    /// Types `text` at the end, as a keystroke would (one undo group, so the document is edited).
    func typeAtEnd(_ text: String, in controller: DocumentWindowController) {
        let view = controller.textView
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        asEvent(controller.markdownDocument!) { view.insertText(text, replacementRange: view.selectedRange()) }
        XCTAssertTrue(spin(until: { controller.markdownDocument!.isDocumentEdited }, timeout: 3))
    }

    /// Asks the document whether it can close (the window's close button, or quitting); its answer.
    func canClose(_ document: MarkdownDocument) -> Bool? {
        let probe = CloseProbe()
        document.canClose(withDelegate: probe, shouldClose: #selector(CloseProbe.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        _ = spin(until: { probe.answer != nil }, timeout: 10)
        return probe.answer
    }
}

/// Receives NSDocument's "should close" callback.
final class CloseProbe: NSObject {
    var answer: Bool?
    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        answer = shouldClose
    }
}
