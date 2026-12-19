import UIKit

/// How a document is shown: the Markdown source, the source beside its preview, or the preview.
enum DocumentMode: Int, CaseIterable {
    case edit, split, preview

    var title: String {
        switch self {
        case .edit: return L10n.text("Edit")
        case .split: return L10n.text("Split")
        case .preview: return L10n.text("Preview")
        }
    }

    var identifier: String {
        switch self {
        case .edit: return "mode.edit"
        case .split: return "mode.split"
        case .preview: return "mode.preview"
        }
    }

    /// ⌘1, ⌘2, ⌘3.
    var keyInput: String { String(rawValue + 1) }

    var showsEditor: Bool { self != .preview }
    var showsPreview: Bool { self != .edit }

    /// The mode shown for `self` in a window of `sizeClass`: there's no room for Split in a compact
    /// width (iPhone, Slide Over, a narrow Split View), so the editor is shown alone there.
    func effective(in sizeClass: UIUserInterfaceSizeClass) -> DocumentMode {
        self == .split && sizeClass == .compact ? .edit : self
    }
}

/// Where a document's text column sits in a pane, the same for the editor and the preview, so
/// the two panes of Split are balanced and switching Edit and Preview doesn't move the text
/// sideways: a margin of 16 points (24 on a pane at least 500 points wide) plus the side safe
/// area, and on a wide pane a column at most 760 points wide, centered.
enum DocumentLayout {
    static let columnWidth: CGFloat = 760
    static let wideWidth: CGFloat = 500
    static let compactMargin: CGFloat = 16
    static let wideMargin: CGFloat = 24

    /// The text column's left and right insets in a pane `width` points wide.
    static func sideInsets(width: CGFloat, safeLeft: CGFloat = 0, safeRight: CGFloat = 0) -> (left: CGFloat, right: CGFloat) {
        let minimum = width >= wideWidth ? wideMargin : compactMargin
        let side = max(minimum, ((width - safeLeft - safeRight - columnWidth) / 2).rounded(.down))
        return (safeLeft + side, safeRight + side)
    }

    /// The same rule for the preview's page (the page is as wide as its pane: 100vw). Its side safe
    /// areas are env()'s, or the reader's --hm-safe-* before env() reaches the page (ReaderViewController).
    static var previewCSS: String {
        let safeLeft = "max(env(safe-area-inset-left), var(--hm-safe-left, 0px))"
        let safeRight = "max(env(safe-area-inset-right), var(--hm-safe-right, 0px))"
        func rule(_ margin: CGFloat) -> String {
            let side = "max(\(Int(margin))px, round(down, (100vw - \(safeLeft) - \(safeRight) - \(Int(columnWidth))px) / 2, 1px))"
            return """
            #mdr-content.markdown-body { max-width: none; margin: 0;
              padding-left: calc(\(safeLeft) + \(side)); padding-right: calc(\(safeRight) + \(side)); }
            """
        }
        return rule(compactMargin) + "\n@media (min-width: \(Int(wideWidth))px) {\n" + rule(wideMargin) + "\n}"
    }
}

/// The document's colors: the page's background (preview.css: white, and #1e1e1e in dark mode,
/// the Mac editor's own), behind the editor, the preview and the view around them, so there's no
/// seam where one meets the other, at the edges, or when a pane bounces past its end.
enum DocumentTheme {
    static let background = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 30.0 / 255, alpha: 1) : .white
    }
}

/// The two panes of a document side by side, with one hairline divider between them in Split.
/// Lays them out itself (no constraints to swap), so a mode change or a rotation is one pass.
final class DocumentPanesView: UIView {
    let editor: UIView
    let preview: UIView
    private let divider = UIView()
    var mode: DocumentMode = .preview {
        didSet { if mode != oldValue { setNeedsLayout() } }
    }

    init(editor: UIView, preview: UIView) {
        self.editor = editor
        self.preview = preview
        super.init(frame: .zero)
        backgroundColor = DocumentTheme.background
        divider.backgroundColor = .separator
        divider.isAccessibilityElement = false
        addSubview(preview)
        addSubview(editor)
        addSubview(divider)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        editor.isHidden = !mode.showsEditor
        preview.isHidden = !mode.showsPreview
        divider.isHidden = mode != .split
        switch mode {
        case .edit:
            editor.frame = bounds
        case .preview:
            preview.frame = bounds
        case .split:
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let hairline = 1 / max(scale, 1)
            // On whole pixels, so neither pane's edge is drawn soft against the divider.
            let half = (bounds.width / 2 * scale).rounded(.down) / scale
            editor.frame = CGRect(x: 0, y: 0, width: half, height: bounds.height)
            divider.frame = CGRect(x: half, y: 0, width: hairline, height: bounds.height)
            preview.frame = CGRect(x: half + hairline, y: 0, width: bounds.width - half - hairline, height: bounds.height)
        }
    }
}
