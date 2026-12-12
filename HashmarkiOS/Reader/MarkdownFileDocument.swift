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
    /// URL is security-scoped. Access is held from opening until the document has closed.
    override func open(completionHandler: ((Bool) -> Void)? = nil) {
        if !accessingSecurityScope { accessingSecurityScope = fileURL.startAccessingSecurityScopedResource() }
        super.open { [weak self] success in
            if !success { self?.stopAccessing() }
            completionHandler?(success)
        }
    }

    override func close(completionHandler: ((Bool) -> Void)? = nil) {
        super.close { [weak self] success in
            self?.stopAccessing()
            completionHandler?(success)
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
            // Marked changed once the revert that read this has finished (it marks the document
            // unchanged as it ends).
            keptEditorText = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.markKeptEditorTextChanged() }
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

    override func contents(forType typeName: String) throws -> Any {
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
    @discardableResult
    func resolveConflicts(keepingCurrent: Bool = false) -> Bool {
        guard let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: fileURL), !conflicts.isEmpty else { return false }
        let current = NSFileVersion.currentVersionOfItem(at: fileURL)
        let newest = conflicts.max { ($0.modificationDate ?? .distantPast) < ($1.modificationDate ?? .distantPast) }
        var replaced = false
        if !keepingCurrent, let newest, (newest.modificationDate ?? .distantPast) > (current?.modificationDate ?? .distantPast) {
            var error: NSError?
            NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: fileURL, options: .forReplacing, error: &error) { url in
                replaced = (try? newest.replaceItem(at: url, options: [])) != nil
            }
        }
        for version in conflicts { version.isResolved = true }
        return replaced
    }
}
