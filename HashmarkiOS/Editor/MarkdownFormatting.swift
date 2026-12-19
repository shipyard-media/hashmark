import Foundation

/// The formatting bar's actions (and their menu and keyboard twins), as Markdown text edits.
/// In the iPhone bar's order: the most used first, so they're the ones in view on a narrow screen.
enum FormattingAction: String, CaseIterable {
    case heading, bold, italic, link, bulletList, task, code, numberedList, quote, codeBlock

    var title: String {
        switch self {
        case .heading: return L10n.text("Heading")
        case .bold: return L10n.text("Bold")
        case .italic: return L10n.text("Italic")
        case .code: return L10n.text("Inline Code")
        case .link: return L10n.text("Link")
        case .bulletList: return L10n.text("Bulleted List")
        case .numberedList: return L10n.text("Numbered List")
        case .task: return L10n.text("Task List")
        case .quote: return L10n.text("Quote")
        case .codeBlock: return L10n.text("Code Block")
        }
    }

    /// SF Symbols, as Notes and Pages draw these.
    var symbol: String {
        switch self {
        case .heading: return "number"
        case .bold: return "bold"
        case .italic: return "italic"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .link: return "link"
        case .bulletList: return "list.bullet"
        case .numberedList: return "list.number"
        case .task: return "checklist"
        case .quote: return "text.quote"
        case .codeBlock: return "curlybraces"
        }
    }

    var identifier: String { "format." + rawValue }

    /// The edit for `selection` of `text`.
    func edit(in text: NSString, selection: NSRange) -> MarkdownFormatting.Edit {
        switch self {
        case .heading: return MarkdownFormatting.cycleHeading(in: text, selection: selection)
        case .bold: return MarkdownFormatting.toggleWrap(in: text, selection: selection, prefix: "**", suffix: "**", placeholder: L10n.text("bold text"))
        case .italic: return MarkdownFormatting.toggleWrap(in: text, selection: selection, prefix: "_", suffix: "_", placeholder: L10n.text("italic text"))
        case .code: return MarkdownFormatting.toggleWrap(in: text, selection: selection, prefix: "`", suffix: "`", placeholder: L10n.text("code"))
        case .link: return MarkdownFormatting.toggleLink(in: text, selection: selection)
        case .bulletList: return MarkdownFormatting.toggleList(.bullet, in: text, selection: selection)
        case .numberedList: return MarkdownFormatting.toggleList(.numbered, in: text, selection: selection)
        case .task: return MarkdownFormatting.toggleList(.task, in: text, selection: selection)
        case .quote: return MarkdownFormatting.toggleQuote(in: text, selection: selection)
        case .codeBlock: return MarkdownFormatting.toggleCodeBlock(in: text, selection: selection)
        }
    }
}

/// Markdown formatting as text edits (the Mac editor's rules), separate from the view for tests.
/// Each is one replacement, so it's one step to undo.
enum MarkdownFormatting {
    struct Edit: Equatable {
        var range: NSRange
        var replacement: String
        var selection: NSRange
    }

    // MARK: Inline

    /// Wraps the selection in `prefix` and `suffix`, or unwraps it if it's already wrapped (markers
    /// just outside the selection, or the selection's own first and last characters). An empty
    /// selection gets `placeholder`, selected, to type over.
    static func toggleWrap(in text: NSString, selection range: NSRange, prefix: String, suffix: String, placeholder: String) -> Edit {
        let selected = text.substring(with: range)
        let pl = (prefix as NSString).length, sl = (suffix as NSString).length
        if range.location >= pl, NSMaxRange(range) + sl <= text.length,
           text.substring(with: NSRange(location: range.location - pl, length: pl)) == prefix,
           text.substring(with: NSRange(location: NSMaxRange(range), length: sl)) == suffix {
            let outer = NSRange(location: range.location - pl, length: range.length + pl + sl)
            return Edit(range: outer, replacement: selected, selection: NSRange(location: outer.location, length: range.length))
        }
        let length = (selected as NSString).length
        if !selected.isEmpty, length >= pl + sl, selected.hasPrefix(prefix), selected.hasSuffix(suffix) {
            let inner = (selected as NSString).substring(with: NSRange(location: pl, length: length - pl - sl))
            return Edit(range: range, replacement: inner, selection: NSRange(location: range.location, length: (inner as NSString).length))
        }
        let body = selected.isEmpty ? placeholder : selected
        return Edit(range: range, replacement: prefix + body + suffix,
                    selection: NSRange(location: range.location + pl, length: (body as NSString).length))
    }

    private static let linkPattern = try! NSRegularExpression(pattern: #"\[([^\]\n]*)\]\(([^)\n]*)\)"#)

    /// ⌘K. Inside a link (or with one selected): back to its text. A selected web address becomes
    /// the link's target, with "link text" selected to type over; other selected text becomes the
    /// link's text, with "https://" selected for the address.
    static func toggleLink(in text: NSString, selection range: NSRange) -> Edit {
        let line = text.lineRange(for: range)
        for match in linkPattern.matches(in: text as String, range: line) {
            let whole = match.range
            guard range.location >= whole.location, NSMaxRange(range) <= NSMaxRange(whole) else { continue }
            let label = text.substring(with: match.range(at: 1))
            return Edit(range: whole, replacement: label, selection: NSRange(location: whole.location, length: (label as NSString).length))
        }
        let selected = text.substring(with: range)
        if selected.hasPrefix("http://") || selected.hasPrefix("https://") {
            let label = L10n.text("link text")
            return Edit(range: range, replacement: "[\(label)](\(selected))",
                        selection: NSRange(location: range.location + 1, length: (label as NSString).length))
        }
        let label = selected.isEmpty ? L10n.text("link text") : selected
        let labelLength = (label as NSString).length
        return Edit(range: range, replacement: "[\(label)](https://)",
                    selection: NSRange(location: range.location + labelLength + 3, length: 8))
    }

    // MARK: Lines

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static let headingPrefix = regex(#"^#{1,6}[ \t]+"#)
    /// Any list marker: a bullet, a number, a task's checkbox (with its bullet).
    private static let listPrefix = regex(#"^[ \t]*(?:[-+*][ \t]+(?:\[[ xX]\][ \t]+)?|\d{1,9}[.)][ \t]+)"#)
    private static let bulletPrefix = regex(#"^[ \t]*[-+*][ \t]+(?!\[[ xX]\])"#)
    private static let numberedPrefix = regex(#"^[ \t]*\d{1,9}[.)][ \t]+"#)
    private static let taskPrefix = regex(#"^[ \t]*[-+*][ \t]+\[[ xX]\][ \t]+"#)
    private static let quotePrefix = regex(#"^>[ \t]?"#)

    private static func matches(_ regex: NSRegularExpression, _ line: String) -> NSRange? {
        regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))?.range
    }

    private static func strip(_ regex: NSRegularExpression, _ line: String) -> String {
        guard let range = matches(regex, line) else { return line }
        return (line as NSString).replacingCharacters(in: range, with: "")
    }

    /// Rewrites every line the selection touches with `transform` (given each line and the index
    /// among the non-blank ones). The caret stays where it was in its line's text; a selection
    /// selects the rewritten lines.
    private static func rewriteLines(in text: NSString, selection: NSRange,
                                     _ transform: (_ line: String, _ index: Int) -> String) -> Edit {
        let lineRange = text.lineRange(for: selection)
        let block = text.substring(with: lineRange)
        var lines = block.components(separatedBy: "\n")
        let trailingNewline = block.hasSuffix("\n")
        if trailingNewline { lines.removeLast() }
        if lines.isEmpty { lines = [""] }
        var index = 0
        let rewritten = lines.map { line -> String in
            // A blank line between items stays blank (but a lone empty line gets the format).
            if line.trimmingCharacters(in: .whitespaces).isEmpty && lines.count > 1 { return line }
            defer { index += 1 }
            return transform(line, index)
        }
        var replacement = rewritten.joined(separator: "\n")
        if trailingNewline { replacement += "\n" }
        let contentLength = (replacement as NSString).length - (trailingNewline ? 1 : 0)
        let selectionAfter: NSRange
        if selection.length == 0 && lines.count == 1 {
            let delta = (rewritten[0] as NSString).length - (lines[0] as NSString).length
            let caret = max(lineRange.location, min(selection.location + delta, lineRange.location + contentLength))
            selectionAfter = NSRange(location: caret, length: 0)
        } else {
            selectionAfter = NSRange(location: lineRange.location, length: contentLength)
        }
        return Edit(range: lineRange, replacement: replacement, selection: selectionAfter)
    }

    private static func nonBlankLines(in text: NSString, selection: NSRange) -> [String] {
        text.substring(with: text.lineRange(for: selection)).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// No heading → # → ## → ### → no heading, decided by the first line, applied to every line.
    static func cycleHeading(in text: NSString, selection: NSRange) -> Edit {
        let first = text.substring(with: text.lineRange(for: NSRange(location: selection.location, length: 0)))
        let level = matches(headingPrefix, first).map { _ in first.prefix(while: { $0 == "#" }).count } ?? 0
        let next = level >= 3 ? 0 : level + 1
        return rewriteLines(in: text, selection: selection) { line, _ in
            let body = strip(headingPrefix, line)
            return next == 0 ? body : String(repeating: "#", count: next) + " " + body
        }
    }

    enum ListKind { case bullet, numbered, task }

    /// Makes the lines that kind of list item, or plain lines if they all are already. Another
    /// kind of list becomes this kind (a bulleted list numbered, not "1. - item").
    static func toggleList(_ kind: ListKind, in text: NSString, selection: NSRange) -> Edit {
        let own: NSRegularExpression
        switch kind {
        case .bullet: own = bulletPrefix
        case .numbered: own = numberedPrefix
        case .task: own = taskPrefix
        }
        let lines = nonBlankLines(in: text, selection: selection)
        let removing = !lines.isEmpty && lines.allSatisfy { matches(own, $0) != nil }
        return rewriteLines(in: text, selection: selection) { line, index in
            let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
            let body = strip(listPrefix, line)
            if removing { return body }
            let marker: String
            switch kind {
            case .bullet: marker = "- "
            case .numbered: marker = "\(index + 1). "
            case .task: marker = "- [ ] "
            }
            // A list item keeps its indentation (a nested item stays nested).
            return (matches(listPrefix, line) != nil ? indent : "") + marker + body
        }
    }

    static func toggleQuote(in text: NSString, selection: NSRange) -> Edit {
        let lines = nonBlankLines(in: text, selection: selection)
        let removing = !lines.isEmpty && lines.allSatisfy { matches(quotePrefix, $0) != nil }
        return rewriteLines(in: text, selection: selection) { line, _ in
            removing ? strip(quotePrefix, line) : "> " + line
        }
    }

    // MARK: Blocks

    private static func isFence(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
    }

    /// Fences the selected lines (or a placeholder, selected) as a code block; inside a code block
    /// whose fences are just around the selected lines, or with the fences selected too, removes
    /// the fences.
    static func toggleCodeBlock(in text: NSString, selection: NSRange) -> Edit {
        let lines = text.lineRange(for: selection)
        // The fences just outside the selected lines.
        if lines.location > 0, NSMaxRange(lines) < text.length {
            let before = text.lineRange(for: NSRange(location: lines.location - 1, length: 0))
            let after = text.lineRange(for: NSRange(location: NSMaxRange(lines), length: 0))
            if isFence(text.substring(with: before)), isFence(text.substring(with: after)) {
                let body = text.substring(with: lines)
                let whole = NSRange(location: before.location, length: NSMaxRange(after) - before.location)
                return Edit(range: whole, replacement: body,
                            selection: NSRange(location: before.location, length: (body as NSString).length - (body.hasSuffix("\n") ? 1 : 0)))
            }
        }
        // The fences selected with the code.
        var selectedLines = text.substring(with: lines).components(separatedBy: "\n")
        if selectedLines.last == "" { selectedLines.removeLast() }
        if selectedLines.count >= 2, let first = selectedLines.first, let last = selectedLines.last, isFence(first), isFence(last) {
            let inner = selectedLines.dropFirst().dropLast().joined(separator: "\n")
            let trailing = text.substring(with: lines).hasSuffix("\n") ? "\n" : ""
            let body = inner.isEmpty ? "" : inner + trailing
            return Edit(range: lines, replacement: body, selection: NSRange(location: lines.location, length: (inner as NSString).length))
        }
        // Fence it: whole lines if the selection spans lines, else the selection (as on the Mac).
        let range = selection.length > 0 && text.substring(with: selection).contains("\n") ? lines : selection
        let selected = text.substring(with: range)
        let body = selected.isEmpty ? L10n.text("code") : selected
        let needsLeadingNewline = range.location > 0 && text.character(at: range.location - 1) != 0x0A
        let replacement = (needsLeadingNewline ? "\n" : "") + "```\n" + body + (body.hasSuffix("\n") ? "" : "\n") + "```\n"
        let bodyLength = (body as NSString).length - (body.hasSuffix("\n") ? 1 : 0)
        return Edit(range: range, replacement: replacement,
                    selection: NSRange(location: range.location + (needsLeadingNewline ? 1 : 0) + 4, length: bodyLength))
    }
}
