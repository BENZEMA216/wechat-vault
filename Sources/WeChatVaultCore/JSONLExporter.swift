import CryptoKit
import Darwin
import Foundation
import WeChatForAgentCore

/// Writes machine-readable structured JSONL mirrors alongside Markdown chats under `<rootDir>/jsonl/<stem>.jsonl`.
/// Enforces strict `0o700` directory / `0o600` atomic file permissions, refuses symlink escapes,
/// and always serializes the complete merged & placeholder-aligned draft on disk.
public final class JSONLExporter: Sendable {
    public enum JSONLError: Error, LocalizedError {
        case unsafePath(String)
        case writeFailed

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let path): return "拒绝访问不安全路径或符号链接：\(path)"
            case .writeFailed: return "JSONL 文件写入失败。"
            }
        }
    }

    public struct SessionMetaRecord: Codable, Equatable, Sendable {
        public let type: String
        public let schemaVersion: Int
        public let sessionKey: String
        public let title: String
        public let isGroup: Bool
        public let source: String
        public let redacted: Bool
        public let redactedCategories: [String]
        public let reachedTop: Bool
        public let messageCount: Int
        public let markdownFile: String
        public let exportedAt: String

        enum CodingKeys: String, CodingKey {
            case type
            case schemaVersion = "schema_version"
            case sessionKey = "session_key"
            case title
            case isGroup = "is_group"
            case source
            case redacted
            case redactedCategories = "redacted_categories"
            case reachedTop = "reached_top"
            case messageCount = "message_count"
            case markdownFile = "markdown_file"
            case exportedAt = "exported_at"
        }
    }

    public struct MessageRecord: Codable, Equatable, Sendable {
        public let type: String
        public let index: Int
        public let id: String
        public let sender: String
        public let side: String
        public let timeLabel: String?
        public let timestampMs: Int64?
        public let text: String
        public let quoteText: String?
        public let sharedURL: String?
        public let mediaPath: String?
        public let mediaSHA256: String?
        public let isGapMarker: Bool

        enum CodingKeys: String, CodingKey {
            case type
            case index
            case id
            case sender
            case side
            case timeLabel = "time_label"
            case timestampMs = "timestamp_ms"
            case text
            case quoteText = "quote_text"
            case sharedURL = "shared_url"
            case mediaPath = "media_path"
            case mediaSHA256 = "media_sha256"
            case isGapMarker = "is_gap_marker"
        }
    }

    public struct WriteOutcome: Equatable, Sendable {
        public let fileURL: URL
        public let relativePath: String
        public let sha256: String
        public let messageCount: Int
    }

    private static let maxAttachmentHashBytes = 64 * 1024 * 1024

    public init() {}

    /// Verifies that `fileURL` is a regular `.jsonl` file strictly confined inside a non-symlinked
    /// `<rootDir>/jsonl/` directory (mirroring `MarkdownExporter.isSafeChatArchiveFile`).
    public static func isSafeJSONLArchiveFile(_ fileURL: URL, in rootDir: URL) -> Bool {
        let stdRoot = rootDir.standardizedFileURL
        guard !isSymlink(atPath: stdRoot.path) else { return false }
        let jsonlDir = stdRoot.appendingPathComponent("jsonl", isDirectory: true)
        guard !isSymlink(atPath: jsonlDir.path) else { return false }
        let stdFile = fileURL.standardizedFileURL
        guard stdFile.pathExtension.lowercased() == "jsonl" else { return false }

        var st = stat()
        guard lstat(stdFile.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }

        let canonicalDir = jsonlDir.resolvingSymlinksInPath().path
        let canonicalParent = stdFile.deletingLastPathComponent().resolvingSymlinksInPath().path
        return canonicalParent == canonicalDir
    }

    /// Safely deletes (or moves to Trash) a confined `<rootDir>/jsonl/<stem>.jsonl` file.
    /// Refuses symlinks, directories, and out-of-vault paths fail-closed.
    public static func deleteJSONLArchive(
        fileURL: URL,
        in rootDir: URL,
        moveToTrash: Bool = true
    ) throws {
        let stdRoot = rootDir.standardizedFileURL
        let jsonlDir = stdRoot.appendingPathComponent("jsonl", isDirectory: true)
        var rootSt = stat()
        guard lstat(stdRoot.path, &rootSt) == 0, (rootSt.st_mode & S_IFMT) == S_IFDIR else {
            throw JSONLError.unsafePath(stdRoot.path)
        }
        var dirSt = stat()
        if lstat(jsonlDir.path, &dirSt) != 0 {
            // No jsonl/ directory yet -> nothing to delete.
            if errno == ENOENT { return }
            throw JSONLError.unsafePath(jsonlDir.path)
        }
        guard (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            throw JSONLError.unsafePath(jsonlDir.path)
        }

        let stdFile = fileURL.standardizedFileURL
        var fileSt = stat()
        if lstat(stdFile.path, &fileSt) != 0 {
            if errno == ENOENT { return }
            throw JSONLError.unsafePath(stdFile.path)
        }
        guard isSafeJSONLArchiveFile(stdFile, in: stdRoot) else {
            throw JSONLError.unsafePath(stdFile.path)
        }

        if moveToTrash {
            try FileManager.default.trashItem(at: stdFile, resultingItemURL: nil)
        } else {
            let dfd = Darwin.open(jsonlDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dfd >= 0 else { throw JSONLError.unsafePath(jsonlDir.path) }
            defer { Darwin.close(dfd) }
            let name = stdFile.lastPathComponent
            var entrySt = stat()
            guard fstatat(dfd, name, &entrySt, AT_SYMLINK_NOFOLLOW) == 0,
                  (entrySt.st_mode & S_IFMT) == S_IFREG
            else {
                throw JSONLError.unsafePath(stdFile.path)
            }
            guard unlinkat(dfd, name, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Writes `<rootDir>/jsonl/<stem>.jsonl` matching the Markdown stem of `exportResult.summary.fileURL`.
    /// Always serializes the complete merged draft (`exportResult.mergedDraft` or reloaded from disk
    /// when `mergedWithExisting == true`) so incremental syncs NEVER truncate prior JSONL history!
    public func writeJSONL(
        for exportResult: ExportResult,
        rootDir: URL,
        reachedTop: Bool
    ) throws -> WriteOutcome {
        let stdRoot = rootDir.standardizedFileURL
        try Self.ensurePrivateDirectory(at: stdRoot)

        let jsonlDir = stdRoot.appendingPathComponent("jsonl", isDirectory: true)
        try Self.ensurePrivateDirectory(at: jsonlDir)

        let stem = exportResult.summary.fileURL.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty,
              stem != ".",
              stem != "..",
              !stem.contains("/"),
              !stem.contains("\0")
        else {
            throw JSONLError.unsafePath(stem)
        }
        let targetURL = jsonlDir.appendingPathComponent("\(stem).jsonl")
        var targetSt = stat()
        if lstat(targetURL.path, &targetSt) == 0 && (targetSt.st_mode & S_IFMT) != S_IFREG {
            throw JSONLError.unsafePath(targetURL.path)
        }

        let canonicalDir = jsonlDir.resolvingSymlinksInPath().path
        let canonicalParent = targetURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard canonicalParent == canonicalDir else {
            throw JSONLError.unsafePath(targetURL.path)
        }

        // Resolve the complete merged draft so incremental updates never truncate JSONL history.
        let completeDraft: ChatSessionDraft
        if let merged = exportResult.mergedDraft {
            completeDraft = merged
        } else if exportResult.mergedWithExisting,
                  let reloaded = MarkdownExporter().loadDraft(fromArchivedFile: exportResult.summary.fileURL),
                  !reloaded.messages.isEmpty
        {
            completeDraft = reloaded
        } else {
            completeDraft = exportResult.exportedDraft
        }

        // Verify attachments/ is NOT a symlink BEFORE resolving its canonical path (blocks /etc escape!).
        let attachmentsDir = stdRoot.appendingPathComponent("attachments", isDirectory: true)
        let safeAttachmentsRoot: URL?
        var attSt = stat()
        if lstat(attachmentsDir.path, &attSt) == 0 && (attSt.st_mode & S_IFMT) == S_IFDIR {
            safeAttachmentsRoot = stdRoot.resolvingSymlinksInPath().appendingPathComponent("attachments", isDirectory: true)
        } else {
            safeAttachmentsRoot = nil
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let sessionKey = exportResult.summary.sessionKey
            ?? completeDraft.sessionKey
            ?? MarkdownExporter.computeSessionKey(forRawTitle: completeDraft.title)

        let meta = SessionMetaRecord(
            type: "session_meta",
            schemaVersion: 1,
            sessionKey: sessionKey,
            title: exportResult.summary.title,
            isGroup: exportResult.summary.isGroup,
            source: completeDraft.source.rawValue,
            redacted: exportResult.summary.redacted,
            redactedCategories: exportResult.summary.redactedCategories ?? [],
            reachedTop: reachedTop,
            messageCount: completeDraft.nonGapMessageCount,
            markdownFile: exportResult.summary.relativePath,
            exportedAt: iso.string(from: exportResult.summary.exportedAt)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        var lines: [String] = []
        lines.reserveCapacity(completeDraft.messages.count + 1)
        lines.append(String(decoding: try encoder.encode(meta), as: UTF8.self))

        var hashCache: [String: String] = [:]
        for (idx, msg) in completeDraft.messages.enumerated() {
            let mediaInfo: (relativePath: String, sha256: String?)?
            if let safeAttachmentsRoot {
                mediaInfo = Self.extractConfinedAttachmentInfo(
                    from: msg.text,
                    attachmentsRoot: safeAttachmentsRoot,
                    rootDir: stdRoot,
                    hashCache: &hashCache
                )
            } else {
                mediaInfo = nil
            }
            let rec = MessageRecord(
                type: "message",
                index: idx,
                id: msg.id,
                sender: msg.sender,
                side: msg.side.rawValue,
                timeLabel: msg.timeLabel,
                timestampMs: msg.timestampMs,
                text: msg.text,
                quoteText: msg.quoteText,
                sharedURL: msg.sharedURL,
                mediaPath: mediaInfo?.relativePath,
                mediaSHA256: mediaInfo?.sha256,
                isGapMarker: msg.isGapMarker
            )
            lines.append(String(decoding: try encoder.encode(rec), as: UTF8.self))
        }

        let payload = Data((lines.joined(separator: "\n") + "\n").utf8)
        try Self.atomicWritePrivate(payload, to: targetURL)

        let sha = Self.sha256Hex(payload)
        return WriteOutcome(
            fileURL: targetURL,
            relativePath: "jsonl/\(stem).jsonl",
            sha256: sha,
            messageCount: completeDraft.nonGapMessageCount
        )
    }

    /// Reads back a JSONL archive written by `writeJSONL` (strictly refusing symlinks & non-regular files).
    public func readJSONL(at fileURL: URL) throws -> (meta: SessionMetaRecord, messages: [MessageRecord]) {
        guard let data = Self.readRegularFileNoFollow(at: fileURL, maxBytes: 128 * 1024 * 1024) else {
            throw JSONLError.unsafePath(fileURL.path)
        }
        let text = String(decoding: data, as: UTF8.self)
        let rawLines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard let firstLine = rawLines.first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let decoder = JSONDecoder()
        let meta = try decoder.decode(SessionMetaRecord.self, from: Data(firstLine.utf8))
        var messages: [MessageRecord] = []
        messages.reserveCapacity(max(0, rawLines.count - 1))
        for line in rawLines.dropFirst() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            messages.append(try decoder.decode(MessageRecord.self, from: Data(line.utf8)))
        }
        return (meta, messages)
    }

    private static func extractConfinedAttachmentInfo(
        from text: String,
        attachmentsRoot: URL,
        rootDir: URL,
        hashCache: inout [String: String]
    ) -> (relativePath: String, sha256: String?)? {
        let prefixes = ["[图片] @", "[附件] @", "[视频] @", "[语音] @"]
        guard let matchedPrefix = prefixes.first(where: { text.hasPrefix($0) }) else {
            return nil
        }
        let rawRef = String(text.dropFirst(matchedPrefix.count))
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawRef.isEmpty else { return nil }

        let expandedPath = (rawRef as NSString).expandingTildeInPath
        let candidateURL = URL(fileURLWithPath: expandedPath).standardizedFileURL
        guard !isSymlink(atPath: candidateURL.path) else { return nil }

        let resolvedPath = candidateURL.resolvingSymlinksInPath().path
        let prefix = attachmentsRoot.path.hasSuffix("/") ? attachmentsRoot.path : attachmentsRoot.path + "/"
        guard resolvedPath.hasPrefix(prefix) else {
            return nil
        }

        let relativePath: String
        let stdRootPrefix = rootDir.resolvingSymlinksInPath().path + "/"
        if resolvedPath.hasPrefix(stdRootPrefix) {
            relativePath = String(resolvedPath.dropFirst(stdRootPrefix.count))
        } else {
            relativePath = "attachments/\(candidateURL.lastPathComponent)"
        }

        if let cached = hashCache[resolvedPath] {
            return (relativePath, cached)
        }
        if let fileData = readRegularFileNoFollow(at: candidateURL, maxBytes: maxAttachmentHashBytes) {
            let hash = sha256Hex(fileData)
            hashCache[resolvedPath] = hash
            return (relativePath, hash)
        }
        return (relativePath, nil)
    }

    private static func ensurePrivateDirectory(at dir: URL) throws {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw JSONLError.unsafePath(dir.path)
            }
        } else {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let dfd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dfd >= 0 else {
            throw JSONLError.unsafePath(dir.path)
        }
        defer { Darwin.close(dfd) }
        _ = fchmod(dfd, 0o700)
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int) -> Data? {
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

    private static func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func atomicWritePrivate(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".tmp_\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw JSONLError.writeFailed }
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
            throw JSONLError.writeFailed
        }
        if Darwin.rename(tmp.path, destination.path) != 0 {
            _ = Darwin.unlink(tmp.path)
            throw JSONLError.writeFailed
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
