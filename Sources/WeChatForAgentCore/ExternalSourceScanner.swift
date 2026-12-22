import Foundation

/// Safe, bounded scanner for external WeChat export directories
/// (WeFlow, ChatLab, chatlog, and Markdown archives).
public final class ExternalSourceScanner: Sendable {
    public static let maxDepth: Int = 3
    public static let maxFiles: Int = 200
    public static let maxFileBytes: Int64 = 20 * 1024 * 1024 // 20 MB

    public static let supportedExtensions: Set<String> = [
        "md", "json", "jsonl", "ndjson", "txt", "csv", "html", "htm"
    ]

    private static let ignoredFilenames: Set<String> = [
        "index.md", "readme.md"
    ]

    private static let dateParserLock = NSLock()
    private static let dateFormatters: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss",
        "yyyy/MM/dd HH:mm:ss",
        "yyyy-MM-dd HH:mm",
        "yyyy/MM/dd HH:mm",
    ].map { fmt in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = fmt
        return f
    }

    public init() {}

    // MARK: - Public API

    public func listSessions(in directories: [String], selfNames: [String] = []) -> [ExportedChatSummary] {
        let fm = FileManager.default
        let exporter = MarkdownExporter()
        let parser = ClipboardAndFileParser()

        var results: [ExportedChatSummary] = []
        var seenCanonicalFiles: Set<String> = []
        var scannedFileCount = 0

        for rawDir in directories {
            if scannedFileCount >= Self.maxFiles { break }
            let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let rootURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            var visitedDirs: Set<String> = [resolvedRoot.path]
            var queue: [(url: URL, depth: Int)] = [(resolvedRoot, 0)]

            while !queue.isEmpty && scannedFileCount < Self.maxFiles {
                let current = queue.removeFirst()
                guard let children = try? fm.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: [
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .isSymbolicLinkKey,
                        .fileSizeKey,
                        .contentModificationDateKey,
                    ],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }

                let sortedChildren = children.sorted { $0.lastPathComponent < $1.lastPathComponent }
                for child in sortedChildren {
                    if scannedFileCount >= Self.maxFiles { break }
                    let name = child.lastPathComponent
                    if name.hasPrefix(".") { continue }

                    // Resolve symlinks and enforce strict containment inside resolvedRoot
                    let resolvedChild = child.resolvingSymlinksInPath().standardizedFileURL
                    guard Self.isPath(resolvedChild.path, insideRoot: resolvedRoot.path) else {
                        continue
                    }

                    guard let rv = try? resolvedChild.resourceValues(forKeys: [
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .fileSizeKey,
                        .contentModificationDateKey,
                    ]) else {
                        continue
                    }

                    if rv.isDirectory == true {
                        if current.depth < Self.maxDepth, !visitedDirs.contains(resolvedChild.path) {
                            visitedDirs.insert(resolvedChild.path)
                            queue.append((resolvedChild, current.depth + 1))
                        }
                        continue
                    }

                    guard rv.isRegularFile == true else { continue }
                    let ext = resolvedChild.pathExtension.lowercased()
                    guard Self.supportedExtensions.contains(ext) else { continue }
                    if Self.ignoredFilenames.contains(name.lowercased()) { continue }

                    let fileSize = Int64(rv.fileSize ?? 0)
                    guard fileSize > 0, fileSize <= Self.maxFileBytes else { continue }
                    guard !seenCanonicalFiles.contains(resolvedChild.path) else { continue }

                    seenCanonicalFiles.insert(resolvedChild.path)
                    scannedFileCount += 1

                    if let summary = buildSummary(
                        for: resolvedChild,
                        rootDir: resolvedRoot,
                        modDate: rv.contentModificationDate ?? Date(),
                        exporter: exporter,
                        parser: parser,
                        selfNames: selfNames
                    ) {
                        results.append(summary)
                    }
                }
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.exportedAt != rhs.exportedAt { return lhs.exportedAt > rhs.exportedAt }
            return lhs.title < rhs.title
        }
    }

    public func loadMessages(for summary: ExportedChatSummary, selfNames: [String] = []) -> [ChatMessage] {
        let resolved = summary.fileURL.resolvingSymlinksInPath().standardizedFileURL
        guard let rv = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              rv.isRegularFile == true,
              Int64(rv.fileSize ?? 0) <= Self.maxFileBytes
        else {
            return []
        }

        let exporter = MarkdownExporter()
        let parser = ClipboardAndFileParser()
        guard let draft = parseFileDraft(at: resolved, exporter: exporter, parser: parser, selfNames: selfNames) else {
            return []
        }
        return draft.messages.filter { !$0.isGapMarker }
    }

    // MARK: - Private Helpers

    private func buildSummary(
        for fileURL: URL,
        rootDir: URL,
        modDate: Date,
        exporter: MarkdownExporter,
        parser: ClipboardAndFileParser,
        selfNames: [String]
    ) -> ExportedChatSummary? {
        guard let draft = parseFileDraft(at: fileURL, exporter: exporter, parser: parser, selfNames: selfNames) else {
            return nil
        }
        let nonGap = draft.messages.filter { !$0.isGapMarker }
        guard !nonGap.isEmpty else { return nil }

        let relPath: String
        let prefix = rootDir.path.hasSuffix("/") ? rootDir.path : rootDir.path + "/"
        if fileURL.path.hasPrefix(prefix) {
            relPath = String(fileURL.path.dropFirst(prefix.count))
        } else {
            relPath = fileURL.lastPathComponent
        }

        let effectiveDate = inferSessionDate(
            messages: nonGap,
            isMarkdownArchive: fileURL.pathExtension.lowercased() == "md",
            draftExportedAt: draft.exportedAt,
            fileModDate: modDate
        )

        let labels = nonGap.compactMap { msg -> String? in
            guard let t = msg.timeLabel, !t.isEmpty else { return nil }
            return t
        }
        let dateRange: String?
        if let first = labels.first {
            if let last = labels.last, last != first {
                dateRange = "\(first) ~ \(last)"
            } else {
                dateRange = first
            }
        } else {
            dateRange = nil
        }

        let latestPreview = nonGap.last.map { msg in
            let oneLine = TextSanitizer.singleLine(msg.text)
            let sender = msg.side == .selfUser ? "我" : msg.sender
            return "\(sender): \(String(oneLine.prefix(48)))"
        }

        return ExportedChatSummary(
            title: draft.title,
            fileURL: fileURL,
            relativePath: relPath,
            messageCount: nonGap.count,
            source: draft.source,
            isGroup: draft.isGroup,
            redacted: false,
            exportedAt: effectiveDate,
            dateRange: dateRange,
            latestPreview: latestPreview,
            origin: .externalFolder,
            externalKey: fileURL.path
        )
    }

    private func parseFileDraft(
        at fileURL: URL,
        exporter: MarkdownExporter,
        parser: ClipboardAndFileParser,
        selfNames: [String]
    ) -> ChatSessionDraft? {
        let ext = fileURL.pathExtension.lowercased()
        if ext == "md" {
            if let archived = exporter.loadDraft(fromArchivedFile: fileURL) {
                return archived
            }
        }
        return (try? parser.parseFile(at: fileURL, selfNames: selfNames))?.first
    }

    private func inferSessionDate(
        messages: [ChatMessage],
        isMarkdownArchive: Bool,
        draftExportedAt: Date,
        fileModDate: Date
    ) -> Date {
        if let maxMs = messages.compactMap(\.timestampMs).max(), maxMs > 0 {
            return Date(timeIntervalSince1970: Double(maxMs) / 1000.0)
        }
        if let lastLabel = messages.reversed().compactMap(\.timeLabel).first,
           let parsed = Self.parseFullDateLabel(lastLabel) {
            return parsed
        }
        if isMarkdownArchive {
            return draftExportedAt
        }
        return fileModDate
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        if candidate == root { return true }
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(rootPrefix)
    }

    private static func parseFullDateLabel(_ label: String) -> Date? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return dateParserLock.withLock {
            for f in dateFormatters {
                if let d = f.date(from: trimmed) {
                    return d
                }
            }
            return nil
        }
    }
}
