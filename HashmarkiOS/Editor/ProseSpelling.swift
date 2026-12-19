import UIKit

/// The editor's spelling marks: every misspelled word in the prose, underlined.
///
/// iOS's own checking (`spellCheckingType`) looks only at the word just typed: pasted text, and
/// the text a document opens with, are never checked, so a misspelling there stays unmarked
/// until a word is typed right after it. So the editor checks the prose itself with
/// UITextChecker a moment after each change (the whole text, or around what's on screen in a
/// long one), with iOS's checking off so a typed word isn't underlined twice. Code blocks, code
/// spans, URLs, link targets and HTML tags aren't prose and aren't checked.
enum ProseSpelling {
    /// Texts up to this length (UTF-16) are checked whole; longer ones around the view.
    static let wholeTextLimit = 200_000
    /// How far around the view a long text is checked.
    static let aroundView = 20_000

    /// A misspelling's attributes: marked, and underlined so TextKit asks the layout manager to
    /// draw it (SpellingLayoutManager draws iOS's own mark instead of a line).
    static let underline: [NSAttributedString.Key: Any] = [
        .underlineStyle: NSUnderlineStyle.single.rawValue,
        .misspelled: true,
    ]

    /// iOS's mark: round red dots under the word (measured from its own, at 3x).
    static let dotDiameter: CGFloat = 2.75
    static let dotPitch: CGFloat = 4.1
    static let dotDrop: CGFloat = 1.6

    /// Draws the mark under a word from `minX` to `maxX` whose baseline is at `baseline`.
    static func drawMark(from minX: CGFloat, to maxX: CGFloat, baseline: CGFloat) {
        let width = maxX - minX
        let count = max(1, Int((width - dotDiameter) / dotPitch) + 1)
        var x = minX + (width - CGFloat(count - 1) * dotPitch) / 2
        UIColor.systemRed.setFill()
        for _ in 0..<count {
            UIBezierPath(ovalIn: CGRect(x: x - dotDiameter / 2, y: baseline + dotDrop - dotDiameter / 2,
                                        width: dotDiameter, height: dotDiameter)).fill()
            x += dotPitch
        }
    }

    private static let skippedPatterns: [(NSRegularExpression, Int)] = [
        (try! NSRegularExpression(pattern: "``[^\\n]+?``|`[^`\\n]+`"), 0), // code spans
        (try! NSRegularExpression(pattern: "\\]\\(([^)\\n]*)\\)"), 1), // link and image targets
        (try! NSRegularExpression(pattern: "<[^>\\n]+>"), 0), // autolinks and HTML tags
        (try! NSRegularExpression(pattern: "^ {0,3}\\[[^\\]\\n]+\\]:[^\\n]*", options: .anchorsMatchLines), 0), // link definitions
    ]
    private static let links = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The parts of `range` in `text` that aren't prose: code blocks (as the highlighter found
    /// them), code spans, URLs, link targets and HTML tags.
    static func skippedRanges(in text: NSString, range: NSRange, codeBlocks: [NSRange]) -> [NSRange] {
        var skipped = codeBlocks.filter { NSIntersectionRange($0, range).length > 0 }
        let string = text as String
        for (pattern, group) in skippedPatterns {
            for match in pattern.matches(in: string, range: range) {
                let r = match.range(at: group)
                if r.location != NSNotFound, r.length > 0 { skipped.append(r) }
            }
        }
        for match in links.matches(in: string, range: range) { skipped.append(match.range) }
        return skipped
    }

    /// The misspelled words in `range` of `text`, outside code, URLs and the like.
    static func misspellings(in text: NSString, range: NSRange, codeBlocks: [NSRange], language: String,
                             checker: UITextChecker) -> [NSRange] {
        guard range.length > 0 else { return [] }
        // The text with what isn't prose blanked out (the same length, so ranges carry over).
        let prose = NSMutableString(string: text.substring(with: range))
        for skip in skippedRanges(in: text, range: range, codeBlocks: codeBlocks) {
            let r = NSIntersectionRange(skip, range)
            guard r.length > 0 else { continue }
            prose.replaceCharacters(in: NSRange(location: r.location - range.location, length: r.length),
                                    with: String(repeating: " ", count: r.length))
        }
        let string = prose as String
        var found: [NSRange] = []
        var start = 0
        while start < prose.length {
            let r = checker.rangeOfMisspelledWord(in: string, range: NSRange(location: 0, length: prose.length),
                                                  startingAt: start, wrap: false, language: language)
            guard r.location != NSNotFound, r.length > 0 else { break }
            found.append(NSRange(location: r.location + range.location, length: r.length))
            start = NSMaxRange(r)
        }
        return found
    }

    /// The checker's language for what's being typed (the keyboard's language, else the
    /// person's preferred ones).
    static func language(typing input: String?) -> String? {
        let available = UITextChecker.availableLanguages
        for candidate in [input].compactMap({ $0 }) + Locale.preferredLanguages {
            let name = candidate.replacingOccurrences(of: "-", with: "_")
            if available.contains(name) { return name }
            let code = String(name.prefix { $0 != "_" })
            if let match = available.first(where: { $0 == code || $0.hasPrefix(code + "_") }) { return match }
        }
        return available.first
    }

    /// Where `ranges` (misspellings in the old text) are after an edit: `edited` is the edit's
    /// range in the new text, `delta` the change in length. A word the edit touches is dropped
    /// until it's checked again.
    static func ranges(_ ranges: [NSRange], afterEditing edited: NSRange, delta: Int) -> [NSRange] {
        let oldEnd = edited.location + edited.length - delta
        return ranges.compactMap { r in
            if NSMaxRange(r) < edited.location { return r }
            if r.location > oldEnd { return NSRange(location: r.location + delta, length: r.length) }
            return nil
        }
    }
}

extension NSAttributedString.Key {
    /// A misspelled word in the editor (ProseSpelling).
    static let misspelled = NSAttributedString.Key("HashmarkMisspelled")
}

/// The editor's layout manager: draws a misspelled word's mark as iOS does (round red dots),
/// and every other underline as usual.
final class SpellingLayoutManager: NSLayoutManager {
    override func drawUnderline(forGlyphRange glyphRange: NSRange, underlineType: NSUnderlineStyle, baselineOffset: CGFloat,
                                lineFragmentRect: CGRect, lineFragmentGlyphRange: NSRange, containerOrigin: CGPoint) {
        let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard let storage = textStorage, characters.location < storage.length,
              storage.attribute(.misspelled, at: characters.location, effectiveRange: nil) != nil,
              let container = textContainer(forGlyphAt: glyphRange.location, effectiveRange: nil) else {
            return super.drawUnderline(forGlyphRange: glyphRange, underlineType: underlineType, baselineOffset: baselineOffset,
                                       lineFragmentRect: lineFragmentRect, lineFragmentGlyphRange: lineFragmentGlyphRange,
                                       containerOrigin: containerOrigin)
        }
        let word = boundingRect(forGlyphRange: glyphRange, in: container)
        let baseline = lineFragmentRect.minY + location(forGlyphAt: glyphRange.location).y
        ProseSpelling.drawMark(from: containerOrigin.x + word.minX, to: containerOrigin.x + word.maxX,
                               baseline: containerOrigin.y + baseline)
    }
}
