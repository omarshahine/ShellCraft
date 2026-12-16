import Foundation

struct BackupService {
    static var backupRoot: String {
        root(forTestFixture: ShellConfigParser.activeTestFixture)
    }

    static func root(forTestFixture fixture: String?) -> String {
        if let fixture { return fixture + ".backups" }
        return NSHomeDirectory() + "/.config/shellcraft/backups"
    }

    /// Creates a timestamped backup of a file
    static func backup(file path: String, root: String = backupRoot) throws {
        let expandedPath = path.expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expandedPath) else { return }

        let filename = URL(fileURLWithPath: expandedPath).lastPathComponent
        let backupDir = "\(root)/\(filename)"

        // Create backup directory if needed
        try FileManager.default.createDirectory(
            atPath: backupDir,
            withIntermediateDirectories: true
        )

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss.SSSSSS'Z'"
        let timestamp = formatter.string(from: Date()) + "." + UUID().uuidString

        let backupPath = "\(backupDir)/\(filename).\(timestamp)"
        try FileManager.default.copyItem(atPath: expandedPath, toPath: backupPath)

        // Clean up old backups (keep last 20)
        try pruneBackups(in: backupDir, keep: 20)
    }

    /// Lists backups for a given file
    static func listBackups(for filename: String) throws -> [BackupInfo] {
        let backupDir = "\(backupRoot)/\(filename)"
        guard FileManager.default.fileExists(atPath: backupDir) else { return [] }

        let contents = try FileManager.default.contentsOfDirectory(atPath: backupDir)
        return contents.compactMap { name in
            let path = "\(backupDir)/\(name)"
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let date = attributes?[.modificationDate] as? Date ?? Date()
            let size = attributes?[.size] as? Int ?? 0
            return BackupInfo(path: path, filename: name, date: date, size: size)
        }
        .sorted { $0.date > $1.date }
    }

    /// Restores a backup to the original location using an atomic rename pattern.
    /// The original file is moved aside before the backup is copied in, with rollback
    /// on failure to prevent data loss.
    static func restore(backup: BackupInfo, to originalPath: String, root: String = backupRoot) throws {
        let expandedPath = originalPath.expandingTildeInPath
        let stagedPath = expandedPath + ".shellcraft-restore-" + UUID().uuidString
        try FileManager.default.copyItem(atPath: backup.path, toPath: stagedPath)
        defer { try? FileManager.default.removeItem(atPath: stagedPath) }
        // Backup the current version before restoring
        try self.backup(file: originalPath, root: root)

        // Atomic restore: rename aside → copy backup → clean up
        let asidePath = expandedPath + ".shellcraft-aside-" + UUID().uuidString
        let hadOriginal = FileManager.default.fileExists(atPath: expandedPath)
        if hadOriginal { try FileManager.default.moveItem(atPath: expandedPath, toPath: asidePath) }
        do {
            try FileManager.default.copyItem(atPath: stagedPath, toPath: expandedPath)
            // Copy succeeded — remove the aside file
            try? FileManager.default.removeItem(atPath: asidePath)
        } catch {
            // Rollback: move the original back
            if hadOriginal { try? FileManager.default.moveItem(atPath: asidePath, toPath: expandedPath) }
            throw error
        }
    }

    private static func pruneBackups(in directory: String, keep: Int) throws {
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory)
        let sorted = contents.sorted()
        if sorted.count > keep {
            for filename in sorted.prefix(sorted.count - keep) {
                try FileManager.default.removeItem(atPath: "\(directory)/\(filename)")
            }
        }
    }
}

struct BackupInfo: Identifiable {
    let id = UUID()
    let path: String
    let filename: String
    let date: Date
    let size: Int

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}
