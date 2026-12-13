import Foundation
import HashmarkCore

/// What the reader shows for a document: the Mac app's renderer, sanitizer, math and diagrams,
/// as one page.
enum ReaderPage {
    /// Dynamic Type: the page's text follows the system text size (and changes with it, live);
    /// everything in the stylesheet is sized relative to it.
    static let css = """
    body { font: -apple-system-body; line-height: 1.6; -webkit-text-size-adjust: 100%; }
    html { scroll-padding-top: max(env(safe-area-inset-top), var(--hm-safe-top, 0px)); scroll-padding-bottom: max(env(safe-area-inset-bottom), var(--hm-safe-bottom, 0px)); }
    body { padding: max(env(safe-area-inset-top), var(--hm-safe-top, 0px)) 0 max(env(safe-area-inset-bottom), var(--hm-safe-bottom, 0px)); }
    #mdr-content { padding-left: max(16px, env(safe-area-inset-left), var(--hm-safe-left, 0px)); padding-right: max(16px, env(safe-area-inset-right), var(--hm-safe-right, 0px)); }
    li.task-list-item > input.task-list-item-checkbox[disabled] {
      appearance: none; -webkit-appearance: none; pointer-events: none; opacity: 1;
      width: .95em; height: .95em; border: 1.5px solid var(--fg-muted); border-radius: 3px; background: transparent;
    }
    li.task-list-item > input.task-list-item-checkbox[disabled]:checked {
      border-color: var(--accent); background: var(--accent) center / 80% no-repeat
        url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'%3E%3Cpath d='M3 8.5l3 3 7-7' fill='none' stroke='white' stroke-width='2.2' stroke-linecap='round' stroke-linejoin='round'/%3E%3C/svg%3E");
    }
    .mdr-folder-note { margin: 0 0 16px; padding: 10px 14px; border-radius: 10px; background: var(--bg-subtle); color: var(--fg-muted); }
    .mdr-folder-note a { white-space: nowrap; }
    """

    /// The whole document, math included (no placeholders: the reader's page has no script).
    static func render(_ markdown: String) -> RenderedMarkdown {
        MarkdownRenderer.renderSafely(markdown)
    }

    /// The page's content. Task checkboxes are read-only: the reader never changes the file
    /// (the Mac app toggles them).
    static func body(of rendered: RenderedMarkdown) -> String {
        rendered.html.replacingOccurrences(of: "<input type=\"checkbox\" class=\"task-list-item-checkbox\"",
                                           with: "<input type=\"checkbox\" disabled class=\"task-list-item-checkbox\"")
    }

    /// The link in the folder note (`folderNote`): it asks for the document's folder.
    static let allowFolderURL = URL(string: "hashmark-reader:allow-folder-access")!

    /// Above the document when it points at files beside it that can't be read (it was opened
    /// from Files, which grants the file alone): what's missing, and a link that asks for the
    /// folder.
    static func folderNote(folderName: String) -> String {
        let text = L10n.format("Images and videos beside this note need access to its folder, “%@”.", folderName)
        return "<p class=\"mdr-folder-note\" role=\"note\">\(HTMLSanitizer.escapeText(text)) "
            + "<a href=\"\(allowFolderURL.absoluteString)\">\(HTMLSanitizer.escapeText(L10n.text("Allow Folder Access…")))</a></p>\n"
    }

    enum LinkAction: Equatable { case load, openOutside(URL), allowFolderAccess, ignore }

    /// Only the page itself (and jumps within it) load in the reader. A tapped web or mail link
    /// opens in its own app; the folder note's link asks for the folder; nothing else is followed.
    static func action(for url: URL?, pageURL: URL, isTap: Bool) -> LinkAction {
        guard let url else { return .ignore }
        if url.withoutFragment == pageURL.withoutFragment { return .load }
        if isTap, url == allowFolderURL { return .allowFolderAccess }
        guard isTap, let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) else { return .ignore }
        return .openOutside(url)
    }
}

/// Settings of the reader.
enum ReaderSettings {
    static let remoteImagesKey = "LoadRemoteImages"
    /// Off unless turned on: then images from the web load (nothing else ever does).
    static var loadsRemoteImages: Bool {
        get { UserDefaults.standard.bool(forKey: remoteImagesKey) }
        set { UserDefaults.standard.set(newValue, forKey: remoteImagesKey) }
    }
}

/// The Mac app's open-timing trace, which the shared Mermaid renderer marks; not used here.
enum OpenTrace {
    static func mark(_ label: String) {}
}
