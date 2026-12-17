import Foundation

/// How a find matches within words (the find bar's Contains / Starts With / Full Word / Ends With).
enum FindMatching: Int {
    case contains = 0, startsWith = 1, fullWord = 2, endsWith = 3
}

/// Find matches in text, and which of them is current after the text changed.
///
/// The preview draws its own find highlights from rectangles WebKit reports. When the page is
/// replaced (a background reload, a re-render after an edit), those rectangles are for the old
/// page, so the page finds the matches again (preview-bridge.js, the same rules as here) and
/// picks the current one: the new match nearest to where the old current match was, mapped
/// through the change.
enum FindMatchLogic {
    /// Non-overlapping matches of `query` in `text`, in order (UTF-16 ranges). Ignoring case also
    /// ignores accents, as WebKit's find does ("cafe" finds "Café").
    static func matches(in text: NSString, query: String, caseInsensitive: Bool, matching: FindMatching) -> [NSRange] {
        let q = query as NSString
        guard q.length > 0 else { return [] }
        let options: NSString.CompareOptions = caseInsensitive ? [.caseInsensitive, .diacriticInsensitive] : []
        var result: [NSRange] = []
        var location = 0
        while location < text.length {
            let found = text.range(of: query, options: options, range: NSRange(location: location, length: text.length - location))
            guard found.location != NSNotFound else { break }
            if accepts(found, in: text, matching: matching) { result.append(found) }
            location = NSMaxRange(found)
        }
        return result
    }

    private static func isWordCharacter(_ c: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return true } // half of a surrogate pair: part of a character
        return CharacterSet.alphanumerics.contains(scalar) || c == 0x5F
    }

    private static func startsWord(_ range: NSRange, in text: NSString) -> Bool {
        range.location == 0 || !isWordCharacter(text.character(at: range.location - 1))
    }

    private static func endsWord(_ range: NSRange, in text: NSString) -> Bool {
        NSMaxRange(range) >= text.length || !isWordCharacter(text.character(at: NSMaxRange(range)))
    }

    private static func accepts(_ range: NSRange, in text: NSString, matching: FindMatching) -> Bool {
        switch matching {
        case .contains: return true
        case .startsWith: return startsWord(range, in: text)
        case .endsWith: return endsWord(range, in: text)
        case .fullWord: return startsWord(range, in: text) && endsWord(range, in: text)
        }
    }

    /// Where `offset` in `old` ends up in `new`, when the text between their common prefix and
    /// suffix was replaced. An offset inside the replaced span goes to the end of its replacement.
    static func mapOffset(_ offset: Int, from old: NSString, to new: NSString) -> Int {
        let (prefix, suffix) = commonAffixes(old, new)
        if offset <= prefix { return offset }
        let oldChangeEnd = old.length - suffix
        let newChangeEnd = new.length - suffix
        if offset >= oldChangeEnd { return offset + (newChangeEnd - oldChangeEnd) }
        return newChangeEnd
    }

    /// Lengths (UTF-16) of the common prefix and suffix of two strings (not overlapping).
    static func commonAffixes(_ a: NSString, _ b: NSString) -> (prefix: Int, suffix: Int) {
        let limit = min(a.length, b.length)
        var prefix = 0
        while prefix < limit && a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        if prefix > 0, prefix < limit, UTF16.isLeadSurrogate(a.character(at: prefix - 1)) { prefix -= 1 }
        var suffix = 0
        while suffix < limit - prefix && a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        if suffix > 0, suffix < limit - prefix, UTF16.isTrailSurrogate(a.character(at: a.length - suffix)) { suffix -= 1 }
        return (prefix, suffix)
    }

    /// The match nearest to `offset`, by its start; a tie goes to the earlier match. Nil if none.
    static func nearestMatch(to offset: Int, starts: [Int]) -> Int? {
        var best: Int?
        for (i, start) in starts.enumerated() {
            guard let b = best else { best = i; continue }
            if abs(start - offset) < abs(starts[b] - offset) { best = i }
        }
        return best
    }

    /// The current match after the text changed from `old` to `new`: the new match nearest to
    /// the old current match's position, mapped through the change. Nil if nothing matches now
    /// (or nothing was current).
    static func currentMatchAfterChange(oldCurrentOffset: Int?, oldText: NSString, newText: NSString,
                                        newMatchStarts: [Int]) -> Int? {
        guard let oldCurrentOffset else { return nil }
        return nearestMatch(to: mapOffset(oldCurrentOffset, from: oldText, to: newText), starts: newMatchStarts)
    }
}
