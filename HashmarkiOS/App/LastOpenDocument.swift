import Foundation
import os

/// The document that was open, so a relaunch (the app quit or was ended by the system while a
/// document was showing) opens it again, as iPad apps are expected to. Kept as a bookmark, and
/// used only while the document is open: closing it forgets it. A file that is gone is forgotten too.
///
/// A document picked in Files, iCloud Drive or another provider is outside the app's container:
/// its bookmark resolves to a security-scoped URL. Access is started before the file is looked at
/// (without it the file may not appear to exist), a stale bookmark is made again while access is
/// held, and for a restore the access is handed to the document, which stops it when it closes.
enum LastOpenDocument {
    private static let key = "lastOpenDocumentBookmark"
    private static let log = Logger(subsystem: "com.toddw.Hashmark", category: "open")
    private static let openKey = "lastDocumentStillOpen"

    /// Bookmarks are made off the main thread: bookmarkData can touch the file system.
    private static let queue = DispatchQueue(label: "com.toddw.Hashmark.lastOpenDocument", qos: .utility)
    /// Counts remembers and forgets, so a bookmark that finishes late doesn't undo a newer one.
    private static var generation = 0
    private static let generationLock = NSLock()

    /// How a URL's security scope is entered and left, and how a file is looked for (tests replace them).
    static var startAccess: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    static var stopAccess: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    static var fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    static var resolve: (Data) throws -> (url: URL, stale: Bool) = { data in
        var stale = false
        let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    /// A restored document's URL whose access is held, for the document to take over (takeHeldAccess).
    private static var heldAccess: URL?

    private static var isUITest: Bool {
        ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("HASHMARK_UITEST_") }
    }

    /// The document is showing: remember it. The bookmark is made on a utility queue, and the
    /// bookmark and the open flag are written together when it's done.
    static func remember(_ url: URL) {
        generationLock.lock()
        generation += 1
        let started = generation
        generationLock.unlock()
        queue.async {
            do {
                let data = try url.bookmarkData()
                generationLock.lock()
                defer { generationLock.unlock() }
                guard started == generation else { return }
                UserDefaults.standard.set(data, forKey: key)
                UserDefaults.standard.set(true, forKey: openKey)
                note("remembered open document", url)
            } catch {
                note("couldn't remember the open document (\(error.localizedDescription))", url)
            }
        }
    }

    /// The document was closed: the next launch shows the browser, and the bookmark is removed.
    /// (In UI-test launches the bookmark stays, so the test hook can reopen the closed document.)
    static func forget() {
        generationLock.lock()
        generation += 1
        UserDefaults.standard.set(false, forKey: openKey)
        if !isUITest { UserDefaults.standard.removeObject(forKey: key) }
        generationLock.unlock()
    }

    /// The remembered document, if there is one and its file is still there. With
    /// onlyWhileOpen, nil too once the document was closed. With holdingAccess (a restore), the
    /// security-scoped access started to look at the file is kept for the document to take over.
    static func url(onlyWhileOpen: Bool = false, holdingAccess: Bool = false) -> URL? {
        // Both read under the lock they're written under, so they're never seen half written.
        generationLock.lock()
        let stillOpen = UserDefaults.standard.bool(forKey: openKey)
        let data = UserDefaults.standard.data(forKey: key)
        generationLock.unlock()
        if onlyWhileOpen, !stillOpen {
            note("the remembered document was closed; showing the browser")
            return nil
        }
        guard let data else {
            note("no remembered document")
            return nil
        }
        guard let (url, stale) = try? resolve(data) else {
            note("the remembered document's bookmark didn't resolve")
            discardBookmark(data)
            return nil
        }
        // Access first: a file outside the container may not appear to exist without it.
        let accessing = startAccess(url)
        let exists = fileExists(url)
        note("remembered document, exists: \(exists), stale bookmark: \(stale), security-scoped: \(accessing)", url)
        if exists, stale, let fresh = try? url.bookmarkData() {
            generationLock.lock()
            if UserDefaults.standard.data(forKey: key) == data { UserDefaults.standard.set(fresh, forKey: key) }
            generationLock.unlock()
        }
        if !exists { discardBookmark(data) }
        if exists, holdingAccess, accessing {
            if let previous = heldAccess { stopAccess(previous) }
            heldAccess = url
        } else if accessing {
            stopAccess(url)
        }
        return exists ? url : nil
    }

    /// Whether access to url was held by a restore: then the caller owns it (and stops it later).
    static func takeHeldAccess(for url: URL) -> Bool {
        guard let held = heldAccess, held.standardizedFileURL == url.standardizedFileURL else { return false }
        heldAccess = nil
        return true
    }

    /// Drops a bookmark that doesn't lead to a document any more. Only the one that was read: a
    /// newer bookmark (and the open flag that goes with it) may have been written meanwhile.
    private static func discardBookmark(_ data: Data) {
        generationLock.lock()
        defer { generationLock.unlock() }
        if UserDefaults.standard.data(forKey: key) == data { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Logs what the open path did. File paths are public only in UI-test launches (CI reads them).
    static func note(_ message: String, _ url: URL? = nil) {
        guard let url else { return log.notice("\(message, privacy: .public)") }
        if isUITest {
            log.notice("\(message, privacy: .public): \(url.path, privacy: .public)")
        } else {
            log.notice("\(message, privacy: .public): \(url.path, privacy: .private)")
        }
    }
}
