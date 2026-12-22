import Foundation

/// A captured image or file attachment accumulated inside a `CaptureBasket`.
public struct BasketAttachment: Identifiable, Equatable, Codable, Sendable {
    public var id: String
    public var fileURL: URL
    public var displayName: String
    public var isImage: Bool
    public var capturedAt: Date

    public init(
        id: String? = nil,
        fileURL: URL,
        displayName: String? = nil,
        isImage: Bool? = nil,
        capturedAt: Date = Date()
    ) {
        let stdPath = fileURL.standardizedFileURL.path
        if let id, !id.isEmpty {
            self.id = id
        } else {
            self.id = "att_" + TextSanitizer.sha256Prefix(stdPath, length: 16)
        }
        self.fileURL = fileURL
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.displayName = trimmedName.isEmpty ? fileURL.lastPathComponent : trimmedName
        if let isImage {
            self.isImage = isImage
        } else {
            self.isImage = Self.isImageExtension(fileURL.pathExtension)
        }
        self.capturedAt = capturedAt
    }

    public static func isImageExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"].contains(lower)
    }
}

/// A single clipboard capture event (text selection, single bubble, or attachment) stored in `CaptureBasket`.
public struct BasketEntry: Identifiable, Equatable, Sendable {
    public var id: String
    public var capturedAt: Date
    public var inferredTitle: String?
    public var messages: [ChatMessage]
    public var attachments: [BasketAttachment]
    public var rawFingerprint: String

    public init(
        id: String,
        capturedAt: Date,
        inferredTitle: String?,
        messages: [ChatMessage],
        attachments: [BasketAttachment],
        rawFingerprint: String
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.inferredTitle = inferredTitle
        self.messages = messages
        self.attachments = attachments
        self.rawFingerprint = rawFingerprint
    }
}

/// Pure-Swift, thread-safe accumulator for WeChat messages and attachments copied (`⌘C`) while inside WeChat.
public final class CaptureBasket: @unchecked Sendable {
    public static let defaultFallbackTitle = "微信剪贴板摘录"
    public static let defaultFallbackSender = "微信消息"
    private static let dedupWindowSeconds: TimeInterval = 600
    private static let parsedTitleSentinel = "__WFA_UNSET_THREAD_TITLE__"

    private static let selfExportPrefixes: [String] = [
        "[微信聊天 · ",
        "[WeChat · ",
    ]

    private static let structuredHeaderRegexes: [NSRegularExpression] = [
        try! NSRegularExpression(
            pattern: #"^([^\n:：]{1,64}?)\s+(?:((?:20\d{2}[-/])?\d{1,2}[-/]\d{1,2})\s+)?(\d{1,2}:\d{2}(?::\d{2})?)\s*[:：]?$"#
        ),
        try! NSRegularExpression(
            pattern: #"^((?:20\d{2}[-/])?\d{1,2}[-/]\d{1,2})\s+(\d{1,2}:\d{2}(?::\d{2})?)\s+([^\n:：]{1,64}?)\s*$"#
        ),
        try! NSRegularExpression(
            pattern: #"^\[?((?:20\d{2}[-/])?\d{1,2}[-/]\d{1,2})?\s*(\d{1,2}:\d{2}(?::\d{2})?)\]?\s+([^\n:：]{1,64}?)\s*[:：]\s*(.*)$"#
        ),
        try! NSRegularExpression(
            pattern: #"^([^\n:：]{1,48}?)\s+((?:20\d{2}[-/])?\d{1,2}[-/]\d{1,2})\s+(\d{1,2}:\d{2}(?::\d{2})?)\s*[:：]?\s+(.+)$"#
        ),
    ]

    private static let hhmmFormatterLock = NSLock()
    private static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private let lock = NSLock()
    private let parser = ClipboardAndFileParser()
    private let redactor = PrivacyRedactor()

    private var _entries: [BasketEntry] = []
    private var _lastUpdatedAt: Date? = nil
    private var _parsedTitleEntryIDs: Set<String> = []
    private var _parsedGroupEntryIDs: Set<String> = []

    public init() {}

    public private(set) var entries: [BasketEntry] {
        get { lock.withLock { _entries } }
        set { lock.withLock { _entries = newValue } }
    }

    public private(set) var lastUpdatedAt: Date? {
        get { lock.withLock { _lastUpdatedAt } }
        set { lock.withLock { _lastUpdatedAt = newValue } }
    }

    public var totalMessageCount: Int {
        lock.withLock { unlockedAllMessages().filter { !$0.isGapMarker }.count }
    }

    public var totalAttachmentCount: Int {
        lock.withLock { unlockedAllAttachments().count }
    }

    public var totalImageAttachmentCount: Int {
        lock.withLock { unlockedAllAttachments().filter(\.isImage).count }
    }

    public var totalFileAttachmentCount: Int {
        lock.withLock { unlockedAllAttachments().filter { !$0.isImage }.count }
    }

    public var isEmpty: Bool {
        lock.withLock { _entries.isEmpty }
    }

    /// Prefers the latest explicitly parsed multi-select chat title, else the latest non-empty `inferredTitle`, else `"微信剪贴板摘录"`.
    public var inferredChatTitle: String {
        lock.withLock { unlockedInferredChatTitle() }
    }

    /// Flattened, chronological messages across all entries with adjacent and overlapping duplicates removed.
    public var allMessages: [ChatMessage] {
        lock.withLock { unlockedAllMessages() }
    }

    /// Flattened, chronological attachments across all entries deduplicated by standardized file path.
    public var allAttachments: [BasketAttachment] {
        lock.withLock { unlockedAllAttachments() }
    }

    // MARK: - Ingestion

    @discardableResult
    public func ingestPlainText(
        _ rawText: String,
        fallbackChatTitle: String?,
        selfNames: [String] = [],
        now: Date = Date()
    ) -> BasketEntry? {
        let normalizedLineEndings = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalizedLineEndings.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !Self.isSelfExportedBundle(trimmed) else { return nil }

        let fingerprint = TextSanitizer.sha256Prefix("txt|\(trimmed)", length: 16)
        let cleanFallbackTitle = Self.cleanChatTitle(fallbackChatTitle)

        var parsedMessages: [ChatMessage] = []
        var entryTitle: String? = cleanFallbackTitle
        var titleFromMultiSelect = false
        var groupFromParsedThread = false

        let shouldTryStructuredParser = parser.looksLikeWeChatThread(trimmed)
            || Self.hasStructuredWeChatHeader(trimmed)
            || Self.looksLikeJSONPayload(trimmed)

        if shouldTryStructuredParser {
            if let draft = try? parser.parsePastedText(
                trimmed,
                fallbackTitle: Self.parsedTitleSentinel,
                selfNames: selfNames,
                source: .clipboardPaste
            ) {
                parsedMessages = draft.messages
                groupFromParsedThread = draft.isGroup
                if draft.title != Self.parsedTitleSentinel,
                   let explicitTitle = Self.cleanChatTitle(draft.title)
                {
                    entryTitle = explicitTitle
                    titleFromMultiSelect = true
                }
            } else if parser.looksLikeWeChatThread(trimmed) {
                // Recognized WeChat thread whose lines were exclusively sticker/system noise.
                return nil
            }
        }

        if parsedMessages.isEmpty {
            let cleaned = parser.cleanMessagePayload(trimmed)
            guard !cleaned.isEmpty, !TextSanitizer.isSystemOrStickerNoise(cleaned) else {
                return nil
            }
            let sender = cleanFallbackTitle ?? Self.defaultFallbackSender
            let currentHHmm = Self.formatHHmm(now)
            let msg = ChatMessage(
                sender: sender,
                side: .peer,
                text: cleaned,
                timestampMs: Int64(now.timeIntervalSince1970 * 1000.0),
                timeLabel: currentHHmm,
                sharedURL: TextSanitizer.extractFirstURL(from: cleaned)
            )
            parsedMessages = [msg]
        }

        return lock.withLock {
            if unlockedIsDuplicateFingerprint(fingerprint, now: now) {
                return nil
            }

            let entryID = "entry_" + TextSanitizer.sha256Prefix(
                "\(fingerprint)|\(now.timeIntervalSince1970)|\(_entries.count)",
                length: 12
            )
            let entry = BasketEntry(
                id: entryID,
                capturedAt: now,
                inferredTitle: entryTitle,
                messages: parsedMessages,
                attachments: [],
                rawFingerprint: fingerprint
            )
            _entries.append(entry)
            if titleFromMultiSelect {
                _parsedTitleEntryIDs.insert(entry.id)
            }
            if groupFromParsedThread {
                _parsedGroupEntryIDs.insert(entry.id)
            }
            _lastUpdatedAt = now
            return entry
        }
    }

    @discardableResult
    public func ingestAttachment(
        _ attachment: BasketAttachment,
        fallbackChatTitle: String?,
        now: Date = Date()
    ) -> BasketEntry? {
        let stdPath = attachment.fileURL.standardizedFileURL.path
        guard !stdPath.isEmpty else { return nil }

        let fingerprint = TextSanitizer.sha256Prefix("att|\(stdPath)", length: 16)
        let cleanTitle = Self.cleanChatTitle(fallbackChatTitle)

        return lock.withLock {
            let alreadyExists = _entries.contains { entry in
                if entry.rawFingerprint == fingerprint { return true }
                return entry.attachments.contains { existing in
                    existing.fileURL.standardizedFileURL.path == stdPath || existing.id == attachment.id
                }
            }
            guard !alreadyExists else { return nil }

            let entryID = "entry_" + TextSanitizer.sha256Prefix(
                "\(fingerprint)|\(now.timeIntervalSince1970)|\(_entries.count)",
                length: 12
            )
            let entry = BasketEntry(
                id: entryID,
                capturedAt: now,
                inferredTitle: cleanTitle,
                messages: [],
                attachments: [attachment],
                rawFingerprint: fingerprint
            )
            _entries.append(entry)
            _lastUpdatedAt = now
            return entry
        }
    }

    // MARK: - Mutation & Expiry

    public func removeEntry(id: String) {
        lock.withLock {
            _entries.removeAll { $0.id == id }
            _parsedTitleEntryIDs.remove(id)
            _parsedGroupEntryIDs.remove(id)
            _lastUpdatedAt = _entries.last?.capturedAt
        }
    }

    public func clear() {
        lock.withLock {
            _entries.removeAll()
            _parsedTitleEntryIDs.removeAll()
            _parsedGroupEntryIDs.removeAll()
            _lastUpdatedAt = nil
        }
    }

    @discardableResult
    public func purgeIfStale(olderThan seconds: TimeInterval = 1800, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !_entries.isEmpty, let last = _lastUpdatedAt else { return false }
            let elapsed = now.timeIntervalSince(last)
            let isStale = seconds <= 0 ? (elapsed > 0) : (elapsed >= seconds)
            guard isStale else { return false }
            _entries.removeAll()
            _parsedTitleEntryIDs.removeAll()
            _parsedGroupEntryIDs.removeAll()
            _lastUpdatedAt = nil
            return true
        }
    }

    // MARK: - Exporting & Rendering

    public func toDraft(now: Date = Date()) -> ChatSessionDraft? {
        lock.withLock {
            let messages = unlockedAllMessages()
            guard !messages.filter({ !$0.isGapMarker }).isEmpty else { return nil }
            let attachments = unlockedAllAttachments()
            let title = unlockedInferredChatTitle()
            let distinctSenders = Set(messages.map { $0.sender.lowercased() })
            let isGroup = !_parsedGroupEntryIDs.isEmpty || distinctSenders.count >= 3
            return ChatSessionDraft(
                title: title,
                isGroup: isGroup,
                source: .clipboardPaste,
                messages: messages,
                exportedAt: now,
                sourceDetail: attachments.isEmpty ? nil : "attachments:\(attachments.count)"
            )
        }
    }

    public func renderForClipboard(
        redaction: RedactionOptions = .disabled
    ) -> (text: String, messageCount: Int, attachmentCount: Int, redactionStats: RedactionStats)? {
        let snapshot: (title: String, isGroup: Bool, messages: [ChatMessage], attachments: [BasketAttachment]) = lock.withLock {
            let messages = unlockedAllMessages()
            let attachments = unlockedAllAttachments()
            let title = unlockedInferredChatTitle()
            let distinctSenders = Set(messages.map { $0.sender.lowercased() })
            let isGroup = !_parsedGroupEntryIDs.isEmpty || distinctSenders.count >= 3
            return (title, isGroup, messages, attachments)
        }

        let nonGapCount = snapshot.messages.filter { !$0.isGapMarker }.count
        guard nonGapCount > 0 || !snapshot.attachments.isEmpty else { return nil }

        let baseDraft = ChatSessionDraft(
            title: snapshot.title,
            isGroup: snapshot.isGroup,
            source: .clipboardPaste,
            messages: snapshot.messages
        )
        let (processedDraft, stats) = redactor.redact(baseDraft, options: redaction)
        let cleanTitle = TextSanitizer.singleLine(processedDraft.title)
        let effectiveTitle = cleanTitle.isEmpty ? Self.defaultFallbackTitle : cleanTitle
        let attachmentCount = snapshot.attachments.count
        let attachmentSuffix = attachmentCount > 0 ? " · \(attachmentCount) 附件" : ""
        let redactedSuffix = (redaction.enabled && stats.total > 0) ? " · 已脱敏" : ""

        var lines: [String] = [
            "[微信聊天 · \(effectiveTitle) · \(nonGapCount) 条\(attachmentSuffix)\(redactedSuffix)]",
        ]

        var lastTime: String? = nil
        for msg in processedDraft.messages {
            if msg.isGapMarker {
                lines.append("…（此处省略部分消息）…")
                continue
            }
            if let t = msg.timeLabel, !t.isEmpty, t != lastTime {
                lines.append("--- \(TextSanitizer.singleLine(t)) ---")
                lastTime = t
            }
            let sender = msg.side == .selfUser ? "我" : TextSanitizer.singleLine(msg.sender)
            lines.append("\(sender): \(msg.text)")
        }

        if !snapshot.attachments.isEmpty {
            if !processedDraft.messages.isEmpty {
                lines.append("")
            }
            lines.append("[附件]")
            for att in snapshot.attachments {
                let refPath = Self.tildeAbbreviatedPath(att.fileURL.path)
                if redaction.enabled {
                    let (redactedPath, pathStats) = redactor.redactText(refPath, options: redaction)
                    if pathStats.total > 0 {
                        // Never expose a filename containing raw PII when redaction is enabled.
                        let ext = att.fileURL.pathExtension
                        let extLabel = ext.isEmpty ? "" : ".\(ext)"
                        lines.append("[已脱敏附件路径\(extLabel)] (\(redactedPath.split(separator: "/").last.map(String.init) ?? "redacted"))")
                        continue
                    }
                }
                lines.append("@\(refPath)")
            }
        }

        return (
            text: lines.joined(separator: "\n"),
            messageCount: nonGapCount,
            attachmentCount: attachmentCount,
            redactionStats: stats
        )
    }

    // MARK: - Pure-Swift Helpers (Loop Guard, Title Cleanup, HTML/RTF Text Extraction)

    public static func isSelfExportedBundle(_ text: String) -> Bool {
        let trimmed = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return selfExportPrefixes.contains { trimmed.hasPrefix($0) }
    }

    public static func cleanChatTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let sanitized = TextSanitizer.sanitize(raw, as: .title)
        let display = TextSanitizer.displayTitle(sanitized)
        guard !display.isEmpty else { return nil }
        guard TextSanitizer.isPlausibleChatTitle(display, fromOCR: false) else { return nil }
        return display
    }

    /// Pure-Swift, zero-WebKit HTML-to-plain-text extractor safe for untrusted clipboard payloads.
    public static func extractPlainText(fromHTML html: String) -> String {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        var text = html
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Remove HTML comments and non-content blocks first.
        text = text.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(
            of: #"(?is)<(head|script|style|noscript|svg|template|iframe|object)\b[^>]*>[\s\S]*?</\1>"#,
            with: "",
            options: .regularExpression
        )
        // Preserve semantic line breaks and table cell separation.
        text = text.replacingOccurrences(
            of: #"(?i)<(?:br\s*/?|/p|/div|/li|/tr|/h[1-6]|/blockquote|/pre|/section|/article)\b[^>]*>"#,
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)</(?:td|th)\b[^>]*>"#,
            with: " ",
            options: .regularExpression
        )
        // Strip remaining inline/opening tags without breaking adjacent CJK words.
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = TextSanitizer.decodeEntities(text)
            .replacingOccurrences(of: "\u{A0}", with: " ")

        return normalizeExtractedLines(text)
    }

    /// Pure-Swift RTF-to-plain-text extractor supporting macOS Unicode escapes (`\uN?`) and hex-encoded bytes (`\'hh`).
    public static func extractPlainText(fromRTF rtf: String) -> String {
        let trimmed = rtf.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.hasPrefix("{\\rtf") else {
            return normalizeExtractedLines(TextSanitizer.sanitize(trimmed, as: .body))
        }

        let chars = Array(trimmed)
        let count = chars.count
        var i = 0

        struct GroupState {
            var skip: Bool
            var uc: Int
        }
        var stack: [GroupState] = []
        var state = GroupState(skip: false, uc: 1)
        var skipFallbackChars = 0

        var out = ""
        var hexByteBuffer: [UInt8] = []
        var pendingHighSurrogate: UInt32? = nil

        func flushPendingSurrogate() {
            pendingHighSurrogate = nil
        }

        func flushHexBytes() {
            guard !hexByteBuffer.isEmpty else { return }
            if !state.skip {
                out.append(ClipboardAndFileParser.decodeBytes(Data(hexByteBuffer)))
            }
            hexByteBuffer.removeAll(keepingCapacity: true)
        }

        let skippedDestinations: Set<String> = [
            "fonttbl", "colortbl", "stylesheet", "info", "pict", "object",
            "header", "footer", "headerl", "headerr", "headerf",
            "footerl", "footerr", "footerf", "listtable", "listoverridetable",
            "revtbl", "rsidtbl", "generator", "mmathpr", "xmlnstbl",
        ]

        while i < count {
            let ch = chars[i]

            if ch == "{" {
                flushHexBytes()
                stack.append(state)
                i += 1
                // Check for ignorable destination `{\*...`
                if i + 1 < count && chars[i] == "\\" && chars[i + 1] == "*" {
                    state.skip = true
                    i += 2
                }
                continue
            }

            if ch == "}" {
                flushHexBytes()
                if let prev = stack.popLast() {
                    state = prev
                }
                skipFallbackChars = 0
                i += 1
                continue
            }

            if ch == "\r" || ch == "\n" {
                i += 1
                continue
            }

            if ch == "\\" {
                guard i + 1 < count else { break }
                let next = chars[i + 1]

                // Hex-escaped byte `\'hh`
                if next == "'", i + 3 < count {
                    let hexStr = String([chars[i + 2], chars[i + 3]])
                    if let byte = UInt8(hexStr, radix: 16) {
                        i += 4
                        if skipFallbackChars > 0 {
                            skipFallbackChars -= 1
                        } else if !state.skip {
                            hexByteBuffer.append(byte)
                        }
                        continue
                    }
                }

                flushHexBytes()

                // Escaped literal characters & control symbols
                if next == "\\" || next == "{" || next == "}" {
                    i += 2
                    if skipFallbackChars > 0 {
                        skipFallbackChars -= 1
                    } else if !state.skip {
                        out.append(next)
                    }
                    continue
                }
                if next == "\n" || next == "\r" {
                    i += 2
                    if !state.skip { out.append("\n") }
                    continue
                }
                if next == "~" {
                    i += 2
                    if !state.skip { out.append(" ") }
                    continue
                }
                if next == "_" {
                    i += 2
                    if !state.skip { out.append("-") }
                    continue
                }
                if next == "-" {
                    i += 2
                    continue
                }
                if !next.isASCII || !next.isLetter {
                    i += 2
                    continue
                }

                // Control word: `\<letters>[optional signed int][optional single space]`
                i += 1
                var word = ""
                while i < count, chars[i].isASCII, chars[i].isLetter {
                    word.append(chars[i])
                    i += 1
                }

                var paramStr = ""
                if i < count && (chars[i] == "-" || chars[i].isNumber) {
                    if chars[i] == "-" {
                        paramStr.append("-")
                        i += 1
                    }
                    while i < count && chars[i].isNumber {
                        paramStr.append(chars[i])
                        i += 1
                    }
                }
                // Consume optional single space delimiter terminating the control word.
                if i < count && chars[i] == " " {
                    i += 1
                }

                let lowerWord = word.lowercased()
                if skippedDestinations.contains(lowerWord) {
                    state.skip = true
                } else if lowerWord == "uc", let n = Int(paramStr) {
                    state.uc = max(0, n)
                } else if lowerWord == "u", let rawVal = Int(paramStr) {
                    let codePoint = rawVal < 0 ? (rawVal + 65536) : rawVal
                    if !state.skip {
                        if (0xD800...0xDBFF).contains(codePoint) {
                            pendingHighSurrogate = UInt32(codePoint)
                        } else if (0xDC00...0xDFFF).contains(codePoint), let high = pendingHighSurrogate {
                            let combined = 0x10000 + ((high - 0xD800) << 10) + (UInt32(codePoint) - 0xDC00)
                            if let scalar = Unicode.Scalar(combined) {
                                out.unicodeScalars.append(scalar)
                            }
                            pendingHighSurrogate = nil
                        } else {
                            flushPendingSurrogate()
                            if let scalar = Unicode.Scalar(codePoint) {
                                out.unicodeScalars.append(scalar)
                            }
                        }
                    }
                    skipFallbackChars = state.uc
                } else if lowerWord == "par" || lowerWord == "line" {
                    if !state.skip { out.append("\n") }
                } else if lowerWord == "tab" {
                    if !state.skip { out.append("\t") }
                }
                continue
            }

            flushHexBytes()
            i += 1
            if skipFallbackChars > 0 {
                skipFallbackChars -= 1
                continue
            }
            if !state.skip {
                out.append(ch)
            }
        }

        flushHexBytes()
        return normalizeExtractedLines(out)
    }

    // MARK: - Internal Unlocked Helpers

    private func unlockedIsDuplicateFingerprint(_ fingerprint: String, now: Date) -> Bool {
        if _entries.last?.rawFingerprint == fingerprint {
            return true
        }
        return _entries.contains { entry in
            entry.rawFingerprint == fingerprint && abs(now.timeIntervalSince(entry.capturedAt)) <= Self.dedupWindowSeconds
        }
    }

    private func unlockedInferredChatTitle() -> String {
        for entry in _entries.reversed() where _parsedTitleEntryIDs.contains(entry.id) {
            if let title = entry.inferredTitle, !title.isEmpty {
                return title
            }
        }
        for entry in _entries.reversed() {
            if let title = entry.inferredTitle, !title.isEmpty {
                return title
            }
        }
        return Self.defaultFallbackTitle
    }

    private func unlockedAllMessages() -> [ChatMessage] {
        var result: [ChatMessage] = []
        for entry in _entries {
            let incoming = entry.messages
            guard !incoming.isEmpty else { continue }

            // Remove overlapping suffix/prefix boundary across consecutive clipboard copies.
            let maxOverlap = min(result.count, incoming.count)
            var overlap = 0
            if maxOverlap > 0 {
                for k in stride(from: maxOverlap, through: 1, by: -1) {
                    var matched = true
                    for idx in 0..<k {
                        if !Self.isAdjacentDuplicate(result[result.count - k + idx], incoming[idx]) {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        overlap = k
                        break
                    }
                }
            }

            if overlap > 0 {
                for idx in 0..<overlap {
                    let rIdx = result.count - overlap + idx
                    if result[rIdx].timeLabel == nil, let t = incoming[idx].timeLabel {
                        result[rIdx].timeLabel = t
                    }
                }
            }

            for msg in incoming.dropFirst(overlap) {
                if let last = result.last, Self.isAdjacentDuplicate(last, msg) {
                    if last.timeLabel == nil, let t = msg.timeLabel {
                        result[result.count - 1].timeLabel = t
                    }
                    continue
                }
                result.append(msg)
            }
        }
        return result
    }

    private func unlockedAllAttachments() -> [BasketAttachment] {
        var seenPaths: Set<String> = []
        var result: [BasketAttachment] = []
        for entry in _entries {
            for att in entry.attachments {
                let path = att.fileURL.standardizedFileURL.path
                if seenPaths.insert(path).inserted {
                    result.append(att)
                }
            }
        }
        return result
    }

    private static func isAdjacentDuplicate(_ a: ChatMessage, _ b: ChatMessage) -> Bool {
        guard !a.isGapMarker, !b.isGapMarker else { return false }
        guard a.side == b.side else { return false }
        let normA = TextSanitizer.normalizeForDedup(a.text)
        let normB = TextSanitizer.normalizeForDedup(b.text)
        guard !normA.isEmpty, normA == normB else { return false }
        let senderSame = a.side == .selfUser
            || a.sender.caseInsensitiveCompare(b.sender) == .orderedSame
        guard senderSame else { return false }
        if let ta = a.timeLabel, let tb = b.timeLabel, !ta.isEmpty, !tb.isEmpty, ta != tb {
            return false
        }
        return true
    }

    private static func hasStructuredWeChatHeader(_ text: String) -> Bool {
        let lines = text
            .split(separator: "\n")
            .prefix(20)
            .map { TextSanitizer.sanitize(String($0), as: .body) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        for line in lines {
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            for re in structuredHeaderRegexes {
                if re.firstMatch(in: line, options: [], range: range) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func looksLikeJSONPayload(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return false }
        guard let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [])) != nil
    }

    private static func normalizeExtractedLines(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var cleanedLines: [String] = []
        var consecutiveBlanks = 0
        for rawLine in rawLines {
            let line = TextSanitizer.sanitize(rawLine, as: .body)
            if line.isEmpty {
                if !cleanedLines.isEmpty && consecutiveBlanks == 0 {
                    cleanedLines.append("")
                }
                consecutiveBlanks += 1
            } else {
                cleanedLines.append(line)
                consecutiveBlanks = 0
            }
        }
        while cleanedLines.last?.isEmpty == true {
            cleanedLines.removeLast()
        }
        return cleanedLines.joined(separator: "\n")
    }

    private static func formatHHmm(_ date: Date) -> String {
        hhmmFormatterLock.withLock {
            hhmmFormatter.string(from: date)
        }
    }

    private static func tildeAbbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
