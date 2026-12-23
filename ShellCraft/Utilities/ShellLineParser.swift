import Foundation

struct ShellLineParser {
    // MARK: - Alias Patterns
    nonisolated(unsafe) static let aliasPattern = /^alias\s+([^\s=]+)=(.+)$/
    nonisolated(unsafe) static let commentedAliasPattern = /^#\s*alias\s+([^\s=]+)=(.+)$/

    // MARK: - Function Patterns
    nonisolated(unsafe) static let functionStartPattern = /^(\w[\w-]*)\(\)\s*\{/
    nonisolated(unsafe) static let functionKeywordPattern = /^function\s+(\w[\w-]*)\s*(\(\))?\s*\{/

    // MARK: - PATH Assignments

    nonisolated(unsafe) private static let pathAssignmentHead = /^[ \t]*(?:export[ \t]+)?PATH=/

    struct PathAssignment {
        struct Field: Hashable {
            let source: String
            let openingQuote: Character?
            let closingQuote: Character?
            let value: String

            var editablePath: String? {
                let inheritsPATH = openingQuote != "'" && (source == "$PATH" || source == "${PATH}")
                return value.isEmpty || inheritsPATH ? nil : value
            }

            enum ImportIdentity: Hashable {
                enum Part: Hashable {
                    case literal(Character)
                    case homeDirectory
                    case variable(String)
                    case parameterExpression(String)
                }

                case parts([Part])
                case legacyValue(String)
            }

            var importIdentity: ImportIdentity {
                var parts: [ImportIdentity.Part] = []
                var remaining = source[...]
                var quote = openingQuote
                if quote == nil && remaining.first == "~" {
                    guard remaining == "~" || remaining.hasPrefix("~/") else { return .legacyValue(value) }
                    parts.append(.homeDirectory)
                    remaining.removeFirst()
                }

                while let character = remaining.popFirst() {
                    if character == "\\" && quote != "'", let next = remaining.first {
                        if quote == nil || "$`\\\"".contains(next) {
                            remaining.removeFirst()
                            parts.append(.literal(next))
                        } else {
                            parts.append(.literal(character))
                        }
                    } else if character == "$" && quote != "'" {
                        if let variable = remaining.prefixMatch(of: /^([a-zA-Z_][a-zA-Z0-9_]*)/) {
                            parts.append(.variable(String(variable.1)))
                            remaining = remaining[variable.range.upperBound...]
                        } else if let variable = remaining.prefixMatch(of: /^\{([a-zA-Z_][a-zA-Z0-9_]*)\}/) {
                            parts.append(.variable(String(variable.1)))
                            remaining = remaining[variable.range.upperBound...]
                        } else if remaining.first == "{" {
                            let expression = Array("$" + remaining)
                            guard let end = parameterEnd(in: expression, at: 0) else { return .legacyValue(value) }
                            parts.append(.parameterExpression(String(expression.prefix(end))))
                            remaining = remaining.dropFirst(end - 1)
                        } else {
                            return .legacyValue(value)
                        }
                    } else if character == quote {
                        quote = nil
                    } else if quote == nil && (character == "'" || character == "\"") {
                        quote = character
                    } else {
                        parts.append(.literal(character))
                    }
                }
                return .parts(parts)
            }

            static let inheritedPATH = Self(source: "$PATH", openingQuote: "\"",
                                            closingQuote: "\"", value: "$PATH")

            static func newPath(_ path: String) -> Self {
                if path == "~" {
                    return Self(source: path, openingQuote: nil, closingQuote: nil, value: path)
                }
                let hasTilde = path.hasPrefix("~/")
                let literal = path.replacingOccurrences(of: #"\$"#, with: "$")
                let characters = Array(path.dropFirst(hasTilde ? 2 : 0))
                var source = ""
                var index = 0
                while index < characters.count {
                    let character = characters[index]
                    let next = index + 1
                    if character == "\\", next < characters.count, characters[next] == "$" {
                        source += "\\$"
                        index += 2
                        continue
                    }
                    if character == "$", next < characters.count {
                        let end = parameterEnd(in: characters, at: index) ?? next
                        if end > next {
                            source += String(characters[index..<end])
                            index = end
                            continue
                        }
                        if characters[next].isLetter || characters[next] == "_" {
                            index = next + 1
                            while index < characters.count, isVariableCharacter(characters[index]) { index += 1 }
                            source += "$" + String(characters[next..<index])
                            continue
                        }
                    }
                    source += String(character).doubleQuoted.dropFirst().dropLast()
                    index += 1
                }
                if hasTilde {
                    return Self(source: "~/" + "\"" + source, openingQuote: nil, closingQuote: "\"", value: literal)
                }
                return Self(source: source, openingQuote: "\"", closingQuote: "\"", value: literal)
            }
        }

        let prefix: String
        let fields: [Field]
        let comment: String
        var readOnlyExpression: String? = nil

        func replacingFields(with fields: [Field]) -> String {
            prefix + Self.render(fields) + comment
        }

        static func render(_ fields: [Field]) -> String {
            var result = ""
            var quote: Character?
            for (index, field) in fields.enumerated() {
                if quote != field.openingQuote, let quote { result.append(quote) }
                if index > 0 { result.append(":") }
                if quote != field.openingQuote, let openingQuote = field.openingQuote {
                    result.append(openingQuote)
                }
                result += field.source
                quote = field.closingQuote
            }
            if let quote { result.append(quote) }
            return result
        }
    }

    private static func parameterEnd(in characters: [Character], at start: Int) -> Int? {
        guard start + 1 < characters.count, characters[start + 1] == "{" else { return nil }
        var depth = 1
        var quote: Character?
        var escaped = false
        var previous: Character?
        for index in (start + 2)..<characters.count {
            let character = characters[index]
            defer { previous = character }
            if escaped {
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if quote != "'", character == "`" || (character == "(" && previous == "$") {
                return nil
            } else if let activeQuote = quote {
                if character == activeQuote { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
        }
        return nil
    }

    static func parsePathAssignment(_ line: String) -> PathAssignment? {
        guard let match = line.prefixMatch(of: pathAssignmentHead) else { return nil }
        let prefix = String(match.0)
        let rhs = line[match.range.upperBound...]
        var fields: [PathAssignment.Field] = []
        var quote: Character?
        var openingQuote: Character?
        var escaped = false
        var fieldStart = rhs.startIndex
        var value = ""
        var spaceStart: String.Index?
        var closingDelimiter: (index: String.Index, quote: Character)?

        func finishField(at end: String.Index) {
            var source = rhs[fieldStart..<end]
            var startQuote = openingQuote
            var endQuote = quote
            if startQuote == nil, let first = source.first, first == "'" || first == "\"" {
                startQuote = first
                source = source.dropFirst()
            }
            if let closingDelimiter, rhs.index(after: closingDelimiter.index) == end, !source.isEmpty {
                endQuote = closingDelimiter.quote
                source = source.dropLast()
            }
            fields.append(.init(source: String(source), openingQuote: startQuote, closingQuote: endQuote, value: value))
        }

        let characters = Array(rhs)
        var expansionEnd = 0
        func readOnly() -> PathAssignment {
            PathAssignment(prefix: prefix, fields: [], comment: "", readOnlyExpression: String(rhs).trimmed)
        }

        for (offset, index) in rhs.indices.enumerated() {
            guard offset >= expansionEnd else { continue }
            let character = rhs[index]
            let next = offset + 1 < characters.count ? characters[offset + 1] : nil
            if let spaceStart, !character.isWhitespace {
                guard character == "#" else { return readOnly() }
                finishField(at: spaceStart)
                return PathAssignment(prefix: prefix, fields: fields, comment: String(rhs[spaceStart...]))
            }
            if escaped {
                if quote == "\"", !"$`\\\"".contains(character) { value.append("\\") }
                value.append(character)
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if quote != "'", character == "$", next == "{" {
                guard let end = parameterEnd(in: characters, at: offset) else { return readOnly() }
                value += String(characters[offset..<end])
                expansionEnd = end
            } else if quote != "'", character == "`" || (character == "$" && next == "(") {
                return readOnly()
            } else if character == ":" {
                finishField(at: index)
                fieldStart = rhs.index(after: index)
                openingQuote = quote
                closingDelimiter = nil
                value = ""
            } else if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                    closingDelimiter = (index, activeQuote)
                } else {
                    value.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character.isWhitespace {
                spaceStart = spaceStart ?? index
                continue
            } else if ";&|<>".contains(character) {
                return readOnly()
            } else {
                value.append(character)
            }
        }
        guard quote == nil, !escaped else { return readOnly() }
        finishField(at: spaceStart ?? rhs.endIndex)
        return PathAssignment(prefix: prefix, fields: fields, comment: "")
    }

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

    static func isFunctionDescription(_ line: String) -> Bool {
        line.trimmed.hasPrefix("#") && parseAlias(from: line) == nil
    }

    /// Locate a lookup's service word without executing or expanding it.
    static func keychainServiceArgument(in expression: String) -> (name: String, range: Range<String.Index>)? {
        guard expression.hasPrefix("$("), expression.hasSuffix(")") else { return nil }
        let limit = expression.index(before: expression.endIndex)
        var cursor = expression.index(expression.startIndex, offsetBy: 2)
        var words: [(String, Range<String.Index>)] = []
        while cursor < limit {
            while cursor < limit && expression[cursor].isWhitespace { cursor = expression.index(after: cursor) }
            guard cursor < limit else { break }
            let start = cursor
            var value = ""
            var quote: Character?
            var escaped = false
            while cursor < limit {
                let character = expression[cursor]
                if escaped {
                    if quote == "\"" && !"$`\"\\\n".contains(character) { value.append("\\") }
                    value.append(character)
                    escaped = false
                } else if character == "\\" && quote != "'" { escaped = true }
                else if let current = quote {
                    if character == current { quote = nil } else { value.append(character) }
                } else if character == "'" || character == "\"" { quote = character }
                else if character.isWhitespace { break }
                else { value.append(character) }
                cursor = expression.index(after: cursor)
            }
            guard quote == nil && !escaped else { return nil }
            words.append((value, start..<cursor))
        }
        guard words.count >= 2, words[0].0 == "security", words[1].0 == "find-generic-password" else { return nil }
        var index = 2
        while index + 1 < words.count {
            if words[index].0 == "-s" {
                let service = words[index + 1]
                guard !service.0.contains("$(") else { return nil }
                return (service.0, service.1)
            }
            index += words[index].0 == "-a" ? 2 : 1
        }
        return nil
    }

    /// Checks if a line is blank
    static func isBlank(_ line: String) -> Bool {
        line.trimmed.isEmpty
    }

    /// Tries to parse an alias from a line
    static func parseAlias(from line: String) -> (name: String, expansion: String, enabled: Bool, category: AliasCategory?)? {
        let (definition, category) = aliasCategoryMetadata(in: line)
        let trimmedLine = definition.trimmed

        if let match = trimmedLine.wholeMatch(of: aliasPattern) {
            let name = String(match.1)
            let expansion = unquote(String(match.2))
            return (name, expansion, true, category)
        }

        if let match = trimmedLine.wholeMatch(of: commentedAliasPattern) {
            let name = String(match.1)
            let expansion = unquote(String(match.2))
            return (name, expansion, false, category)
        }

        return nil
    }

    private static func aliasCategoryMetadata(in line: String) -> (String, AliasCategory?) {
        guard let marker = line.range(of: " # shellcraft-category: ", options: .backwards),
              let category = AliasCategory(rawValue: String(line[marker.upperBound...]).trimmed) else { return (line, nil) }
        let prefix = String(line[..<marker.lowerBound])
        var quote: Character?
        var escaped = false
        for character in prefix {
            if escaped { escaped = false }
            else if character == "\\" && quote != "'" { escaped = true }
            else if let current = quote { if character == current { quote = nil } }
            else if character == "'" || character == "\"" { quote = character }
        }
        guard quote == nil && !escaped else { return (line, nil) }
        return (prefix, category)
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
    static func parseExport(from line: String) -> (key: String, value: String, expression: String)? {
        // Preserve trailing shell syntax for key-only edits and export/import.
        let trimmedLine = String(line.drop(while: { $0 == " " || $0 == "\t" }))
        guard let match = trimmedLine.wholeMatch(of: exportPattern) else { return nil }
        let key = String(match.1)
        let value = unquote(String(match.2))
        return (key, value, String(match.2))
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
        return path
    }

    /// Decode one word without interpreting or executing shell substitutions.
    private static func firstShellWord(_ text: String) -> String? {
        let chars = Array(text)
        var word = ""
        var quote: Character?
        var escaped = false
        var started = false
        var index = 0
        while index < chars.count {
            let character = chars[index]
            if escaped {
                if quote == "\"" && !"$`\"\\\n".contains(character) { word.append("\\") }
                if character != "\n" { word.append(character) }
                escaped = false
                started = true
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if character == "$" && quote != "'" {
                let remaining = String(chars[index...])
                if remaining.hasPrefix("${HOME}") {
                    word += NSHomeDirectory()
                    index += 6
                } else if remaining.hasPrefix("$HOME"), index + 5 == chars.count || !isVariableCharacter(chars[index + 5]) {
                    word += NSHomeDirectory()
                    index += 4
                } else { word.append(character) }
                started = true
            } else if let current = quote {
                if character == current { quote = nil } else { word.append(character) }
                started = true
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character.isWhitespace || ";&|<>".contains(character) || (character == "#" && !started) {
                break
            } else {
                if character == "~" && !started && (index + 1 == chars.count || chars[index + 1] == "/") {
                    word += NSHomeDirectory()
                } else { word.append(character) }
                started = true
            }
            index += 1
        }
        return quote == nil && !escaped && !word.isEmpty ? word : nil
    }

    private static func isVariableCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    /// Scan each block once, then validate all candidates in one shell process.
    /// No candidate prefix is repeatedly written, parsed, or launched.
    static func functionRanges(
        in lines: [String],
        validate: ([Int: String]) -> Set<Int> = validShellFragments
    ) -> [Int: Int] {
        functionBoundaries(in: lines, validate: validate).validated
    }

    struct FunctionBoundaries {
        var lexical: [Int: Int]
        var validated: [Int: Int]
        var bodies: [Int: String]
    }

    private struct ParameterContext {
        var acceptsSubscript: Bool
        var hasName = false
        var flagsDepth = 0
    }

    static func functionBoundaries(
        in lines: [String],
        validate: ([Int: String]) -> Set<Int> = validShellFragments
    ) -> FunctionBoundaries {
        var candidates: [Int: Int] = [:]
        var bodies: [Int: String] = [:]
        var index = 0
        while index < lines.count {
            guard parseFunctionStart(from: lines[index]) != nil else { index += 1; continue }
            guard let end = lexicalFunctionEnd(in: lines, startingAt: index) else { break }
            candidates[index] = end.line
            bodies[index] = functionBody(in: lines, startingAt: index, endingAt: end)
            index = end.line + 1
        }
        guard !candidates.isEmpty else { return FunctionBoundaries(lexical: [:], validated: [:], bodies: [:]) }
        var content: [Int: String] = [:]
        for (start, end) in candidates { content[start] = lines[start...end].joined(separator: "\n") + "\n" }
        let valid = validate(content)
        return FunctionBoundaries(lexical: candidates, validated: candidates.filter { valid.contains($0.key) }, bodies: bodies)
    }

    /// Keep code on delimiter lines as well as every interior source line.
    /// Omit only whitespace-only padding on the delimiter lines themselves.
    private static func functionBody(in lines: [String], startingAt start: Int, endingAt end: (line: Int, column: Int)) -> String {
        guard let open = lines[start].firstIndex(of: "{") else { return "" }
        let bodyStart = lines[start].index(after: open)
        let bodyEnd = lines[end.line].index(lines[end.line].startIndex, offsetBy: end.column)
        if start == end.line { return String(lines[start][bodyStart..<bodyEnd]) }
        let first = String(lines[start][bodyStart...])
        let last = String(lines[end.line][..<bodyEnd])
        var body: [String] = []
        if !first.trimmed.isEmpty { body.append(first) }
        body.append(contentsOf: lines[(start + 1)..<end.line])
        if !last.trimmed.isEmpty { body.append(last) }
        return body.joined(separator: "\n")
    }

    /// Quoting, escapes, comments, parameter braces and heredocs participate in
    /// locating a candidate; the shell still confirms its syntax before editing.
    private static func lexicalFunctionEnd(in lines: [String], startingAt start: Int) -> (line: Int, column: Int)? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var dollarQuoted = false
        var dollarPrefix = false
        var heredocs: [(String, Bool)] = []
        var arithmeticDepth = 0
        var arithmeticBracketDepth = 0
        var parameters: [ParameterContext] = []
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
                let unescapedDollar = char == "$" && !escaped && quote == nil
                if escaped { escaped = false }
                else if char == "\\" && (quote != "'" || dollarQuoted) { escaped = true }
                else if let current = quote {
                    if char == current { quote = nil; dollarQuoted = false }
                }
                else if char == "\"" || char == "'" || char == "`" {
                    quote = char
                    dollarQuoted = char == "'" && dollarPrefix
                }
                else if arithmeticBracketDepth > 0 {
                    if char == "[" { arithmeticBracketDepth += 1 }
                    if char == "]" { arithmeticBracketDepth -= 1 }
                }
                else if char == "[" && ((parameters.last.map { $0.acceptsSubscript && $0.hasName && $0.flagsDepth == 0 } ?? false) || (index > 0 && chars[index - 1] == "$")) { arithmeticBracketDepth = 1 }
                else if arithmeticDepth > 0 {
                    if char == "(" { arithmeticDepth += 1 }
                    if char == ")" { arithmeticDepth -= 1 }
                }
                else if char == "(" && index + 1 < chars.count && chars[index + 1] == "(" && (wordStart || (index > 0 && chars[index - 1] == "$")) {
                    arithmeticDepth = 2
                    dollarPrefix = false
                    index += 2
                    continue
                }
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
                else if char == "{" {
                    depth += 1
                    if dollarPrefix || !parameters.isEmpty { parameters.append(ParameterContext(acceptsSubscript: dollarPrefix)) }
                }
                else if char == "}" {
                    if !parameters.isEmpty {
                        parameters.removeLast()
                        if !parameters.isEmpty && parameters[parameters.count - 1].acceptsSubscript {
                            parameters[parameters.count - 1].hasName = true
                        }
                    }
                    depth -= 1
                    if depth == 0 { return (lineIndex, index) }
                }
                if quote == nil && arithmeticBracketDepth == 0 && !parameters.isEmpty {
                    let context = parameters.count - 1
                    if parameters[context].acceptsSubscript {
                        if parameters[context].flagsDepth > 0 {
                            if char == "(" { parameters[context].flagsDepth += 1 }
                            if char == ")" { parameters[context].flagsDepth -= 1 }
                        } else if char == "(" && !parameters[context].hasName {
                            parameters[context].flagsDepth = 1
                        } else if ":-+?/%".contains(char) || (char == "=" && parameters[context].hasName) {
                            parameters[context].acceptsSubscript = false
                        } else if isVariableCharacter(char) || "@*".contains(char) {
                            parameters[context].hasName = true
                        }
                    }
                }
                wordStart = char.isWhitespace || ";&|()".contains(char)
                dollarPrefix = unescapedDollar
                index += 1
            }
            // A backslash-newline continues the current shell word.
            escaped = false
            dollarPrefix = false
        }
        return nil
    }

    /// Locate an assignment that can accept new rows, or use the end of the
    /// file when the last top-level assignment cannot be edited in place.
    static func pathInsertionPoint(in lines: [String]) -> Int? {
        let endOfFile = lines.count + 1
        var prefixes: [Int: String] = [:]
        var needsCommand = false
        var joinsNextLine = false
        for (index, line) in lines.enumerated() {
            // The final empty component represents the file's terminal newline.
            if index == lines.count - 1 && line.isEmpty { break }
            let trimmed = line.trimmed
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                joinsNextLine = false
                continue
            }
            if !needsCommand, !joinsNextLine, line.prefixMatch(of: pathAssignmentHead) != nil {
                let lineNumber = index + 1
                prefixes[lineNumber] = lines.prefix(lineNumber).joined(separator: "\n") + "\n"
            }
            let continuation = commandContinuation(in: line)
            if trimmed != "\\" { needsCommand = continuation.needsCommand }
            joinsNextLine = continuation.joinsNextLine
        }
        guard !needsCommand, !joinsNextLine else { return nil }
        prefixes[endOfFile] = lines.joined(separator: "\n") + "\n"
        let valid = validShellFragments(prefixes)
        guard valid.contains(endOfFile) else { return nil }
        return valid.filter { $0 != endOfFile }.max() ?? endOfFile
    }

    // A trailing operator can compile at EOF even when the next command
    // becomes its right-hand side. Ignore operators inside inline comments.
    private static func commandContinuation(in line: String) -> (needsCommand: Bool, joinsNextLine: Bool) {
        func endsInOperator(_ source: String) -> Bool {
            source.hasSuffix("&&") || source.hasSuffix("|") || source.hasSuffix("|&")
        }

        var quote: Character?
        var escaped = false
        var wordStart = true
        var possibleMultilineContinuation = false
        for (index, character) in zip(line.indices, line) {
            if escaped {
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if let activeQuote = quote {
                if character == activeQuote { quote = nil }
            } else if character == "'" || character == "\"" || character == "`" {
                quote = character
            } else if character == "#" && wordStart && !line[..<index].hasSuffix("(") {
                return (endsInOperator(line[..<index].trimmingCharacters(in: .whitespaces)), false)
            }
            if character == "#", quote != nil,
               endsInOperator(line[..<index].trimmingCharacters(in: .whitespaces)) {
                possibleMultilineContinuation = true
            }
            wordStart = quote == nil && (character.isWhitespace || ";&|()".contains(character))
        }
        // An open quote may be a closing quote from a previous physical line.
        let command = escaped ? line.dropLast().trimmingCharacters(in: .whitespaces) : line.trimmed
        return (endsInOperator(command) || (quote != nil && possibleMultilineContinuation), escaped)
    }

    private static func validShellFragments(_ blocks: [Int: String]) -> Set<Int> {
        guard !blocks.isEmpty else { return [] }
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
