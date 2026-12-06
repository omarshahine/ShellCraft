import Foundation

struct ShellLineParser {
    // MARK: - Alias Patterns
    nonisolated(unsafe) static let aliasPattern = /^alias\s+([^\s=]+)=(.+)$/
    nonisolated(unsafe) static let commentedAliasPattern = /^#\s*alias\s+([^\s=]+)=(.+)$/

    // MARK: - Function Patterns
    nonisolated(unsafe) static let functionStartPattern = /^(\w[\w-]*)\(\)\s*\{/
    nonisolated(unsafe) static let functionKeywordPattern = /^function\s+(\w[\w-]*)\s*(\(\))?\s*\{/

    // MARK: - PATH Patterns
    nonisolated(unsafe) static let pathExportPattern = /^export\s+PATH=(.+)$/
    nonisolated(unsafe) static let pathPrependPattern = /^PATH=["']?([^"':]+):\$PATH["']?$/

    // MARK: - Environment Variable Patterns
    nonisolated(unsafe) static let exportPattern = /^export\s+(\w+)=(.+)$/

    // MARK: - Source/Dot Patterns
    nonisolated(unsafe) static let sourcePattern = /^(?:source|\.)\s+(.+)$/

    // MARK: - Keychain Pattern
    nonisolated(unsafe) static let keychainPattern = /\$\(security\s+find-generic-password/

    /// Strips surrounding quotes from a value
    static func unquote(_ value: String) -> String {
        var s = value.trimmed
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }

    /// Checks if a line is a comment
    static func isComment(_ line: String) -> Bool {
        line.trimmed.hasPrefix("#")
    }

    /// Checks if a line is blank
    static func isBlank(_ line: String) -> Bool {
        line.trimmed.isEmpty
    }

    /// Tries to parse an alias from a line
    static func parseAlias(from line: String) -> (name: String, expansion: String, enabled: Bool)? {
        let trimmedLine = line.trimmed

        if let match = trimmedLine.wholeMatch(of: aliasPattern) {
            let name = String(match.1)
            let expansion = unquote(String(match.2))
            return (name, expansion, true)
        }

        if let match = trimmedLine.wholeMatch(of: commentedAliasPattern) {
            let name = String(match.1)
            let expansion = unquote(String(match.2))
            return (name, expansion, false)
        }

        return nil
    }

    /// Checks if a line starts a function definition
    static func parseFunctionStart(from line: String) -> String? {
        let trimmedLine = line.trimmed
        if let match = trimmedLine.prefixMatch(of: functionStartPattern) {
            return String(match.1)
        }
        if let match = trimmedLine.prefixMatch(of: functionKeywordPattern) {
            return String(match.1)
        }
        return nil
    }

    /// Tries to parse an export from a line
    static func parseExport(from line: String) -> (key: String, value: String)? {
        let trimmedLine = line.trimmed
        guard let match = trimmedLine.wholeMatch(of: exportPattern) else { return nil }
        let key = String(match.1)
        let value = unquote(String(match.2))
        return (key, value)
    }

    /// Tries to parse a source/dot command and return the resolved file path.
    /// Handles both direct (`source file`) and conditional (`[ -f file ] && source file`) patterns.
    static func parseSource(from line: String) -> String? {
        var candidate = line.trimmed

        // Handle conditional sourcing: strip `[ ... ] && ` or `[[ ... ]] && ` prefixes
        if candidate.hasPrefix("[") {
            if let range = candidate.range(of: "&&") {
                candidate = String(candidate[range.upperBound...]).trimmed
            } else {
                return nil
            }
        }

        guard let match = candidate.prefixMatch(of: sourcePattern) else { return nil }
        guard let path = firstShellWord(String(match.1)) else { return nil }
        return path.expandingHomeVariable.expandingTildeInPath
    }

    /// Decode one word without interpreting or executing shell substitutions.
    private static func firstShellWord(_ text: String) -> String? {
        var word = ""
        var quote: Character?
        var escaped = false
        var started = false
        for character in text {
            if escaped {
                if quote == "\"" && !"$`\"\\\n".contains(character) { word.append("\\") }
                if character != "\n" { word.append(character) }
                escaped = false
                started = true
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if let current = quote {
                if character == current { quote = nil } else { word.append(character) }
                started = true
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character.isWhitespace || ";&|<>".contains(character) || (character == "#" && !started) {
                break
            } else {
                word.append(character)
                started = true
            }
        }
        return quote == nil && !escaped && !word.isEmpty ? word : nil
    }

    /// Scan each block once, then validate all candidates in one shell process.
    /// No candidate prefix is repeatedly written, parsed, or launched.
    static func functionRanges(
        in lines: [String],
        validate: ([Int: String]) -> Set<Int> = validateFunctionBlocks
    ) -> [Int: Int] {
        var candidates: [Int: Int] = [:]
        var index = 0
        while index < lines.count {
            guard parseFunctionStart(from: lines[index]) != nil else { index += 1; continue }
            guard let end = lexicalFunctionEnd(in: lines, startingAt: index) else { break }
            candidates[index] = end
            index = end + 1
        }
        guard !candidates.isEmpty else { return [:] }
        var content: [Int: String] = [:]
        for (start, end) in candidates { content[start] = lines[start...end].joined(separator: "\n") + "\n" }
        let valid = validate(content)
        return candidates.filter { valid.contains($0.key) }
    }

    /// Quoting, escapes, comments, parameter braces and heredocs participate in
    /// locating a candidate; the shell still confirms its syntax before editing.
    private static func lexicalFunctionEnd(in lines: [String], startingAt start: Int) -> Int? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var heredocs: [(String, Bool)] = []
        for lineIndex in start..<lines.count {
            let line = lines[lineIndex]
            if let (delimiter, stripTabs) = heredocs.first {
                let candidate = stripTabs ? String(line.drop(while: { $0 == "\t" })) : line
                if candidate == delimiter { heredocs.removeFirst() }
                continue
            }
            let chars = Array(line)
            var index = 0
            var wordStart = true
            while index < chars.count {
                let char = chars[index]
                if escaped { escaped = false }
                else if char == "\\" && quote != "'" { escaped = true }
                else if let current = quote { if char == current { quote = nil } }
                else if char == "\"" || char == "'" || char == "`" { quote = char }
                else if char == "#" && wordStart { break }
                else if char == "<" && index + 1 < chars.count && chars[index + 1] == "<" {
                    index += 2
                    if index < chars.count && chars[index] == "<" { index += 1; continue }
                    let stripTabs = index < chars.count && chars[index] == "-"
                    if stripTabs { index += 1 }
                    while index < chars.count && chars[index].isWhitespace { index += 1 }
                    var delimiter = ""
                    var delimiterQuote: Character?
                    while index < chars.count {
                        let character = chars[index]
                        if let current = delimiterQuote {
                            if character == current { delimiterQuote = nil } else { delimiter.append(character) }
                        } else if character == "'" || character == "\"" { delimiterQuote = character }
                        else if character.isWhitespace || ";&|<>".contains(character) { break }
                        else if character == "\\" && index + 1 < chars.count { index += 1; delimiter.append(chars[index]) }
                        else { delimiter.append(character) }
                        index += 1
                    }
                    if !delimiter.isEmpty { heredocs.append((delimiter, stripTabs)) }
                    continue
                }
                else if char == "{" { depth += 1 }
                else if char == "}" {
                    depth -= 1
                    if depth == 0 { return lineIndex }
                }
                wordStart = char.isWhitespace || ";&|()".contains(char)
                index += 1
            }
            // A backslash-newline continues the current shell word.
            escaped = false
        }
        return nil
    }

    private static func validateFunctionBlocks(_ blocks: [Int: String]) -> Set<Int> {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-syntax-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            for (index, content) in blocks {
                let path = directory.appendingPathComponent("\(index).source").path
                guard FileManager.default.createFile(atPath: path, contents: Data(content.utf8), attributes: [.posixPermissions: 0o600]) else { return [] }
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // zcompile parses source without executing it. One process handles
            // all independent blocks, so one invalid function cannot hide others.
            process.arguments = ["-f", "-c", #"for source in "$1"/*.source(N); do if zcompile -U "${source}.zwc" "$source" 2>/dev/null; then print -r -- "${source:t:r}"; fi; done"#, "shellcraft-syntax", directory.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Set((String(data: data, encoding: .utf8) ?? "").split(separator: "\n").compactMap { Int($0) })
        } catch { return [] }
    }

    /// Checks if a value is derived from Keychain
    static func isKeychainDerived(_ value: String) -> Bool {
        value.contains("$(security") || value.contains("$( security")
    }
}
