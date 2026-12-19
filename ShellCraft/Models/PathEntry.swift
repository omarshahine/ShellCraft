import Foundation

struct PathEntry: Identifiable, Hashable {
    let id: UUID
    var path: String
    var expandedPath: String
    var exists: Bool
    var order: Int
    var sourceFile: String
    var lineNumber: Int?
    var fieldIndex: Int?
    let shellField: ShellLineParser.PathAssignment.Field?
    let isReadOnly: Bool

    init(
        id: UUID = UUID(),
        path: String,
        expandedPath: String = "",
        exists: Bool = true,
        order: Int = 0,
        sourceFile: String = "~/.zshrc",
        lineNumber: Int? = nil,
        fieldIndex: Int? = nil,
        shellField: ShellLineParser.PathAssignment.Field? = nil,
        isReadOnly: Bool = false
    ) {
        self.id = id
        self.path = path
        self.expandedPath = expandedPath.isEmpty ? path.expandingTildeInPath : expandedPath
        self.exists = exists
        self.order = order
        self.sourceFile = sourceFile
        self.lineNumber = lineNumber
        self.fieldIndex = fieldIndex
        self.shellField = shellField
        self.isReadOnly = isReadOnly
    }
}
