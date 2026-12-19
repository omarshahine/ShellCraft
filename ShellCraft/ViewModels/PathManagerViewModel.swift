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
            let files = try updates.sorted(by: { $0.key < $1.key }).map { file, lines in
                let current = try FileIOService.readLinesIfPresent(at: file)
                guard current == (rawLines[file] ?? []) else {
                    throw SaveError.changedFile(file)
                }
                return (path: file, original: current, updated: lines.joined(separator: "\n"))
            }

            var completed: [(path: String, original: [String], updated: String)] = []
            do {
                // Write existing files first. Only the default config can be new.
                for file in files.filter({ !$0.original.isEmpty }) + files.filter({ $0.original.isEmpty }) {
                    guard try FileIOService.readLinesIfPresent(at: file.path) == file.original else {
                        throw SaveError.changedFile(file.path)
                    }
                    try FileIOService.writeFile(at: file.path, content: file.updated,
                                                backupRoot: backupRoot)
                    completed.append(file)
                }
            } catch {
                var unrestored: [String] = []
                for file in completed.reversed() {
                    do {
                        guard try FileIOService.readFile(at: file.path) == file.updated else {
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

    private static func fileUpdates(entries: [PathEntry], original: [PathEntry],
                                    rawLines: [String: [String]]) -> [String: [String]] {
        let originalByFile = Dictionary(grouping: original, by: \.sourceFile)
        let entriesByFile = Dictionary(grouping: entries, by: \.sourceFile)
        var updates: [String: [String]] = [:]

        for file in Set(originalByFile.keys).union(entriesByFile.keys) {
            let lines = rawLines[file] ?? []
            let oldByLine = Dictionary(grouping: originalByFile[file] ?? [], by: \.lineNumber)
            let newByLine = Dictionary(grouping: entriesByFile[file] ?? [], by: \.lineNumber)
            let assignments = oldByLine.keys.compactMap { $0 }.reduce(into: [Int: ShellLineParser.PathAssignment]()) {
                $0[$1] = ShellLineParser.parsePathAssignment(lines[$1 - 1])
            }
            var sourceFields: [UUID: ShellLineParser.PathAssignment.Field] = [:]
            for (anchor, assignment) in assignments {
                for entry in oldByLine[anchor] ?? [] {
                    if let index = entry.fieldIndex { sourceFields[entry.id] = assignment.fields[index] }
                }
            }

            var modifications: [ShellConfigWriter.Modification] = []
            for (anchor, assignment) in assignments {
                let oldEntries = oldByLine[anchor] ?? []
                let newEntries = newByLine[anchor] ?? []
                guard newEntries.map(\.id) != oldEntries.map(\.id) else { continue }
                if newEntries.isEmpty {
                    if assignment.comment.isEmpty {
                        modifications.append(.deleteLine(anchor - 1))
                    } else {
                        let indentation = assignment.prefix.prefix(while: \.isWhitespace)
                        modifications.append(.updateLine(anchor - 1, indentation + assignment.comment.trimmed))
                    }
                    continue
                }

                let byIndex = Dictionary(grouping: newEntries, by: \.fieldIndex)
                let lastField = oldEntries.last?.fieldIndex
                var fields: [ShellLineParser.PathAssignment.Field] = []
                for (index, field) in assignment.fields.enumerated() {
                    if field.editablePath == nil {
                        fields.append(field)
                    } else {
                        fields += (byIndex[index] ?? []).map { sourceFields[$0.id] ?? .newPath($0.path) }
                    }
                    // Add rows after the final editable slot, before any trailing PATH reference.
                    if index == lastField {
                        fields += (byIndex[nil] ?? []).map { sourceFields[$0.id] ?? .newPath($0.path) }
                    }
                }
                modifications.append(.updateLine(anchor - 1, assignment.replacingFields(with: fields)))
            }
            if let newEntries = newByLine[nil], !newEntries.isEmpty {
                let paths = newEntries.map { sourceFields[$0.id] ?? .newPath($0.path) }
                let inherited = ShellLineParser.PathAssignment.Field(source: "$PATH", openingQuote: "\"",
                                                                     closingQuote: "\"", value: "$PATH")
                let value = ShellLineParser.PathAssignment.render(paths + [inherited])
                modifications.append(.appendLine("export PATH=\(value)"))
            }
            if !modifications.isEmpty {
                updates[file] = ShellConfigWriter.apply(modifications: modifications, to: lines)
            }
        }
        return updates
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
            entry.fieldIndex = slot.fieldIndex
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
        content.components(separatedBy: "\n").flatMap { line in
            ShellLineParser.parsePathAssignment(line)?.fields.compactMap(\.editablePath) ?? []
        }
    }

    // MARK: - Private

    private func insert(_ newEntry: PathEntry) {
        var entry = newEntry
        let lastOwnIndex = entries.lastIndex { $0.sourceFile == entry.sourceFile }
        let nextStartupIndex = entries.firstIndex { $0.sourceFile == configFiles.dropFirst().first }
        let index = lastOwnIndex.map { $0 + 1 } ?? nextStartupIndex ?? entries.endIndex
        entry.lineNumber = lastOwnIndex.flatMap { entries[$0].lineNumber }
            ?? savedSnapshot.last(where: { $0.sourceFile == entry.sourceFile })?.lineNumber
        entries.insert(entry, at: index)
        for index in entries.indices {
            entries[index].order = index
        }
    }

    private func markDirty() {
        hasUnsavedChanges = true
    }
}
