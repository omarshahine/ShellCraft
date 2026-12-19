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
        let originalByFile = Dictionary(grouping: original.filter { !$0.isReadOnly }, by: \.sourceFile)
        let entriesByFile = Dictionary(grouping: entries.filter { !$0.isReadOnly }, by: \.sourceFile)
        var updates: [String: [String]] = [:]

        for file in Set(originalByFile.keys).union(entriesByFile.keys) {
            let lines = rawLines[file] ?? []
            let oldByLine = Dictionary(grouping: originalByFile[file] ?? [], by: \.lineNumber)
            let newByLine = Dictionary(grouping: entriesByFile[file] ?? [], by: \.lineNumber)
            let assignments = oldByLine.keys.compactMap { $0 }.reduce(into: [Int: ShellLineParser.PathAssignment]()) {
                $0[$1] = ShellLineParser.parsePathAssignment(lines[$1 - 1])
            }
            var modifications: [ShellConfigWriter.Modification] = []
            for (anchor, assignment) in assignments {
                let oldEntries = oldByLine[anchor] ?? []
                let newEntries = newByLine[anchor] ?? []
                guard newEntries.map(\.id) != oldEntries.map(\.id) else { continue }
                if newEntries.isEmpty && !assignment.fields.contains(where: { $0.value.isEmpty }) {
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
                        fields += (byIndex[index] ?? []).map { $0.shellField ?? .newPath($0.path) }
                    }
                    // Add rows after the final editable slot, before any trailing PATH reference.
                    if index == lastField {
                        fields += (byIndex[nil] ?? []).map { $0.shellField ?? .newPath($0.path) }
                    }
                }
                modifications.append(.updateLine(anchor - 1, assignment.replacingFields(with: fields)))
            }
            if let newEntries = newByLine[nil], !newEntries.isEmpty {
                modifications.append(.appendLine(ShellConfigWriter.generatePathExportLine(entries: newEntries)))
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
        let field = ShellLineParser.PathAssignment.Field.newPath(path)
        let entry = PathEntry(
            path: field.value,
            order: entries.count,
            sourceFile: defaultFile,
            shellField: field
        )
        insert(entry)
        markDirty()

        // Validate the new entry
        Task {
            await validateSingleEntry(entry.id)
        }
    }

    func remove(_ entry: PathEntry) {
        guard !entry.isReadOnly else { return }
        entries.removeAll { $0.id == entry.id }
        // Reassign order
        for index in entries.indices {
            entries[index].order = index
        }
        markDirty()
    }

    func move(from source: IndexSet, to destination: Int) {
        guard source.allSatisfy({ !entries[$0].isReadOnly }) else { return }
        let previousOrder = entries.map(\.id)
        var proposed = entries
        proposed.move(fromOffsets: source, toOffset: destination)
        // Project the drop onto the original source slots. A file's rows may
        // move relative to one another, including across its own assignments.
        var byFile = Dictionary(grouping: proposed.filter { !$0.isReadOnly }, by: \.sourceFile).mapValues { $0[...] }
        for index in entries.indices {
            let slot = entries[index]
            guard !slot.isReadOnly, var entry = byFile[slot.sourceFile]?.popFirst() else { continue }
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
        let validated = await PathValidator.shared.validateAll(entries.filter { !$0.isReadOnly })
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
        if entries.contains(where: { !$0.isReadOnly }) {
            output += ShellConfigWriter.generatePathExportLine(entries: entries) + "\n"
        }
        return output
    }

    func previewImport(_ content: String) -> ImportPreview {
        let assignments = parsePathAssignments(from: content)
        let existingPaths = Set(entries.map(\.path))
        let imported = assignments.flatMap { $0.fields.compactMap(\.editablePath) }
        let newItems = imported.filter { !existingPaths.contains($0) }
        let skippedComplex = assignments.contains { $0.readOnlyExpression != nil }

        return ImportPreview(
            fileName: "",
            sectionName: "PATH",
            isReplace: false,
            newItems: newItems,
            updatedItems: [],
            unchangedCount: imported.count - newItems.count,
            warnings: skippedComplex ? ["Complex PATH assignments are skipped."] : []
        )
    }

    func applyImport(_ content: String) {
        let imported = parsePathAssignments(from: content).flatMap(\.fields)
        let originalCount = entries.count
        var existingPaths = Set(entries.map(\.path))
        for field in imported {
            guard let path = field.editablePath, existingPaths.insert(path).inserted else { continue }
            let entry = PathEntry(path: path, order: entries.count, sourceFile: defaultFile, shellField: field)
            insert(entry)
        }

        guard entries.count != originalCount else { return }
        markDirty()

        Task {
            await validatePaths()
        }
    }

    private func parsePathAssignments(from content: String) -> [ShellLineParser.PathAssignment] {
        content.components(separatedBy: "\n").compactMap(ShellLineParser.parsePathAssignment)
    }

    // MARK: - Private

    private func insert(_ newEntry: PathEntry) {
        var entry = newEntry
        let lastOwnIndex = entries.lastIndex { $0.sourceFile == entry.sourceFile }
        let nextStartupIndex = entries.firstIndex { $0.sourceFile == configFiles.dropFirst().first }
        let index = lastOwnIndex.map { $0 + 1 } ?? nextStartupIndex ?? entries.endIndex
        if let lastOwnIndex {
            let last = entries[lastOwnIndex]
            entry.lineNumber = last.isReadOnly ? nil : last.lineNumber
        } else if let last = savedSnapshot.last(where: { $0.sourceFile == entry.sourceFile }), !last.isReadOnly {
            entry.lineNumber = last.lineNumber
        }
        entries.insert(entry, at: index)
        for index in entries.indices {
            entries[index].order = index
        }
    }

    private func markDirty() {
        hasUnsavedChanges = true
    }
}
