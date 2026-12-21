import UIKit
import UniformTypeIdentifiers

/// The first screen: Markdown files in Files, iCloud Drive and other providers, and a button
/// that makes a new one.
final class DocumentBrowserViewController: UIDocumentBrowserViewController, UIDocumentBrowserViewControllerDelegate {
    static let markdownType = UTType("net.daringfireball.markdown") ?? UTType(importedAs: "net.daringfireball.markdown")

    init() {
        super.init(forOpening: [Self.markdownType])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Set once the browser is on screen. A document presented before that (a cold launch that
    /// opens one, a UI-test launch) would be presented over a browser whose Files view is still
    /// being set up: it is dropped, or the Files view fails ("Something went wrong while
    /// displaying documents"). Those wait here until the browser has appeared.
    /// `viewDidAppear` is not proof that Files has drawn: a presentation can still be dropped
    /// after it. The reader is then presented again once the browser is laid out in a window
    /// and the reader's view is still not on screen.
    private var hasAppeared = false
    private var afterAppearing: [() -> Void] = []
    /// The document `present` was asked to show, until its view is in a window.
    private var documentAwaitingScreen: ReaderSplitViewController?
    private var awaitingPresentation: (url: URL, animated: Bool)?
    /// The reader on screen, if any. A full-screen presentation takes this browser's view
    /// out of the window, so the next open cannot wait for `view.window`.
    private var openReader: ReaderSplitViewController?
    /// `present` has been called and its completion has not run. UIDocumentBrowser can
    /// defer that presentation without setting `presentedViewController` yet; treating
    /// that gap as a drop presents the same reader again.
    private var presentationOutstanding = false
    /// This awaiting document has already been presented again after a drop.
    private var recoveredPresentation = false
    /// The browser's content was not on screen when `present` was called. If that content
    /// later appears and the reader still is not presented, the presentation was dropped.
    private var presentedBeforeContentWasOnScreen = false
    /// The next document, once the reader being replaced has finished presenting.
    /// Dismissing during that presentation can be dropped, and the next document never shows.
    private var showAfterPresentation: (() -> Void)?
    #if DEBUG
    /// Tests: skip the next `present`, as UIKit does when it drops a presentation.
    var dropNextPresentationForTesting = false
    #endif

    /// Ready to present: appeared, in a window, laid out, and the browser's content is on
    /// screen when that content is a child controller. `viewDidAppear` can run before Files
    /// has drawn, and a presentation then can be dropped with no completion.
    private var isReadyToPresent: Bool {
        hasAppeared && view.window != nil && view.bounds.width > 0 && view.bounds.height > 0
            && (children.isEmpty || browserContentIsOnScreen)
    }

    /// A first presentation waits until the browser is ready. Opening another document
    /// while a reader is up does not: that reader has to be closed either way.
    private var canPresentDocument: Bool {
        openReader != nil || presentedViewController != nil || isReadyToPresent
    }

    /// The browser's own content is on screen. `viewDidAppear` can run before that.
    private var browserContentIsOnScreen: Bool {
        children.contains { child in
            guard let childView = child.viewIfLoaded else { return false }
            return childView.window != nil && childView.bounds.width > 0 && childView.bounds.height > 0
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        if documentAwaitingScreen == nil, presentedViewController == nil,
           openReader?.viewIfLoaded?.window == nil {
            openReader = nil
        }
        flushWaitingPresentations()
        recoverDroppedPresentation()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Presenting during layout is unreliable. The next turn is after this pass, and
        // isReadyToPresent still requires the browser to be in a window with nonzero bounds.
        DispatchQueue.main.async { [weak self] in
            self?.flushWaitingPresentations()
            self?.recoverDroppedPresentation()
        }
    }

    private func flushWaitingPresentations() {
        guard canPresentDocument, !afterAppearing.isEmpty else { return }
        let waiting = afterAppearing
        afterAppearing = []
        waiting.forEach { $0() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        #if DEBUG
        if TestHooks.opensSecondDocumentMarker != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(openSecondDocumentForTest),
                                                   name: TestHooks.openSecondDocument, object: nil)
        }
        #endif
        allowsDocumentCreation = true
        allowsPickingMultipleItems = false
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, didPickDocumentsAt documentURLs: [URL]) {
        if let url = documentURLs.first { presentDocument(at: url) }
    }

    /// A new document: an empty "Untitled.md", moved by the browser to the folder it's showing
    /// (the browser numbers the name if that one is taken). It opens in the editor.
    func documentBrowser(_ controller: UIDocumentBrowserViewController,
                         didRequestDocumentCreationWithHandler importHandler: @escaping (URL?, UIDocumentBrowserViewController.ImportMode) -> Void) {
        do {
            importHandler(try Self.makeBlankDocument(), .move)
        } catch {
            importHandler(nil, .none)
        }
    }

    static func makeBlankDocument() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("New-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(L10n.text("Untitled")).appendingPathExtension("md")
        try Data().write(to: url)
        return url
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, didImportDocumentAt sourceURL: URL, toDestinationURL destinationURL: URL) {
        try? FileManager.default.removeItem(at: sourceURL.deletingLastPathComponent())
        // The browser's final location for the new document: remembered, so it can be reopened.
        LastOpenDocument.remember(destinationURL)
        presentDocument(at: destinationURL, mode: .edit, focusEditor: true)
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, failedToImportDocumentAt documentURL: URL, error: Error?) {
        try? FileManager.default.removeItem(at: documentURL.deletingLastPathComponent())
        showOpenError(error)
    }

    /// Opens `url`, closing any document already open: in the preview (a reader) unless `mode` says otherwise.
    func presentDocument(at url: URL, animated: Bool = true, mode: DocumentMode = .preview, focusEditor: Bool = false) {
        LastOpenDocument.note("presentDocument, exists: \(FileManager.default.fileExists(atPath: url.path)), browser on screen: \(hasAppeared)", url)
        guard canPresentDocument else {
            afterAppearing.append { [weak self] in self?.presentDocument(at: url, animated: animated, mode: mode, focusEditor: focusEditor) }
            return
        }
        let show = {
            let document = ReaderSplitViewController(document: MarkdownFileDocument(fileURL: url), mode: mode, focusEditor: focusEditor)
            document.modalPresentationStyle = .fullScreen
            self.documentAwaitingScreen = document
            self.awaitingPresentation = (url, animated)
            self.recoveredPresentation = false
            self.showDocument(document, animated: animated, url: url)
        }
        // A document already open is saved and closed first. If that fails, it stays open (and
        // says so), and the new one isn't opened.
        if let current = (presentedViewController as? ReaderSplitViewController) ?? openReader {
            current.reader.closeForAnotherDocument { [weak self] closed in
                LastOpenDocument.note("closing the open document for another: \(closed ? "closed" : "kept open")", url)
                guard closed, let self else { return }
                self.openReader = nil
                self.dismissReplacedDocument(then: show)
            }
        } else if presentedViewController != nil {
            dismiss(animated: false, completion: show)
        } else {
            show()
        }
    }

    /// Dismiss the reader that was just closed, then show the next document. If that
    /// reader is still being presented, the dismiss waits for the presentation to finish.
    private func dismissReplacedDocument(then show: @escaping () -> Void) {
        if presentedViewController?.isBeingPresented == true {
            showAfterPresentation = show
            return
        }
        if presentedViewController != nil {
            dismiss(animated: false, completion: show)
        } else {
            show()
        }
    }

    private func showDocument(_ document: ReaderSplitViewController, animated: Bool, url: URL) {
        openReader = document
        #if DEBUG
        if dropNextPresentationForTesting {
            dropNextPresentationForTesting = false
            presentationOutstanding = false
            LastOpenDocument.note("presentation dropped", url)
            recoverDroppedPresentation()
            return
        }
        #endif
        presentationOutstanding = true
        presentedBeforeContentWasOnScreen = !browserContentIsOnScreen
        present(document, animated: animated) { [weak self] in
            self?.finishPresentation(of: document, url: url)
        }
    }

    private func finishPresentation(of document: ReaderSplitViewController, url: URL) {
        presentationOutstanding = false
        LastOpenDocument.note("presented", url)
        if let show = showAfterPresentation {
            showAfterPresentation = nil
            documentAwaitingScreen = nil
            awaitingPresentation = nil
            recoveredPresentation = false
            dismissReplacedDocument(then: show)
            return
        }
        if document.viewIfLoaded?.window != nil {
            documentAwaitingScreen = nil
            awaitingPresentation = nil
            recoveredPresentation = false
        } else {
            recoverDroppedPresentation()
        }
    }

    /// If `present` was dropped, the reader is not on screen. Present it again once.
    /// A presentation whose completion has not run is left alone.
    private func recoverDroppedPresentation() {
        guard let document = documentAwaitingScreen, let awaiting = awaitingPresentation else { return }
        if document.viewIfLoaded?.window != nil {
            documentAwaitingScreen = nil
            awaitingPresentation = nil
            presentationOutstanding = false
            recoveredPresentation = false
            return
        }
        if presentedViewController === document || document.isBeingPresented { return }
        if presentationOutstanding {
            // Completion has not run. UIDocumentBrowser can defer a presentation, so a
            // reader that is merely not on screen yet is left alone. If present ran before
            // the browser's content was on screen, and that content is now on screen with
            // nothing presented, the presentation was dropped and its completion will not run.
            guard presentedBeforeContentWasOnScreen, browserContentIsOnScreen,
                  presentedViewController == nil else { return }
            presentationOutstanding = false
        }
        guard isReadyToPresent, presentedViewController == nil, !recoveredPresentation else { return }
        recoveredPresentation = true
        presentationOutstanding = true
        LastOpenDocument.note("presenting again: the reader was not on screen", awaiting.url)
        present(document, animated: false) { [weak self] in
            self?.finishPresentation(of: document, url: awaiting.url)
        }
    }

    #if DEBUG
    /// UI tests only (TestHooks.opensSecondDocumentMarker): opens a second document over the one
    /// being edited, as Files' "Open in Hashmark" does.
    @objc func openSecondDocumentForTest() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Second.md")
        try? Data("# Second document\n\nOpened over the first.\n".utf8).write(to: url)
        presentDocument(at: url, mode: .edit)
    }
    #endif

    func showOpenError(_ error: Error?) {
        let alert = UIAlertController(title: L10n.text("The document couldn’t be opened."),
                                      message: error?.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.text("OK"), style: .default))
        (presentedViewController ?? self).present(alert, animated: true)
    }
}
