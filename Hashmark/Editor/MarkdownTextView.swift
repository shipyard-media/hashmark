import AppKit
import HashmarkCore

/// What the editor needs from its window (for pasted/dropped media and links).
protocol MarkdownTextViewHost: AnyObject {
    /// The text view became first responder (keyboard focus came back from the find bar, say).
    func textViewDidBecomeFirstResponder()
    /// Folder of the saved document, or nil for an untitled one.
    var documentDirectoryURL: URL? { get }
    /// Asks the user to save an untitled document; calls `then` once it has a location.
    func saveDocumentForMedia(then: @escaping () -> Void)
    /// A task checkbox drawn in Live mode was clicked.
    func toggleTask(line: Int, checked: Bool)
}

extension MarkdownTextViewHost {
    func textViewDidBecomeFirstResponder() {}
}

/// Plain-text markdown editor with formatting commands.
final class MarkdownTextView: NSTextView {
    weak var host: MarkdownTextViewHost?

    /// Dim everything except the paragraph being edited.
    var focusMode = false {
        didSet { if focusMode != oldValue { updateFocusDimming() } }
    }
    /// Keep the line being edited vertically centered.
    var typewriterMode = false {
        didSet { if typewriterMode != oldValue { updateTextInsets(); scrollCaretToCenter() } }
    }
    /// Live mode: centered, comfortable measure for reading.
    var readableWidth: CGFloat? {
        didSet { if readableWidth != oldValue { updateTextInsets() } }
    }

    static func makeScrollable(font: NSFont) -> (NSScrollView, MarkdownTextView) {
        let scrollView = FindBarScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        let contentSize = scrollView.contentSize
        let textStorage = NSTextStorage()
        let layoutManager = LiveLayoutManager()
        // Only lay out what's visible: long documents open instantly.
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: contentSize.width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)

        let textView = MarkdownTextView(frame: NSRect(origin: .zero, size: contentSize), textContainer: container)
        textView.minSize = NSSize(width: 0, height: contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.configure(font: font)
        scrollView.documentView = textView
        return (scrollView, textView)
    }

    private func configure(font: NSFont) {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = FindBarSupport.searchesIncrementally // not on macOS 27.0 and 27.1
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = true
        smartInsertDeleteEnabled = false
        allowsDocumentBackgroundColorChange = false
        usesFontPanel = false
        usesRuler = false
        textContainerInset = NSSize(width: 16, height: 16)
        self.font = font
        typingAttributes = [.font: font, .foregroundColor: NSColor.textColor]
        backgroundColor = .textBackgroundColor
        insertionPointColor = .controlAccentColor
        setAccessibilityIdentifier("editor")
    }

    // MARK: Find

    /// A find action (Find Next, Find Previous, Replace…) is running, so a change to the selection
    /// now comes from find, not from the person moving the caret.
    private(set) var isPerformingFindAction = false

    override func performFindPanelAction(_ sender: Any?) {
        isPerformingFindAction = true
        defer { isPerformingFindAction = false }
        super.performFindPanelAction(sender)
    }

    override func performTextFinderAction(_ sender: Any?) {
        isPerformingFindAction = true
        defer { isPerformingFindAction = false }
        super.performTextFinderAction(sender)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { host?.textViewDidBecomeFirstResponder() }
        return became
    }

    // MARK: Formatting

    /// Wraps the selection in `prefix`/`suffix`, or unwraps it if already wrapped.
    func toggleWrap(prefix: String, suffix: String, placeholder: String) {
        let ns = string as NSString
        var range = selectedRange()
        let selected = ns.substring(with: range)

        // Already wrapped just outside the selection → unwrap.
        let pl = (prefix as NSString).length, sl = (suffix as NSString).length
        if range.location >= pl, NSMaxRange(range) + sl <= ns.length,
           ns.substring(with: NSRange(location: range.location - pl, length: pl)) == prefix,
           ns.substring(with: NSRange(location: NSMaxRange(range), length: sl)) == suffix {
            let outer = NSRange(location: range.location - pl, length: range.length + pl + sl)
            replace(outer, with: selected, actionName: L10n.text("Format"))
            setSelectedRange(NSRange(location: outer.location, length: range.length))
            return
        }
        // Selection itself includes the markers → unwrap.
        if selected.hasPrefix(prefix), selected.hasSuffix(suffix), (selected as NSString).length >= pl + sl, !selected.isEmpty {
            let inner = (selected as NSString).substring(with: NSRange(location: pl, length: (selected as NSString).length - pl - sl))
            replace(range, with: inner, actionName: L10n.text("Format"))
            setSelectedRange(NSRange(location: range.location, length: (inner as NSString).length))
            return
        }
        let body = selected.isEmpty ? placeholder : selected
        replace(range, with: prefix + body + suffix, actionName: L10n.text("Format"))
        range = NSRange(location: range.location + pl, length: (body as NSString).length)
        setSelectedRange(range)
    }

    /// Adds or removes a prefix on every line touched by the selection.
    func toggleLinePrefix(_ prefix: String, matching pattern: String) {
        let ns = string as NSString
        let original = selectedRange()
        let lineRange = ns.lineRange(for: original)
        let block = ns.substring(with: lineRange)
        var lines = block.components(separatedBy: "\n")
        let trailingNewline = block.hasSuffix("\n")
        if trailingNewline { lines.removeLast() }
        let regex = try! NSRegularExpression(pattern: pattern)
        func matches(_ line: String) -> Bool {
            regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
        }
        func strip(_ line: String) -> String {
            regex.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: (line as NSString).length), withTemplate: "")
        }
        let nonEmpty = lines.filter { !$0.isEmpty }
        let removing = !nonEmpty.isEmpty && nonEmpty.allSatisfy(matches)
        let newLines = lines.map { line -> String in
            if removing { return strip(line) }
            if line.isEmpty && !nonEmpty.isEmpty { return line } // keep blank separator lines blank
            return prefix + strip(line)
        }
        var replacement = newLines.joined(separator: "\n")
        if trailingNewline { replacement += "\n" }
        replace(lineRange, with: replacement, actionName: L10n.text("Format"))
        let contentLength = (replacement as NSString).length - (trailingNewline ? 1 : 0)
        if original.length == 0 && lines.count == 1 {
            // Caret: keep it at the same place in the text, shifted by the prefix change.
            let delta = contentLength - lineRange.length + (trailingNewline ? 1 : 0)
            let caret = max(lineRange.location, min(original.location + delta, lineRange.location + contentLength))
            setSelectedRange(NSRange(location: caret, length: 0))
        } else {
            setSelectedRange(NSRange(location: lineRange.location, length: contentLength))
        }
    }

    func replace(_ range: NSRange, with text: String, actionName: String) {
        guard shouldChangeText(in: range, replacementString: text) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
        undoManager?.setActionName(actionName)
    }

    @objc func formatBold(_ sender: Any?) { toggleWrap(prefix: "**", suffix: "**", placeholder: "bold text") }
    @objc func formatItalic(_ sender: Any?) { toggleWrap(prefix: "_", suffix: "_", placeholder: "italic text") }
    @objc func formatStrikethrough(_ sender: Any?) { toggleWrap(prefix: "~~", suffix: "~~", placeholder: "text") }
    @objc func formatInlineCode(_ sender: Any?) { toggleWrap(prefix: "`", suffix: "`", placeholder: "code") }

    @objc func formatCodeBlock(_ sender: Any?) {
        let range = selectedRange()
        let selected = (string as NSString).substring(with: range)
        let body = selected.isEmpty ? "code" : selected
        let needsLeadingNewline = range.location > 0 && (string as NSString).character(at: range.location - 1) != 0x0A
        let text = (needsLeadingNewline ? "\n" : "") + "```\n" + body + (body.hasSuffix("\n") ? "" : "\n") + "```\n"
        replace(range, with: text, actionName: L10n.text("Code Block"))
        setSelectedRange(NSRange(location: range.location + (needsLeadingNewline ? 1 : 0) + 4, length: (body as NSString).length))
    }

    @objc func formatLink(_ sender: Any?) {
        let range = selectedRange()
        let selected = (string as NSString).substring(with: range)
        if selected.hasPrefix("http://") || selected.hasPrefix("https://") {
            replace(range, with: "[link](\(selected))", actionName: L10n.text("Link"))
            setSelectedRange(NSRange(location: range.location + 1, length: 4))
        } else {
            let label = selected.isEmpty ? "link text" : selected
            replace(range, with: "[\(label)](https://)", actionName: L10n.text("Link"))
            let labelLength = (label as NSString).length
            setSelectedRange(NSRange(location: range.location + labelLength + 3, length: 8))
        }
    }

    @objc func formatImage(_ sender: Any?) {
        let range = selectedRange()
        let selected = (string as NSString).substring(with: range)
        let alt = selected.isEmpty ? "alt text" : selected
        replace(range, with: "![\(alt)](image.png)", actionName: L10n.text("Image"))
        setSelectedRange(NSRange(location: range.location + (alt as NSString).length + 4, length: 9))
    }

    @objc func formatHeading(_ sender: Any?) {
        let level = max(1, min(6, (sender as? NSMenuItem)?.tag ?? 1))
        toggleLinePrefix(String(repeating: "#", count: level) + " ", matching: #"^#{1,6}[ \t]+"#)
    }

    @objc func formatBulletList(_ sender: Any?) { toggleLinePrefix("- ", matching: #"^[ \t]*[-+*][ \t]+(?!\[[ xX]\])"#) }
    @objc func formatNumberedList(_ sender: Any?) { toggleLinePrefix("1. ", matching: #"^[ \t]*\d{1,9}[.)][ \t]+"#) }
    @objc func formatTaskList(_ sender: Any?) { toggleLinePrefix("- [ ] ", matching: #"^[ \t]*[-+*][ \t]+\[[ xX]\][ \t]+"#) }
    @objc func formatQuote(_ sender: Any?) { toggleLinePrefix("> ", matching: #"^>[ \t]?"#) }

    @objc func insertHorizontalRule(_ sender: Any?) {
        let range = selectedRange()
        let needsNewline = range.location > 0 && (string as NSString).character(at: range.location - 1) != 0x0A
        replace(range, with: (needsNewline ? "\n" : "") + "\n---\n\n", actionName: L10n.text("Horizontal Rule"))
    }

    @objc func insertTable(_ sender: Any?) {
        let range = selectedRange()
        let needsNewline = range.location > 0 && (string as NSString).character(at: range.location - 1) != 0x0A
        let table = "| Column 1 | Column 2 |\n| -------- | -------- |\n| Cell     | Cell     |\n"
        replace(range, with: (needsNewline ? "\n\n" : "") + table, actionName: L10n.text("Table"))
    }

    /// Toggles the checkbox of the task item on the caret's line.
    @objc func toggleTaskAtCaret(_ sender: Any?) {
        let line = TaskListEditor.lineNumber(atUTF16Offset: selectedRange().location, in: string as NSString)
        guard let current = TaskListEditor.isChecked(line: line, in: string),
              let edit = TaskListEditor.edit(toSetTaskOnLine: line, checked: !current, in: string) else {
            NSSound.beep()
            return
        }
        let selection = selectedRange()
        replace(edit.range, with: edit.replacement, actionName: L10n.text("Toggle Task"))
        setSelectedRange(selection)
    }

    // Continue lists when pressing Return.
    override func insertNewline(_ sender: Any?) {
        let ns = string as NSString
        let caret = selectedRange()
        guard caret.length == 0 else { return super.insertNewline(sender) }
        let lineRange = ns.lineRange(for: NSRange(location: caret.location, length: 0))
        let lineToCaret = ns.substring(with: NSRange(location: lineRange.location, length: caret.location - lineRange.location))
        let regex = try! NSRegularExpression(pattern: #"^([ \t]*(?:>[ \t]?)*)([-+*]|(\d{1,9})([.)]))([ \t]+)(\[[ xX]\][ \t]+)?"#)
        guard let match = regex.firstMatch(in: lineToCaret, range: NSRange(location: 0, length: (lineToCaret as NSString).length)) else {
            return super.insertNewline(sender)
        }
        let prefixText = (lineToCaret as NSString).substring(with: match.range)
        if prefixText.count == lineToCaret.count {
            // Empty item: end the list instead of continuing it.
            replace(NSRange(location: lineRange.location, length: caret.location - lineRange.location), with: "", actionName: L10n.text("Typing"))
            return super.insertNewline(sender)
        }
        let indent = (lineToCaret as NSString).substring(with: match.range(at: 1))
        var marker = (lineToCaret as NSString).substring(with: match.range(at: 2))
        if match.range(at: 3).location != NSNotFound, let n = Int((lineToCaret as NSString).substring(with: match.range(at: 3))) {
            marker = "\(n + 1)" + (lineToCaret as NSString).substring(with: match.range(at: 4))
        }
        let spacing = (lineToCaret as NSString).substring(with: match.range(at: 5))
        let task = match.range(at: 6).location != NSNotFound ? "[ ] " : ""
        super.insertNewline(sender)
        insertText(indent + marker + spacing + task, replacementRange: selectedRange())
    }

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }
}

// MARK: - Vim key bindings

final class VimTextViewState {
    var engine: VimEngine?
    var adjustingSelection = false
    var lastMode: VimEngine.Mode?
    var onStateChange: (() -> Void)?
}

extension MarkdownTextView: VimHost {
    private static var vimStates = NSMapTable<MarkdownTextView, VimTextViewState>.weakToStrongObjects()

    var vimState: VimTextViewState {
        if let state = Self.vimStates.object(forKey: self) { return state }
        let state = VimTextViewState()
        Self.vimStates.setObject(state, forKey: self)
        return state
    }

    var vimEngine: VimEngine? { vimState.engine }

    /// Turns Vim key bindings on (starting in normal mode) or off.
    func setVimEnabled(_ enabled: Bool) {
        if enabled == (vimState.engine != nil) { return }
        vimState.engine = enabled ? VimEngine(host: self) : nil
        if enabled { vimSelection = NSRange(location: selectedRange().location, length: 0) }
        vimStateDidChange()
        needsDisplay = true
        updateInsertionPointStateAndRestartTimer(true)
    }

    // MARK: VimHost

    var vimText: NSString { string as NSString }

    var vimSelection: NSRange {
        get { selectedRange() }
        set {
            vimState.adjustingSelection = true
            let clamped = NSRange(location: min(newValue.location, (string as NSString).length),
                                  length: min(newValue.length, (string as NSString).length - min(newValue.location, (string as NSString).length)))
            setSelectedRange(clamped)
            scrollRangeToVisible(NSRange(location: clamped.location, length: 0))
            vimState.adjustingSelection = false
        }
    }

    func vimReplace(_ range: NSRange, with text: String) {
        vimState.adjustingSelection = true
        replace(range, with: text, actionName: L10n.text("Edit"))
        vimState.adjustingSelection = false
    }

    func vimInsertTyped(_ key: Character) {
        switch key {
        case VimKeys.enter: insertNewline(nil)
        case VimKeys.backspace: deleteBackward(nil)
        case VimKeys.tab: insertTab(nil)
        default: insertText(String(key), replacementRange: selectedRange())
        }
    }

    func vimUndo() { performVimHistory { $0.undo() } }
    func vimRedo() { performVimHistory { $0.redo() } }

    private func performVimHistory(_ action: (UndoManager) -> Void) {
        guard let undoManager else { return }
        if undoManager.groupingLevel > 0 { undoManager.endUndoGrouping(); undoManager.beginUndoGrouping() }
        vimState.adjustingSelection = true
        action(undoManager)
        setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        vimState.adjustingSelection = false
    }

    func vimBeginInsertSession() { breakUndoCoalescing() }

    func vimStateDidChange() {
        let mode = vimState.engine?.mode
        if mode != vimState.lastMode {
            vimState.lastMode = mode
            needsDisplay = true
            updateInsertionPointStateAndRestartTimer(true)
        }
        vimState.onStateChange?()
    }

    func vimExecute(_ command: VimExCommand) {
        guard let document = window?.windowController?.document as? NSDocument else { return }
        switch command {
        case .write:
            document.save(nil)
        case .quit(let force):
            if force { document.close() } else { window?.performClose(nil) }
        case .writeQuit:
            if let url = document.fileURL, let type = document.fileType {
                document.save(to: url, ofType: type, for: .saveOperation) { [weak document] error in
                    if error == nil { document?.close() }
                }
            } else {
                document.save(nil)
            }
        }
    }

    func vimVisibleLineCount() -> Int {
        let lineHeight = layoutManager?.defaultLineHeight(for: font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)) ?? 16
        return max(1, Int(visibleRect.height / max(lineHeight, 1)))
    }

    func vimScroll(_ position: VimScrollPosition) {
        guard let layoutManager, let textContainer, let clip = enclosingScrollView?.contentView else { return }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: selectedRange().location, length: 0), actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        rect = rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        let height = clip.bounds.height
        let y: CGFloat
        switch position {
        case .center: y = rect.midY - height / 2
        case .top: y = rect.minY - textContainerInset.height
        case .bottom: y = rect.maxY - height + textContainerInset.height
        }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: max(0, min(y, bounds.height - height))))
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    // MARK: Key routing

    enum VimInput: Equatable { case key(Character), passThrough(breaksRepeat: Bool) }

    static func vimInput(for event: NSEvent, inInsertMode: Bool) -> VimInput {
        switch event.keyCode {
        case 53: return .key(VimKeys.escape)
        case 36, 76: return .key(VimKeys.enter)
        case 51: return .key(VimKeys.backspace)
        case 48: return .key(VimKeys.tab)
        case 123, 124, 125, 126:
            if inInsertMode { return .passThrough(breaksRepeat: true) }
            return .key(["h", "l", "j", "k"][Int(event.keyCode) - 123])
        case 117:
            return inInsertMode ? .passThrough(breaksRepeat: true) : .key("x")
        default:
            break
        }
        if event.modifierFlags.contains(.control) {
            if event.charactersIgnoringModifiers == "[" { return .key(VimKeys.escape) }
            if inInsertMode { return .passThrough(breaksRepeat: true) }
        }
        if event.modifierFlags.contains(.function) { return .passThrough(breaksRepeat: inInsertMode) }
        guard let characters = event.characters, characters.count == 1, let c = characters.first else {
            return .passThrough(breaksRepeat: inInsertMode)
        }
        return .key(c)
    }

    override func keyDown(with event: NSEvent) {
        guard let vim = vimEngine, !hasMarkedText(), !event.modifierFlags.contains(.command) else {
            return super.keyDown(with: event)
        }
        switch Self.vimInput(for: event, inInsertMode: vim.mode == .insert) {
        case .key(let key):
            if !vim.handle(key) { super.keyDown(with: event) }
        case .passThrough(let breaksRepeat):
            if breaksRepeat { vim.insertModeNavigation() }
            super.keyDown(with: event)
        }
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting, let vim = vimEngine, !vimState.adjustingSelection,
              let range = ranges.first?.rangeValue else { return }
        vim.selectionChangedExternally(range)
    }

    // MARK: Block cursor

    private var vimBlockWidth: CGFloat {
        let f = font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        return max(("M" as NSString).size(withAttributes: [.font: f]).width, 4)
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        guard vimEngine?.usesBlockCursor == true else {
            return super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
        }
        var block = rect
        block.size.width = vimBlockWidth
        if flag {
            color.withAlphaComponent(0.45).setFill()
            block.fill(using: .sourceOver)
        } else {
            setNeedsDisplay(block, avoidAdditionalLayout: true)
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
        var rect = invalidRect
        if vimEngine?.usesBlockCursor == true { rect.size.width += vimBlockWidth }
        super.setNeedsDisplay(rect, avoidAdditionalLayout: flag)
    }
}
