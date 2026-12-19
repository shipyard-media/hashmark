import HashmarkCore
import QuickLookThumbnailing
import UIKit
import WebKit
import XCTest

/// The thumbnail page for a 1 MB file. The extension draws a short prefix and no equations.
final class ThumbnailMemoryTests: XCTestCase {
    func testOneMegabyteThumbnailPageStaysUnderTheLimit() throws {
        let paragraph = "The tide table lists height and time for every station on the coast. "
        var body = "# Tidepool\n\nA one megabyte document for the Files thumbnail.\n\n"
        body += "The range is $h_{max} - h_{min}$.\n\n"
        while body.utf8.count < 1_048_576 {
            body += paragraph
            body += "\n\n"
        }
        XCTAssertGreaterThanOrEqual(body.utf8.count, 1_048_576)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("one-mb-\(UUID().uuidString).md")
        try Data(body.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        // What the thumbnail extension reads: the same call, the same cap.
        let markdown = try IOSQuickLookPage.markdownStart(of: url, characters: 2_000)
        let size = try XCTUnwrap(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let html = IOSQuickLookPage.html(markdown: markdown, title: "one-mb", eagerMathLimit: 0)

        XCTAssertLessThanOrEqual(markdown.utf8.count, 2_000)
        XCTAssertTrue(html.contains("<h1"), "the prefix still renders as a page")
        XCTAssertFalse(html.contains("class=\"katex"), "an icon of a long file does not typeset math")
        XCTAssertFalse(html.contains("@font-face"), "an icon of a long file does not embed math fonts")
        XCTAssertLessThan(html.utf8.count, 80_000, "the icon page stays a prefix, not the whole megabyte")
        // The extension's own peak is logged while Files asks for this file
        // (`page drawn, peak N MB` from com.toddw.Hashmark.Thumbnail; about 32 MB is the
        // thumbnail limit). This assertion is the page-size bound the extension uses.
        print("THUMBNAIL-PAGE \(html.utf8.count) bytes from \(size) byte file")
    }

    /// A long file's start is cut at a character boundary and decoded like the reader decodes
    /// it: half an "é" at the cut doesn't turn the whole prefix into Windows Latin 1, and a
    /// UTF-16 file keeps its encoding.
    func testTheStartOfALongFileDecodesLikeTheReader() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        // 1 byte of "#", then "é" (2 bytes) over and over: the 8,000-byte read ends mid-character.
        let utf8 = dir.appendingPathComponent("utf8.md")
        try Data(("#" + String(repeating: "é", count: 300_000)).utf8).write(to: utf8)
        let start = try IOSQuickLookPage.markdownStart(of: utf8, characters: 2_000)
        XCTAssertEqual(start, "#" + String(repeating: "é", count: 1_999))

        let utf16 = dir.appendingPathComponent("utf16.md")
        var bytes = Data([0xFF, 0xFE])
        bytes.append(("# Tidepool\n\n" + String(repeating: "Tide é ", count: 40_000)).data(using: .utf16LittleEndian)!)
        try bytes.write(to: utf16)
        XCTAssertTrue(try IOSQuickLookPage.markdownStart(of: utf16, characters: 2_000).hasPrefix("# Tidepool\n\nTide é"))

        let short = dir.appendingPathComponent("short.md")
        try Data("# Short café".utf8).write(to: short)
        XCTAssertEqual(try IOSQuickLookPage.markdownStart(of: short, characters: 2_000), "# Short café")
    }

    /// A long file's start that is cut short ends on a line, and a code fence open at the cut is closed.
    func testALongFilesStartEndsOnALineAndClosesACodeFence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let fence = String(repeating: "\u{60}", count: 3)
        let code = (1...400).map { "let value\($0) = \($0) // a line of code" }
        let url = dir.appendingPathComponent("fenced.md")
        try Data(("# Code\n\n" + fence + "swift\n" + code.joined(separator: "\n") + "\n" + fence + "\n").utf8).write(to: url)
        let start = try IOSQuickLookPage.markdownStart(of: url, characters: 2_000)
        XCTAssertLessThanOrEqual(start.count, 2_000 + 4)
        XCTAssertTrue(start.hasSuffix("\n" + fence), "the open fence is closed")
        let inside = start.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(3).dropLast()
        XCTAssertFalse(inside.isEmpty)
        for (index, line) in inside.enumerated() {
            XCTAssertEqual(String(line), code[index], "every line of code is whole")
        }
        XCTAssertTrue(IOSQuickLookPage.html(markdown: start, title: "fenced", eagerMathLimit: 0).contains("<pre"), "it renders as a code block")
    }

    /// The image Files would show: the thumbnail extension's snapshot of the rendered page.
    func testFilesThumbnailIsRenderedNotPlainText() throws {
        let markdown = """
        # Tidepool

        A rendered heading, not the source line.

        ## Install

        Add the package, then import Tidepool.
        """
        let html = IOSQuickLookPage.html(markdown: markdown, title: "Tidepool", eagerMathLimit: 4)
        XCTAssertTrue(html.contains("<h1"), "heading markup")
        XCTAssertTrue(html.contains("color-scheme") && html.contains("light dark"), "light and dark, same as the reader")
        XCTAssertTrue(html.contains("-apple-system-body"), "the reader's font")
        XCTAssertFalse(html.contains("<script"), "the thumbnail page runs no script")

        let expectation = expectation(description: "snapshot")
        var image: UIImage?
        DispatchQueue.main.async {
            IOSQuickLookPage.snapshot(html: html, size: CGSize(width: 240, height: 320), scale: 2) { shot in
                image = shot
                expectation.fulfill()
            }
        }
        wait(for: [expectation], timeout: 15)
        let shot = try XCTUnwrap(image, "WebKit drew the thumbnail page")
        let attachment = XCTAttachment(image: shot)
        attachment.name = "files-thumbnail"
        attachment.lifetime = .keepAlways
        add(attachment)

        let traits = Self.pageTraits(of: shot)
        print("THUMBNAIL-TRAITS \(traits)")
        XCTAssertGreaterThan(shot.pngData()?.count ?? 0, 15_000, "plain-text glyph, not a rendered page")
        XCTAssertGreaterThan(traits.distinctColors, 6, "a rendered page uses the stylesheet: \(traits)")
        XCTAssertLessThan(traits.topInk, 0.35, "a rendered page is mostly background: \(traits)")
        XCTAssertFalse(traits.looksLikePlainTextGlyph, "plain-text glyph, not a rendered page: \(traits)")
    }

    func testSamplePageDrawsInkInBothAppearances() throws {
        let sample = "# Tidepool\n\n## Station notes\n\nA **high tide** at Kelp Point."
        let html = IOSQuickLookPage.html(markdown: sample, title: "Tidepool", eagerMathLimit: 0)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let drawn = expectation(description: "render sample in appearance \(style.rawValue)")
            var image: UIImage?
            DispatchQueue.main.async {
                IOSQuickLookPage.snapshot(html: html, size: CGSize(width: 240, height: 320), scale: 2, appearance: style) {
                    image = $0
                    drawn.fulfill()
                }
            }
            // A stalled main queue re-arms the four-second draw budget (see IOSPageSnapshotter).
            // Ten seconds was the whole test on run 50433633051, and the image came back nil.
            wait(for: [drawn], timeout: 30)
            let traits = Self.pageTraits(of: try XCTUnwrap(image))
            XCTAssertGreaterThan(traits.topInk, 0.005, "blank thumbnail: \(traits)")
            XCTAssertEqual(traits.darkBackground, style == .dark, "unexpected page appearance")
        }
    }

    /// Files asks the embedded thumbnail extension from the installed app. The thumbnail
    /// representation is the rendered page. The icon representation is the system's glyph.
    func testFilesThumbnailExtensionDrawsAPage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Tidepool-\(UUID().uuidString).md")
        let markdown = """
        # Tidepool

        A rendered heading, not the source line.

        ## Install

        Add the package, then import Tidepool.
        """
        try Data(markdown.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 240, height: 320),
            scale: 2,
            representationTypes: .all
        )
        let expectation = expectation(description: "thumbnail")
        var rendered: QLThumbnailRepresentation?
        QLThumbnailGenerator.shared.generateRepresentations(for: request) { rep, type, _ in
            if type.rawValue == 2 { rendered = rep; expectation.fulfill() }
        }
        wait(for: [expectation], timeout: 30)

        let image = try XCTUnwrap(rendered?.uiImage, "Files returned no rendered thumbnail")
        let attachment = XCTAttachment(image: image)
        attachment.name = "files-extension-thumbnail"
        attachment.lifetime = .keepAlways
        add(attachment)
        let traits = Self.pageTraits(of: image)
        print("FILES-EXTENSION \(traits) bytes \(image.pngData()?.count ?? 0)")
        XCTAssertGreaterThan(traits.topInk, 0.005, "blank thumbnail: \(traits)")
        XCTAssertGreaterThan(image.pngData()?.count ?? 0, 15_000, "plain-text glyph, not a rendered page")
        XCTAssertGreaterThan(traits.distinctColors, 6, "a rendered page uses the stylesheet: \(traits)")
        XCTAssertLessThan(traits.topInk, 0.35, "a rendered page is mostly background: \(traits)")
    }

    /// The thumbnail extension itself on a 1 MB note. Its footprint is the extension's log line
    /// (`page drawn, peak N MB`, subsystem com.toddw.Hashmark.Thumbnail); run this alone, in a
    /// fresh extension process, for the peak of this file only.
    func testOneMegabyteNoteInTheThumbnailExtension() throws {
        var body = "# Tide Log\n\nReadings from the Kelp Point station.\n\n"
        var day = 1
        while body.utf8.count < 1_048_576 {
            body += "## Day \(day)\n\n| Time | Height |\n| --- | ---: |\n| 06:00 | 1.8 m |\n| 12:00 | 0.3 m |\n\n"
            body += "The range was $h_{max} - h_{min}$.\n\n"
            day += 1
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Tide Log \(UUID().uuidString).md")
        try Data(body.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 240, height: 320), scale: 3,
                                                   representationTypes: .thumbnail)
        let done = expectation(description: "thumbnail")
        var image: UIImage?
        let asked = ProcessInfo.processInfo.systemUptime
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, error in
            image = representation?.uiImage
            // What the extension answered and when: the extension must always answer within 10 s (the plain-text fallback).
            print(String(format: "THUMBNAIL-1MB answered after %.2f s: image %@, type %@, error %@",
                         ProcessInfo.processInfo.systemUptime - asked, image == nil ? "none" : "yes",
                         representation.map { String(describing: $0.type) } ?? "none", error.map { String(describing: $0) } ?? "none"))
            done.fulfill()
        }
        wait(for: [done], timeout: 45)
        let thumbnail = try XCTUnwrap(image, "the extension drew the 1 MB note")
        XCTAssertGreaterThan(Self.pageTraits(of: thumbnail).distinctColors, 6, "a rendered page, not a glyph")
    }

    private struct PageTraits: CustomStringConvertible {
        var darkBackground = false
        var headingWeight: CGFloat
        var bodyWeight: CGFloat
        var distinctColors: Int
        var topInk: CGFloat
        var weightRatio: CGFloat { bodyWeight > 0 ? headingWeight / bodyWeight : 0 }
        var looksLikePlainTextGlyph: Bool { distinctColors < 6 && topInk < 0.02 }
        var description: String { "heading \(headingWeight) body \(bodyWeight) colors \(distinctColors) ink \(topInk)" }
    }

    private static func pageTraits(of image: UIImage) -> PageTraits {
        let canvas = CGSize(width: 120, height: 160)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            UIColor.white.setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: canvas)).fill()
            image.draw(in: CGRect(origin: .zero, size: canvas))
        }
        guard let cg = rendered.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return PageTraits(headingWeight: 0, bodyWeight: 0, distinctColors: 0, topInk: 1)
        }
        let width = cg.width
        let height = cg.height
        let rowBytes = cg.bytesPerRow
        func pixel(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let offset = y * rowBytes + x * 4
            return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
        }
        // Ink is anything far from the page's own background (top-left corner), so a dark
        // page, drawn when the system is in Dark Mode, measures the same as a light one.
        let background = pixel(1, 1)
        func isInk(_ p: (UInt8, UInt8, UInt8), by threshold: Int) -> Bool {
            max(abs(Int(p.0) - Int(background.0)), abs(Int(p.1) - Int(background.1)), abs(Int(p.2) - Int(background.2))) > threshold
        }
        func weight(from y0: Int, to y1: Int) -> CGFloat {
            var dark = 0
            var count = 0
            var y = y0
            while y < y1 {
                var x = 4
                while x < width - 4 {
                    if isInk(pixel(x, y), by: 75) { dark += 1 }
                    count += 1
                    x += 2
                }
                y += 2
            }
            return count == 0 ? 0 : CGFloat(dark) / CGFloat(count)
        }
        var colors = Set<Int>()
        var ink = 0
        var samples = 0
        var y = 8
        while y < height / 3 {
            var x = 4
            while x < width - 4 {
                let (r, g, b) = pixel(x, y)
                colors.insert((Int(r / 24) << 16) | (Int(g / 24) << 8) | Int(b / 24))
                if isInk((r, g, b), by: 45) { ink += 1 }
                samples += 1
                x += 3
            }
            y += 3
        }
        return PageTraits(
            darkBackground: Int(background.0) + Int(background.1) + Int(background.2) < 384,
            headingWeight: weight(from: Int(Double(height) * 0.04), to: Int(Double(height) * 0.22)),
            bodyWeight: weight(from: Int(Double(height) * 0.28), to: Int(Double(height) * 0.55)),
            distinctColors: colors.count,
            topInk: samples == 0 ? 1 : CGFloat(ink) / CGFloat(samples)
        )
    }
}
