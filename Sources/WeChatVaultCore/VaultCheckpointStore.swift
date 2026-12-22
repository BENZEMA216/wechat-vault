import CryptoKit
import Darwin
import Foundation
import WeChatForAgentCore

/// Actor-serialized persistence for `<rootDir>/vault/checkpoint.json` and `<rootDir>/vault/MANIFEST.json`.
/// Enforces `0o700` directory / `0o600` file permissions and refuses symlinks fail-closed.
public actor VaultCheckpointStore {
    public enum StoreError: Error, LocalizedError {
        case unsafePath(String)
        case writeFailed

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let path): return "检测到不安全目录或符号链接，已拒绝写入：\(path)"
            case .writeFailed: return "断点或清单写入失败。"
            }
        }
    }

    private let exporter = MarkdownExporter()
    private let jsonlExporter = JSONLExporter()

    public init() {}

    public func vaultDir(in rootDir: URL) -> URL {
        rootDir.standardizedFileURL.appendingPathComponent("vault", isDirectory: true)
    }

    public func checkpointURL(in rootDir: URL) -> URL {
        vaultDir(in: rootDir).appendingPathComponent("checkpoint.json")
    }

    public func manifestURL(in rootDir: URL) -> URL {
        vaultDir(in: rootDir).appendingPathComponent("MANIFEST.json")
    }

    public func loadCheckpoint(in rootDir: URL) -> VaultCheckpoint? {
        let url = checkpointURL(in: rootDir)
        guard !Self.isSymlink(atPath: rootDir.path),
              !Self.isSymlink(atPath: vaultDir(in: rootDir).path),
              let data = Self.readRegularFileNoFollow(at: url),
              !data.isEmpty
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(VaultCheckpoint.self, from: data)
    }

    public func saveCheckpoint(_ checkpoint: VaultCheckpoint, in rootDir: URL) throws {
        let vDir = try ensurePrivateVaultDir(in: rootDir)
        let target = vDir.appendingPathComponent("checkpoint.json")
        var st = stat()
        if lstat(target.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFREG {
            throw StoreError.unsafePath(target.path)
        }
        var copy = checkpoint
        copy.updatedAt = Date()
        copy.rootDirectoryPath = rootDir.standardizedFileURL.path

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(copy)
        try Self.atomicWritePrivate(data, to: target)
    }

    public func loadManifest(in rootDir: URL) -> VaultManifest? {
        let url = manifestURL(in: rootDir)
        guard !Self.isSymlink(atPath: rootDir.path),
              !Self.isSymlink(atPath: vaultDir(in: rootDir).path),
              let data = Self.readRegularFileNoFollow(at: url),
              !data.isEmpty
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(VaultManifest.self, from: data)
    }

    /// Rebuilds `<rootDir>/vault/MANIFEST.json` by hashing every regular Markdown and JSONL archive
    /// on disk and enriching metadata from `checkpoint` when present.
    @discardableResult
    public func rebuildManifest(
        in rootDir: URL,
        checkpoint: VaultCheckpoint? = nil,
        appVersion: String = "0.1.0"
    ) throws -> VaultManifest {
        let vDir = try ensurePrivateVaultDir(in: rootDir)
        let target = vDir.appendingPathComponent("MANIFEST.json")
        var targetSt = stat()
        if lstat(target.path, &targetSt) == 0 && (targetSt.st_mode & S_IFMT) != S_IFREG {
            throw StoreError.unsafePath(target.path)
        }

        let stdRoot = rootDir.standardizedFileURL
        let summaries = exporter.listExportedChats(in: stdRoot)
        // Deduplicate defensively by newest updatedAt so duplicate keys can NEVER trap.
        let cpByKey: [String: VaultSessionProgress] = Dictionary(
            (checkpoint?.sessions ?? []).map { ($0.sessionKey, $0) },
            uniquingKeysWith: { existing, candidate in
                candidate.updatedAt >= existing.updatedAt ? candidate : existing
            }
        )

        let jsonlDir = stdRoot.appendingPathComponent("jsonl", isDirectory: true)
        var jDirSt = stat()
        let jsonlDirIsSafeDir = (lstat(jsonlDir.path, &jDirSt) == 0 && (jDirSt.st_mode & S_IFMT) == S_IFDIR)

        var entries: [VaultManifestEntry] = []
        entries.reserveCapacity(summaries.count)

        for summary in summaries {
            guard MarkdownExporter.isSafeChatArchiveFile(summary.fileURL, in: stdRoot),
                  let mdData = Self.readRegularFileNoFollow(at: summary.fileURL)
            else { continue }

            let mdSHA = JSONLExporter.sha256Hex(mdData)
            let stem = summary.fileURL.deletingPathExtension().lastPathComponent
            let jsonlURL = jsonlDir.appendingPathComponent("\(stem).jsonl")

            var jsonlRel: String? = nil
            var jsonlSHA: String? = nil
            if jsonlDirIsSafeDir,
               JSONLExporter.isSafeJSONLArchiveFile(jsonlURL, in: stdRoot),
               let jData = Self.readRegularFileNoFollow(at: jsonlURL)
            {
                jsonlRel = "jsonl/\(stem).jsonl"
                jsonlSHA = JSONLExporter.sha256Hex(jData)
            }

            let sessionKey = summary.sessionKey
                ?? MarkdownExporter.computeSessionKey(forRawTitle: summary.title)
            let cp = cpByKey[sessionKey]

            let entry = VaultManifestEntry(
                sessionKey: sessionKey,
                title: summary.title,
                isGroup: summary.isGroup,
                messageCount: summary.messageCount,
                imageCount: cp?.imageCount ?? 0,
                enrichedLinkCount: cp?.enrichedLinkCount ?? 0,
                upgradedOriginalImageCount: cp?.upgradedOriginalImageCount ?? 0,
                markdownRelativePath: summary.relativePath,
                markdownSHA256: mdSHA,
                jsonlRelativePath: jsonlRel,
                jsonlSHA256: jsonlSHA,
                reachedTop: cp?.reachedTop ?? false,
                redacted: summary.redacted,
                earliestTimeLabel: cp?.earliestTimeLabel,
                latestTimeLabel: cp?.latestTimeLabel,
                updatedAt: summary.exportedAt
            )
            entries.append(entry)
        }

        entries.sort { $0.updatedAt > $1.updatedAt }

        let manifest = VaultManifest(
            schemaVersion: 1,
            appVersion: appVersion,
            generatedAt: Date(),
            rootDirectoryPath: stdRoot.path,
            entries: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try Self.atomicWritePrivate(data, to: target)
        return manifest
    }

    /// Generates missing JSONL mirrors for any pre-existing `chats/*.md` archives (e.g., from WeChat for Agent)
    /// and rebuilds `MANIFEST.json`.
    @discardableResult
    public func backfillJSONLAndRebuildManifest(
        in rootDir: URL,
        checkpoint: VaultCheckpoint? = nil
    ) throws -> VaultManifest {
        let stdRoot = rootDir.standardizedFileURL
        let summaries = exporter.listExportedChats(in: stdRoot)
        let cpByKey: [String: VaultSessionProgress] = Dictionary(
            (checkpoint?.sessions ?? []).map { ($0.sessionKey, $0) },
            uniquingKeysWith: { existing, candidate in
                candidate.updatedAt >= existing.updatedAt ? candidate : existing
            }
        )

        let jsonlDir = stdRoot.appendingPathComponent("jsonl", isDirectory: true)
        var jDirSt = stat()
        if lstat(jsonlDir.path, &jDirSt) == 0 && (jDirSt.st_mode & S_IFMT) != S_IFDIR {
            throw StoreError.unsafePath(jsonlDir.path)
        }

        for summary in summaries {
            let stem = summary.fileURL.deletingPathExtension().lastPathComponent
            let jsonlURL = jsonlDir.appendingPathComponent("\(stem).jsonl")
            var st = stat()
            var existingReachedTop = false
            if lstat(jsonlURL.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG else {
                    throw StoreError.unsafePath(jsonlURL.path)
                }
                var mdSt = stat()
                let mdIsNewer: Bool
                if lstat(summary.fileURL.path, &mdSt) == 0 && (mdSt.st_mode & S_IFMT) == S_IFREG {
                    mdIsNewer = (mdSt.st_mtimespec.tv_sec > st.st_mtimespec.tv_sec)
                        || (mdSt.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec
                            && mdSt.st_mtimespec.tv_nsec > st.st_mtimespec.tv_nsec)
                } else {
                    mdIsNewer = false
                }
                if !mdIsNewer { continue }
                existingReachedTop = (try? jsonlExporter.readJSONL(at: jsonlURL).meta.reachedTop) ?? false
            }
            guard let loadedDraft = exporter.loadDraft(fromArchivedFile: summary.fileURL),
                  !loadedDraft.messages.isEmpty else {
                continue
            }
            let sessionKey = summary.sessionKey
                ?? loadedDraft.sessionKey
                ?? MarkdownExporter.computeSessionKey(forRawTitle: summary.title)
            var draft = loadedDraft
            draft.sessionKey = sessionKey
            let synthResult = ExportResult(
                summary: summary,
                markdown: "",
                exportedDraft: draft,
                mergedDraft: draft,
                addedCount: 0,
                mergedWithExisting: true,
                redactionStats: RedactionStats()
            )
            _ = try jsonlExporter.writeJSONL(
                for: synthResult,
                rootDir: stdRoot,
                reachedTop: cpByKey[sessionKey]?.reachedTop ?? existingReachedTop
            )
        }
        return try rebuildManifest(in: stdRoot, checkpoint: checkpoint)
    }

    private func ensurePrivateVaultDir(in rootDir: URL) throws -> URL {
        let stdRoot = rootDir.standardizedFileURL
        try Self.ensurePrivateNonSymlinkDirectory(at: stdRoot)
        let vDir = vaultDir(in: stdRoot)
        try Self.ensurePrivateNonSymlinkDirectory(at: vDir)
        return vDir
    }

    private static func ensurePrivateNonSymlinkDirectory(at dir: URL) throws {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw StoreError.unsafePath(dir.path)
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
            throw StoreError.unsafePath(dir.path)
        }
        defer { Darwin.close(dfd) }
        _ = fchmod(dfd, 0o700)
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int = 128 * 1024 * 1024) -> Data? {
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
        guard fd >= 0 else { throw StoreError.writeFailed }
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
            throw StoreError.writeFailed
        }
        if Darwin.rename(tmp.path, destination.path) != 0 {
            _ = Darwin.unlink(tmp.path)
            throw StoreError.writeFailed
        }
    }
}

/// Read-only & safe-repair compliance auditor verifying local vault permissions (`0700`/`0600`),
/// symlink confinement (including dangling symlinks & hidden dotfiles), and SHA-256 checksums
/// against `vault/MANIFEST.json`.
public enum VaultIntegrityAuditor: Sendable {
    public static func audit(rootDir: URL) -> VaultIntegrityReport {
        let fm = FileManager.default
        let stdRoot = rootDir.standardizedFileURL
        var issues: [VaultIntegrityIssue] = []

        func lstatExists(_ path: String) -> Bool {
            var st = stat()
            return lstat(path, &st) == 0
        }

        func inspectStat(_ url: URL, relative: String, expectedMode: mode_t, expectDirectory: Bool) -> Bool {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return false }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                issues.append(VaultIntegrityIssue(
                    severity: .error,
                    code: "symlink_detected",
                    relativePath: relative,
                    message: "发现符号链接（合规存储禁止软链接穿越）"
                ))
                return false
            }
            if expectDirectory && kind != S_IFDIR {
                issues.append(VaultIntegrityIssue(
                    severity: .error,
                    code: "not_a_directory",
                    relativePath: relative,
                    message: "预期为目录，实际不是普通目录"
                ))
                return false
            }
            if !expectDirectory && kind != S_IFREG {
                issues.append(VaultIntegrityIssue(
                    severity: .error,
                    code: "not_a_regular_file",
                    relativePath: relative,
                    message: "预期为普通文件，实际文件类型异常"
                ))
                return false
            }
            let perm = st.st_mode & 0o777
            if (perm & 0o077) != 0 {
                issues.append(VaultIntegrityIssue(
                    severity: .warning,
                    code: "loose_permissions",
                    relativePath: relative,
                    message: String(format: "权限过宽（当前 %03o，建议 %03o）", perm, expectedMode)
                ))
            }
            return true
        }

        let rootSafe: Bool
        if lstatExists(stdRoot.path) {
            rootSafe = inspectStat(stdRoot, relative: ".", expectedMode: 0o700, expectDirectory: true)
        } else {
            rootSafe = false
        }

        guard rootSafe else {
            return VaultIntegrityReport(
                checkedAt: Date(),
                rootDirectoryPath: stdRoot.path,
                manifestPresent: false,
                checkedMarkdownFiles: 0,
                checkedJSONLFiles: 0,
                checkedAttachments: 0,
                issues: issues
            )
        }

        // Audit root-level INDEX.md if present (catches dangling symlinks too).
        let indexURL = stdRoot.appendingPathComponent("INDEX.md")
        if lstatExists(indexURL.path) {
            _ = inspectStat(indexURL, relative: "INDEX.md", expectedMode: 0o600, expectDirectory: false)
        }

        var checkedMD = 0
        var checkedJSONL = 0
        var checkedAttachments = 0

        let subdirs = ["chats", "jsonl", "attachments", "vault"]
        var mdOnDisk = Set<String>()
        var jsonlOnDisk = Set<String>()

        func auditAttachmentsDirectory(_ dirURL: URL, relativeDir: String, depth: Int) {
            let maxAttachmentDepth = 8
            let items = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: [])) ?? []
            for item in items {
                let fileName = item.lastPathComponent
                if fileName == ".DS_Store" || fileName.hasPrefix(".tmp_") { continue }
                let rel = "\(relativeDir)/\(fileName)"
                var itemSt = stat()
                guard lstat(item.path, &itemSt) == 0 else { continue }
                let kind = itemSt.st_mode & S_IFMT
                if kind == S_IFLNK {
                    issues.append(VaultIntegrityIssue(
                        severity: .error,
                        code: "symlink_detected",
                        relativePath: rel,
                        message: "发现符号链接（合规存储禁止软链接穿越）"
                    ))
                    continue
                }
                if kind == S_IFDIR {
                    guard inspectStat(item, relative: rel, expectedMode: 0o700, expectDirectory: true) else { continue }
                    if depth >= maxAttachmentDepth {
                        issues.append(VaultIntegrityIssue(
                            severity: .warning,
                            code: "excessive_nesting",
                            relativePath: rel,
                            message: "附件子目录嵌套层数过深（超过 \(maxAttachmentDepth) 层），已跳过继续递归"
                        ))
                        continue
                    }
                    auditAttachmentsDirectory(item, relativeDir: rel, depth: depth + 1)
                    continue
                }
                if inspectStat(item, relative: rel, expectedMode: 0o600, expectDirectory: false) {
                    checkedAttachments += 1
                }
            }
        }

        for name in subdirs {
            let dirURL = stdRoot.appendingPathComponent(name, isDirectory: true)
            guard lstatExists(dirURL.path) else { continue }
            guard inspectStat(dirURL, relative: name, expectedMode: 0o700, expectDirectory: true) else { continue }
            // `attachments/` may contain multi-level per-chat/batch subdirectories created by WeChat for Agent Share Extension.
            if name == "attachments" {
                auditAttachmentsDirectory(dirURL, relativeDir: name, depth: 1)
                continue
            }
            let items = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: [])) ?? []
            for item in items {
                let fileName = item.lastPathComponent
                if fileName == ".DS_Store" || fileName.hasPrefix(".tmp_") { continue }
                let rel = "\(name)/\(fileName)"
                guard inspectStat(item, relative: rel, expectedMode: 0o600, expectDirectory: false) else { continue }
                if name == "chats" && item.pathExtension.lowercased() == "md" {
                    checkedMD += 1
                    mdOnDisk.insert(rel)
                } else if name == "jsonl" && item.pathExtension.lowercased() == "jsonl" {
                    checkedJSONL += 1
                    jsonlOnDisk.insert(rel)
                }
            }
        }

        let manifestURL = stdRoot
            .appendingPathComponent("vault", isDirectory: true)
            .appendingPathComponent("MANIFEST.json")
        var manifestPresent = false

        if lstatExists(manifestURL.path) {
            if let data = readRegularFileNoFollow(at: manifestURL),
               let manifest = try? makeISODecoder().decode(VaultManifest.self, from: data)
            {
                manifestPresent = true
                var listedMD = Set<String>()
                var listedJSONL = Set<String>()

                for entry in manifest.entries {
                    listedMD.insert(entry.markdownRelativePath)
                    let mdURL = stdRoot.appendingPathComponent(entry.markdownRelativePath)
                    guard Self.isDirectChildRelativePath(entry.markdownRelativePath, inSubdir: "chats") else {
                        issues.append(VaultIntegrityIssue(
                            severity: .error,
                            code: "path_escape",
                            relativePath: entry.markdownRelativePath,
                            message: "清单中的 Markdown 路径越界或不在 chats/ 目录下"
                        ))
                        continue
                    }
                    if !lstatExists(mdURL.path) {
                        issues.append(VaultIntegrityIssue(
                            severity: .error,
                            code: "missing_markdown",
                            relativePath: entry.markdownRelativePath,
                            message: "清单登记的 Markdown 文件缺失"
                        ))
                    } else if !MarkdownExporter.isSafeChatArchiveFile(mdURL, in: stdRoot) {
                        issues.append(VaultIntegrityIssue(
                            severity: .error,
                            code: "symlink_detected",
                            relativePath: entry.markdownRelativePath,
                            message: "清单指向的 Markdown 文件是符号链接或类型不安全"
                        ))
                    } else if let bytes = readRegularFileNoFollow(at: mdURL) {
                        let actual = JSONLExporter.sha256Hex(bytes)
                        if actual != entry.markdownSHA256 {
                            issues.append(VaultIntegrityIssue(
                                severity: .error,
                                code: "markdown_hash_mismatch",
                                relativePath: entry.markdownRelativePath,
                                message: "Markdown 文件校验和不匹配（文件可能被外部修改）"
                            ))
                        }
                    }

                    if let jRel = entry.jsonlRelativePath, let expectedJSHA = entry.jsonlSHA256 {
                        listedJSONL.insert(jRel)
                        let jURL = stdRoot.appendingPathComponent(jRel)
                        guard Self.isDirectChildRelativePath(jRel, inSubdir: "jsonl") else {
                            issues.append(VaultIntegrityIssue(
                                severity: .error,
                                code: "path_escape",
                                relativePath: jRel,
                                message: "清单中的 JSONL 路径越界或不在 jsonl/ 目录下"
                            ))
                            continue
                        }
                        if !lstatExists(jURL.path) {
                            issues.append(VaultIntegrityIssue(
                                severity: .error,
                                code: "missing_jsonl",
                                relativePath: jRel,
                                message: "清单登记的 JSONL 文件缺失"
                            ))
                        } else if !JSONLExporter.isSafeJSONLArchiveFile(jURL, in: stdRoot) {
                            issues.append(VaultIntegrityIssue(
                                severity: .error,
                                code: "symlink_detected",
                                relativePath: jRel,
                                message: "清单指向的 JSONL 文件是符号链接或类型不安全"
                            ))
                        } else if let bytes = readRegularFileNoFollow(at: jURL) {
                            let actual = JSONLExporter.sha256Hex(bytes)
                            if actual != expectedJSHA {
                                issues.append(VaultIntegrityIssue(
                                    severity: .error,
                                    code: "jsonl_hash_mismatch",
                                    relativePath: jRel,
                                    message: "JSONL 文件校验和不匹配（文件可能被外部修改）"
                                ))
                            }
                        }
                    }
                }

                for orphan in mdOnDisk.subtracting(listedMD).sorted() {
                    issues.append(VaultIntegrityIssue(
                        severity: .warning,
                        code: "unindexed_markdown",
                        relativePath: orphan,
                        message: "磁盘存在未登记在 MANIFEST.json 中的 Markdown 归档，可一键重建清单"
                    ))
                }
                for orphanJ in jsonlOnDisk.subtracting(listedJSONL).sorted() {
                    issues.append(VaultIntegrityIssue(
                        severity: .warning,
                        code: "unindexed_jsonl",
                        relativePath: orphanJ,
                        message: "磁盘存在未登记在 MANIFEST.json 中的 JSONL 文件"
                    ))
                }
            } else if !isSymlink(atPath: manifestURL.path) {
                issues.append(VaultIntegrityIssue(
                    severity: .error,
                    code: "corrupt_manifest",
                    relativePath: "vault/MANIFEST.json",
                    message: "MANIFEST.json 解析失败，建议立即重建清单"
                ))
            }
        } else if checkedMD > 0 {
            issues.append(VaultIntegrityIssue(
                severity: .warning,
                code: "missing_manifest",
                relativePath: "vault/MANIFEST.json",
                message: "尚未生成 MANIFEST.json 完整性清单，点击一键重建即可生成"
            ))
        }

        return VaultIntegrityReport(
            checkedAt: Date(),
            rootDirectoryPath: stdRoot.path,
            manifestPresent: manifestPresent,
            checkedMarkdownFiles: checkedMD,
            checkedJSONLFiles: checkedJSONL,
            checkedAttachments: checkedAttachments,
            issues: issues
        )
    }

    /// Safely tightens directory (`0o700`) and file (`0o600`) permissions across the vault
    /// using `open(O_NOFOLLOW)` + `fstat` + `fchmod`, NEVER following symlinks or entering symlinked dirs.
    @discardableResult
    public static func tightenPermissions(in rootDir: URL) -> Int {
        let fm = FileManager.default
        let stdRoot = rootDir.standardizedFileURL
        var fixedCount = 0

        @discardableResult
        func fixDescriptorIfSafe(_ url: URL, mode: mode_t, expectDir: Bool) -> Bool {
            let flags: Int32 = O_RDONLY | O_NOFOLLOW | (expectDir ? O_DIRECTORY : O_NONBLOCK)
            let fd = Darwin.open(url.path, flags)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0 else { return false }
            let kind = st.st_mode & S_IFMT
            if expectDir && kind != S_IFDIR { return false }
            if !expectDir && kind != S_IFREG { return false }
            if (st.st_mode & 0o777) != mode {
                if fchmod(fd, mode) == 0 {
                    fixedCount += 1
                }
            }
            return true
        }

        // Refuse to traverse if rootDir itself is a symlink or non-directory!
        guard fixDescriptorIfSafe(stdRoot, mode: 0o700, expectDir: true) else {
            return fixedCount
        }
        _ = fixDescriptorIfSafe(stdRoot.appendingPathComponent("INDEX.md"), mode: 0o600, expectDir: false)

        func tightenAttachmentsDirectory(_ dirURL: URL, depth: Int) {
            let maxAttachmentDepth = 8
            guard depth <= maxAttachmentDepth else { return }
            let items = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: [])) ?? []
            for item in items {
                let fileName = item.lastPathComponent
                if fileName == ".DS_Store" || fileName.hasPrefix(".tmp_") { continue }
                var itemSt = stat()
                guard lstat(item.path, &itemSt) == 0 else { continue }
                let kind = itemSt.st_mode & S_IFMT
                if kind == S_IFDIR {
                    guard fixDescriptorIfSafe(item, mode: 0o700, expectDir: true) else { continue }
                    tightenAttachmentsDirectory(item, depth: depth + 1)
                } else if kind == S_IFREG {
                    _ = fixDescriptorIfSafe(item, mode: 0o600, expectDir: false)
                }
            }
        }

        for name in ["chats", "jsonl", "attachments", "vault"] {
            let dir = stdRoot.appendingPathComponent(name, isDirectory: true)
            // Refuse to enumerate children if subdirectory is a symlink!
            guard fixDescriptorIfSafe(dir, mode: 0o700, expectDir: true) else { continue }
            if name == "attachments" {
                tightenAttachmentsDirectory(dir, depth: 1)
                continue
            }
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
            for item in items {
                let fileName = item.lastPathComponent
                if fileName == ".DS_Store" || fileName.hasPrefix(".tmp_") { continue }
                _ = fixDescriptorIfSafe(item, mode: 0o600, expectDir: false)
            }
        }
        return fixedCount
    }

    /// Verifies that `relativePath` is a direct single-component child of `<subdir>/` (e.g. `chats/<file>.md`),
    /// rejecting parent-directory traversal (`..` / `.` / nested `/`) while allowing filenames containing `...` ellipses.
    private static func isDirectChildRelativePath(_ relativePath: String, inSubdir subdir: String) -> Bool {
        let prefix = subdir + "/"
        guard relativePath.hasPrefix(prefix) else { return false }
        let fileName = String(relativePath.dropFirst(prefix.count))
        return !fileName.isEmpty
            && fileName != "."
            && fileName != ".."
            && !fileName.contains("/")
            && !fileName.contains("\0")
    }

    private static func makeISODecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int = 128 * 1024 * 1024) -> Data? {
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
}
