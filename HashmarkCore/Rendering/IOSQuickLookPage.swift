import Foundation
#if canImport(UIKit)
import UIKit
import WebKit
#endif

/// The page drawn for a Files thumbnail of a Markdown note. Same renderer and stylesheet as
/// the iOS reader.
public enum IOSQuickLookPage {
    /// The reader's extra CSS, copied so the extension does not link the app target.
    public static let readerCSS = """
    body { font: -apple-system-body; line-height: 1.6; -webkit-text-size-adjust: 100%; }
    #mdr-content { padding-left: 16px; padding-right: 16px; }
    """

    /// The start of a file as the reader would decode it (BOM, UTF-16, legacy encodings),
    /// cut to `characters`. Reads at most `characters × 4` bytes (64 KB at most), so a long
    /// file is never loaded whole into an extension.
    public static func markdownStart(of url: URL, characters: Int) throws -> String {
        let limit = min(characters * 4, 65_536)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit) ?? Data()
        let isWhole = try data.count < limit || (handle.read(upToCount: 1) ?? Data()).isEmpty
        let text = decodeStart(data, isWhole: isWhole)
        let start = String(text.prefix(characters))
        return start.count < text.count || !isWhole ? tidyCut(start, limit: characters) : start
    }

    /// A start that was cut short ends on a line (when a line break comes in its second half: a
    /// huge single line is left as cut), and a code fence that was open at the cut is closed, so
    /// the icon shows a code block and not the rest of the page swallowed by an unclosed fence.
    static func tidyCut(_ start: String, limit: Int) -> String {
        var slice = start
        if let newline = slice.lastIndex(of: "\n"), slice.distance(from: slice.startIndex, to: newline) > limit / 2 {
            slice = String(slice[..<newline])
        }
        var open: String?
        for line in slice.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " })
            for marker in ["\u{60}\u{60}\u{60}", "~~~"] where trimmed.hasPrefix(marker) {
                if let current = open { if current == marker { open = nil } } else { open = marker }
                break
            }
        }
        if let open { slice += "\n" + open }
        return slice
    }

    /// `data` decoded like the reader decodes a file. A cut-off start is first trimmed to a
    /// character boundary: half a UTF-8 character would otherwise make the whole prefix fail
    /// as UTF-8 and decode as Windows Latin 1.
    static func decodeStart(_ data: Data, isWhole: Bool) -> String {
        var bytes = data
        if !isWhole {
            if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
                if !bytes.count.isMultiple(of: 2) { bytes = bytes.dropLast() }
            } else {
                // Back up over continuation bytes to the last lead byte; drop its character if it's incomplete.
                var index = bytes.endIndex
                var continuation = 0
                while index > bytes.startIndex, continuation < 4 {
                    index -= 1
                    let byte = bytes[index]
                    if byte & 0xC0 == 0x80 { continuation += 1; continue }
                    let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
                    if continuation + 1 < length { bytes = bytes[..<index] }
                    break
                }
            }
        }
        return (try? TextDecoding.decode(Data(bytes))) ?? String(decoding: bytes, as: UTF8.self)
    }

    /// The reader's page. A thumbnail passes `eagerMathLimit` so a long file does not
    /// typeset every equation into the icon. With no equations in what is drawn, the
    /// page omits KaTeX's stylesheet (it is hundreds of kilobytes, and an icon never shows it).
    public static func html(markdown: String, title: String, eagerMathLimit: Int? = nil) -> String {
        let options = RenderOptions(eagerMathLimit: eagerMathLimit)
        var body = MarkdownRenderer.render(markdown, options: options).html
        if eagerMathLimit != nil {
            body = body.replacingOccurrences(of: HTMLSanitizer.mathPlaceholderPrefix, with: "<span class=\"mdr-math\"")
        }
        return PreviewTemplate.html(allowRemoteImages: false, body: body, title: title, quickLook: true, themeCSS: readerCSS)
    }

    #if canImport(UIKit)
    /// The image Files shows: the top of the page, with script and persistent storage off.
    /// The thumbnail extension and the reader tests share this so a capture is the same drawing.
    public static func snapshot(html: String, size: CGSize, scale: CGFloat, appearance: UIUserInterfaceStyle = .unspecified, completion: @escaping (UIImage?) -> Void) {
        IOSPageSnapshotter.snapshot(html: html, size: size, scale: scale, appearance: appearance, completion: completion)
    }

    /// A readable fallback if WebKit cannot provide a snapshot.
    public static func drawPlain(_ markdown: String, in rect: CGRect) {
        UIColor.systemBackground.setFill()
        UIBezierPath(rect: rect).fill()
        let text = String(markdown.prefix(400)) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .caption2),
            .foregroundColor: UIColor.label,
        ]
        text.draw(in: rect.insetBy(dx: 8, dy: 8), withAttributes: attributes)
    }
    #endif
}

#if canImport(UIKit)
/// Draws the page offscreen and returns an image of the top. One web view, released after the shot.
final class IOSPageSnapshotter: NSObject, WKNavigationDelegate {
    private static var active = Set<IOSPageSnapshotter>()
    private let webView: WKWebView
    private let snapshotWidth: CGFloat
    private var completion: ((UIImage?) -> Void)?
    /// Bumped each time the draw budget is armed, so a timer from an earlier budget does nothing.
    private var drawGeneration = 0
    /// `didFinish` has asked WebKit for the image. The draw budget no longer applies.
    private var snapshotStarted = false

    static func snapshot(html: String, size: CGSize, scale: CGFloat, appearance: UIUserInterfaceStyle, completion: @escaping (UIImage?) -> Void) {
        guard size.width > 0, size.height > 0, scale > 0 else { completion(nil); return }
        let snapshotter = IOSPageSnapshotter(size: size, scale: scale, appearance: appearance, completion: completion)
        active.insert(snapshotter)
        // A detached WKWebView can report a light CSS media preference even with
        // a dark UIKit trait. Resolve the shared stylesheet for this still image.
        var page = html
        if let headEnd = page.range(of: "</head>"),
           let styleRange = page.range(of: PreviewTemplate.stylesheet, range: page.startIndex..<headEnd.lowerBound) {
            let isDark = snapshotter.webView.overrideUserInterfaceStyle == .dark
            let css = PreviewTemplate.stylesheet.replacingOccurrences(of: "(prefers-color-scheme: dark)",
                                                                       with: isDark ? "(min-width: 0px)" : "(max-width: 0px)")
            page.replaceSubrange(styleRange, with: css)
        }
        snapshotter.webView.loadHTMLString(page, baseURL: nil)
        // The four seconds a page gets start when it commits (see `didCommit`): launching the web
        // content process comes first, and takes a second or two (4 to 40 on a loaded runner), which
        // is not the page hanging. This stops a launch that never ends, and a snapshot that never
        // calls back after the draw budget has been re-armed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak snapshotter] in snapshotter?.finish(nil) }
    }

    private init(size: CGSize, scale: CGFloat, appearance: UIUserInterfaceStyle, completion: @escaping (UIImage?) -> Void) {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let width: CGFloat = 390
        let height = width * size.height / size.width
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        webView.overrideUserInterfaceStyle = appearance == .unspecified ? UIScreen.main.traitCollection.userInterfaceStyle : appearance
        snapshotWidth = size.width * scale / UIScreen.main.scale
        self.completion = completion
        super.init()
        webView.navigationDelegate = self
    }

    /// The page has started to arrive: from here it has four seconds of main-queue time to draw
    /// and be snapshotted. A timer that runs long after it was due means the queue was stalled,
    /// not that the page hung, so the four seconds start again (run 50433633051: the queue was
    /// 8 s late and the overdue timer returned no image before the snapshot could).
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        armDrawDeadline()
    }

    private func armDrawDeadline() {
        drawGeneration += 1
        let generation = drawGeneration
        let due = ProcessInfo.processInfo.systemUptime + 4
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.completion != nil, self.drawGeneration == generation, !self.snapshotStarted else { return }
            if ProcessInfo.processInfo.systemUptime - due > 0.5 {
                self.armDrawDeadline()
                return
            }
            self.finish(nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        snapshotStarted = true
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        config.snapshotWidth = NSNumber(value: Double(snapshotWidth))
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            self?.finish(image)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(nil) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(nil) }

    private func finish(_ image: UIImage?) {
        guard let completion else { return }
        self.completion = nil
        completion(image)
        webView.navigationDelegate = nil
        Self.active.remove(self)
    }
}
#endif
