import UIKit

#if DEBUG
/// Launch-environment hooks for the UI tests (never set in normal use). Debug builds only: the
/// UI tests run the Debug app, and a Release build has none of this (the stub below).
enum TestHooks {
    /// Tests: scripts added to every reader page at document start (in the app's content world).
    nonisolated(unsafe) static var pageScripts: [String] = []

    /// `HASHMARK_UITEST_SAMPLE=1`: open a sample document at launch instead of the browser, written
    /// fresh. `HASHMARK_UITEST_SAMPLE=reopen`: open the sample as the last run left it (written only if
    /// it isn't there), so the end-to-end tests can check that an edit was saved.
    static func sampleDocumentURL() -> URL? {
        let value = ProcessInfo.processInfo.environment["HASHMARK_UITEST_SAMPLE"]
        guard value == "1" || value == "reopen" else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Sample.md")
        if value == "1" || !FileManager.default.fileExists(atPath: url.path) {
            try? Data(ReaderSample.markdown.utf8).write(to: url)
        }
        return url
    }

    /// `HASHMARK_UITEST_MODE=edit|split|preview`: the sample opens in that mode.
    static var initialMode: DocumentMode {
        switch ProcessInfo.processInfo.environment["HASHMARK_UITEST_MODE"] {
        case "edit": return .edit
        case "split": return .split
        default: return .preview
        }
    }

    /// `HASHMARK_UITEST_FORMATTING_BAR=1`: the formatting bar even with a hardware keyboard (the
    /// simulator's Mac keyboard), so the UI tests can use it.
    static var showsFormattingBar: Bool { ProcessInfo.processInfo.environment["HASHMARK_UITEST_FORMATTING_BAR"] == "1" }

    /// `HASHMARK_UITEST_SCROLL=<heading anchor>`: once the page is shown, scroll to that heading.
    static var scrollAnchor: String? { ProcessInfo.processInfo.environment["HASHMARK_UITEST_SCROLL"] }

    /// `HASHMARK_UITEST_OPEN_NEW=1`: reopen the document that was open (or the new one the browser
    /// imported), by the bookmark the app keeps (LastOpenDocument), even after it was closed. The
    /// browser's Recents doesn't list a new document on every CI run, and its folder view stays
    /// empty there.
    static var reopensLastDocument: Bool { ProcessInfo.processInfo.environment["HASHMARK_UITEST_OPEN_NEW"] == "1" }

    /// `HASHMARK_UITEST_RESTORE=1`: a UI-test launch restores the document that was open, as a
    /// normal launch does (UI-test launches otherwise start at the browser or the sample).
    static var restoresLastDocument: Bool { ProcessInfo.processInfo.environment["HASHMARK_UITEST_RESTORE"] == "1" }

    /// `HASHMARK_UITEST_CARET=end`: the caret starts at the end of the text (and the editor takes the
    /// keyboard focus when it's shown), so a test types at the end without a tap or a ⌘↓, which a
    /// simulator without a hardware keyboard doesn't deliver.
    static var caretAtEnd: Bool { ProcessInfo.processInfo.environment["HASHMARK_UITEST_CARET"] == "end" }

    /// Posted by a UI test (CFNotificationCenter, Darwin: it crosses from the test runner into the
    /// app) to put the keyboard focus in the editor with the caret at the end, as the launch hook
    /// does. UI tests only: observed only when HASHMARK_UITEST_CARET=end.
    static let focusEditorAtEnd = "com.toddw.Hashmark.uitest.focusEditorAtEnd"

    /// `HASHMARK_UITEST_SECOND=<marker>`: typing the marker in the editor opens a second document
    /// (Second.md) over the one being edited, as "Open in Hashmark" from Files does.
    static var opensSecondDocumentMarker: String? { ProcessInfo.processInfo.environment["HASHMARK_UITEST_SECOND"] }
    static let openSecondDocument = Notification.Name("HashmarkUITestOpenSecondDocument")
    static var secondDocumentRequested = false

    /// Launched by a UI test (any HASHMARK_UITEST_ variable).
    static let isUITest = ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("HASHMARK_UITEST_") }

    /// `HASHMARK_UITEST_FAIL_SAVES=1`: every save fails until Keep Editing is chosen in the
    /// save-failed alert, so a test can check that the document stays open and saves afterwards.
    static var savesFail = ProcessInfo.processInfo.environment["HASHMARK_UITEST_FAIL_SAVES"] == "1"

    /// `HASHMARK_UITEST_NO_AUTOSAVE=1`: autosave saves nothing, so an edit reaches the disk only through
    /// a save or a close, and a test can tell which one did it.
    static var noAutosave: Bool { ProcessInfo.processInfo.environment["HASHMARK_UITEST_NO_AUTOSAVE"] == "1" }

    /// `HASHMARK_UITEST_APPEARANCE=dark|light`.
    static var interfaceStyle: UIUserInterfaceStyle? {
        switch ProcessInfo.processInfo.environment["HASHMARK_UITEST_APPEARANCE"] {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

}
#else
/// Release: no test hooks. The values the app reads are fixed, and the hooks that post or observe
/// notifications aren't compiled at all.
enum TestHooks {
    static var pageScripts: [String] { [] }
    static func sampleDocumentURL() -> URL? { nil }
    static var initialMode: DocumentMode { .preview }
    static var showsFormattingBar: Bool { false }
    static var scrollAnchor: String? { nil }
    static var reopensLastDocument: Bool { false }
    static var restoresLastDocument: Bool { false }
    static var caretAtEnd: Bool { false }
    static let isUITest = false
    static var savesFail = false
    static var interfaceStyle: UIUserInterfaceStyle? { nil }
}
#endif

/// A document with every kind of content the reader draws.
enum ReaderSample {
    static let markdown = #"""
    # Tidepool

    A small library for reading tide tables. This sample shows what the reader draws.

    ## Install

    1. Add the package.
    2. Import `Tidepool`.

    - [x] Tables
    - [ ] Charts

    ## Usage

    Load a station's table and ask for the next high tide:

    ```swift
    let station = try Station(id: "TP-001")
    let next = station.nextHighTide()
    print(next.height)
    ```

    ## Tides

    | Time | Height |
    | --- | ---: |
    | 06:12 | 1.8 m |
    | 12:40 | 0.3 m |

    ```swift
    let tide = Tide(height: 1.8)
    print(tide.height)
    ```

    ## Maths

    The range is $h_{max} - h_{min}$, and

    $$
    h(t) = A \cos\left(\frac{2\pi t}{T}\right)
    $$

    ## Flow

    ```mermaid
    graph LR
      Read --> Parse --> Draw
    ```

    > [!TIP]
    > Tap the outline button to jump to a heading.

    ### Links

    See the [project page](https://example.com/tidepool).

    ## Changelog

    - **1.2**: charts for a week of tides.
    - **1.1**: heights in feet or metres.
    - **1.0**: first release.

    ## Stations

    Every station has an id, a name and the datum its heights are measured from.

    | Id | Station | Datum |
    | --- | --- | --- |
    | TP-001 | Kelp Point | Chart datum |
    | TP-002 | Gull Reef | Chart datum |
    | TP-003 | Driftwood Bay | Mean low water |
    | TP-004 | Lantern Cove | Chart datum |
    | TP-005 | Saltmarsh Inlet | Mean low water |
    | TP-006 | Heron Spit | Chart datum |

    Heights are in metres unless you ask for feet.

    ## License

    MIT. The tide tables are the ones you load.
    """#
}
