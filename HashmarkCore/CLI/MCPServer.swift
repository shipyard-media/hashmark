import Foundation

/// A Model Context Protocol server on standard input and output (`hashmark mcp`).
///
/// JSON-RPC 2.0, one message per line (the MCP stdio transport): initialize, ping, tools/list,
/// tools/call. Requests are answered in order; notifications are never answered.
///
/// What the tools may do:
/// - render, outline, stats and validate only read (a document given as text, or a file);
/// - export_html and export_pdf write one file, at the path the caller gives, and only there
///   (never over an existing file unless asked to);
/// - open_in_hashmark opens a file in the Hashmark app.
/// None of them use the network. Mermaid checks, PDF export and opening need the app's
/// machinery, so the caller supplies them (`Host`); without one those tools say so.
public enum MCPServer {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "hashmark"
    public static let serverVersion = "1.1"
    /// The largest document a tool reads (bytes).
    public static let maxDocumentBytes = 64 * 1024 * 1024

    /// What the server needs from outside HashmarkCore.
    public struct Host {
        /// Parses each Mermaid source; returns the error of each one that fails, by source.
        public var checkDiagrams: (([String]) async -> [String: String])?
        /// Exports a document (a file, or Markdown text) to a PDF at `output`, as the app's
        /// File ▸ Export as PDF does.
        public var exportPDF: ((_ input: DocumentInput, _ output: URL, _ title: String?, _ overwrite: Bool) async throws -> Void)?
        /// Opens a file in Hashmark.
        public var open: ((URL) async throws -> Void)?

        public init(checkDiagrams: (([String]) async -> [String: String])? = nil,
                    exportPDF: ((DocumentInput, URL, String?, Bool) async throws -> Void)? = nil,
                    open: ((URL) async throws -> Void)? = nil) {
            self.checkDiagrams = checkDiagrams
            self.exportPDF = exportPDF
            self.open = open
        }
    }

    /// A document as a tool received it.
    public enum DocumentInput: Equatable {
        case text(String)
        case file(URL)
    }

    public struct Tool {
        public var name: String
        public var description: String
        public var inputSchema: [String: Any]
        public var readOnly: Bool
        public var destructive: Bool
    }

    /// The tools, in a stable order.
    public static let tools: [Tool] = [
        Tool(name: "render_markdown",
             description: "Render a Markdown document as text for a terminal, as `hashmark cat` prints it (optionally with ANSI styling and wrapping). Reads only.",
             inputSchema: schema(documentProperties.merging([
                 "styled": boolean("ANSI styling. Default false."),
                 "width": integer("Wrap at this many columns (at least 20). Default: no wrapping."),
                 "front_matter": boolean("Show YAML front matter. Default false."),
             ]) { $1 }),
             readOnly: true, destructive: false),
        Tool(name: "render_html",
             description: "Render a Markdown document to sanitized HTML, as Hashmark's preview shows it: a fragment, or a self-contained page (no scripts, nothing loaded from outside it). Reads only.",
             inputSchema: schema(documentProperties.merging([
                 "page": boolean("A self-contained HTML page instead of a fragment. Default false."),
                 "title": string("The page's title (with page=true)."),
                 "front_matter": boolean("Show YAML front matter. Default false."),
             ]) { $1 }),
             readOnly: true, destructive: false),
        Tool(name: "outline",
             description: "The document's headings: level, title, 1-based source line and anchor, as Hashmark's outline sidebar lists them. Reads only.",
             inputSchema: schema(documentProperties), readOnly: true, destructive: false),
        Tool(name: "stats",
             description: "Word count, character count and reading time (230 words a minute), as Hashmark's status bar counts them. Reads only.",
             inputSchema: schema(documentProperties), readOnly: true, destructive: false),
        Tool(name: "validate",
             description: "Find what renders wrong: math KaTeX can't typeset, Mermaid diagrams that don't parse, tables GFM won't build or that drop cells, relative links and images whose file doesn't exist (with path), and #anchors with no matching heading. Each problem has a kind, a 1-based line and a message. Reads only.",
             inputSchema: schema(documentProperties), readOnly: true, destructive: false),
        Tool(name: "export_html",
             description: "Export the document as a standalone HTML page (Hashmark's File ▸ Export as HTML: styles and math fonts inside it, no scripts) to the .html path given in output. Writes only that file, and never replaces one unless overwrite is true.",
             inputSchema: schema(documentProperties.merging(exportProperties(extension: "html")) { $1 }, required: ["output"]),
             readOnly: false, destructive: false),
        Tool(name: "export_pdf",
             description: "Export the document as a PDF (Hashmark's File ▸ Export as PDF: paginated, with math and diagrams) to the .pdf path given in output. Uses the Hashmark app, in the background. Writes only that file, and never replaces one unless overwrite is true.",
             inputSchema: schema(documentProperties.merging(exportProperties(extension: "pdf")) { $1 }, required: ["output"]),
             readOnly: false, destructive: false),
        Tool(name: "open_in_hashmark",
             description: "Open a Markdown file (or a folder) in the Hashmark app, for the person to read or edit.",
             inputSchema: schema(["path": string("The file or folder to open.")], required: ["path"]),
             readOnly: true, destructive: false),
    ]

    // MARK: JSON-RPC

    /// One message in, zero or one messages out (with its trailing newline).
    public static func respond(to line: String, host: Host = Host()) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let message = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
            // JSON-RPC: a message that can't be parsed gets a parse error with a null id.
            return encode(errorResponse(id: NSNull(), code: -32700, message: "parse error"))
        }
        // Without an id it's a notification: never answered, and requests sent that way aren't run.
        guard let id = message["id"], id is String || id is NSNumber else {
            return message["id"] == nil ? nil : encode(errorResponse(id: NSNull(), code: -32600, message: "invalid request: id must be a string or a number"))
        }
        guard message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            return encode(errorResponse(id: id, code: -32600, message: "invalid request"))
        }
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            return encode(resultResponse(id: id, result: initializeResult(requested: params["protocolVersion"] as? String)))
        case "ping":
            return encode(resultResponse(id: id, result: [:]))
        case "tools/list":
            return encode(resultResponse(id: id, result: ["tools": tools.map(toolJSON)]))
        case "tools/call":
            guard let name = params["name"] as? String, tools.contains(where: { $0.name == name }) else {
                let name = params["name"] as? String
                return encode(errorResponse(id: id, code: -32602, message: name.map { "unknown tool: \($0)" } ?? "tools/call needs a tool name"))
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return encode(resultResponse(id: id, result: await call(name, arguments, host: host)))
        default:
            return encode(errorResponse(id: id, code: -32601, message: "method not found: \(method)"))
        }
    }

    /// Serves `input` until it ends, answering each request in order on `output`.
    public static func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput, host: Host) async {
        for await line in lines(of: input) {
            if let response = await respond(to: line, host: host) {
                output.write(Data(response.utf8))
            }
        }
    }

    /// Lines of `input`, read on a thread of their own (reads block), in large chunks.
    static func lines(of input: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            let thread = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData // blocks until data or end of input
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        var line = buffer[buffer.startIndex..<newline]
                        if line.last == 0x0D { line = line.dropLast() }
                        continuation.yield(String(decoding: line, as: UTF8.self))
                        buffer.removeSubrange(buffer.startIndex...newline)
                    }
                    if buffer.count > maxDocumentBytes * 2 { buffer.removeAll() } // a runaway line: drop it
                }
                if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                continuation.finish()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    static func initializeResult(requested: String?) -> [String: Any] {
        [
            "protocolVersion": requested.flatMap { supportedProtocolVersions.contains($0) ? $0 : nil } ?? supportedProtocolVersions[0],
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": serverName, "version": serverVersion],
            "instructions": "Hashmark's Markdown tools. render_markdown, render_html, outline, stats and validate only read. export_html and export_pdf write one file, at the output path you give. open_in_hashmark opens a file in the Hashmark app. No tool uses the network.",
        ]
    }

    // MARK: Tools

    static func call(_ name: String, _ arguments: [String: Any], host: Host) async -> [String: Any] {
        do {
            let known = Set((tools.first { $0.name == name }?.inputSchema["properties"] as? [String: Any] ?? [:]).keys)
            if let unknown = arguments.keys.sorted().first(where: { !known.contains($0) }) {
                throw ToolError("invalid_arguments", "unknown argument: \(unknown)")
            }
            switch name {
            case "render_markdown": return try renderMarkdown(arguments)
            case "render_html": return try renderHTML(arguments)
            case "outline":
                let document = try load(arguments)
                return success(["command": "outline", "headings": CLIJSON.headings(CLIDocument.headings(of: document.text, frontMatter: false))])
            case "stats":
                let counts = CLIDocument.statistics(of: try load(arguments).text)
                return success(CLIJSON.stats(words: counts.words, characters: counts.characters, readingMinutes: counts.readingMinutes))
            case "validate": return try await validate(arguments, host: host)
            case "export_html": return try exportHTML(arguments)
            case "export_pdf": return try await exportPDF(arguments, host: host)
            case "open_in_hashmark": return try await open(arguments, host: host)
            default: throw ToolError("invalid_arguments", "unknown tool: \(name)")
            }
        } catch let error as ToolError {
            return failure(error.code, error.message)
        } catch {
            return failure("failed", error.localizedDescription)
        }
    }

    private static func renderMarkdown(_ arguments: [String: Any]) throws -> [String: Any] {
        let document = try load(arguments)
        let styled = try bool(arguments, "styled") ?? false
        let width = try integer(arguments, "width")
        if let width, width < 20 { throw ToolError("invalid_arguments", "width must be at least 20") }
        let text = CLIDocument.terminalText(document.text, styled: styled, width: width, frontMatter: try bool(arguments, "front_matter") ?? false)
        return success(["command": "cat", "text": text, "styled": styled, "width": width ?? NSNull()])
    }

    private static func renderHTML(_ arguments: [String: Any]) throws -> [String: Any] {
        let document = try load(arguments)
        let page = try bool(arguments, "page") ?? false
        let frontMatter = try bool(arguments, "front_matter") ?? false
        let title = try string(arguments, "title") ?? document.title
        let html = page ? CLIDocument.htmlPage(of: document.text, frontMatter: frontMatter, title: title)
                        : CLIDocument.htmlFragment(of: document.text, frontMatter: frontMatter)
        return success(["command": "html", "html": html, "page": page])
    }

    private static func validate(_ arguments: [String: Any], host: Host) async throws -> [String: Any] {
        let document = try load(arguments)
        var (problems, checkedLinks) = DocumentValidator.check(document.text, directory: document.url?.deletingLastPathComponent())
        let diagrams = DocumentValidator.diagrams(in: document.text)
        var checkedDiagrams = diagrams.isEmpty
        if !diagrams.isEmpty, let checkDiagrams = host.checkDiagrams {
            let errors = await checkDiagrams(diagrams.map(\.source))
            for diagram in diagrams {
                if let error = errors[diagram.source] {
                    problems.append(.init(kind: .mermaid, line: diagram.line, message: error))
                }
            }
            checkedDiagrams = true
            problems.sort { ($0.line, $0.kind.rawValue) < ($1.line, $1.kind.rawValue) }
        }
        return success([
            "command": "validate",
            "valid": problems.isEmpty,
            "problems": problems.map(\.json),
            // What was checked: relative links need a file to resolve from; diagrams need the app's renderer.
            "checked": ["math": true, "tables": true, "anchors": true, "links": checkedLinks, "mermaid": checkedDiagrams],
        ])
    }

    private static func exportHTML(_ arguments: [String: Any]) throws -> [String: Any] {
        let document = try load(arguments)
        let output = try outputURL(arguments, extension: "html", input: document.url)
        let title = try string(arguments, "title") ?? document.title
        let data = Data(HTMLExport.page(markdown: document.text, title: title).utf8)
        do {
            try data.write(to: output, options: (try bool(arguments, "overwrite") ?? false) ? [.atomic] : [.withoutOverwriting])
        } catch {
            throw ToolError("write_failed", "can't write \(output.path): \(error.localizedDescription)")
        }
        return success(["command": "export_html", "path": output.path, "bytes": data.count])
    }

    private static func exportPDF(_ arguments: [String: Any], host: Host) async throws -> [String: Any] {
        guard let exportPDF = host.exportPDF else { throw ToolError("unavailable", "PDF export needs the Hashmark app") }
        let document = try load(arguments)
        let output = try outputURL(arguments, extension: "pdf", input: document.url)
        do {
            try await exportPDF(document.url.map(DocumentInput.file) ?? .text(document.text), output,
                                try string(arguments, "title"), try bool(arguments, "overwrite") ?? false)
        } catch let error as ToolError {
            throw error
        } catch {
            throw ToolError("export_failed", "\(error)")
        }
        let size = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw ToolError("export_failed", "no PDF was written") }
        return success(["command": "export_pdf", "path": output.path, "bytes": size])
    }

    private static func open(_ arguments: [String: Any], host: Host) async throws -> [String: Any] {
        guard let path = try string(arguments, "path") else { throw ToolError("invalid_arguments", "path is required") }
        let url = resolve(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("no_input", "no such file or folder: \(path)") }
        guard let open = host.open else { throw ToolError("unavailable", "opening needs the Hashmark app") }
        do {
            try await open(url)
        } catch let error as ToolError {
            throw error
        } catch {
            throw ToolError("open_failed", "\(error)")
        }
        return success(["command": "open", "path": url.path])
    }

    // MARK: Arguments

    struct Document {
        var text: String
        /// The file it was read from (nil for text given directly).
        var url: URL?
        var title: String { url?.deletingPathExtension().lastPathComponent ?? "" }
    }

    static func load(_ arguments: [String: Any]) throws -> Document {
        switch (try string(arguments, "markdown"), try string(arguments, "path")) {
        case (nil, nil):
            throw ToolError("invalid_arguments", "give the document as markdown (text) or path (a file)")
        case (.some, .some):
            throw ToolError("invalid_arguments", "give markdown or path, not both")
        case let (.some(text), nil):
            return Document(text: text, url: nil)
        case let (nil, .some(path)):
            let url = resolve(path)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ToolError("no_input", "no such file: \(path)") }
            guard !isFolder.boolValue else { throw ToolError("no_input", "\(path) is a folder, not a document") }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxDocumentBytes {
                throw ToolError("too_large", "\(path) is larger than \(maxDocumentBytes / 1024 / 1024) MB")
            }
            guard let data = FileManager.default.contents(atPath: url.path) else { throw ToolError("no_input", "can't read \(path)") }
            guard let text = try? TextDecoding.decode(data) else { throw ToolError("not_text", "\(path) isn't text in an encoding Hashmark reads") }
            return Document(text: text, url: url)
        }
    }

    /// The output path of an export: given, with the right extension, in a folder that exists,
    /// not the input itself, and not an existing file unless overwrite is true.
    static func outputURL(_ arguments: [String: Any], extension ext: String, input: URL?) throws -> URL {
        guard let path = try string(arguments, "output"), !path.isEmpty else {
            throw ToolError("invalid_arguments", "output is required: the .\(ext) file to write")
        }
        let url = resolve(path)
        guard url.pathExtension.lowercased() == ext else { throw ToolError("invalid_arguments", "output must be a .\(ext) file") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ToolError("invalid_arguments", "the folder for output doesn't exist: \(url.deletingLastPathComponent().path)")
        }
        if let input, input.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() {
            throw ToolError("invalid_arguments", "output is the document itself")
        }
        if FileManager.default.fileExists(atPath: url.path), try bool(arguments, "overwrite") != true {
            throw ToolError("output_exists", "\(url.path) already exists (pass overwrite: true to replace it)")
        }
        return url
    }

    /// A path from a client: absolute, `~/…`, or relative to the server's working directory.
    static func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
            .standardizedFileURL
    }

    private static func string(_ arguments: [String: Any], _ key: String) throws -> String? {
        guard let value = arguments[key] else { return nil }
        guard let string = value as? String else { throw ToolError("invalid_arguments", "\(key) must be a string") }
        return string
    }

    /// JSON numbers and booleans both arrive as NSNumber; a boolean is not a number here, and
    /// a number is not a boolean.
    private static func bool(_ arguments: [String: Any], _ key: String) throws -> Bool? {
        guard let value = arguments[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ToolError("invalid_arguments", "\(key) must be true or false")
        }
        return number.boolValue
    }

    private static func integer(_ arguments: [String: Any], _ key: String) throws -> Int? {
        guard let value = arguments[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == number.doubleValue.rounded() else {
            throw ToolError("invalid_arguments", "\(key) must be a whole number")
        }
        return number.intValue
    }

    // MARK: Results

    struct ToolError: Error {
        var code: String
        var message: String
        init(_ code: String, _ message: String) {
            self.code = code
            self.message = message
        }
    }

    /// A tool's result: one JSON object as text (the same object `hashmark --json` prints).
    private static func success(_ object: [String: Any]) -> [String: Any] {
        var object = object
        object["ok"] = true
        return ["content": [["type": "text", "text": CLIJSON.string(object)]], "isError": false]
    }

    private static func failure(_ code: String, _ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": CLIJSON.string(CLIJSON.error(code: code, message: message))]], "isError": true]
    }

    private static func toolJSON(_ tool: Tool) -> [String: Any] {
        [
            "name": tool.name,
            "description": tool.description,
            "inputSchema": tool.inputSchema,
            "annotations": ["readOnlyHint": tool.readOnly, "destructiveHint": tool.destructive,
                            "idempotentHint": tool.readOnly, "openWorldHint": false],
        ]
    }

    private static func resultResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    /// One line of JSON (the transport is newline-delimited, so never pretty-printed).
    private static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: Schemas

    private static let documentProperties: [String: Any] = [
        "markdown": string("The document's Markdown text. Give this or path."),
        "path": string("A Markdown file to read (absolute, ~/…, or relative to the server's working directory). Give this or markdown."),
    ]

    private static func exportProperties(extension ext: String) -> [String: Any] {
        [
            "output": string("Where to write the .\(ext) file: its folder must exist."),
            "overwrite": boolean("Replace a file already at output. Default false."),
            "title": string("The document's title. Default: the file's name."),
        ]
    }

    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    private static func string(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
    private static func boolean(_ description: String) -> [String: Any] { ["type": "boolean", "description": description] }
    private static func integer(_ description: String) -> [String: Any] { ["type": "integer", "description": description] }
}
