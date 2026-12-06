import Foundation

/// Result of parsing shell configuration files
struct ParsedShellConfig {
    var aliases: [ShellAlias]
    var functions: [ShellFunction]
    var pathEntries: [PathEntry]
    var environmentVariables: [EnvironmentVariable]
    var rawLines: [String: [String]] // file path -> lines

    init() {
        aliases = []
        functions = []
        pathEntries = []
        environmentVariables = []
        rawLines = [:]
    }
}

struct ShellConfigParser {

    // MARK: - Configuration

    static var defaultFiles: [String] {
        if let fixture = activeTestFixture { return [fixture] }
        return [
        "~/.zshrc",
        "~/.zprofile"
        ]
    }

    static var activeTestFixture: String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SHELLCRAFT_TEST_CONFIG"]
        #else
        return nil
        #endif
    }

    // MARK: - Full Parse

    /// Parses all default shell config files and returns a combined result,
    /// following `source` / `.` directives to discover aliases in sourced files.
    static func parse(files: [String] = defaultFiles) throws -> ParsedShellConfig {
        var config = ParsedShellConfig()
        var visitedFiles: Set<String> = []

        for file in files {
            let expandedPath = file.expandingTildeInPath
            guard FileIOService.fileExists(at: file) else { continue }
            visitedFiles.insert(expandedPath)
            let lines = try FileIOService.readLines(at: file)
            config.rawLines[file] = lines
            parseFile(lines: lines, sourceFile: file, into: &config, visitedFiles: &visitedFiles)
        }

        return config
    }

    /// Parses a single file given its path
    static func parseSingleFile(_ path: String) throws -> ParsedShellConfig {
        var config = ParsedShellConfig()
        var visitedFiles: Set<String> = []
        let expandedPath = path.expandingTildeInPath
        guard FileIOService.fileExists(at: path) else { return config }
        visitedFiles.insert(expandedPath)
        let lines = try FileIOService.readLines(at: path)
        config.rawLines[path] = lines
        parseFile(lines: lines, sourceFile: path, into: &config, visitedFiles: &visitedFiles)
        return config
    }

    // MARK: - File Parsing

    private static func parseFile(
        lines: [String],
        sourceFile: String,
        into config: inout ParsedShellConfig,
        visitedFiles: inout Set<String>
    ) {
        var index = 0
        let functionBoundaries = ShellLineParser.functionBoundaries(in: lines)

        while index < lines.count {
            let line = lines[index]
            let lineNumber = index + 1 // 1-based line numbers

            // Skip blank lines and standalone comments
            if ShellLineParser.isBlank(line) {
                index += 1
                continue
            }

            // Try parsing as alias
            if let alias = parseAliasLine(line, sourceFile: sourceFile, lineNumber: lineNumber) {
                config.aliases.append(alias)
                index += 1
                continue
            }

            // Try parsing as function start
            if let functionName = ShellLineParser.parseFunctionStart(from: line) {
                // A known rejected block remains opaque. An unclosed block
                // cannot safely expose any of its remainder as global config.
                guard let endIndex = functionBoundaries.lexical[index] else { break }
                guard functionBoundaries.validated[index] != nil else {
                    index = endIndex + 1
                    continue
                }
                let (function, _) = parseFunction(
                    name: functionName,
                    lines: lines,
                    startIndex: index,
                    endIndex: endIndex,
                    sourceFile: sourceFile
                )
                config.functions.append(function)
                index = endIndex + 1
                continue
            }

            // Try parsing as PATH export
            if let pathEntries = parsePathLine(line, sourceFile: sourceFile, lineNumber: lineNumber) {
                config.pathEntries.append(contentsOf: pathEntries)
                index += 1
                continue
            }

            // Try parsing as environment variable export (non-PATH)
            if let envVar = parseEnvVarLine(line, sourceFile: sourceFile, lineNumber: lineNumber) {
                config.environmentVariables.append(envVar)
                index += 1
                continue
            }

            // Try parsing as source/dot command to follow sourced files
            if let sourcePath = ShellLineParser.parseSource(from: line) {
                // Resolve relative literal words before FileIO's user-facing
                // tilde shorthand can reinterpret a quoted or escaped '~'.
                let absolutePath = sourcePath.hasPrefix("/") ? sourcePath : FileManager.default.currentDirectoryPath + "/" + sourcePath
                let resolvedPath = URL(fileURLWithPath: absolutePath).standardizedFileURL.path
                if !visitedFiles.contains(resolvedPath),
                   FileManager.default.fileExists(atPath: resolvedPath) {
                    visitedFiles.insert(resolvedPath)
                    // Use tilde-contracted path for rawLines key consistency
                    let tildeKey = resolvedPath.abbreviatingWithTildeInPath
                    if let sourcedLines = try? FileIOService.readLines(at: tildeKey) {
                        config.rawLines[tildeKey] = sourcedLines
                        parseFile(
                            lines: sourcedLines,
                            sourceFile: tildeKey,
                            into: &config,
                            visitedFiles: &visitedFiles
                        )
                    }
                }
            }

            index += 1
        }
    }

    // MARK: - Alias Parsing

    private static func parseAliasLine(_ line: String, sourceFile: String, lineNumber: Int) -> ShellAlias? {
        guard let parsed = ShellLineParser.parseAlias(from: line) else { return nil }
        let category = parsed.category ?? AliasCategory.infer(from: parsed.name, expansion: parsed.expansion)
        return ShellAlias(
            name: parsed.name,
            expansion: parsed.expansion,
            sourceFile: sourceFile,
            lineNumber: lineNumber,
            category: category,
            isEnabled: parsed.enabled
        )
    }

    // MARK: - Function Parsing (Brace-Depth Tracking)

    private static func parseFunction(
        name: String,
        lines: [String],
        startIndex: Int,
        endIndex: Int,
        sourceFile: String
    ) -> (ShellFunction, endIndex: Int) {
        var bodyLines: [String] = []
        if endIndex == startIndex {
            let line = lines[startIndex]
            if let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}") {
                bodyLines = [String(line[line.index(after: open)..<close]).trimmed]
            }
        } else {
            bodyLines = Array(lines[(startIndex + 1)..<endIndex])
        }

        // Strip common leading whitespace from body
        let body = stripCommonIndentation(bodyLines)
        let lineRange = (startIndex + 1)...(endIndex + 1) // 1-based

        return (ShellFunction(
            name: name,
            body: body,
            sourceFile: sourceFile,
            lineRange: lineRange,
            description: extractDescription(from: lines, before: startIndex)
        ), endIndex)
    }

    /// Looks for a comment immediately above the function to use as a description
    private static func extractDescription(from lines: [String], before index: Int) -> String {
        guard index > 0 else { return "" }
        let previousLine = lines[index - 1].trimmed
        if previousLine.hasPrefix("#") {
            return String(previousLine.dropFirst()).trimmed
        }
        return ""
    }

    /// Strips the common leading whitespace from a set of lines
    private static func stripCommonIndentation(_ lines: [String]) -> String {
        // Potential heredoc text must retain its spaces and delimiter tabs.
        if lines.contains(where: { $0.contains("<<") }) { return lines.joined(separator: "\n") }
        let nonEmptyLines = lines.filter { !$0.trimmed.isEmpty }
        guard !nonEmptyLines.isEmpty else { return lines.joined(separator: "\n") }

        let minIndent = nonEmptyLines.map { line -> Int in
            line.prefix(while: { $0 == " " || $0 == "\t" }).count
        }.min() ?? 0

        if minIndent == 0 { return lines.joined(separator: "\n") }

        return lines.map { line in
            if line.trimmed.isEmpty { return "" }
            return String(line.dropFirst(min(minIndent, line.count)))
        }.joined(separator: "\n")
    }

    // MARK: - PATH Parsing

    private static func parsePathLine(_ line: String, sourceFile: String, lineNumber: Int) -> [PathEntry]? {
        let trimmed = line.trimmed

        // Match: export PATH="..."  or  export PATH=...
        if let match = trimmed.wholeMatch(of: ShellLineParser.pathExportPattern) {
            let pathValue = ShellLineParser.unquote(String(match.1))
            return splitPathEntries(pathValue, sourceFile: sourceFile)
        }

        // Match: PATH="newpath:$PATH"
        if let match = trimmed.wholeMatch(of: ShellLineParser.pathPrependPattern) {
            let newPath = String(match.1)
            return [PathEntry(
                path: newPath,
                order: 0,
                sourceFile: sourceFile
            )]
        }

        return nil
    }

    /// Splits a PATH value like "/usr/bin:/usr/local/bin:$PATH" into individual entries,
    /// filtering out $PATH references
    private static func splitPathEntries(_ value: String, sourceFile: String) -> [PathEntry] {
        let components = value.components(separatedBy: ":")
        var entries: [PathEntry] = []
        var order = 0

        for component in components {
            // First try matched-pair unquote, then strip any remaining stray quotes.
            // Stray quotes appear when a quoted group spans multiple colon-separated
            // components, e.g. export PATH="$HOME/bin:$PATH":/usr/local/bin
            var cleaned = ShellLineParser.unquote(component.trimmed)
            cleaned = cleaned.replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "'", with: "")
            // Skip $PATH, ${PATH}, and empty components
            if cleaned.isEmpty || cleaned == "$PATH" || cleaned == "${PATH}" {
                continue
            }
            entries.append(PathEntry(
                path: cleaned,
                order: order,
                sourceFile: sourceFile
            ))
            order += 1
        }

        return entries
    }

    // MARK: - Environment Variable Parsing

    private static func parseEnvVarLine(_ line: String, sourceFile: String, lineNumber: Int) -> EnvironmentVariable? {
        guard let parsed = ShellLineParser.parseExport(from: line) else { return nil }

        // Skip PATH exports — they're handled separately
        guard parsed.key != "PATH" else { return nil }

        let isKeychain = ShellLineParser.isKeychainDerived(parsed.value)

        return EnvironmentVariable(
            key: parsed.key,
            value: parsed.value,
            sourceFile: sourceFile,
            lineNumber: lineNumber,
            isKeychainDerived: isKeychain,
            shellExpression: parsed.expression
        )
    }
}
