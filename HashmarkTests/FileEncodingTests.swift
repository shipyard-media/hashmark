import AppKit
import XCTest
@testable import Hashmark
@testable import HashmarkCore

/// A file is saved back in the encoding it was read in, with its byte-order mark; text that
/// encoding can't hold is never converted without asking.
final class FileEncodingTests: XCTestCase {
    /// Each sample: its bytes on disk.
    static let samples: [(name: String, bytes: Data)] = [
        ("Latin-1", Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0xFC, 0xDF, 0x0A])),                      // "Café üß\n"
        ("Windows Latin 1 quotes", Data([0x93, 0x48, 0x69, 0x94, 0x20, 0x96, 0x0A])),             // "“Hi” –\n"
        ("UTF-16 LE with BOM", Data([0xFF, 0xFE]) + "# Café\n".data(using: .utf16LittleEndian)!),
        ("UTF-16 BE with BOM", Data([0xFE, 0xFF]) + "# Café\n".data(using: .utf16BigEndian)!),
        ("UTF-16 LE", "# Café\n".data(using: .utf16LittleEndian)!),
        ("UTF-16 BE", "# Café\n".data(using: .utf16BigEndian)!),
        ("UTF-8 with BOM", Data([0xEF, 0xBB, 0xBF]) + Data("# Café\n".utf8)),
        ("UTF-8", Data("# Café\n".utf8)),
    ]

    func testFormatsRoundTripByteForByte() throws {
        for sample in Self.samples {
            let (text, format) = try TextDecoding.decodeFile(sample.bytes)
            XCTAssertFalse(text.hasPrefix("\u{FEFF}"), "\(sample.name): no BOM in the text")
            XCTAssertEqual(format.encode(text), sample.bytes, sample.name)
        }
    }

    func testTruncatedUTF16DoesNotSilentlyLoseTheLastByte() {
        for mark: [UInt8] in [[0xFF, 0xFE], [0xFE, 0xFF]] {
            XCTAssertThrowsError(try TextDecoding.decodeFile(Data(mark + [0x41])))
        }
    }

    func testBOMAndLeadingZeroWidthNoBreakSpaceRoundTripSeparately() throws {
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("\u{FEFF}# Notes".utf8)
        let (text, format) = try TextDecoding.decodeFile(bytes)
        XCTAssertEqual(text, "\u{FEFF}# Notes")
        XCTAssertEqual(format.encode(text), bytes)
    }

    /// Saving an unchanged file writes the same bytes; an edited one stays in its encoding.
    func testSavingKeepsTheFileEncodingAndBOM() throws {
        for sample in Self.samples {
            let (document, controller, url) = try openFile(sample.bytes)
            let format = document.fileFormat
            XCTAssertNil(saveDocument(document), sample.name)
            XCTAssertEqual(try Data(contentsOf: url), sample.bytes, "\(sample.name): unchanged file, same bytes")
            typeAtEnd("é\n", in: controller)
            XCTAssertNil(saveDocument(document), sample.name)
            let suffix: Data
            switch sample.name {
            case "Latin-1":
                XCTAssertEqual(controller.textView.string, "Café üß\né\n")
                suffix = Data([0xE9, 0x0A])
            case "Windows Latin 1 quotes":
                XCTAssertEqual(controller.textView.string, "“Hi” –\né\n")
                suffix = Data([0xE9, 0x0A])
            default:
                XCTAssertEqual(controller.textView.string, "# Café\né\n")
                if sample.name.hasPrefix("UTF-16 LE") { suffix = Data([0xE9, 0, 10, 0]) }
                else if sample.name.hasPrefix("UTF-16 BE") { suffix = Data([0, 0xE9, 0, 10]) }
                else { suffix = Data("é\n".utf8) }
            }
            XCTAssertEqual(document.fileFormat, format, sample.name)
            XCTAssertEqual(try Data(contentsOf: url), sample.bytes + suffix, sample.name)
        }
    }

    /// Reading the file again (revert, or a change from another app) keeps the single-byte
    /// encoding it's known to be in, even where detection alone would guess another.
    func testReadingAgainKeepsTheKnownEncoding() throws {
        let bytes = Self.samples[1].bytes + Data([0xE9, 0x0A])
        let known = TextFileFormat(encoding: .windowsCP1252)
        let detected = try TextDecoding.decodeFile(bytes)
        let preferred = try TextDecoding.decodeFile(bytes, preferring: known)
        XCTAssertEqual(preferred.format, known, "detection alone says \(detected.format.name)")
        XCTAssertEqual(preferred.text, "“Hi” –\né\n")
        // A BOM or valid UTF-8 is not a guess: it wins.
        XCTAssertEqual(try TextDecoding.decodeFile(Self.samples[2].bytes, preferring: known).format.encoding, .utf16LittleEndian)
        XCTAssertEqual(try TextDecoding.decodeFile(Data("é".utf8), preferring: known).format, .utf8)
    }

    /// Another app rewriting the file in another encoding: saving keeps the new one.
    func testAnotherAppChangingTheEncodingIsKept() throws {
        let (document, controller, url) = try openFile(Data("# Notes\n".utf8))
        let utf16 = TextFileFormat(encoding: .utf16LittleEndian, bom: Data([0xFF, 0xFE]))
        try utf16.encode("# Notes\nFrom elsewhere.\n")!.write(to: url)
        XCTAssertTrue(spin(until: { controller.textView.string == "# Notes\nFrom elsewhere.\n" }, timeout: 5),
                      "reload missed; editor still \(controller.textView.string.debugDescription)")
        XCTAssertEqual(document.fileFormat, utf16)
        typeAtEnd("Mine.\n", in: controller)
        XCTAssertNil(saveDocument(document))
        XCTAssertEqual(try Data(contentsOf: url), utf16.encode("# Notes\nFrom elsewhere.\nMine.\n"))
    }

    /// A rewrite can be visible to the watcher before the new bytes decode. The first
    /// read fails, and the finished file still has to be picked up.
    func testARewriteThatStartsUndecodableIsStillReloaded() throws {
        let (document, controller, url) = try openFile(Data("# Notes\n".utf8))
        let utf16 = TextFileFormat(encoding: .utf16LittleEndian, bom: Data([0xFF, 0xFE]))
        // BOM plus one byte: UTF-16 cannot decode this, which is what a half-finished write looks like.
        try Data([0xFF, 0xFE, 0x23]).write(to: url)
        try utf16.encode("# Notes\nFrom elsewhere.\n")!.write(to: url)
        XCTAssertTrue(spin(until: { controller.textView.string == "# Notes\nFrom elsewhere.\n" }, timeout: 5),
                      "the finished rewrite was not reloaded")
        XCTAssertEqual(document.fileFormat, utf16)
    }

    /// Deleting a file while an unreadable-rewrite retry is pending must not cancel the
    /// missing-file check.
    func testDeletingAFileDuringAnUnreadableRetryStillMarksItDeleted() throws {
        let (document, controller, url) = try openFile(Data("# Notes\n".utf8))
        try Data([0xFF, 0xFE, 0x23]).write(to: url)
        controller.liveReload.fileChanged()
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(spin(until: { document.isDeletedFromDisk }, timeout: 5),
                      "a pending unreadable retry canceled the missing-file check")
    }

    /// A fresh watcher event resets the unreadable-retry budget after an earlier unreadable burst.
    func testAFreshEventResetsUnreadableRetriesAfterAnEarlierUnreadableBurst() throws {
        let (document, controller, url) = try openFile(Data("# Notes\n".utf8))
        controller.liveReload.stop()
        try Data([0xFF, 0xFE, 0x23]).write(to: url)
        for _ in 0..<LiveReloadController.unreadableRetryLimit {
            controller.liveReload.fileChanged(isRetry: true)
        }
        XCTAssertEqual(controller.liveReload.unreadableAttempts, LiveReloadController.unreadableRetryLimit)
        controller.liveReload.fileChanged()
        XCTAssertEqual(controller.liveReload.unreadableAttempts, 1)
        let utf16 = TextFileFormat(encoding: .utf16LittleEndian, bom: Data([0xFF, 0xFE]))
        try utf16.encode("# Notes\nRecovered.\n")!.write(to: url)
        XCTAssertTrue(spin(until: { controller.textView.string == "# Notes\nRecovered.\n" }, timeout: 5),
                      "the fresh event did not reload after resetting the retry budget")
        XCTAssertEqual(document.fileFormat, utf16)
        XCTAssertEqual(controller.liveReload.unreadableAttempts, 0)
    }

    func testEncodingOnlyRewriteChangesTheNextSave() throws {
        let (document, controller, url) = try openFile(Data("# Notes\n".utf8))
        let mark = Data([0xEF, 0xBB, 0xBF])
        try (mark + Data("# Notes\n".utf8)).write(to: url)
        XCTAssertTrue(spin(until: { document.fileFormat.bom == mark }))
        typeAtEnd("Edited\n", in: controller)
        XCTAssertNil(saveDocument(document))
        XCTAssertEqual(try Data(contentsOf: url), mark + Data("# Notes\nEdited\n".utf8))
    }

    /// Text the file's encoding can't hold is never converted unasked: Cancel writes nothing,
    /// autosave writes nothing, "Save as UTF-8" converts.
    func testUnencodableTextAsksBeforeConverting() throws {
        let latin1 = Self.samples[0].bytes
        let (document, controller, url) = try openFile(latin1)
        typeAtEnd("😀\n", in: controller)
        var asked = 0
        document.conversionResolver = { asked += 1; return false }
        XCTAssertNotNil(saveDocument(document), "cancelled")
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(try Data(contentsOf: url), latin1, "nothing written")
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertNotNil(saveDocument(document, .autosaveInPlaceOperation), "autosave never converts")
        XCTAssertEqual(asked, 1, "autosave doesn't ask")
        XCTAssertEqual(try Data(contentsOf: url), latin1)

        document.conversionResolver = { true }
        XCTAssertNil(saveDocument(document))
        XCTAssertEqual(document.fileFormat, .utf8)
        XCTAssertEqual(String(data: try Data(contentsOf: url), encoding: .utf8), controller.textView.string)
    }

    func testFailedUTF8ConversionKeepsOriginalFormat() throws {
        let bytes = Self.samples[0].bytes
        let (document, controller, url) = try openFile(bytes)
        let format = document.fileFormat
        typeAtEnd("😀", in: controller)
        document.conversionResolver = { true }
        let missing = url.appendingPathComponent("child.md") // the parent is a regular file
        var result: Error??
        document.save(to: missing, ofType: "net.daringfireball.markdown", for: .saveAsOperation) { result = .some($0) }
        XCTAssertTrue(spin(until: { result != nil }))
        XCTAssertNotNil(result ?? nil)
        XCTAssertEqual(document.fileFormat, format)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(document.isDocumentEdited)
    }

    /// Closing (which would otherwise autosave silently) asks instead: Cancel keeps the window,
    /// Save as UTF-8 converts and closes.
    func testClosingWithUnencodableTextAsks() throws {
        let latin1 = Self.samples[0].bytes
        let (document, controller, url) = try openFile(latin1)
        typeAtEnd("😀\n", in: controller)
        document.closeResolver = { .cancel }
        XCTAssertEqual(canClose(document), false)
        XCTAssertEqual(try Data(contentsOf: url), latin1)
        document.closeResolver = { .save }
        XCTAssertEqual(canClose(document), true)
        XCTAssertEqual(String(data: try Data(contentsOf: url), encoding: .utf8), "Café üß\n😀\n")
    }

    /// An ordinary edited file closes as before: autosaved, no question.
    func testClosingAnOrdinaryFileDoesNotAsk() throws {
        let (document, controller, url) = try openFile(Data("# Plain\n".utf8))
        typeAtEnd("More.\n", in: controller)
        document.closeResolver = { XCTFail("asked"); return .cancel }
        XCTAssertEqual(canClose(document), true)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Plain\nMore.\n")
    }
}
