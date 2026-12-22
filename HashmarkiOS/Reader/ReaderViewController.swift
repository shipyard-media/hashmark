import HashmarkCore
import UIKit
import UniformTypeIdentifiers
import WebKit

/// One document: its Markdown source in the editor, its rendered preview, or both side by side
/// (Edit, Split, Preview). Opens in Preview, as a reader; Edit (or ⌘1) shows the editor.
///
/// The preview's page JavaScript is off; it can load nothing from the network unless remote
/// images are turned on (its Content-Security-Policy), and links open outside. While editing, the
/// preview follows the text a moment after typing pauses, and in Split it follows the editor's
/// scroll position.
final class ReaderViewController: UIViewController, WKNavigationDelegate, UITextViewDelegate, UIDocumentPickerDelegate {
    let document: MarkdownFileDocument
    private let schemeHandler = PreviewSchemeHandler()
    private(set) var webView: WKWebView!
    private(set) var editor: MarkdownEditorView!
    private var panes: DocumentPanesView!
    private(set) var rendered: RenderedMarkdown?
    private var renderGeneration = 0
    private var pendingScrollY: Double?
    private lazy var outlineItem = UIBarButtonItem(image: UIImage(systemName: "list.bullet.indent"), style: .plain,
                                                   target: self, action: #selector(showOutline))

    /// The mode chosen. Where there's no room for Split (a compact width) the editor is shown
    /// alone, and Split comes back when the window is wide again.
    private(set) var requestedMode: DocumentMode
    /// The mode shown.
    var mode: DocumentMode { requestedMode.effective(in: traitCollection.horizontalSizeClass) }
    /// Show the keyboard when the document has opened (a new document).
    private let focusEditorOnOpen: Bool

    private enum OpenState { case notStarted, opening, finished }
    private(set) var isDocumentOpen = false
    /// Tracks `document.open` (started in `viewDidLoad`). Closing before `viewDidLoad`
    /// completes immediately; closing while `.opening` waits for the open callback because
    /// UIDocument does not finish a close started while an open is in progress.
    private var openState: OpenState = .notStarted
    /// Closes waiting for `document.open` or an in-flight `document.close` to finish.
    private var pendingCloses: [(Bool) -> Void] = []
    private var isClosingDocument = false
    /// The page is loaded, so a new render replaces its content in place (no reload, no flash,
    /// and the scroll position stays).
    private var pageIsLoaded = false
    /// The editor has changes the preview doesn't show yet.
    private(set) var previewIsStale = false
    private var renderTimer: Timer?
    private var syncScheduled = false
    private var showingSaveError = false
    /// While a close is saving: its failure is reported by the close's own alert (Keep Editing,
    /// Close Without Saving, Try Again), not the general save-error alert (OK).
    var isClosing = false // internal for the tests (see closeFailed)
    /// The close's save-failed alert, while it is up.
    private weak var closeSaveAlert: UIAlertController?

    /// How long after typing pauses the preview is brought up to date (when it's shown; while only
    /// the editor is, the outline still follows, a little later).
    static let previewDelay: TimeInterval = 0.3
    static let hiddenPreviewDelay: TimeInterval = 1.0

    /// The headings changed (the sidebar on iPad shows them).
    var headingsChanged: (([OutlineHeading]) -> Void)?
    /// Tests: called each time a page has finished loading, or its content was replaced.
    var onPageLoaded: (() -> Void)?
    private(set) var pagesLoaded = 0
    private(set) var previewUpdates = 0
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

    init(document: MarkdownFileDocument, mode: DocumentMode = .preview, focusEditor: Bool = false) {
        self.document = document
        requestedMode = mode
        focusEditorOnOpen = focusEditor
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The page's scripts and message handlers. The scripts are installed again before each load (installPageScripts).
    private let userContent = WKUserContentController()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DocumentTheme.background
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
        webView.navigationDelegate = self
        webView.isOpaque = false
        // The page owns the safe areas (viewport-fit=cover and env(safe-area-inset-*) padding in
        // ReaderPage.css). The scroll view's own adjustment changed the viewport's height the moment
        // the page became tall enough to scroll, which moved the scroll position under a restore.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = DocumentTheme.background
        webView.accessibilityIdentifier = "reader.page"
        webView.isFindInteractionEnabled = true // Find in the preview, too
        AnimationProbe.webView = webView // UI tests log its state
        offsetObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scrollViewMoved(sizeChanged: false) }
        }
        // Only a real change in size: UIKit sets the size on every commit of the page, and each
        // restore step causes one, so reacting to every set would keep the restore looping.
        sizeObservation = webView.scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] _, change in
            guard change.oldValue != change.newValue else { return }
            MainActor.assumeIsolated { self?.scrollViewMoved(sizeChanged: true) }
        }

        editor = MarkdownEditorView()
        editor.delegate = self
        #if DEBUG
        if TestHooks.caretAtEnd { observeFocusEditorAtEndForTest() }
        #endif
        editor.isEditable = false // until the document has opened

        // The panes end at the keyboard (when there's one on screen), so the caret and the end of
        // the text are never behind it; without a keyboard they run to the bottom edge, under the
        // home indicator: the editor takes the safe area as its content inset, and the preview's page
        // pads itself for the part of it that falls on the preview (previewSafeAreaInsets).
        panes = DocumentPanesView(editor: editor, preview: webView)
        panes.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panes)
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            panes.topAnchor.constraint(equalTo: view.topAnchor),
            panes.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panes.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panes.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(scrollPanChanged(_:)))

        let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
        close.accessibilityLabel = L10n.text("Close Document")
        navigationItem.leftBarButtonItem = close
        outlineItem.accessibilityLabel = L10n.text("Outline")
        outlineItem.accessibilityIdentifier = "reader.outline"
        outlineItem.isEnabled = false
        applyMode()
        registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (self: ReaderViewController, _) in
            self.applyMode()
        }

        NotificationCenter.default.addObserver(self, selector: #selector(diagramsRendered),
                                               name: .diagramsRendered, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(documentStateChanged),
                                               name: UIDocument.stateChangedNotification, object: document)
        NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undoManagerChanged(_:)), name: name, object: nil)
        }
        document.didReload = { [weak self] in self?.documentReloaded() }
        openState = .opening
        document.open { [weak self] success in
            guard let self else { return }
            self.openState = .finished
            let pending = self.pendingCloses
            self.pendingCloses = []
            if success {
                LastOpenDocument.remember(self.document.fileURL)
                if !self.document.localizedName.isEmpty, self.title != self.document.localizedName {
                    BarLog.note("title set")
                    self.title = self.document.localizedName
                }
                self.documentOpened()
            } else if pending.isEmpty {
                self.failedToOpen()
            }
            if !pending.isEmpty {
                self.finishClosing(pending)
            }
        }
    }

    #if DEBUG
    /// UI tests only (HASHMARK_UITEST_CARET=end): a test asks for the keyboard focus and the caret
    /// at the end without a tap, which would put the caret where it lands (TestHooks.focusEditorAtEnd).
    private func observeFocusEditorAtEndForTest() {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(), { _, observer, _, _, _ in
            guard let observer else { return }
            let reader = Unmanaged<ReaderViewController>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { reader.focusEditorAtEndForTest() }
        }, TestHooks.focusEditorAtEnd as CFString, nil, .deliverImmediately)
    }

    private func focusEditorAtEndForTest() {
        guard TestHooks.caretAtEnd, isDocumentOpen, mode.showsEditor, viewIfLoaded?.window != nil else { return }
        editor.selectedRange = NSRange(location: (editor.text ?? "").utf16.count, length: 0)
        editor.becomeFirstResponder()
    }
    #endif

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The keyboard shortcuts (⌘S, ⌘1–3) reach the document even before anything is tapped.
        if TestHooks.caretAtEnd, isDocumentOpen, mode.showsEditor { editor.becomeFirstResponder() } // see TestHooks
        else if !editor.isFirstResponder { becomeFirstResponder() }
    }

    override var canBecomeFirstResponder: Bool { true }

    private func documentOpened() {
        editor.load(document.text)
        // Strongly held: a save that runs after the screen has gone still reads the editor's text.
        let editor = self.editor!
        document.currentText = { editor.text }
        editor.isEditable = true
        isDocumentOpen = true
        render()
        if TestHooks.caretAtEnd {
            editor.selectedRange = NSRange(location: (editor.text ?? "").utf16.count, length: 0)
            if mode.showsEditor { editor.becomeFirstResponder() }
        }
        if focusEditorOnOpen, mode.showsEditor { editor.becomeFirstResponder() }
    }

    // MARK: The safe areas
    //
    // The scroll view does not adjust for them (contentInsetAdjustmentBehavior .never: its own
    // adjustment resized the viewport the moment the page became scrollable). The page pads itself.
    // env(safe-area-inset-*) reaches the page only after its first layout, so the page also gets the
    // insets from here, as --hm-safe-* custom properties set at document start, before anything is
    // laid out: the first screen does not move when env() arrives. They are set again when the
    // insets change (rotation, a mode change, the keyboard). They are the part of the safe area that
    // falls on the preview, not the whole view's: in Split the preview is the right-hand pane, and
    // with the keyboard up the panes end above the home indicator.

    /// Whether the view has been laid out in a window: its insets are known from then on.
    private var hasLaidOutInWindow = false
    private var loadWaitingForLayout = false
    /// The insets the page and the scroll indicator were last given.
    private var appliedPreviewInsets: UIEdgeInsets?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.window != nil else { return }
        hasLaidOutInWindow = true
        updatePreviewSafeArea()
        if loadWaitingForLayout { loadWaitingForLayout = false; startLoad() }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updatePreviewSafeArea()
    }

    /// The view's safe area as it falls on the preview's pane, as laid out now.
    var previewSafeAreaInsets: UIEdgeInsets {
        panes.layoutIfNeeded()
        return Self.insets(of: webView.convert(webView.bounds, to: view), in: view.bounds, safeArea: view.safeAreaInsets)
    }

    /// How far into `frame` the insets `safeArea` of `bounds` reach.
    static func insets(of frame: CGRect, in bounds: CGRect, safeArea: UIEdgeInsets) -> UIEdgeInsets {
        let safe = bounds.inset(by: safeArea)
        return UIEdgeInsets(top: max(0, safe.minY - frame.minY), left: max(0, safe.minX - frame.minX),
                            bottom: max(0, frame.maxY - safe.maxY), right: max(0, frame.maxX - safe.maxX))
    }

    /// Gives the page (its --hm-safe-* properties) and the scroll indicator the preview's insets, when they change.
    private func updatePreviewSafeArea() {
        guard isViewLoaded, panes != nil, view.window != nil else { return }
        let insets = previewSafeAreaInsets
        guard insets != appliedPreviewInsets else { return }
        appliedPreviewInsets = insets
        webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        webView.evaluateJavaScript("(function () { const root = document.documentElement; if (!root) return false; "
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
        let insets = previewSafeAreaInsets
        appliedPreviewInsets = insets
        webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        add(Self.safeAreaScript(insets), .atDocumentStart)
        add(MathSpeech.script, .atDocumentEnd)
        for script in TestHooks.pageScripts { add(script, .atDocumentStart) } // tests' own scripts
        // Each document names itself, so an answer can be traced to the page that gave it (tests).
        add("window.mdrDocumentId = Math.random().toString(36).slice(2) + Date.now().toString(36);", .atDocumentStart)
        add(ScrollReporter.script, .atDocumentStart)
        add(PageHeightWatcher.script, .atDocumentEnd)
    }

    // MARK: Bar items

    // The More menu is built once, and builds its items each time it opens (moreMenuElements):
    // the bar item and its menu are never replaced, and what's shown is always the current state.
    private lazy var findAction = UIAction(title: L10n.text("Find…"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
        self?.find(nil)
    }
    private lazy var findAndReplaceAction = UIAction(title: L10n.text("Find and Replace…"),
                                                    image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self] _ in
        self?.findAndReplace(nil)
    }
    // No symbol image: the menu exposes it as its own image and speaks the name "photo".
    private lazy var remoteImagesAction: UIAction = {
        let action = UIAction(title: L10n.text("Load Remote Images"),
                              state: ReaderSettings.loadsRemoteImages ? .on : .off) { [weak self] _ in
            self?.setLoadsRemoteImages(!ReaderSettings.loadsRemoteImages)
        }
        action.accessibilityHint = L10n.text("Images from the web load only when this is on.")
        return action
    }()

    private lazy var moreItem: UIBarButtonItem = {
        // Built each time it opens, from the current state: Find and Replace once the document is
        // open, and Load Remote Images' checkmark as it is now. The bar item's menu is never
        // replaced (a menu copies its elements, so changing an action later doesn't reach it).
        let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] provide in
            provide(self?.moreMenuElements() ?? [])
        }])
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: menu)
        more.accessibilityLabel = L10n.text("More")
        return more
    }()

    private func moreMenuElements() -> [UIMenuElement] {
        var find: [UIMenuElement] = [findAction]
        if isDocumentOpen { find.append(findAndReplaceAction) }
        remoteImagesAction.state = ReaderSettings.loadsRemoteImages ? .on : .off
        return [UIMenu(options: .displayInline, children: find), remoteImagesAction]
    }

    /// Edit, Split and Preview, where there's room for all three (iPad, a wide window).
    private lazy var modeControl: UISegmentedControl = {
        let control = UISegmentedControl(items: DocumentMode.allCases.map(\.title))
        control.accessibilityIdentifier = "document.mode"
        control.accessibilityLabel = L10n.text("View Mode")
        control.addAction(UIAction { [weak self, weak control] _ in
            guard let self, let control, let mode = DocumentMode(rawValue: control.selectedSegmentIndex) else { return }
            self.setMode(mode, focusEditor: mode.showsEditor && !self.mode.showsEditor)
        }, for: .valueChanged)
        return control
    }()
    private lazy var modeItem = UIBarButtonItem(customView: modeControl)

    /// Edit and Done, where only one pane fits (iPhone, Slide Over): the reader's Edit button.
    private lazy var editItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .edit, primaryAction: UIAction { [weak self] _ in
            self?.setMode(.edit, focusEditor: true)
        })
        item.accessibilityIdentifier = "document.edit"
        return item
    }()
    private lazy var doneItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.setMode(.preview)
        })
        item.accessibilityIdentifier = "document.done"
        return item
    }()

    private func updateBarItems() {
        if traitCollection.horizontalSizeClass == .compact {
            setRightBarItems([mode == .preview ? editItem : doneItem, moreItem, outlineItem])
        } else {
            modeControl.selectedSegmentIndex = mode.rawValue
            setRightBarItems([moreItem, outlineItem, modeItem])
        }
    }

    /// Sets the bar's right items only when they differ: the same items again would still make
    /// the bar lay them out afresh.
    private func setRightBarItems(_ items: [UIBarButtonItem]) {
        let current = navigationItem.rightBarButtonItems ?? []
        guard current.count != items.count || !zip(current, items).allSatisfy({ $0 === $1 }) else {
            BarLog.note("right bar items unchanged")
            return
        }
        BarLog.note("right bar items set: \(items.count)")
        navigationItem.rightBarButtonItems = items
    }


    /// The More menu shows Find and Replace once a document is open, and the remote-images state.
    /// Find and Replace is added once, when the document opens, before anyone can open the menu;
    /// after that the menu and its actions stay, and only Load Remote Images' state changes.
    /// The More menu as it would open now (for tests).
    var moreMenu: UIMenu { UIMenu(children: moreMenuElements()) }

    // MARK: Modes

    /// Shows `newMode` (Split shows the editor alone in a compact width). `focusEditor`: put the
    /// caret in the editor (the keyboard comes up), as when the user taps Edit.
    func setMode(_ newMode: DocumentMode, focusEditor: Bool = false) {
        let previous = mode
        let line = previous.showsEditor && isDocumentOpen ? editor.topSourceLine() : nil
        requestedMode = newMode
        applyMode()
        if mode.showsEditor {
            if focusEditor, isDocumentOpen { editor.becomeFirstResponder() }
        } else if editor.isFirstResponder {
            editor.resignFirstResponder()
            becomeFirstResponder()
        }
        if mode.showsPreview, previous != mode {
            if previewIsStale { render() }
            // The preview opens where the editor was.
            if let line, pageIsLoaded { syncPreview(toLine: line, atBottom: editor.isScrolledToBottom) }
        }
    }

    private func applyMode() {
        guard isViewLoaded else { return }
        panes.mode = mode
        panes.layoutIfNeeded()
        updatePreviewSafeArea() // the preview's pane moved (Split: the right half)
        // The bar follows the pane shown (in Split, the editor, which the preview follows): clear
        // over the top of the text, and drawn once text scrolls under it.
        setContentScrollView(mode == .preview ? webView.scrollView : editor, for: .top)
        updateBarItems()
        if !mode.showsEditor, editor.isFirstResponder {
            editor.resignFirstResponder()
            becomeFirstResponder()
        }
    }

    /// Rotation (and other size changes): the editor keeps the line at its top.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard isDocumentOpen, mode.showsEditor else { return }
        let atTop = editor.isScrolledToTop, line = editor.topSourceLine()
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self, self.mode.showsEditor else { return }
            if atTop { self.editor.scrollToTop() } else { self.editor.scroll(toSourceLine: line) }
        }
    }

    @objc func showEditMode(_ sender: Any?) { setMode(.edit, focusEditor: true) }
    @objc func showSplitMode(_ sender: Any?) { setMode(.split, focusEditor: !mode.showsEditor) }
    @objc func showPreviewMode(_ sender: Any?) { setMode(.preview) }

    // MARK: Find

    /// The editor's Find while it's shown, else the preview's.
    private var findInteraction: UIFindInteraction? {
        mode.showsEditor && isDocumentOpen ? editor.findInteraction : webView.findInteraction
    }

    /// ⌘F (and Find… in the More menu). The editor handles it itself when it has the keyboard.
    override func find(_ sender: Any?) {
        findInteraction?.presentFindNavigator(showingReplace: false)
    }

    /// ⌥⌘F: replacing is in the editor, so the preview switches to it.
    override func findAndReplace(_ sender: Any?) {
        guard isDocumentOpen else { return }
        if !mode.showsEditor { setMode(.edit) }
        editor.findInteraction?.presentFindNavigator(showingReplace: true)
    }

    /// ⌘G and ⇧⌘G.
    override func findNext(_ sender: Any?) { findInteraction?.findNext() }
    override func findPrevious(_ sender: Any?) { findInteraction?.findPrevious() }

    // MARK: Keyboard shortcuts

    /// ⌘S, ⌘1–3 and Find. On iPad the menu bar carries them (AppDelegate.buildMenu, and the
    /// system's Edit ▸ Find); an iPhone with a hardware keyboard has no menu bar, so they're here.
    override var keyCommands: [UIKeyCommand]? {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return super.keyCommands }
        let find = [
            UIKeyCommand(title: L10n.text("Find…"), action: #selector(find(_:)), input: "f", modifierFlags: .command),
            UIKeyCommand(title: L10n.text("Find and Replace…"), action: #selector(findAndReplace(_:)), input: "f", modifierFlags: [.command, .alternate]),
            UIKeyCommand(title: L10n.text("Find Next"), action: #selector(findNext(_:)), input: "g", modifierFlags: .command),
            UIKeyCommand(title: L10n.text("Find Previous"), action: #selector(findPrevious(_:)), input: "g", modifierFlags: [.command, .shift]),
        ]
        return (super.keyCommands ?? []) + Self.documentKeyCommands() + find
    }

    static func documentKeyCommands() -> [UIKeyCommand] {
        let actions: [DocumentMode: Selector] = [.edit: #selector(showEditMode(_:)), .split: #selector(showSplitMode(_:)),
                                                 .preview: #selector(showPreviewMode(_:))]
        let save = UIKeyCommand(title: L10n.text("Save"), action: #selector(saveDocument(_:)), input: "s", modifierFlags: .command)
        return [save] + DocumentMode.allCases.map { mode in
            UIKeyCommand(title: mode.title, action: actions[mode]!, input: mode.keyInput, modifierFlags: .command)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(saveDocument(_:)): return isDocumentOpen
        case #selector(showSplitMode(_:)): return traitCollection.horizontalSizeClass != .compact
        case #selector(showEditMode(_:)), #selector(showPreviewMode(_:)): return true
        case #selector(find(_:)), #selector(findNext(_:)), #selector(findPrevious(_:)): return isViewLoaded
        case #selector(findAndReplace(_:)): return isDocumentOpen
        default: return super.canPerformAction(action, withSender: sender)
        }
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        let modes: [Selector: DocumentMode] = [#selector(showEditMode(_:)): .edit, #selector(showSplitMode(_:)): .split,
                                               #selector(showPreviewMode(_:)): .preview]
        if let shown = modes[command.action] { command.state = shown == mode ? .on : .off }
    }

    // MARK: Saving

    /// ⌘S. Edits are saved automatically anyway (moments after typing, in the background, on
    /// closing); this saves now.
    @objc func saveDocument(_ sender: Any?) {
        guard isDocumentOpen else { return }
        document.save(to: document.fileURL, for: .forOverwriting)
    }

    @objc private func enteredBackground() {
        if isDocumentOpen, document.hasUnsavedChanges { document.autosave(completionHandler: nil) }
    }

    @objc private func documentStateChanged() {
        let state = document.documentState
        if state.contains(.inConflict) {
            // Unsaved edits here are the newest change of all: keep this version, and save it.
            document.resolveConflicts(keepingCurrent: document.hasUnsavedChanges) { [weak self] replaced in
                guard let self else { return }
                if replaced { self.document.revert(toContentsOf: self.document.fileURL) } else { self.document.updateChangeCount(.done) }
            }
        }
        if state.contains(.savingError), !isClosing {
            if !showingSaveError { showSaveError() }
        }
    }

    /// The page's loading state, for the UI tests to wait on. Only in UI-test launches: it isn't
    /// anything VoiceOver should read.
    private func setPageState(_ state: String) {
        guard TestHooks.isUITest else { return }
        webView.accessibilityValue = state
    }

    private func showSaveError() {
        guard presentedViewController == nil else { return }
        showingSaveError = true
        let name = document.fileURL.lastPathComponent
        let alert: UIAlertController
        if document.cannotEncodeText {
            alert = UIAlertController(title: L10n.format("“%@” can’t be saved as %@", name, document.fileFormat.name),
                                      message: L10n.text("It has characters that encoding can’t hold. Save it as Unicode (UTF-8) instead? Nothing is saved until you choose."),
                                      preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L10n.text("Not Now"), style: .cancel) { [weak self] _ in self?.showingSaveError = false })
            alert.addAction(UIAlertAction(title: L10n.text("Save as UTF-8"), style: .default) { [weak self] _ in
                guard let self else { return }
                self.showingSaveError = false
                self.document.convertToUTF8()
                self.saveDocument(nil)
            })
        } else {
            alert = UIAlertController(title: L10n.text("The document couldn’t be saved."),
                                      message: L10n.text("Your changes are kept here, and saving is tried again as you edit."),
                                      preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L10n.text("OK"), style: .default) { [weak self] _ in self?.showingSaveError = false })
        }
        present(alert, animated: true)
    }

    /// The file changed elsewhere (another app, another device) and was read again.
    private func documentReloaded() {
        guard isDocumentOpen else { return }
        let text = document.text
        guard text != editor.text else { return }
        let selection = editor.selectedRange
        let offset = editor.contentOffset
        editor.load(text)
        let length = (text as NSString).length
        let location = min(selection.location, length)
        editor.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
        editor.contentOffset = CGPoint(x: offset.x, y: max(-editor.adjustedContentInset.top,
                                                           min(offset.y, editor.contentSize.height - editor.bounds.height + editor.adjustedContentInset.bottom)))
        render()
    }

    // MARK: UITextViewDelegate

    func textViewDidChangeSelection(_ textView: UITextView) {
        editor.selectionDidChange()
    }

    /// A misspelled word's replacements first, then the usual commands.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let spelling = editor.spellingMenu(for: range) else { return nil }
        return UIMenu(children: [spelling] + suggestedActions)
    }

    func textViewDidChange(_ textView: UITextView) {
        #if DEBUG
        if let marker = TestHooks.opensSecondDocumentMarker, !TestHooks.secondDocumentRequested, editor.text.contains(marker) { // UI tests only
            TestHooks.secondDocumentRequested = true
            NotificationCenter.default.post(name: TestHooks.openSecondDocument, object: nil)
        }
        #endif
        updateChangeState()
        previewIsStale = true
        renderTimer?.invalidate()
        let delay = mode.showsPreview ? Self.previewDelay : Self.hiddenPreviewDelay
        renderTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.render()
        }
    }

    /// Changed, unless the text is back to what the file holds (edits undone): then there's
    /// nothing to save, and the same bytes aren't written again.
    private func updateChangeState() {
        guard isDocumentOpen else { return }
        if document.matchesSavedText(editor.textStorage.string as NSString) {
            if document.hasUnsavedChanges { document.updateChangeCount(.cleared) }
        } else {
            document.updateChangeCount(.done)
        }
    }

    /// Undo and redo (typing's delegate call doesn't always come for them).
    @objc private func undoManagerChanged(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager, manager === editor.undoManager else { return }
        updateChangeState()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === editor, mode == .split, pageIsLoaded, !syncScheduled else { return }
        // At most once a frame or so; the page does the work.
        syncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            guard self.mode == .split else { return }
            self.syncPreview(toLine: self.editor.topSourceLine(), atBottom: self.editor.isScrolledToBottom)
        }
    }

    /// Turns Load Remote Images on or off; the page reloads where it was.
    func setLoadsRemoteImages(_ on: Bool) {
        ReaderSettings.loadsRemoteImages = on
        loadPage()
    }

    // MARK: Rendering

    /// Renders the text in the background, then shows it (and draws any diagrams, then renders again).
    private func render() {
        renderTimer?.invalidate()
        renderTimer = nil
        renderGeneration += 1
        let generation = renderGeneration
        let text = isDocumentOpen ? editor.text ?? "" : document.text
        previewIsStale = false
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
        if outlineItem.isEnabled != !rendered.headings.isEmpty {
            BarLog.note("outline button enabled: \(!rendered.headings.isEmpty)")
            outlineItem.isEnabled = !rendered.headings.isEmpty
        }
        headingsChanged?(rendered.headings)
        if pageIsLoaded { replaceContent() } else { loadPage() }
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
        pageIsLoaded = false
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
        setPageState("loading")
        if pagesLoaded == 0, firstLoadStarted == nil { firstLoadStarted = ProcessInfo.processInfo.systemUptime }
        onNavigationEvent?("load requested")
        webView.load(URLRequest(url: schemeHandler.templateURL))
    }

    /// The new render, in the page already shown (the app's own script world; the page's
    /// JavaScript stays off). Falls back to loading the page if that isn't possible.
    private func replaceContent() {
        guard let rendered else { return }
        let folder = document.fileURL.deletingLastPathComponent()
        let needsFolder = FolderAccess.referencesLocalFiles(document.text) && !FolderAccess.canRead(folder)
        if needsFolder != needsFolderAccess {
            // The folder note comes or goes: load the page again (where the reader was) so
            // what's shown and the state agree.
            return loadPage()
        }
        let body = (needsFolderAccess ? ReaderPage.folderNote(folderName: folder.lastPathComponent) : "")
            + ReaderPage.body(of: rendered)
        schemeHandler.body = body // what a reload shows
        let script = """
        const content = document.getElementById("mdr-content");
        if (!content) return false;
        content.innerHTML = html;
        \(MathSpeech.script)
        return true;
        """
        webView.callAsyncJavaScript(script, arguments: ["html": body], in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            guard (try? result.get()) as? Bool == true else { return self.loadPage() }
            self.previewUpdates += 1
            if self.mode == .split { self.syncPreview(toLine: self.editor.topSourceLine(), atBottom: self.editor.isScrolledToBottom) }
            self.onPageLoaded?()
        }
    }

    /// Scrolls the preview to show source line `line` (fractional: part way through it) at its
    /// top: between the rendered blocks that start at or before the line and after it.
    private func syncPreview(toLine line: Double, atBottom: Bool) {
        guard pageIsLoaded else { return }
        let script = """
        if (atBottom) { window.scrollTo(0, document.documentElement.scrollHeight); return; }
        if (line <= 1) { window.scrollTo(0, 0); return; }
        let before = null, beforeLine = 0, after = null, afterLine = Infinity;
        for (const e of document.querySelectorAll("#mdr-content [data-sourcepos]")) {
          const l = parseInt(e.getAttribute("data-sourcepos"), 10);
          if (l <= line) { if (l >= beforeLine) { before = e; beforeLine = l; } }
          else if (l < afterLine) { after = e; afterLine = l; }
        }
        if (!before) { window.scrollTo(0, 0); return; }
        const top = (e) => e.getBoundingClientRect().top + window.scrollY;
        let y = top(before);
        const next = after ? top(after) : before.getBoundingClientRect().bottom + window.scrollY;
        const span = (after ? afterLine : beforeLine + 1) - beforeLine;
        y += (next - y) * Math.min(1, Math.max(0, (line - beforeLine) / span));
        window.scrollTo(0, Math.max(0, y - 8));
        """
        webView.callAsyncJavaScript(script, arguments: ["line": line, "atBottom": atBottom], in: nil, in: .defaultClient) { _ in }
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
        #if DEBUG
        if TestHooks.caretAtEnd {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
                                               CFNotificationName(TestHooks.focusEditorAtEnd as CFString), nil)
        }
        #endif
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

    /// Shows `heading`: in the editor (the caret goes to its line) when it's shown, else the preview.
    func scroll(to heading: OutlineHeading) {
        cancelRestore() // the reader chose where to be
        if mode.showsEditor, isDocumentOpen {
            scrollEditor(toLine: heading.line)
            if mode == .split { syncPreview(toLine: Double(heading.line), atBottom: false) }
            return
        }
        let selector = heading.anchor.isEmpty ? "[data-sourcepos^=\"\(heading.line):\"]" : "#" + heading.anchor
        let script = "const e = document.querySelector(selector); if (e) e.scrollIntoView({block: 'start'}); return !!e;"
        webView.callAsyncJavaScript(script, arguments: ["selector": selector], in: nil, in: .defaultClient) { _ in }
    }

    private func scrollEditor(toLine line: Int) {
        let ns = editor.textStorage.string as NSString
        var current = 1, location = line <= 1 ? 0 : ns.length
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, range, _, stop in
            if current == line { location = range.location; stop.pointee = true }
            current += 1
        }
        editor.selectedRange = NSRange(location: location, length: 0)
        editor.scroll(toSourceLine: Double(line))
    }

    // MARK: Closing

    private func close() {
        closeDocument { [weak self] closed in
            if closed { self?.dismiss(animated: true) }
        }
    }

    /// Another document is being opened over this one: save and close this one first. False if
    /// it couldn't be saved: it then stays open (and says so), and the other isn't opened.
    func closeForAnotherDocument(_ completion: @escaping (Bool) -> Void) {
        closeDocument(completion)
    }

    /// Saves and closes the document, and calls back with true once it has closed. If saving
    /// fails, the document is still open, editable and autosaving (MarkdownFileDocument.close),
    /// the save-failed alert shows, and it calls back with false.
    private func closeDocument(_ completion: @escaping (Bool) -> Void) {
        renderTimer?.invalidate()
        switch openState {
        case .notStarted:
            // viewDidLoad never ran (e.g. a dropped presentation); nothing was opened.
            isClosing = false
            completion(true)
        case .opening:
            isClosing = true
            pendingCloses.append(completion)
        case .finished:
            if isClosingDocument {
                pendingCloses.append(completion)
                return
            }
            isClosing = true
            finishClosing([completion])
        }
    }

    private func finishClosing(_ completions: [(Bool) -> Void]) {
        // The open failed or the document already closed; UIDocument.close never calls back then.
        guard isDocumentOpen else {
            isClosing = false
            completions.forEach { $0(true) }
            return
        }
        isClosingDocument = true
        pendingCloses.append(contentsOf: completions)
        editor.resignFirstResponder()
        // UIDocument saves any unsaved edits as it closes.
        document.currentText = { [text = editor.text ?? ""] in text }
        // Finished only once the close (and the save it makes) has, so the browser lists the
        // document as it was left.
        document.close { [weak self] success in
            guard let self else { return }
            self.isClosingDocument = false
            let waiting = self.pendingCloses
            self.pendingCloses = []
            if success {
                self.isDocumentOpen = false
                self.isClosing = false
                LastOpenDocument.forget()
                waiting.forEach { $0(true) }
            } else {
                self.closeFailed()
                waiting.forEach { $0(false) }
            }
        }
    }

    /// The close couldn't save: the document is still open (reopened), so the editor's text is its
    /// text again, and the alert says so. Internal for the tests: the unit-test host never finishes a
    /// UIDocument close that fails to save (the UI tests cover the whole path).
    func closeFailed() {
        if isDocumentOpen, let editor { document.currentText = { editor.text ?? "" } }
        showCloseSaveError()
    }

    /// Closing couldn't save the edits: keep the document open, with the choice to try again or
    /// to close and lose the changes that aren't saved.
    ///
    /// Whatever the reader is already showing (the general save-error alert from an autosave that
    /// failed just before, the folder picker, the outline) gives way to this alert, which has the
    /// choice to keep editing. If it can't be shown at all, isClosing is cleared here: it is
    /// otherwise cleared by the alert's answer, and left set it would hide every later save-error
    /// alert, so edits could be lost without a word.
    private func showCloseSaveError(attempt: Int = 0) {
        // Already up (another close failed while it waits): one is enough.
        if let up = closeSaveAlert, presentedViewController === up { return }
        guard viewIfLoaded?.window != nil, attempt < 30 else {
            isClosing = false
            return
        }
        if let presented = presentedViewController {
            if presented.isBeingPresented || presented.isBeingDismissed {
                // Mid-transition: it can't be presented over or dismissed yet. Look again shortly.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.showCloseSaveError(attempt: attempt + 1) }
            } else {
                showingSaveError = false
                presented.dismiss(animated: false) { [weak self] in self?.showCloseSaveError(attempt: attempt + 1) }
            }
            return
        }
        let alert = UIAlertController(title: L10n.text("The document couldn’t be saved."),
                                      message: L10n.text("It stays open, and your changes are still here. Closing it now loses the changes that aren’t saved."),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.text("Keep Editing"), style: .cancel) { [weak self] _ in
            self?.isClosing = false
            TestHooks.savesFail = false // UI tests: saving works again from here
            // Back to typing where it was left (the caret stays where it was).
            if let self, self.mode != .preview { self.editor.becomeFirstResponder() }
        })
        alert.addAction(UIAlertAction(title: L10n.text("Close Without Saving"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            LastOpenDocument.forget()
            // The document is still open: drop its unsaved changes, then close it without a save.
            self.document.updateChangeCount(.done)
            self.document.updateChangeCount(.cleared)
            self.isClosing = false
            self.document.close { _ in self.dismiss(animated: true) }
        })
        alert.addAction(UIAlertAction(title: L10n.text("Try Again"), style: .default) { [weak self] _ in
            self?.isClosing = false
            self?.close()
        })
        closeSaveAlert = alert
        present(alert, animated: true)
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
        setPageState("failed")
        onNavigationEvent?("provisional navigation failed: \((error as NSError).domain) \((error as NSError).code)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        setPageState("failed")
        onNavigationEvent?("navigation failed: \((error as NSError).domain) \((error as NSError).code)")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        onNavigationEvent?("commit")
        lastReportedScrollY = nil // the new document has not said where it is
        scrollInFlightY = nil
        pagesCommitted += 1
        // The new page has the insets of its load; if they changed since, it gets the current ones.
        appliedPreviewInsets = nil
        updatePreviewSafeArea()
        // The restore starts with the page, not when its last image has loaded: it tries again as the
        // page grows (PageHeightWatcher), so it lands as soon as the page is tall enough. Until then
        // the page is kept out of sight if the position is not the top.
        pageRestoresPosition = pendingScrollY != nil
        if let y = pendingScrollY {
            pendingScrollY = nil
            beginRestore(to: y)
            if y > 2 { hidePageForRestore() }
        }
        if firstLoadCommit == nil, let started = firstLoadStarted { firstLoadCommit = ProcessInfo.processInfo.systemUptime - started }
        onPageCommitted?()
    }

    /// The page being loaded opens at a saved position (a restore), not where the editor is.
    private var pageRestoresPosition = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onNavigationEvent?("finish")
        setPageState("loaded")
        pageIsLoaded = true
        if restoreTarget != nil {
            // The page has loaded everything: one more try, and if it is still short the page is shown as it is.
            restoreFinishedLoading = true
            restoreStep(token: restoreToken)
        } else if !pageRestoresPosition, mode == .split, isDocumentOpen {
            syncPreview(toLine: editor.topSourceLine(), atBottom: editor.isScrolledToBottom)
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
