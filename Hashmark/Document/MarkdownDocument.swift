import AppKit
import PDFKit
import HashmarkCore

final class MarkdownDocument: NSDocument {
    /// The document's markdown source. The window's text view is the live copy
    /// while editing; it pushes every change here.
    private(set) var text: String = ""
    /// The source, for tests.
    var textForTesting: String { text }
    /// Texts recently handed to NSDocument for saving (any thread); seeing one of
    /// them on disk means the change is our own save, not another app's.
    let writeLog = WriteLog()
    /// How the file is stored (encoding, byte-order mark): saving writes it back the same way.
    /// Read, saved, or taken from the file when another app changes it.
    var fileFormat = TextFileFormat.utf8
    /// Set while a save as UTF-8 is under way: `fileFormat` is UTF-8 for the write, and a disk
    /// event read in that window (the file still has its old encoding) must not set it back.
    var isConvertingToUTF8 = false
    /// The file was deleted from disk while open (not moved): the text is kept, the document
    /// counts as edited, and only an explicit Save recreates the file (never an autosave).
    var isDeletedFromDisk = false
    /// Tests: answer "save as UTF-8?" without a sheet.
    var conversionResolver: (() -> Bool)?
    enum CloseChoice { case save, dontSave, cancel }
    /// Tests: answer "save before closing?" (deleted file, or text its encoding can't hold) without a sheet.
    var closeResolver: (() -> CloseChoice)?

    override class var autosavesInPlace: Bool { true }
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { true }
    override func canAsynchronouslyWrite(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) -> Bool { true }

    var mainController: DocumentWindowController? {
        windowControllers.first as? DocumentWindowController
    }

    override func makeWindowControllers() {
        OpenTrace.mark("makeWindowControllers")
        addWindowController(WindowPool.take())
        // The open grant is held for as long as the document is open. Bookmarking (for Open Recent
        // and the next launch) waits until the window is up: it isn't part of opening.
        if let url = fileURL { SandboxAccess.rememberSoon(url) }
        OpenTrace.mark("window controller created")
    }

    /// Spotlight and Handoff, a moment after the preview has rendered. The work runs on
    /// DocumentSpotlight's background queue (efficiency cores), so it never competes with a
    /// document that is opening, and an unchanged file is indexed once per session.
    func publishActivity() {
        guard let url = fileURL else { return }
        let markdown = text
        DocumentSpotlight.queue.async { [weak self] in
            let title = DocumentIndex.title(of: markdown, fileName: url.lastPathComponent)
            DispatchQueue.main.async {
                guard let self, self.fileURL == url else { return }
                let activity = DocumentSpotlight.activity(for: url, title: title)
                self.windowControllers.first?.window?.userActivity = activity
                activity.becomeCurrent()
            }
            DocumentSpotlight.index(url: url, markdown: markdown, title: title)
        }
    }

    /// The render started when the file was read, for the window's first render (`takeEarlyRender`).
    private var earlyRender: StagedRender?

    /// The editor's indexes of the text as read, built in the background (see `takeEarlyIndexes`).
    private var earlyIndexes: EditorIndexes?

    /// The editor's code-block and line indexes of the text as read, if they're built by now
    /// and it's still the document's text; taken once.
    func takeEarlyIndexes() -> (CodeBlockIndex, LineIndex)? {
        defer { earlyIndexes = nil }
        return earlyIndexes?.ready
    }

    /// A large document's text, put into a text storage in the background (see `takeEarlyTextStorage`).
    private var earlyTextStorage: EarlyTextStorage?

    /// The editor's text storage holding the text as read, with the editor's base attributes,
    /// if it's built by now and it's still the document's text; taken once.
    func takeEarlyTextStorage() -> NSTextStorage? {
        defer { earlyTextStorage = nil }
        return earlyTextStorage?.ready
    }

    /// The render of the text as read, if it's still the document's text; taken once.
    func takeEarlyRender() -> StagedRender? {
        defer { earlyRender = nil }
        return earlyRender
    }

    /// Called by the editor; change counting is handled by the undo manager.
    func editorDidChangeText(_ newText: String) {
        text = newText
        earlyRender = nil
        earlyIndexes = nil
        earlyTextStorage = nil
    }

    /// Replaces the whole text programmatically (e.g. sample document).
    func setInitialText(_ newText: String) {
        text = newText
        earlyRender = nil
        earlyIndexes = nil
        earlyTextStorage = nil
        mainController?.documentTextWasReplaced()
    }

    var importedName: String?

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        guard mainController?.importProgress == nil, super.prepareSavePanel(savePanel) else { return false }
        if fileURL == nil, let importedName { savePanel.nameFieldStringValue = importedName }
        return true
    }

    // MARK: Reading & writing

    /// Saving keeps a file's own name: COMMIT_EDITMSG, README or notes.txt opened as Markdown
    /// stays as it is (NSDocument would add ".md", and git then couldn't find its message).
    override func fileNameExtension(forType typeName: String, saveOperation: NSDocument.SaveOperationType) -> String? {
        if let url = fileURL, saveOperation == .saveOperation || saveOperation == .autosaveInPlaceOperation {
            return url.pathExtension.isEmpty ? nil : url.pathExtension
        }
        return super.fileNameExtension(forType: typeName, saveOperation: saveOperation)
    }

    override func data(ofType typeName: String) throws -> Data {
        if Thread.isMainThread { mainController?.commitEditing() }
        let snapshot = text
        // Never lossy: `save(to:…)` asks before a conversion this would need.
        guard let data = fileFormat.encode(snapshot) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        writeLog.record(snapshot)
        return data
    }

    /// File ▸ Save restores the missing original directly, including extensionless files.
    override func save(_ sender: Any?) {
        mainController?.liveReload.reconcileMissingFile()
        guard isDeletedFromDisk, let url = fileURL, let type = fileType,
              !FileManager.default.fileExists(atPath: url.path) else { return super.save(sender) }
        save(to: url, ofType: type, for: .saveOperation) { error in
            if let error, (error as NSError) != CocoaError(.userCancelled) as NSError { self.presentError(error) }
        }
    }

    override func save(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
                       completionHandler: @escaping (Error?) -> Void) {
        if Thread.isMainThread { mainController?.commitEditing() }
        let autosave = saveOperation == .autosaveInPlaceOperation || saveOperation == .autosaveElsewhereOperation
            || saveOperation == .autosaveAsOperation
        var destination = url
        if Thread.isMainThread, url == fileURL, saveOperation == .saveOperation || saveOperation == .autosaveInPlaceOperation {
            mainController?.liveReload.reconcileMissingFile()
            destination = fileURL ?? url
        }
        // A file deleted from disk comes back only when someone saves it.
        if saveOperation == .autosaveInPlaceOperation, destination == fileURL,
           isDeletedFromDisk || !FileManager.default.fileExists(atPath: destination.path) {
            return completionHandler(CocoaError(.userCancelled))
        }
        let finish: (Error?) -> Void = { [weak self] error in
            if error == nil, let self, self.isDeletedFromDisk, saveOperation == .saveOperation || saveOperation == .saveAsOperation {
                self.isDeletedFromDisk = false
                self.mainController?.deletedStateChanged()
            }
            completionHandler(error)
        }
        if Thread.isMainThread, destination == fileURL { syncModificationDateIfUnchanged(at: destination) }
        // Save As writes somewhere new only after a panel grant: remember that place for the next
        // launch. A save in place (autosave included) changes nothing to remember.
        if destination.standardizedFileURL != fileURL?.standardizedFileURL { SandboxAccess.rememberSoon(destination) }
        if fileFormat.canEncode(text) { return super.save(to: destination, ofType: typeName, for: saveOperation, completionHandler: finish) }
        // The text has characters the file's encoding can't hold: never convert unasked.
        if autosave { return completionHandler(CocoaError(.userCancelled)) }
        askToConvertToUTF8 { convert in
            guard convert else { return completionHandler(CocoaError(.userCancelled)) }
            self.saveAsUTF8(to: destination, ofType: typeName, for: saveOperation, completionHandler: finish)
        }
    }

    /// Some writers advance mtime again after the watcher reads their last write. Only
    /// acknowledge that timestamp when the bytes still match the version already shown.
    private func syncModificationDateIfUnchanged(at url: URL) {
        guard let known = mainController?.liveReload.diskText,
              let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              date != fileModificationDate, let bytes = try? Data(contentsOf: url),
              fileFormat.encode(known) == bytes else { return }
        fileModificationDate = date
    }

    private func saveAsUTF8(to url: URL, ofType typeName: String, for operation: NSDocument.SaveOperationType,
                            completionHandler: @escaping (Error?) -> Void) {
        let originalFormat = fileFormat
        fileFormat = .utf8
        isConvertingToUTF8 = true
        super.save(to: url, ofType: typeName, for: operation) { error in
            self.isConvertingToUTF8 = false
            if error != nil || operation == .saveToOperation { self.fileFormat = originalFormat }
            completionHandler(error)
        }
    }

    /// Closing normally autosaves (autosave in place) without asking. Two states can't autosave, so
    /// closing asks instead, and nothing is lost unless someone chooses Don't Save: a file deleted
    /// from disk (autosave doesn't bring it back), and text its encoding can't hold (autosave never
    /// converts).
    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        if Thread.isMainThread { mainController?.commitEditing() }
        mainController?.liveReload.reconcileMissingFile()
        let unencodable = !fileFormat.canEncode(text)
        guard let url = fileURL, let typeName = fileType, isDeletedFromDisk || unencodable else {
            return super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
        }
        let reply: (Bool) -> Void = { shouldClose in
            guard let object = delegate as? NSObject, let selector = shouldCloseSelector else { return }
            typealias Callback = @convention(c) (NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
            unsafeBitCast(object.method(for: selector), to: Callback.self)(object, selector, self, shouldClose, contextInfo)
        }
        askBeforeClosing(unencodable: unencodable) { choice in
            switch choice {
            case .cancel: reply(false)
            case .dontSave: reply(true)
            case .save:
                let finish: (Error?) -> Void = { error in
                    if let error { self.presentError(error) }
                    reply(error == nil)
                }
                if unencodable {
                    self.saveAsUTF8(to: url, ofType: typeName, for: .saveOperation, completionHandler: finish)
                } else {
                    self.save(to: url, ofType: typeName, for: .saveOperation, completionHandler: finish)
                }
            }
        }
    }

    private func askBeforeClosing(unencodable: Bool, _ answer: @escaping (CloseChoice) -> Void) {
        if let closeResolver { return answer(closeResolver()) }
        guard let window = mainController?.window else { return answer(.cancel) }
        let name = displayName ?? L10n.text("This document")
        let alert = NSAlert()
        if isDeletedFromDisk {
            alert.messageText = L10n.format("“%@” was deleted from disk. Save it again before closing?", name)
            alert.informativeText = L10n.text("If you don’t save it, its text is lost.")
        } else {
            alert.messageText = L10n.format("“%@” can’t be saved as %@", name, fileFormat.name)
            alert.informativeText = L10n.text("It has characters that encoding can’t hold. Save it as Unicode (UTF-8) before closing? If you don’t, your changes are lost.")
        }
        alert.addButton(withTitle: unencodable ? L10n.text("Save as UTF-8") : L10n.text("Save"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.addButton(withTitle: L10n.text("Don’t Save"))
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn: answer(.save)
            case .alertThirdButtonReturn: answer(.dontSave)
            default: answer(.cancel)
            }
        }
    }

    /// Allow coordinated deletion to finish. The watcher verifies the actual outcome;
    /// the writer may replace the file or abandon deletion.
    override func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
    }

    /// Finder's Move to Trash is a coordinated move, and NSDocument would follow the file into the
    /// Trash: it counts as deleted instead (the document stays where the file was, to be saved there).
    override func presentedItemDidMove(to newURL: URL) {
        if Self.isInTrash(newURL) {
            DispatchQueue.main.async { self.mainController?.fileWasDeleted() }
            return
        }
        super.presentedItemDidMove(to: newURL)
    }

    static func isInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Asks (in a sheet) whether to save as UTF-8 a document its encoding can't hold.
    private func askToConvertToUTF8(_ answer: @escaping (Bool) -> Void) {
        if let conversionResolver { return answer(conversionResolver()) }
        guard let window = mainController?.window else { return answer(false) }
        let alert = NSAlert()
        alert.messageText = L10n.format("“%@” can’t be saved as %@", displayName ?? L10n.text("This document"), fileFormat.name)
        alert.informativeText = L10n.text("It has characters that encoding can’t hold. Save it as Unicode (UTF-8) instead? Nothing is saved until you choose.")
        alert.addButton(withTitle: L10n.text("Save as UTF-8"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }

    /// External changes are handled by the window's LiveReloadController (fast, keeps
    /// the cursor, asks about conflicts) instead of NSDocument's silent revert.
    override func presentedItemDidChange() {}

    /// Reads the file in one go. (NSDocument maps it into memory, and touching a freshly copied
    /// 10 MB file page by page took ~20 ms; one read takes ~4 ms.)
    override func read(from url: URL, ofType typeName: String) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            // A restored window or an Open Recent item without a fresh grant: the bookmark from the
            // last time this file was opened is what the sandbox accepts. Only then, not on every open.
            guard SandboxAccess.begin(url) else { throw error }
            data = try Data(contentsOf: url)
        }
        try read(from: data, ofType: typeName)
    }

    override func read(from data: Data, ofType typeName: String) throws {
        OpenTrace.mark("read")
        let t0 = CFAbsoluteTimeGetCurrent()
        let bytes = data.count
        let (decoded, format) = try TextDecoding.decodeFile(data, preferring: fileFormat)
        fileFormat = format
        OpenTrace.mark(String(format: "decoded (%.1f ms, %d bytes, main=%d)", (CFAbsoluteTimeGetCurrent() - t0) * 1000, bytes, Thread.isMainThread ? 1 : 0))
        text = decoded
        ScriptEngine.shared.prewarmInBackground(ifNeededFor: decoded)
        MermaidRenderer.prepareScript(ifNeededFor: decoded)
        // Opening (no window yet): start rendering now, while the window is built.
        if windowControllers.isEmpty {
            earlyRender = StagedRender(source: decoded, options: DocumentWindowController.previewRenderOptions)
            earlyIndexes = EditorIndexes(text: decoded)
            if bytes >= EarlyTextStorage.threshold { earlyTextStorage = EarlyTextStorage(text: decoded) }
        }
        if Thread.isMainThread {
            // Revert / external change: refresh the open window.
            mainController?.documentTextWasReplaced()
        }
    }

    static func decode(_ data: Data) throws -> String {
        try TextDecoding.decode(data)
    }

    // MARK: Printing

    /// For a large document, the PDF it prints from (made in parts, as Export as PDF makes it).
    private var printPDF: URL?

    override func printOperation(withSettings printSettings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation {
        guard let controller = mainController else { throw CocoaError(.featureUnsupported) }
        let info = printInfo.copy() as! NSPrintInfo
        info.dictionary().addEntries(from: printSettings)
        if let url = printPDF, let pdf = PDFDocument(url: url),
           let operation = pdf.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false) {
            operation.jobTitle = displayName
            // Thousands of pages take a while to spool: keep the window responsive meanwhile.
            operation.canSpawnSeparateThread = true
            return operation
        }
        let operation = controller.preview.makePrintOperation(printInfo: info)
        operation.jobTitle = displayName
        return operation
    }

    override func printDocument(_ sender: Any?) {
        preparePrint { [weak self] in
            self?.print(withSettings: [:], showPrintPanel: true, delegate: nil, didPrint: nil, contextInfo: nil)
        }
    }

    /// Gets what `printOperation(withSettings:)` prints ready, then calls `ready` (not if cancelled).
    /// A normal document: the preview, showing the latest text. A large one: WebKit takes
    /// minutes to print a very large page in one job (24 minutes for 10 MB), so it's first
    /// made into a PDF in parts, with progress in the status bar; the print panel follows.
    func preparePrint(_ ready: @escaping () -> Void) {
        guard let controller = mainController else { return ready() }
        if let old = printPDF { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
        printPDF = nil
        guard controller.printsFromPDF else {
            return controller.flushRender { controller.preview.whenMathFontsLoaded(ready) }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Hashmark-Print-\(UUID().uuidString)")
        let url = folder.appendingPathComponent(((displayName as NSString).deletingPathExtension) + ".pdf")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { presentError(error); return }
        controller.makePDF(to: url, message: L10n.format("Preparing “%@” for printing…", displayName)) { [weak self] ok in
            guard let self, ok else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            self.printPDF = url
            ready()
        }
    }

    override func close() {
        if let old = printPDF { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
        super.close()
        #if DEBUG || HASHMARK_DIRECT
        CLIServer.shared.documentDidClose(self) // `hashmark --wait` waiting on it
        #endif
    }
}

/// The editor's code-block and line indexes of a document's text, built in the background as
/// soon as the file is read, so a very large document's window doesn't wait for them.
final class EditorIndexes: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (CodeBlockIndex, LineIndex)?

    init(text: String) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let ns = text as NSString
            let built = (CodeBlockIndex(scanning: ns), LineIndex(scanning: ns))
            lock.withLock { value = built }
        }
    }

    /// The indexes, if they're built yet.
    var ready: (CodeBlockIndex, LineIndex)? { lock.withLock { value } }
}

/// A large document's text in a text storage, built in the background as soon as the file is
/// read: putting megabytes into the editor's own storage took the window ~3 ms per MB. The
/// window swaps this one in instead.
final class EarlyTextStorage: @unchecked Sendable {
    /// Smaller documents go straight into the editor (swapping a storage in has a fixed cost
    /// of ~15 ms, more than putting a few MB in directly).
    static let threshold = 4_000_000
    private let lock = NSLock()
    private var value: NSTextStorage?

    init(text: String) {
        // The editor's base attributes for the window's view mode (as `applyLiveStyling` sets them).
        let size = AppSettings.fontSize
        let font = ViewMode.stored == .live ? NSFont.systemFont(ofSize: size + 2) : NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: NSColor.textColor])
            lock.withLock { value = storage }
        }
    }

    var ready: NSTextStorage? { lock.withLock { value } }
}
