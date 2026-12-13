import Foundation

/// Builds the HTML shell the preview content is inserted into, and its
/// Content-Security-Policy.
public enum PreviewTemplate {
    public static let scheme = "md-preview"
    public static let host = "local"

    public static let stylesheet: String = loadResource("preview", "css")
    public static let bridgeScript: String = loadResource("preview-bridge", "js")

    private static func loadResource(_ name: String, _ ext: String) -> String {
        guard let url = ScriptEngine.resourceBundle.url(forResource: name, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            assertionFailure("Missing resource \(name).\(ext)")
            return ""
        }
        return text
    }

    /// The policy enforced on the preview page (sent both as an HTTP header and a <meta>).
    /// No script, no frames, no plugins, no forms, no network except images:
    /// local images through our scheme handler, inline data: images, and remote
    /// images only when the user has explicitly opted in.
    /// Fonts: KaTeX's, from the preview's own scheme, or inside the stylesheet (`data:`) in
    /// standalone pages (exported HTML, Quick Look).
    public static func contentSecurityPolicy(allowRemoteImages: Bool, forExport: Bool = false, quickLook: Bool = false) -> String {
        // Exported HTML is a standalone page: images may come from anywhere, like any web page,
        // but scripts, frames, forms etc. stay forbidden.
        var imageSources = forExport ? ["*", "data:", "file:"] : ["\(scheme):", "data:"]
        if quickLook { imageSources = ["cid:", "data:"] }
        if allowRemoteImages && !forExport && !quickLook { imageSources += ["https:", "http:"] }
        let mediaSources: String
        if forExport { mediaSources = "*" }
        else if quickLook { mediaSources = "'none'" }
        else { mediaSources = "\(scheme):" + (allowRemoteImages ? " https: http:" : "") }
        return [
            "default-src 'none'",
            "img-src \(imageSources.joined(separator: " "))",
            "style-src 'unsafe-inline'",
            "script-src 'none'",
            "object-src 'none'",
            "frame-src 'none'",
            "child-src 'none'",
            "worker-src 'none'",
            "connect-src 'none'",
            "font-src \(forExport || quickLook ? "data:" : "\(scheme):")",
            "media-src \(mediaSources)",
            "manifest-src 'none'",
            "form-action 'none'",
            "base-uri 'none'",
        ].joined(separator: "; ")
    }

    public static func html(allowRemoteImages: Bool, body: String = "", title: String = "", forExport: Bool = false,
                     quickLook: Bool = false, themeCSS: String = "",
                     coversSafeArea: Bool = false) -> String {
        let csp = contentSecurityPolicy(allowRemoteImages: allowRemoteImages, forExport: forExport, quickLook: quickLook)
        // Math's stylesheet: the preview loads its fonts as math appears; a standalone page with
        // math carries them (and one without carries nothing).
        let mathCSS: String
        if forExport || quickLook { mathCSS = body.contains("class=\"katex") ? KaTeXAssets.embeddedStylesheet : "" }
        else { mathCSS = KaTeXAssets.previewStylesheet }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(HTMLSanitizer.escapeAttribute(csp))">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="color-scheme" content="light dark">
        <meta name="viewport" content="width=device-width, initial-scale=1\(coversSafeArea ? ", viewport-fit=cover" : "")">
        <title>\(HTMLSanitizer.escapeText(title))</title>
        <style>
        \(mathCSS)
        </style>
        <style>
        \(stylesheet)
        </style>
        <style id="mdr-theme">
        \(PreviewThemes.embeddable(themeCSS))
        </style>
        </head>
        <body\(quickLook ? " class=\"mdr-quicklook\"" : (allowRemoteImages || forExport ? "" : " class=\"mdr-remote-off\""))>
        <article id="mdr-content" class="markdown-body">\(body)</article>
        </body>
        </html>
        """
    }
}
