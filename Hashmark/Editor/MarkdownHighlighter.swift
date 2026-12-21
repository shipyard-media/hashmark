#if os(macOS)
import AppKit
typealias HighlighterFont = NSFont
typealias HighlighterColor = NSColor
typealias TextStorageEditActions = NSTextStorageEditActions
#else
import UIKit
typealias HighlighterFont = UIFont
typealias HighlighterColor = UIColor
typealias TextStorageEditActions = NSTextStorage.EditActions
#endif
import HashmarkCore

/// Lightweight regex-based syntax highlighting for the markdown source editor.
/// Shared as it is by the Mac editor and the iPhone and iPad editor (Live mode is Mac-only).
final class MarkdownHighlighter: NSObject, NSTextStorageDelegate {
    var baseFont: HighlighterFont {
        didSet { boldFont = Self.bold(baseFont) }
    }
    private var boldFont: HighlighterFont
    private var isHighlighting = false

    #if os(macOS)
    /// Live mode styling (nil in the plain source editor).
    var live: LiveStyler?
    #endif
    /// The range being edited; Live mode shows markdown syntax there.
    private(set) var reveal: NSRange?
    /// Fenced code blocks of the text, kept current as it's edited.
    private(set) var codeBlocks = CodeBlockIndex()
    /// Line breaks of the text, kept current as it's edited.
    private(set) var lines = LineIndex()

    /// 1-based line number at `offset` of `text` (the index when current, else a count).
    func lineNumber(at offset: Int, in text: NSString) -> Int {
        lines.textLength == text.length ? lines.lineNumber(at: offset) : TaskListEditor.lineNumber(atUTF16Offset: offset, in: text)
    }

    init(font: HighlighterFont) {
        baseFont = font
        boldFont = Self.bold(font)
    }

    private static func bold(_ font: HighlighterFont) -> HighlighterFont {
        #if os(macOS)
        NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        #else
        font.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
        #endif
    }

    private struct Rule {
        let regex: NSRegularExpression
        let group: Int
        let attributes: (MarkdownHighlighter) -> [NSAttributedString.Key: Any]
    }

    private static func re(_ pattern: String, _ options: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let headingColor = HighlighterColor.systemBlue
    #if os(macOS)
    private static let markupColor = NSColor.secondaryLabelColor
    static let textColor = NSColor.textColor
    #else
    private static let markupColor = UIColor.secondaryLabel
    static let textColor = UIColor.label
    #endif
    private static let codeColor = HighlighterColor.systemPink
    private static let linkColor = HighlighterColor.systemTeal
    private static let quoteColor = HighlighterColor.systemGreen
    private static let listColor = HighlighterColor.systemOrange

    private static let rules: [Rule] = [
        Rule(regex: re(#"^[ \t]{0,3}#{1,6}[ \t].*$"#), group: 0) { [$0.fontKey: $0.boldFont, .foregroundColor: headingColor] },
        Rule(regex: re(#"^.+\n[ \t]{0,3}(=+|-+)[ \t]*$"#), group: 0) { [$0.fontKey: $0.boldFont, .foregroundColor: headingColor] },
        Rule(regex: re(#"^[ \t]*>.*$"#), group: 0) { _ in [.foregroundColor: quoteColor] },
        Rule(regex: re(#"^[ \t]*(?:[-+*]|\d{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t])?"#), group: 0) { _ in [.foregroundColor: listColor] },
        Rule(regex: re(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#), group: 0) { [$0.fontKey: $0.boldFont] },
        Rule(regex: re(#"(?<![*_\w])([*_])(?=\S)(.+?)(?<=\S)\1(?![*_\w])"#), group: 0) { _ in [.obliqueness: 0.15] },
        Rule(regex: re(#"~~(?=\S)(.+?)(?<=\S)~~"#), group: 0) { _ in [.strikethroughStyle: NSUnderlineStyle.single.rawValue] },
        Rule(regex: re(#"!?\[[^\]\n]*\]\([^)\n]*\)"#), group: 0) { _ in [.foregroundColor: linkColor] },
        Rule(regex: re(#"<https?://[^>\s]+>|https?://[^\s<>()]+"#), group: 0) { _ in [.foregroundColor: linkColor] },
        Rule(regex: re(#"(`+)(?!`)(.+?)(?<!`)\1(?!`)"#), group: 0) { _ in [.foregroundColor: codeColor] },
        Rule(regex: re(#"^[ \t]{0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$"#), group: 0) { _ in [.foregroundColor: markupColor] },
        Rule(regex: re(#"</?[A-Za-z][^>\n]*>"#), group: 0) { _ in [.foregroundColor: markupColor] },
    ]

    private var fontKey: NSAttributedString.Key { .font }
    /// Changes whenever the text changes: tells whether a render is of the current text
    /// without comparing megabytes of text.
    private(set) var textGeneration = 0

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: TextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if editedMask.contains(.editedCharacters) { textGeneration &+= 1 }
        guard editedMask.contains(.editedCharacters), !isHighlighting else { return }
        // While suspended (the document's text going in), highlightAll() follows and rebuilds
        // the indexes, so updating them here would scan the whole text for nothing.
        if suspended { return }
        let fencesRescanned = codeBlocks.update(afterEditing: editedRange, changeInLength: delta, in: textStorage.string as NSString)
        lines.update(afterEditing: editedRange, changeInLength: delta, in: textStorage.string as NSString)
        if let cursor = progressiveCursor, editedRange.location < cursor {
            progressiveCursor = max(editedRange.location, cursor + delta)
        }
        styledAhead = IndexSet() // positions moved; the edited paragraph is restyled below
        willRestyleAfterEditing?(editedRange, delta)
        // Restyle the edited neighbourhood (and, when a fence opens or closes, everything
        // after it). A full-document pass on every keystroke made Replace All cost
        // matches × document size.
        let range = Self.restyleRange(afterEditing: editedRange, in: textStorage.string as NSString,
                                      codeBlocks: codeBlocks, fencesRescanned: fencesRescanned)
        if range.length > 0 { highlight(textStorage, in: range) }
    }

    /// The range an edit must restyle: the edited paragraphs, the line before and after
    /// (setext underlines and Live mode's neighbouring-line checks), any setext title or
    /// underline straddling a range edge, any overlapping fenced block, and if a fence
    /// opened or closed, everything from the edit to the end.
    static func restyleRange(afterEditing editedRange: NSRange, in text: NSString,
                             codeBlocks: CodeBlockIndex, fencesRescanned: Bool) -> NSRange {
        let length = text.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let location = min(max(editedRange.location, 0), length)
        let edited = NSRange(location: location, length: min(max(editedRange.length, 0), length - location))
        var range = text.paragraphRange(for: edited)
        // Inserting a newline ends the edited paragraph at that break; include the line now after it.
        if edited.length > 0, NSMaxRange(edited) < length {
            range = NSUnionRange(range, text.paragraphRange(for: NSRange(location: NSMaxRange(edited), length: 0)))
        }
        if range.location > 0 {
            range = NSUnionRange(range, text.paragraphRange(for: NSRange(location: range.location - 1, length: 0)))
        }
        if NSMaxRange(range) < length {
            range = NSUnionRange(range, text.paragraphRange(for: NSRange(location: NSMaxRange(range), length: 0)))
        }
        // Setext headings require both the title line and its underline inside the restyled range.
        while range.location > 0 {
            let firstLine = text.paragraphRange(for: NSRange(location: range.location, length: 0))
            guard isSetextUnderline(firstLine, in: text) else { break }
            range = NSUnionRange(range, text.paragraphRange(for: NSRange(location: range.location - 1, length: 0)))
        }
        while NSMaxRange(range) < length {
            let nextLine = text.paragraphRange(for: NSRange(location: NSMaxRange(range), length: 0))
            guard isSetextUnderline(nextLine, in: text) else { break }
            range = NSUnionRange(range, nextLine)
        }
        for block in codeBlocks.blocks(overlapping: range) {
            range = NSUnionRange(range, block)
        }
        if fencesRescanned {
            range = NSUnionRange(range, NSRange(location: range.location, length: length - range.location))
        }
        range.location = min(range.location, length)
        range.length = min(range.length, length - range.location)
        return range
    }

    /// Matches `^[ \t]{0,3}(=+|-+)[ \t]*$` on a single line (without its trailing line break).
    private static func isSetextUnderline(_ lineRange: NSRange, in text: NSString) -> Bool {
        var i = lineRange.location
        var end = NSMaxRange(lineRange)
        while end > i {
            let ch = text.character(at: end - 1)
            if ch == 0x0A || ch == 0x0D { end -= 1 } else { break }
        }
        var indent = 0
        while i < end && indent < 3 {
            let ch = text.character(at: i)
            if ch == 0x20 || ch == 0x09 { i += 1; indent += 1 } else { break }
        }
        guard i < end else { return false }
        let mark = text.character(at: i)
        guard mark == 0x3D || mark == 0x2D else { return false }
        while i < end && text.character(at: i) == mark { i += 1 }
        while i < end {
            let ch = text.character(at: i)
            if ch == 0x20 || ch == 0x09 { i += 1 } else { return false }
        }
        return true
    }

    /// While true, edits only keep the code-block index current (the caller highlights
    /// everything afterwards, e.g. when a whole new document is put in the editor).
    var suspended = false

    /// An edit (its range in the new text, and the change in length), before the restyle that
    /// follows it, and each restyled range after it's styled: the iOS editor keeps its spelling
    /// marks with these (a restyle sets every attribute afresh).
    var willRestyleAfterEditing: ((NSRange, Int) -> Void)?
    var didStyle: ((NSTextStorage, NSRange) -> Void)?

    /// Texts longer than this are highlighted progressively.
    var progressiveThreshold = 256 * 1024
    /// About how much is highlighted per run-loop turn (~20 ms).
    static let sliceLength = 64 * 1024
    /// Where the progressive pass continues (nil when everything is highlighted).
    private(set) var progressiveCursor: Int?
    private var progressiveGeneration = 0
    /// Called when a progressive pass has highlighted the whole text (tests, tracing).
    var onFullyHighlighted: (() -> Void)?
    /// Around each background slice: the editor records what's at the top of the view before
    /// (if the slice is above it) and puts it back after, so styling text above never moves
    /// what the user is reading.
    var willStyleSlice: ((NSRange) -> Any?)?
    var didStyleSlice: ((Any?) -> Void)?

    /// Highlights the whole text. A very large text gets its first part right away and the
    /// rest in short slices on later run-loop turns, so a huge document appears at once
    /// and the editor never stops responding while it's styled.
    /// - Parameter indexes: the text's code-block and line indexes if already built (in the
    ///   background, when the file was read); otherwise they're built here.
    func highlightAll(_ textStorage: NSTextStorage, indexes: (CodeBlockIndex, LineIndex)? = nil) {
        if let indexes, indexes.1.textLength == textStorage.length {
            (codeBlocks, lines) = indexes
        } else {
            codeBlocks = CodeBlockIndex(scanning: textStorage.string as NSString)
            lines = LineIndex(scanning: textStorage.string as NSString)
        }
        styledAhead = IndexSet()
        progressiveGeneration += 1
        guard textStorage.length > progressiveThreshold else {
            progressiveCursor = nil
            textStorage.beginEditing()
            highlight(textStorage, in: NSRange(location: 0, length: textStorage.length))
            textStorage.endEditing()
            onFullyHighlighted?()
            return
        }
        progressiveCursor = 0
        // Only what the window shows first (the top of the document) is styled now; the rest
        // follows in slices. (Styling the first 64 KB slice here took ~13 ms of the window's
        // first frame at 1 MB, for about a screen's worth of text on screen.)
        ensureStyled(textStorage, visible: NSRange(location: 0, length: min(textStorage.length, Self.firstScreenLength)))
        let generation = progressiveGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) { [weak self, weak textStorage] in
            guard let self, let textStorage else { return }
            self.highlightNextSlice(textStorage, generation: generation)
        }
    }

    /// Characters styled before the window first shows a large document: more than a tall
    /// window holds (ensureStyled adds as much again below).
    static let firstScreenLength = 6_000

    private func highlightNextSlice(_ storage: NSTextStorage, generation: Int) {
        guard generation == progressiveGeneration, let start = progressiveCursor else { return }
        guard start < storage.length else {
            progressiveCursor = nil
            onFullyHighlighted?()
            return
        }
        let end = Self.sliceEnd(in: storage.string as NSString, from: start)
        let slice = NSRange(location: start, length: end - start)
        let anchor = willStyleSlice?(slice)
        storage.beginEditing()
        highlight(storage, in: slice)
        storage.endEditing()
        didStyleSlice?(anchor)
        progressiveCursor = end
        // A timer (not a queue block) so events are handled between slices.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) { [weak self, weak storage] in
            guard let self, let storage else { return }
            self.highlightNextSlice(storage, generation: generation)
        }
    }

    /// Ranges past the progressive pass that were styled early because they scrolled into view.
    private var styledAhead = IndexSet()

    /// Called when the editor scrolls: if what's on screen (plus a screen either side) is
    /// past where the progressive pass has reached, styles it now, before it's drawn, so
    /// unstyled text is never shown.
    func ensureStyled(_ storage: NSTextStorage, visible: NSRange) {
        guard let cursor = progressiveCursor, storage.length > 0 else { return }
        let ns = storage.string as NSString
        let pad = max(visible.length, 2_000)
        let low = max(0, visible.location - pad), high = min(ns.length, NSMaxRange(visible) + pad)
        let lines = ns.lineRange(for: NSRange(location: low, length: high - low))
        let start = max(lines.location, cursor)
        guard NSMaxRange(lines) > start else { return }
        let range = NSRange(location: start, length: NSMaxRange(lines) - start)
        guard let span = Range(range), !styledAhead.contains(integersIn: span) else { return }
        storage.beginEditing()
        highlight(storage, in: range)
        storage.endEditing()
        styledAhead.insert(integersIn: span)
    }

    /// How many characters of `range` haven't been styled yet (0 once everything is styled).
    func unstyledCount(in range: NSRange) -> Int {
        guard let cursor = progressiveCursor else { return 0 }
        let start = max(range.location, cursor)
        guard NSMaxRange(range) > start, let span = Range(NSRange(location: start, length: NSMaxRange(range) - start)) else { return 0 }
        return span.count - styledAhead.intersection(IndexSet(integersIn: span)).count
    }

    /// The end of a slice starting at `start`: just after a blank line about `sliceLength`
    /// on (no highlighting rule spans a blank line), or a line end if there's none nearby.
    static func sliceEnd(in text: NSString, from start: Int, length: Int = sliceLength) -> Int {
        let target = start + length
        guard target < text.length else { return text.length }
        let window = NSRange(location: target, length: min(text.length - target, length * 2))
        let blank = text.range(of: "\n\n", options: [.literal], range: window)
        if blank.location != NSNotFound { return NSMaxRange(blank) }
        return NSMaxRange(text.lineRange(for: NSRange(location: target, length: 0)))
    }

    #if os(macOS)
    /// Live mode: the caret moved, so show syntax on the new line and hide it on the old one.
    func updateReveal(_ storage: NSTextStorage, to newReveal: NSRange?) {
        guard let live else { reveal = newReveal; return }
        let old = reveal
        reveal = newReveal
        let ns = storage.string as NSString
        func lines(_ r: NSRange?) -> NSRange? {
            guard let r, r.location <= ns.length else { return nil }
            return ns.lineRange(for: NSRange(location: r.location, length: min(r.length, ns.length - r.location)))
        }
        guard lines(old) != lines(newReveal) else { return }
        isHighlighting = true
        storage.beginEditing()
        for range in [lines(old), lines(newReveal)].compactMap({ $0 }) {
            live.style(storage, in: range, reveal: newReveal, codeBlocks: codeBlocks, lineIndex: self.lines)
        }
        storage.endEditing()
        isHighlighting = false
    }
    #endif

    private func highlight(_ storage: NSTextStorage, in range: NSRange) {
        isHighlighting = true
        defer { isHighlighting = false }
        #if os(macOS)
        if let live {
            live.style(storage, in: range, reveal: reveal, codeBlocks: codeBlocks, lineIndex: lines)
            return
        }
        #endif
        let string = storage.string
        storage.setAttributes([.font: baseFont, .foregroundColor: Self.textColor], range: range)

        let codeBlocks = self.codeBlocks
        for rule in Self.rules {
            let attributes = rule.attributes(self)
            rule.regex.enumerateMatches(in: string, range: range) { match, _, _ in
                guard let match else { return }
                let r = match.range(at: rule.group)
                guard r.location != NSNotFound, !codeBlocks.intersects(r) else { return }
                storage.addAttributes(attributes, range: r)
            }
        }
        for code in codeBlocks.blocks(overlapping: range) {
            let r = NSIntersectionRange(code, range)
            if r.length > 0 {
                storage.addAttributes([.foregroundColor: Self.codeColor, .font: baseFont], range: r)
            }
        }
        didStyle?(storage, range)
    }
}
