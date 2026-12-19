import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var browser: DocumentBrowserViewController? { window?.rootViewController as? DocumentBrowserViewController }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = DocumentBrowserViewController()
        // The whole scene, not just the window: a window override doesn't reach the sidebar's bar.
        if let style = TestHooks.interfaceStyle { scene.traitOverrides.userInterfaceStyle = style }
        window.makeKeyAndVisible()
        self.window = window
        if TestHooks.reopensLastDocument {
            if let last = LastOpenDocument.url() { browser?.presentDocument(at: last) }
        } else if let sample = TestHooks.sampleDocumentURL() {
            browser?.presentDocument(at: sample, animated: false, mode: TestHooks.initialMode)
        } else if connectionOptions.urlContexts.isEmpty, !isUITest || TestHooks.restoresLastDocument, let last = LastOpenDocument.url(onlyWhileOpen: true, holdingAccess: true) {
            // Relaunched with a document open: open it again.
            browser?.presentDocument(at: last, animated: false)
        } else if let context = connectionOptions.urlContexts.first {
            open(context)
        }
    }

    /// UI tests launch the app themselves and expect the browser or the sample, not a document
    /// an earlier test left open.
    private var isUITest: Bool {
        ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("HASHMARK_UITEST_") }
    }

    /// A document sent from another app (share sheet, "Open in Hashmark") or tapped in Files.
    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let context = contexts.first { open(context) }
    }

    private func open(_ context: UIOpenURLContext) {
        guard context.url.isFileURL, let browser else { return }
        browser.revealDocument(at: context.url, importIfNeeded: !context.options.openInPlace) { url, error in
            if let url { browser.presentDocument(at: url) } else { browser.showOpenError(error) }
        }
    }
}
