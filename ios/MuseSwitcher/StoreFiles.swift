import Foundation

/// JSON store files with a safety net, ported from Android
/// StoreFiles.kt. Every write keeps the previous good file as
/// <name>.bak; a file that no longer parses is quarantined to
/// <name>.unreadable-<timestamp> (never silently dropped) and the
/// .bak is restored in its place.
enum StoreFiles {

    /// Reads a store file. `validate` decides whether bytes parse;
    /// unreadable bytes are quarantined and the backup restored.
    static func read(_ url: URL, validate: (Data) -> Bool) -> Data? {
        if FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url), validate(data) {
                return data
            }
            quarantine(url)
            return readBackup(url, validate: validate)
        }
        return readBackup(url, validate: validate)
    }

    private static func readBackup(_ url: URL, validate: (Data) -> Bool) -> Data? {
        let backup = backupURL(url)
        guard FileManager.default.fileExists(atPath: backup.path) else { return nil }
        guard let data = try? Data(contentsOf: backup), validate(data) else {
            quarantine(backup)
            return nil
        }
        // Restore as the live file so the next .bak rotation starts
        // from known-good content again.
        try? data.write(to: url, options: .atomic)
        return data
    }

    static func backupURL(_ url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".bak")
    }

    private static func quarantine(_ url: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let target = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).unreadable-\(stamp)")
        try? FileManager.default.moveItem(at: url, to: target)
    }

    /// Serial queue for store writes. Encoding happens on the caller;
    /// the read-validate-rotate-write dance below used to run on the
    /// main thread on every save (cookie mirror, group mutation),
    /// which dropped frames while switching accounts with several
    /// accounts/groups stored. Writes stay strictly ordered, so a
    /// later save can never be overwritten by an earlier one landing
    /// late; `flush()` is the barrier for moments that must not lose
    /// the last save (app backgrounding).
    private static let writeQueue = DispatchQueue(
        label: "muse-switcher.store-files", qos: .utility)

    /// Blocks until every queued write has landed.
    static func flush() {
        writeQueue.sync {}
    }

    /// Atomic write, keeping the previous file as .bak first. The
    /// previous file only rotates into .bak when it still parses, so
    /// a corrupt live file never overwrites a good backup. Runs on
    /// the serial write queue, not the caller's thread.
    static func write(_ data: Data, to url: URL, validate: @escaping (Data) -> Bool) {
        writeQueue.async {
            if let current = try? Data(contentsOf: url), validate(current) {
                try? current.write(to: backupURL(url), options: .atomic)
            }
            try? data.write(to: url, options: .atomic)
        }
    }
}
