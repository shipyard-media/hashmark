import AppKit
import HashmarkCore

/// Reloads a document when another program changes its file: an editor (vim, VS Code),
/// git, or an AI agent appending to it.
///
/// - Only the changed span of text is replaced, so the cursor, selection and the
///   text at the top of the view stay where they were.
/// - The changed lines get a soft highlight that fades over ~1.5 s, in the editor
///   and in the preview (none with Reduce Motion).
/// - Unsaved local edits are never overwritten silently: you choose, in a sheet,
///   between keeping your version and taking the one on disk (undoable).
final class LiveReloadController {
    enum Choice { case keepMine, useDisk }

    struct Event {
        /// When the file change was applied to the editor (seconds since 1970).
        let appliedAt: TimeInterval
        let changedLines: ClosedRange<Int>
        let kind: Kind
        enum Kind: String { case reload, conflictKept, conflictReloaded }
    }

    private weak var controller: DocumentWindowController?
    private var watcher: FileWatcher?
    /// The text we know is on disk (what was read, saved or reloaded last).
    private(set) var diskText: String?
    private var conflictSheetOpen = false
    private var pendingConflictText: String?
    private var highlightTimer: Timer?

    /// Tests/self-test: answer conflicts without a sheet.
    var conflictResolver: ((_ diskText: String) -> Choice)?
    /// Tests/self-test: override the system Reduce Motion setting.
    var reduceMotionOverride: Bool?
    /// Called after every applied external change (and logged with HASHMARK_TRACE_OPEN=1).
    var onEvent: ((Event) -> Void)?

    static let highlightDuration: TimeInterval = 1.5

    init(controller: DocumentWindowController) {
        self.controller = controller
    }

    var reduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: Watching

    func watch(_ url: URL?) {
        guard url?.standardizedFileURL != watcher?.url else { return }
        stop()
        watcher = url.map { url in
            FileWatcher(url: url, onMissing: { [weak self] in self?.fileGone() }) { [weak self] in self?.fileChanged() }
        }
    }

    func stop() {
        goneCheck?.cancel()
        goneCheck = nil
        emptyFileCheck?.cancel()
        emptyFileCheck = nil
        unreadableRetry?.cancel()
        unreadableRetry = nil
        unreadableAttempts = 0
        watcher?.stop()
        watcher = nil
    }

    /// The document was (re)read from disk.
    func documentWasRead(_ text: String) {
        diskText = text
    }


    // MARK: Changes

    /// Set while waiting to see whether a suddenly-empty file is being rewritten.
    private var emptyFileCheck: DispatchWorkItem?
    static let emptyFileGrace: TimeInterval = 0.12
    /// A rewrite can notify before the new bytes are readable (a truncated UTF-16
    /// write fails to decode). The watcher may not fire again, so the read is retried.
    private var unreadableRetry: DispatchWorkItem?
    private(set) var unreadableAttempts = 0
    static let unreadableRetryDelay: TimeInterval = 0.05
    static let unreadableRetryLimit = 8

    /// Allow atomic saves and delete-then-recreate writers to finish before showing "deleted".
    static let goneGrace: TimeInterval = 0.5
    private var goneCheck: DispatchWorkItem?

    private func fileGone() {
        emptyFileCheck?.cancel()
        emptyFileCheck = nil
        unreadableRetry?.cancel()
        unreadableRetry = nil
        unreadableAttempts = 0
        guard goneCheck == nil, let url = watcher?.url else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.watcher?.url == url else { return }
            self.goneCheck = nil
            if FileManager.default.fileExists(atPath: url.path) { return self.fileChanged() }
            self.reconcileMissingFile()
        }
        goneCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.goneGrace, execute: check)
    }

    /// Also used when Save or Close arrives before the grace period expires.
    func reconcileMissingFile() {
        guard let controller, let url = controller.markdownDocument?.fileURL,
              watcher?.url == url.standardizedFileURL, !FileManager.default.fileExists(atPath: url.path) else { return }
        if let moved = watcher?.movedURL, !MarkdownDocument.isInTrash(moved) {
            controller.fileWasMoved(to: moved)
            // The writer may already have edited the file at its new path.
            fileChanged()
        } else {
            controller.fileWasDeleted()
        }
    }

    func fileChanged(isRetry: Bool = false) {
        if !isRetry {
            unreadableRetry?.cancel()
            unreadableRetry = nil
            unreadableAttempts = 0
        }
        guard let controller, let document = controller.markdownDocument, !document.isConvertingToUTF8,
              let url = document.fileURL else { return }
        // A missing file is the watcher's onMissing path, not a rewrite to retry. Check before
        // canceling goneCheck so a pending retry tick cannot drop a deletion.
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        goneCheck?.cancel()
        goneCheck = nil
        guard let data = try? Data(contentsOf: url),
              let (disk, format) = try? TextDecoding.decodeFile(data, preferring: document.fileFormat) else {
            // The file is there but this read caught a rewrite in progress. Try again:
            // the writer may not send another event once the bytes are complete.
            scheduleUnreadableRetry()
            return
        }
        unreadableRetry?.cancel()
        unreadableRetry = nil
        unreadableAttempts = 0
        if document.isDeletedFromDisk { controller.fileCameBack(with: disk) }
        document.fileFormat = format
        emptyFileCheck?.cancel()
        emptyFileCheck = nil
        if disk == diskText { return }
        if disk.isEmpty, !(diskText ?? "").isEmpty {
            // Tools that recreate a file create it empty, then write it. Don't flash an empty
            // document: wait a moment for the real contents (another event usually arrives first).
            let check = DispatchWorkItem { [weak self] in
                guard let self, self.emptyFileCheck != nil else { return }
                self.emptyFileCheck = nil
                self.applyChange(disk, document: document, controller: controller)
            }
            emptyFileCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.emptyFileGrace, execute: check)
            return
        }
        applyChange(disk, document: document, controller: controller)
    }

    private func scheduleUnreadableRetry() {
        guard unreadableAttempts < Self.unreadableRetryLimit else { return }
        unreadableAttempts += 1
        unreadableRetry?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.unreadableRetry = nil
            self?.fileChanged(isRetry: true)
        }
        unreadableRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.unreadableRetryDelay, execute: item)
    }

    private func applyChange(_ disk: String, document: MarkdownDocument, controller: DocumentWindowController) {
        if disk == diskText { return }
        if document.writeLog.contains(disk) {
            // Our own save (or autosave) landing on disk.
            diskText = disk
            syncModificationDate(document)
            return
        }
        let local = controller.textView.string
        if disk == local {
            diskText = disk
            syncModificationDate(document)
            return
        }
        let hasLocalEdits = document.isDocumentEdited || (diskText.map { $0 != local } ?? false)
        if hasLocalEdits {
            resolveConflict(disk)
        } else {
            apply(disk, kind: .reload)
        }
    }

    private func resolveConflict(_ disk: String) {
        if let conflictResolver {
            decide(conflictResolver(disk), disk: disk)
            return
        }
        pendingConflictText = disk
        guard !conflictSheetOpen, let window = controller?.window, let document = controller?.markdownDocument else { return }
        conflictSheetOpen = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.format("“%@” was changed by another app", document.displayName ?? L10n.text("This document"))
        alert.informativeText = L10n.text("You have unsaved changes here. Keep your version, or use the version on disk? (Using the version on disk can be undone.)")
        alert.addButton(withTitle: L10n.text("Keep My Changes"))
        alert.addButton(withTitle: L10n.text("Use Version on Disk"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.conflictSheetOpen = false
            // The newest version on disk, in case it changed again while the sheet was open.
            let latest = self.pendingConflictText ?? disk
            self.pendingConflictText = nil
            self.decide(response == .alertSecondButtonReturn ? .useDisk : .keepMine, disk: latest)
        }
    }

    private func decide(_ choice: Choice, disk: String) {
        guard let controller, let document = controller.markdownDocument else { return }
        switch choice {
        case .keepMine:
            // Our version wins: the next save overwrites the file without NSDocument
            // complaining that it was changed by another application.
            diskText = disk
            syncModificationDate(document)
            emit(.conflictKept, lines: 1...1)
        case .useDisk:
            apply(disk, kind: .conflictReloaded)
        }
    }

    /// Replaces only the span that differs, keeping selection and scroll position.
    private func apply(_ disk: String, kind: Event.Kind) {
        guard let controller, let document = controller.markdownDocument,
              let storage = controller.textView.textStorage else { return }
        let textView = controller.textView
        // An immutable copy: `textView.string` bridges to the text view's live, mutable buffer.
        let old = NSString(string: textView.string)
        let new = NSString(string: disk)
        let (prefix, suffix) = Self.commonAffixes(old, new)
        let oldChange = NSRange(location: prefix, length: old.length - prefix - suffix)
        let newChange = NSRange(location: prefix, length: new.length - prefix - suffix)
        let replacement = new.substring(with: newChange)
        let delta = newChange.length - oldChange.length
        // Everything about the old text is computed before it is edited.
        let lineShift = (after: TaskListEditor.lineNumber(atUTF16Offset: min(NSMaxRange(oldChange), old.length), in: old),
                         delta: Self.lineBreaks(in: replacement) - Self.lineBreaks(in: old.substring(with: oldChange)))

        let anchor = controller.topVisibleAnchor()
        let selections = textView.selectedRanges.map(\.rangeValue)

        if kind == .conflictReloaded {
            // Undoable: Undo brings your unsaved edits back.
            textView.replace(oldChange, with: replacement, actionName: L10n.text("Use Version on Disk"))
        } else {
            controller.applyingExternalChange {
                storage.beginEditing()
                storage.replaceCharacters(in: oldChange, with: replacement)
                storage.endEditing()
            }
            // Old undo steps refer to text that no longer exists.
            document.undoManager?.removeAllActions()
        }

        func map(_ location: Int) -> Int {
            if location <= prefix { return location }
            if location >= NSMaxRange(oldChange) { return location + delta }
            return NSMaxRange(newChange) // inside the changed span: its end
        }
        textView.setSelectedRanges(selections.map { range in
            let start = map(range.location), end = map(NSMaxRange(range))
            return NSValue(range: NSRange(location: start, length: max(0, end - start)))
        }, affinity: .downstream, stillSelecting: false)
        if let anchor { controller.restoreTopVisibleAnchor(anchor, map: map) }

        diskText = disk
        document.editorDidChangeText(disk)
        if kind == .conflictReloaded {
            // The undoable replace counts as an edit when its undo group closes (at the end of
            // this event); mark the document clean after that, so it matches the file on disk.
            DispatchQueue.main.async { [weak document] in
                guard let document, document.mainController?.textView.string == disk else { return }
                document.updateChangeCount(.changeCleared)
            }
        } else {
            document.updateChangeCount(.changeCleared)
        }
        syncModificationDate(document)

        let lines = Self.lineRange(of: newChange, in: new)
        highlightEditor(newChange.length > 0 ? newChange : (new as NSString).lineRange(for: NSRange(location: min(prefix, new.length), length: 0)))
        controller.externalChangeApplied(flashLines: reduceMotion ? nil : lines, lineShift: lineShift)
        emit(kind, lines: lines)
    }

    private func emit(_ kind: Event.Kind, lines: ClosedRange<Int>) {
        let event = Event(appliedAt: Date().timeIntervalSince1970, changedLines: lines, kind: kind)
        OpenTrace.log(String(format: "LIVE-RELOAD %@ applied=%.6f lines=%d-%d", kind.rawValue, event.appliedAt,
                             lines.lowerBound, lines.upperBound))
        onEvent?(event)
    }

    private func syncModificationDate(_ document: NSDocument) {
        guard let url = document.fileURL,
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return }
        document.fileModificationDate = date
    }

    // MARK: Highlight

    /// A soft accent background on the changed text, fading out over 1.5 s.
    private func highlightEditor(_ range: NSRange) {
        highlightTimer?.invalidate()
        guard let layoutManager = controller?.textView.layoutManager else { return }
        let length = (controller?.textView.string as NSString?)?.length ?? 0
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        guard !reduceMotion, range.length > 0, NSMaxRange(range) <= length else { return }
        let steps = 15
        var step = 0
        let color = NSColor.controlAccentColor
        layoutManager.addTemporaryAttribute(.backgroundColor, value: color.withAlphaComponent(0.25), forCharacterRange: range)
        highlightTimer = Timer.scheduledTimer(withTimeInterval: Self.highlightDuration / Double(steps), repeats: true) { [weak layoutManager] timer in
            step += 1
            guard let layoutManager, NSMaxRange(range) <= (layoutManager.textStorage?.length ?? 0) else { return timer.invalidate() }
            if step >= steps {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
                timer.invalidate()
            } else {
                let alpha = 0.25 * (1 - Double(step) / Double(steps))
                layoutManager.addTemporaryAttribute(.backgroundColor, value: color.withAlphaComponent(alpha), forCharacterRange: range)
            }
        }
    }

    // MARK: Diff helpers

    /// Lengths (UTF-16) of the common prefix and suffix of two strings (not overlapping).
    static func commonAffixes(_ a: NSString, _ b: NSString) -> (prefix: Int, suffix: Int) {
        let limit = min(a.length, b.length)
        var prefix = 0
        while prefix < limit && a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        // Don't split a surrogate pair.
        if prefix > 0, prefix < limit, UTF16.isLeadSurrogate(a.character(at: prefix - 1)) { prefix -= 1 }
        var suffix = 0
        while suffix < limit - prefix && a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        if suffix > 0, suffix < limit - prefix, UTF16.isTrailSurrogate(a.character(at: a.length - suffix)) { suffix -= 1 }
        return (prefix, suffix)
    }

    static func lineBreaks(in text: String) -> Int {
        var count = 0
        var previousCR = false
        for unit in text.utf16 {
            if unit == 0x0A { if !previousCR { count += 1 } } else if unit == 0x0D { count += 1 }
            previousCR = unit == 0x0D
        }
        return count
    }

    /// 1-based source lines covered by `range` in `text` (the line at `range.location` if empty).
    static func lineRange(of range: NSRange, in text: NSString) -> ClosedRange<Int> {
        let start = TaskListEditor.lineNumber(atUTF16Offset: min(range.location, text.length), in: text)
        guard range.length > 0 else { return start...start }
        var endOffset = NSMaxRange(range) - 1
        // A change that ends with a line break belongs to the line before it.
        while endOffset > range.location, [0x0A, 0x0D].contains(text.character(at: endOffset)) { endOffset -= 1 }
        let end = TaskListEditor.lineNumber(atUTF16Offset: endOffset, in: text)
        return start...max(start, end)
    }
}
