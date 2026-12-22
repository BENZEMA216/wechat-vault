import Darwin
import Foundation

/// Atomic JSON settings store with 0o600 permissions and fail-closed corruption backup.
public final class SettingsStore {
    public let fileURL: URL
    private let fm = FileManager.default

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("RAW CONTEXT", isDirectory: true)
                .appendingPathComponent("WeChatForAgent", isDirectory: true)
                .appendingPathComponent("settings.json")
        }
    }

    /// Fail-closed fallback returned whenever an existing `settings.json` is corrupt/unreadable:
    /// disables passive ambient capture & auto-archiving and enables redaction so previously excluded
    /// chats can never be silently captured after settings corruption.
    public static func failClosedFallback() -> AppSettings {
        AppSettings(
            defaultRedaction: .allEnabled,
            ambientEnabled: false,
            ambientOCREnabled: false,
            ambientNotifEnabled: false,
            captureScopeMode: .whitelistOnly,
            watchedTitles: [],
            excludedTitles: [],
            rawMemorySyncEnabled: false,
            clipboardAutoWatchEnabled: false,
            clipboardAutoArchiveEnabled: false,
            rawMemoryHubEnabled: false,
            rawMemoryIncludeLocalOnly: false,
            captureImagesInOCR: false,
            enrichLinksAndOriginalMedia: false
        )
    }

    private var corruptSentinelURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(".settings.json.corrupt-lock")
    }

    private var lockFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(".settings.json.lock")
    }

    /// Serializes corrupt recovery and `save(_:)` across both threads and processes using macOS `O_EXLOCK`.
    /// Fails closed (throws) if the lock cannot be acquired — NEVER writes to `settings.json` unlocked.
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = Darwin.open(lockFileURL.path, O_CREAT | O_RDWR | O_EXLOCK, 0o600)
        guard fd >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        _ = chmod(lockFileURL.path, 0o600)
        defer {
            _ = Darwin.close(fd)
        }
        return try body()
    }

    public func load() -> AppSettings {
        guard fm.fileExists(atPath: fileURL.path) else {
            if fm.fileExists(atPath: corruptSentinelURL.path) {
                return Self.failClosedFallback()
            }
            return AppSettings()
        }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            return recoverCorruptSettings(rawData: nil)
        }
        do {
            let decoder = JSONDecoder()
            return try decoder.decode(AppSettings.self, from: rawData)
        } catch {
            return recoverCorruptSettings(rawData: rawData)
        }
    }

    private func recoverCorruptSettings(rawData: Data?) -> AppSettings {
        let fallback = Self.failClosedFallback()
        let recovered: AppSettings? = try? withFileLock {
            // Re-check disk inside the lock: if a concurrent `save(_:)` ALREADY persisted a valid
            // user configuration (or a sibling already replaced corrupt bytes with `failClosedFallback()`),
            // NEVER overwrite the valid file or re-create the corrupt sentinel!
            if let current = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(AppSettings.self, from: current)
            {
                return fm.fileExists(atPath: corruptSentinelURL.path) ? fallback : decoded
            }

            // Race-free fail-closed recovery for concurrent processes & repeat launches:
            // 1) Write the 0o600 corrupt sentinel FIRST (before touching `settings.json`).
            // 2) Persist the ALREADY-READ `rawData` using O_CREAT|O_EXCL on a content-hashed backup
            //    filename so concurrent readers produce at most ONE backup per unique corrupt payload.
            // 3) Atomically replace `settings.json` in place with `failClosedFallback()` via `rename(2)`.
            let ts = Int(Date().timeIntervalSince1970)
            let dir = fileURL.deletingLastPathComponent()

            let sentinelFD = Darwin.open(corruptSentinelURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if sentinelFD >= 0 {
                let payload = Data("corrupt_at=\(ts)\n".utf8)
                payload.withUnsafeBytes { buf in
                    if let base = buf.baseAddress {
                        _ = Darwin.write(sentinelFD, base, buf.count)
                    }
                }
                _ = Darwin.close(sentinelFD)
                _ = chmod(corruptSentinelURL.path, 0o600)
            }

            if let rawData, !rawData.isEmpty {
                let digest = TextSanitizer.sha256Prefix(rawData.base64EncodedString(), length: 12)
                let backup = dir.appendingPathComponent("settings.json.corrupt-\(digest)")
                let fd = Darwin.open(backup.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
                if fd >= 0 {
                    rawData.withUnsafeBytes { buf in
                        if let base = buf.baseAddress {
                            _ = Darwin.write(fd, base, buf.count)
                        }
                    }
                    _ = Darwin.close(fd)
                    _ = chmod(backup.path, 0o600)
                }
            }

            try? saveUnlocked(fallback, clearCorruptSentinel: false)
            return fallback
        }
        return recovered ?? fallback
    }

    public func save(_ settings: AppSettings) throws {
        try withFileLock {
            try saveUnlocked(settings, clearCorruptSentinel: true)
        }
    }

    private func saveUnlocked(_ settings: AppSettings, clearCorruptSentinel: Bool) throws {
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        let tmp = dir.appendingPathComponent(".settings.json.tmp.\(UUID().uuidString)")
        // Create temp file directly with 0o600 so there is zero umask exposure window.
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = chmod(tmp.path, 0o600)
        if Darwin.rename(tmp.path, fileURL.path) != 0 {
            let err = Darwin.errno
            try? fm.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        if clearCorruptSentinel {
            try? fm.removeItem(at: corruptSentinelURL)
        }
    }
}
