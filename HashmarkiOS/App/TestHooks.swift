import UIKit

/// Launch-environment hooks for the UI tests (never set in normal use).
enum TestHooks {
    /// Tests: scripts added to every reader page at document start (in the app's content world).
    nonisolated(unsafe) static var pageScripts: [String] = []

    /// `HASHMARK_UITEST_SAMPLE=1`: open a sample document at launch instead of the browser.
    static func sampleDocumentURL() -> URL? {
        guard ProcessInfo.processInfo.environment["HASHMARK_UITEST_SAMPLE"] == "1" else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Sample.md")
        try? Data(ReaderSample.markdown.utf8).write(to: url)
        return url
    }

    /// `HASHMARK_UITEST_SCROLL=<heading anchor>`: once the page is shown, scroll to that heading.
    static var scrollAnchor: String? { ProcessInfo.processInfo.environment["HASHMARK_UITEST_SCROLL"] }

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
