import AppKit
import WebKit

/// Holds the preview's web view and, when Find is used in the preview, the standard find bar
/// above it (Edit ▸ Find in preview-only mode, or with the preview focused in split view).
///
/// The find bar is AppKit's own `NSTextFinder` UI. WKWebView implements the text finder's
/// client methods (asynchronous match finding, selecting a match) and searches the page in
/// its own process, so finding in a 10 MB document doesn't block the app; PreviewFindClient
/// has the page draw the highlights and scroll to the current match.
final class PreviewFindHost: NSView, NSTextFinderBarContainer {
    /// The web view, laid out below the find bar.
    var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { content.translatesAutoresizingMaskIntoConstraints = true; addSubview(content) }
            needsLayout = true
        }
    }

    var findBarView: NSView? {
        didSet {
            if oldValue !== findBarView { oldValue?.removeFromSuperview() }
            needsLayout = true
        }
    }

    /// Called when the find bar closes.
    var findBarDidHide: () -> Void = {}

    var isFindBarVisible = false {
        didSet {
            if oldValue && !isFindBarVisible { findBarDidHide() }
            if isFindBarVisible, let bar = findBarView, bar.superview !== self { addSubview(bar) }
            if !isFindBarVisible {
                let focusWasInBar = window?.focusIsIn(findBarView) ?? false
                findBarView?.removeFromSuperview()
                if focusWasInBar, let content { window?.returnFocus(to: content) }
            }
            layOutNow()
        }
    }

    func contentView() -> NSView? { content }
    func findBarViewDidChangeHeight() { layOutNow() }

    /// Lays out the bar and the web view at once, not at the next display pass. Find Next can come
    /// in the same turn as the bar appearing (Use Selection for Find then Find Next, or Find Next
    /// with the bar closed); the match must be selected and scrolled into view in the web view's
    /// final place. Otherwise WebKit reveals it in the old geometry (the page under the toolbar,
    /// inset by it), then the deferred layout moves the page below the bar and drops the inset,
    /// and WebKit's adjustment for that leaves the match below the bottom edge. (The plain find
    /// bar on macOS 27.0 and 27.1 hit this on a slow VM.)
    private func layOutNow() {
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        var top: CGFloat = 0
        if isFindBarVisible, let bar = findBarView {
            // The window's content runs under the toolbar (the web view insets its page by the
            // safe area); the bar goes below the toolbar, as the editor's does.
            let toolbar = safeAreaInsets.top
            let height = bar.frame.height
            bar.frame = NSRect(x: 0, y: toolbar, width: bounds.width, height: height)
            top = toolbar + height
        }
        content?.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }
}

/// The preview's find client, between NSTextFinder and the web view (which implements the
/// asynchronous find methods without declaring them).
///
/// WebKit gives each match's rectangles in page coordinates (scaled by the zoom, see
/// PreviewFindMatch), while NSTextFinder draws its highlights and current-match marker as if
/// they were in the view's, and WebKit's
/// `scrollFindMatchToVisible:` doesn't scroll a page whose find bar isn't WebKit's own. So the
/// matches are passed to the finder wrapped, with no rectangles of their own (it draws nothing),
/// and the page draws them instead: every match highlighted, the current one marked, scrolled
/// into view.
final class PreviewFindClient: NSObject {
    private let webView: NSView
    /// The latest search's matches (page rectangles), to highlight; empty clears them.
    var showMatches: ([NSRect]) -> Void = { _ in }
    /// The current match: mark it and scroll it into view.
    var showCurrent: (NSRect) -> Void = { _ in }
    /// The string of the latest search.
    var searchedString: String { latestString }

    /// The find bar closed: nothing is being searched any more.
    func forgetSearch() {
        latestString = ""
    }

    init(webView: NSView) {
        self.webView = webView
    }

    override func responds(to selector: Selector!) -> Bool { webView.responds(to: selector) }
    override func forwardingTarget(for selector: Selector!) -> Any? { webView }

    private var web: AsyncFindClient { unsafeBitCast(webView, to: AsyncFindClient.self) }

    // MARK: Searching

    /// A search request, waiting while another runs.
    private struct Search {
        let string: String, match: AnyObject?, options: UInt, maxResults: UInt
        let collector: ([AnyObject], Bool) -> Void
    }
    private var searching = false
    private var waiting: [Search] = []
    private var generation = 0
    private var latestString = ""

    /// Incremental search asks for every prefix as the word is typed (F, FI, FIN…), and WebKit
    /// runs the searches one after another, so in a 10 MB page the word's matches came up to
    /// ~640 ms after the last key. While a search runs, requests wait in order, and a request
    /// for a new string drops the waiting ones for older strings, answered with no matches (the
    /// finder has moved on from them). Requests for the same string (finding the next match
    /// after Return, say) all run.
    @objc(findMatchesForString:relativeToMatch:findOptions:maxResults:resultCollector:)
    func findMatches(for string: String, relativeTo match: AnyObject?, findOptions: UInt, maxResults: UInt,
                     resultCollector: @escaping ([AnyObject], Bool) -> Void) {
        latestString = string
        guard !string.isEmpty else {
            showMatches([])
            return resultCollector([], false)
        }
        let search = Search(string: string, match: (match as? PreviewFindMatch)?.inner ?? match, options: findOptions,
                            maxResults: maxResults, collector: resultCollector)
        guard searching else { return start(search) }
        for old in waiting where old.string != string { old.collector([], false) }
        waiting.removeAll { $0.string != string }
        waiting.append(search)
    }

    private func start(_ search: Search) {
        searching = true
        generation += 1
        let current = generation
        var answered = false
        let started = CFAbsoluteTimeGetCurrent()
        OpenTrace.logWall("preview find start \(search.string.count) chars")
        let finish = { [weak self] in
            guard let self, self.generation == current, self.searching else { return }
            self.searching = false
            if !self.waiting.isEmpty { self.start(self.waiting.removeFirst()) }
        }
        web.findMatches(for: search.string, relativeTo: search.match, findOptions: search.options, maxResults: search.maxResults) { [weak self] matches, didWrap in
            guard let self else { return }
            OpenTrace.logWall(String(format: "preview find answered %d chars: %d matches in %.0f ms", search.string.count, matches.count,
                                     (CFAbsoluteTimeGetCurrent() - started) * 1000))
            let handling = CFAbsoluteTimeGetCurrent()
            let wrapped = matches.compactMap { ($0 as? NSObject).map { PreviewFindMatch($0, in: self.webView) } }
            // A search for all matches (not just the next one) of the latest string: show them.
            if search.maxResults > 1, search.string == self.latestString { self.showMatches(wrapped.compactMap(\.pageRect)) }
            search.collector(wrapped, didWrap)
            OpenTrace.logWall(String(format: "preview find handled %d matches on the main thread in %.1f ms", matches.count,
                                     (CFAbsoluteTimeGetCurrent() - handling) * 1000))
            if !answered { answered = true; DispatchQueue.main.async(execute: finish) }
        }
        // Never wait forever on a search WebKit drops (the page reloading, say).
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: finish)
    }

    // MARK: The current match

    @objc(scrollFindMatchToVisible:) func scrollFindMatchToVisible(_ match: NSObject) {
        guard let match = match as? PreviewFindMatch else { return }
        if let rect = match.pageRect { showCurrent(rect) }
    }

    @objc(selectFindMatch:completionHandler:) func selectFindMatch(_ match: NSObject, completionHandler: @escaping () -> Void) {
        guard let match = match as? PreviewFindMatch else { return completionHandler() }
        web.selectFindMatch(match.inner, completionHandler: completionHandler)
    }

    /// The preview isn't editable.
    @objc(replaceMatches:withString:inSelectionOnly:resultCollector:)
    func replaceMatches(_ matches: [AnyObject], with string: String, inSelectionOnly: Bool, resultCollector: @escaping (UInt) -> Void) {
        resultCollector(0)
    }
}

/// A WebKit find match as NSTextFinder sees it: no rectangles of its own (the page draws the
/// highlights), the web view's match inside.
final class PreviewFindMatch: NSObject {
    let inner: NSObject
    /// The match in page coordinates (CSS pixels, from the top left of the page).
    let pageRect: NSRect?
    private weak var view: NSView?

    init(_ inner: NSObject, in view: NSView) {
        self.inner = inner
        self.view = view
        let rects = (inner.value(forKey: "textRects") as? [NSValue])?.map(\.rectValue) ?? []
        let union = rects.dropFirst().reduce(rects.first) { $0?.union($1) }
        pageRect = union.map { Self.pageRect(fromWebKit: $0, zoom: (view as? WKWebView).map { $0.pageZoom * $0.magnification } ?? 1) }
    }

    /// WebKit gives a match's rectangles from the top left of the page, but in the view's points:
    /// scaled by the page zoom (the font size setting) and by magnification (pinch). The page draws
    /// in CSS pixels, so at any zoom but 100% the highlight and the scroll to the match landed
    /// off the match, further off the further down the page it was.
    static func pageRect(fromWebKit rect: NSRect, zoom: CGFloat) -> NSRect {
        guard zoom > 0, zoom != 1 else { return rect }
        return NSRect(x: rect.minX / zoom, y: rect.minY / zoom, width: rect.width / zoom, height: rect.height / zoom)
    }

    @objc var containingView: NSView? { view }
    @objc var textRects: [NSValue] { [] }
    @objc(generateTextImage:) func generateTextImage(_ completionHandler: @escaping (NSImage?) -> Void) { completionHandler(nil) }
    override func forwardingTarget(for selector: Selector!) -> Any? { inner }
    override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || inner.responds(to: selector) }
}

/// WKWebView's asynchronous find method (it implements NSTextFinderClient without declaring it).
@objc private protocol AsyncFindClient {
    @objc(findMatchesForString:relativeToMatch:findOptions:maxResults:resultCollector:)
    func findMatches(for string: String, relativeTo match: AnyObject?, findOptions: UInt, maxResults: UInt,
                     resultCollector: @escaping ([AnyObject], Bool) -> Void)
    @objc(selectFindMatch:completionHandler:)
    func selectFindMatch(_ match: AnyObject, completionHandler: @escaping () -> Void)
}

/// The editor's scroll view. When its find bar closes (Esc or Done) while the bar has keyboard
/// focus, focus goes back to the text view, as in TextEdit (otherwise it's left nowhere: typing
/// goes nowhere and Find Next is disabled).
final class FindBarScrollView: NSScrollView {
    override var isFindBarVisible: Bool {
        get { super.isFindBarVisible }
        set {
            let closing = super.isFindBarVisible && !newValue
            let focusWasInBar = closing && (window?.focusIsIn(findBarView) ?? false)
            super.isFindBarVisible = newValue
            if focusWasInBar, let documentView { window?.returnFocus(to: documentView) }
        }
    }
}

extension NSWindow {
    /// Whether keyboard focus is in `view` (a text field being edited counts through its field
    /// editor), or nowhere (the window itself).
    func focusIsIn(_ view: NSView?) -> Bool {
        guard let responder = firstResponder else { return true }
        if responder === self { return true }
        var candidate = responder as? NSView
        if let editor = responder as? NSTextView, editor.isFieldEditor { candidate = editor.delegate as? NSView ?? editor }
        guard let view else { return false }
        while let current = candidate {
            if current === view { return true }
            candidate = current.superview
        }
        return false
    }

    /// Makes `view` first responder once AppKit has finished closing the bar.
    func returnFocus(to view: NSView) {
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view, view.window === self, self.focusIsLost else { return }
            self.makeFirstResponder(view)
        }
    }

    /// No view in this window has keyboard focus (the window itself has it, or a field editor
    /// left over from a field that's gone).
    var focusIsLost: Bool {
        guard let responder = firstResponder, responder !== self else { return true }
        if let editor = responder as? NSTextView, editor.isFieldEditor { return (editor.delegate as? NSView)?.window !== self }
        if let view = responder as? NSView { return view.window !== self }
        return false
    }
}
