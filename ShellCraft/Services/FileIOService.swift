import Foundation

struct FileIOService {
    /// Reads a file and returns its contents as a string
    static func readFile(at path: String) throws -> String {
        let expandedPath = path.expandingTildeInPath
        return try String(contentsOfFile: expandedPath, encoding: .utf8)
    }

    /// Reads a file and returns its lines
    static func readLines(at path: String) throws -> [String] {
        let content = try readFile(at: path)
        return content.components(separatedBy: "\n")
    }

    static func readLinesIfPresent(at path: String) throws -> [String] {
        do {
            return try readLines(at: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    /// Atomically writes content to a file (write to temp, then rename)
    static func writeFile(at path: String, content: String, backup: Bool = true, backupRoot: String = BackupService.backupRoot) throws {
        // Resolve symlinks so atomic writes target the real file, not the symlink
        let expandedPath = URL(fileURLWithPath: path.expandingTildeInPath)
            .resolvingSymlinksInPath().path
        let url = URL(fileURLWithPath: expandedPath)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDirectory), isDirectory.boolValue {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        // Create backup before writing
        if backup && FileManager.default.fileExists(atPath: expandedPath) {
            try BackupService.backup(file: expandedPath, root: backupRoot)
        }

        // Atomic write: write to temp file, then rename
        let tempPath = expandedPath + ".tmp.\(UUID().uuidString)"
        let tempURL = URL(fileURLWithPath: tempPath)

        try content.write(to: tempURL, atomically: false, encoding: .utf8)

        // Preserve original permissions if file exists
        if FileManager.default.fileExists(atPath: expandedPath) {
            let attributes = try FileManager.default.attributesOfItem(atPath: expandedPath)
            if let permissions = attributes[.posixPermissions] as? NSNumber {
                try FileManager.default.setAttributes(
                    [.posixPermissions: permissions],
                    ofItemAtPath: tempPath
                )
            }
        }

        // Atomic rename
        if FileManager.default.fileExists(atPath: expandedPath) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: url)
        }
    }

    /// Checks if a file exists
    static func fileExists(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: path.expandingTildeInPath)
    }

    /// Returns the modification date of a file
    static func modificationDate(of path: String) -> Date? {
        let expandedPath = path.expandingTildeInPath
        let attributes = try? FileManager.default.attributesOfItem(atPath: expandedPath)
        return attributes?[.modificationDate] as? Date
    }
}
