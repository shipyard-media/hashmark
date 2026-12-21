import AppKit
import XCTest
@testable import Hashmark
@testable import HashmarkCore

/// Very large documents (megabytes): nothing may be superlinear, and the editor must stay
/// responsive. The end-to-end Release check (10 MB opens in under 2 s, no main-thread
/// stall over 250 ms) is scripts/measure-large.sh; these catch regressions in Debug.
final class LargeDocumentTests: XCTestCase {

    /// A seeded generator, so a failing random case can be reproduced.
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: Fixtures

    /// The code-fence scan the editor used before CodeBlockIndex (kept as the reference).
    static func referenceCodeRanges(in text: NSString) -> [NSRange] {
        let fence = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(`{3,}|~{3,})"#, options: [.anchorsMatchLines])
        var ranges: [NSRange] = []
        var openStart: Int?
        var openFence = ""
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byLines, .substringNotRequired]) { _, lineRange, enclosingRange, _ in
            let line = text.substring(with: lineRange)
            if let match = fence.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                let marker = (line as NSString).substring(with: match.range(at: 1))
                if let start = openStart {
                    if marker.first == openFence.first, marker.count >= openFence.count,
                       line.trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == marker.first }) {
                        ranges.append(NSRange(location: start, length: NSMaxRange(enclosingRange) - start))
                        openStart = nil
                    }
                } else {
                    openStart = lineRange.location
                    openFence = marker
                }
            }
        }
        if let start = openStart { ranges.append(NSRange(location: start, length: text.length - start)) }
        return ranges
    }

    static let linePieces = ["```", "```swift", "~~~", "````", "   ```", "    ```", "\t```", "``` ```", "~~~~ ", "```  ",
                             "`` not a fence", "text", "", "more text here", "- item", "# Heading", "``x", "~~~python"]
    static let separators = ["\n", "\n", "\n", "\r\n", "\r"]

    static func randomDocument<G: RandomNumberGenerator>(lines: Int, using rng: inout G) -> String {
        (0..<lines).map { _ in linePieces.randomElement(using: &rng)! + separators.randomElement(using: &rng)! }.joined()
    }

    /// A realistic document of about `bytes` UTF-8 bytes.
    static func largeDocument(bytes: Int) -> String {
        var parts = ["# A very large document\n\n"]
        var size = 0, i = 0
        while size < bytes {
            i += 1
            let block = """
            ## Section \(i)

            Paragraph \(i) with **bold**, *italic*, `code`, a [link](https://example.com/\(i)) and ~~strike~~.

            - [ ] task \(i)
            - [x] done \(i)

            ```swift
            func f\(i)(x: Int) -> Int {
                return x * \(i) // comment

                // after a blank line inside the block
            }
            ```

            | Column | Value |
            | --- | --- |
            | a\(i) | \(i) |

            > Quote \(i).


            """
            parts.append(block)
            size += block.utf8.count
        }
        return parts.joined()
    }

    // MARK: Code-block index

    func testCodeBlockIndexMatchesTheReferenceScanner() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            let text = Self.randomDocument(lines: Int.random(in: 0...40, using: &rng), using: &rng) as NSString
            XCTAssertEqual(CodeBlockIndex(scanning: text).ranges, Self.referenceCodeRanges(in: text), "\(text.debugDescription)")
        }
    }

    func testIncrementalUpdatesMatchAFullRescan() {
        for seed in UInt64(1)...60 {
            var rng = SeededGenerator(state: seed)
            let text = NSMutableString(string: Self.randomDocument(lines: 60, using: &rng))
            var blocks = CodeBlockIndex(scanning: text)
            var lines = LineIndex(scanning: text)
            for step in 0..<300 {
                let location = Int.random(in: 0...text.length, using: &rng)
                let length = Int.random(in: 0...min(12, text.length - location), using: &rng)
                let replacement: String
                switch Int.random(in: 0..<5, using: &rng) {
                case 0: replacement = ""
                case 1: replacement = String("ab `~\n\r".randomElement(using: &rng)!)
                case 2: replacement = Self.linePieces.randomElement(using: &rng)! + "\n"
                case 3: replacement = "\r\n"
                default: replacement = "word"
                }
                text.replaceCharacters(in: NSRange(location: location, length: length), with: replacement)
                let edited = NSRange(location: location, length: (replacement as NSString).length)
                let delta = (replacement as NSString).length - length
                blocks.update(afterEditing: edited, changeInLength: delta, in: text)
                lines.update(afterEditing: edited, changeInLength: delta, in: text)
                let expected = CodeBlockIndex(scanning: text).ranges
                guard blocks.ranges == expected else {
                    return XCTFail("seed \(seed), edit \(step): code blocks \(blocks.ranges), expected \(expected)")
                }
                for offset in stride(from: 0, through: text.length, by: 7) + [text.length]
                where lines.lineNumber(at: offset) != TaskListEditor.lineNumber(atUTF16Offset: offset, in: text) {
                    return XCTFail("seed \(seed), edit \(step): wrong line number at \(offset)")
                }
            }
        }
    }

    func testLookupsMatchALinearSearch() {
        var rng = SystemRandomNumberGenerator()
        let text = Self.randomDocument(lines: 300, using: &rng) as NSString
        let index = CodeBlockIndex(scanning: text)
        for _ in 0..<2_000 {
            let location = Int.random(in: 0..<text.length, using: &rng)
            let range = NSRange(location: location, length: Int.random(in: 1...min(30, text.length - location), using: &rng))
            XCTAssertEqual(index.intersects(range), index.ranges.contains { NSIntersectionRange($0, range).length > 0 })
            XCTAssertEqual(index.contains(location), index.ranges.contains { NSLocationInRange(location, $0) })
            XCTAssertEqual(Array(index.blocks(overlapping: range)),
                           index.ranges.filter { $0.location < NSMaxRange(range) && NSMaxRange($0) > range.location })
        }
    }

    // MARK: Opening part

    func testOpeningPartOfALargeDocument() throws {
        XCTAssertNil(MarkdownRenderer.openingPart(of: Self.largeDocument(bytes: 100_000)))
        let document = Self.largeDocument(bytes: 2_000_000) + "\n[ref]: https://example.com/ref\n[^note]: A footnote.\n"
        let opening = try XCTUnwrap(MarkdownRenderer.openingPart(of: document))
        XCTAssertLessThan(opening.utf8.count, 200_000)
        XCTAssertGreaterThanOrEqual(opening.utf8.count, MarkdownRenderer.openingLength)
        // It's the start of the document, cut outside any code block, plus the link definitions.
        let body = opening.components(separatedBy: "\n[ref]: https://example.com/ref\n")
        XCTAssertEqual(body.count, 2)
        XCTAssertTrue(document.hasPrefix(body[0]))
        XCTAssertEqual(body[0].components(separatedBy: "```").count % 2, 1, "cut inside a code block")
        XCTAssertFalse(opening.contains("[^note]:"))
        XCTAssertTrue(MarkdownRenderer.render(opening).html.contains("<h1"))
    }

    func testOpeningPartNeverCutsInsideMathOrFences() throws {
        // At the cut point the document is inside a long code block (with blank lines), then display math.
        // (The math follows the closing fence directly, so the first blank line after the
        // code block is inside the math.)
        var document = String(repeating: "Filler paragraph text.\n\n", count: MarkdownRenderer.openingLength / 24 - 20)
        document += "```\n" + String(repeating: "code line\n\n", count: 400) + "```\n"
        document += "$$\n" + String(repeating: "x + y\n\n", count: 200) + "$$\n\n"
        document += String(repeating: "Tail paragraph.\n\n", count: MarkdownRenderer.openingThreshold / 17)
        let opening = try XCTUnwrap(MarkdownRenderer.openingPart(of: document))
        XCTAssertTrue(opening.contains("x + y\n\n$$\n"), "cut must come after the math block")
        XCTAssertEqual(opening.components(separatedBy: "```").count, 3)
    }

    // MARK: Scaling

    private func time(_ body: () -> Void) -> Double {
        var best = Double.infinity
        for _ in 0..<2 {
            let start = CFAbsoluteTimeGetCurrent()
            body()
            best = min(best, CFAbsoluteTimeGetCurrent() - start)
        }
        return best
    }

    /// SwiftSoup 2.9.6 appended children in O(n) each (a lazy array copied on every append),
    /// so a document with many top-level blocks took quadratic time: 10 MB never finished.
    func testRenderingScalesLinearly() {
        func document(_ paragraphs: Int) -> String {
            (0..<paragraphs).map { "Paragraph \($0) with **bold** and a [link](https://example.com/\($0)).\n\n- item \($0)\n" }.joined(separator: "\n")
        }
        let small = document(2_000), large = document(16_000)
        let smallTime = time { _ = MarkdownRenderer.render(small) }
        let largeTime = time { _ = MarkdownRenderer.render(large) }
        // Linear is 8x; quadratic would be 64x.
        XCTAssertLessThan(largeTime / smallTime, 20, String(format: "%.0f ms vs %.0f ms", smallTime * 1000, largeTime * 1000))
    }

    func testLineNumbersMatchTheReference() {
        func reference(_ offset: Int, _ text: NSString) -> Int {
            var line = 1
            for index in 0..<min(max(offset, 0), text.length) {
                let ch = text.character(at: index)
                if ch == 0x0D || (ch == 0x0A && (index == 0 || text.character(at: index - 1) != 0x0D)) { line += 1 }
            }
            return line
        }
        var rng = SystemRandomNumberGenerator()
        let text = (Self.randomDocument(lines: 3_000, using: &rng) + "\r\n\n\r\r") as NSString
        for offset in [-1, 0, 1, 16_383, 16_384, 16_385, text.length - 1, text.length, text.length + 5]
            + (0..<200).map({ _ in Int.random(in: 0...text.length, using: &rng) }) {
            XCTAssertEqual(TaskListEditor.lineNumber(atUTF16Offset: offset, in: text), reference(offset, text), "offset \(offset)")
        }
    }

    // MARK: Editor

    private func makeEditor(_ text: String) -> (MarkdownHighlighter, NSTextStorage) {
        let highlighter = MarkdownHighlighter(font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        let storage = NSTextStorage(string: text)
        storage.delegate = highlighter
        return (highlighter, storage)
    }

    private func waitUntilFullyHighlighted(_ highlighter: MarkdownHighlighter, timeout: TimeInterval = 120) {
        let deadline = Date().addingTimeInterval(timeout)
        while highlighter.progressiveCursor != nil, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(highlighter.progressiveCursor, "progressive highlighting did not finish")
    }

    func testProgressiveHighlightingMatchesHighlightingAtOnce() {
        let text = Self.largeDocument(bytes: 700_000)
        let (progressive, a) = makeEditor(text)
        progressive.highlightAll(a)
        XCTAssertNotNil(progressive.progressiveCursor, "a 700 KB document is highlighted progressively")
        waitUntilFullyHighlighted(progressive)
        let (atOnce, b) = makeEditor(text)
        atOnce.progressiveThreshold = .max
        atOnce.highlightAll(b)
        XCTAssertEqual(a, b)
    }

    func testHugeDocumentAppearsAtOnceAndTypingStaysFast() {
        // HASHMARK_NO_LATENCY_BARS=1 (CI's shared VMs): every check but the wall-clock bars.
        let timed = ProcessInfo.processInfo.environment["HASHMARK_NO_LATENCY_BARS"] != "1"
        let text = Self.largeDocument(bytes: 10_000_000)
        let (highlighter, storage) = makeEditor(text)
        var start = CFAbsoluteTimeGetCurrent()
        highlighter.highlightAll(storage)
        // Debug build: indexing 10 MB plus the first slice. Highlighting everything at once
        // took 3.2 s in Release (far longer here); Release opening is checked by measure-large.sh.
        if timed { XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 2.0, "the first slice must not hold up opening") }
        XCTAssertNotNil(highlighter.progressiveCursor, "a 10 MB document is highlighted progressively")

        // Typing in the middle of a 10 MB document (inside and outside code blocks), Debug build.
        let ns = storage.string as NSString
        for needle in ["Paragraph 20000 with", "return x * 20000"] {
            let location = ns.range(of: needle).location
            XCTAssertNotEqual(location, NSNotFound)
            start = CFAbsoluteTimeGetCurrent()
            storage.replaceCharacters(in: NSRange(location: location, length: 0), with: "z")
            if timed { XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.1, "a keystroke took too long: \(needle)") }
        }
        XCTAssertEqual(highlighter.codeBlocks.ranges, CodeBlockIndex(scanning: storage.string as NSString).ranges)

        // Live mode: moving the caret only restyles two lines.
        highlighter.live = LiveStyler(bodyFont: .systemFont(ofSize: 15), monoFont: .monospacedSystemFont(ofSize: 13, weight: .regular))
        start = CFAbsoluteTimeGetCurrent()
        for offset in stride(from: 5_000_000, to: 5_000_000 + 2_000, by: 100) {
            highlighter.updateReveal(storage, to: NSRange(location: offset, length: 0))
        }
        if timed { XCTAssertLessThan((CFAbsoluteTimeGetCurrent() - start) / 20, 0.02, "a caret move in Live mode took too long") }
    }

    /// Incremental highlighting after edits matches a fresh full highlight of the same text,
    /// including setext headings, fenced code, and opening or closing a fence.
    func testIncrementalHighlightingMatchesAFullPass() {
        let original = """
        Title
        =====

        A paragraph with **bold** and `code`.

        ```swift
        let x = 1
        # not a heading
        ```

        After the fence.

        Setext candidate
        ---

        | Column | Value |
        | --- | --- |
        | a1 | 1 |

        """
        func restyledByEditing(_ edits: [(NSRange, String)]) -> (NSTextStorage, NSTextStorage) {
            let (incremental, edited) = makeEditor(original)
            incremental.highlightAll(edited)
            for (range, replacement) in edits {
                edited.replaceCharacters(in: range, with: replacement)
            }
            let (full, fresh) = makeEditor(edited.string)
            full.highlightAll(fresh)
            return (edited, fresh)
        }
        func assertSame(_ pair: (NSTextStorage, NSTextStorage), _ message: String) {
            XCTAssertEqual(pair.0.string, pair.1.string, message)
            XCTAssertEqual(pair.0, pair.1, message)
        }

        let ns = original as NSString
        assertSame(restyledByEditing([(NSRange(location: ns.range(of: "bold").location, length: 0), "very ")]),
                   "typing in a paragraph")
        assertSame(restyledByEditing([(NSRange(location: ns.range(of: "=====").location, length: 5), "=====")]),
                   "editing a setext underline")
        assertSame(restyledByEditing([(NSRange(location: ns.range(of: "let x").location, length: 0), "z")]),
                   "typing inside a fence")
        let fence = ns.range(of: "```swift")
        assertSame(restyledByEditing([(NSRange(location: fence.location, length: 3), "")]),
                   "removing an opening fence restyles the former code")
        assertSame(restyledByEditing([(NSRange(location: ns.range(of: "After the fence").location, length: 0), "```\n")]),
                   "opening a fence restyles the rest of the document")
        assertSame(restyledByEditing([(NSRange(location: ns.range(of: "a1").location, length: 0), "z")]),
                   "typing in a table cell")
    }

    /// A character edit restyles a neighbourhood, not the whole document.
    func testACharacterEditDoesNotRestyleTheWholeDocument() {
        let text = (1...400).map { "Paragraph \($0) with **bold** and `code`.\n\n" }.joined()
        let (highlighter, storage) = makeEditor(text)
        highlighter.highlightAll(storage)
        var styled = 0
        highlighter.didStyle = { _, range in styled += range.length }
        let location = (storage.string as NSString).range(of: "Paragraph 200").location
        storage.replaceCharacters(in: NSRange(location: location, length: 0), with: "z")
        XCTAssertGreaterThan(styled, 0, "the edit restyled something")
        XCTAssertLessThan(styled, storage.length / 4, "styled \(styled) of \(storage.length)")
        highlighter.didStyle = nil
    }

    /// Replace All is one edit per match. Incremental highlighting keeps that linear in the
    /// matches, not matches × document size, and the result matches a full highlight.
    func testReplaceAllOnALargeDocumentStaysIncremental() {
        let timed = ProcessInfo.processInfo.environment["HASHMARK_NO_LATENCY_BARS"] != "1"
        let paragraph = "The station reports the tide and the station id.\n\n"
        let text = String(repeating: paragraph, count: 1_200) // ~60 KB, under the old 300_000 full-pass cutoff
        let (highlighter, storage) = makeEditor(text)
        highlighter.highlightAll(storage)
        var styled = 0
        highlighter.didStyle = { _, range in styled += range.length }
        let start = CFAbsoluteTimeGetCurrent()
        var replacements = 0
        while true {
            let found = (storage.string as NSString).range(of: "station")
            if found.location == NSNotFound { break }
            storage.replaceCharacters(in: found, with: "harbour")
            replacements += 1
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        highlighter.didStyle = nil
        XCTAssertEqual(replacements, 2_400)
        XCTAssertFalse(storage.string.contains("station"))
        // Each replacement restyles a few paragraphs, not the whole document.
        XCTAssertLessThan(styled / replacements, storage.length / 4,
                          "Replace All restyled \(styled) characters over \(replacements) edits of a \(storage.length)-character document")
        if timed { XCTAssertLessThan(elapsed, 2.0, String(format: "Replace All took %.2f s", elapsed)) }

        let (full, fresh) = makeEditor(storage.string)
        full.highlightAll(fresh)
        XCTAssertEqual(storage, fresh)
    }

    func testLiveModeIncrementalHighlightingMatchesAFullPass() {
        let original = "Intro **bold**\n\nTitle\n=====\n\n```\ncode **x**\n```\n\nAfter\n"
        let (incremental, edited) = makeEditor(original)
        incremental.live = LiveStyler(bodyFont: .systemFont(ofSize: 15), monoFont: .monospacedSystemFont(ofSize: 13, weight: .regular))
        incremental.highlightAll(edited)
        let location = (edited.string as NSString).range(of: "bold").location
        edited.replaceCharacters(in: NSRange(location: location, length: 0), with: "very ")
        let underline = (edited.string as NSString).range(of: "=====")
        edited.replaceCharacters(in: underline, with: "=====")
        let (full, fresh) = makeEditor(edited.string)
        full.live = LiveStyler(bodyFont: .systemFont(ofSize: 15), monoFont: .monospacedSystemFont(ofSize: 13, weight: .regular))
        full.highlightAll(fresh)
        XCTAssertEqual(edited, fresh)
    }

    /// Setext headings with no blank lines around them: editing the line directly above the title
    /// (including inserting a newline mid-line) or directly below the underline must keep the
    /// heading and underline styled identically to a full pass, in both plain and Live mode.
    func testIncrementalHighlightingMatchesAFullPassAroundAdjacentSetextHeadings() {
        let adjacent = """
        Intro line
        Title
        =====
        Next line
        Subheading
        ---
        Tail line
        """
        let stacked = """
        Title
        =====
        ---
        After
        """
        func check(_ source: String, liveMode: Bool, _ label: String, edit: (NSString) -> (NSRange, String)) {
            let (incremental, edited) = makeEditor(source)
            let (full, fresh) = makeEditor("")
            if liveMode {
                let styler = LiveStyler(bodyFont: .systemFont(ofSize: 15), monoFont: .monospacedSystemFont(ofSize: 13, weight: .regular))
                incremental.live = styler
                full.live = styler
            }
            incremental.highlightAll(edited)
            let (range, replacement) = edit(edited.string as NSString)
            edited.replaceCharacters(in: range, with: replacement)
            fresh.replaceCharacters(in: NSRange(location: 0, length: 0), with: edited.string)
            full.highlightAll(fresh)
            XCTAssertEqual(edited.string, fresh.string, "\(label) (live: \(liveMode))")
            XCTAssertEqual(edited, fresh, "\(label) (live: \(liveMode))")
        }

        for liveMode in [false, true] {
            check(adjacent, liveMode: liveMode, "edit line directly above setext title") { ns in
                (NSRange(location: ns.range(of: "Intro").location, length: 0), "z")
            }
            check(adjacent, liveMode: liveMode, "insert newline mid-line directly above setext title") { ns in
                (NSRange(location: ns.range(of: " line").location, length: 0), "\n")
            }
            check(adjacent, liveMode: liveMode, "edit line directly below ===== underline") { ns in
                (NSRange(location: ns.range(of: "Next").location, length: 0), "z")
            }
            check(adjacent, liveMode: liveMode, "edit line directly below --- underline") { ns in
                (NSRange(location: ns.range(of: "Tail").location, length: 0), "z")
            }
            check(stacked, liveMode: liveMode, "edit line below consecutive setext underlines") { ns in
                (NSRange(location: ns.range(of: "After").location, length: 0), "z")
            }
        }
    }
}
