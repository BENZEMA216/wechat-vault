import Foundation

/// Token-efficient clipboard bundle formatter and safe Codex deep-link builder.
public struct CodexDeliveryHelper: Sendable {
    public static let maxDeepLinkPromptChars = 2000

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static let genericFallbackSenders: Set<String> = [
        "当前微信会话",
        "微信会话",
    ]

    private static let continuationCollisionPrefixes: [String] = [
        "--- ",
        "[微信聊天",
        "［微信聊天",
        "文件地址",
        "我:",
        "我：",
        "对方:",
        "对方：",
        "…（此处省略",
        "[附件]",
    ]

    private let homeDirectoryPath: String

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectoryPath = homeDirectory.path
    }

    // MARK: - Instance API

    public func formatClipboardBundle(
        title: String,
        messages: [ChatMessage],
        attachments: [URL] = [],
        archiveFileURL: URL? = nil,
        redaction: RedactionOptions = .disabled
    ) -> (text: String, redactionStats: RedactionStats) {
        Self.formatClipboardBundle(
            title: title,
            messages: messages,
            attachments: attachments,
            archiveFileURL: archiveFileURL,
            redaction: redaction,
            homeDirectoryPath: homeDirectoryPath
        )
    }

    public func codexDeepLinkURL(
        fileURL: URL? = nil,
        promptPrefix: String? = nil,
        inlineSnippet: String? = nil
    ) -> URL? {
        Self.codexDeepLinkURL(
            fileURL: fileURL,
            promptPrefix: promptPrefix,
            inlineSnippet: inlineSnippet,
            homeDirectoryPath: homeDirectoryPath
        )
    }

    public func codexReference(for fileURL: URL) -> String {
        Self.codexReference(for: fileURL, homeDirectoryPath: homeDirectoryPath)
    }

    // MARK: - Static API

    public static func formatClipboardBundle(
        title: String,
        messages: [ChatMessage],
        attachments: [URL] = [],
        archiveFileURL: URL? = nil,
        redaction: RedactionOptions = .disabled
    ) -> (text: String, redactionStats: RedactionStats) {
        formatClipboardBundle(
            title: title,
            messages: messages,
            attachments: attachments,
            archiveFileURL: archiveFileURL,
            redaction: redaction,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    public static func codexDeepLinkURL(
        fileURL: URL? = nil,
        promptPrefix: String? = nil,
        inlineSnippet: String? = nil
    ) -> URL? {
        codexDeepLinkURL(
            fileURL: fileURL,
            promptPrefix: promptPrefix,
            inlineSnippet: inlineSnippet,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    public static func codexReference(for fileURL: URL) -> String {
        codexReference(for: fileURL, homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    // MARK: - Implementation

    private static func formatClipboardBundle(
        title: String,
        messages: [ChatMessage],
        attachments: [URL],
        archiveFileURL: URL?,
        redaction: RedactionOptions,
        homeDirectoryPath: String
    ) -> (text: String, redactionStats: RedactionStats) {
        let rawTitle = TextSanitizer.singleLine(title)
        let draft = ChatSessionDraft(
            title: rawTitle.isEmpty ? "微信会话" : rawTitle,
            isGroup: false,
            source: .clipboardPaste,
            messages: messages
        )
        let (processed, stats) = PrivacyRedactor().redact(draft, options: redaction)
        let cleanTitle = TextSanitizer.singleLine(processed.title)
        let nonGapCount = processed.nonGapMessageCount
        let redactedSuffix = (redaction.enabled && stats.total > 0) ? " · 已脱敏" : ""

        var lines: [String] = [
            "[微信聊天 · \(cleanTitle) · \(nonGapCount) 条\(redactedSuffix)]",
        ]
        if let archiveFileURL {
            let ref = codexReference(for: archiveFileURL, homeDirectoryPath: homeDirectoryPath)
            lines.append("文件地址: \(ref)")
        }

        var knownSpeakers: Set<String> = []
        if !cleanTitle.isEmpty
            && cleanTitle != "我"
            && cleanTitle != "对方"
            && cleanTitle != "系统"
            && !genericFallbackSenders.contains(cleanTitle)
        {
            knownSpeakers.insert(cleanTitle)
        }
        for msg in processed.messages where !msg.isGapMarker {
            let resolved = resolvedSender(for: msg)
            if !resolved.isEmpty && resolved != "我" && resolved != "对方" && resolved != "系统" {
                knownSpeakers.insert(resolved)
            }
        }

        var lastTime: String? = nil
        for msg in processed.messages {
            if msg.isGapMarker {
                lines.append("…（此处省略部分消息）…")
                lastTime = nil
                continue
            }
            if let t = msg.timeLabel, !t.isEmpty, t != lastTime {
                lines.append("--- \(TextSanitizer.singleLine(t)) ---")
                lastTime = t
            }
            let sender = resolvedSender(for: msg)
            let body = formatMessageBodyForBundle(msg.text, knownSpeakers: knownSpeakers)
            lines.append("\(sender): \(body)")
        }

        if !attachments.isEmpty {
            lines.append("")
            lines.append("[附件]")
            let pathRedactor = PrivacyRedactor()
            for attachmentURL in attachments {
                let ref = codexReference(for: attachmentURL, homeDirectoryPath: homeDirectoryPath)
                if redaction.enabled {
                    let (redactedRef, pathStats) = pathRedactor.redactText(ref, options: redaction)
                    if pathStats.total > 0 {
                        let ext = attachmentURL.pathExtension
                        let extLabel = ext.isEmpty ? "" : ".\(ext)"
                        let baseName = redactedRef.split(separator: "/").last.map(String.init) ?? "redacted"
                        lines.append("- [已脱敏附件路径\(extLabel)] (\(baseName))")
                        continue
                    }
                }
                lines.append("- \(ref)")
            }
        }

        return (lines.joined(separator: "\n"), stats)
    }

    private static func codexDeepLinkURL(
        fileURL: URL?,
        promptPrefix: String?,
        inlineSnippet: String?,
        homeDirectoryPath: String
    ) -> URL? {
        let trimmedPrefix = promptPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedInline = inlineSnippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fileRef = fileURL.map { codexReference(for: $0, homeDirectoryPath: homeDirectoryPath) }

        var prompt = ""

        if !trimmedInline.isEmpty && trimmedInline.count > maxDeepLinkPromptChars {
            if let fileRef {
                if trimmedPrefix.isEmpty {
                    prompt = "请先阅读微信聊天记录 \(fileRef)，结合上下文协助处理："
                } else if trimmedPrefix.contains(fileRef) {
                    prompt = trimmedPrefix
                } else {
                    prompt = "\(trimmedPrefix)\n\n\(fileRef)"
                }
            } else {
                var parts: [String] = []
                if !trimmedPrefix.isEmpty { parts.append(trimmedPrefix) }
                parts.append(trimmedInline)
                prompt = parts.joined(separator: "\n\n")
            }
        } else {
            var parts: [String] = []
            if !trimmedPrefix.isEmpty {
                parts.append(trimmedPrefix)
            }
            if let fileRef {
                let alreadyMentioned = trimmedPrefix.contains(fileRef) || trimmedInline.contains(fileRef)
                if !alreadyMentioned {
                    parts.append(fileRef)
                }
            }
            if !trimmedInline.isEmpty {
                parts.append(trimmedInline)
            }
            prompt = parts.joined(separator: "\n\n")
        }

        prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }

        if prompt.count > maxDeepLinkPromptChars {
            if let fileRef {
                let fallback: String
                if trimmedPrefix.isEmpty {
                    fallback = "请先阅读微信聊天记录 \(fileRef)"
                } else if trimmedPrefix.contains(fileRef) {
                    fallback = trimmedPrefix
                } else {
                    fallback = "\(trimmedPrefix)\n\n\(fileRef)"
                }
                prompt = truncate(fallback, maxLength: maxDeepLinkPromptChars)
            } else {
                prompt = truncate(prompt, maxLength: maxDeepLinkPromptChars)
            }
        }

        guard let encoded = prompt.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "codex"
        components.host = "new"
        components.percentEncodedQuery = "prompt=\(encoded)"
        return components.url
    }

    private static func codexReference(for fileURL: URL, homeDirectoryPath: String) -> String {
        "@\(abbreviateHomePath(fileURL.path, homeDirectoryPath: homeDirectoryPath))"
    }

    private static func abbreviateHomePath(_ path: String, homeDirectoryPath: String) -> String {
        if path == homeDirectoryPath { return "~" }
        let prefix = homeDirectoryPath.hasSuffix("/") ? homeDirectoryPath : homeDirectoryPath + "/"
        if path.hasPrefix(prefix) {
            return "~/" + path.dropFirst(prefix.count)
        }
        return path
    }

    private static func resolvedSender(for msg: ChatMessage) -> String {
        let rawSender = msg.side == .selfUser ? "我" : TextSanitizer.singleLine(msg.sender)
        if msg.side != .selfUser && genericFallbackSenders.contains(rawSender) {
            return "对方"
        }
        return rawSender
    }

    private static func formatMessageBodyForBundle(_ text: String, knownSpeakers: Set<String>) -> String {
        guard text.contains("\n") || text.contains("\r") else { return text }
        let normalized = text.contains("\r")
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : text
        let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return normalized }

        var formatted: [String] = []
        formatted.reserveCapacity(parts.count)
        formatted.append(String(parts[0]))
        for idx in 1..<parts.count {
            let line = String(parts[idx])
            if shouldIndentContinuationLine(line, knownSpeakers: knownSpeakers) {
                formatted.append("  " + line)
            } else {
                formatted.append(line)
            }
        }
        return formatted.joined(separator: "\n")
    }

    private static func shouldIndentContinuationLine(_ line: String, knownSpeakers: Set<String>) -> Bool {
        guard !line.isEmpty else { return false }
        if continuationCollisionPrefixes.contains(where: { line.hasPrefix($0) }) {
            return true
        }
        for speaker in knownSpeakers {
            if line.hasPrefix("\(speaker):") || line.hasPrefix("\(speaker)：") {
                return true
            }
        }
        return false
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let suffix = "\n…（内容过长已截断）"
        let budget = max(0, maxLength - suffix.count)
        return String(text.prefix(budget)) + suffix
    }
}
