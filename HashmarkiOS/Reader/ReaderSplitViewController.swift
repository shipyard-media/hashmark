import HashmarkCore
import UIKit

/// A document: the editor and preview, with the outline as a sidebar beside it on iPad (shown and hidden with
/// the Outline button; never modal, so the page stays readable). On iPhone the outline is a sheet.
final class ReaderSplitViewController: UISplitViewController, UISplitViewControllerDelegate {
    let reader: ReaderViewController
    let outline: OutlineViewController

    init(document: MarkdownFileDocument, mode: DocumentMode = .preview, focusEditor: Bool = false) {
        reader = ReaderViewController(document: document, mode: mode, focusEditor: focusEditor)
        outline = OutlineViewController(headings: [])
        super.init(style: .doubleColumn)
        delegate = self
        preferredDisplayMode = .secondaryOnly
        preferredSplitBehavior = .tile
        displayModeButtonVisibility = .never
        setViewController(outline, for: .primary)
        setViewController(reader, for: .secondary)
        outline.choose = { [weak reader] heading in reader?.scroll(to: heading) }
        reader.headingsChanged = { [weak outline] headings in outline?.headings = headings }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// iPhone (and narrow iPad windows): the reader alone.
    func splitViewController(_ svc: UISplitViewController,
                             topColumnForCollapsingToProposedTopColumn proposedTopColumn: UISplitViewController.Column) -> UISplitViewController.Column {
        .secondary
    }

    /// Shows or hides the sidebar; false when there's no room for one (then the reader uses a sheet).
    func toggleSidebar() -> Bool {
        guard !isCollapsed else { return false }
        if displayMode == .secondaryOnly { show(.primary) } else { hide(.primary) }
        return true
    }
}
