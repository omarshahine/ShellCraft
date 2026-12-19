import Foundation

@MainActor @Observable
final class PathManagerViewModel {

    // MARK: - Published State

    var entries: [PathEntry] = []
    var hasUnsavedChanges: Bool = false
    var errorMessage: String? = nil
    var isLoading: Bool = false
    var isValidating: Bool = false

    // MARK: - Internal State

    private var rawLines: [String: [String]] = [:]
    private var savedSnapshot: [PathEntry] = []
    private let configFiles: [String]
    private let backupRoot: String

    init(configFiles: [String] = ShellConfigParser.defaultFiles, backupRoot: String = BackupService.backupRoot) {
        self.configFiles = configFiles
        self.backupRoot = backupRoot
    }

    private var defaultFile: String { configFiles.first ?? "~/.zshrc" }

    // MARK: - Load

    func load() {
        isLoading = true
        errorMessage = nil

        do {
            let config = try ShellConfigParser.parse(files: configFiles)
            entries = config.pathEntries
            rawLines = config.rawLines

            // Assign sequential order based on parse order
            for index in entries.indices {
                entries[index].order = index
            }

            savedSnapshot = entries
            hasUnsavedChanges = false
        } catch {
            errorMessage = "Failed to parse PATH configuration: \(error.localizedDescription)"
        }

        isLoading = false

        // Kick off async validation
        Task {
            await validatePaths()
        }
    }

    // MARK: - Save

    func save() {
        errorMessage = nil

        do {
            let updates = Self.fileUpdates(entries: entries, original: savedSnapshot, rawLines: rawLines)
            let files = try updates.keys.sorted().map { file in
                let current = try FileIOService.readLinesIfPresent(at: file)
                guard current == (rawLines[file] ?? []) else {
                    throw SaveError.changedFile(file)
                }
                return (path: file, original: current, updated: updates[file] ?? current)
            }

            var completed: [(path: String, original: [String], updated: [String])] = []
            do {
                // Write existing files first. Only the default config can be new.
                for file in files.filter({ !$0.original.isEmpty }) + files.filter({ $0.original.isEmpty }) {
                    guard try FileIOService.readLinesIfPresent(at: file.path) == file.original else {
                        throw SaveError.changedFile(file.path)
                    }
                    try FileIOService.writeFile(at: file.path, content: file.updated.joined(separator: "\n"),
                                                backupRoot: backupRoot)
                    completed.append(file)
                }
            } catch {
                var unrestored: [String] = []
                for file in completed.reversed() {
                    do {
                        guard try FileIOService.readLines(at: file.path) == file.updated else {
                            unrestored.append(file.path)
                            continue
                        }
                        try FileIOService.writeFile(at: file.path, content: file.original.joined(separator: "\n"),
                                                    backup: false)
                    } catch {
                        unrestored.append(file.path)
                    }
                }
                if !unrestored.isEmpty {
                    throw SaveError.rollbackFailed(unrestored.joined(separator: ", "))
                }
                throw error
            }

            // Reload for fresh state
            load()
        } catch {
            errorMessage = "Failed to save PATH: \(error.localizedDescription)"
        }
    }

    static func fileUpdates(entries: [PathEntry], original: [PathEntry],
                            rawLines: [String: [String]]) -> [String: [String]] {
        let originalByFile = Dictionary(grouping: original, by: \.sourceFile)
        let entriesByFile = Dictionary(grouping: entries, by: \.sourceFile)
        var updates: [String: [String]] = [:]

        for file in Set(originalByFile.keys).union(entriesByFile.keys) {
            let lines = rawLines[file] ?? []
            let oldByLine = Dictionary(grouping: originalByFile[file] ?? [], by: \.lineNumber)
            let newByLine = Dictionary(grouping: entriesByFile[file] ?? [], by: \.lineNumber)
            var modifications: [ShellConfigWriter.Modification] = []
            for (anchor, oldEntries) in oldByLine {
                guard let anchor, lines.indices.contains(anchor - 1) else { continue }
                let paths = (newByLine[anchor] ?? []).map(\.path)
                guard paths != oldEntries.map(\.path) else { continue }
                let source = lines[anchor - 1]
                let parts = ShellLineParser.pathAssignmentParts(source)
                if paths.isEmpty, parts.comment.isEmpty {
                    modifications.append(.deleteLine(anchor - 1))
                } else if paths.isEmpty {
                    let indentation = source.prefix(while: \.isWhitespace)
                    modifications.append(.updateLine(anchor - 1, indentation + parts.comment.trimmed))
                } else {
                    let assignment = rewritePathLine(parts.assignment, originalCount: oldEntries.count, paths: paths)
                    modifications.append(.updateLine(anchor - 1, assignment + parts.comment))
                }
            }
            if let newEntries = newByLine[nil], !newEntries.isEmpty {
                let line = ShellConfigWriter.generatePathExportLine(entries: newEntries)
                if let lastAnchor = oldByLine.keys.compactMap({ $0 }).max() {
                    modifications.append(.insertAfter(lastAnchor - 1, line))
                } else {
                    modifications.append(.appendLine(line))
                }
            }
            if !modifications.isEmpty {
                updates[file] = ShellConfigWriter.apply(modifications: modifications, to: lines)
            }
        }
        return updates
    }

    private static func rewritePathLine(_ line: String, originalCount: Int, paths newPaths: [String]) -> String {
        guard let equals = line.firstIndex(of: "=") else { return line }
        let prefix = line[...equals]
        let rhs = String(line[line.index(after: equals)...])
        let value = ShellLineParser.unquote(rhs.trimmed)
        var paths = newPaths[...]
        var remainingOriginal = originalCount
        var fields: [String] = []
        for field in value.components(separatedBy: ":") {
            let parsed = field.trimmed.replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "'", with: "")
            if parsed.isEmpty || parsed == "$PATH" || parsed == "${PATH}" {
                fields.append(parsed)
            } else {
                remainingOriginal -= 1
                if let path = paths.popFirst() { fields.append(path) }
                if remainingOriginal == 0 {
                    fields.append(contentsOf: paths)
                    paths = []
                }
            }
        }
        let trimmed = rhs.trimmed
        let quote = trimmed.first == "'" && trimmed.last == "'" ? "'" : "\""
        return "\(prefix)\(quote)\(fields.joined(separator: ":"))\(quote)"
    }

    private enum SaveError: LocalizedError {
        case changedFile(String)
        case rollbackFailed(String)

        var errorDescription: String? {
            switch self {
            case .changedFile(let file):
                "\(file) changed on disk. Reopen PATH Manager before saving."
            case .rollbackFailed(let file):
                "Could not restore \(file) after a save error. Reopen PATH Manager to see what was saved."
            }
        }
    }

    // MARK: - CRUD

    func add(path: String) {
        let entry = PathEntry(
            path: path,
            order: entries.count,
            sourceFile: defaultFile
        )
        insert(entry)
        markDirty()

        // Validate the new entry
        Task {
            await validateSingleEntry(entry.id)
        }
    }

    func remove(_ entry: PathEntry) {
        entries.removeAll { $0.id == entry.id }
        // Reassign order
        for index in entries.indices {
            entries[index].order = index
        }
        markDirty()
    }

    func move(from source: IndexSet, to destination: Int) {
        let previousOrder = entries.map(\.id)
        var proposed = entries
        proposed.move(fromOffsets: source, toOffset: destination)
        // Project the drop onto the original source slots. A file's rows may
        // move relative to one another, including across its own assignments.
        var byFile = Dictionary(grouping: proposed, by: \.sourceFile).mapValues { $0[...] }
        for index in entries.indices {
            let slot = entries[index]
            guard var entry = byFile[slot.sourceFile]?.popFirst() else { continue }
            entry.order = index
            entry.lineNumber = slot.lineNumber
            entries[index] = entry
        }
        if entries.map(\.id) != previousOrder {
            markDirty()
        }
    }

    // MARK: - Validation

    func validatePaths() async {
        isValidating = true
        let validated = await PathValidator.shared.validateAll(entries)
        let results = Dictionary(uniqueKeysWithValues: validated.map { ($0.id, $0) })
        for index in entries.indices {
            guard let result = results[entries[index].id] else { continue }
            entries[index].exists = result.exists
            entries[index].expandedPath = result.expandedPath
        }
        isValidating = false
    }

    private func validateSingleEntry(_ id: UUID) async {
        guard let path = entries.first(where: { $0.id == id })?.path else { return }
        let exists = await PathValidator.shared.validate(path)
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].exists = exists
        entries[index].expandedPath = entries[index].path.expandingTildeInPath
    }

    // MARK: - Discard

    func discard() {
        entries = savedSnapshot
        hasUnsavedChanges = false
    }

    // MARK: - Import / Export

    func exportData() -> String {
        var output = ImportExportService.shellHeader(section: "PATH")
        if !entries.isEmpty {
            output += ShellConfigWriter.generatePathExportLine(entries: entries) + "\n"
        }
        return output
    }

    func previewImport(_ content: String) -> ImportPreview {
        let imported = parsePathEntries(from: content)
        let existingPaths = Set(entries.map(\.path))
        var newItems: [String] = []
        var unchanged = 0

        for path in imported {
            if existingPaths.contains(path) {
                unchanged += 1
            } else {
                newItems.append(path)
            }
        }

        return ImportPreview(
            fileName: "",
            sectionName: "PATH",
            isReplace: false,
            newItems: newItems,
            updatedItems: [],
            unchangedCount: unchanged,
            warnings: []
        )
    }

    func applyImport(_ content: String) {
        let imported = parsePathEntries(from: content)
        let existingPaths = Set(entries.map(\.path))

        for path in imported where !existingPaths.contains(path) {
            let entry = PathEntry(
                path: path,
                order: entries.count,
                sourceFile: defaultFile
            )
            insert(entry)
        }

        markDirty()

        Task {
            await validatePaths()
        }
    }

    private func parsePathEntries(from content: String) -> [String] {
        let lines = content.components(separatedBy: "\n")
        var paths: [String] = []

        for line in lines {
            let trimmed = ShellLineParser.pathAssignmentParts(line).assignment.trimmed
            // Match export PATH=...
            if let match = trimmed.wholeMatch(of: ShellLineParser.pathExportPattern) {
                let value = ShellLineParser.unquote(String(match.1))
                for component in value.components(separatedBy: ":") {
                    var cleaned = ShellLineParser.unquote(component.trimmed)
                    cleaned = cleaned.replacingOccurrences(of: "\"", with: "")
                        .replacingOccurrences(of: "'", with: "")
                    if cleaned.isEmpty || cleaned == "$PATH" || cleaned == "${PATH}" { continue }
                    paths.append(cleaned)
                }
            }
            // Match PATH="newpath:$PATH"
            if let match = trimmed.wholeMatch(of: ShellLineParser.pathPrependPattern) {
                paths.append(String(match.1))
            }
        }

        return paths
    }

    // MARK: - Private

    private func insert(_ entry: PathEntry) {
        let lastOwnIndex = entries.lastIndex { $0.sourceFile == entry.sourceFile }
        let nextStartupIndex = entries.firstIndex { $0.sourceFile == configFiles.dropFirst().first }
        let index = lastOwnIndex.map { $0 + 1 } ?? nextStartupIndex ?? entries.endIndex
        entries.insert(entry, at: index)
        for index in entries.indices {
            entries[index].order = index
        }
    }

    private func markDirty() {
        hasUnsavedChanges = true
    }
}
