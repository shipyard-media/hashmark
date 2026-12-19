import HashmarkCore
import UIKit

/// A Markdown file, opened in place (Files, iCloud Drive, On My iPad, other providers) and saved
/// back to it. Reads any encoding the Mac app reads (UTF-8 with or without a BOM, UTF-16,
/// Latin-1…) and writes the file back the same way, as the Mac app does.
///
/// UIDocument does the file work: reads and writes are coordinated (NSFileCoordinator), saves are
/// atomic, edits are saved automatically a few seconds after they're made (and when the app goes
/// to the background or the document closes), and a change made elsewhere (another app, another
/// device) is read back in.
final class MarkdownFileDocument: UIDocument {
    /// The text as last read or saved. While the editor is open, its text is the current one
    /// (`currentText`); this is brought up to date each time the document saves.
    private(set) var text = ""
    /// How the file is stored (encoding, byte-order mark): saving writes it back the same way.
    private(set) var fileFormat = TextFileFormat.utf8
    /// The editor's text, read when the document saves (so a keystroke doesn't copy the text).
    var currentText: (() -> String)?
    /// The file was read again after it changed elsewhere, and the editor should show its new text
    /// (called on the main queue). Not called when the editor's own unsaved edits were kept.
    var didReload: (() -> Void)?
    /// The text the file holds, as far as this document knows: as last read, or last saved.
    private(set) var savedText = ""
    /// The text being written by a save in progress (it becomes `savedText` if the save succeeds).
    private var writingText: String?
    private var hasLoaded = false
    private var accessingSecurityScope = false

    /// The text has characters the file's encoding can't hold: saving fails until the user agrees
    /// to save it as UTF-8 (`convertToUTF8()`). Never converted unasked, as on the Mac.
    var cannotEncodeText: Bool {
        !fileFormat.canEncode(currentText?() ?? text)
    }

    func convertToUTF8() {
        fileFormat = .utf8
    }

    /// Replaces the text (tests, and documents the editor isn't showing).
    func setText(_ newText: String) {
        text = newText
        updateChangeCount(.done)
    }

    // MARK: Security scope

    /// A document picked in the browser (or sent from Files) is outside the app's container: the
    /// URL is security-scoped. Access is held from opening until the document has closed (a
    /// restore at launch hands over the access it started: LastOpenDocument).
    override func open(completionHandler: ((Bool) -> Void)? = nil) {
        if !accessingSecurityScope {
            accessingSecurityScope = LastOpenDocument.takeHeldAccess(for: fileURL) || fileURL.startAccessingSecurityScopedResource()
        }
        super.open { [weak self] success in
            if !success { self?.stopAccessing() }
            completionHandler?(success)
        }
    }

    /// Closing saves first. If that fails, UIDocument has closed all the same: the document is
    /// opened again (with its access still held, and the editor's edits kept over the file's text,
    /// as in load) before the caller hears of it, so it stays open, editable and autosaving.
    /// Access stops only once a close has succeeded.
    override func close(completionHandler: ((Bool) -> Void)? = nil) {
        super.close { [weak self] success in
            guard let self else { return completionHandler?(success) ?? () }
            if success {
                self.stopAccessing()
                completionHandler?(true)
            } else {
                self.reopenAfterFailedClose { completionHandler?(false) }
            }
        }
    }

    private func reopenAfterFailedClose(_ done: @escaping () -> Void) {
        guard documentState.contains(.closed) else { return done() }
        super.open { [weak self] _ in
            self?.markKeptEditorTextChanged()
            done()
        }
    }

    private func stopAccessing() {
        if accessingSecurityScope { fileURL.stopAccessingSecurityScopedResource() }
        accessingSecurityScope = false
    }

    deinit {
        if accessingSecurityScope { fileURL.stopAccessingSecurityScopedResource() }
    }

    // MARK: Reading and writing

    override func load(fromContents contents: Any, ofType typeName: String?) throws {
        guard let data = contents as? Data else { throw CocoaError(.fileReadCorruptFile) }
        // A reload keeps a legacy encoding the bytes can't settle (plain ASCII is valid in all).
        let decoded = try TextDecoding.decodeFile(data, preferring: hasLoaded ? fileFormat : nil)
        let isReload = hasLoaded
        hasLoaded = true
        fileFormat = decoded.format
        // The editor has edits the file doesn't (typed since the last save, perhaps while this
        // change arrived): they're never overwritten. They're kept, and saved over the change, as
        // the newest edit of the two.
        if isReload, let editorText = currentText?(), editorText != savedText {
            savedText = decoded.text
            text = editorText
            // Marked changed once the revert (or the reopen after a failed close) that read this
            // has finished: a revert marks the document unchanged as it ends.
            keptEditorText = true
            return
        }
        text = decoded.text
        savedText = decoded.text
        if isReload { didReload?() }
    }

    override func revert(toContentsOf url: URL, completionHandler: ((Bool) -> Void)? = nil) {
        super.revert(toContentsOf: url) { [weak self] success in
            self?.markKeptEditorTextChanged()
            completionHandler?(success)
        }
    }

    /// The editor's edits were kept over a change read from the file: they're still to be saved.
    private var keptEditorText = false

    private func markKeptEditorTextChanged() {
        guard keptEditorText else { return }
        keptEditorText = false
        updateChangeCount(.done)
    }

    /// Whether `editorText` is what the file holds: then there's nothing to save (an edit undone).
    func matchesSavedText(_ editorText: NSString) -> Bool {
        editorText.length == (savedText as NSString).length && editorText as String == savedText
    }

    override func save(to url: URL, for saveOperation: UIDocument.SaveOperation, completionHandler: ((Bool) -> Void)? = nil) {
        super.save(to: url, for: saveOperation) { [weak self] success in
            if let self {
                if success, let written = self.writingText { self.savedText = written }
                self.writingText = nil
            }
            completionHandler?(success)
        }
    }

    #if DEBUG
    /// UI tests only (HASHMARK_UITEST_NO_AUTOSAVE=1): see TestHooks.noAutosave.
    override func autosave(completionHandler: ((Bool) -> Void)? = nil) {
        if TestHooks.noAutosave { completionHandler?(true); return }
        super.autosave(completionHandler: completionHandler)
    }
    #endif

    override func contents(forType typeName: String) throws -> Any {
        if TestHooks.savesFail { throw CocoaError(.fileWriteNoPermission) } // UI tests only
        if let currentText { text = currentText() }
        // Never lossy: the user is asked before the file is converted to UTF-8.
        guard let data = fileFormat.encode(text) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        writingText = text
        return data
    }

    // MARK: Conflicts

    /// Two devices changed the file before iCloud could bring them together. The most recently
    /// changed version wins (as in Apple's document samples), or this one when `keepingCurrent`
    /// (it has edits not saved yet, newer than any). The other versions are marked resolved but
    /// not removed: they stay in the file's version history rather than being thrown away.
    /// Returns true when another version replaced this one (the document then reverts to it).
    /// The versions are looked at and the file replaced off the main thread (file coordination can
    /// wait on other processes); completion is called on the main queue.
    func resolveConflicts(keepingCurrent: Bool = false, completion: @escaping (Bool) -> Void) {
        let fileURL = fileURL
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var replaced = false
            defer { DispatchQueue.main.async { completion(replaced) } }
            guard let self, let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: fileURL), !conflicts.isEmpty else { return }
            let current = NSFileVersion.currentVersionOfItem(at: fileURL)
            let newest = conflicts.max { ($0.modificationDate ?? .distantPast) < ($1.modificationDate ?? .distantPast) }
            if !keepingCurrent, let newest, (newest.modificationDate ?? .distantPast) > (current?.modificationDate ?? .distantPast) {
                var error: NSError?
                NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: fileURL, options: .forReplacing, error: &error) { url in
                    replaced = (try? newest.replaceItem(at: url, options: [])) != nil
                }
            }
            for version in conflicts { version.isResolved = true }
        }
    }
}
