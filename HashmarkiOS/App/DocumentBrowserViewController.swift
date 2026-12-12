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
    private var hasAppeared = false
    private var afterAppearing: [() -> Void] = []

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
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
        guard hasAppeared else {
            afterAppearing.append { [weak self] in self?.presentDocument(at: url, animated: animated, mode: mode, focusEditor: focusEditor) }
            return
        }
        let show = {
            let document = ReaderSplitViewController(document: MarkdownFileDocument(fileURL: url), mode: mode, focusEditor: focusEditor)
            document.modalPresentationStyle = .fullScreen
            self.present(document, animated: animated) {
                LastOpenDocument.note("presented", url)
            }
        }
        // A document already open is saved and closed first. If that fails, it stays open (and
        // says so), and the new one isn't opened.
        if let current = presentedViewController as? ReaderSplitViewController {
            current.reader.closeForAnotherDocument { [weak self] closed in
                LastOpenDocument.note("closing the open document for another: \(closed ? "closed" : "kept open")", url)
                guard closed, let self else { return }
                self.dismiss(animated: false, completion: show)
            }
        } else if presentedViewController != nil {
            dismiss(animated: false, completion: show)
        } else {
            show()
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
