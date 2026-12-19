import Foundation

/// What a `hashmark` command line asks for. Parsing is separate from running, so every form is
/// testable, and new subcommands slot in as new cases.
///
///     hashmark [--json] [--wait] [<file|folder> ...]
///                                             open in Hashmark (no files and piped input, or "-":
///                                             the input opens as a new, untitled document)
///     hashmark [--json] cat [options] [<file> | -]
///                                             print the document, rendered for the terminal
///     hashmark [--json] headings [<file> | -]
///                                             list headings (the outline)
///     hashmark [--json] stats [<file> | -]   word count, characters, reading time
///     hashmark [--json] html [--front-matter] [<file> | -]
///                                             print sanitized HTML (a fragment, or a page with --page)
///     hashmark [--json] mcp                   Model Context Protocol server on standard input/output
///     hashmark --help | --version
public struct CLIInvocation: Equatable {
    public enum Command: Equatable {
        case open(OpenRequest)
        case cat(CatRequest)
        case headings(DocumentRequest)
        case stats(DocumentRequest)
        case html(HTMLRequest)
        case mcp
        case help
        case version
    }

    public var command: Command
    /// Stable JSON on standard output (errors too, as JSON on standard error).
    public var json: Bool

    public init(command: Command, json: Bool = false) {
        self.command = command
        self.json = json
    }

    /// Parses the arguments after the program name. `standardInputIsTerminal` decides whether
    /// `hashmark` with no files reads piped input.
    public static func parse(_ arguments: [String], standardInputIsTerminal: Bool) throws -> CLIInvocation {
        var args = arguments[...]
        let json = try takeGlobalJSON(&args)
        if let name = args.first, let command = Subcommand(rawValue: name) {
            args.removeFirst()
            let options = args.prefix { $0 != "--" }
            if options.contains("-h") || options.contains("--help") { return CLIInvocation(command: .help, json: json) }
            switch command {
            case .cat:
                return CLIInvocation(command: .cat(try CatRequest.parse(args, standardInputIsTerminal: standardInputIsTerminal)), json: json)
            case .headings:
                return CLIInvocation(command: .headings(try DocumentRequest.parse(args, command: "headings", standardInputIsTerminal: standardInputIsTerminal)), json: json)
            case .stats:
                return CLIInvocation(command: .stats(try DocumentRequest.parse(args, command: "stats", standardInputIsTerminal: standardInputIsTerminal)), json: json)
            case .html:
                return CLIInvocation(command: .html(try HTMLRequest.parse(args, standardInputIsTerminal: standardInputIsTerminal)), json: json)
            case .mcp:
                if args.contains("--json") { throw CLIError.unknownOption("--json") }
                guard args.isEmpty || args == ["--"] else { throw CLIError.unknownOption(args.first ?? "mcp") }
                return CLIInvocation(command: .mcp, json: json)
            }
        }
        var request = OpenRequest()
        var optionsEnded = false
        while let arg = args.popFirst() {
            if !optionsEnded && arg.hasPrefix("-") && arg != "-" {
                switch arg {
                case "--": optionsEnded = true
                case "-w", "--wait": request.wait = true
                case "-h", "--help": return CLIInvocation(command: .help, json: json)
                case "-v", "--version": return CLIInvocation(command: .version, json: json)
                default: throw CLIError.unknownOption(arg)
                }
            } else if arg == "-" {
                request.readStandardInput = true
            } else {
                request.paths.append(arg)
            }
        }
        if request.paths.isEmpty && !standardInputIsTerminal { request.readStandardInput = true }
        if request.readStandardInput && !request.paths.isEmpty { throw CLIError.standardInputWithFiles }
        return CLIInvocation(command: .open(request), json: json)
    }

    /// `--json` may appear before the subcommand (`hashmark --json cat file`) or be omitted.
    /// A later `--json` is a subcommand option and is rejected there, so the flag has one meaning.
    private static func takeGlobalJSON(_ args: inout ArraySlice<String>) throws -> Bool {
        guard args.first == "--json" else { return false }
        args.removeFirst()
        return true
    }

    private enum Subcommand: String {
        case cat, headings, stats, html, mcp
    }
}

/// `hashmark [--wait] [files]`: open documents (or folders, or piped input) in the app.
public struct OpenRequest: Equatable {
    public var paths: [String] = []
    /// Open what's piped in as a new, untitled document.
    public var readStandardInput = false
    /// Return only once the opened documents' windows have closed (for `EDITOR`/`GIT_EDITOR`).
    public var wait = false

    public init(paths: [String] = [], readStandardInput: Bool = false, wait: Bool = false) {
        self.paths = paths
        self.readStandardInput = readStandardInput
        self.wait = wait
    }
}

/// `hashmark cat`: render a document for the terminal.
public struct CatRequest: Equatable {
    public enum Color: String, Equatable { case auto, always, never }

    /// nil: read standard input.
    public var path: String?
    public var color: Color = .auto
    /// Wrap at this many columns (nil: the terminal's width, or no wrapping when piped).
    public var width: Int?
    /// Show YAML front matter (hidden by default).
    public var frontMatter = false

    public init(path: String? = nil, color: Color = .auto, width: Int? = nil, frontMatter: Bool = false) {
        self.path = path
        self.color = color
        self.width = width
        self.frontMatter = frontMatter
    }

    static func parse(_ arguments: ArraySlice<String>, standardInputIsTerminal: Bool) throws -> CatRequest {
        var args = arguments
        var request = CatRequest()
        var paths: [String] = []
        var optionsEnded = false
        while let arg = args.popFirst() {
            guard !optionsEnded, arg.hasPrefix("-"), arg != "-" else {
                paths.append(arg)
                continue
            }
            let (name, inlineValue) = CLIOption.split(arg)
            switch name {
            case "--": optionsEnded = true
            case "--json": throw CLIError.unknownOption("--json")
            case "--color":
                let value = inlineValue ?? "always"
                guard let color = Color(rawValue: value) else { throw CLIError.invalidValue(option: "--color", value: value) }
                request.color = color
            case "--no-color": request.color = .never
            case "--front-matter": request.frontMatter = true
            case "--width":
                guard let value = inlineValue ?? args.popFirst() else { throw CLIError.missingValue("--width") }
                guard let width = Int(value), width >= 20 else { throw CLIError.invalidValue(option: "--width", value: value) }
                request.width = width
            default: throw CLIError.unknownOption(arg)
            }
        }
        guard paths.count <= 1 else { throw CLIError.tooManyFiles(command: "cat") }
        if let path = paths.first, path != "-" {
            request.path = path
        } else if paths.isEmpty && standardInputIsTerminal {
            throw CLIError.catNeedsInput
        }
        return request
    }
}

/// A single document for a read-only subcommand (`headings`, `stats`): a file, `-`, or a pipe.
public struct DocumentRequest: Equatable {
    /// nil: read standard input.
    public var path: String?
    /// Show YAML front matter (`html` only).
    public var frontMatter = false

    public init(path: String? = nil, frontMatter: Bool = false) {
        self.path = path
        self.frontMatter = frontMatter
    }

    static func parse(_ arguments: ArraySlice<String>, command: String, standardInputIsTerminal: Bool) throws -> DocumentRequest {
        var args = arguments
        var request = DocumentRequest()
        var paths: [String] = []
        var optionsEnded = false
        while let arg = args.popFirst() {
            guard !optionsEnded, arg.hasPrefix("-"), arg != "-" else {
                paths.append(arg)
                continue
            }
            let (name, _) = CLIOption.split(arg)
            switch name {
            case "--": optionsEnded = true
            case "--json": throw CLIError.unknownOption("--json")
            default: throw CLIError.unknownOption(arg)
            }
        }
        guard paths.count <= 1 else { throw CLIError.tooManyFiles(command: command) }
        if let path = paths.first, path != "-" {
            request.path = path
        } else if paths.isEmpty && standardInputIsTerminal {
            throw CLIError.documentNeedsInput
        }
        return request
    }
}

/// `hashmark html`: sanitized HTML for a document.
public struct HTMLRequest: Equatable {
    public var document = DocumentRequest()
    /// Wrap the fragment in a standalone page (CSP, no scripts, no network).
    public var page = false

    public init(path: String? = nil, frontMatter: Bool = false, page: Bool = false) {
        self.document = DocumentRequest(path: path, frontMatter: frontMatter)
        self.page = page
    }

    static func parse(_ arguments: ArraySlice<String>, standardInputIsTerminal: Bool) throws -> HTMLRequest {
        var args = arguments
        var request = HTMLRequest()
        var paths: [String] = []
        var optionsEnded = false
        while let arg = args.popFirst() {
            guard !optionsEnded, arg.hasPrefix("-"), arg != "-" else {
                paths.append(arg)
                continue
            }
            let (name, _) = CLIOption.split(arg)
            switch name {
            case "--": optionsEnded = true
            case "--json": throw CLIError.unknownOption("--json")
            case "--front-matter": request.document.frontMatter = true
            case "--page": request.page = true
            default: throw CLIError.unknownOption(arg)
            }
        }
        guard paths.count <= 1 else { throw CLIError.tooManyFiles(command: "html") }
        if let path = paths.first, path != "-" {
            request.document.path = path
        } else if paths.isEmpty && standardInputIsTerminal {
            throw CLIError.documentNeedsInput
        }
        return request
    }
}

enum CLIOption {
    static func split(_ arg: String) -> (String, String?) {
        guard arg.hasPrefix("--"), let equals = arg.firstIndex(of: "=") else { return (arg, nil) }
        return (String(arg[..<equals]), String(arg[arg.index(after: equals)...]))
    }
}

public enum CLIError: Error, Equatable, CustomStringConvertible {
    case unknownOption(String)
    case missingValue(String)
    case invalidValue(option: String, value: String)
    case tooManyFiles(command: String)
    case standardInputWithFiles
    case catNeedsInput
    case documentNeedsInput

    public var description: String {
        switch self {
        case .unknownOption(let option): return "unknown option \(option)"
        case .missingValue(let option): return "\(option) needs a value"
        case .invalidValue(let option, let value): return "invalid value for \(option): \(value)"
        case .tooManyFiles(let command): return "\(command) takes one file at a time"
        case .standardInputWithFiles: return "can't open piped input and files together"
        case .catNeedsInput: return "cat needs a file (or piped input)"
        case .documentNeedsInput: return "that command needs a file (or piped input)"
        }
    }

    /// Stable machine-readable name, used in `--json` errors.
    public var code: String {
        switch self {
        case .unknownOption: return "unknown_option"
        case .missingValue: return "missing_value"
        case .invalidValue: return "invalid_value"
        case .tooManyFiles: return "too_many_files"
        case .standardInputWithFiles: return "stdin_with_files"
        case .catNeedsInput, .documentNeedsInput: return "needs_input"
        }
    }
}

public enum CLIHelp {
    public static let text = """
    Usage:
      hashmark [--json] [--wait] [<file|folder> ...]
                                         Open in Hashmark
      command | hashmark [--json] [--wait]
                                         Open piped input as a new document
      hashmark [--json] cat [options] [<file>]
                                         Print a document, rendered for the terminal
      hashmark [--json] headings [<file>]
                                         List the document's headings
      hashmark [--json] stats [<file>]   Word count, characters, and reading time
      hashmark [--json] html [options] [<file>]
                                         Print sanitized HTML
      hashmark mcp                       Model Context Protocol server (stdio): render, validate,
                                         export, open (docs/cli-json.md)

    Options:
      --json                     Print stable JSON (see "JSON output" below)
      -w, --wait                 Return when the opened windows close (for EDITOR and git)
      -h, --help                 Show this help
      -v, --version              Show the version

    cat options:
      --color[=auto|always|never]  Styled output (auto: when printing to a terminal and
                                   NO_COLOR isn't set)
      --no-color                   Same as --color=never
      --width N                    Wrap at N columns (default: the terminal's width;
                                   no wrapping when piped)
      --front-matter               Show YAML front matter (hidden by default)

    html options:
      --front-matter               Include YAML front matter (hidden by default)
      --page                       A standalone HTML page (the default is a fragment)

    JSON output:
      --json goes before the subcommand. Success is one JSON object on standard output.
      Failure is one JSON object on standard error, and the exit code is unchanged
      (64 usage, 66 no input, 69 unavailable, 1 other).

      Open:     {"ok":true,"command":"open","paths":[...],"stdin":false,"wait":false}
      cat:      {"ok":true,"command":"cat","text":"...","styled":false,"width":null}
      headings: {"ok":true,"command":"headings","headings":[{"level":1,"title":"...","line":1,"anchor":"..."}]}
      stats:    {"ok":true,"command":"stats","words":0,"characters":0,"reading_minutes":0,"words_per_minute":230}
      html:     {"ok":true,"command":"html","html":"...","page":false}
      version:  {"ok":true,"command":"version","version":"1.1"}
      help:     {"ok":true,"command":"help","text":"..."}
      error:    {"ok":false,"error":{"code":"needs_input","message":"..."}}

    Examples:
      hashmark README.md
      hashmark .
      git config --global core.editor "hashmark --wait"
      curl -s https://example.com/notes.md | hashmark
      hashmark cat CHANGELOG.md | less -R
      hashmark --json headings README.md
      hashmark mcp
    """
}
