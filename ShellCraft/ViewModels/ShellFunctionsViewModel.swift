import Foundation

@MainActor @Observable
final class ShellFunctionsViewModel {

    // MARK: - Published State

    var functions: [ShellFunction] = []
    var searchText: String = ""
    var selectedFunction: ShellFunction? = nil
    var hasUnsavedChanges: Bool = false
    var errorMessage: String? = nil
    var isLoading: Bool = false

    // MARK: - Internal State

    private var rawLines: [String: [String]] = [:]
    private var savedSnapshot: [ShellFunction] = []

    private let configFiles: [String]

    init(files: [String] = ShellConfigParser.defaultFiles) {
        configFiles = files
    }

    // MARK: - Computed

    var filteredFunctions: [ShellFunction] {
        guard !searchText.isEmpty else { return functions }
        return functions.filter { fn in
            fn.name.localizedCaseInsensitiveContains(searchText) ||
            fn.description.localizedCaseInsensitiveContains(searchText) ||
            fn.body.localizedCaseInsensitiveContains(searchText)
        }
    }

    // MARK: - Load

    func load() {
        isLoading = true
        errorMessage = nil

        do {
            let config = try ShellConfigParser.parse(files: configFiles)
            functions = config.functions
            rawLines = config.rawLines
            savedSnapshot = functions
            hasUnsavedChanges = false
        } catch {
            errorMessage = "Failed to parse shell config: \(error.localizedDescription)"
        }

        isLoading = false
    }

    // MARK: - Save

    func save() {
        errorMessage = nil

        do {
            // Group functions by source file
            let functionsByFile = Dictionary(grouping: functions, by: \.sourceFile)

            let sourceFiles = Set(functionsByFile.keys).union(savedSnapshot.map(\.sourceFile))
            for file in sourceFiles.sorted() {
                let fileFunctions = functionsByFile[file] ?? []
                var lines = try rawLines[file] ?? FileIOService.readLinesIfPresent(at: file)

                let savedIDs = Set(savedSnapshot.map(\.id))
                var modifications: [ShellConfigWriter.Modification] = []
                // Every index refers to the loaded source. The shared writer
                // applies replacements, deletions and insertions in one plan.
                for original in savedSnapshot where original.sourceFile == file {
                    let start = original.lineRange.lowerBound - 1
                    let end = original.lineRange.upperBound - 1
                    guard start >= 0 && end < lines.count else { continue }
                    if let function = fileFunctions.first(where: { $0.id == original.id }) {
                        if function.name != original.name || function.body != original.body {
                            let block = ShellConfigWriter.generateFunctionBlock(name: function.name, body: function.body)
                            modifications.append(.updateLine(start, block))
                            if start < end {
                                for index in (start + 1)...end { modifications.append(.deleteLine(index)) }
                            }
                        }
                        if function.description != original.description {
                            let hasComment = start > 0 && lines[start - 1].trimmed.hasPrefix("#")
                            if hasComment {
                                if function.description.isEmpty { modifications.append(.deleteLine(start - 1)) }
                                else { modifications.append(.updateLine(start - 1, "# \(function.description)")) }
                            } else if !function.description.isEmpty {
                                modifications.append(.insertAfter(start - 1, "# \(function.description)"))
                            }
                        }
                    } else {
                        for index in start...end { modifications.append(.deleteLine(index)) }
                    }
                }

                for function in fileFunctions where !savedIDs.contains(function.id) {
                    var block = "\n"
                    if !function.description.isEmpty { block += "# \(function.description)\n" }
                    block += ShellConfigWriter.generateFunctionBlock(name: function.name, body: function.body)
                    modifications.append(.appendLine(block))
                }
                guard !modifications.isEmpty else { continue }
                lines = ShellConfigWriter.apply(modifications: modifications, to: lines)

                try ShellConfigWriter.writeLines(lines, to: file)
            }

            // Reload for fresh line numbers
            load()
        } catch {
            errorMessage = "Failed to save functions: \(error.localizedDescription)"
        }
    }

    // MARK: - CRUD

    func add(name: String, body: String, description: String = "") {
        let function = ShellFunction(
            name: name,
            body: body,
            sourceFile: configFiles.first ?? "~/.zshrc",
            lineRange: 0...0, // will be assigned on save
            description: description
        )
        functions.append(function)
        markDirty()
    }

    func update(_ function: ShellFunction) {
        guard let index = functions.firstIndex(where: { $0.id == function.id }) else { return }
        functions[index] = function
        markDirty()
    }

    func delete(_ function: ShellFunction) {
        functions.removeAll { $0.id == function.id }
        if selectedFunction?.id == function.id {
            selectedFunction = nil
        }
        markDirty()
    }

    // MARK: - Discard

    func discard() {
        functions = savedSnapshot
        selectedFunction = nil
        hasUnsavedChanges = false
    }

    // MARK: - Import / Export

    func exportData() -> String {
        var output = ImportExportService.shellHeader(section: "Functions")
        for function in functions {
            if !function.description.isEmpty {
                output += "# \(function.description)\n"
            }
            output += ShellConfigWriter.generateFunctionBlock(name: function.name, body: function.body)
            output += "\n\n"
        }
        return output
    }

    func previewImport(_ content: String) -> ImportPreview {
        errorMessage = nil
        let parsed = parseFunctionsFromContent(content)
        var newItems: [String] = []
        var updatedItems: [String] = []
        var unchanged = 0

        for (name, body, _) in parsed {
            if let existing = functions.first(where: { $0.name == name }) {
                if existing.body != body {
                    updatedItems.append(name)
                } else {
                    unchanged += 1
                }
            } else {
                newItems.append(name)
            }
        }

        return ImportPreview(
            fileName: "",
            sectionName: "Functions",
            isReplace: false,
            newItems: newItems,
            updatedItems: updatedItems,
            unchangedCount: unchanged,
            warnings: errorMessage.map { [$0] } ?? []
        )
    }

    func applyImport(_ content: String) {
        errorMessage = nil
        let parsed = parseFunctionsFromContent(content)

        guard errorMessage == nil else { return }
        for (name, body, description) in parsed {
            if let index = functions.firstIndex(where: { $0.name == name }) {
                functions[index].body = body
                if !description.isEmpty {
                    functions[index].description = description
                }
            } else {
                let function = ShellFunction(
                    name: name,
                    body: body,
                    sourceFile: configFiles.first ?? "~/.zshrc",
                    lineRange: 0...0,
                    description: description
                )
                functions.append(function)
            }
        }

        markDirty()
    }

    /// Parses function blocks from imported content.
    private func parseFunctionsFromContent(_ content: String) -> [(name: String, body: String, description: String)] {
        let lines = content.components(separatedBy: "\n")
        let ranges = ShellLineParser.functionRanges(in: lines)
        var results: [(String, String, String)] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]

            if let name = ShellLineParser.parseFunctionStart(from: line) {
                // Look for a description comment on the line before
                var description = ""
                if index > 0 {
                    let prev = lines[index - 1].trimmed
                    if prev.hasPrefix("#") {
                        description = String(prev.dropFirst()).trimmed
                    }
                }

                guard let end = ranges[index] else {
                    errorMessage = "Import contains an incomplete or invalid function block."
                    return []
                }
                var bodyLines: [String] = []
                if end == index {
                    if let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}") {
                        bodyLines = [String(line[line.index(after: open)..<close]).trimmed]
                    }
                } else {
                    bodyLines = Array(lines[(index + 1)..<end])
                }
                index = end

                let body = stripCommonIndentation(bodyLines)
                results.append((name, body, description))
            }

            index += 1
        }

        return results
    }

    private func stripCommonIndentation(_ lines: [String]) -> String {
        // Potential heredoc text must retain its spaces and delimiter tabs.
        if lines.contains(where: { $0.contains("<<") }) { return lines.joined(separator: "\n") }
        let nonEmpty = lines.filter { !$0.trimmed.isEmpty }
        guard !nonEmpty.isEmpty else { return lines.joined(separator: "\n") }
        let minIndent = nonEmpty.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }.min() ?? 0
        if minIndent == 0 { return lines.joined(separator: "\n") }
        return lines.map { line in
            if line.trimmed.isEmpty { return "" }
            return String(line.dropFirst(min(minIndent, line.count)))
        }.joined(separator: "\n")
    }

    // MARK: - Private

    private func markDirty() {
        hasUnsavedChanges = true
    }
}
