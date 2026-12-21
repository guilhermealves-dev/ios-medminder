import Foundation

/// A small, dependency-free JSON file store with schema versioning,
/// atomic writes, a last-known-good backup and quarantine of corrupt files.
///
/// On-disk formats:
/// - Schema 1 (legacy): a bare JSON array of items, e.g. `[ {...}, {...} ]`.
/// - Schema 2 (current): an envelope object,
///   `{ "schemaVersion": 2, "items": [ {...}, {...} ] }`.
///
/// Loading a legacy file migrates it in memory; the next save rewrites it in
/// the current envelope format. A file that cannot be decoded is never
/// silently discarded: the backup (`<file>.bak`) is tried first, and if that
/// also fails the corrupt file is moved aside to
/// `<name>.corrupt-<timestamp>.json` so the data can still be recovered
/// manually. A file written by a newer schema version is left untouched and
/// saving is refused, so an older build can never overwrite newer data.
public final class JSONFileStore<Item: Codable> {

    public static var currentSchemaVersion: Int { 2 }

    public enum LoadOutcome {
        /// Items decoded from the main file. `migratedFromLegacy` is true when
        /// the file still used the schema 1 bare-array format.
        case loaded(items: [Item], migratedFromLegacy: Bool)
        /// The main file was corrupt and items came from the backup instead.
        case recoveredFromBackup(items: [Item])
        /// No file existed yet (first launch).
        case empty
        /// The main file (and backup, if any) could not be decoded. The
        /// corrupt main file was moved to the given quarantine URL.
        case corruptedQuarantined(quarantineURL: URL)
        /// The file uses a schema newer than this build understands. It was
        /// left untouched and `save` will refuse to overwrite it.
        case unsupportedSchema(version: Int)
    }

    public enum StoreError: Error {
        case unsupportedSchema(version: Int)
        /// The new file was written but did not decode back to the same
        /// number of items; the previous file was restored from backup.
        case writeVerificationFailed
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var items: [Item]
    }

    /// Only the schema version, so a future format can be detected even when
    /// its `items` payload no longer decodes with the current models.
    private struct SchemaProbe: Decodable {
        var schemaVersion: Int
    }

    public let fileURL: URL
    private let fileManager: FileManager
    private var unsupportedSchemaVersion: Int?

    public var backupURL: URL {
        fileURL.appendingPathExtension("bak")
    }

    /// One-time, never-overwritten copy of the original legacy (schema 1)
    /// file, taken before the first migration write replaces it.
    public var legacyBackupURL: URL {
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        return fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(baseName).legacy-backup.json")
    }

    public init(directory: URL, fileName: String, fileManager: FileManager = .default) {
        self.fileURL = directory.appendingPathComponent(fileName)
        self.fileManager = fileManager
    }

    // MARK: - Loading

    public func load() -> LoadOutcome {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            // Main file gone but a backup remains: recover from it rather
            // than starting empty.
            if let items = decodeFile(at: backupURL) {
                return .recoveredFromBackup(items: items)
            }
            return .empty
        }

        if let data = try? Data(contentsOf: fileURL) {
            if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data),
               probe.schemaVersion > Self.currentSchemaVersion {
                unsupportedSchemaVersion = probe.schemaVersion
                return .unsupportedSchema(version: probe.schemaVersion)
            }
            if let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
               envelope.schemaVersion == Self.currentSchemaVersion {
                return .loaded(items: envelope.items, migratedFromLegacy: false)
            }
            if let legacyItems = try? JSONDecoder().decode([Item].self, from: data) {
                return .loaded(items: legacyItems, migratedFromLegacy: true)
            }
        }

        // Main file exists but does not decode: try the backup before
        // giving up on the data.
        if let items = decodeFile(at: backupURL) {
            quarantineCorruptMainFile()
            return .recoveredFromBackup(items: items)
        }

        let quarantineURL = quarantineCorruptMainFile()
        return .corruptedQuarantined(quarantineURL: quarantineURL)
    }

    /// Decodes a file in either the current envelope or the legacy format.
    /// Returns nil when the file is missing, corrupt or from a newer schema.
    private func decodeFile(at url: URL) -> [Item]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data) {
            guard probe.schemaVersion == Self.currentSchemaVersion,
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
            else { return nil }
            return envelope.items
        }
        return try? JSONDecoder().decode([Item].self, from: data)
    }

    /// True when the file is a schema 1 bare array (pre-envelope format).
    private func isLegacyFormat(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        if (try? JSONDecoder().decode(SchemaProbe.self, from: data)) != nil {
            return false
        }
        return (try? JSONDecoder().decode([Item].self, from: data)) != nil
    }

    /// Moves the corrupt main file aside, preserving its bytes. Returns the
    /// quarantine URL (the original URL if the move itself failed, in which
    /// case the file is still preserved in place).
    @discardableResult
    private func quarantineCorruptMainFile() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let quarantineURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(baseName).corrupt-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        do {
            try fileManager.moveItem(at: fileURL, to: quarantineURL)
            return quarantineURL
        } catch {
            return fileURL
        }
    }

    // MARK: - Saving

    public func save(_ items: [Item]) throws {
        if let version = unsupportedSchemaVersion {
            throw StoreError.unsupportedSchema(version: version)
        }

        // Preserve the previous decodable file before replacing it. If the
        // backup cannot be made, abort the save and leave the original
        // file exactly as it was — migration must never be the step that
        // loses the only copy of the user's data.
        var madeBackup = false
        if fileManager.fileExists(atPath: fileURL.path), decodeFile(at: fileURL) != nil {
            if isLegacyFormat(at: fileURL),
               !fileManager.fileExists(atPath: legacyBackupURL.path) {
                try fileManager.copyItem(at: fileURL, to: legacyBackupURL)
            }
            let tempBackupURL = backupURL.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
            try fileManager.copyItem(at: fileURL, to: tempBackupURL)
            try? fileManager.removeItem(at: backupURL)
            try fileManager.moveItem(at: tempBackupURL, to: backupURL)
            madeBackup = true
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(
            Envelope(schemaVersion: Self.currentSchemaVersion, items: items)
        )
        // Atomic write: readers either see the old file or the new one,
        // never a half-written file if the app is killed mid-save.
        try data.write(to: fileURL, options: [.atomic])

        // Validate what actually landed on disk before trusting it. If the
        // new file does not decode back, restore the previous file from
        // the backup and report the failure instead of keeping bad data.
        guard let written = decodeFile(at: fileURL), written.count == items.count else {
            if madeBackup, let backupData = try? Data(contentsOf: backupURL) {
                try? backupData.write(to: fileURL, options: [.atomic])
            }
            throw StoreError.writeVerificationFailed
        }
    }

    /// Removes the backup. Used when the user explicitly clears all data,
    /// so cleared data does not linger in the backup file.
    public func removeBackup() {
        try? fileManager.removeItem(at: backupURL)
    }
}
