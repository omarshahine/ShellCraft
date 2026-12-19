import Foundation

struct ShellConfigWriter {
    enum KeychainEditError: LocalizedError {
        case unrecognizedLookup

        var errorDescription: String? {
            "This lookup's service cannot be safely edited. Its existing account and arguments have been preserved."
        }
    }

    // MARK: - Modification Types

    enum Modification: Sendable {
        case updateLine(Int, String)        // line index (0-based), new content
        case insertAfter(Int, String)       // insert after line index (0-based), content
        case deleteLine(Int)                // line index (0-based)
        case appendLine(String)             // append to end of file
    }

    // MARK: - Apply Modifications

    /// Applies a batch of modifications to a raw lines array.
    /// Indices refer to the original input. Deletion wins over an update;
    /// insertions follow their original anchor even when that anchor is deleted.
    static func apply(modifications: [Modification], to lines: [String]) -> [String] {
        var updates: [Int: String] = [:]
        var deletions: Set<Int> = []
        var insertions: [Int: [String]] = [:]
        var appended: [String] = []
        for modification in modifications {
            switch modification {
            case .updateLine(let index, let content): updates[index] = content
            case .deleteLine(let index): deletions.insert(index)
            case .insertAfter(let index, let content):
                insertions[max(-1, min(index, lines.count - 1)), default: []].append(content)
            case .appendLine(let content): appended.append(content)
            }
        }
        var result = insertions[-1] ?? []
        for (index, line) in lines.enumerated() {
            if !deletions.contains(index) { result.append(updates[index] ?? line) }
            result.append(contentsOf: insertions[index] ?? [])
        }
        result.append(contentsOf: appended)
        return result
    }

    // MARK: - Line Generation

    /// Generates an alias line: `alias name='expansion'`
    static func generateAliasLine(name: String, expansion: String, enabled: Bool = true, category: AliasCategory? = nil) -> String {
        let prefix = enabled ? "" : "# "
        let metadata = category.map { " # shellcraft-category: \($0.rawValue)" } ?? ""
        // Use single quotes unless the expansion contains single quotes
        if expansion.contains("'") {
            return "\(prefix)alias \(name)=\"\(expansion)\"\(metadata)"
        }
        return "\(prefix)alias \(name)='\(expansion)'\(metadata)"
    }

    /// Generates a commented-out alias line: `# alias name='expansion'`
    static func generateDisabledAliasLine(name: String, expansion: String) -> String {
        generateAliasLine(name: name, expansion: expansion, enabled: false)
    }

    /// Generates a function block
    static func generateFunctionBlock(name: String, body: String) -> String {
        // Function bodies are shell source: indentation can change heredoc
        // delimiters and literal contents, so preserve it verbatim.
        return "\(name)() {\n\(body)\n}"
    }

    /// Generates an export line: `export KEY="value"`
    static func generateExportLine(key: String, value: String, shellExpression: String? = nil) -> String {
        if let shellExpression { return "export \(key)=\(shellExpression)" }
        // Double quotes retain assignment whitespace while allowing the shell
        // to evaluate variable and command substitutions inside the value.
        return "export \(key)=\"\(value)\""
    }

    /// Generates a keychain-derived export line
    static func generateKeychainExportLine(key: String, keychainService: String) -> String {
        "export \(key)=\(generateKeychainLookup(service: keychainService))"
    }

    static func generateKeychainLookup(service: String) -> String {
        "$(security find-generic-password -s \(service.singleQuoted) -a \"$USER\" -w)"
    }

    static func editedKeychainLookup(service: String, originalService: String?, originalLookup: String?) throws -> String {
        if let originalLookup {
            if service == originalService { return originalLookup }
            if let argument = ShellLineParser.keychainServiceArgument(in: originalLookup) {
                var edited = originalLookup
                edited.replaceSubrange(argument.range, with: service.singleQuoted)
                return edited
            }
            throw KeychainEditError.unrecognizedLookup
        }
        return generateKeychainLookup(service: service)
    }

    /// Generates a PATH export line from ordered entries.
    /// Produces: `export PATH="/path/one:/path/two:$PATH"`
    static func generatePathExportLine(entries: [PathEntry]) -> String {
        let fields = entries.filter { !$0.isReadOnly }
            .sorted(by: { $0.order < $1.order })
            .map { $0.shellField ?? .newPath($0.path) }
        return "export PATH=\(ShellLineParser.PathAssignment.render(fields + [.inheritedPATH]))"
    }

    // MARK: - High-Level Write Operations

    /// Writes modified lines back to a file
    static func writeLines(_ lines: [String], to path: String) throws {
        let content = lines.joined(separator: "\n")
        try FileIOService.writeFile(at: path, content: content)
    }

    /// Applies modifications and writes the result to the file
    static func applyAndWrite(modifications: [Modification], to path: String) throws {
        let currentLines = try FileIOService.readLines(at: path)
        let updatedLines = apply(modifications: modifications, to: currentLines)
        try writeLines(updatedLines, to: path)
    }

    // MARK: - Alias Operations

    /// Updates an existing alias at its known line number
    static func updateAlias(_ alias: ShellAlias, in lines: inout [String]) {
        let lineIndex = alias.lineNumber - 1 // convert to 0-based
        guard lineIndex >= 0 && lineIndex < lines.count else { return }
        lines[lineIndex] = generateAliasLine(
            name: alias.name,
            expansion: alias.expansion,
            enabled: alias.isEnabled,
            category: alias.categoryOverride
        )
    }

    /// Removes an alias at its known line number
    static func deleteAlias(_ alias: ShellAlias, from lines: inout [String]) {
        let lineIndex = alias.lineNumber - 1
        guard lineIndex >= 0 && lineIndex < lines.count else { return }
        lines.remove(at: lineIndex)
    }

    /// Appends a new alias to the end of the file
    static func appendAlias(name: String, expansion: String, to lines: inout [String]) {
        let aliasLine = generateAliasLine(name: name, expansion: expansion)
        lines.append(aliasLine)
    }

    // MARK: - Function Operations

    /// Replaces a function at its known line range
    static func updateFunction(_ function: ShellFunction, in lines: inout [String]) {
        let startIndex = function.lineRange.lowerBound - 1 // convert to 0-based
        let endIndex = function.lineRange.upperBound - 1

        guard startIndex >= 0 && endIndex < lines.count else { return }

        let newBlock = generateFunctionBlock(name: function.name, body: function.body)
        let newLines = newBlock.components(separatedBy: "\n")

        // Remove old range and insert new
        lines.removeSubrange(startIndex...endIndex)
        lines.insert(contentsOf: newLines, at: startIndex)
    }

    /// Removes a function at its known line range
    static func deleteFunction(_ function: ShellFunction, from lines: inout [String]) {
        let startIndex = function.lineRange.lowerBound - 1
        let endIndex = function.lineRange.upperBound - 1
        guard startIndex >= 0 && endIndex < lines.count else { return }
        lines.removeSubrange(startIndex...endIndex)
    }

    /// Appends a new function to the end of the file
    static func appendFunction(name: String, body: String, description: String, to lines: inout [String]) {
        lines.append("") // blank line before function
        if !description.isEmpty {
            lines.append("# \(description)")
        }
        let block = generateFunctionBlock(name: name, body: body)
        lines.append(contentsOf: block.components(separatedBy: "\n"))
    }

    // MARK: - Environment Variable Operations

    /// Updates an environment variable at its known line number
    static func updateEnvVar(_ envVar: EnvironmentVariable, in lines: inout [String]) {
        let lineIndex = envVar.lineNumber - 1
        guard lineIndex >= 0 && lineIndex < lines.count else { return }
        lines[lineIndex] = generateExportLine(key: envVar.key, value: envVar.value, shellExpression: envVar.shellExpression)
    }

    /// Removes an environment variable at its known line number
    static func deleteEnvVar(_ envVar: EnvironmentVariable, from lines: inout [String]) {
        let lineIndex = envVar.lineNumber - 1
        guard lineIndex >= 0 && lineIndex < lines.count else { return }
        lines.remove(at: lineIndex)
    }

    /// Appends a new environment variable
    static func appendEnvVar(key: String, value: String, isKeychain: Bool, to lines: inout [String]) {
        if isKeychain {
            let serviceName = "env/\(key)"
            lines.append(generateKeychainExportLine(key: key, keychainService: serviceName))
        } else {
            lines.append(generateExportLine(key: key, value: value))
        }
    }
}
