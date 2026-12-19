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
        thumbnailLog.notice("provider started, process age \(Self.processAge ?? -1, format: .fixed(precision: 2), privacy: .public) s")
    }

    /// Seconds since this process was launched (nil if the system does not say).
    static var processAge: TimeInterval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        return Date().timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(started.tv_sec) + TimeInterval(started.tv_usec) / 1_000_000))
    }

    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        let entered = ProcessInfo.processInfo.systemUptime
        let age = Self.processAge
        // The deadline is the first thing armed: before the file is read, and on a queue the render can't block.
        let budget = ThumbnailDeadline<QLThumbnailReply>.budget(deadline: 10, processAge: age)
        thumbnailLog.notice("THUMB-TIMING requested, \(Int(request.maximumSize.width), privacy: .public) pt, process age \(age ?? -1, format: .fixed(precision: 2), privacy: .public) s, deadline \(budget, format: .fixed(precision: 2), privacy: .public) s")
        func since() -> String { String(format: "%.2f", ProcessInfo.processInfo.systemUptime - entered) }
        let size = request.maximumSize
        let scale = request.scale
        let url = request.fileURL
        let start = StartBox()
        // Whatever the snapshot is doing (WebKit still launching, a page that never commits), Files gets
        // an answer by the deadline: the plain-text fallback. The deadline's own answer is "no image",
        // which is turned into that fallback here.
        let answer = ThumbnailDeadline<QLThumbnailReply>(deadline: budget) { reply in
            if let reply {
                thumbnailLog.notice("THUMB-TIMING answered with the page after \(since(), privacy: .public) s")
                handler(reply, nil)
            } else {
                thumbnailLog.notice("THUMB-TIMING deadline: plain-text fallback after \(since(), privacy: .public) s")
                let markdown = start.value ?? ((try? IOSQuickLookPage.markdownStart(of: url, characters: 2_000)) ?? "")
                handler(Self.reply(image: nil, markdown: markdown, size: size), nil)
            }
        }
        let markdown: String
        do {
            markdown = try IOSQuickLookPage.markdownStart(of: url, characters: 2_000)
        } catch {
            answer.cancel()
            handler(nil, error)
            return
        }
        start.value = markdown
        thumbnailLog.notice("THUMB-TIMING start of the file read after \(since(), privacy: .public) s")
        let html = IOSQuickLookPage.html(
            markdown: markdown,
            title: url.deletingPathExtension().lastPathComponent,
            eagerMathLimit: 0
        )
        DispatchQueue.main.async {
            thumbnailLog.notice("THUMB-TIMING main queue reached after \(since(), privacy: .public) s")
            IOSQuickLookPage.snapshot(html: html, size: size, scale: scale, appearance: .light) { image in
                thumbnailLog.notice("THUMB-TIMING snapshot \(image == nil ? "failed" : "done", privacy: .public) after \(since(), privacy: .public) s")
                answer.finish(Self.reply(image: image, markdown: markdown, size: size))
            }
        }
    }
}

/// The start of the note, once it has been read (the deadline's fallback uses it).
private final class StartBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return text }
        set { lock.lock(); text = newValue; lock.unlock() }
    }
}
