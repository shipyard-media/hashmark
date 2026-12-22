import Foundation

/// The fenced code blocks (``` or ~~~, fences included) of the editor's text, sorted
/// and non-overlapping, with O(log n) lookups.
///
/// Built by one linear scan over the UTF-16 text, with no per-line strings or regex
/// matching, so a 10 MB document indexes in milliseconds. The highlighter used to rescan
/// the whole document on every keystroke and check every match against every block
/// (O(matches × blocks)), which froze the editor on very large files.
struct CodeBlockIndex: Equatable {
    private(set) var ranges: [NSRange] = []
    /// Lengths of each block's opening and closing fence lines (line break included; 0 = unclosed).
    private var fenceLines: [(open: Int, close: Int)] = []

    init() {}

    /// An index of known blocks (sorted, non-overlapping), e.g. for tests.
    init(ranges: [NSRange]) {
        self.ranges = ranges
        fenceLines = ranges.map { _ in (open: 0, close: 0) }
    }

    static func == (a: CodeBlockIndex, b: CodeBlockIndex) -> Bool { a.ranges == b.ranges }

    init(scanning text: NSString) {
        let length = text.length
        guard length > 0 else { return }
        var buffer = [unichar](repeating: 0, count: length)
        text.getCharacters(&buffer, range: NSRange(location: 0, length: length))
        (ranges, fenceLines) = buffer.withUnsafeBufferPointer { Self.scan($0) }
    }

    private static func isLineBreak(_ c: unichar) -> Bool {
        c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 || c == 0x85
    }

    private static func scan(_ s: UnsafeBufferPointer<unichar>) -> ([NSRange], [(open: Int, close: Int)]) {
        let n = s.count
        var result: [NSRange] = []
        var lines: [(open: Int, close: Int)] = []
        var openStart = -1
        var openLine = 0
        var openChar: unichar = 0
        var openCount = 0
        var lineStart = 0
        while lineStart < n {
            // The line's content ends at the first line break; the enclosing range includes it (\r\n counts as one).
            var contentEnd = lineStart
            while contentEnd < n, !isLineBreak(s[contentEnd]) { contentEnd += 1 }
            var next = contentEnd
            if next < n { next += (s[next] == 0x0D && next + 1 < n && s[next + 1] == 0x0A) ? 2 : 1 }

            // Up to three spaces or tabs, then a run of 3+ backticks or tildes.
            var i = lineStart
            while i < contentEnd, i - lineStart < 3, s[i] == 0x20 || s[i] == 0x09 { i += 1 }
            if i < contentEnd, s[i] == 0x60 || s[i] == 0x7E {
                let marker = s[i]
                var j = i
                while j < contentEnd, s[j] == marker { j += 1 }
                let count = j - i
                if count >= 3 {
                    if openStart >= 0 {
                        // A closing fence: same character, at least as long, then only whitespace.
                        var onlyMarker = marker == openChar && count >= openCount
                        var k = j
                        while onlyMarker, k < contentEnd {
                            if s[k] != 0x20 && s[k] != 0x09 { onlyMarker = false }
                            k += 1
                        }
                        if onlyMarker {
                            result.append(NSRange(location: openStart, length: next - openStart))
                            lines.append((openLine, next - lineStart))
                            openStart = -1
                        }
                    } else {
                        openStart = lineStart
                        openLine = next - lineStart
                        openChar = marker
                        openCount = count
                    }
                }
            }
            lineStart = next
        }
        if openStart >= 0 {
            result.append(NSRange(location: openStart, length: n - openStart))
            lines.append((openLine, 0))
        }
        return (result, lines)
    }

    // MARK: Editing

    /// Keeps the index current after an edit (`edited` and `delta` as NSTextStorage reports
    /// them). Edits that can't change which lines are fences (typing inside a block or a
    /// paragraph) just move the blocks after them; anything that touches a fence line, or
    /// adds a line that could be one, rescans.
    /// - Returns: true when the fence structure was rescanned, so later text may have
    ///   changed from code to prose or the reverse and must be restyled.
    @discardableResult
    mutating func update(afterEditing edited: NSRange, changeInLength delta: Int, in text: NSString) -> Bool {
        let oldEdit = NSRange(location: edited.location, length: max(0, edited.length - delta))
        // The lines the edit touches, including the one that now starts right after it
        // (inserting a line break mid-line turns the rest of that line into a new line).
        let start = min(edited.location, text.length)
        let paragraph = text.paragraphRange(for: NSRange(location: start, length: min(edited.length + 1, text.length - start)))
        let added = text.substring(with: paragraph)
        if touchesFence(oldEdit) || added.contains("```") || added.contains("~~~") {
            self = CodeBlockIndex(scanning: text)
            return true
        }
        let oldEnd = NSMaxRange(oldEdit)
        for i in ranges.indices {
            if ranges[i].location >= oldEnd {
                ranges[i].location += delta
            } else if NSMaxRange(ranges[i]) >= oldEnd {
                ranges[i].length += delta // the edit is inside this block's body
            }
        }
        return false
    }

    /// True if `edit` overlaps or touches (inclusively) any opening or closing fence line.
    func touchesFence(_ edit: NSRange) -> Bool {
        func touches(_ a: NSRange, _ b: NSRange) -> Bool { a.location <= NSMaxRange(b) && b.location <= NSMaxRange(a) }
        var i = firstEnding(after: max(0, edit.location - 1))
        while i < ranges.count, ranges[i].location <= NSMaxRange(edit) {
            let r = ranges[i]
            if touches(edit, NSRange(location: r.location, length: fenceLines[i].open))
                || touches(edit, NSRange(location: NSMaxRange(r) - fenceLines[i].close, length: fenceLines[i].close)) { return true }
            i += 1
        }
        return false
    }

    /// Index of the first block that ends after `location`.
    private func firstEnding(after location: Int) -> Int {
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= location { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// True if `range` overlaps a code block.
    func intersects(_ range: NSRange) -> Bool {
        let i = firstEnding(after: range.location)
        return i < ranges.count && ranges[i].location < NSMaxRange(range)
    }

    /// True if `location` is inside a code block.
    func contains(_ location: Int) -> Bool {
        let i = firstEnding(after: location)
        return i < ranges.count && ranges[i].location <= location
    }

    /// The blocks that overlap `range`.
    func blocks(overlapping range: NSRange) -> ArraySlice<NSRange> {
        var i = firstEnding(after: range.location)
        let start = i
        while i < ranges.count, ranges[i].location < NSMaxRange(range) { i += 1 }
        return ranges[start..<i]
    }
}
