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
    /// The path the bookmark was made from. A bookmark can fail to resolve after a
    /// relaunch even though the file is still there; the path reopens a file inside
    /// the container, and a file outside it only if that path is still readable.
    private static let pathKey = "lastOpenDocumentPath"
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
            let data = try? url.bookmarkData()
            generationLock.lock()
            defer { generationLock.unlock() }
            guard started == generation else { return }
            if let data { UserDefaults.standard.set(data, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.set(url.path, forKey: pathKey)
            UserDefaults.standard.set(true, forKey: openKey)
            if data != nil {
                note("remembered open document", url)
            } else {
                note("couldn't make a bookmark; remembered the open document's path", url)
            }
        }
    }

    /// The document was closed: the next launch shows the browser, and the bookmark is removed.
    /// (In UI-test launches the bookmark stays, so the test hook can reopen the closed document.)
    static func forget() {
        generationLock.lock()
        generation += 1
        UserDefaults.standard.set(false, forKey: openKey)
        if !isUITest {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: pathKey)
        }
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
        let path = UserDefaults.standard.string(forKey: pathKey)
        generationLock.unlock()
        if onlyWhileOpen, !stillOpen {
            note("the remembered document was closed; showing the browser")
            return nil
        }
        guard data != nil || path != nil else {
            note("no remembered document")
            return nil
        }
        let resolved: (url: URL, stale: Bool)?
        if let data {
            do {
                resolved = try resolve(data)
            } catch {
                note("the remembered document's bookmark didn't resolve (\(error.localizedDescription))")
                resolved = nil
            }
        } else {
            resolved = nil
        }
        let url: URL
        let stale: Bool
        if let resolved {
            url = resolved.url
            stale = resolved.stale
        } else if let path {
            // The bookmark is missing or would not resolve. The path is enough when the file is still readable.
            url = URL(fileURLWithPath: path)
            stale = true
            note("using the remembered document's path", url)
        } else {
            if let data { discardBookmark(data) }
            return nil
        }
        // Access first: a file outside the container may not appear to exist without it.
        let accessing = startAccess(url)
        let exists = fileExists(url)
        note("remembered document, exists: \(exists), stale bookmark: \(stale), security-scoped: \(accessing)", url)
        if exists, stale, let fresh = try? url.bookmarkData() {
            generationLock.lock()
            if data == nil || UserDefaults.standard.data(forKey: key) == data {
                UserDefaults.standard.set(fresh, forKey: key)
                UserDefaults.standard.set(url.path, forKey: pathKey)
            }
            generationLock.unlock()
        }
        if !exists {
            if let data { discardBookmark(data) }
            else { discardPath(path) }
        }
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
        if UserDefaults.standard.data(forKey: key) == data {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: pathKey)
        }
    }

    private static func discardPath(_ path: String?) {
        generationLock.lock()
        defer { generationLock.unlock() }
        if UserDefaults.standard.string(forKey: pathKey) == path {
            UserDefaults.standard.removeObject(forKey: pathKey)
        }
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
