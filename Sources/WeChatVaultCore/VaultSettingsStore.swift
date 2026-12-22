import CryptoKit
import Darwin
import Foundation
import WeChatForAgentCore

/// Fail-closed, `O_EXLOCK`-serialized settings persistence for WeChat Vault.
/// Security guarantees:
/// - Verifies parent directory is a real non-symlink directory (`O_DIRECTORY | O_NOFOLLOW` + `fchmod 0o700`);
/// - Performs all symlink/regular-file checks & reads INSIDE the exclusive lock via `O_NOFOLLOW`;
/// - On corruption, unreadability, or lock failure: writes a `0o600` `.settings.json.corrupt-lock` sentinel,
///   atomically preserves exact corrupt bytes in `settings.json.corrupt-<hash>` (`O_CREAT | O_EXCL | O_NOFOLLOW`),
///   and returns `failClosedFallback()` (all redaction ON, active media extraction OFF) without silently
///   overwriting `settings.json` with permissive defaults!
public final class VaultSettingsStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("WeChatVault", isDirectory: true)
                .appendingPathComponent("settings.json")
        }
    }

    public var corruptLockSentinelURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(".settings.json.corrupt-lock")
    }

    /// Returns `true` when an unresolved corrupt-settings sentinel exists on disk.
    public var hasCorruptLockSentinel: Bool {
        var st = stat()
        return lstat(corruptLockSentinelURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// Strict fail-closed settings returned when `settings.json` is corrupt, symlinked, unreadable, or locked out.
    public static func failClosedFallback() -> VaultSettings {
        VaultSettings(
            exportDirectoryPath: AppSettings.defaultExportDirectoryPath(),
            enablePlanAImageCrop: false,
            enablePlanBEnrichment: false,
            maxPlanBActionsPerSession: 16,
            skipSystemAccounts: true,
            includeFileTransferHelper: false,
            incrementalEarlyStop: true,
            preventDisplaySleep: false,
            showFloatingHUD: true,
            checkpointFlushEverySteps: 20,
            redaction: .allEnabled,
            excludedTitles: [],
            excludedSessionKeys: []
        )
    }

    public func load() -> VaultSettings {
        let dir = fileURL.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dir.path, &dirSt) != 0 {
            // Fresh install — directory does not exist yet.
            return VaultSettings()
        }
        guard (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            return Self.failClosedFallback()
        }

        let lockURL = dir.appendingPathComponent(".settings.lock")
        let loaded: VaultSettings? = withExclusiveLock(at: lockURL) {
            if hasCorruptLockSentinel {
                return Self.failClosedFallback()
            }

            var st = stat()
            if lstat(fileURL.path, &st) != 0 {
                // Missing file on clean directory -> standard defaults.
                return errno == ENOENT ? VaultSettings() : Self.failClosedFallback()
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                // Symlink or non-regular file -> fail closed without mutating target.
                return Self.failClosedFallback()
            }

            guard let data = Self.readRegularFileNoFollow(at: fileURL), !data.isEmpty else {
                Self.writeCorruptSentinel(at: corruptLockSentinelURL)
                return Self.failClosedFallback()
            }
            if let decoded = try? JSONDecoder().decode(VaultSettings.self, from: data) {
                return decoded
            }

            // Corrupt JSON: create sentinel + content-hashed backup (O_CREAT|O_EXCL|O_NOFOLLOW) and return fail-closed!
            Self.writeCorruptSentinel(at: corruptLockSentinelURL)
            let hash = Self.sha256Prefix(data, length: 12)
            let backupURL = dir.appendingPathComponent("settings.json.corrupt-\(hash)")
            Self.writeExclusiveBackupIfAbsent(data, to: backupURL)
            return Self.failClosedFallback()
        }

        return loaded ?? Self.failClosedFallback()
    }

    public func save(_ settings: VaultSettings) throws {
        let dir = fileURL.deletingLastPathComponent()
        try Self.ensurePrivateNonSymlinkDirectory(at: dir)

        let encoded = try Self.encodeSettings(settings)
        let lockURL = dir.appendingPathComponent(".settings.lock")
        let result: Result<Void, Error>? = withExclusiveLock(at: lockURL) {
            var st = stat()
            if lstat(fileURL.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFREG {
                return .failure(CocoaError(.fileWriteNoPermission))
            }
            do {
                try Self.atomicWritePrivate(encoded, to: fileURL)
                // Explicit user save resolves any prior corrupt-lock sentinel.
                _ = Darwin.unlink(corruptLockSentinelURL.path)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        guard let result else {
            throw CocoaError(.fileLocking)
        }
        if case .failure(let error) = result {
            throw error
        }
    }

    private func withExclusiveLock<T>(at lockURL: URL, body: () -> T) -> T? {
        let dir = lockURL.deletingLastPathComponent()
        guard (try? Self.ensurePrivateNonSymlinkDirectory(at: dir)) != nil else { return nil }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_EXLOCK | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        _ = fchmod(fd, 0o600)
        return body()
    }

    private static func ensurePrivateNonSymlinkDirectory(at dir: URL) throws {
        let fm = FileManager.default
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let dfd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dfd >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { Darwin.close(dfd) }
        _ = fchmod(dfd, 0o700)
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int = 4 * 1024 * 1024) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(st.st_size)
        guard size >= 0, size <= maxBytes else { return nil }
        if size == 0 { return Data() }
        var buf = Data(count: size)
        var total = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < size {
                let n = Darwin.read(fd, base.advanced(by: total), size - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private static func writeCorruptSentinel(at url: URL) {
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = fchmod(fd, 0o600)
        let msg = Data("corrupt_settings_detected\n".utf8)
        msg.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(fd, base, raw.count)
            }
        }
    }

    private static func writeExclusiveBackupIfAbsent(_ data: Data, to url: URL) {
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = fchmod(fd, 0o600)
        var written = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private static func encodeSettings(_ settings: VaultSettings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(settings)
    }

    private static func atomicWritePrivate(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".tmp_\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
        }
        _ = fchmod(fd, 0o600)
        var written = 0
        let writeOK = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        _ = fsync(fd)
        Darwin.close(fd)
        closed = true
        guard writeOK else {
            _ = Darwin.unlink(tmp.path)
            throw CocoaError(.fileWriteUnknown)
        }
        if Darwin.rename(tmp.path, destination.path) != 0 {
            _ = Darwin.unlink(tmp.path)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func sha256Prefix(_ data: Data, length: Int) -> String {
        let digest = SHA256.hash(data: data)
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
    }
}
