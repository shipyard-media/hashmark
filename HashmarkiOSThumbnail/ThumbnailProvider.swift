import HashmarkCore
import OSLog
import QuickLookThumbnailing
import UIKit

/// `log stream --predicate 'subsystem == "com.toddw.Hashmark.Thumbnail"'` shows each request.
let thumbnailLog = Logger(subsystem: "com.toddw.Hashmark.Thumbnail", category: "thumbnail")

/// Files thumbnails for Markdown: the start of the rendered page, always light like the Mac's.
/// Files keeps a thumbnail when the appearance changes, so one drawn dark stays dark in Light Mode.
/// The icon is the first 2,000 characters. Rendering 8,000 characters of a 1 MB file peaked
/// at 23.6 MB in this extension. The published thumbnail jetsam cap is about 32 MB.
/// How long Files waits for a thumbnail at most, launch included.
final class ThumbnailProvider: QLThumbnailProvider {
    /// The rendered page, or the plain-text fallback when there is no image.
    static func reply(image: UIImage?, markdown: String, size: CGSize) -> QLThumbnailReply {
        QLThumbnailReply(contextSize: size, currentContextDrawing: {
            if let image {
                image.draw(in: CGRect(origin: .zero, size: size))
            } else {
                IOSQuickLookPage.drawPlain(markdown, in: CGRect(origin: .zero, size: size))
            }
            return true
        })
    }

    override init() {
        super.init()
        thumbnailLog.notice("provider started")
    }

    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        thumbnailLog.notice("thumbnail requested, \(Int(request.maximumSize.width), privacy: .public) pt")
        let markdown: String
        do {
            markdown = try IOSQuickLookPage.markdownStart(of: request.fileURL, characters: 2_000)
        } catch {
            handler(nil, error)
            return
        }
        let html = IOSQuickLookPage.html(
            markdown: markdown,
            title: request.fileURL.deletingPathExtension().lastPathComponent,
            eagerMathLimit: 0
        )
        let size = request.maximumSize
        let scale = request.scale
        // Whatever the snapshot is doing (WebKit still launching, a page that never commits), Files gets
        // an answer by the deadline, counted from the request: the plain-text fallback. The deadline's own
        // answer is "no image", which is turned into that fallback here (it used to be sent as no reply at all).
        let answer = ThumbnailDeadline<QLThumbnailReply>(deadline: 10) { reply in
            handler(reply ?? Self.reply(image: nil, markdown: markdown, size: size), nil)
        }
        DispatchQueue.main.async {
            IOSQuickLookPage.snapshot(html: html, size: size, scale: scale, appearance: .light) { image in
                answer.finish(Self.reply(image: image, markdown: markdown, size: size))
            }
        }
    }
}
