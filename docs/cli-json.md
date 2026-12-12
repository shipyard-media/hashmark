# `hashmark --json` and `hashmark mcp`

`--json` goes before the subcommand. Success is one JSON object on standard output. Failure is
one JSON object on standard error. The exit code is the same with or without `--json`.

Objects are pretty-printed, with keys sorted, and end with a newline. Field names are the
contract. `null` is JSON null.

```sh
hashmark --json stats README.md
hashmark --json headings README.md
hashmark --json html --page README.md
hashmark --json cat --width 80 README.md
```

## Getting the command

The full `hashmark` tool described here comes with the **direct download** of Hashmark, signed
with Developer ID and notarized, outside the App Store:

```sh
brew install --cask shipyard-media/tap/hashmark
```

Homebrew links `hashmark` into its `bin` folder. Or download `Hashmark.dmg` from
[GitHub Releases](https://github.com/shipyard-media/hashmark/releases), drag Hashmark to
Applications, open it, and choose Hashmark ▸ Install Command Line Tool…, which links
`/usr/local/bin/hashmark` to the tool inside the app (`Contents/Helpers/hashmark`, so it updates
with the app; macOS asks for an administrator password). If you installed the launcher script
below into `/usr/local/bin`, the link replaces it; with Homebrew, remove it first
(`rm /usr/local/bin/hashmark`).

The App Store app doesn't include the tool. That app is sandboxed, and App Store review requires
every program inside it to be sandboxed too; a sandboxed command started from Terminal (or by
git, or by an MCP client) can't read the files it's given. With the App Store app there is a
small launcher instead: `cli/hashmark`, a shell script that opens files in Hashmark
(`open -a Hashmark`). Hashmark ▸ Get the Command Line Tool… opens
[hashmarkmd.com/cli](https://hashmarkmd.com/cli), which installs it with
`curl -fsSL https://hashmarkmd.com/install-cli.sh | sh` (`cli/install-cli.sh`: `/usr/local/bin`
if writable, otherwise `~/.local/bin`, never sudo). The site serves copies of both files from
the `gh-pages` branch; change them here first.

From this repository, the `Direct` configuration builds the direct download (unsandboxed app,
embedded tool); [docs/sandbox.md](sandbox.md#the-hashmark-command-and-hashmark-mcp) explains
the difference:

```sh
xcodegen generate
xcodebuild -project Hashmark.xcodeproj -scheme Hashmark -configuration Direct -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Direct/Hashmark.app
```

`scripts/release-direct.sh` makes the signed, notarized `Hashmark.dmg` (`--help` lists what it
needs); `.github/workflows/release.yml` runs it for a `v*` tag.

## Success objects

Every success object has `"ok": true` and a `"command"` string.

### open

`hashmark [--json] [--wait] [<file|folder> …]` and piped input.

```json
{
  "command": "open",
  "ok": true,
  "paths": ["README.md"],
  "stdin": false,
  "wait": false
}
```

`paths` is the files or folders that were opened (absolute paths). `stdin` is true when the
document came from a pipe or `-`. `wait` is true when `--wait` was set. Without `--json`, a
successful open prints nothing.

### cat

`hashmark [--json] cat [--color=auto|always|never] [--no-color] [--width N] [--front-matter] [<file>]`

```json
{
  "command": "cat",
  "ok": true,
  "styled": false,
  "text": "One\n",
  "width": 80
}
```

`text` is the terminal rendering (the same bytes the command prints without `--json`). `styled`
is whether that text contains ANSI styling. `width` is the wrap width, or `null` when the output
is not wrapped (a pipe, unless `--width` is set).

### headings

`hashmark [--json] headings [<file>]`

```json
{
  "command": "headings",
  "headings": [
    {"anchor": "one", "level": 1, "line": 1, "title": "One"}
  ],
  "ok": true
}
```

`level` is 1–6. `line` is the 1-based source line. `anchor` is the heading's HTML id. Without
`--json`, each heading is one line: `<line><tab><indent><marks> <title>`.

### stats

`hashmark [--json] stats [<file>]`

```json
{
  "characters": 11,
  "command": "stats",
  "ok": true,
  "reading_minutes": 1,
  "words": 2,
  "words_per_minute": 230
}
```

`words` uses the status-bar rule: markdown marks are not words, and neither are link or image
targets. `characters` is the Swift character count of the decoded text. `reading_minutes` is
`words / 230`, rounded up, and `0` for an empty document. `words_per_minute` is always `230`.

### html

`hashmark [--json] html [--front-matter] [--page] [<file>]`

```json
{
  "command": "html",
  "html": "<h1 data-line=\"1\" id=\"one\">One</h1>\n",
  "ok": true,
  "page": false
}
```

`html` is a sanitized fragment. With `--page` it is a self-contained page (`page` is then
`true`): math fonts inside it, scripts forbidden, nothing loaded from outside it. `--front-matter` includes YAML front matter; it is hidden by
default.

### version

`hashmark [--json] --version`

```json
{"command": "version", "ok": true, "version": "1.1"}
```

`version` is the app's short version, or `"unknown"` when the app cannot be found.

### help

`hashmark [--json] --help`

```json
{"command": "help", "ok": true, "text": "Usage:\n  hashmark …"}
```

`text` is the full help text.

### mcp

`hashmark mcp` does not print a `--json` success object. It speaks JSON-RPC on standard input
and output. See [MCP](#mcp).

## Errors

```json
{
  "error": {"code": "needs_input", "message": "cat needs a file (or piped input)"},
  "ok": false
}
```

`code` is stable. `message` is the same sentence the command prints without `--json` (without
the `hashmark: ` prefix).

| `code` | Exit | When |
| --- | --- | --- |
| `unknown_option` | 64 | An option the command does not have (`--json` after the subcommand counts). |
| `missing_value` | 64 | `--width` with no number. |
| `invalid_value` | 64 | `--color=sometimes`, or `--width` below 20 or not an integer. |
| `too_many_files` | 64 | `cat`, `headings`, `stats`, or `html` given more than one file. |
| `stdin_with_files` | 64 | `-` together with file paths. |
| `needs_input` | 64 | `cat`, `headings`, `stats`, or `html` with no file and no pipe. |
| `usage` | 64 | A usage failure that is not one of the codes above. |
| `no_input` | 66 | The file or folder does not exist, or cannot be read. |
| `unavailable` | 69 | Hashmark.app cannot be found, or the running app did not answer an open. |
| `spool_failed` | 1 | Piped input for an open could not be stored for the app. |
| `open_failed` | 1 | The app acknowledged an open and reported an error. |
| `error` | 1 | Any other failure. |

Exit codes: 0 success, 64 usage (`EX_USAGE`), 66 no input (`EX_NOINPUT`), 69 unavailable
(`EX_UNAVAILABLE`), 1 any other failure.

## MCP

`hashmark mcp` is a Model Context Protocol server on standard input and output: JSON-RPC 2.0,
one message per line. It handles `initialize`, `ping`, `tools/list` and `tools/call`, answers
requests in order, and never answers a notification (a message without an `id`, which is also
never run). It speaks protocol `2025-06-18`, `2025-03-26` and `2024-11-05`, answering with the
client's version when it's one of these. It stops at the end of its input.

What the tools may do:

- `render_markdown`, `render_html`, `outline`, `stats` and `validate` only read: a document
  given as `markdown` (text) or `path` (a file), never both.
- `export_html` and `export_pdf` write one file, at the `output` path the caller gives: it must
  have the right extension (`.html`, `.pdf`), its folder must exist, it can't be the document
  itself, and an existing file is never replaced unless `overwrite` is true.
- `open_in_hashmark` opens a file or folder in the Hashmark app.

No tool uses the network. `tools/list` marks each one with MCP's hints (`readOnlyHint`,
`destructiveHint: false`, `openWorldHint: false`). Paths may be absolute, `~/…`, or relative to
the server's working directory. A document may be up to 64 MB.

The Mermaid check in `validate` runs in a hidden web view inside the `hashmark` process (no
window, no Dock icon), with the app's copy of Mermaid. `export_pdf` and `open_in_hashmark` ask
the Hashmark app (launched if needed; for an export, in the background and without a window).

Point the client at the `hashmark` command from the direct download (see
[Getting the command](#getting-the-command)); the launcher script for the App Store app has no
MCP server. The examples use `/usr/local/bin/hashmark`; with Homebrew on Apple silicon it's
`/opt/homebrew/bin/hashmark` (`which hashmark` shows it).

### Claude Desktop

`~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "hashmark": {
      "command": "/usr/local/bin/hashmark",
      "args": ["mcp"]
    }
  }
}
```

### Codex

`~/.codex/config.toml`:

```toml
[mcp_servers.hashmark]
command = "/usr/local/bin/hashmark"
args = ["mcp"]
```

### Results and errors

A tool's result is one JSON object as text, the same object `--json` prints, with `isError`
false. A tool that fails has `isError` true and the error object:
`{"ok":false,"error":{"code":"…","message":"…"}}`.

| Code | When |
| --- | --- |
| `invalid_arguments` | a missing, unknown or wrongly typed argument; both `markdown` and `path`; a bad `output` |
| `no_input` | no file (or a folder) at `path` |
| `not_text` | the file isn't text in an encoding Hashmark reads |
| `too_large` | the file is over 64 MB |
| `output_exists` | a file is already at `output` and `overwrite` isn't true |
| `write_failed` | `export_html` couldn't write `output` |
| `export_failed` | the app couldn't make the PDF |
| `open_failed` | the app couldn't open the file |
| `unavailable` | the Hashmark app can't be found or didn't answer |

Protocol errors are JSON-RPC errors: `-32700` (not JSON), `-32600` (not a request), `-32601`
(unknown method), `-32602` (unknown tool, or `tools/call` without a name).

### Tools

Every tool takes `markdown` or `path` (except `open_in_hashmark`, which takes `path`).
`additionalProperties` is false on every schema.

**render_markdown**: the document as `hashmark cat` prints it.
Arguments: `styled` (ANSI styling, default false), `width` (wrap at this many columns, at least
20; default no wrapping), `front_matter` (default false).
Result: `{"command":"cat","text":"…","styled":false,"width":null,"ok":true}`.

**render_html**: sanitized HTML, as the preview shows it. A fragment, or with `page: true` a
self-contained page (math fonts inside it, no scripts, nothing loaded from outside it).
Arguments: `page`, `title`, `front_matter`.
Result: `{"command":"html","html":"…","page":false,"ok":true}`.

**outline**: the headings, as the outline sidebar lists them.
Result: `{"command":"outline","headings":[{"level":1,"title":"…","line":1,"anchor":"…"}],"ok":true}`.

**stats**: the status bar's counts (230 words a minute).
Result: `{"command":"stats","words":0,"characters":0,"reading_minutes":0,"words_per_minute":230,"ok":true}`.

**validate**: what renders wrong. Each problem has a `kind`, a 1-based source `line` and a
`message`:

| Kind | Problem |
| --- | --- |
| `math` | KaTeX can't typeset it (KaTeX's message) |
| `mermaid` | the diagram doesn't parse (Mermaid's message) |
| `table` | the delimiter row doesn't match the header (not a table at all), a row has more cells than the header (dropped) or fewer (empty), or rows of pipes have no delimiter row (shown as text) |
| `link` | a relative link or image whose file doesn't exist |
| `anchor` | a `#anchor` link with no heading or anchor of that name in the document |

`checked` says what could be checked: relative links only for a `path` (they resolve from its
folder), Mermaid only with the app's renderer.

```json
{"command":"validate","valid":false,"ok":true,
 "problems":[{"kind":"math","line":3,"message":"KaTeX parse error: Expected '}', got 'EOF' at end of input: \\frac{1}{"}],
 "checked":{"anchors":true,"links":true,"math":true,"mermaid":true,"tables":true}}
```

**export_html**: File ▸ Export as HTML. Arguments: `output` (required), `overwrite`, `title`.
Result: `{"command":"export_html","path":"/…/out.html","bytes":12345,"ok":true}`.

**export_pdf**: File ▸ Export as PDF, made by the app (paginated, with math and diagrams).
Arguments: `output` (required), `overwrite`, `title`.
Result: `{"command":"export_pdf","path":"/…/out.pdf","bytes":12345,"ok":true}`.

**open_in_hashmark**: opens `path` in the app.
Result: `{"command":"open","path":"/…/notes.md","ok":true}`.
