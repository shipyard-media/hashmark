import HashmarkCore
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Mermaid diagrams are drawn (in a hidden, locked-down web view) rather than shown as code.
        DiagramCache.shared.isRenderingAvailable = true
        if MainThreadWatchdog.isUITest { MainThreadWatchdog.shared.start() }
        return true
    }

    /// The menu bar (iPad): File ▸ Save (⌘S), View ▸ Edit, Split, Preview (⌘1–3), Format ▸ Bold,
    /// Italic, Link (⌘B, ⌘I, ⌘K). Find (⌘F, ⌘G, ⇧⌘G) is the system's Edit ▸ Find; the editor and
    /// the preview answer it.
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        let commands = ReaderViewController.documentKeyCommands()
        builder.insertChild(UIMenu(options: .displayInline, children: [commands[0]]), atEndOfMenu: .file)
        builder.insertChild(UIMenu(options: .displayInline, children: Array(commands.dropFirst())), atStartOfMenu: .view)
        // Format ▸ Bold, Italic, Link (⌘B, ⌘I, ⌘K), written as Markdown, in place of the system's
        // rich-text Bold, Italic, Underline.
        builder.remove(menu: .textStyle)
        builder.insertChild(UIMenu(options: .displayInline, children: MarkdownEditorView.formatKeyCommands()), atStartOfMenu: .format)
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    }
}
