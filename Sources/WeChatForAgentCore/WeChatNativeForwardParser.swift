import CryptoKit
import Darwin
import Foundation
import zlib

// MARK: - Public Models

/// A media/file attachment safely extracted from a WeChat merged-forward share (ZIP entry or loose shared file).
public struct ExtractedForwardAttachment: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    /// Path inside the source ZIP (or the original filename for loose shared files).
    public var relativeZipPath: String
    /// Final on-disk location under `<attachmentsRoot>/<safeSlug>/<batchID>/` (0o600 file, 0o700 dirs).
    public var fileURL: URL
    /// Original human-readable filename as it appeared in WeChat.
    public var displayName: String
    public var isImage: Bool
    public var byteSize: Int64

    public init(
        id: String,
        relativeZipPath: String,
        fileURL: URL,
        displayName: String,
        isImage: Bool,
        byteSize: Int64
    ) {
        self.id = id
        self.relativeZipPath = relativeZipPath
        self.fileURL = fileURL
        self.displayName = displayName
        self.isImage = isImage
        self.byteSize = byteSize
    }
}

/// Result of parsing one WeChat「多选 → 合并转发 → 转发到其他应用」share (one batch).
public struct ParsedNativeForward: Equatable, Sendable {
    public var title: String
    public var isGroup: Bool
    public var messages: [ChatMessage]
    public var attachments: [ExtractedForwardAttachment]
    public var sourceArchiveURL: URL?
    public var isNativeWeChatFormat: Bool

    public init(
        title: String,
        isGroup: Bool,
        messages: [ChatMessage],
        attachments: [ExtractedForwardAttachment],
        sourceArchiveURL: URL? = nil,
        isNativeWeChatFormat: Bool
    ) {
        self.title = title
        self.isGroup = isGroup
        self.messages = messages
        self.attachments = attachments
        self.sourceArchiveURL = sourceArchiveURL
        self.isNativeWeChatFormat = isNativeWeChatFormat
    }

    /// Generic fallback title used when nothing better can be inferred.
    public static let genericTitle = "聊天记录"

    /// Whether a title carries no conversation identity (e.g. `聊天记录`, `聊天记录(2)`, `合并转发的聊天记录`).
    public static func isGenericTitle(_ raw: String) -> Bool {
        let lowered = raw.lowercased()
        let filtered = String(lowered.unicodeScalars.filter { scalar in
            !(CharacterSet.decimalDigits.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.punctuationCharacters.contains(scalar)
                || CharacterSet.symbols.contains(scalar))
        })
        if filtered.isEmpty { return true }
        let generic: Set<String> = [
            "聊天记录", "微信聊天记录", "群聊的聊天记录", "合并转发的聊天记录", "的聊天记录", "群聊",
            "微信分批聊天记录", "微信会话", "剪贴板微信聊天", "chathistory", "chatrecord", "chatrecords",
            "groupchathistory", "groupchat",
            "chat", "wechat", "wechathistory", "archive", "untitled", "export",
        ]
        return generic.contains(filtered)
    }
}

public enum NativeForwardError: Error, LocalizedError, Equatable {
    case unsafeArchive(String)
    case corruptArchive(String)
    case fileTooLarge(String)
    case invalidBatchID
    case noContent

    public var errorDescription: String? {
        switch self {
        case .unsafeArchive(let reason): return "压缩包安全校验未通过：\(reason)"
        case .corruptArchive(let reason): return "压缩包已损坏：\(reason)"
        case .fileTooLarge(let reason): return "文件过大：\(reason)"
        case .invalidBatchID: return "批次 ID 不合法"
        case .noContent: return "未在分享内容中识别到聊天记录或附件。"
        }
    }
}

// MARK: - Parser

/// Parses macOS WeChat 4.1.13+ / 4.2.x native merged-forward shares (ZIP with `聊天记录.txt` + media) and loose
/// shared files, using an in-process zlib ZIP reader (never shells out to `unzip`) with strict archive guards.
public final class WeChatNativeForwardParser: @unchecked Sendable {
    static let maxSingleTextBytes: Int64 = 50 * 1024 * 1024
    static let maxLooseFileBytes: Int64 = 512 * 1024 * 1024

    private static let headerRE = try! NSRegularExpression(
        pattern: #"(?m)^[·•・][ \t]*([^\n]+?)[ \t]*\n[ \t]*(\d{4})(?:年(\d{1,2})月(\d{1,2})日|[-/](\d{1,2})[-/](\d{1,2}))[ \t]+(\d{1,2}):(\d{2})(?::(\d{2}))?[ \t]*(?:\n|$)"#
    )
    private static let groupStemRE = try! NSRegularExpression(
        pattern: #"^(?:群聊)?(?:「([^「」]+)」|\"([^\"]+)\"|“([^“”]+)”|'([^']+)')(?:的)?聊天记录$"#
    )
    private static let dmStemRE = try! NSRegularExpression(
        pattern: #"^(.+?)(?:和|与)(.+?)的聊天记录$"#
    )
    private static let enGroupStemRE = try! NSRegularExpression(
        pattern: #"(?i)^group\s+chat(?:\s+history)?(?:\s+(?:of|for|with))?\s+(.+)$"#
    )
    private static let enDMStemRE = try! NSRegularExpression(
        pattern: #"(?i)^chat\s+history\s+(?:with|for|of)\s+(.+)$"#
    )
    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff"]
    private static let fallbackTextExts: Set<String> = ["txt", "md", "json", "jsonl", "ndjson", "html", "htm", "csv"]

    private let fileParser = ClipboardAndFileParser()

    public init() {}

    // MARK: Native transcript

    /// Parses the native WeChat 4.1.13+ `聊天记录.txt` layout (`·Sender` / `yyyy年M月d日 HH:mm` / body…).
    /// Returns `nil` when the text does not follow the native layout.
    public static func parseNativeTranscript(
        _ text: String,
        selfNames: [String] = [],
        timeZone: TimeZone = .current
    ) -> [ChatMessage]? {
        var normalized = text
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let ns = normalized as NSString
        let matches = headerRE.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let selfSet = buildSelfSet(selfNames)

        var messages: [ChatMessage] = []
        for (idx, match) in matches.enumerated() {
            func group(_ i: Int) -> String? {
                let r = match.range(at: i)
                guard r.location != NSNotFound else { return nil }
                return ns.substring(with: r)
            }
            let sender = TextSanitizer.sanitize(group(1) ?? "", as: .title)
            let monthStr = group(3) ?? group(5) ?? ""
            let dayStr = group(4) ?? group(6) ?? ""
            guard !sender.isEmpty,
                  let year = Int(group(2) ?? ""), let month = Int(monthStr), let day = Int(dayStr),
                  let hour = Int(group(7) ?? ""), let minute = Int(group(8) ?? "")
            else { continue }
            let second = Int(group(9) ?? "") ?? 0

            let bodyStart = match.range.location + match.range.length
            let bodyEnd = idx + 1 < matches.count ? matches[idx + 1].range.location : ns.length
            let rawBody = bodyEnd > bodyStart
                ? ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                : ""
            let body = TextSanitizer.sanitize(rawBody, as: .body)
            guard !body.isEmpty else { continue }

            var timestampMs: Int64? = nil
            if (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour), (0...59).contains(minute),
               (0...59).contains(second),
               let date = calendar.date(from: DateComponents(
                   year: year, month: month, day: day, hour: hour, minute: minute, second: second
               )) {
                timestampMs = Int64((date.timeIntervalSince1970 * 1000).rounded())
            }
            let timeLabel = String(format: "%04d-%02d-%02d %02d:%02d", year, month, day, hour, minute)
            let side: BubbleSide = selfSet.contains(sender.lowercased()) ? .selfUser : .peer

            messages.append(ChatMessage(
                sender: sender,
                side: side,
                text: body,
                timestampMs: timestampMs,
                timeLabel: timeLabel,
                sharedURL: TextSanitizer.extractFirstURL(from: body)
            ))
        }
        return messages.isEmpty ? nil : messages
    }

    // MARK: Shared files

    /// Parses one share batch: any mix of WeChat merged-forward `.zip` archives, standalone `.txt`/export files,
    /// and loose images/files. Attachments are extracted to `<attachmentsRoot>/<safeSlug>/<batchID>/`.
    public func parseSharedFiles(
        _ fileURLs: [URL],
        batchID: String,
        attachmentsRoot: URL,
        titleHint: String? = nil,
        selfNames: [String] = [],
        redaction: RedactionOptions? = nil
    ) throws -> ParsedNativeForward {
        let safeBatchID = try Self.sanitizeBatchID(batchID)
        guard !fileURLs.isEmpty else { throw NativeForwardError.noContent }

        // Phase 1: validate every input (central directories, sizes, symlinks) before touching the disk.
        enum Input {
            case zip(URL, SafeZipReader)
            case loose(URL, Int64)
        }
        var inputs: [Input] = []
        var firstArchiveURL: URL?
        for url in fileURLs {
            let (resolved, size) = try Self.validateRegularFile(url)
            if resolved.pathExtension.lowercased() == "zip" {
                let reader = try SafeZipReader(noFollowURL: resolved)
                inputs.append(.zip(url, reader))
                if firstArchiveURL == nil { firstArchiveURL = url }
            } else {
                guard size <= Self.maxLooseFileBytes else {
                    throw NativeForwardError.fileTooLarge(url.lastPathComponent)
                }
                inputs.append(.loose(resolved, size))
            }
        }

        // Phase 2: read text candidates (CRC verified) and detect the native transcript.
        struct TextCandidate {
            var displayName: String
            var ext: String
            var data: Data
        }
        enum PendingAttachment {
            case zipEntry(SafeZipReader, ZipEntry)
            case looseFile(URL, Int64)
        }
        var textCandidates: [(candidate: TextCandidate, pending: PendingAttachment)] = []
        var pendingAttachments: [PendingAttachment] = []
        var stemTitles: [String] = []

        for input in inputs {
            switch input {
            case .zip(let originalURL, let reader):
                stemTitles.append(originalURL.deletingPathExtension().lastPathComponent)
                for entry in reader.entries where !entry.isDirectory && !Self.isJunkPath(entry.path) {
                    let ext = (entry.path as NSString).pathExtension.lowercased()
                    if Self.fallbackTextExts.contains(ext), Int64(entry.uncompressedSize) <= Self.maxSingleTextBytes {
                        let data = try reader.extractData(entry)
                        textCandidates.append((
                            TextCandidate(displayName: (entry.path as NSString).lastPathComponent, ext: ext, data: data),
                            .zipEntry(reader, entry)
                        ))
                    } else {
                        pendingAttachments.append(.zipEntry(reader, entry))
                    }
                }
            case .loose(let url, let size):
                guard !Self.isJunkPath(url.lastPathComponent) else { continue }
                let ext = url.pathExtension.lowercased()
                if Self.fallbackTextExts.contains(ext), size <= Self.maxSingleTextBytes {
                    let handle = try Self.openRegularFileNoFollow(url)
                    let data = try handle.readToEnd() ?? Data()
                    try? handle.close()
                    textCandidates.append((
                        TextCandidate(displayName: url.lastPathComponent, ext: ext, data: data),
                        .looseFile(url, size)
                    ))
                } else {
                    pendingAttachments.append(.looseFile(url, size))
                }
            }
        }

        var messages: [ChatMessage] = []
        var isNative = false
        var fallbackTitles: [String] = []
        var fallbackGroup = false
        var unparsedText: [PendingAttachment] = []

        var nativeIndices = Set<Int>()
        for (idx, pair) in textCandidates.enumerated() where pair.candidate.ext == "txt" {
            let text = ClipboardAndFileParser.decodeBytes(pair.candidate.data)
            if let parsed = Self.parseNativeTranscript(text, selfNames: selfNames) {
                messages.append(contentsOf: parsed)
                nativeIndices.insert(idx)
                isNative = true
            }
        }
        if isNative {
            // A native transcript is present: every other text file is a document attachment, never chat content.
            for (idx, pair) in textCandidates.enumerated() where !nativeIndices.contains(idx) {
                unparsedText.append(pair.pending)
            }
        } else {
            for (candidate, pending) in textCandidates {
                if let drafts = try? fallbackParse(candidate.data, displayName: candidate.displayName, ext: candidate.ext, selfNames: selfNames),
                   drafts.contains(where: { $0.nonGapMessageCount > 0 }) {
                    for draft in drafts {
                        messages.append(contentsOf: draft.messages)
                        fallbackTitles.append(draft.title)
                        fallbackGroup = fallbackGroup || draft.isGroup
                    }
                } else {
                    unparsedText.append(pending)
                }
            }
        }
        pendingAttachments.append(contentsOf: unparsedText)

        if !messages.isEmpty, messages.allSatisfy({ $0.timestampMs != nil }) {
            messages = messages.enumerated()
                .sorted { ($0.element.timestampMs!, $0.offset) < ($1.element.timestampMs!, $1.offset) }
                .map(\.element)
        }

        // Phase 3: infer title & group-ness.
        let selfSet = Self.buildSelfSet(selfNames)
        var distinctSenders: [String] = []
        for msg in messages where !msg.isGapMarker && msg.side != .system {
            let name = msg.sender.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !distinctSenders.contains(name) { distinctSenders.append(name) }
        }
        let stemIndicatesGroup = stemTitles.contains { Self.isGroupArchiveStem($0) }
        let isGroup = distinctSenders.count > 2 || fallbackGroup || stemIndicatesGroup
        let title = Self.inferTitle(
            titleHint: titleHint,
            stems: stemTitles,
            fallbackTitles: fallbackTitles,
            senders: distinctSenders,
            selfSet: selfSet
        )

        guard !messages.isEmpty || !pendingAttachments.isEmpty else { throw NativeForwardError.noContent }

        // Phase 4: extract attachments atomically into a private batch directory.
        var attachments: [ExtractedForwardAttachment] = []
        if !pendingAttachments.isEmpty {
            let dirTitle: String
            if let redaction, redaction.enabled {
                let dummy = ChatSessionDraft(title: title, isGroup: isGroup, source: .fileImport, messages: [])
                dirTitle = PrivacyRedactor().redact(dummy, options: redaction).0.title
            } else {
                dirTitle = title
            }
            let batchDir = try Self.preparePrivateBatchDirectory(
                root: attachmentsRoot,
                slug: TextSanitizer.safeFileSlug(for: dirTitle),
                batchID: safeBatchID
            )
            do {
                var usedNames = Set<String>()
                var totalWritten: Int64 = 0
                for pending in pendingAttachments {
                    let relativePath: String
                    let displayName: String
                    let writeBody: (FileHandle) throws -> Int64
                    switch pending {
                    case .zipEntry(let reader, let entry):
                        relativePath = entry.path
                        displayName = (entry.path as NSString).lastPathComponent
                        writeBody = { handle in
                            var written: Int64 = 0
                            try reader.extract(entry) { chunk in
                                try handle.write(contentsOf: chunk)
                                written += Int64(chunk.count)
                            }
                            return written
                        }
                    case .looseFile(let url, _):
                        relativePath = url.lastPathComponent
                        displayName = url.lastPathComponent
                        writeBody = { handle in
                            let input = try Self.openRegularFileNoFollow(url)
                            defer { try? input.close() }
                            var written: Int64 = 0
                            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                                written += Int64(chunk.count)
                                guard written <= Self.maxLooseFileBytes else {
                                    throw NativeForwardError.fileTooLarge(url.lastPathComponent)
                                }
                                try handle.write(contentsOf: chunk)
                            }
                            return written
                        }
                    }
                    let finalName = Self.uniqueFileName(Self.safeAttachmentFileName(displayName), used: &usedNames, in: batchDir)
                    let finalURL = batchDir.appendingPathComponent(finalName)
                    let size = try Self.atomicPrivateWrite(to: finalURL, body: writeBody)
                    totalWritten += size
                    if totalWritten > SafeZipReader.maxTotalUncompressedBytes {
                        throw NativeForwardError.fileTooLarge("附件总大小超过 512 MiB 上限")
                    }
                    let ext = (displayName as NSString).pathExtension.lowercased()
                    attachments.append(ExtractedForwardAttachment(
                        id: "att_" + TextSanitizer.sha256Prefix("\(safeBatchID)|\(relativePath)|\(size)", length: 16),
                        relativeZipPath: relativePath,
                        fileURL: finalURL,
                        displayName: displayName,
                        isImage: Self.imageExts.contains(ext),
                        byteSize: size
                    ))
                }
            } catch {
                try? FileManager.default.removeItem(at: batchDir)
                throw error
            }
        }

        return ParsedNativeForward(
            title: title,
            isGroup: isGroup,
            messages: messages,
            attachments: Self.orderAttachmentsByReference(attachments, messages: messages),
            sourceArchiveURL: firstArchiveURL,
            isNativeWeChatFormat: isNative
        )
    }

    // MARK: - Helpers

    private func fallbackParse(_ data: Data, displayName: String, ext: String, selfNames: [String]) throws -> [ChatSessionDraft] {
        if ext == "txt" || ext == "md" {
            let text = ClipboardAndFileParser.decodeBytes(data)
            guard fileParser.looksLikeWeChatThread(text) else { return [] }
        }
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("wfa-share-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let stem = TextSanitizer.safeFileSlug(for: (displayName as NSString).deletingPathExtension)
        let fileURL = stage.appendingPathComponent("\(stem).\(ext)")
        guard fm.createFile(atPath: fileURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NativeForwardError.noContent
        }
        return try fileParser.parseFile(at: fileURL, selfNames: selfNames)
    }

    static func buildSelfSet(_ names: [String]) -> Set<String> {
        var set: Set<String> = ["我", "me", "self"]
        for n in names {
            let trimmed = n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { set.insert(trimmed) }
        }
        return set
    }

    static func inferTitle(
        titleHint: String?,
        stems: [String],
        fallbackTitles: [String],
        senders: [String],
        selfSet: Set<String>
    ) -> String {
        // Explicit non-generic archive filenames always take precedence over fallback window hints
        // so stale window titles or generic share labels cannot misfile a forwarded chat.
        for stem in stems {
            if let cleaned = cleanArchiveStem(stem, selfSet: selfSet), !ParsedNativeForward.isGenericTitle(cleaned) {
                return cleaned
            }
        }
        if let hint = titleHint.map({ TextSanitizer.sanitize($0, as: .title) }),
           !hint.isEmpty,
           !ParsedNativeForward.isGenericTitle(hint)
        {
            return hint
        }
        for fallback in fallbackTitles {
            let cleaned = TextSanitizer.sanitize(fallback, as: .title)
            if !cleaned.isEmpty, !ParsedNativeForward.isGenericTitle(cleaned) { return cleaned }
        }
        if senders.count <= 2, !senders.isEmpty {
            let peers = senders.filter { !selfSet.contains($0.lowercased()) }
            if peers.count == 1 { return peers[0] }
            if peers.count == 2 { return peers.joined(separator: "、") }
        }
        return ParsedNativeForward.genericTitle
    }

    private static func unquoteNickname(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("「", "」"), ("\"", "\""), ("“", "”"), ("'", "'")]
        for (open, close) in pairs {
            if s.count >= 2, s.first == open, s.last == close {
                s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return s
    }

    private static func normalizeArchiveStem(_ rawStem: String) -> String {
        var stem = TextSanitizer.sanitize(rawStem, as: .title)
        // Strip ShareInbox staging prefix ("001-", "002-", ...) if present.
        if stem.count > 4 {
            let chars = Array(stem.prefix(4))
            if chars[0].isASCII && chars[0].isNumber &&
               chars[1].isASCII && chars[1].isNumber &&
               chars[2].isASCII && chars[2].isNumber &&
               chars[3] == "-" {
                stem = String(stem.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
        }
        // Strip macOS Finder duplicate suffixes like " (1)" / " 2" at the end of exported archive names.
        if let range = stem.range(of: #"(?:\s*[（(]\d+[）)]|\s+\d+)$"#, options: .regularExpression),
           stem.distance(from: stem.startIndex, to: range.lowerBound) >= 4
        {
            let prefix = String(stem[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let lowerPrefix = prefix.lowercased()
            if prefix.hasSuffix("聊天记录")
                || lowerPrefix.hasPrefix("chat history")
                || lowerPrefix.hasPrefix("group chat")
            {
                stem = prefix
            }
        }
        return stem
    }

    private static func matchedGroupName(in normalizedStem: String) -> String? {
        let ns = normalizedStem as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let m = groupStemRE.firstMatch(in: normalizedStem, range: full) {
            for idx in 1...4 {
                let r = m.range(at: idx)
                if r.location != NSNotFound {
                    let candidate = ns.substring(with: r).trimmingCharacters(in: .whitespaces)
                    if !candidate.isEmpty { return candidate }
                }
            }
        }
        if let m = enGroupStemRE.firstMatch(in: normalizedStem, range: full) {
            let r = m.range(at: 1)
            if r.location != NSNotFound {
                let candidate = unquoteNickname(ns.substring(with: r))
                if !candidate.isEmpty, candidate.lowercased() != "history" {
                    return candidate
                }
            }
        }
        return nil
    }

    static func isGroupArchiveStem(_ rawStem: String) -> Bool {
        let stem = normalizeArchiveStem(rawStem)
        guard !stem.isEmpty else { return false }
        let lower = stem.lowercased()
        if stem == "群聊的聊天记录" || lower == "group chat" || lower == "group chat history" || lower.hasPrefix("group chat ") {
            return true
        }
        return matchedGroupName(in: stem) != nil
    }

    static func cleanArchiveStem(_ rawStem: String, selfSet: Set<String>) -> String? {
        let stem = normalizeArchiveStem(rawStem)
        guard !stem.isEmpty else { return nil }
        if let groupName = matchedGroupName(in: stem) {
            return groupName
        }
        let ns = stem as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let m = enDMStemRE.firstMatch(in: stem, range: full) {
            let candidate = unquoteNickname(ns.substring(with: m.range(at: 1)))
            if !candidate.isEmpty {
                return candidate
            }
        }
        if let m = dmStemRE.firstMatch(in: stem, range: full) {
            let a = unquoteNickname(ns.substring(with: m.range(at: 1)))
            let b = unquoteNickname(ns.substring(with: m.range(at: 2)))
            if selfSet.contains(a.lowercased()) { return b }
            if selfSet.contains(b.lowercased()) { return a }
            return "\(a)和\(b)"
        }
        if stem.hasSuffix("的聊天记录"), stem.count > 5 {
            return unquoteNickname(String(stem.dropLast(5)))
        }
        return stem
    }

    static func isJunkPath(_ path: String) -> Bool {
        if path.hasPrefix("__MACOSX/") || path == "__MACOSX" { return true }
        let name = (path as NSString).lastPathComponent
        return name == ".DS_Store" || name.hasPrefix("._") || name == "Thumbs.db" || name == "desktop.ini" || name.isEmpty
    }

    static func sanitizeBatchID(_ raw: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128, trimmed != ".", trimmed != "..", !trimmed.hasPrefix("."),
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { throw NativeForwardError.invalidBatchID }
        return trimmed
    }

    /// `lstat`-based check: shared inputs must be regular files themselves — symlinks are never followed, so a
    /// sandboxed writer (e.g. the Share Extension inbox) cannot make the unsandboxed host read arbitrary files.
    static func validateRegularFile(_ url: URL) throws -> (URL, Int64) {
        guard url.isFileURL else {
            throw NativeForwardError.unsafeArchive("非本地文件：\(url.lastPathComponent)")
        }
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NativeForwardError.unsafeArchive("无法读取文件：\(url.lastPathComponent)")
        }
        let type = st.st_mode & S_IFMT
        if type == S_IFLNK {
            throw NativeForwardError.unsafeArchive("拒绝符号链接输入：\(url.lastPathComponent)")
        }
        guard type == S_IFREG else {
            throw NativeForwardError.unsafeArchive("非普通文件：\(url.lastPathComponent)")
        }
        return (url, Int64(st.st_size))
    }

    /// Opens with `O_NOFOLLOW` and re-checks the opened descriptor is a regular file (closes the lstat→open race).
    static func openRegularFileNoFollow(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw NativeForwardError.unsafeArchive("拒绝打开文件（可能为符号链接）：\(url.lastPathComponent)")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw NativeForwardError.unsafeArchive("非普通文件：\(url.lastPathComponent)")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Converts a WeChat filename into a whitespace-free, Codex-tokenizable name while keeping CJK characters.
    static func safeAttachmentFileName(_ displayName: String) -> String {
        let ns = displayName as NSString
        let rawExt = ns.pathExtension.lowercased()
        let ext = String(rawExt.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
            .prefix(12)
        var stem = TextSanitizer.safeFileSlug(for: ext.isEmpty ? displayName : ns.deletingPathExtension)
        if stem.hasPrefix(".") { stem = "_" + stem.drop(while: { $0 == "." }) }
        if stem.isEmpty { stem = "attachment" }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    static func uniqueFileName(_ base: String, used: inout Set<String>, in dir: URL) -> String {
        let fm = FileManager.default
        let ns = base as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        var candidate = base
        var n = 2
        while used.contains(candidate.lowercased()) || fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            n += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    /// Creates `<root>/<slug>/<batchID>/` with 0o700 on every directory we own and refuses symlinked components.
    static func preparePrivateBatchDirectory(root: URL, slug: String, batchID: String) throws -> URL {
        let fm = FileManager.default
        let safeSlug = slug.isEmpty || slug == "." || slug == ".." ? "wechat" : slug
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let slugDir = root.appendingPathComponent(safeSlug, isDirectory: true)
        let batchDir = slugDir.appendingPathComponent(batchID, isDirectory: true)
        for dir in [slugDir, batchDir] {
            var st = stat()
            if lstat(dir.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw NativeForwardError.unsafeArchive("附件目录被符号链接或文件占用")
                }
            } else {
                try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            guard chmod(dir.path, 0o700) == 0 else {
                throw NativeForwardError.unsafeArchive("无法设置附件目录权限")
            }
        }
        let canonicalRoot = root.resolvingSymlinksInPath().path
        guard batchDir.resolvingSymlinksInPath().path.hasPrefix(canonicalRoot + "/") else {
            throw NativeForwardError.unsafeArchive("附件目录越界")
        }
        return batchDir
    }

    /// Writes into a hidden 0o600 temp file inside the destination dir, then `rename(2)`s it into place.
    static func atomicPrivateWrite(to finalURL: URL, body: (FileHandle) throws -> Int64) throws -> Int64 {
        let fm = FileManager.default
        let dir = finalURL.deletingLastPathComponent()
        let tmpURL = dir.appendingPathComponent(".wfa-tmp-\(UUID().uuidString)")
        guard fm.createFile(atPath: tmpURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NativeForwardError.unsafeArchive("无法创建附件临时文件")
        }
        do {
            _ = chmod(tmpURL.path, 0o600)
            let handle = try FileHandle(forWritingTo: tmpURL)
            let size: Int64
            do {
                size = try body(handle)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard Darwin.rename(tmpURL.path, finalURL.path) == 0 else {
                throw NativeForwardError.unsafeArchive("附件落盘失败（errno \(errno)）")
            }
            return size
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    /// Attachments referenced in message bodies come first (in message order), standalone ones keep archive order.
    static func orderAttachmentsByReference(
        _ attachments: [ExtractedForwardAttachment],
        messages: [ChatMessage]
    ) -> [ExtractedForwardAttachment] {
        guard attachments.count > 1, !messages.isEmpty else { return attachments }
        var firstRef: [String: Int] = [:]
        for (idx, msg) in messages.enumerated() {
            for att in attachments where firstRef[att.id] == nil {
                let stem = (att.displayName as NSString).deletingPathExtension
                if msg.text.contains(att.displayName) || (stem.count >= 4 && msg.text.contains(stem)) {
                    firstRef[att.id] = idx
                }
            }
        }
        guard !firstRef.isEmpty else { return attachments }
        return attachments.enumerated().sorted { lhs, rhs in
            let l = firstRef[lhs.element.id] ?? Int.max
            let r = firstRef[rhs.element.id] ?? Int.max
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)
    }
}

// MARK: - Safe in-process ZIP reader (zlib)

struct ZipEntry: Equatable {
    let path: String
    let method: UInt16
    let flags: UInt16
    let crc32: UInt32
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
    let isDirectory: Bool
}

/// Minimal, defensive ZIP reader: stored/deflate only, no ZIP64, no multi-disk, no encryption, no symlinks,
/// no traversal, no duplicates, ≤1000 entries, ≤512 MiB declared and actual output, CRC-32 + length verified.
final class SafeZipReader: @unchecked Sendable {
    static let maxEntries = 1000
    static let maxTotalUncompressedBytes: Int64 = 512 * 1024 * 1024
    static let maxArchiveBytes: Int64 = 1024 * 1024 * 1024

    let data: Data
    let entries: [ZipEntry]
    private let centralDirectoryOffset: Int

    convenience init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if Int64(values.fileSize ?? 0) > Self.maxArchiveBytes {
            throw NativeForwardError.fileTooLarge("压缩包超过 1 GiB 上限")
        }
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Maps the archive read-only through an `O_NOFOLLOW` descriptor so a swapped-in symlink can never be read.
    convenience init(noFollowURL url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw NativeForwardError.unsafeArchive("拒绝打开压缩包（可能为符号链接）：\(url.lastPathComponent)")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw NativeForwardError.unsafeArchive("非普通文件：\(url.lastPathComponent)")
        }
        let size = Int64(st.st_size)
        if size > Self.maxArchiveBytes {
            throw NativeForwardError.fileTooLarge("压缩包超过 1 GiB 上限")
        }
        guard size > 0 else {
            throw NativeForwardError.corruptArchive("文件过短，不是有效 ZIP")
        }
        guard let mapped = mmap(nil, Int(size), PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else {
            throw NativeForwardError.corruptArchive("无法映射压缩包")
        }
        let length = Int(size)
        let data = Data(bytesNoCopy: mapped, count: length, deallocator: .custom { ptr, count in
            munmap(ptr, count)
        })
        try self.init(data: data)
    }

    init(data rawData: Data) throws {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        self.data = data
        let (parsed, cdOffset) = try Self.parseCentralDirectory(data)
        self.entries = parsed
        self.centralDirectoryOffset = cdOffset
    }

    // MARK: Little-endian readers

    private static func u16(_ d: Data, _ off: Int) throws -> UInt16 {
        guard off >= 0, off + 2 <= d.count else { throw NativeForwardError.corruptArchive("越界读取") }
        return UInt16(d[off]) | (UInt16(d[off + 1]) << 8)
    }

    private static func u32(_ d: Data, _ off: Int) throws -> UInt32 {
        guard off >= 0, off + 4 <= d.count else { throw NativeForwardError.corruptArchive("越界读取") }
        return UInt32(d[off]) | (UInt32(d[off + 1]) << 8) | (UInt32(d[off + 2]) << 16) | (UInt32(d[off + 3]) << 24)
    }

    private static func parseCentralDirectory(_ d: Data) throws -> ([ZipEntry], Int) {
        guard d.count >= 22 else { throw NativeForwardError.corruptArchive("文件过短，不是有效 ZIP") }
        var eocd = -1
        let lowerBound = max(0, d.count - 22 - 0xFFFF)
        var i = d.count - 22
        while i >= lowerBound {
            if d[i] == 0x50, d[i + 1] == 0x4B, d[i + 2] == 0x05, d[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else { throw NativeForwardError.corruptArchive("缺少中央目录结束记录") }
        if eocd >= 20, try u32(d, eocd - 20) == 0x0706_4B50 {
            throw NativeForwardError.unsafeArchive("不支持 ZIP64 压缩包")
        }

        let diskNumber = try u16(d, eocd + 4)
        let cdDisk = try u16(d, eocd + 6)
        let entriesOnDisk = try u16(d, eocd + 8)
        let totalEntries = try u16(d, eocd + 10)
        let cdSize = try u32(d, eocd + 12)
        let cdOffset = try u32(d, eocd + 16)

        if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            throw NativeForwardError.unsafeArchive("不支持 ZIP64 压缩包")
        }
        if diskNumber != 0 || cdDisk != 0 || entriesOnDisk != totalEntries {
            throw NativeForwardError.unsafeArchive("不支持分卷压缩包")
        }
        if Int(totalEntries) > maxEntries {
            throw NativeForwardError.unsafeArchive("条目数超过 \(maxEntries) 上限")
        }
        guard Int(cdOffset) + Int(cdSize) <= eocd else {
            throw NativeForwardError.corruptArchive("中央目录越界")
        }

        var entries: [ZipEntry] = []
        var seenPaths = Set<String>()
        var totalUncompressed: Int64 = 0
        var p = Int(cdOffset)
        for _ in 0..<Int(totalEntries) {
            guard try u32(d, p) == 0x0201_4B50 else {
                throw NativeForwardError.corruptArchive("中央目录条目签名错误")
            }
            let flags = try u16(d, p + 8)
            let method = try u16(d, p + 10)
            let crc = try u32(d, p + 16)
            let compSize = try u32(d, p + 20)
            let uncompSize = try u32(d, p + 24)
            let nameLen = Int(try u16(d, p + 28))
            let extraLen = Int(try u16(d, p + 30))
            let commentLen = Int(try u16(d, p + 32))
            let diskStart = try u16(d, p + 34)
            let externalAttr = try u32(d, p + 38)
            let localOffset = try u32(d, p + 42)
            let nameStart = p + 46
            let extraStart = nameStart + nameLen
            let next = extraStart + extraLen + commentLen
            guard next <= Int(cdOffset) + Int(cdSize) else {
                throw NativeForwardError.corruptArchive("中央目录条目越界")
            }

            if flags & 0x0001 != 0 || flags & 0x0040 != 0 {
                throw NativeForwardError.unsafeArchive("包含加密条目")
            }
            if method != 0 && method != 8 {
                throw NativeForwardError.unsafeArchive("不支持的压缩算法（method \(method)）")
            }
            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw NativeForwardError.unsafeArchive("不支持 ZIP64 条目")
            }
            if diskStart != 0 {
                throw NativeForwardError.unsafeArchive("不支持分卷压缩包")
            }
            // Reject ZIP64 extended-information extra fields outright.
            var e = extraStart
            while e + 4 <= extraStart + extraLen {
                let headerID = try u16(d, e)
                let size = Int(try u16(d, e + 2))
                if headerID == 0x0001 { throw NativeForwardError.unsafeArchive("不支持 ZIP64 条目") }
                e += 4 + size
            }
            let mode = (externalAttr >> 16) & 0o170000
            if mode == 0o120000 {
                throw NativeForwardError.unsafeArchive("包含符号链接条目")
            }

            let nameBytes = d.subdata(in: nameStart..<extraStart)
            if nameBytes.contains(0) {
                throw NativeForwardError.unsafeArchive("条目名包含空字符")
            }
            let rawName: String
            if flags & 0x0800 != 0 {
                guard let s = String(data: nameBytes, encoding: .utf8) else {
                    throw NativeForwardError.unsafeArchive("条目名编码非法")
                }
                rawName = s
            } else {
                rawName = ClipboardAndFileParser.decodeBytes(nameBytes)
            }
            let path = try validatedEntryPath(rawName)
            let key = path.lowercased()
            if seenPaths.contains(key) {
                throw NativeForwardError.unsafeArchive("包含重复条目：\(path)")
            }
            seenPaths.insert(key)

            let isDirectory = rawName.hasSuffix("/") || mode == 0o040000
            if isDirectory, uncompSize != 0 {
                throw NativeForwardError.corruptArchive("目录条目带有数据")
            }
            if !isDirectory, mode != 0, mode != 0o100000 {
                throw NativeForwardError.unsafeArchive("包含非常规文件条目：\(path)")
            }
            totalUncompressed += Int64(uncompSize)
            if totalUncompressed > maxTotalUncompressedBytes {
                throw NativeForwardError.unsafeArchive("解压总大小超过 512 MiB 上限")
            }
            if method == 0, compSize != uncompSize {
                throw NativeForwardError.corruptArchive("存储条目大小不一致：\(path)")
            }
            entries.append(ZipEntry(
                path: path,
                method: method,
                flags: flags,
                crc32: crc,
                compressedSize: UInt64(compSize),
                uncompressedSize: UInt64(uncompSize),
                localHeaderOffset: UInt64(localOffset),
                isDirectory: isDirectory
            ))
            p = next
        }
        return (entries, Int(cdOffset))
    }

    /// Rejects traversal (`..`), absolute paths, backslashes, drive letters and control characters.
    static func validatedEntryPath(_ raw: String) throws -> String {
        if raw.isEmpty { throw NativeForwardError.unsafeArchive("空条目名") }
        if raw.contains("\\") { throw NativeForwardError.unsafeArchive("条目名包含反斜杠：\(raw)") }
        if raw.hasPrefix("/") || raw.hasPrefix("~") { throw NativeForwardError.unsafeArchive("条目为绝对路径：\(raw)") }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw NativeForwardError.unsafeArchive("条目名包含控制字符")
        }
        let components = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if let first = components.first, first.count == 2, first.hasSuffix(":") {
            throw NativeForwardError.unsafeArchive("条目为绝对路径：\(raw)")
        }
        if components.contains("..") { throw NativeForwardError.unsafeArchive("检测到路径遍历条目：\(raw)") }
        let cleaned = components.filter { $0 != "." }
        guard !cleaned.isEmpty else { throw NativeForwardError.unsafeArchive("空条目名") }
        return cleaned.joined(separator: "/") + (raw.hasSuffix("/") ? "/" : "")
    }

    // MARK: Extraction

    func extractData(_ entry: ZipEntry) throws -> Data {
        var out = Data()
        out.reserveCapacity(Int(min(entry.uncompressedSize, 64 * 1024 * 1024)))
        try extract(entry) { out.append($0) }
        return out
    }

    /// Streams the entry's bytes to `sink`, enforcing declared length and CRC-32.
    func extract(_ entry: ZipEntry, sink: (Data) throws -> Void) throws {
        let lh = Int(entry.localHeaderOffset)
        guard try Self.u32(data, lh) == 0x0403_4B50 else {
            throw NativeForwardError.corruptArchive("本地文件头签名错误：\(entry.path)")
        }
        let localFlags = try Self.u16(data, lh + 6)
        if localFlags & 0x0001 != 0 { throw NativeForwardError.unsafeArchive("包含加密条目") }
        let nameLen = Int(try Self.u16(data, lh + 26))
        let extraLen = Int(try Self.u16(data, lh + 28))
        let start = lh + 30 + nameLen + extraLen
        let compSize = Int(entry.compressedSize)
        guard start >= 0, start + compSize <= centralDirectoryOffset, start + compSize <= data.count else {
            throw NativeForwardError.corruptArchive("条目数据越界：\(entry.path)")
        }
        let expected = entry.uncompressedSize
        var produced: UInt64 = 0
        var crc: uLong = crc32(0, nil, 0)

        func emit(_ ptr: UnsafePointer<Bytef>, _ count: Int) throws {
            guard count > 0 else { return }
            produced += UInt64(count)
            guard produced <= expected else {
                throw NativeForwardError.corruptArchive("实际解压大小超过声明：\(entry.path)")
            }
            crc = crc32(crc, ptr, uInt(count))
            try sink(Data(bytes: ptr, count: count))
        }

        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
                if compSize == 0, expected == 0, entry.method == 0 { return }
                throw NativeForwardError.corruptArchive("空数据：\(entry.path)")
            }
            let input = base.advanced(by: start)
            if entry.method == 0 {
                var offset = 0
                while offset < compSize {
                    let n = min(1 << 20, compSize - offset)
                    try emit(input.advanced(by: offset), n)
                    offset += n
                }
                return
            }

            var stream = z_stream()
            let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else { throw NativeForwardError.corruptArchive("zlib 初始化失败") }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: input)
            stream.avail_in = uInt(compSize)

            let chunk = 64 * 1024
            let outBuf = UnsafeMutablePointer<Bytef>.allocate(capacity: chunk)
            defer { outBuf.deallocate() }
            while true {
                stream.next_out = outBuf
                stream.avail_out = uInt(chunk)
                let status = inflate(&stream, Z_NO_FLUSH)
                let have = chunk - Int(stream.avail_out)
                try emit(outBuf, have)
                if status == Z_STREAM_END { break }
                if status == Z_OK { continue }
                if status == Z_BUF_ERROR && have > 0 { continue }
                throw NativeForwardError.corruptArchive("deflate 数据损坏（\(status)）：\(entry.path)")
            }
        }

        guard produced == expected else {
            throw NativeForwardError.corruptArchive("解压长度校验失败：\(entry.path)")
        }
        guard UInt32(truncatingIfNeeded: crc) == entry.crc32 else {
            throw NativeForwardError.corruptArchive("CRC-32 校验失败：\(entry.path)")
        }
    }
}
