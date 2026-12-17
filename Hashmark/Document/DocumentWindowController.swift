import AppKit
import HashmarkCore
import UniformTypeIdentifiers

enum ViewMode: Int, CaseIterable {
    case editor = 0, split = 1, preview = 2, live = 3

    var title: String {
        switch self {
        case .editor: return L10n.text("Editor")
        case .split: return L10n.text("Split")
        case .preview: return L10n.text("Preview")
        case .live: return L10n.text("Live")
        }
    }

    var symbol: String {
        switch self {
        case .editor: return "doc.plaintext"
        case .split: return "rectangle.split.2x1"
        case .preview: return "eye"
        case .live: return "text.cursor"
        }
    }

    var showsEditor: Bool { self != .preview }
    var showsPreview: Bool { self == .split || self == .preview }

    static var stored: ViewMode {
        get { ViewMode(rawValue: UserDefaults.standard.integer(forKey: "ViewMode")) ?? .split }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "ViewMode") }
    }
}

extension Notification.Name {
    static let remoteImagesSettingChanged = Notification.Name("MDRRemoteImagesSettingChanged")
    static let vimSettingChanged = Notification.Name("MDRVimSettingChanged")
    static let editorSettingsChanged = Notification.Name("MDREditorSettingsChanged")
    static let previewThemeChanged = Notification.Name("MDRPreviewThemeChanged")
    static let renderSettingsChanged = Notification.Name("MDRRenderSettingsChanged")
}

enum AppSettings {
    static var allowRemoteImages: Bool {
        get { UserDefaults.standard.bool(forKey: "AllowRemoteImages") }
        set {
            UserDefaults.standard.set(newValue, forKey: "AllowRemoteImages")
            NotificationCenter.default.post(name: .remoteImagesSettingChanged, object: nil)
        }
    }

    static var vimMode: Bool {
        get { UserDefaults.standard.bool(forKey: "VimMode") }
        set {
            UserDefaults.standard.set(newValue, forKey: "VimMode")
            NotificationCenter.default.post(name: .vimSettingChanged, object: nil)
        }
    }

    static var focusMode: Bool {
        get { UserDefaults.standard.bool(forKey: "FocusMode") }
        set {
            UserDefaults.standard.set(newValue, forKey: "FocusMode")
            NotificationCenter.default.post(name: .editorSettingsChanged, object: nil)
        }
    }

    static var typewriterMode: Bool {
        get { UserDefaults.standard.bool(forKey: "TypewriterMode") }
        set {
            UserDefaults.standard.set(newValue, forKey: "TypewriterMode")
            NotificationCenter.default.post(name: .editorSettingsChanged, object: nil)
        }
    }

    static var showSidebar: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowSidebar") }
        set { UserDefaults.standard.set(newValue, forKey: "ShowSidebar") }
    }

    /// Show Front Matter lives in the app group so the Quick Look extension follows it. Test runs
    /// keep it in their isolated `UserDefaults.standard` (TestDefaults) and never touch the group.
    private static let frontMatterStore = TestDefaults.isActive ? SharedSettings(defaults: .standard) : SharedSettings.shared

    /// Carries a setting saved before the app group existed (the app's own domain) over, once.
    private static let frontMatterMigrated: Void = {
        if !frontMatterStore.showFrontMatter, UserDefaults.standard.bool(forKey: "ShowFrontMatter") {
            frontMatterStore.showFrontMatter = true
        }
    }()

    static var showFrontMatter: Bool {
        get { _ = frontMatterMigrated; return frontMatterStore.showFrontMatter }
        set {
            frontMatterStore.showFrontMatter = newValue
            UserDefaults.standard.set(newValue, forKey: "ShowFrontMatter")
            NotificationCenter.default.post(name: .renderSettingsChanged, object: nil)
        }
    }

    static var previewThemeID: String {
        get { UserDefaults.standard.string(forKey: "PreviewTheme") ?? PreviewThemes.defaultID }
        set {
            UserDefaults.standard.set(newValue, forKey: "PreviewTheme")
            NotificationCenter.default.post(name: .previewThemeChanged, object: nil)
        }
    }

    static var fontSize: CGFloat {
        get {
            let value = UserDefaults.standard.double(forKey: "EditorFontSize")
            return value >= 8 ? CGFloat(value) : 14
        }
        set { UserDefaults.standard.set(Double(min(max(newValue, 9), 36)), forKey: "EditorFontSize") }
    }
}

final class DocumentWindowController: NSWindowController, NSWindowDelegate, NSTextViewDelegate,
                                      NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation,
                                      MarkdownTextViewHost {
    /// Created right after the window first appears (or when first needed), so a
    /// document's text is on screen without waiting for WebKit.
    private(set) lazy var preview: PreviewController = makePreview()
    private(set) var isPreviewLoaded = false
    private let previewHost = PreviewFindHost()
    /// Find in the preview: AppKit's find bar above the web view, searching the rendered page.
    private var previewFinder: NSTextFinder?
    let textView: MarkdownTextView
    let sidebar = SidebarViewController()
    private let editorScrollView: NSScrollView
    private let rootSplit = NSSplitViewController()
    private let splitViewController = NSSplitViewController()
    /// Added when the sidebar is first shown, or right after the window first appears.
    private var sidebarItem: NSSplitViewItem?
    private var editorItem: NSSplitViewItem!
    private var previewItem: NSSplitViewItem!
    private let highlighter: MarkdownHighlighter
    #if HASHMARK_AUDIT
    var highlighterForAudit: MarkdownHighlighter { highlighter }
    var wordCountTextForAudit: String { wordCountLabel.stringValue }
    var wordCountToolTipForAudit: String? { wordCountLabel.toolTip }
    #endif

    private var renderGeneration = 0
    private var renderWorkItem: DispatchWorkItem?
    private var renderInFlight = false
    private var renderQueued = false
    /// Whether the whole current document has been rendered at least once.
    private(set) var hasShownRender = false
    private var statisticsWorkItem: DispatchWorkItem?
    private var statisticsGeneration = 0
    private var isApplyingDocumentText = false
    private var isSyncingScroll = false
    private var lastRenderHadPendingDiagrams = false
    private(set) var lastRendered: RenderedMarkdown?
    /// The last whole-document render and what it was rendered from: export reuses it when
    /// the text hasn't changed since, instead of rendering a large document again.
    private var lastFullRender: (textGeneration: Int, options: RenderOptions, rendered: RenderedMarkdown)?
    private weak var modeControl: NSSegmentedControl?

    private let statusBar = NSView()
    private let wordCountLabel = NSTextField(labelWithString: "")
    private let savedLabel = NSTextField(labelWithString: "")
    /// In the sandbox, when only the file was granted and the document needs its folder.
    private lazy var folderAccessButton: NSButton = {
        let button = NSButton(title: L10n.text("Allow Folder Access…"), target: self, action: #selector(allowFolderAccess(_:)))
        button.bezelStyle = .recessed
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.toolTip = L10n.text("Images beside this document, the Files sidebar and pasted images need access to its folder.")
        button.setAccessibilityIdentifier("folderAccess")
        button.isHidden = true
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()
    private var showsImportTip = false
    private lazy var importTipLabel: NSTextField = {
        let label = NSTextField(labelWithString: L10n.text("Drop a PDF or Word file here to import it as Markdown"))
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityIdentifier("importTip")
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }()

    /// In a window with no file and no text yet: a quiet link to hashmarkmd.com/cli, closed for good.
    private lazy var terminalTip: NSStackView = {
        let title = L10n.text("Live in the terminal? Set up the hashmark command.")
        let link = NSButton(title: title, target: self, action: #selector(openTerminalTip(_:)))
        link.isBordered = false
        link.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        link.toolTip = CLIInstaller.isEmbedded ? nil : TerminalTip.url.absoluteString // or it installs this copy's
        link.setAccessibilityIdentifier("terminalTip")
        link.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill",
                                            accessibilityDescription: L10n.text("Hide this tip")) ?? NSImage(),
                             target: self, action: #selector(closeTerminalTip(_:)))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.symbolConfiguration = .init(pointSize: NSFont.smallSystemFontSize, weight: .regular)
        close.toolTip = L10n.text("Hide this tip")
        close.setAccessibilityIdentifier("terminalTipClose")
        let stack = NSStackView(views: [link, importTipLabel, close])
        stack.spacing = 4
        stack.isHidden = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()
    private let vimModeLabel = NSTextField(labelWithString: "")
    private let vimPositionLabel = NSTextField(labelWithString: "")
    private(set) var statistics = DocumentStatistics(words: 0, characters: 0, readingMinutes: 0)
    private var pendingMediaSave: (() -> Void)?
    private(set) lazy var liveReload = LiveReloadController(controller: self)
    /// Source lines to highlight in the preview once the next render is shown.
    private var pendingFlash: ClosedRange<Int>?
    private var pendingLineShift: (after: Int, delta: Int)?
    /// While a reload's render is on its way, the preview still shows the old text:
    /// syncing it to the editor's (new) line numbers would scroll it to the wrong place.
    private var reloadRenderPending = false

    private(set) var viewMode: ViewMode = ViewMode.stored
    private static var offeredDefaultApp = false

    var markdownDocument: MarkdownDocument? { document as? MarkdownDocument }

    init() {
        let font = NSFont.monospacedSystemFont(ofSize: AppSettings.fontSize, weight: .regular)
        highlighter = MarkdownHighlighter(font: font)
        (editorScrollView, textView) = MarkdownTextView.makeScrollable(font: font)
        OpenTrace.mark("text view created")

        OpenTrace.mark("preview created")
        let window = DocumentWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 480, height: 320)
        window.tabbingMode = .preferred
        window.titlebarSeparatorStyle = .automatic
        window.setFrameAutosaveName("MarkdownDocumentWindow")
        super.init(window: window)
        shouldCascadeWindows = true

        textView.textStorage?.delegate = highlighter
        highlighter.willStyleSlice = { [weak self] slice in self?.editorAnchor(above: slice) }
        highlighter.didStyleSlice = { [weak self] anchor in self?.restoreEditorAnchor(anchor) }
        textView.delegate = self
        textView.host = self

        // Editor | Preview
        let editorVC = NSViewController()
        editorVC.view = editorScrollView
        let previewVC = NSViewController()
        previewVC.view = previewHost
        editorItem = NSSplitViewItem(viewController: editorVC)
        previewItem = NSSplitViewItem(viewController: previewVC)
        editorItem.canCollapse = true
        previewItem.canCollapse = true
        editorItem.minimumThickness = 200
        previewItem.minimumThickness = 200
        splitViewController.splitView.isVertical = true
        splitViewController.splitView.dividerStyle = .thin
        splitViewController.splitView.autosaveName = "MarkdownEditorSplit"
        splitViewController.addSplitViewItem(editorItem)
        splitViewController.addSplitViewItem(previewItem)

        // Sidebar | (Editor | Preview) + status bar
        let mainVC = NSViewController()
        mainVC.view = makeMainContainer()
        mainVC.addChild(splitViewController)
        let mainItem = NSSplitViewItem(viewController: mainVC)
        rootSplit.addSplitViewItem(mainItem)
        if AppSettings.showSidebar { ensureSidebarItem() }
        rootSplit.splitView.autosaveName = "MarkdownSidebarSplit"

        OpenTrace.mark("splits built")
        let frame = window.frame
        window.contentViewController = rootSplit
        // Loading the split view restores its saved layout, and with none saved yet AppKit
        // restores what it saved a moment ago, before layout: the sidebar as hidden. Whether the
        // sidebar shows is the Show Sidebar setting's to decide; the saved layout keeps its width.
        sidebarItem?.isCollapsed = !AppSettings.showSidebar
        OpenTrace.mark("content set")
        window.setFrame(frame, display: false)
        // The pseudo-locale doubles every catalog string. A restored narrow frame would clip the
        // status line, so that launch uses a known-wide window instead of the saved frame.
        if ProcessInfo.processInfo.environment["HASHMARK_PSEUDO_LOCALE"] == "1" {
            window.setFrame(NSRect(x: 80, y: 80, width: 1280, height: 800), display: false)
        } else if !window.setFrameUsingName("MarkdownDocumentWindow") {
            window.center()
        }
        window.delegate = self

        // The real toolbar from the start: swapping in its controls after the first frame saved
        // ~50 ms but made them pop in visibly (docs/perf-audit.md).
        let toolbar = NSToolbar(identifier: "MarkdownDocumentToolbar2")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        OpenTrace.mark("toolbar")

        sidebar.onSelectHeading = { [weak self] heading in self?.reveal(line: heading.line, focusEditor: false) }
        sidebar.onMoveSection = { [weak self] heading, target in self?.moveSection(heading, before: target) }
        sidebar.onOpenFile = Self.open
        sidebar.onOpenHit = { url, line in
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
                if let error { NSApp.presentError(error); return }
                (document as? MarkdownDocument)?.mainController?.reveal(line: line)
            }
        }

        editorScrollView.contentView.postsBoundsChangedNotifications = true
        editorScrollView.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(updateTerminalTip), name: ImportTip.retired, object: nil)
        center.addObserver(self, selector: #selector(editorDidScroll(_:)), name: NSView.boundsDidChangeNotification,
                           object: editorScrollView.contentView)
        center.addObserver(self, selector: #selector(editorFrameChanged(_:)), name: NSView.frameDidChangeNotification,
                           object: editorScrollView)
        center.addObserver(self, selector: #selector(remoteImagesSettingChanged(_:)), name: .remoteImagesSettingChanged, object: nil)
        center.addObserver(self, selector: #selector(vimSettingChanged(_:)), name: .vimSettingChanged, object: nil)
        center.addObserver(self, selector: #selector(editorSettingsChanged(_:)), name: .editorSettingsChanged, object: nil)
        center.addObserver(self, selector: #selector(previewThemeChanged(_:)), name: .previewThemeChanged, object: nil)
        center.addObserver(self, selector: #selector(diagramsRendered(_:)), name: .diagramsRendered, object: nil)
        center.addObserver(self, selector: #selector(renderSettingsChanged(_:)), name: .renderSettingsChanged, object: nil)
        textView.vimState.onStateChange = { [weak self] in self?.updateStatusBar() }
        applyVimSetting()
        applyEditorSettings()
        OpenTrace.mark("settings applied")

        apply(viewMode, focus: false)
        OpenTrace.mark("mode applied")
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func makePreview() -> PreviewController {
        let preview = PreviewPool.take(directory: documentDirectoryURL)
        isPreviewLoaded = true
        preview.onToggleTask = { [weak self] line, checked in self?.setTask(line: line, checked: checked) }
        // The preview's first content counts as shown once it's in a window on screen.
        preview.onFirstContent = { [weak self] in
            guard let self else { return }
            self.previewContentInserted = true
            if self.windowShown { OpenTrace.mark("preview content shown") }
            if let setup = self.setupAfterPreviewContent {
                self.setupAfterPreviewContent = nil
                DispatchQueue.main.async(execute: setup)
            }
            // Well after the preview the timing tests measure; the work itself is off the main thread.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.markdownDocument?.publishActivity()
            }
            DispatchQueue.main.async { [weak self] in self?.updateFolderAccess() }
        }
        preview.onOpenDocument = Self.open
        preview.onTableMessage = { [weak self] message in self?.handleTable(message) }
        (preview.webView as? PreviewWebView)?.onDrop = { [weak self] board in
            guard let self else { return false }
            return self.handleImportDrop(board, preview: true) { files in
                if self.viewMode == .preview {
                    self.textView.setSelectedRange(NSRange(location: (self.textView.string as NSString).length, length: 0))
                }
                self.textView.insertFiles(files)
            }
        }
        preview.documentDirectory = documentDirectoryURL
        if isPreviewLoaded { preview.webView.pageZoom = AppSettings.fontSize / 14 }
        let webView = preview.webView
        previewHost.content = webView
        OpenTrace.mark("preview attached")
        return preview
    }

    private static func open(_ url: URL) {
        SandboxAccess.begin(url)
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    override var document: AnyObject? {
        didSet {
            guard markdownDocument != nil else { return }
            documentLocationChanged()
            documentTextWasReplaced()
        }
    }

    /// Typing/toggle undo actions go to the document's undo manager, which is
    /// what drives the edited state, autosave and Undo/Redo.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        markdownDocument?.undoManager
    }

    func windowDidBecomeKey(_ notification: Notification) {
        documentLocationChanged()
    }

    func windowWillClose(_ notification: Notification) {
        importProgress?.cancel()
        // The preview's finder doesn't retain its client, and AppKit's find indicator updates it
        // on a delayed timer: detach the client before it goes, or that timer can message a
        // freed object (a crash seen in CI: -[NSTextFinder client] from
        // -[NSTextFinderIndicatorManager _delayedUpdate], after a window with a find closed).
        previewFinder?.cancelFindIndicator()
        previewFinder?.setValue(nil, forKey: "client")
        liveReload.stop()
        if let sidebarItem { AppSettings.showSidebar = !sidebarItem.isCollapsed }
    }

    override func synchronizeWindowTitleWithDocumentName() {
        super.synchronizeWindowTitleWithDocumentName()
        // Saving / renaming / moving changes where relative images resolve from.
        documentLocationChanged()
    }

    override func setDocumentEdited(_ dirtyFlag: Bool) {
        super.setDocumentEdited(dirtyFlag)
        updateSavedLabel(edited: dirtyFlag)
    }

    var documentDirectoryURL: URL? { markdownDocument?.fileURL?.deletingLastPathComponent() }

    // MARK: The file on disk

    /// The file was deleted while open: keep the text, say so in the status bar (no sheet), and
    /// count the document as edited, so closing asks to save. Saving recreates the file.
    func fileWasDeleted() {
        guard let document = markdownDocument, !document.isDeletedFromDisk else { return }
        document.isDeletedFromDisk = true
        document.updateChangeCount(.changeDone)
        deletedStateChanged()
    }

    /// The file is back at its path (recreated by another app): it's an ordinary change again.
    func fileCameBack(with disk: String) {
        guard let document = markdownDocument, document.isDeletedFromDisk else { return }
        document.isDeletedFromDisk = false
        if disk == textView.string || liveReload.diskText == textView.string { document.updateChangeCount(.changeCleared) }
        deletedStateChanged()
    }

    func fileWasMoved(to url: URL) {
        markdownDocument?.fileURL = url
        synchronizeWindowTitleWithDocumentName()
    }

    func deletedStateChanged() {
        updateSavedLabel(edited: markdownDocument?.isDocumentEdited ?? false)
    }

    private func documentLocationChanged() {
        if isPreviewLoaded { preview.documentDirectory = documentDirectoryURL }
        updateFolderAccess()
        updateTerminalTip()
        liveReload.watch(markdownDocument?.fileURL)
        sidebar.setDocumentURL(markdownDocument?.fileURL)
        if highlighter.live != nil, highlighter.live?.documentDirectory != documentDirectoryURL {
            highlighter.live?.documentDirectory = documentDirectoryURL
            highlighter.highlightAll(textView.textStorage!)
        }
        updateSavedLabel(edited: markdownDocument?.isDocumentEdited ?? false)
    }

    // MARK: Text <-> document

    /// The document's text changed underneath us (open, revert, programmatic).
    func documentTextWasReplaced() {
        if let markdownDocument, markdownDocument.fileURL != nil { liveReload.documentWasRead(markdownDocument.text) }
        guard let markdownDocument, textView.string != markdownDocument.text else {
            scheduleRender(immediately: true)
            updateStatistics(immediately: true)
            return
        }
        isApplyingDocumentText = true
        OpenTrace.mark("set text")
        // Highlight once, below, rather than also on the edit that inserts the text.
        highlighter.suspended = true
        highlighter.onFullyHighlighted = { OpenTrace.mark("editor fully highlighted") }
        if let storage = markdownDocument.takeEarlyTextStorage(), let layoutManager = textView.layoutManager,
           storage.length == (markdownDocument.text as NSString).length {
            // A large document's text, already in a storage built in the background.
            let base = textView.typingAttributes
            let full = NSRange(location: 0, length: storage.length)
            if storage.length > 0, !(storage.attributes(at: 0, effectiveRange: nil) as NSDictionary).isEqual(to: base) {
                storage.setAttributes(base, range: full)
            }
            textView.textStorage?.delegate = nil
            layoutManager.replaceTextStorage(storage)
            storage.delegate = highlighter
        } else {
            textView.string = markdownDocument.text
        }
        highlighter.suspended = false
        OpenTrace.mark("text set")
        highlighter.highlightAll(textView.textStorage!, indexes: markdownDocument.takeEarlyIndexes())
        OpenTrace.mark("highlighted")
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        OpenTrace.mark("selection set")
        textView.undoManager?.removeAllActions(withTarget: textView.textStorage!)
        isApplyingDocumentText = false
        OpenTrace.mark("undo cleared")
        scheduleRender(immediately: true)
        OpenTrace.mark("render scheduled")
        updateStatistics(immediately: true)
        textView.updateFocusDimming()
        OpenTrace.mark("focus dimming")
        // Also in editor-only mode, where the preview never draws: Allow Folder Access… shows
        // as soon as the text points at local files. After the open, not on its path.
        DispatchQueue.main.async { [weak self] in self?.updateFolderAccess() }
        updateTerminalTip()
    }

    func commitEditing() {
        markdownDocument?.editorDidChangeText(textView.string)
    }

    func textDidChange(_ notification: Notification) {
        guard !isApplyingDocumentText else { return }
        dismissPasteNote()
        markdownDocument?.editorDidChangeText(textView.string)
        if terminalTipInstalled, !terminalTip.isHidden { updateTerminalTip() }
        scheduleRender(immediately: false)
        updateStatistics(immediately: false)
        textView.updateFocusDimming()
        if textView.typewriterMode {
            DispatchQueue.main.async { [weak self] in self?.textView.scrollCaretToCenter() }
        }
    }

    // MARK: Rendering

    private var renderOptions: RenderOptions { Self.previewRenderOptions }

    /// How the preview renders: math past the first 1,000 expressions is rendered by the
    /// preview as it nears the screen (a 10 MB document has ~17,000, ~7 s of rendering).
    static var previewRenderOptions: RenderOptions {
        #if HASHMARK_AUDIT
        if ProcessInfo.processInfo.environment["HASHMARK_AUDIT_EAGER_MATH"] == "all" {
            return RenderOptions(showFrontMatter: AppSettings.showFrontMatter, eagerMathLimit: nil)
        }
        #endif
        return RenderOptions(showFrontMatter: AppSettings.showFrontMatter, eagerMathLimit: 1_000)
    }

    private func scheduleRender(immediately: Bool) {
        renderWorkItem?.cancel()
        renderGeneration += 1
        if immediately {
            // Opening a document: start rendering right now, while the window is still being built.
            startRender()
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.startRender() }
        renderWorkItem = item
        // Small documents render on every keystroke; larger ones wait for a pause in typing.
        let length = textView.string.utf16.count
        let delay: Double = length < 20_000 ? 0 : (length < 1_000_000 ? 0.15 : 0.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// At most one render runs at a time: edits made while one is running are rendered
    /// together once it finishes, so typing in a huge document never stacks up renders.
    private func startRender() {
        guard !renderInFlight else {
            renderQueued = true
            return
        }
        renderInFlight = true
        let generation = renderGeneration
        let textGeneration = highlighter.textGeneration
        let options = renderOptions
        guard !hasShownRender else {
            MarkdownRenderer.renderInBackground(textView.string, options: options, fileURL: markdownDocument?.fileURL) { [weak self] rendered in
                DispatchQueue.main.async { self?.wholeRenderFinished(rendered, generation: generation, textGeneration: textGeneration, options: options) }
            }
            return
        }
        // The window's first render comes in stages (first screen, the opening of a very large
        // document, the whole document): the one started when the file was read, if it's of
        // this text, otherwise one started now. Nothing is scanned or rendered here.
        let early = markdownDocument?.takeEarlyRender()
        let staged = early.flatMap { $0.options == options ? $0 : nil } ?? StagedRender(source: textView.string, options: options)
        stagedRender = staged
        deliveredStageLevel = -1
        staged.observe { [weak self] stage in self?.receive(stage, from: staged, generation: generation, textGeneration: textGeneration) }
    }

    /// The window's first render, in stages (see `startRender`).
    private var stagedRender: StagedRender?
    private var deliveredStageLevel = -1
    /// Parts of the first render (first screen, opening) ready to show, by stage level.
    private var readyParts: [Int: RenderedMarkdown] = [:]
    private var shownPartLevel = -1
    private var partPushInFlight = false

    private func receive(_ stage: StagedRender.Stage, from staged: StagedRender, generation: Int, textGeneration: Int) {
        guard staged === stagedRender, stage.level > deliveredStageLevel else { return }
        if stage.isWhole {
            deliveredStageLevel = stage.level
            stagedRender = nil
            readyParts = [:]
            return wholeRenderFinished(stage.rendered, generation: generation, textGeneration: textGeneration, options: staged.options)
        }
        guard generation == renderGeneration, !hasShownRender else { return }
        OpenTrace.mark(stage.level == 0 ? "first screen rendered" : "opening rendered")
        readyParts[stage.level] = stage.rendered
        advancePreview()
    }

    /// Until the whole document is shown: puts the smallest ready part in the preview first (the
    /// first screen, quick for WebKit to lay out), then, once it's in, the furthest one.
    private func advancePreview() {
        guard !hasShownRender, isPreviewLoaded, !partPushInFlight else { return }
        let candidates = readyParts.keys.filter { $0 > shownPartLevel }
        guard let level = shownPartLevel < 0 ? candidates.min() : candidates.max(), let rendered = readyParts[level] else { return }
        shownPartLevel = level
        partPushInFlight = true
        show(rendered, partial: true) { [weak self] in
            self?.partPushInFlight = false
            self?.advancePreview()
        }
    }

    private func wholeRenderFinished(_ rendered: RenderedMarkdown, generation: Int, textGeneration: Int, options: RenderOptions) {
        renderInFlight = false
        lastFullRender = (textGeneration, options, rendered)
        if generation == renderGeneration { show(rendered) }
        if renderQueued {
            renderQueued = false
            startRender()
        }
    }

    private func show(_ rendered: RenderedMarkdown, partial: Bool = false, onShown: (() -> Void)? = nil) {
        OpenTrace.mark(partial ? "opening render done" : "render done")
        if !partial { hasShownRender = true }
        lastRendered = rendered
        // Before the window's first frame the preview doesn't exist yet (WebKit starts after
        // it); finishSetupAfterFirstFrame() hands it the latest render.
        guard isPreviewLoaded else {
            sidebar.update(headings: rendered.headings)
            if !partial { pendingFullRender = rendered }
            return
        }
        if !partial { pendingFullRender = nil } // superseded
        previewFinder?.noteClientStringWillChange() // matches found in the old page are stale
        if partial {
            // Only a stand-in until the whole document is ready: no diagrams, no reload state,
            // and a note at its end so a short page doesn't look like the whole document.
            preview.setHTML(rendered.html + Self.openingNote, shown: onShown)
            sidebar.update(headings: rendered.headings)
            return
        }
        let wasReload = reloadRenderPending
        preview.setHTML(rendered.html, flash: pendingFlash, lineShift: pendingLineShift) { [weak self] in
            onShown?()
            if OpenTrace.enabled {
                OpenTrace.mark("full preview shown")
                OpenTrace.reportLongestStall()
            }
            guard let self, wasReload else { return }
            self.reloadRenderPending = false
            if self.viewMode == .split { self.syncPreviewScroll() }
        }
        pendingFlash = nil
        pendingLineShift = nil
        sidebar.update(headings: rendered.headings)
        sidebar.highlightHeading(containingLine: currentLine)
        lastRenderHadPendingDiagrams = !rendered.pendingDiagrams.isEmpty
        if lastRenderHadPendingDiagrams {
            // Drawing diagrams needs a hidden web view (~50 ms to create): not before the
            // window's first frame.
            if windowShown {
                MermaidRenderer.shared.render(rendered.pendingDiagrams)
            } else {
                diagramsAfterFirstFrame = rendered.pendingDiagrams
            }
        }
    }

    @objc private func renderSettingsChanged(_ note: Notification) { scheduleRender(immediately: true) }

    @objc func toggleFrontMatter(_ sender: Any?) { AppSettings.showFrontMatter.toggle() }

    @objc private func diagramsRendered(_ note: Notification) {
        guard lastRenderHadPendingDiagrams, let rendered = lastRendered else { return }
        // Put each finished diagram in place of its placeholder; re-rendering the whole
        // document for it cost a 10 MB document ~20 s of WebKit work and could move the page.
        guard isPreviewLoaded else { return scheduleRender(immediately: true) }
        var stillPending = false
        var items: [(key: String, html: String)] = []
        for source in rendered.pendingDiagrams {
            if let markup = HTMLSanitizer.diagramMarkup(for: source) {
                items.append((HTMLSanitizer.diagramKey(source), markup))
            } else {
                stillPending = true
            }
        }
        preview.replaceDiagrams(items)
        if !stillPending { lastRenderHadPendingDiagrams = false }
        lastRendered?.pendingDiagrams = rendered.pendingDiagrams.filter { HTMLSanitizer.diagramMarkup(for: $0) == nil }
    }

    /// Renders the current text (and any diagrams) and calls `completion` once the preview
    /// shows it: used before printing and exporting. The rendering runs in the background,
    /// so a very large document doesn't freeze the window while it's prepared.
    func flushRender(_ completion: @escaping () -> Void) {
        renderWorkItem?.cancel()
        renderGeneration += 1
        let generation = renderGeneration
        let options = renderOptions
        let source = textView.string
        let textGeneration = highlighter.textGeneration
        _ = preview
        let finish: (RenderedMarkdown) -> Void = { [weak self] rendered in
            guard let self else { return }
            self.lastFullRender = (textGeneration, options, rendered)
            if generation == self.renderGeneration { self.renderGeneration += 1 }
            self.show(rendered, onShown: completion)
        }
        MarkdownRenderer.renderInBackground(source, options: options) { [weak self] rendered in
            DispatchQueue.main.async {
                guard self != nil else { return } // the window closed meanwhile
                guard !rendered.pendingDiagrams.isEmpty else { return finish(rendered) }
                MermaidRenderer.shared.render(rendered.pendingDiagrams) {
                    MarkdownRenderer.renderInBackground(source, options: options) { rendered in
                        DispatchQueue.main.async { finish(rendered) }
                    }
                }
            }
        }
    }

    // MARK: External changes (live reload)

    /// Runs an edit made on behalf of another app's change (not a user edit).
    func applyingExternalChange(_ body: () -> Void) {
        isApplyingDocumentText = true
        body()
        isApplyingDocumentText = false
    }

    /// The editor now shows the file's new contents: refresh everything that depends on the text.
    func externalChangeApplied(flashLines: ClosedRange<Int>?, lineShift: (after: Int, delta: Int)) {
        pendingFlash = flashLines
        pendingLineShift = lineShift
        reloadRenderPending = true
        scheduleRender(immediately: true)
        updateStatistics(immediately: true)
        textView.updateFocusDimming()
        updateStatusBar()
    }

    /// The first character at the top of the editor, and how far its line is scrolled past.
    func topVisibleAnchor() -> (character: Int, offset: CGFloat)? {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer,
              layoutManager.numberOfGlyphs > 0 else { return nil }
        let top = editorScrollView.contentView.bounds.minY - textView.textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 1, y: max(0, top)), in: container)
        let character = layoutManager.characterIndexForGlyph(at: glyph)
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (character, top - lineRect.minY)
    }

    /// Scrolls so the anchored text is back at the top (after text above it changed).
    func restoreTopVisibleAnchor(_ anchor: (character: Int, offset: CGFloat), map: (Int) -> Int) {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let length = (textView.string as NSString).length
        let character = min(map(anchor.character), max(0, length - 1))
        guard length > 0 else { return }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: min(length, character + 1)))
        let glyph = layoutManager.glyphIndexForCharacter(at: character)
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        _ = container
        let clip = editorScrollView.contentView
        let y = lineRect.minY + anchor.offset + textView.textContainerOrigin.y
        // The top of the document is at a negative offset (under the toolbar, and the find bar
        // when it's open): clamping to 0 scrolled the first lines out of sight on every reload.
        var proposed = clip.bounds
        proposed.origin.y = y
        let target = clip.constrainBoundsRect(proposed).origin
        isSyncingScroll = true
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target.y))
        editorScrollView.reflectScrolledClipView(clip)
        isSyncingScroll = false
    }

    // MARK: Task lists

    func setTask(line: Int, checked: Bool) {
        guard let edit = TaskListEditor.edit(toSetTaskOnLine: line, checked: checked, in: textView.string),
              textView.isEditable else {
            scheduleRender(immediately: true) // Revert the checkbox to the source's state.
            return
        }
        let selection = textView.selectedRanges
        textView.breakUndoCoalescing()
        textView.replace(edit.range, with: edit.replacement, actionName: checked ? "Check Task" : "Uncheck Task")
        textView.breakUndoCoalescing()
        textView.selectedRanges = selection
    }

    /// Edits from table cells in the preview.
    func handleTable(_ message: PreviewController.TableMessage) -> Any? {
        let text = textView.string
        let edit: (range: NSRange, replacement: String)?
        switch message {
        case .cellSource(let line, let row, let column):
            return TableEditor.cellSource(line: line, row: row, column: column, in: text)
        case .setCell(let line, let row, let column, let value):
            edit = TableEditor.setCell(line: line, row: row, column: column, to: value, in: text)
        case .addRow(let line):
            edit = TableEditor.addRow(line: line, in: text)
        }
        guard let edit, textView.isEditable else { return false }
        let selection = textView.selectedRanges
        textView.breakUndoCoalescing()
        textView.replace(edit.range, with: edit.replacement, actionName: L10n.text("Edit Table"))
        textView.breakUndoCoalescing()
        textView.selectedRanges = selection.map { NSValue(range: NSRange(location: min($0.rangeValue.location, (textView.string as NSString).length), length: 0)) }
        return true
    }

    func toggleTask(line: Int, checked: Bool) {
        setTask(line: line, checked: checked)
    }

    // MARK: Outline navigation

    private var currentLine: Int {
        let ns = textView.string as NSString
        return highlighter.lineNumber(at: min(textView.selectedRange().location, ns.length), in: ns)
    }

    /// Moves the caret to the start of `line` and scrolls editor and preview there.
    func reveal(line: Int, focusEditor: Bool = true) {
        let ns = textView.string as NSString
        let starts = SectionMover.lineStarts(ns)
        let location = line >= 1 && line - 1 < starts.count ? min(starts[line - 1], ns.length) : ns.length
        if viewMode.showsEditor {
            textView.setSelectedRange(NSRange(location: location, length: 0))
            scrollEditor(toCharacter: location)
            if focusEditor || viewMode != .split { window?.makeFirstResponder(textView) }
        }
        if viewMode.showsPreview {
            isSyncingScroll = true
            preview.scrollToSourceLine(Double(line))
            DispatchQueue.main.async { [weak self] in self?.isSyncingScroll = false }
        }
    }

    private func scrollEditor(toCharacter location: Int) {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: min(location + 1, (textView.string as NSString).length)))
        if textView.typewriterMode { return textView.scrollCaretToCenter() }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: location, length: 0), actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.y += textView.textContainerOrigin.y - 12
        let clip = editorScrollView.contentView
        let maxY = max(0, textView.bounds.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, rect.minY), maxY)))
        editorScrollView.reflectScrolledClipView(clip)
    }

    func moveSection(_ heading: OutlineHeading, before target: OutlineHeading?) {
        let headings = lastRendered?.headings ?? []
        guard let edit = SectionMover.moveSection(heading, before: target, headings: headings, in: textView.string) else { return }
        let ns = textView.string as NSString
        let source = SectionMover.sectionRange(of: heading, headings: headings, in: ns)
        let sourceText = ns.substring(with: source)
        let sectionLength = source.length + (sourceText.hasSuffix("\n") || sourceText.hasSuffix("\r") ? 0 : 1)
        let movingUp = edit.range.location < source.location
        textView.breakUndoCoalescing()
        textView.replace(edit.range, with: edit.replacement, actionName: L10n.text("Move Section"))
        textView.breakUndoCoalescing()
        // Put the caret on the moved heading.
        let newLocation = movingUp ? edit.range.location
            : edit.range.location + (edit.replacement as NSString).length - sectionLength
        textView.setSelectedRange(NSRange(location: max(0, min(newLocation, (textView.string as NSString).length)), length: 0))
        scheduleRender(immediately: true)
    }

    @objc func toggleOutlineSidebar(_ sender: Any?) {
        let item = ensureSidebarItem()
        rootSplit.toggleSidebar(sender)
        AppSettings.showSidebar = !item.isCollapsed
    }

    @objc func showOutline(_ sender: Any?) {
        sidebar.tab = .outline
        if ensureSidebarItem().isCollapsed { toggleOutlineSidebar(sender) }
    }

    @objc func showFiles(_ sender: Any?) {
        sidebar.tab = .files
        sidebar.refreshFiles()
        if ensureSidebarItem().isCollapsed { toggleOutlineSidebar(sender) }
        updateFolderAccess()
    }

    // MARK: Terminal tip

    /// Built the first time an empty window needs it, so a window opening a file never pays
    /// for it (its symbol image is slow to load on a fresh launch).
    private var terminalTipInstalled = false

    @objc private func updateTerminalTip() {
        let empty = isEmptyForImport
        let offerImport = showsImportTip && !ImportTip.isRetired()
        let shows = empty && (offerImport || TerminalTip.shows(hasFile: false, isEmpty: true))
        if shows, !terminalTipInstalled, savedLabel.superview === statusBar, vimPositionLabel.superview === statusBar {
            terminalTipInstalled = true
            statusBar.addSubview(terminalTip)
            let centered = terminalTip.centerXAnchor.constraint(equalTo: statusBar.centerXAnchor)
            centered.priority = .defaultLow
            NSLayoutConstraint.activate([
                centered,
                terminalTip.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
                terminalTip.leadingAnchor.constraint(greaterThanOrEqualTo: savedLabel.trailingAnchor, constant: 14),
                terminalTip.trailingAnchor.constraint(lessThanOrEqualTo: vimPositionLabel.leadingAnchor, constant: -14),
            ])
        }
        guard terminalTipInstalled else { return }
        terminalTip.arrangedSubviews.first?.isHidden = offerImport
        importTipLabel.isHidden = !offerImport
        terminalTip.isHidden = !shows
    }

    @objc func openTerminalTip(_ sender: Any?) {
        CLIInstaller.install() // this copy's command if it has one, else hashmarkmd.com/cli
        updateTerminalTip()
    }

    @objc func closeTerminalTip(_ sender: Any?) {
        if showsImportTip && !ImportTip.isRetired() {
            ImportTip.retire()
            return
        }
        TerminalTip.dismiss()
        terminalTip.isHidden = true
    }

    // MARK: Folder access (App Sandbox)

    /// Shows Allow Folder Access… when the sandbox granted only the file and the document needs
    /// its folder: it points at local files, or the Files sidebar is showing.
    func updateFolderAccess() {
        guard SandboxAccess.isSandboxed, let folder = documentDirectoryURL else {
            folderAccessButton.isHidden = true
            return
        }
        let needsFolder = SandboxAccess.referencesLocalFiles(textView.string) || sidebar.tab == .files
        folderAccessButton.isHidden = !needsFolder || SandboxAccess.canAccessFolder(folder)
    }

    @objc func allowFolderAccess(_ sender: Any?) {
        guard let folder = documentDirectoryURL else { return }
        SandboxAccess.requestFolder(folder, for: window) { [weak self] granted in
            guard let self, granted else { return }
            if self.isPreviewLoaded { self.preview.reloadLocalFiles() }
            self.sidebar.refreshFiles()
            self.updateFolderAccess()
        }
    }

    // MARK: View modes

    func apply(_ mode: ViewMode, focus: Bool = true) {
        let wasLive = viewMode == .live
        viewMode = mode
        editorItem.isCollapsed = !mode.showsEditor
        previewItem.isCollapsed = !mode.showsPreview
        if !mode.showsPreview { hidePreviewFindBar() }
        modeControl?.selectedSegment = mode.rawValue
        if (mode == .live) != wasLive || (mode == .live && highlighter.live == nil) { applyLiveStyling() }
        if mode == .split { balanceSplitIfNeeded() }
        guard focus else { return }
        switch mode {
        case .editor, .split, .live: window?.makeFirstResponder(textView)
        case .preview: window?.makeFirstResponder(preview.webView)
        }
        if mode == .split { syncPreviewScroll() }
    }

    /// Live mode: proportional fonts, hidden syntax, a centered readable column.
    private func applyLiveStyling() {
        (textView.layoutManager as? LiveLayoutManager)?.isLive = viewMode == .live
        let size = AppSettings.fontSize
        if viewMode == .live {
            let body = NSFont.systemFont(ofSize: size + 2)
            highlighter.live = LiveStyler(bodyFont: body, monoFont: .monospacedSystemFont(ofSize: size, weight: .regular),
                                          documentDirectory: documentDirectoryURL)
            textView.typingAttributes = [.font: body, .foregroundColor: NSColor.textColor]
            textView.readableWidth = 760
            highlighter.updateReveal(textView.textStorage!, to: textView.selectedRange())
        } else {
            highlighter.live = nil
            let mono = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            textView.typingAttributes = [.font: mono, .foregroundColor: NSColor.textColor]
            textView.readableWidth = nil
        }
        highlighter.highlightAll(textView.textStorage!)
        textView.updateTextInsets()
    }

    /// Keeps both panes usable: if either is squeezed below a quarter of the
    /// window (e.g. first launch, or after a collapse), split it evenly.
    private func balanceSplitIfNeeded() {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        let total = splitView.bounds.width
        // The panes are the arranged subviews (`subviews` also holds AppKit's divider view).
        let panes = splitView.arrangedSubviews
        guard total > 0, panes.count == 2 else { return }
        let left = panes[0].frame.width, right = panes[1].frame.width
        if left < total / 4 || right < total / 4 {
            splitView.setPosition(total / 2, ofDividerAt: 0)
        }
    }

    func windowDidResize(_ notification: Notification) {
        if viewMode == .split { balanceSplitIfNeeded() }
    }

    override func showWindow(_ sender: Any?) {
        OpenTrace.mark("showWindow")
        // A warmed-up preview is attached before the window appears and given the first part
        // of the first render that's ready, so WebKit lays it out while AppKit puts up the
        // window. (Without a spare, WebKit starts after the first frame.)
        if PreviewPool.hasSpare, !isPreviewLoaded {
            _ = preview
            if let rendered = pendingFullRender {
                pendingFullRender = nil
                show(rendered)
            } else {
                advancePreview()
            }
            OpenTrace.mark("preview attached before window")
        }
        super.showWindow(sender)
        OpenTrace.mark("super.showWindow")
        if viewMode == .split { balanceSplitIfNeeded() }
        OpenTrace.mark("balanced")
        textView.updateTextInsets()
        window?.displayIfNeeded()
        // Send the first frame (window and first screen of text) to the screen now, before
        // anything else is set up.
        CATransaction.flush()
        OpenTrace.mark("window shown")
        if !windowShown, isEmptyForImport { showsImportTip = ImportTip.claim() }
        windowShown = true
        updateTerminalTip()
        if previewContentInserted { OpenTrace.mark("preview content shown") }
        stagedRender?.startWhole()
        if let diagrams = diagramsAfterFirstFrame {
            diagramsAfterFirstFrame = nil
            DispatchQueue.main.async { MermaidRenderer.shared.render(diagrams) }
        }
        if !Self.offeredDefaultApp {
            Self.offeredDefaultApp = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in DefaultAppPrompt.askIfNeeded(in: self?.window) }
        }
        // Without a warmed-up preview, WebKit starts right after this, so its startup doesn't
        // delay the window. With one, the preview's first content (on its way) goes first;
        // the rest of the setup (the hidden sidebar) follows it.
        if isPreviewLoaded, partPushInFlight || !previewContentInserted {
            setupAfterPreviewContent = { [weak self] in self?.finishSetupAfterFirstFrame() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.finishSetupAfterFirstFrame() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.finishSetupAfterFirstFrame() }
        }
    }

    private var didFinishSetup = false
    private var windowShown = false
    private var previewContentInserted = false
    private var setupAfterPreviewContent: (() -> Void)?
    /// Diagrams of a render shown before the window's first frame, drawn right after it.
    private var diagramsAfterFirstFrame: [String]?
    static let openingNote = "<p class=\"mdr-opening-note\">Showing the beginning of this document — the rest is still rendering…</p>"
    /// A whole-document render that finished before the preview existed.
    private var pendingFullRender: RenderedMarkdown?

    /// What the first frame doesn't need: the preview (WebKit), the hidden sidebar, and the
    /// spare preview for the next window.
    private func finishSetupAfterFirstFrame() {
        guard !didFinishSetup, window != nil else { return }
        didFinishSetup = true
        _ = preview
        if let rendered = pendingFullRender {
            pendingFullRender = nil
            show(rendered)
        } else {
            advancePreview() // parts of a large document rendered before the preview existed
        }
        ensureSidebarItem()
        OpenTrace.mark("setup finished")
        PreviewPool.prewarmSoon()
        WindowPool.prewarmSoon()
    }

    /// The sidebar's split item, created (collapsed unless the sidebar is shown) on first use.
    @discardableResult
    private func ensureSidebarItem() -> NSSplitViewItem {
        if let sidebarItem { return sidebarItem }
        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.minimumThickness = 180
        item.maximumThickness = 420
        item.canCollapse = true
        item.isCollapsed = !AppSettings.showSidebar
        rootSplit.insertSplitViewItem(item, at: 0)
        sidebarItem = item
        return item
    }

    @objc private func editorFrameChanged(_ note: Notification) {
        textView.updateTextInsets()
    }

    @objc func setViewMode(_ sender: Any?) {
        let raw: Int
        if let control = sender as? NSSegmentedControl { raw = control.selectedSegment }
        else if let item = sender as? NSMenuItem { raw = item.tag }
        else { return }
        guard let mode = ViewMode(rawValue: raw) else { return }
        ViewMode.stored = mode
        apply(mode)
    }

    @objc func toggleRemoteImages(_ sender: Any?) {
        AppSettings.allowRemoteImages.toggle()
    }

    @objc private func remoteImagesSettingChanged(_ note: Notification) {
        if isPreviewLoaded { preview.allowRemoteImages = AppSettings.allowRemoteImages }
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: Focus, typewriter, themes

    @objc func toggleFocusMode(_ sender: Any?) { AppSettings.focusMode.toggle() }
    @objc func toggleTypewriterMode(_ sender: Any?) { AppSettings.typewriterMode.toggle() }

    @objc private func editorSettingsChanged(_ note: Notification) { applyEditorSettings() }

    private func applyEditorSettings() {
        textView.focusMode = AppSettings.focusMode
        textView.typewriterMode = AppSettings.typewriterMode
    }

    @objc func selectPreviewTheme(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        AppSettings.previewThemeID = id
    }

    @objc private func previewThemeChanged(_ note: Notification) {
        if isPreviewLoaded { preview.themeCSS = PreviewThemes.theme(id: AppSettings.previewThemeID).css }
    }

    // MARK: Status bar

    private func makeMainContainer() -> NSView {
        let container = DocumentDropView()
        container.controller = self
        container.registerForDraggedTypes([.fileURL, .URL])
        let content = splitViewController.view
        content.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for label in [wordCountLabel, savedLabel, vimModeLabel, vimPositionLabel] {
            label.font = font
            // secondaryLabelColor fails the accessibility contrast audit on the status bar.
            label.textColor = .labelColor
            // A long translation wraps to a second line rather than being cut off.
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 2
            label.translatesAutoresizingMaskIntoConstraints = false
            statusBar.addSubview(label)
        }
        vimModeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        wordCountLabel.setAccessibilityIdentifier("wordCount")
        savedLabel.setAccessibilityIdentifier("savedState")
        vimModeLabel.setAccessibilityIdentifier("vimStatus")
        vimPositionLabel.setAccessibilityIdentifier("cursorPosition")
        vimPositionLabel.alignment = .right
        vimPositionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        savedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        wordCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusBar.addSubview(folderAccessButton)
        container.addSubview(content)
        container.addSubview(separator)
        container.addSubview(statusBar)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            statusBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
            wordCountLabel.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            wordCountLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            savedLabel.leadingAnchor.constraint(equalTo: wordCountLabel.trailingAnchor, constant: 14),
            savedLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            folderAccessButton.leadingAnchor.constraint(equalTo: savedLabel.trailingAnchor, constant: 14),
            folderAccessButton.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            vimModeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: folderAccessButton.trailingAnchor, constant: 14),
            vimModeLabel.trailingAnchor.constraint(equalTo: vimPositionLabel.leadingAnchor, constant: -14),
            vimModeLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            vimPositionLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            vimPositionLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
        ])
        return container
    }

    private func updateStatistics(immediately: Bool) {
        statisticsWorkItem?.cancel()
        statisticsGeneration += 1
        let generation = statisticsGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let text = self.textView.string
            // Small documents count right here; large ones count off the main thread so typing never waits.
            if text.utf16.count < 200_000 {
                self.statistics = DocumentStatistics.compute(text)
                self.hasCountedWords = true
                self.updateWordCountLabel()
                return
            }
            let snapshot = NSString(string: text) as String // an immutable copy, never the live text storage
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let statistics = DocumentStatistics.compute(snapshot)
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.statisticsGeneration else { return }
                    self.statistics = statistics
                    self.hasCountedWords = true
                    self.updateWordCountLabel()
                }
            }
        }
        statisticsWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediately ? 0 : 0.25), execute: item)
    }

    /// False until the word count of the current document has been computed (large documents
    /// are counted in the background; until then the status bar says so instead of "0 words").
    private var hasCountedWords = false

    private func updateWordCountLabel() {
        guard hasCountedWords else {
            wordCountLabel.stringValue = L10n.text("Counting words…")
            wordCountLabel.toolTip = nil
            return
        }
        wordCountLabel.toolTip = statistics.detail()
        let selection = textView.selectedRange()
        if selection.length > 0, viewMode != .preview {
            let selected = DocumentStatistics.countWords((textView.string as NSString).substring(with: selection))
            wordCountLabel.stringValue = L10n.format("%lld of %@", selected, statistics.summary)
        } else {
            wordCountLabel.stringValue = statistics.summary(goal: WordGoals.goal(for: markdownDocument?.fileURL))
        }
    }

    private(set) var importProgress: Progress?
    var isEmptyForImport: Bool {
        guard let doc = markdownDocument else { return false }
        return doc.fileURL == nil && doc.importedName == nil && textView.string.isEmpty && !doc.isDocumentEdited
    }

    func beginImport(_ progress: Progress, title: String) {
        importProgress = progress
        textView.isEditable = false
        setImportStatus(title)
    }

    func setImportStatus(_ title: String) {
        savedLabel.stringValue = title
        savedLabel.toolTip = title
    }

    func endImport() {
        importProgress = nil
        textView.isEditable = true
        savedLabel.toolTip = nil
        updateSavedLabel(edited: false)
    }

    private func updateSavedLabel(edited: Bool) {
        guard importProgress == nil else { return }
        if markdownDocument?.fileURL == nil {
            savedLabel.stringValue = L10n.text("Not saved")
        } else if markdownDocument?.isDeletedFromDisk == true {
            savedLabel.stringValue = L10n.text("Deleted from disk – Save to restore it")
        } else {
            savedLabel.stringValue = edited ? L10n.text("Edited") : L10n.text("Saved")
        }
    }

    private func applyVimSetting() {
        textView.setVimEnabled(AppSettings.vimMode)
        updateStatusBar()
    }

    @objc private func vimSettingChanged(_ note: Notification) {
        applyVimSetting()
    }

    private func updateStatusBar() {
        let ns = textView.string as NSString
        let location = min(textView.selectedRange().location, ns.length)
        let line = highlighter.lineNumber(at: location, in: ns)
        let lineStart = ns.lineRange(for: NSRange(location: location, length: 0)).location
        let column = location - lineStart + 1
        if let vim = textView.vimEngine {
            vimModeLabel.isHidden = false
            vimModeLabel.stringValue = vim.statusLine
            vimPositionLabel.stringValue = "\(line):\(column)"
        } else {
            vimModeLabel.isHidden = true
            vimModeLabel.stringValue = ""
            vimPositionLabel.stringValue = L10n.position("Ln %lld, Col %lld", line, column)
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if OpenTrace.enabled { OpenTrace.logWall("editor selection \(NSStringFromRange(textView.selectedRange()))") }
        // The paste moves the caret before the note exists, so this does not dismiss the note it shows.
        if pasteNote != nil { dismissPasteNote() }
        updateStatusBar()
        updateWordCountLabel()
        textView.updateFocusDimming()
        if highlighter.live != nil {
            let r = window?.firstResponder
            let d = (r as? NSTextView)?.delegate
            NSLog("PROBE sel=\(textView.selectedRange()) fr=\(String(describing: r.map { type(of: $0) })) del=\(String(describing: d.map { type(of: $0) })) barVisible=\(editorScrollView.isFindBarVisible) bar=\(editorScrollView.findBarView != nil) inBar=\(window?.focusIsIn(editorScrollView.findBarView) ?? false) finding=\(textView.isPerformingFindAction) skip=\(findIsMovingTheSelection)")
        }
        if highlighter.live != nil, !findIsMovingTheSelection {
            highlighter.updateReveal(textView.textStorage!, to: textView.selectedRange())
        }
        if textView.typewriterMode { textView.scrollCaretToCenter() }
        sidebar.highlightHeading(containingLine: currentLine)
    }

    /// Find is moving the editor's selection: Find Next or Previous (from the find bar, the menu or
    /// ⌘G), or the find bar's search as you type. Live mode then leaves the syntax shown or hidden
    /// as it is. Revealing the match's line would move its text (by the width of `**` or `# `, or
    /// a link's whole address) after the find bar has marked the match, so the highlights would
    /// sit on the wrong words. The line is revealed once you're back in the text (any caret move,
    /// or focus coming back to the editor).
    private var findIsMovingTheSelection: Bool {
        if textView.isPerformingFindAction { return true }
        guard editorScrollView.isFindBarVisible, let window else { return false }
        return window.firstResponder !== textView
    }

    func textViewDidBecomeFirstResponder() {
        guard highlighter.live != nil, let storage = textView.textStorage else { return }
        highlighter.updateReveal(storage, to: textView.selectedRange())
    }

    @objc func setWordGoal(_ sender: Any?) {
        guard let window, let url = markdownDocument?.fileURL else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.format("Word goal for “%@”", url.lastPathComponent)
        alert.informativeText = L10n.text("Your progress shows in the status bar. Leave empty to remove the goal.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = L10n.text("e.g. 1000")
        field.setAccessibilityLabel(L10n.text("Word goal"))
        if let goal = WordGoals.goal(for: url) { field.stringValue = String(goal) }
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.text("Set Goal"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            WordGoals.setGoal(Int(field.stringValue.filter(\.isNumber)), for: url)
            self?.updateWordCountLabel()
        }
    }

    // MARK: Pasted media in untitled documents

    func saveDocumentForMedia(then: @escaping () -> Void) {
        guard let window, let document = markdownDocument else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("Save this document first")
        alert.informativeText = L10n.text("Pasted and dropped images and videos are stored next to the document, in an “images” or “videos” folder.")
        alert.addButton(withTitle: L10n.text("Save…"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.pendingMediaSave = then
            document.runModalSavePanel(for: .saveOperation, delegate: self,
                                       didSave: #selector(self.document(_:didSaveForMedia:contextInfo:)), contextInfo: nil)
        }
    }

    @objc private func document(_ document: NSDocument, didSaveForMedia didSave: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let pending = pendingMediaSave
        pendingMediaSave = nil
        if didSave, document.fileURL != nil {
            documentLocationChanged()
            pending?()
        }
    }

    // MARK: Zoom

    @objc func makeTextBigger(_ sender: Any?) { setFontSize(AppSettings.fontSize + 1) }
    @objc func makeTextSmaller(_ sender: Any?) { setFontSize(AppSettings.fontSize - 1) }
    @objc func makeTextStandardSize(_ sender: Any?) { setFontSize(14) }

    private func setFontSize(_ size: CGFloat) {
        AppSettings.fontSize = size
        let font = NSFont.monospacedSystemFont(ofSize: AppSettings.fontSize, weight: .regular)
        highlighter.baseFont = font
        textView.font = font
        textView.typingAttributes[.font] = font
        if viewMode == .live { applyLiveStyling() } else { highlighter.highlightAll(textView.textStorage!) }
        preview.webView.pageZoom = AppSettings.fontSize / 14
    }

    // MARK: Scroll sync (editor → preview)

    private struct EditorAnchor { let character: Int; let offset: CGFloat }

    /// The first visible character and its distance from the top of the view, if `slice` lies
    /// above it (only then can styling the slice move the visible text).
    private func editorAnchor(above slice: NSRange) -> Any? {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return nil }
        let visible = editorScrollView.contentView.bounds
        guard visible.minY > 1 else { return nil }
        let point = NSPoint(x: textView.textContainerInset.width + 1, y: visible.minY - textView.textContainerOrigin.y + 1)
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        let character = layoutManager.characterIndexForGlyph(at: glyph)
        guard NSMaxRange(slice) <= character else { return nil }
        let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return EditorAnchor(character: character, offset: rect.minY + textView.textContainerOrigin.y - visible.minY)
    }

    private func restoreEditorAnchor(_ anchor: Any?) {
        guard let anchor = anchor as? EditorAnchor, let layoutManager = textView.layoutManager,
              anchor.character < (textView.string as NSString).length else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: anchor.character)
        let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let visible = editorScrollView.contentView.bounds
        let drift = rect.minY + textView.textContainerOrigin.y - visible.minY - anchor.offset
        guard abs(drift) >= 0.5 else { return }
        editorScrollView.contentView.scroll(to: NSPoint(x: visible.minX, y: visible.minY + drift))
        editorScrollView.reflectScrolledClipView(editorScrollView.contentView)
    }

    @objc private func editorDidScroll(_ note: Notification) {
        if highlighter.progressiveCursor != nil, let layoutManager = textView.layoutManager, let container = textView.textContainer {
            var rect = textView.visibleRect
            rect.origin.y -= textView.textContainerOrigin.y
            let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: container)
            highlighter.ensureStyled(textView.textStorage!, visible: layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        }
        guard viewMode == .split, !isSyncingScroll, !reloadRenderPending, isPreviewLoaded else { return }
        syncPreviewScroll()
    }

    private func syncPreviewScroll() {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let visible = editorScrollView.contentView.bounds
        if visible.minY <= 1 {
            preview.scrollToSourceLine(0)
            return
        }
        let point = NSPoint(x: textView.textContainerInset.width + 1,
                            y: visible.minY - textView.textContainerInset.height)
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        let charIndex = layoutManager.characterIndexForGlyph(at: glyph)
        let ns = textView.string as NSString
        let line = TaskListEditor.lineNumber(atUTF16Offset: charIndex, in: ns)
        // Fraction through this (possibly wrapped) line for smoother syncing.
        let paragraph = ns.lineRange(for: NSRange(location: min(charIndex, ns.length), length: 0))
        let glyphs = layoutManager.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        let fraction = rect.height > 0 ? max(0, min(1, (point.y - rect.minY) / rect.height)) : 0
        preview.scrollToSourceLine(Double(line) + Double(fraction))
    }

    // MARK: Formatting (forwarded to the editor)

    @objc func forwardFormatting(_ sender: Any?) {
        guard let control = sender as? NSSegmentedControl else { return }
        let actions: [Selector] = [#selector(MarkdownTextView.formatBold(_:)),
                                   #selector(MarkdownTextView.formatItalic(_:)),
                                   #selector(MarkdownTextView.formatInlineCode(_:)),
                                   #selector(MarkdownTextView.formatLink(_:)),
                                   #selector(MarkdownTextView.formatTaskList(_:))]
        let index = control.selectedSegment
        guard actions.indices.contains(index) else { return }
        if viewMode == .preview { apply(.split) }
        window?.makeFirstResponder(textView)
        textView.perform(actions[index], with: nil)
    }

    // MARK: Copy As

    private var markdownForCopy: (text: String, isWholeDocument: Bool) {
        let selection = textView.selectedRange()
        if selection.length > 0 {
            return ((textView.string as NSString).substring(with: selection), false)
        }
        return (textView.string, true)
    }

    @objc func copyAsRichText(_ sender: Any?) {
        let (markdown, whole) = markdownForCopy
        guard !markdown.isEmpty else { return }
        let directory = documentDirectoryURL
        if markdown.utf8.count > 1_000_000 {
            showPasteNote(L10n.text("Preparing…"), duration: 0)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let html = RichTextExport.html(markdown: markdown, baseDirectory: directory)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let output = RichTextExport.output(markdown: markdown, html: html)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([RichTextExport.pasteboardItem(from: output)])
                    let note = whole ? L10n.text("Copied the whole document as Rich Text") : L10n.text("Copied as Rich Text")
                    self.showPasteNote(note, duration: 3)
                }
            }
        } else {
            let output = RichTextExport.export(markdown: markdown, baseDirectory: directory)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([RichTextExport.pasteboardItem(from: output)])
            let note = whole ? L10n.text("Copied the whole document as Rich Text") : L10n.text("Copied as Rich Text")
            showPasteNote(note, duration: 3)
        }
    }

    @objc func copyAsHTML(_ sender: Any?) {
        let (markdown, whole) = markdownForCopy
        guard !markdown.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RichTextExport.html(markdown: markdown, baseDirectory: documentDirectoryURL), forType: .string)
        let note = whole ? L10n.text("Copied the whole document as HTML") : L10n.text("Copied as HTML")
        showPasteNote(note, duration: 3)
    }

    @objc func copyForAI(_ sender: Any?) {
        let markdown = markdownForCopy.text
        guard !markdown.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        let estimate = TokenEstimate(markdown)
        let chars = estimate.characters.formatted()
        let tokens = estimate.approximateTokens.formatted()
        let note = L10n.format("Copied for AI · %@ characters · about %@ tokens", chars, tokens)
        showPasteNote(note, duration: 4)
    }

    func showPasteNote(_ text: String, duration: TimeInterval) {
        pasteNote?.dismiss()
        let note = PasteNote(text: text, duration: duration, in: statusBar)
        pasteNote = note
    }

    func showConvertedPasteNote(pastedRange: NSRange, plainText: String?) {
        pasteNote?.dismiss()
        let undo: (() -> Void)? = plainText.map { plain in
            { [weak self] in
                guard let self else { return }
                let ns = self.textView.string as NSString
                // The range is the converted Markdown, not insertBlock's padding. Drop it if
                // the text has changed out from under the note.
                guard pastedRange.location >= 0, NSMaxRange(pastedRange) <= ns.length else { return }
                // One undoable edit. "Paste as plain text" is the action name, so the menu reads
                // "Undo Paste as Plain Text".
                self.textView.replace(pastedRange, with: plain, actionName: L10n.text("Paste as plain text"))
                self.textView.setSelectedRange(NSRange(location: pastedRange.location + (plain as NSString).length, length: 0))
            }
        }
        let note = PasteNote(text: L10n.text("Converted to Markdown"), duration: 6, in: statusBar, undoAction: undo)
        pasteNote = note
    }

    func dismissPasteNote() {
        pasteNote?.dismiss()
        pasteNote = nil
    }

    /// A click outside the note (and outside the editor, which already dismisses on selection change).
    func dismissPasteNoteOnClick(in view: NSView?) {
        guard pasteNote != nil, pasteNote?.contains(view) != true else { return }
        dismissPasteNote()
    }

    private(set) var pasteNote: PasteNote?

    // MARK: Export

    @objc func exportPDF(_ sender: Any?) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = baseName + ".pdf"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.exportPDF(to: url) { _ in }
        }
    }

    /// The whole document's HTML as the preview shows it once everything is drawn (diagrams
    /// included), for export and print: the last render when the text hasn't changed since,
    /// otherwise rendered now in the background.
    /// - Parameter resolvingMath: render math the preview leaves for later (false when the
    ///   caller does it itself, part by part).
    func renderForExport(resolvingMath: Bool = true, _ completion: @escaping (String) -> Void) {
        let options = renderOptions
        let resolve: (RenderedMarkdown) -> Void = { rendered in
            let finish = {
                DispatchQueue.global(qos: .userInitiated).async {
                    var html = HTMLSanitizer.resolvingDiagrams(in: rendered.html, sources: rendered.pendingDiagrams)
                    if resolvingMath { html = HTMLSanitizer.resolvingMath(in: html, output: "html") }
                    DispatchQueue.main.async { completion(html) }
                }
            }
            let unfinished = rendered.pendingDiagrams.filter { HTMLSanitizer.diagramMarkup(for: $0) == nil }
            if unfinished.isEmpty { finish() } else { MermaidRenderer.shared.render(unfinished) { finish() } }
        }
        if let last = lastFullRender, last.options == options, last.textGeneration == highlighter.textGeneration {
            return resolve(last.rendered)
        }
        MarkdownRenderer.renderInBackground(textView.string, options: options) { rendered in
            DispatchQueue.main.async { resolve(rendered) }
        }
    }

    /// Exports the whole document to a PDF file, showing progress in the status bar (with Cancel).
    func exportPDF(to url: URL, completion: @escaping (Bool) -> Void) {
        makePDF(to: url, message: L10n.format("Exporting “%@”…", url.lastPathComponent), completion: completion)
    }

    /// Whether File ▸ Print prints from a PDF made in parts (as for export) rather than from
    /// the preview in one WebKit job: when the document is too large to print quickly in one.
    var printsFromPDF: Bool {
        guard let html = lastFullRender?.rendered.html else { return (textView.string as NSString).length * 3 > PDFExporter.partBytes }
        // Also when the preview hasn't rendered all its math yet (it does so as math nears the screen).
        return html.utf8.count > PDFExporter.partBytes || html.contains("mdr-math-pending")
    }

    func makePDF(to url: URL, message: String, completion: @escaping (Bool) -> Void) {
        OpenTrace.mark("export PDF: start")
        let progress = Progress(totalUnitCount: 100)
        var exporter: PDFExporter?
        var cancelled = false, ended = false
        var strip: NSView?
        let end: (Bool) -> Void = { ok in
            guard !ended else { return }
            ended = true
            strip?.removeFromSuperview()
            completion(ok)
        }
        strip = showProgress(title: message, progress: progress) {
            cancelled = true
            exporter?.cancel()
            end(false)
        }
        OpenTrace.mark("export PDF: progress shown")
        // Preparing the HTML is the first tenth of the work shown.
        defer { OpenTrace.mark("export PDF: render requested") }
        // Math the preview leaves for later is rendered part by part, while other parts print.
        renderForExport(resolvingMath: false) { [weak self] html in
            OpenTrace.mark("export PDF: HTML ready")
            guard let self, !cancelled, let document = self.markdownDocument else { return end(false) }
            progress.completedUnitCount = 10
            PDFExporter.make(html: html, title: document.displayName, directory: self.documentDirectoryURL,
                             printInfo: document.printInfo) { pdf in
                guard !cancelled else { return }
                progress.addChild(pdf.progress, withPendingUnitCount: 90)
                exporter = pdf
                pdf.run(to: url) { result in
                    if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                        self.presentError(error)
                    }
                    if case .success = result { end(true) } else { end(false) }
                }
            }
        }
    }

    /// Progress of a long task (with Cancel) in the window's status bar. (A sheet would block
    /// the window, and presenting one froze it for ~300 ms.)
    private func showProgress(title: String, progress: Progress, cancel: @escaping () -> Void) -> NSView {
        let strip = ProgressStrip(title: title, progress: progress, cancel: cancel)
        strip.translatesAutoresizingMaskIntoConstraints = false
        statusBar.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            strip.topAnchor.constraint(equalTo: statusBar.topAnchor),
            strip.bottomAnchor.constraint(equalTo: statusBar.bottomAnchor),
        ])
        return strip
    }

    @objc func exportHTML(_ sender: Any?) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = baseName + ".html"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            // The whole document's HTML (reused if the text hasn't changed, otherwise rendered in
            // the background), then the file is built and written in the background too.
            self.renderForExport { [weak self] body in
                guard let self else { return }
                let title = self.markdownDocument?.displayName ?? ""
                let css = PreviewThemes.theme(id: AppSettings.previewThemeID).css
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try Self.exportHTMLData(body: body, title: title, themeCSS: css).write(to: url, options: .atomic)
                    } catch {
                        DispatchQueue.main.async { self.presentError(error) }
                    }
                }
            }
        }
    }

    /// The exported HTML for the current text, rendered right now (tests; the menu renders in the background).
    func exportHTMLData() -> Data {
        Self.exportHTMLData(body: MarkdownRenderer.renderSafely(textView.string, options: renderOptions).html,
                            title: markdownDocument?.displayName ?? "",
                            themeCSS: PreviewThemes.theme(id: AppSettings.previewThemeID).css)
    }

    static func exportHTMLData(body: String, title: String, themeCSS: String) -> Data {
        Data(HTMLExport.page(body: body, title: title, themeCSS: themeCSS).utf8)
    }

    private var baseName: String {
        let name = markdownDocument?.displayName ?? "Untitled"
        return (name as NSString).deletingPathExtension
    }

    // MARK: Find in the preview

    /// Edit ▸ Find reaches this when the preview has focus (the editor, a text view, handles
    /// it itself when it has focus). The menu items' tags are the same in both enums.
    @objc func performFindPanelAction(_ sender: Any?) {
        // From the editor's find bar (its field isn't inside the text view, so the action comes
        // up the responder chain to here): it's the editor's search.
        if editorHasFocus { return textView.performFindPanelAction(sender) }
        guard let tag = (sender as? NSValidatedUserInterfaceItem)?.tag,
              let action = NSTextFinder.Action(rawValue: tag) else { return }
        previewTextFinder().performAction(action)
    }

    /// Whether keyboard focus is in the editor or its find bar.
    private var editorHasFocus: Bool {
        guard let responder = window?.firstResponder else { return false }
        var view: NSView? = responder as? NSView
        // A text field being edited has the window's field editor as first responder.
        if let editor = responder as? NSTextView, editor.isFieldEditor { view = editor.delegate as? NSView ?? editor }
        while let v = view {
            if v === editorScrollView { return true }
            view = v.superview
        }
        return false
    }

    private var previewFindClient: PreviewFindClient?

    /// Highlights every find match in the page (page rectangles); none clears them. They're
    /// drawn in a layer of the page, so they scroll with it and suit either appearance.
    /// The page keeps the search (query and options) so it can find the matches again when its
    /// content changes (a background reload, a re-render), see preview-bridge.js.
    private func showPreviewMatches(_ rects: [NSRect]) {
        let boxes = rects.map { [$0.minX, $0.minY, $0.width, $0.height] }
        let search = previewFindSearch()
        preview.evaluateInBridgeWorld(arguments: ["boxes": boxes, "current": NSNull(), "query": search.query,
                                                  "caseInsensitive": search.caseInsensitive, "matching": search.matching], """
        window.__mdr.setFindHighlights(boxes, current, query, caseInsensitive, matching);
        """)
    }

    /// Marks the current find match and scrolls the page so it's in view, a third of the way
    /// down (unless it's in view already).
    private func showCurrentPreviewMatch(_ rect: NSRect) {
        let search = previewFindSearch()
        preview.evaluateInBridgeWorld(arguments: ["current": [rect.minX, rect.minY, rect.width, rect.height], "query": search.query,
                                                  "caseInsensitive": search.caseInsensitive, "matching": search.matching], """
        window.__mdr.setCurrentFindMatch(current, query, caseInsensitive, matching);
        """)
    }

    /// The preview find bar's search: its string and options, from the find pasteboard (which
    /// AppKit's find bar keeps up to date).
    private func previewFindSearch() -> (query: String, caseInsensitive: Bool, matching: Int) {
        // The string the finder last searched for (empty once the field is cleared or the bar closed).
        let query = previewFindClient?.searchedString ?? ""
        let pasteboard = NSPasteboard(name: .find)
        var caseInsensitive = true
        var matching = FindMatching.contains.rawValue
        if let data = pasteboard.data(forType: NSPasteboard.PasteboardType("com.apple.cocoa.pasteboard.find-panel-search-options")),
           let options = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            if let value = options["NSFindPanelCaseInsensitiveSearch"] as? NSNumber { caseInsensitive = value.boolValue }
            if let value = options["NSFindPanelSubstringMatch"] as? NSNumber, FindMatching(rawValue: value.intValue) != nil {
                matching = value.intValue
            }
        }
        return (query, caseInsensitive, matching)
    }

    private func previewTextFinder() -> NSTextFinder {
        if let previewFinder { return previewFinder }
        let finder = NSTextFinder()
        // WKWebView implements NSTextFinderClient's methods (including asynchronous
        // matching) without declaring the protocol, so the client is set through key-value
        // coding; PreviewFindClient passes the calls on and has the page draw the matches.
        let client = PreviewFindClient(webView: preview.webView)
        client.showMatches = { [weak self] rects in self?.showPreviewMatches(rects) }
        client.showCurrent = { [weak self] rect in self?.showCurrentPreviewMatch(rect) }
        previewFindClient = client // the finder doesn't keep its client
        previewHost.findBarDidHide = { [weak self] in
            self?.previewFindClient?.forgetSearch()
            self?.showPreviewMatches([])
        }
        finder.setValue(client, forKey: "client")
        finder.findBarContainer = previewHost
        finder.isIncrementalSearchingEnabled = FindBarSupport.searchesIncrementally // not on macOS 27.0 and 27.1
        // The page draws the highlights (PreviewFindClient): no dimming over it.
        finder.incrementalSearchingShouldDimContentView = false
        previewFinder = finder
        return finder
    }

    /// Hides the preview's find bar (when the preview is hidden, or the document changes).
    private func hidePreviewFindBar() {
        guard let previewFinder, previewHost.isFindBarVisible else { return }
        previewFinder.performAction(.hideFindInterface)
    }

    #if DEBUG || HASHMARK_AUDIT
    var previewFindBarForTesting: NSView? { previewHost.isFindBarVisible ? previewHost.findBarView : nil }
    #endif

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(setViewMode(_:)):
            menuItem.state = menuItem.tag == viewMode.rawValue ? .on : .off
            return true
        case #selector(toggleRemoteImages(_:)):
            menuItem.state = AppSettings.allowRemoteImages ? .on : .off
            return true
        case #selector(toggleFocusMode(_:)):
            menuItem.state = AppSettings.focusMode ? .on : .off
            return true
        case #selector(toggleFrontMatter(_:)):
            menuItem.state = AppSettings.showFrontMatter ? .on : .off
            return true
        case #selector(toggleTypewriterMode(_:)):
            menuItem.state = AppSettings.typewriterMode ? .on : .off
            return true
        case #selector(toggleOutlineSidebar(_:)):
            menuItem.title = (sidebarItem?.isCollapsed ?? !AppSettings.showSidebar) ? L10n.text("Show Sidebar") : L10n.text("Hide Sidebar")
            return true
        case #selector(selectPreviewTheme(_:)):
            menuItem.state = (menuItem.representedObject as? String) == AppSettings.previewThemeID ? .on : .off
            return true
        case #selector(copyAsRichText(_:)), #selector(copyAsHTML(_:)), #selector(copyForAI(_:)):
            return !textView.string.isEmpty
        case #selector(performFindPanelAction(_:)):
            if editorHasFocus { return textView.validateMenuItem(menuItem) }
            guard let action = NSTextFinder.Action(rawValue: menuItem.tag), viewMode.showsPreview else { return false }
            // Validating doesn't create the preview's text finder; showing the find bar does.
            guard let previewFinder else { return action == .showFindInterface }
            return previewFinder.validateAction(action)
        default:
            return responds(to: menuItem.action)
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == .remoteImages, let button = item.view as? NSButton {
            button.state = AppSettings.allowRemoteImages ? .on : .off
        }
        return true
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // Share stays out of the default set: building the sharing item on every open
        // showed up in the open-time budget. It remains in the palette and on File ▸ Share….
        [.toggleSidebar, .sidebarTrackingSeparator, .viewMode, .formatting, .flexibleSpace, .remoteImages, .print]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .viewMode, .formatting, .remoteImages, .share, .print, .exportPDF,
         .flexibleSpace, .space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .viewMode:
            let images = ViewMode.allCases.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title)! }
            let control = NSSegmentedControl(images: images, trackingMode: .selectOne,
                                             target: self, action: #selector(setViewMode(_:)))
            for mode in ViewMode.allCases {
                control.setToolTip(L10n.format("%@ (⌘%lld)", mode.title, mode.rawValue + 1), forSegment: mode.rawValue)
            }
            control.selectedSegment = viewMode.rawValue
            control.setAccessibilityIdentifier("viewModeControl")
            modeControl = control
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = control
            item.label = L10n.text("View")
            item.paletteLabel = L10n.text("View Mode")
            return item
        case .formatting:
            let symbols = [("bold", L10n.text("Bold")), ("italic", L10n.text("Italic")),
                           ("chevron.left.forwardslash.chevron.right", L10n.text("Code")),
                           ("link", L10n.text("Link")), ("checklist", L10n.text("Task"))]
            let images = symbols.map { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1)! }
            let control = NSSegmentedControl(images: images, trackingMode: .momentary,
                                             target: self, action: #selector(forwardFormatting(_:)))
            // Each segment's VoiceOver name is its image's accessibility description. A segment
            // label would also draw that text beside the icon.
            for (index, symbol) in symbols.enumerated() { control.setToolTip(symbol.1, forSegment: index) }
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = control
            item.label = L10n.text("Format")
            item.paletteLabel = L10n.text("Formatting")
            return item
        case .remoteImages:
            let button = NSButton(image: NSImage(systemSymbolName: "photo.badge.arrow.down", accessibilityDescription: L10n.text("Load Remote Images & Video"))!,
                                  target: self, action: #selector(toggleRemoteImages(_:)))
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .texturedRounded
            button.state = AppSettings.allowRemoteImages ? .on : .off
            button.toolTip = L10n.text("Load remote images & video (off by default for privacy)")
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = button
            item.label = L10n.text("Remote Media")
            item.paletteLabel = L10n.text("Load Remote Images & Video")
            return item
        case .share:
            let item = NSSharingServicePickerToolbarItem(itemIdentifier: identifier)
            item.delegate = self
            item.label = L10n.text("Share")
            item.paletteLabel = L10n.text("Share")
            item.toolTip = L10n.text("Share")
            return item
        case .print:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "printer", accessibilityDescription: L10n.text("Print"))
            item.label = L10n.text("Print")
            item.paletteLabel = L10n.text("Print")
            item.toolTip = L10n.format("Print (%@)", "⌘P")
            item.action = #selector(NSDocument.printDocument(_:))
            item.isBordered = true
            return item
        case .exportPDF:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: L10n.text("Export PDF"))
            item.label = L10n.text("Export PDF")
            item.paletteLabel = L10n.text("Export PDF")
            item.action = #selector(exportPDF(_:))
            item.target = self
            item.isBordered = true
            return item
        default:
            return nil
        }
    }
}

extension NSToolbarItem.Identifier {
    static let viewMode = NSToolbarItem.Identifier("viewMode")
    static let formatting = NSToolbarItem.Identifier("formatting")
    static let remoteImages = NSToolbarItem.Identifier("remoteImages")
    static let share = NSToolbarItem.Identifier("share")
    static let print = NSToolbarItem.Identifier("print")
    static let exportPDF = NSToolbarItem.Identifier("exportPDF")
}

extension DocumentWindowController: NSSharingServicePickerToolbarItemDelegate {
    /// File ▸ Share… and the toolbar Share item. A saved file is shared as a file; an untitled
    /// document is shared as its text.
    @objc func shareDocument(_ sender: Any?) {
        guard let window, let view = window.contentView else { return }
        let picker = NSSharingServicePicker(items: shareItems)
        picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
    }

    var shareItems: [Any] {
        if let url = markdownDocument?.fileURL { return [url] }
        return [textView.string]
    }

    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] { shareItems }
}

/// A long task's progress in the status bar: what's happening, a progress bar and Cancel.
private final class ProgressStrip: NSView {
    private let onCancel: () -> Void
    private var timer: Timer?

    init(title: String, progress: Progress, cancel: @escaping () -> Void) {
        onCancel = cancel
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSProgressIndicator()
        bar.isIndeterminate = false
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        let button = NSButton(title: L10n.text("Cancel"), target: nil, action: nil)
        button.controlSize = .small
        button.bezelStyle = .inline
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.setAccessibilityIdentifier("cancelExport")
        setAccessibilityIdentifier("exportProgress")
        for view in [label, bar, button] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 160),
            button.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            button.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        button.target = self
        button.action = #selector(cancel(_:))
        bar.doubleValue = progress.fractionCompleted
        // Polled: cheap, and it doesn't depend on which thread updates the progress.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            bar.doubleValue = progress.fractionCompleted
        }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func removeFromSuperview() {
        timer?.invalidate()
        super.removeFromSuperview()
    }

    @objc private func cancel(_ sender: Any?) { onCancel() }

    #if DEBUG || HASHMARK_AUDIT
    var fractionShown: Double { (subviews.first { $0 is NSProgressIndicator } as? NSProgressIndicator)?.doubleValue ?? -1 }
    #endif
}

/// The document window.
///
/// Its key-view loop (the order Tab-style keyboard navigation moves focus between views) is
/// worked out when keyboard navigation first needs it, not each time AppKit asks for it to
/// be recalculated. AppKit asks every time a window joins a tab group, for every window in
/// the group: ~14–22 ms per document opened, almost all of it for windows nobody tabs through.
final class DocumentWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           let controller = windowController as? DocumentWindowController, controller.importProgress != nil {
            controller.markdownDocument?.close()
            return
        }
        // Spec 5.3: the paste note goes away when the person clicks elsewhere. The note's own
        // Undo click is excluded so the button can run.
        if event.type == .leftMouseDown, let controller = windowController as? DocumentWindowController {
            let hit = contentView?.hitTest(event.locationInWindow)
            controller.dismissPasteNoteOnClick(in: hit)
        }
        super.sendEvent(event)
    }

    private var keyViewLoopIsStale = false

    override func recalculateKeyViewLoop() {
        keyViewLoopIsStale = true
    }

    /// Works out the key-view loop now if it's out of date.
    func updateKeyViewLoopIfNeeded() {
        guard keyViewLoopIsStale else { return }
        keyViewLoopIsStale = false
        let t0 = CFAbsoluteTimeGetCurrent()
        super.recalculateKeyViewLoop()
        if OpenTrace.enabled { OpenTrace.mark(String(format: "key view loop %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000)) }
    }

    override func selectNextKeyView(_ sender: Any?) {
        updateKeyViewLoopIfNeeded()
        super.selectNextKeyView(sender)
    }

    override func selectPreviousKeyView(_ sender: Any?) {
        updateKeyViewLoopIfNeeded()
        super.selectPreviousKeyView(sender)
    }

    override func selectKeyView(following view: NSView) {
        updateKeyViewLoopIfNeeded()
        super.selectKeyView(following: view)
    }

    override func selectKeyView(preceding view: NSView) {
        updateKeyViewLoopIfNeeded()
        super.selectKeyView(preceding: view)
    }

    #if DEBUG
    var keyViewLoopIsStaleForTesting: Bool { keyViewLoopIsStale }
    #endif
}
