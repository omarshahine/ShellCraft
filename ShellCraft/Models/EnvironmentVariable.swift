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
