import Foundation

struct EnvironmentVariable: Identifiable, Hashable {
    let id: UUID
    var key: String
    var value: String {
        didSet {
            // An explicit value edit is editor input, rather than the original
            // shell expression. Key-only edits retain the expression syntax.
            if value != oldValue { shellExpression = nil }
        }
    }
    var shellExpression: String?
    var sourceFile: String
    var lineNumber: Int
    var isKeychainDerived: Bool

    var serializedLine: String {
        let expression = shellExpression ?? (isKeychainDerived ? value : nil)
        return ShellConfigWriter.generateExportLine(key: key, value: value, shellExpression: expression)
    }

    func updating(key: String, value: String, isKeychainDerived: Bool) -> EnvironmentVariable {
        var draft = self
        draft.key = key
        draft.value = value
        draft.isKeychainDerived = isKeychainDerived
        return draft
    }

    init(
        id: UUID = UUID(),
        key: String,
        value: String,
        sourceFile: String = "~/.zshrc",
        lineNumber: Int = 0,
        isKeychainDerived: Bool = false,
        shellExpression: String? = nil
    ) {
        self.id = id
        self.key = key
        self.value = value
        self.shellExpression = shellExpression
        self.sourceFile = sourceFile
        self.lineNumber = lineNumber
        self.isKeychainDerived = isKeychainDerived
    }
}
