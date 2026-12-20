# Hashmark

Hashmark is a native Markdown editor for the Mac, a reader for iPhone and iPad, and a `hashmark` command. You write in the editor and read the same file rendered beside it: tables, code, math, and diagrams. A document cannot run code. Nothing is collected, and Hashmark makes no network request of its own unless you turn remote images on.

[hashmarkmd.com](https://hashmarkmd.com)

![Hashmark in Split view, light appearance: the toolbar, the editor and the rendered preview, and the status line.](docs/images/hero-light.webp)

![The same window in the dark appearance.](docs/images/hero-dark.webp)

![Quick Look of a Markdown note, light appearance. Front matter is hidden, which is the default.](docs/screenshots/quicklook/quicklook-front-matter-off-light.png)

![Quick Look of the same note in the dark appearance, front matter still hidden.](docs/screenshots/quicklook/quicklook-front-matter-off-dark.png)

## Install

**Mac App Store.** [Hashmark](https://apps.apple.com/us/app/hashmark-markdown-editor/id6841666913) on the App Store is version 1.0. It is free for iPhone, iPad, and Mac. The Mac app requires macOS 14 or later. iPhone requires iOS 17 or later, and iPad requires iPadOS 17 or later.

**Disk image.** The notarized Developer ID build is [Hashmark 1.0.2](https://github.com/shipyard-media/hashmark/releases/tag/v1.0.2). That is a later version than the App Store listing. Open `Hashmark.dmg` and drag Hashmark to Applications. It requires macOS 14 or later.

**Homebrew.** The cask installs that same 1.0.2 disk image:

```sh
brew install --cask shipyard-media/tap/hashmark
```

Homebrew links the `hashmark` command. From the disk image, move Hashmark to Applications, open it, and choose Hashmark ▸ Install Command Line Tool…. That adds `/usr/local/bin/hashmark`, a link to the tool inside the app, and macOS asks for an administrator password. Hashmark ▸ Uninstall Command Line Tool… removes the link.

The App Store app does not include the tool. A sandboxed command started from Terminal cannot read the files it is given, so the Release build leaves it out. In that build, Hashmark ▸ Get the Command Line Tool… opens [hashmarkmd.com/cli](https://hashmarkmd.com/cli), which installs a launcher that opens files in Hashmark.

**From source.** [`project.yml`](project.yml) is the project, for XcodeGen 2.46. Do not edit `project.pbxproj` by hand. Deployment targets are macOS 14 and iOS 17.

```sh
xcodegen generate
xcodebuild -project Hashmark.xcodeproj -scheme Hashmark -configuration Release -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Release/Hashmark.app
```

The iPhone and iPad reader is the `HashmarkiOS` scheme. `Release` is the App Store app. `Direct` is the direct download: the same app, unsandboxed, with the `hashmark` command and its MCP server embedded.

```sh
xcodegen generate
xcodebuild -project Hashmark.xcodeproj -scheme Hashmark -configuration Direct -derivedDataPath build/DerivedData build
```

## Alongside other work

Hashmark runs on its own. So do these.

[exeat](https://github.com/shipyard-media/exeat) is a sandbox for AI coding agents. A local run needs no account. The only way out of the container is an allow-list proxy, and `git push` waits for your approval.

[planloop](https://github.com/shipyard-media/planloop) is a thin agent loop and its local daemon, `planloopd`. It writes each plan as Markdown under `~/Planloop/plans`. Its README says to open that file in Hashmark and leave it open: Hashmark reloads the file when planloop replaces it. Planloop can also start `hashmark mcp` from the direct download or Homebrew (Hashmark 1.0.2 or later). Each runs without the other.

[Musterbook](https://github.com/shipyard-media/musterbook) keeps memory, skills, and routines as plain Markdown you own, with flat YAML front matter, by default in `~/Musterbook`. Hashmark opens those files like any other Markdown. Front matter stays hidden until you choose View ▸ Show Front Matter, which draws it as a table. Quick Look uses the same setting.

## Features

**Mac**

- Editor (⌘1), Split (⌘2), Preview (⌘3), and Live (⌘4). Live hides Markdown syntax except on the line you are editing.
- GitHub Flavored Markdown: tables, task lists, footnotes, alerts, and emoji. Syntax-highlighted code, LaTeX math, and Mermaid diagrams.
- Paste a screenshot and it is saved next to the document. Paste from a web page, Notes, Pages, or a spreadsheet and get Markdown. Paste an AI answer with ⌘V, or start a note with File ▸ New from Clipboard (⌥⌘N).
- Edit ▸ Copy As copies rich text or HTML. Copy for AI (⇧⌘A) copies the Markdown and shows an estimated token count.
- File ▸ Import… (⇧⌘I) turns PDFs, Word documents, unprotected EPUBs, rich text, saved web pages, and images into new Markdown tabs.
- Edit tables in the preview. Focus mode, typewriter scrolling, word count, reading time, and word goals.
- Vim key bindings (⌃⌘V) and a command palette (⇧⌘P). An outline, a folder browser, and search across files.
- Quick Look and Finder thumbnails for `.md` files. On iPhone and iPad, Files shows a rendered thumbnail. Print, share, or export to PDF or HTML.
- Opens untrusted files safely. A document cannot run code, and it loads nothing from the web unless you turn on remote images.

**iPhone and iPad**

- A reader for the same files: tables, code, math, and diagrams, in light and dark, at your text size.
- Open from Files, iCloud Drive, or another app's share sheet. An outline of the headings: a sidebar on iPad, one tap away on iPhone.
- VoiceOver reads headings with their level, and math as words. Links open in the browser. Images from the web load only if you turn them on.

**Command line**

The full `hashmark` tool ships in the direct download. `hashmark file.md` opens a file. `hashmark .` opens a folder's README with the Files sidebar. `hashmark --wait` returns when the window closes, for `git config --global core.editor`. Piped input opens as a new document.

```sh
hashmark cat CHANGELOG.md
hashmark --json headings README.md
hashmark mcp
```

`hashmark cat` prints the file for the terminal. `--front-matter` shows YAML front matter, which is hidden by default. `--json` prints stats, headings, HTML, or the terminal rendering as one JSON object. `hashmark mcp` is a Model Context Protocol server on standard input and output: render, outline, stats, validate, export, and open in Hashmark. It does not use the network. Export writes only to the path you give it, and it does not replace an existing file unless the call passes `overwrite: true`. The objects and client setup are in [docs/cli-json.md](docs/cli-json.md).

![A light terminal running hashmark cat: colored headings, a table, syntax-highlighted code, task-list checkboxes, and a callout.](docs/images/cli-cat-light.webp)

![The same command in a dark terminal.](docs/images/cli-cat-dark.webp)

## Clipboard

Copy for AI (⇧⌘A) copies the Markdown and shows an estimated token count. Copy As ▸ Rich Text (⌥⇧⌘C) copies formatted text. New from Clipboard (⌥⌘N) starts a note from what you copied.

![Split view after Copy for AI, light appearance. The status line reads Copied for AI.](docs/images/editor-light.webp)

![The same window in the dark appearance.](docs/images/editor-dark.webp)

## Keyboard shortcuts

| | |
| --- | --- |
| ⌘1 / ⌘2 / ⌘3 / ⌘4 | Editor, Split, Preview, Live |
| ⌃⌘S | Show or hide the sidebar |
| ⌃⌘O / ⇧⌃⌘F | Outline / Files |
| ⌥⌘O | Open Folder |
| ⇧⌘O | Open Quickly |
| ⇧⌘P | Command palette |
| ⌥⌘N | New from Clipboard |
| ⇧⌘I | Import |
| ⇧⌘A | Copy for AI |
| ⌥⇧⌘C | Copy As ▸ Rich Text |
| ⌥⇧⌘V | Paste and Match Style |
| ⇧⌘F / ⇧⌘T | Focus mode / typewriter scrolling |
| ⌃⌘V | Vim key bindings |
| ⌘F / ⌥⌘F | Find / Find and Replace |
| ⌘P / ⇧⌘E | Print / Export as PDF |
| ⌘+ / ⌘− / ⌘0 | Text size |

## Languages

English, Spanish, French, German, Japanese, Simplified Chinese, Brazilian Portuguese, Korean, and Italian. The name Hashmark is not translated.

## Privacy

No tracking, no account, no analytics. Hashmark makes no network request of its own: images and, on the Mac, video from the web load only if you turn them on, and links you click open in your browser. A problem report includes only the app version, the system version, and the Mac model, never the document, and nothing is sent until you send it.

## Rendered HTML

Markdown can contain raw HTML, so the preview treats every document as hostile. The sanitizer rebuilds the page from an allowlist of tags and attributes. Page content cannot run JavaScript. Remote images and video load only when you turn on View ▸ Load Remote Images & Video. Clicked web links open in your browser. Quick Look runs in a sandboxed extension with the same renderer, and it does not touch the network.

## License

[Apache License 2.0](LICENSE).
