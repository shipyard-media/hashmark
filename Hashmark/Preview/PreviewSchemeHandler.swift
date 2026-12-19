import Foundation
import HashmarkCore
import UniformTypeIdentifiers
import WebKit

/// Serves the preview page, local images and local video over the private `md-preview:` scheme.
///
/// This is the only way the preview can read anything from disk, and it will only
/// return regular image and video files. Everything else gets a 404. Responses carry a strict
/// CSP header so even the policy cannot be removed by document content.
final class PreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    static let imageExtensions = MediaTypes.image
    static let maxImageBytes = 64 * 1024 * 1024
    static let videoExtensions = MediaTypes.video
    static let maxVideoBytes = 8 * 1024 * 1024 * 1024
    /// Largest single chunk returned for a ranged (video) request.
    static let maxRangeChunk = 8 * 1024 * 1024

    /// The URL the preview page itself is loaded from (changes per window).
    private(set) var templateURL: URL
    /// Whether relative file references may be resolved at all (false for untitled docs).
    var allowsLocalFiles = false
    var allowRemoteImages = false
    var themeCSS = ""
    /// The page lays itself out under the safe areas (viewport-fit=cover) and pads for them (the iOS reader).
    var coversSafeArea = false
    /// The page's content when it's served whole (the iOS reader); the Mac preview inserts it later.
    var body = ""

    private var activeTasks = Set<ObjectIdentifier>()
    private let ioQueue = DispatchQueue(label: "PreviewSchemeHandler.io", qos: .userInitiated)

    override init() {
        templateURL = Self.makeTemplateURL(directory: nil)
        super.init()
    }

    /// Places the virtual page inside `directory` so relative image paths resolve against it.
    func setDocumentDirectory(_ directory: URL?) {
        templateURL = Self.makeTemplateURL(directory: directory)
        allowsLocalFiles = directory != nil
    }

    static func makeTemplateURL(directory: URL?) -> URL {
        var components = URLComponents()
        components.scheme = PreviewTemplate.scheme
        components.host = PreviewTemplate.host
        var path = directory?.standardizedFileURL.path ?? ""
        if !path.hasSuffix("/") { path += "/" }
        components.path = path + ".mdr-preview-\(UUID().uuidString).html"
        return components.url!
    }

    /// Maps a preview URL to a file that may be served, or nil.
    static func servableFile(for url: URL, allowsLocalFiles: Bool) -> URL? {
        guard allowsLocalFiles,
              url.scheme?.lowercased() == PreviewTemplate.scheme,
              url.host?.lowercased() == PreviewTemplate.host,
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let path = url.path // percent-decoded
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let fileURL = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = fileURL.resolvingSymlinksInPath()
        let ext = fileURL.pathExtension.lowercased(), resolvedExt = resolved.pathExtension.lowercased()
        let isImage = imageExtensions.contains(ext) && imageExtensions.contains(resolvedExt)
        let isVideo = videoExtensions.contains(ext) && videoExtensions.contains(resolvedExt)
        guard isImage || isVideo else { return nil }
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? Int.max) <= (isVideo ? maxVideoBytes : maxImageBytes) else { return nil }
        return resolved
    }

    static func isVideo(_ fileURL: URL) -> Bool {
        videoExtensions.contains(fileURL.pathExtension.lowercased())
    }

    /// Parses `bytes=a-b`, `bytes=a-` and `bytes=-n` against a file of `size` bytes.
    static func parseRange(_ header: String?, size: Int) -> Range<Int>? {
        guard let header, header.lowercased().hasPrefix("bytes="), size > 0 else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)..<size
        }
        guard let start = Int(parts[0]), start >= 0, start < size else { return nil }
        let end = parts[1].isEmpty ? size - 1 : min(Int(parts[1]) ?? (size - 1), size - 1)
        guard end >= start else { return nil }
        return start..<(end + 1)
    }

    static func mimeType(for fileURL: URL) -> String {
        if fileURL.pathExtension.lowercased() == "svg" { return "image/svg+xml" }
        switch fileURL.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        default: break
        }
        return UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    // MARK: WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        activeTasks.insert(id)
        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, url: nil, status: 400)
            return
        }

        if url.withoutFragment == templateURL {
            let html = PreviewTemplate.html(allowRemoteImages: allowRemoteImages, body: body, themeCSS: themeCSS,
                                         coversSafeArea: coversSafeArea)
            respond(urlSchemeTask, url: url, status: 200, mime: "text/html; charset=utf-8", data: Data(html.utf8))
            return
        }

        // KaTeX's fonts, by name only (math's stylesheet points here).
        if url.host?.lowercased() == PreviewTemplate.host, url.path.hasPrefix(KaTeXAssets.fontPath) {
            let name = String(url.path.dropFirst(KaTeXAssets.fontPath.count))
            if name.hasSuffix(".woff2"), let font = KaTeXAssets.font(named: String(name.dropLast(6))) {
                respond(urlSchemeTask, url: url, status: 200, mime: "font/woff2", data: font)
            } else {
                fail(urlSchemeTask, url: url, status: 404)
            }
            return
        }

        let allowsLocalFiles = self.allowsLocalFiles
        let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        ioQueue.async { [weak self] in
            let file = Self.servableFile(for: url, allowsLocalFiles: allowsLocalFiles)
            var data: Data?
            var range: (Range<Int>, total: Int)?
            if let file, Self.isVideo(file) {
                // Video is streamed: WebKit asks for byte ranges.
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                var requested = Self.parseRange(rangeHeader, size: size) ?? 0..<size
                requested = requested.lowerBound..<min(requested.upperBound, requested.lowerBound + Self.maxRangeChunk)
                if let handle = try? FileHandle(forReadingFrom: file) {
                    try? handle.seek(toOffset: UInt64(requested.lowerBound))
                    data = try? handle.read(upToCount: requested.count)
                    try? handle.close()
                }
                if rangeHeader != nil || requested.count < size { range = (requested, size) }
            } else if let file {
                data = try? Data(contentsOf: file, options: .mappedIfSafe)
            }
            DispatchQueue.main.async {
                guard let self, self.activeTasks.contains(id) else { return }
                if let file, let data {
                    if let range {
                        let end = range.0.lowerBound + data.count - 1
                        self.respond(urlSchemeTask, url: url, status: 206, mime: Self.mimeType(for: file), data: data,
                                     extraHeaders: ["Content-Range": "bytes \(range.0.lowerBound)-\(end)/\(range.total)",
                                                    "Accept-Ranges": "bytes"])
                    } else {
                        self.respond(urlSchemeTask, url: url, status: 200, mime: Self.mimeType(for: file), data: data,
                                     extraHeaders: Self.isVideo(file) ? ["Accept-Ranges": "bytes"] : [:])
                    }
                } else {
                    self.fail(urlSchemeTask, url: url, status: 404)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func headers(mime: String, length: Int) -> [String: String] {
        [
            "Content-Type": mime,
            "Content-Length": String(length),
            "Content-Security-Policy": PreviewTemplate.contentSecurityPolicy(allowRemoteImages: allowRemoteImages),
            "Referrer-Policy": "no-referrer",
            "X-Content-Type-Options": "nosniff",
            "X-DNS-Prefetch-Control": "off",
            "Cache-Control": "no-store",
        ]
    }

    private func respond(_ task: WKURLSchemeTask, url: URL, status: Int, mime: String, data: Data,
                         extraHeaders: [String: String] = [:]) {
        let id = ObjectIdentifier(task)
        guard activeTasks.contains(id) else { return }
        activeTasks.remove(id)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers(mime: mime, length: data.count).merging(extraHeaders) { $1 })!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private func fail(_ task: WKURLSchemeTask, url: URL?, status: Int) {
        let id = ObjectIdentifier(task)
        guard activeTasks.contains(id) else { return }
        activeTasks.remove(id)
        if let url {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers(mime: "text/plain", length: 0))!
            task.didReceive(response)
            task.didReceive(Data())
            task.didFinish()
        } else {
            task.didFailWithError(URLError(.badURL))
        }
    }
}

extension URL {
    var withoutFragment: URL {
        guard fragment != nil, var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.fragment = nil
        return components.url ?? self
    }
}
