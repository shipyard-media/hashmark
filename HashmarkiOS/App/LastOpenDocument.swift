import Foundation
import os

/// The document that was open, so a relaunch (the app quit or was ended by the system while a
/// document was showing) opens it again, as iPad apps are expected to. Kept as a bookmark, and
/// used only while the document is open: closing it forgets it. A file that is gone is forgotten too.
enum LastOpenDocument {
    private static let key = "lastOpenDocumentBookmark"
    private static let log = Logger(subsystem: "com.toddw.Hashmark", category: "open")
    private static let openKey = "lastDocumentStillOpen"

    /// Bookmarks are made off the main thread: bookmarkData can touch the file system.
    private static let queue = DispatchQueue(label: "com.toddw.Hashmark.lastOpenDocument", qos: .utility)
    /// Counts remembers and forgets, so a bookmark that finishes late doesn't undo a newer one.
    private static var generation = 0
    private static let generationLock = NSLock()

    /// The document is showing: remember it. The open flag is set at once; the bookmark is made on
    /// a utility queue and written when it's done.
    static func remember(_ url: URL) {
        generationLock.lock()
        generation += 1
        let started = generation
        generationLock.unlock()
        UserDefaults.standard.set(true, forKey: openKey)
        queue.async {
            do {
                let data = try url.bookmarkData()
                generationLock.lock()
                defer { generationLock.unlock() }
                guard started == generation else { return }
                UserDefaults.standard.set(data, forKey: key)
                log.notice("remembered open document \(url.path, privacy: .public)")
            } catch {
                log.notice("couldn't remember \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The document was closed: the next launch shows the browser. The bookmark itself stays, so
    /// the UI-test hook can reopen the document that was closed.
    static func forget() {
        generationLock.lock()
        generation += 1
        generationLock.unlock()
        UserDefaults.standard.set(false, forKey: openKey)
    }

    /// The remembered document, if there is one and its file is still there. With
    /// onlyWhileOpen, nil too once the document was closed.
    static func url(onlyWhileOpen: Bool = false) -> URL? {
        if onlyWhileOpen, !UserDefaults.standard.bool(forKey: openKey) {
            log.notice("the remembered document was closed; showing the browser")
            return nil
        }
        guard let data = UserDefaults.standard.data(forKey: key) else {
            log.notice("no remembered document")
            return nil
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else {
            log.notice("the remembered document's bookmark didn't resolve")
            discardBookmark(data)
            return nil
        }
        let exists = FileManager.default.fileExists(atPath: url.path)
        log.notice("remembered document \(url.path, privacy: .public), exists: \(exists, privacy: .public), stale bookmark: \(stale, privacy: .public)")
        if !exists { discardBookmark(data) }
        return exists ? url : nil
    }

    /// Drops a bookmark that doesn't lead to a document any more. Only the one that was read: a
    /// newer bookmark (and the open flag that goes with it) may have been written meanwhile.
    private static func discardBookmark(_ data: Data) {
        generationLock.lock()
        defer { generationLock.unlock() }
        if UserDefaults.standard.data(forKey: key) == data { UserDefaults.standard.removeObject(forKey: key) }
    }

    static func note(_ message: String) {
        log.notice("\(message, privacy: .public)")
    }
}
