import XCTest
@testable import Hashmark

/// Find matches recomputed after the text changed (preview find highlights after a background
/// reload), and which match stays current.
final class FindMatchLogicTests: XCTestCase {
    private func starts(_ text: String, _ query: String, caseInsensitive: Bool = true,
                        matching: FindMatching = .contains) -> [Int] {
        FindMatchLogic.matches(in: text as NSString, query: query, caseInsensitive: caseInsensitive, matching: matching)
            .map(\.location)
    }

    func testFindsNonOverlappingMatchesIgnoringCase() {
        XCTAssertEqual(starts("alpha needle beta\nNeedle gamma needles\nlast needle", "needle"), [6, 18, 31, 44])
        XCTAssertEqual(starts("alpha needle beta", "needle", caseInsensitive: false), [6])
        XCTAssertEqual(starts("aaaa", "aa"), [0, 2])
        XCTAssertEqual(starts("abc", ""), [])
        XCTAssertEqual(starts("ab", "abc"), [])
    }

    /// Ignoring case ignores accents too, as WebKit's find in the preview does.
    func testIgnoringCaseIgnoresAccents() {
        let text = "café one Cafe two CAFÉ three cafe\u{301} four"
        XCTAssertEqual(starts(text, "cafe"), [0, 9, 18, 29])
        XCTAssertEqual(starts(text, "CAFÉ"), [0, 9, 18, 29])
        XCTAssertEqual(starts("Cafe café cafe", "cafe", caseInsensitive: false), [10], "matching case keeps accents")
        XCTAssertEqual(starts("😀 needle", "needle"), [3])
    }

    func testWordMatchingOptions() {
        let text = "needle needles xneedle needle."
        XCTAssertEqual(starts(text, "needle", matching: .contains), [0, 7, 16, 23])
        XCTAssertEqual(starts(text, "needle", matching: .startsWith), [0, 7, 23])
        XCTAssertEqual(starts(text, "needle", matching: .endsWith), [0, 16, 23])
        XCTAssertEqual(starts(text, "needle", matching: .fullWord), [0, 23])
        XCTAssertEqual(starts("snake_case case", "case", matching: .fullWord), [11])
    }

    func testOffsetsMapThroughInsertionsAndDeletions() {
        let old = "one\ntwo\nneedle\n" as NSString
        // Inserted above the match: it moves down by the insertion.
        XCTAssertEqual(FindMatchLogic.mapOffset(8, from: old, to: "new\none\ntwo\nneedle\n" as NSString), 12)
        // Deleted above: it moves up.
        XCTAssertEqual(FindMatchLogic.mapOffset(8, from: old, to: "two\nneedle\n" as NSString), 4)
        // Before the change: unchanged.
        XCTAssertEqual(FindMatchLogic.mapOffset(2, from: old, to: "one\ntwo\nNEEDLE\n" as NSString), 2)
        // Inside replaced text: the end of the replacement.
        XCTAssertEqual(FindMatchLogic.mapOffset(9, from: old, to: "one\ntwo\nx\n" as NSString), 9)
        // Document emptied.
        XCTAssertEqual(FindMatchLogic.mapOffset(8, from: old, to: "" as NSString), 0)
    }

    func testCurrentMatchIsTheNearestNewMatch() {
        XCTAssertEqual(FindMatchLogic.nearestMatch(to: 30, starts: [5, 28, 60]), 1)
        XCTAssertEqual(FindMatchLogic.nearestMatch(to: 0, starts: [5, 28]), 0)
        XCTAssertEqual(FindMatchLogic.nearestMatch(to: 100, starts: [5, 28]), 1)
        XCTAssertEqual(FindMatchLogic.nearestMatch(to: 10, starts: [5, 15]), 0, "a tie goes to the earlier match")
        XCTAssertNil(FindMatchLogic.nearestMatch(to: 10, starts: []))
    }

    func testCurrentMatchAfterTheDocumentGrowsOrShrinks() {
        let old = "intro\n\nalpha needle\n\nmiddle needle\n\nlast needle\n" as NSString
        let oldStarts = starts(old as String, "needle")
        XCTAssertEqual(oldStarts.count, 3)
        let current = oldStarts[1] // "middle needle"

        // Lines added at the top, one of them with a new match.
        let grown = "needle first\n\nadded\n\n" + (old as String)
        let grownStarts = starts(grown, "needle")
        XCTAssertEqual(FindMatchLogic.currentMatchAfterChange(oldCurrentOffset: current, oldText: old,
                                                              newText: grown as NSString, newMatchStarts: grownStarts), 2)

        // Text above removed.
        let shrunk = (old as String).replacingOccurrences(of: "intro\n\n", with: "")
        XCTAssertEqual(FindMatchLogic.currentMatchAfterChange(oldCurrentOffset: current, oldText: old,
                                                              newText: shrunk as NSString, newMatchStarts: starts(shrunk, "needle")), 1)

        // The current match itself was removed: the nearest remaining one.
        let removed = (old as String).replacingOccurrences(of: "middle needle", with: "middle")
        XCTAssertEqual(FindMatchLogic.currentMatchAfterChange(oldCurrentOffset: current, oldText: old,
                                                              newText: removed as NSString, newMatchStarts: starts(removed, "needle")), 1)

        // No matches left.
        let none = (old as String).replacingOccurrences(of: "needle", with: "pin")
        XCTAssertNil(FindMatchLogic.currentMatchAfterChange(oldCurrentOffset: current, oldText: old,
                                                            newText: none as NSString, newMatchStarts: starts(none, "needle")))
        // Nothing was current.
        XCTAssertNil(FindMatchLogic.currentMatchAfterChange(oldCurrentOffset: nil, oldText: old,
                                                            newText: old, newMatchStarts: oldStarts))
    }

    func testOffsetsNeverSplitSurrogatePairs() {
        let old = "a😀b needle" as NSString
        let new = "a😃b needle" as NSString
        let (prefix, suffix) = FindMatchLogic.commonAffixes(old, new)
        XCTAssertEqual(prefix, 1)
        XCTAssertEqual(suffix, 8)
    }
}
