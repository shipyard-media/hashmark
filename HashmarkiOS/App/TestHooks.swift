import UIKit

/// Launch-environment hooks for the UI tests (never set in normal use).
enum TestHooks {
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

    /// `HASHMARK_UITEST_APPEARANCE=dark|light`.
    static var interfaceStyle: UIUserInterfaceStyle? {
        switch ProcessInfo.processInfo.environment["HASHMARK_UITEST_APPEARANCE"] {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }
}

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
