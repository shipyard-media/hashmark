import HashmarkCore
import UIKit
import UniformTypeIdentifiers
import WebKit

/// One document, rendered. Page JavaScript is off; the page can load nothing from the network
/// unless remote images are turned on (its Content-Security-Policy), and links open outside.
final class ReaderViewController: UIViewController, WKNavigationDelegate, UIDocumentPickerDelegate {
    let document: MarkdownFileDocument
    private let schemeHandler = PreviewSchemeHandler()
    private(set) var webView: WKWebView!
    private(set) var rendered: RenderedMarkdown?
    private var renderGeneration = 0
    private var pendingScrollY: Double?
    private lazy var outlineItem = UIBarButtonItem(image: UIImage(systemName: "list.bullet.indent"), style: .plain,
                                                   target: self, action: #selector(showOutline))

    /// The headings changed (the sidebar on iPad shows them).
    var headingsChanged: (([OutlineHeading]) -> Void)?
    /// Tests: called each time a page has finished loading.
    var onPageLoaded: (() -> Void)?
    private(set) var pagesLoaded = 0
    /// Tests: how many pages have committed (a new page is in place from here; it finishes loading later).
    private(set) var pagesCommitted = 0
    /// Tests: called each time a page has committed (after the page is hidden, if it is to be).
    var onPageCommitted: (() -> Void)?
    /// Tests: the navigation's steps by name (load requested, provisional start, commit, finish, failure, web process ended).
    var onNavigationEvent: ((String) -> Void)?
    /// Tests: how long this reader's first page took from load request to commit and to finish, in seconds.
    private(set) var firstLoadTimings: (commit: TimeInterval, finish: TimeInterval)?
    private var firstLoadStarted: TimeInterval?
    private var firstLoadCommit: TimeInterval?

    init(document: MarkdownFileDocument) {
        self.document = document
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The page's scripts and message handlers. The scripts are installed again before each load (installPageScripts).
    private let userContent = WKUserContentController()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // As Files shows it: "Notes", not "Notes.md". (localizedName is empty until the document opens.)
        title = document.fileURL.deletingPathExtension().lastPathComponent
        navigationItem.style = .editor // a document's title, at the leading edge (shown on iPad too)

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: PreviewTemplate.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.dataDetectorTypes = []
        configuration.preferences.isTextInteractionEnabled = true
        configuration.userContentController = userContent
        // The page says when its height changes (layout, an image or a font arriving), so a restore
        // of the reading position can try again at that moment. This runs in the app's own content
        // world: the page itself has no JavaScript.
        // The page also says where it is scrolled, in its own units (CSS px). That is the position
        // that is saved across a reload or a crash: the scroll view's offset divided by its zoom scale
        // is only right while the scale has settled at 1.
        let scrollReporter = ScrollReporter { [weak self] y, settled in
            if settled { self?.lastReportedScrollY = y; self?.scrollInFlightY = nil } else { self?.scrollInFlightY = y }
        }
        userContent.add(scrollReporter, contentWorld: .defaultClient, name: ScrollReporter.name)
        let heightWatcher = PageHeightWatcher { [weak self] in self?.pageHeightChanged() }
        userContent.add(heightWatcher, contentWorld: .defaultClient, name: PageHeightWatcher.name)
        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.isOpaque = false
        // The page owns the safe areas (viewport-fit=cover and env(safe-area-inset-*) padding in
        // ReaderPage.css). The scroll view's own adjustment changed the viewport's height the moment
        // the page became tall enough to scroll, which moved the scroll position under a restore.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .systemBackground
        webView.accessibilityIdentifier = "reader.page"
        offsetObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scrollViewMoved(sizeChanged: false) }
        }
        // Only a real change in size: UIKit sets the size on every commit of the page, and each
        // restore step causes one, so reacting to every set would keep the restore looping.
        sizeObservation = webView.scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] _, change in
            guard change.oldValue != change.newValue else { return }
            MainActor.assumeIsolated { self?.scrollViewMoved(sizeChanged: true) }
        }
        view.addSubview(webView)
        webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(scrollPanChanged(_:)))

        let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
        close.accessibilityLabel = L10n.text("Close Document")
        navigationItem.leftBarButtonItem = close
        outlineItem.accessibilityLabel = L10n.text("Outline")
        outlineItem.accessibilityIdentifier = "reader.outline"
        outlineItem.isEnabled = false
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in completion(self?.menuItems() ?? []) },
        ]))
        more.accessibilityLabel = L10n.text("More")
        navigationItem.rightBarButtonItems = [more, outlineItem]

        NotificationCenter.default.addObserver(self, selector: #selector(diagramsRendered),
                                               name: .diagramsRendered, object: nil)
        document.open { [weak self] success in
            guard let self else { return }
            if success {
                if !self.document.localizedName.isEmpty { self.title = self.document.localizedName }
                self.render()
            } else {
                self.failedToOpen()
            }
        }
    }

    // MARK: The safe areas
    //
    // The scroll view does not adjust for them (contentInsetAdjustmentBehavior .never: its own
    // adjustment resized the viewport the moment the page became scrollable). The page pads itself.
    // env(safe-area-inset-*) reaches the page only after its first layout, so the page also gets the
    // insets from here, as --hm-safe-* custom properties set at document start, before anything is
    // laid out: the first screen does not move when env() arrives. They are set again when the
    // insets change (rotation).

    /// Whether the view has been laid out in a window: its insets are known from then on.
    private var hasLaidOutInWindow = false
    private var loadWaitingForLayout = false

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.window != nil else { return }
        hasLaidOutInWindow = true
        if loadWaitingForLayout { loadWaitingForLayout = false; startLoad() }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        let insets = view.safeAreaInsets
        webView?.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        webView?.evaluateJavaScript("(function () { const root = document.documentElement; if (!root) return false; "
                                    + Self.safeAreaAssignments(insets) + " return true; })()",
                                    in: nil, in: .defaultClient, completionHandler: nil)
    }

    /// The statements that set the page's --hm-safe-* properties on its root element.
    static func safeAreaAssignments(_ insets: UIEdgeInsets) -> String {
        func set(_ name: String, _ value: CGFloat) -> String {
            "root.style.setProperty('--hm-safe-\(name)', '\(Int(value.rounded()))px');"
        }
        return [set("top", insets.top), set("bottom", insets.bottom), set("left", insets.left), set("right", insets.right)].joined(separator: " ")
    }

    /// At document start the root element may not exist yet: the properties are set as soon as it does.
    static func safeAreaScript(_ insets: UIEdgeInsets) -> String {
        """
        (function () {
          const applyNow = function () { const root = document.documentElement; if (!root) return false; \(safeAreaAssignments(insets)) return true; };
          if (!applyNow()) { new MutationObserver(function (_, observer) { if (applyNow()) observer.disconnect(); }).observe(document, { childList: true }); }
        })();
        """
    }

    private func installPageScripts() {
        userContent.removeAllUserScripts()
        func add(_ source: String, _ time: WKUserScriptInjectionTime) {
            userContent.addUserScript(WKUserScript(source: source, injectionTime: time, forMainFrameOnly: true, in: .defaultClient))
        }
        add(Self.safeAreaScript(view.safeAreaInsets), .atDocumentStart)
        add(MathSpeech.script, .atDocumentEnd)
        for script in TestHooks.pageScripts { add(script, .atDocumentStart) } // tests' own scripts
        // Each document names itself, so an answer can be traced to the page that gave it (tests).
        add("window.mdrDocumentId = Math.random().toString(36).slice(2) + Date.now().toString(36);", .atDocumentStart)
        add(ScrollReporter.script, .atDocumentStart)
        add(PageHeightWatcher.script, .atDocumentEnd)
    }

    private func menuItems() -> [UIMenuElement] {
        // No symbol image: the menu exposes it as its own image and speaks the name "photo".
        let remote = UIAction(title: L10n.text("Load Remote Images"),
                              state: ReaderSettings.loadsRemoteImages ? .on : .off) { [weak self] _ in
            self?.setLoadsRemoteImages(!ReaderSettings.loadsRemoteImages)
        }
        remote.accessibilityHint = L10n.text("Images from the web load only when this is on.")
        return [remote]
    }

    /// Turns Load Remote Images on or off; the page reloads where it was.
    func setLoadsRemoteImages(_ on: Bool) {
        ReaderSettings.loadsRemoteImages = on
        loadPage()
    }

    // MARK: Rendering

    /// Renders the document in the background, then draws any diagrams and renders again.
    private func render() {
        renderGeneration += 1
        let generation = renderGeneration
        let text = document.text
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rendered = ReaderPage.render(text)
            DispatchQueue.main.async {
                guard let self, generation == self.renderGeneration else { return }
                self.show(rendered)
                if !rendered.pendingDiagrams.isEmpty { MermaidRenderer.shared.render(rendered.pendingDiagrams) }
            }
        }
    }

    private func show(_ rendered: RenderedMarkdown) {
        self.rendered = rendered
        outlineItem.isEnabled = !rendered.headings.isEmpty
        headingsChanged?(rendered.headings)
        loadPage()
    }

    @objc private func diagramsRendered() {
        guard let rendered, !rendered.pendingDiagrams.isEmpty, MermaidRenderer.shared.isIdle else { return }
        render()
    }

    /// Loads the page for the latest rendering. When one is showing already (a setting changed,
    /// diagrams finished, WebKit's process restarted), the new page opens where the reader was.
    private func loadPage() {
        guard rendered != nil else { return }
        if isWaitingForPosition { return } // the answer, or the crash handler, loads the latest rendering
        if let target = restoreTarget {
            // An earlier load's restore has not reached its position yet, so the page does not show
            // where the reader is: carry that restore's target to this load and end the old restore.
            pendingScrollY = target
            startLoad()
            return
        }
        if pagesLoaded > 0, pendingScrollY == nil {
            askForPositionThenLoad()
            return
        }
        startLoad()
    }

    private func startLoad() {
        guard let rendered else { return }
        // The page loads once the view has its safe-area insets (laid out in a window): they go in
        // with the page, before its first layout.
        guard view.window != nil, hasLaidOutInWindow else { loadWaitingForLayout = true; return }
        cancelRestore() // a newer load ends any earlier restore
        installPageScripts()
        let folder = document.fileURL.deletingLastPathComponent()
        schemeHandler.setDocumentDirectory(folder)
        schemeHandler.allowRemoteImages = ReaderSettings.loadsRemoteImages
        schemeHandler.coversSafeArea = true
        schemeHandler.themeCSS = ReaderPage.css + MathSpeech.css
        needsFolderAccess = FolderAccess.referencesLocalFiles(document.text) && !FolderAccess.canRead(folder)
        schemeHandler.body = (needsFolderAccess ? ReaderPage.folderNote(folderName: folder.lastPathComponent) : "")
            + ReaderPage.body(of: rendered)
        if pagesLoaded == 0, firstLoadStarted == nil { firstLoadStarted = ProcessInfo.processInfo.systemUptime }
        onNavigationEvent?("load requested")
        webView.load(URLRequest(url: schemeHandler.templateURL))
    }

    // MARK: Keeping the position across a reload

    /// A reload remembers where the page showing is scrolled, for the next page to open there.
    /// The page says (asked before the next load, so the old page answers): the scroll view can lag
    /// a scroll made in the page (an outline jump). The scroll view's own offset stands in until
    /// then. If the page never answers (its process is gone), a 2 s timer loads anyway, and a crash
    /// ends the wait at once (webViewWebContentProcessDidTerminate).
    private func askForPositionThenLoad() {
        isWaitingForPosition = true
        pendingScrollY = knownScrollY
        onNavigationEvent?(knownScrollYDescription)
        positionRequest += 1
        let request = positionRequest
        let finish: (Double?) -> Void = { [weak self] y in
            guard let self, self.isWaitingForPosition, request == self.positionRequest else { return }
            self.endPositionWait()
            if let y, self.pendingScrollY != nil { self.pendingScrollY = y }
            self.startLoad()
        }
        webView.evaluateJavaScript("window.scrollY", in: nil, in: .defaultClient) { result in
            finish((try? result.get()) as? Double)
        }
        let timeout = DispatchWorkItem { finish(nil) }
        positionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
    }

    /// Ends the wait: its timer is cancelled and a late answer is ignored.
    private func endPositionWait() {
        isWaitingForPosition = false
        positionTimeout?.cancel()
        positionTimeout = nil
        positionRequest += 1
    }
    private var positionRequest = 0
    private var positionTimeout: DispatchWorkItem?
    /// Tests: a reload is waiting for the old page's scroll position.
    private(set) var isWaitingForPosition = false

    /// Scrolls the new page to where the reader was. Right after didFinish the page can still be
    /// too short to scroll that far (layout pending, images and fonts still arriving), so the
    /// restore tries once now and again each time the page says its height changed, until the page
    /// reaches the position; then it stops. restoreGiveUpAfter ends it if the page never gets that
    /// tall (a backstop: the page's height is the signal, not a timer). Each restore has a token. A
    /// newer load, the reader dragging the page, a jump (outline, link), a crash and deinit all end it,
    /// so it never pulls the page back from where the reader has gone.
    func beginRestore(to y: Double) {
        cancelRestore()
        restoreTarget = y
        let token = restoreToken
        restoreAttempts[token] = 0
        restoreLooks[token] = 0
        let giveUp = DispatchWorkItem { [weak self] in
            guard let self, token == self.restoreToken else { return }
            self.endRestore(reason: "giveUp")
        }
        restoreGiveUp = giveUp
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreGiveUpAfter, execute: giveUp)
        restoreStep(token: token)
    }

    /// The page's height changed (see PageHeightWatcher): a restore still short of its position tries again.
    fileprivate func pageHeightChanged() {
        guard restoreTarget != nil else { return }
        restoreStep(token: restoreToken)
    }

    private func restoreStep(token: Int) {
        guard token == restoreToken, let y = restoreTarget else { return }
        if restoreStepInFlight { restoreAnotherStep = true; return } // the answer will look again
        restoreStepInFlight = true
        restoreAnotherStep = false
        restoreLooks[token, default: 0] += 1
        // A position that cannot be reached yet is never asked for, on either side: the page is looked
        // at (its height against the viewport), and the scroll view's content size is checked here (the
        // scroll view learns the page's height a moment after the page does, and clamps a scroll made in
        // the meantime back to the top: that was the bounce). The scroll is issued only once both
        // fit. Until then the restore waits for the next height change (the page's, or the scroll view's).
        let scrollView = webView.scrollView
        let scale = max(Double(scrollView.zoomScale), 0.01)
        let scrollViewFits = (Double(scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom) / scale) + 1 >= y
        let script = "(function () { const pageFits = document.documentElement.scrollHeight - window.innerHeight + 1 >= \(y); "
            + "const issue = pageFits && \(scrollViewFits); if (issue) { window.scrollTo(0, \(y)); } "
            + "return [window.scrollY, window.mdrDocumentId || '', issue, pageFits]; })()"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, token == self.restoreToken else { return }
            self.restoreStepInFlight = false
            let answer = (try? result.get()) as? [Any]
            let got = answer?.first as? Double ?? 0
            if answer.map({ $0.count > 2 && ($0[2] as? NSNumber)?.boolValue == true }) == true { self.restoreAttempts[token, default: 0] += 1 }
            let pageFits = answer.map { $0.count > 3 && ($0[3] as? NSNumber)?.boolValue == true } ?? false
            self.lastRestoreAnswer = (got, answer?.dropFirst().first as? String ?? "")
            if abs(got - y) <= 2, abs(self.pageScrollY - y) <= 2 {
                // Reached, by the page's script and by the scroll view (the page can be taller in the
                // script than in the scroll view for a moment, and the scroll view wins). The page can
                // still bounce back for a frame while it lays out what made it tall enough, so the
                // restore is done only when the position holds after two frames of the page.
                self.confirmRestore(token: token, at: y)
            } else if self.restoreAnotherStep {
                self.restoreStep(token: token) // the height changed while this try was out
            } else if self.restoreFinishedLoading, abs(got - y) > 2, !pageFits {
                // Every resource has loaded and the page is still too short: nothing more is coming
                // that is known to make it taller, so show it where it is. The restore goes on (a late
                // change in height still gets the reader's position).
                self.revealPage("heightStopped")
            }
        }
    }

    /// The position was reached: it must hold after the page has drawn twice (a layout pass that
    /// follows the growth can put the page back for a frame). If it does not, the restore goes on.
    /// The 150 ms timer only guards a page that never draws (hidden), so it cannot hold the restore up.
    private func confirmRestore(token: Int, at y: Double) {
        let script = "await new Promise(function (r) { requestAnimationFrame(function () { requestAnimationFrame(r); }); setTimeout(r, 150); }); return window.scrollY;"
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self, token == self.restoreToken, self.restoreTarget != nil else { return }
            let got = (try? result.get()) as? Double ?? -1
            if abs(got - y) <= 2, abs(self.pageScrollY - y) <= 2 {
                self.endRestore(revealing: false)
                self.revealWhenScrollViewReaches(y)
            } else {
                self.restoreStep(token: token) // it bounced: put it back and look again
            }
        }
    }

    private func endRestore(revealing: Bool = true, reason: String = "cancelled") {
        restoreGiveUp?.cancel()
        restoreGiveUp = nil
        restoreTarget = nil
        restoreStepInFlight = false
        restoreAnotherStep = false
        restoreFinishedLoading = false
        if revealing { revealPage(reason) }
    }

    // MARK: Keeping the page out of sight until the position is restored

    /// A new page that opens at a saved position stays invisible (alpha only: no layout changes)
    /// until the position is in place, so it never shows at the top first. Tests: hidden now.
    private(set) var isPageHiddenForRestore = false
    private var revealTarget: Double?
    private var revealBackstop: DispatchWorkItem?
    private var offsetObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?

    private var restoreFinishedLoading = false

    /// The scroll view's offset or size changed. A page waiting to be revealed may now be. A restore
    /// that the page's script has reached but the scroll view has not (its content is not tall
    /// enough yet, so UIKit holds the offset back and can send the clamped position to the page)
    /// looks again when the content grows, and when the offset arrives at the target. Not on every
    /// offset change: the restore's own scrolling would call it again and again.
    private func scrollViewMoved(sizeChanged: Bool) {
        checkReveal()
        guard let target = restoreTarget else { return }
        if sizeChanged || abs(pageScrollY - target) <= 2 { restoreStep(token: restoreToken) }
    }

    private func hidePageForRestore() {
        Self.revealStats["hidden", default: 0] += 1
        isPageHiddenForRestore = true
        webView.alpha = 0
    }

    /// How pages hidden for a restore were shown again, since the process started (tests print it).
    /// "position" is the wanted way; every other reason means the reader waited on a blank page
    /// that was not, as far as the page's own signals went, ready: "backstop" is the 1 s guard.
    nonisolated(unsafe) static var revealStats: [String: Int] = [:]

    private func revealPage(_ reason: String) {
        if isPageHiddenForRestore { Self.revealStats[reason, default: 0] += 1 }
        revealBackstop?.cancel()
        revealBackstop = nil
        revealTarget = nil
        isPageHiddenForRestore = false
        webView.alpha = 1
    }

    private func revealWhenScrollViewReaches(_ y: Double) {
        guard isPageHiddenForRestore else { return }
        revealTarget = y
        checkReveal()
        guard isPageHiddenForRestore else { return }
        // The scroll view's offset follows the page's within a frame. This only guards against it
        // never doing so.
        let backstop = DispatchWorkItem { [weak self] in self?.revealPage("backstop") }
        revealBackstop = backstop
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: backstop)
    }

    private func checkReveal() {
        guard isPageHiddenForRestore, let target = revealTarget else { return }
        if abs(pageScrollY - target) <= 2 { revealPage("position") }
    }

    private func cancelRestore() {
        restoreToken += 1
        endRestore()
    }

    private(set) var restoreToken = 0
    private var restoreGiveUp: DispatchWorkItem?
    private var restoreStepInFlight = false
    private var restoreAnotherStep = false
    private var restoreTarget: Double?
    /// How long a restore waits for the page to grow tall enough before it gives up (tests shorten it).
    var restoreGiveUpAfter: TimeInterval = 10
    /// Tests: how many times each restore (by token) scrolled the page: only when the position fits in the page.
    private(set) var restoreAttempts: [Int: Int] = [:]
    /// Tests: how many times each restore looked at the page (a scroll or not).
    private(set) var restoreLooks: [Int: Int] = [:]
    /// Tests: what the last restore step's page said (its scroll position and which document it was).
    private(set) var lastRestoreAnswer: (y: Double, document: String)?
    /// Tests: a restore is still trying to reach its position.
    var isRestoringScroll: Bool { restoreTarget != nil }

    /// The reader started dragging the page: whatever they scroll to is where they are.
    @objc func scrollPanChanged(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began { cancelRestore() }
    }

    deinit {
        restoreGiveUp?.cancel()
        positionTimeout?.cancel()
    }

    /// How far the page is scrolled, in page points (its window.scrollY), from the scroll view.
    /// Tests: the last position the page itself reported (CSS px), nil until the document says.
    private(set) var lastReportedScrollY: Double?
    /// Tests: the page's latest scroll position, said at a scroll event and not yet settled (the
    /// settled report comes two frames after the last event, later on a busy device). Newer than
    /// lastReportedScrollY while it is set.
    private(set) var scrollInFlightY: Double?

    /// Where the reader is, for saving across a reload or a crash: what the page last reported; until it
    /// has, the scroll view's offset, only while the zoom scale is 1 (while it is changing the offset
    /// divided by it is not a position in the page), and the top otherwise.
    private var knownScrollYDescription: String {
        let scrollView = webView.scrollView
        return "saved position \(knownScrollY) (in flight \(scrollInFlightY.map { "\($0)" } ?? "none"), reported \(lastReportedScrollY.map { "\($0)" } ?? "none"), "
            + "scroll view \(scrollView.contentOffset.y + scrollView.adjustedContentInset.top), zoom \(scrollView.zoomScale))"
    }

    private var knownScrollY: Double {
        let scrollView = webView.scrollView
        return Self.savedPosition(inFlight: scrollInFlightY, reported: lastReportedScrollY, offset: Double(scrollView.contentOffset.y + scrollView.adjustedContentInset.top),
                                  zoomScale: Double(scrollView.zoomScale))
    }

    /// The position to keep: what the page reported; without that, the scroll view's offset when the
    /// scale is 1, and the top while it is not.
    static func savedPosition(inFlight: Double? = nil, reported: Double?, offset: Double, zoomScale: Double) -> Double {
        if let inFlight { return inFlight } // newer than the settled report, which can be late
        if let reported { return reported }
        return abs(zoomScale - 1) < 0.01 ? max(0, offset) : 0
    }

    private var pageScrollY: Double {
        let scrollView = webView.scrollView
        return max(0, Double((scrollView.contentOffset.y + scrollView.adjustedContentInset.top) / max(scrollView.zoomScale, 0.01)))
    }

    // MARK: Folder access

    /// The document points at files beside it that the reader can't read (the page says so).
    private(set) var needsFolderAccess = false

    /// The folder picker last asked for (tests).
    private(set) weak var folderPicker: UIDocumentPickerViewController?
    /// Tests only: takes the place of showing the picker. The system's picker is another process's view;
    /// how long it takes to come up or to go away is its, not the reader's.
    var presentFolderPickerForTesting: ((UIDocumentPickerViewController) -> Void)?

    /// The folder note's link: the folder picker, opened at the document's folder.
    func askForFolderAccess() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.directoryURL = document.fileURL.deletingLastPathComponent()
        picker.delegate = self
        folderPicker = picker
        if let presentForTesting = presentFolderPickerForTesting { presentForTesting(picker); return }
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let chosen = urls.first else { return }
        FolderAccess.remember(chosen)
        loadPage() // where the reader was; the note stays if the folder chosen isn't the note's
    }

    // MARK: Outline

    /// iPad: the sidebar. iPhone (or no room for a sidebar): a full-height sheet, since a
    /// half-height one leaves page text showing that VoiceOver can't reach.
    @objc private func showOutline() {
        guard let headings = rendered?.headings, !headings.isEmpty else { return }
        if let split = splitViewController as? ReaderSplitViewController, split.toggleSidebar() { return }
        let outline = OutlineViewController(headings: headings, showsDoneButton: true) { [weak self] heading in
            self?.dismiss(animated: true)
            self?.scroll(to: heading)
        }
        let navigation = UINavigationController(rootViewController: outline)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.large()]
        present(navigation, animated: true)
    }

    func scroll(to heading: OutlineHeading) {
        cancelRestore() // the reader chose where to be
        let selector = heading.anchor.isEmpty ? "[data-sourcepos^=\"\(heading.line):\"]" : "#" + heading.anchor
        let script = "const e = document.querySelector(selector); if (e) e.scrollIntoView({block: 'start'}); return !!e;"
        webView.callAsyncJavaScript(script, arguments: ["selector": selector], in: nil, in: .defaultClient) { _ in }
    }

    // MARK: Closing

    private func close() {
        document.close(completionHandler: nil)
        dismiss(animated: true)
    }

    private func failedToOpen() {
        let alert = UIAlertController(title: L10n.text("The document couldn’t be opened."),
                                      message: L10n.text("It may not be a text file, or it’s no longer available."), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.text("OK"), style: .default) { [weak self] _ in self?.dismiss(animated: true) })
        present(alert, animated: true)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        switch ReaderPage.action(for: navigationAction.request.url, pageURL: schemeHandler.templateURL,
                                 isTap: navigationAction.navigationType == .linkActivated) {
        case .load:
            if navigationAction.navigationType == .linkActivated { cancelRestore() } // an in-page jump
            decisionHandler(.allow)
        case .openOutside(let url):
            decisionHandler(.cancel)
            UIApplication.shared.open(url)
        case .allowFolderAccess:
            decisionHandler(.cancel)
            askForFolderAccess()
        case .ignore: decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        onNavigationEvent?("provisional navigation started")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onNavigationEvent?("provisional navigation failed: \((error as NSError).domain) \((error as NSError).code)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onNavigationEvent?("navigation failed: \((error as NSError).domain) \((error as NSError).code)")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        onNavigationEvent?("commit")
        lastReportedScrollY = nil // the new document has not said where it is
        scrollInFlightY = nil
        pagesCommitted += 1
        // The restore starts with the page, not when its last image has loaded: it tries again as the
        // page grows (PageHeightWatcher), so it lands as soon as the page is tall enough. Until then
        // the page is kept out of sight if the position is not the top.
        if let y = pendingScrollY {
            pendingScrollY = nil
            beginRestore(to: y)
            if y > 2 { hidePageForRestore() }
        }
        if firstLoadCommit == nil, let started = firstLoadStarted { firstLoadCommit = ProcessInfo.processInfo.systemUptime - started }
        onPageCommitted?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onNavigationEvent?("finish")
        if restoreTarget != nil {
            // The page has loaded everything: one more try, and if it is still short the page is shown as it is.
            restoreFinishedLoading = true
            restoreStep(token: restoreToken)
        }
        if let anchor = TestHooks.scrollAnchor, let heading = rendered?.headings.first(where: { $0.anchor == anchor }) {
            scroll(to: heading)
        }
        if firstLoadTimings == nil, let started = firstLoadStarted, let commit = firstLoadCommit {
            firstLoadTimings = (commit, ProcessInfo.processInfo.systemUptime - started)
        }
        pagesLoaded += 1
        onPageLoaded?()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onNavigationEvent?("web content process ended")
        // The page is gone: nothing will answer a pending position request, and no restore can
        // run. End the wait (and its timer) and the restore, keep the best position known (the
        // restore's target, else what the wait stood in with, else the scroll view's offset) and
        // reload now.
        let target = restoreTarget
        onNavigationEvent?("crash: restore target \(target.map { "\($0)" } ?? "none"), pending \(pendingScrollY.map { "\($0)" } ?? "none"), " + knownScrollYDescription)
        endPositionWait()
        cancelRestore()
        if let target { pendingScrollY = target }
        else if pagesLoaded > 0, pendingScrollY == nil { pendingScrollY = knownScrollY }
        startLoad()
    }
}

/// Tells the reader when the page's height changes: layout settling, an image or a font arriving.
/// The script runs in the app's content world (the page has no JavaScript of its own).
private final class PageHeightWatcher: NSObject, WKScriptMessageHandler {
    static let name = "mdrHeight"
    static let script = """
    (function () {
      const post = () => { try { window.webkit.messageHandlers.mdrHeight.postMessage(document.documentElement.scrollHeight); } catch (e) {} };
      const watch = new ResizeObserver(post);
      watch.observe(document.documentElement);
      if (document.body) watch.observe(document.body);
      document.addEventListener("load", post, true);
      document.addEventListener("error", post, true);
      if (document.fonts && document.fonts.ready) document.fonts.ready.then(post);
    })();
    """
    private let changed: () -> Void
    init(_ changed: @escaping () -> Void) { self.changed = changed }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { changed() }
}

/// Tells the reader where the page is scrolled (its own scrollY, CSS px), in the app's content world.
private final class ScrollReporter: NSObject, WKScriptMessageHandler {
    static let name = "mdrScroll"
    // A scroll event does not report at once: the position is reported when no scroll event has
    // come for two frames of the page. The page can jump to the top and straight back while its
    // viewport changes size (it does when the page first gets tall enough to scroll: the traces show
    // the height unchanged, scrollY 0 for about 20 ms, then the position again), and that is not
    // where the reader is.
    static let script = """
    (function () {
      let quiet = 0;
      const say = function (settled) {
        try { window.webkit.messageHandlers.mdrScroll.postMessage([window.scrollY, settled]); } catch (e) {}
      };
      const settle = function () {
        if (--quiet > 0) { requestAnimationFrame(settle); return; }
        say(1);
      };
      window.addEventListener("scroll", function () {
        say(0);
        if (quiet <= 0) { quiet = 2; requestAnimationFrame(settle); } else { quiet = 2; }
      }, { passive: true });
    })();
    """
    /// The position, and whether it has settled (no scroll event for two frames) or is the latest event's.
    private let moved: (Double, Bool) -> Void
    init(_ moved: @escaping (Double, Bool) -> Void) { self.moved = moved }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let say = message.body as? [NSNumber], say.count == 2 else { return }
        moved(say[0].doubleValue, say[1].boolValue)
    }
}
